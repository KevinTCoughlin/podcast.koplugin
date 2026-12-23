--[[--
The download queue: episodes to fetch the next time there is a connection.

An e-reader is usually offline when you decide you want an episode, so
"Download on next connect" puts it here instead of asking for the Wi-Fi.
When KOReader reports the network came up (and straight away, if it is
already up), the queue downloads its episodes **one at a time, in order**, each
in a background subprocess that neither blocks nor traps the UI
(`background.lua`). Each download resumes a partial file and brings the
episode's transcript and chapters.

The episode list's **Download** button goes through here too
(`Queue.download_now`): it puts the episode first and starts the run when the
network is up, so a download by hand gets the same live progress, retries and
cancelling as a queued one, and never puts a modal over the list.

  * **It survives restarts.** The queue is part of the library file, and is
    checked entry by entry when it is read back (`Queue.normalize`).
  * **It can be reordered and cancelled.** Cancelling the episode downloading
    now kills its subprocess and keeps the partial file.
  * **Failures retry, up to MAX_ATTEMPTS.** Each run tries every waiting
    episode once; one that fails is tried again on the next run (the next
    connection, or "Download now"). A failure that still got some of the file
    does not count, since a flaky connection that makes progress is getting
    there. After MAX_ATTEMPTS it stays in the queue, marked failed, until
    "Retry". The connection going down mid-download is not a failure at all.
  * **Retention never deletes a queued episode** (see `Queue.protected`): not
    one still waiting, and not one a run has just downloaded, until the run
    ends. Retention sweeps once when a run ends, not after each download, so a
    batch is not thinned while it is still arriving -- and nor after it has
    arrived: a download nobody has started is not counted by the cap for its
    first week (see retention.lua), so a run bigger than the cap keeps it all.

Live progress falls out of the polling: while a download runs, every poll
reads the size of the file on disk, which the queue list shows.

An Audiobookshelf episode (feed_url "abs:…") queues like any other, with its
download URL on the server. So does an Audiobookshelf book; one of several
files (`tracks`) downloads **a file per step**, in order, each to its own
path (`Library:track_paths`): the files done so far are recorded
(`tracks_done`), so a stopped run picks up at the file it was on, resuming
that file, and each file asks for fresh headers, since a long book can
outlast a token. The book counts as downloaded once its last file is in,
and its row shows the bytes of the whole book. Its sign-in is not saved with the queue: the run
asks `opts.headers_for(entry)` for the headers just before each download,
and one that cannot get them (signed out, say) fails the attempt with that
reason.
]]

local Library = require("library")
local Url = require("feed.url")

local Queue = {}

Queue.MAX_ENTRIES = 200
Queue.MAX_ATTEMPTS = 5
Queue.MAX_ERROR_BYTES = 200
--- Seconds between looks at a running download.
Queue.POLL_INTERVAL = 2

local finite = Library.finite

local function key_of(feed_url, guid)
    return feed_url .. "\0" .. guid
end

Queue.key = key_of

--- One stored entry, checked: a slim episode (see Library.slim_episode) with
-- `added_at`, `attempts`, `last_error` and `failed`. nil when unusable.
function Queue.entry(raw)
    local entry = Library.slim_episode(raw)
    if not entry then return nil end
    local attempts = finite(raw.attempts)
    attempts = attempts and math.floor(attempts) or 0
    entry.attempts = math.max(0, math.min(Queue.MAX_ATTEMPTS, attempts))
    entry.added_at = finite(raw.added_at) or 0
    if type(raw.last_error) == "string" and raw.last_error ~= "" then
        local Xml = require("feed.xml")
        local text = Url.redact_text(Xml.valid_utf8(raw.last_error:sub(1, Queue.MAX_ERROR_BYTES)):gsub("%c", " "))
        entry.last_error = text
    end
    -- Failed is what the count says, whatever the file claims.
    entry.failed = entry.attempts >= Queue.MAX_ATTEMPTS or nil
    return entry
end

--- A saved queue, checked: entries that cannot be used dropped, duplicates
-- (same feed and guid) dropped after the first, at most MAX_ENTRIES.
function Queue.normalize(raw)
    local out, seen = {}, {}
    if type(raw) ~= "table" then return out end
    for _, item in ipairs(raw) do
        if #out >= Queue.MAX_ENTRIES then break end
        local entry = Queue.entry(item)
        if entry then
            local key = key_of(entry.feed_url, entry.guid)
            if not seen[key] then
                seen[key] = true
                out[#out + 1] = entry
            end
        end
    end
    return out
end

--- The queue, checked, and stored back in its checked form.
function Queue.entries(library)
    local entries = Queue.normalize(library.data.queue)
    library.data.queue = #entries > 0 and entries or nil
    return entries
end

local function store(library, entries)
    library.data.queue = #entries > 0 and entries or nil
end

--- The index of `episode` in the queue, or nil.
function Queue.find(library, episode)
    if type(episode) ~= "table" or type(episode.feed_url) ~= "string"
        or type(episode.guid) ~= "string" then
        return nil
    end
    -- An episode table from before a permanent redirect has the old URL.
    local feed_url = library.current_feed_url and library:current_feed_url(episode.feed_url) or episode.feed_url
    for index, entry in ipairs(Queue.entries(library)) do
        if entry.feed_url == feed_url and entry.guid == episode.guid then return index, entry end
    end
    return nil
end

function Queue.contains(library, episode)
    return Queue.find(library, episode) ~= nil
end

--- Adds `episode` at the end. Returns true, or false and why: "queued",
-- "downloaded", "full" or "invalid".
function Queue.add(library, episode, now)
    local entry = Library.slim_episode(episode)
    if not entry then return false, "invalid" end
    -- An episode table from before a permanent redirect has the old URL.
    if library.current_feed_url then entry.feed_url = library:current_feed_url(entry.feed_url) end
    if Queue.contains(library, entry) then return false, "queued" end
    if library:is_downloaded(entry) then return false, "downloaded" end
    local entries = Queue.entries(library)
    if #entries >= Queue.MAX_ENTRIES then return false, "full" end
    entry.added_at = now or os.time()
    entry.attempts = 0
    entries[#entries + 1] = entry
    store(library, entries)
    return true
end

--- Puts `episode` first in the queue, adding it if it is not there, and
-- clears any failures it had so the next run tries it. This is the Download
-- button: the caller starts the run when the network is up. Returns true, or
-- false and why: "downloaded", "full" or "invalid".
function Queue.download_now(library, episode, now)
    local index = Queue.find(library, episode)
    if not index then
        local ok, why = Queue.add(library, episode, now)
        if not ok then return false, why end
        index = #Queue.entries(library)
    end
    Queue.retry(library, index)
    Queue.move(library, index, 1)
    return true
end

--- Whether `episode` is the one downloading now.
function Queue.is_downloading(episode)
    local progress = Queue.progress()
    return progress ~= nil and type(episode) == "table"
        and progress.feed_url == episode.feed_url and progress.guid == episode.guid
end

--- Takes the entry at `index` out. Returns it.
function Queue.remove(library, index)
    local entries = Queue.entries(library)
    local entry = entries[index]
    if not entry then return nil end
    table.remove(entries, index)
    store(library, entries)
    return entry
end

--- Takes `episode` out of the queue, if it is there.
function Queue.remove_episode(library, episode)
    local index = Queue.find(library, episode)
    if index then return Queue.remove(library, index) end
    return nil
end

--- Moves the entry at `from` to position `to` (clamped). Returns the new index.
function Queue.move(library, from, to)
    local entries = Queue.entries(library)
    local entry = entries[from]
    if not entry then return nil end
    to = math.max(1, math.min(#entries, math.floor(tonumber(to) or from)))
    table.remove(entries, from)
    table.insert(entries, to, entry)
    store(library, entries)
    return to
end

--- Clears the failure count of the entry at `index`, so the next run tries it.
function Queue.retry(library, index)
    local entries = Queue.entries(library)
    local entry = entries[index]
    if not entry then return false end
    entry.attempts, entry.failed, entry.last_error = 0, nil, nil
    store(library, entries)
    return true
end

--- Records a failed attempt at `episode`. One that got further than before
-- (`progressed`) keeps its count. Returns the entry, or nil if it is gone.
function Queue.record_failure(library, episode, err, progressed)
    local entries = Queue.entries(library)
    local feed_url = library.current_feed_url and library:current_feed_url(episode.feed_url) or episode.feed_url
    for _, entry in ipairs(entries) do
        if entry.feed_url == feed_url and entry.guid == episode.guid then
            if not progressed then entry.attempts = math.min(Queue.MAX_ATTEMPTS, entry.attempts + 1) end
            entry.failed = entry.attempts >= Queue.MAX_ATTEMPTS or nil
            -- Shown in the queue list and saved in the library: without any
            -- token or password an address it quotes carries.
            entry.last_error = err and Url.redact_text(tostring(err)):sub(1, Queue.MAX_ERROR_BYTES) or nil
            store(library, entries)
            return entry
        end
    end
    return nil
end

--- The first entry not failed and not in `skip` (a set of keys), or nil.
function Queue.next(library, skip)
    for _, entry in ipairs(Queue.entries(library)) do
        if not entry.failed and not (skip and skip[key_of(entry.feed_url, entry.guid)]) then
            return entry
        end
    end
    return nil
end

--- How many entries are waiting (not failed).
function Queue.pending(library)
    local count = 0
    for _, entry in ipairs(Queue.entries(library)) do
        if not entry.failed then count = count + 1 end
    end
    return count
end

-- The run in progress, shared by every plugin instance. One at a time.
local run = nil

function Queue.is_running()
    return run ~= nil
end

--- What retention must not delete, as a set of "feed_url\0guid" keys: every
-- queued episode, and every one the run in progress has downloaded.
function Queue.protected(library)
    local set = {}
    for _, entry in ipairs(Queue.entries(library)) do set[key_of(entry.feed_url, entry.guid)] = true end
    if run then
        for key in pairs(run.downloaded) do set[key] = true end
    end
    return set
end

--- The download running now: { feed_url, guid, title, bytes, total }, or nil.
-- `bytes` is the size of the file on disk at the last poll; `total` is the
-- feed's advertised size, which is only a guide.
function Queue.progress()
    if not run or not run.current then return nil end
    local current = run.current
    return {
        feed_url = current.entry.feed_url,
        guid = current.entry.guid,
        title = current.entry.title,
        bytes = current.bytes or 0,
        total = current.entry.size,
    }
end

--- Downloads one entry: the audio, then its transcript and chapters. Runs in
-- the subprocess (or inline). `request` is plain data: url, path,
-- download_dir, transcript, chapters, transcript_stem, fetch_kind,
-- user_agent, and headers for the audio only. Returns { size,
-- transcript_path, chapters_path } or { size, error }.
function Queue.download(request, fetch)
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok and lfs then
        if lfs.attributes(request.download_dir, "mode") ~= "directory" then lfs.mkdir(request.download_dir) end
    else
        os.execute("mkdir -p '" .. request.download_dir:gsub("'", "'\\''") .. "'")
    end
    fetch = fetch or require("net.fetch").new(request.fetch_kind, { user_agent = request.user_agent })
    local size, err = fetch:download(request.url, request.path, request.headers and { headers = request.headers })
    if err then return { size = size, error = tostring(err) } end
    -- A book's chapters come with it; and a file of a book that is not its
    -- last brings nothing else.
    if request.chapter_list then
        return { size = size, chapters_path = (require("feed.chapters").keep(request.chapter_list,
            request.transcript_stem)) }
    end
    if request.audio_only then return { size = size } end
    local transcript_path
    if request.transcript then
        transcript_path = require("feed.transcript").fetch(fetch, request.transcript, request.transcript_stem)
    end
    local chapters_path = require("feed.chapters").for_download(fetch, request.chapters, request.path,
        request.transcript_stem)
    return { size = size, transcript_path = transcript_path, chapters_path = chapters_path }
end

--- Starts downloading the queue, if it is not already. Returns true, or false
-- and why: "running" or "empty".
--
-- `opts.run` is the runner (Background.run by default; run_inline in the CLI
-- and specs), `opts.fetch` a fetch for inline runs, `opts.fetch_kind` and
-- `opts.user_agent` what a subprocess builds its own from.
-- `opts.headers_for(entry)` returns the headers an entry's download needs
-- (or nil for none), or nil and an error to fail the attempt. Callbacks, all
-- optional: `on_progress()` at every poll, `on_item(entry, result)` after
-- each download, `on_finished(summary)` when the run ends, after the library
-- is saved. `opts.sweep()` runs once at the end, when anything downloaded.
function Queue.start(library, opts)
    opts = opts or {}
    if run then return false, "running" end
    if Queue.pending(library) == 0 then return false, "empty" end

    local Fetch = require("net.fetch")
    local runner = opts.run or require("background").run
    local this = { tried = {}, downloaded = {}, summary = { downloaded = {}, failed = {} } }
    run = this

    local function finish(stopped)
        if this.finished then return end
        this.finished = true
        if run == this then run = nil end
        this.summary.stopped = stopped or nil
        library:save()
        if #this.summary.downloaded > 0 and opts.sweep then opts.sweep() end
        if opts.on_finished then opts.on_finished(this.summary) end
    end

    local step
    step = function()
        if run ~= this then return end
        local entry = Queue.next(library, this.tried)
        if not entry then return finish(false) end
        local key = key_of(entry.feed_url, entry.guid)
        this.tried[key] = true
        if library:is_downloaded(entry) then
            -- Downloaded some other way since it was queued.
            Queue.remove_episode(library, entry)
            return step()
        end

        local path = library:episode_path(entry)
        local stem = path:gsub("%.[%w]+$", "")
        local url = entry.url
        -- A book of several files: the first not yet done.
        local track_paths, track_index, done_bytes
        if entry.tracks then
            track_paths = library:track_paths(entry)
            local state = library:episode(entry)
            local done = math.floor(finite(state.tracks_done) or 0)
            done = math.max(0, math.min(#track_paths - 1, done))
            done_bytes = 0
            for index = 1, done do
                local size = Fetch.file_size(track_paths[index])
                -- One gone since: start again from there.
                if size <= 0 then
                    done = index - 1
                    break
                end
                done_bytes = done_bytes + size
            end
            track_index = done + 1
            path, url = track_paths[track_index], entry.tracks[track_index].url
        end

        local headers, headers_err
        if opts.headers_for then
            local target = entry
            if url ~= entry.url then
                target = {}
                for field, value in pairs(entry) do target[field] = value end
                target.url = url
            end
            headers, headers_err = opts.headers_for(target)
        end
        if headers_err then
            Queue.record_failure(library, entry, headers_err, false)
            this.summary.failed[#this.summary.failed + 1] = entry
            library:save()
            if opts.on_item then opts.on_item(entry, { error = headers_err }) end
            return step()
        end
        local last_track = not track_index or track_index == #entry.tracks
        local before = Fetch.file_size(path)
        local request = {
            url = url,
            path = path,
            download_dir = library.download_dir,
            transcript = not track_index and entry.transcript or nil,
            chapters = not track_index and entry.chapters or nil,
            chapter_list = last_track and entry.chapter_list or nil,
            audio_only = not last_track or nil,
            transcript_stem = stem,
            fetch_kind = opts.fetch_kind,
            user_agent = opts.user_agent,
            headers = headers,
        }
        local fetch = opts.fetch
        local mine = { entry = entry, path = path, bytes = (done_bytes or 0) + before }
        this.current = mine
        local job = runner(function()
            return Queue.download(request, fetch)
        end, function(ok, result)
            if run ~= this or this.current ~= mine then return end
            this.current, this.job = nil, nil
            if not ok then result = { error = tostring(result) } end
            if type(result) ~= "table" then result = { error = "no result" } end
            if result.error then
                local progressed = Fetch.file_size(path) > before
                Queue.record_failure(library, entry, result.error, progressed)
                this.summary.failed[#this.summary.failed + 1] = entry
            elseif not last_track then
                -- One file of a book in: the next, in this run, with fresh
                -- headers.
                local state = library:episode(entry)
                state.tracks_done = track_index
                state.partial_tracks = track_paths
                this.tried[key] = nil
                library:save()
                return step()
            else
                local size = tonumber(result.size) or Fetch.file_size(path)
                if track_paths then
                    size = 0
                    for _, track_path in ipairs(track_paths) do size = size + Fetch.file_size(track_path) end
                end
                library:mark_downloaded(entry, track_paths and track_paths[1] or path, size, track_paths)
                if type(result.transcript_path) == "string" then
                    library:mark_transcript(entry, result.transcript_path)
                end
                if type(result.chapters_path) == "string" then
                    library:mark_chapters(entry, result.chapters_path)
                end
                Queue.remove_episode(library, entry)
                this.downloaded[key] = true
                this.summary.downloaded[#this.summary.downloaded + 1] = entry
            end
            library:save()
            if opts.on_item then opts.on_item(entry, result) end
            step()
        end, {
            interval = Queue.POLL_INTERVAL,
            on_poll = function()
                if this.current == mine then mine.bytes = (done_bytes or 0) + Fetch.file_size(path) end
                if opts.on_progress then opts.on_progress() end
            end,
        })
        if run ~= this or this.current ~= mine then return end
        if not job then
            Queue.record_failure(library, entry, "could not start the download", false)
            this.current = nil
            return step()
        end
        this.job = job
    end

    this.step, this.finish = step, finish
    step()
    return true
end

--- Stops the run in progress: the download running is killed, its partial
-- file kept, and it does not count as a failed attempt. `on_finished` is
-- called with `stopped` set.
function Queue.stop()
    local this = run
    if not this then return false end
    local job = this.job
    this.job, this.current = nil, nil
    run = nil
    if job and job.cancel then job.cancel() end
    this.finish(true)
    return true
end

--- Cancels the entry at `index`: takes it out of the queue, and stops its
-- download if it is the one running (the run goes on with the next). Returns
-- the removed entry.
function Queue.cancel(library, index)
    local entries = Queue.entries(library)
    local entry = entries[index]
    if not entry then return nil end
    local this = run
    local current = this and this.current
    Queue.remove(library, index)
    if current and current.entry.feed_url == entry.feed_url and current.entry.guid == entry.guid then
        local job = this.job
        this.job, this.current = nil, nil
        if job and job.cancel then job.cancel() end
        library:save()
        -- The run carries on with the rest of the queue.
        this.step()
    end
    return entry
end

return Queue

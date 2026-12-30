--[[--
Subscriptions and per-episode state.

Persisted as a Lua table literal, which is the same thing KOReader's
LuaSettings writes -- so the store works identically under the CLI harness and
on device, and the file is readable and repairable by hand when something goes
wrong on a device you cannot debug.

Episode state is keyed by feed URL and guid and kept **separately from the
feed**. A refresh replaces the episode list wholesale; what must survive it is
the part the user created: what has been played, how far in, and what is
downloaded. Merging that into the feed data would lose it the first time a
publisher re-issued an item.

The feed URL is part of the key because a guid is only unique within its feed:
two shows built from the same template both have an episode "1". State lives in
`episodes_by_feed[feed_url][guid]`. Libraries written before that keyed it by
guid alone, in `episode_state[guid]`; those entries are claimed by the first
feed that asks for the guid, and moved across. An episode table without a
`feed_url` still reads and writes the old guid-only table.
]]

local Speed = require("speed")

local Library = {}
Library.__index = Library

local INDENT = "  "

--- Serializes a table of plain data as a Lua literal.
-- Only handles what this store holds: strings, numbers, booleans, and tables
-- thereof. Anything else is a bug, not something to serialize defensively.
local function serialize(value, depth)
    depth = depth or 1
    local value_type = type(value)

    if value_type == "string" then return string.format("%q", value) end
    if value_type == "number" then
        -- tostring gives "nan", "inf" and "-inf", which read back as a global
        -- (nil) at best and, for "-inf", as an error that loses the whole file.
        if value ~= value then return "0/0" end
        if value == math.huge then return "1/0" end
        if value == -math.huge then return "-1/0" end
        return tostring(value)
    end
    if value_type == "boolean" then return tostring(value) end
    if value_type ~= "table" then return "nil" end

    local pad = string.rep(INDENT, depth)
    local close_pad = string.rep(INDENT, depth - 1)
    local parts = {}

    -- Array part first, so lists round-trip as lists.
    local count = #value
    for index = 1, count do
        parts[#parts + 1] = pad .. serialize(value[index], depth + 1)
    end

    local keys = {}
    for key in pairs(value) do
        if not (type(key) == "number" and key >= 1 and key <= count and key % 1 == 0) then
            keys[#keys + 1] = key
        end
    end
    -- Sorted so the file is stable across writes and diffable.
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    for _, key in ipairs(keys) do
        parts[#parts + 1] = string.format("%s[%s] = %s",
            pad, string.format("%q", tostring(key)), serialize(value[key], depth + 1))
    end

    if #parts == 0 then return "{}" end
    return "{\n" .. table.concat(parts, ",\n") .. "\n" .. close_pad .. "}"
end

Library.serialize = serialize

local function default_path()
    local ok, DataStorage = pcall(require, "datastorage")
    if ok then return DataStorage:getSettingsDir() .. "/podcast.lua" end
    return (os.getenv("KOPOD_HOME") or (os.getenv("HOME") or ".") .. "/.kopod") .. "/library.lua"
end

--- Where the episode-list cache lives: KOReader's cache directory on device,
-- next to the library under the CLI harness.
function Library.default_cache_dir()
    local ok, DataStorage = pcall(require, "datastorage")
    if ok then return DataStorage:getDataDir() .. "/cache/podcast-feeds" end
    return (os.getenv("KOPOD_HOME") or (os.getenv("HOME") or ".") .. "/.kopod") .. "/feeds"
end

local function default_download_dir()
    local ok, DataStorage = pcall(require, "datastorage")
    if ok then return DataStorage:getDataDir() .. "/podcasts" end
    return (os.getenv("KOPOD_HOME") or (os.getenv("HOME") or ".") .. "/.kopod") .. "/episodes"
end

function Library.new(opts)
    opts = opts or {}
    local self = setmetatable({
        path = opts.path or default_path(),
        download_dir = opts.download_dir or default_download_dir(),
        data = { subscriptions = {}, episode_state = {}, episodes_by_feed = {} },
    }, Library)
    self:load()
    return self
end

--- The library file at `path` as a table, or nil when it is missing or does
-- not read as one.
local function read_library(path)
    local chunk = loadfile(path)
    if not chunk then return nil end
    -- Data: give it nothing to call.
    if setfenv then setfenv(chunk, {}) end
    local ok, data = pcall(chunk)
    if not ok or type(data) ~= "table" then return nil end
    return data
end

--- `value` when it is a table of tables, keeping only the entries that are;
-- with `string_keys`, only those under a string key.
local function table_of_tables(value, string_keys)
    if type(value) ~= "table" then return {} end
    for key, entry in pairs(value) do
        if type(entry) ~= "table" or (string_keys and type(key) ~= "string") then value[key] = nil end
    end
    return value
end

--- Reads the library. A file that is there but does not read (cut short by
-- a power cut, or broken by hand) is set aside as `<path>.corrupt` rather
-- than left for the next save to replace with an empty library, and the copy
-- the last save kept (`<path>.old`) is read instead.
function Library:load()
    local data = read_library(self.path)
    if not data then
        local handle = io.open(self.path, "rb")
        if handle then
            handle:close()
            os.remove(self.path .. ".corrupt")
            os.rename(self.path, self.path .. ".corrupt")
        end
        data = read_library(self.path .. ".old")
    end
    if not data then return false end
    -- Checked as far as every reader relies on: one bad value must not make
    -- the whole library unreadable.
    -- A show listed twice is one row, the first copy: two rows for one URL
    -- share their episodes, and an unsubscribe left the other behind.
    local subscriptions, listed = {}, {}
    if type(data.subscriptions) == "table" then
        for _, subscription in ipairs(data.subscriptions) do
            if type(subscription) == "table" and type(subscription.url) == "string"
                and not listed[subscription.url] then
                listed[subscription.url] = true
                subscriptions[#subscriptions + 1] = subscription
            end
        end
    end
    self.data.subscriptions = subscriptions
    self.data.episode_state = table_of_tables(data.episode_state, true)
    local by_feed = table_of_tables(data.episodes_by_feed, true)
    for _, states in pairs(by_feed) do table_of_tables(states, true) end
    self.data.episodes_by_feed = by_feed
    self.data.settings = type(data.settings) == "table" and data.settings or nil
    self.data.new_episodes = type(data.new_episodes) == "table" and data.new_episodes or nil
    -- Checked entry by entry when it is read (queue.lua).
    self.data.queue = type(data.queue) == "table" and data.queue or nil
    -- The same, for up next (upnext.lua).
    self.data.up_next = type(data.up_next) == "table" and data.up_next or nil
    -- Audiobookshelf places still to send; checked when read (abs/progress.lua).
    self.data.abs_progress = type(data.abs_progress) == "table" and data.abs_progress or nil
    return true
end

--- Writes `text` to `path` through a temporary file and a rename, creating the
-- directory on demand, so a crash or a killed subprocess mid-write leaves the
-- previous file intact rather than half of a new one. With `keep_old`, the
-- file it replaces is kept as `<path>.old`.
local function process_tag()
    local ok, pid = pcall(function()
        local ffi = require("ffi")
        pcall(ffi.cdef, "int getpid(void);")
        return ffi.C.getpid()
    end)
    if ok and tonumber(pid) then return "." .. tostring(tonumber(pid)) end
    return "." .. tostring(math.random(1e9))
end

local function write_atomically(path, text, keep_old)
    -- There is no mkdir in plain Lua.
    local dir = path:match("^(.*)/[^/]+$")
    if dir then os.execute("mkdir -p '" .. dir:gsub("'", "'\\''") .. "' 2>/dev/null") end

    -- A name of this process's own: two processes writing the same file (two
    -- subprocesses saving the feed cache, say) through one shared temporary
    -- file interleaved their bytes and renamed the mixture into place.
    local tmp = path .. ".tmp" .. process_tag()
    local handle = io.open(tmp, "wb")
    if not handle then return false end
    local ok = handle:write(text)
    -- A full disk often shows only when the buffer is flushed.
    local closed = handle:close()
    if not ok or not closed then
        os.remove(tmp)
        return false
    end
    if keep_old then
        -- The copy Library:load falls back on. A crash between the renames
        -- leaves no file at `path`, and load reads this instead.
        local current = io.open(path, "rb")
        if current then
            current:close()
            os.remove(path .. ".old")
            os.rename(path, path .. ".old")
        end
    end
    if os.rename(tmp, path) then return true end
    os.remove(tmp)
    return false
end

Library.write_atomically = write_atomically

function Library:save()
    -- The legacy guid-only table empties as feeds claim its entries; once it
    -- has, stop writing it.
    local legacy = self.data.episode_state
    if next(legacy) == nil then self.data.episode_state = nil end
    local text = "-- podcast.koplugin library. Edit with care.\nreturn " ..
        serialize(self.data) .. "\n"
    self.data.episode_state = legacy
    return write_atomically(self.path, text, true)
end

function Library:subscriptions()
    return self.data.subscriptions
end

--- The subscribed feed URLs, as a list: what the feed cache is pruned to.
function Library:feed_urls()
    local urls = {}
    for index, subscription in ipairs(self.data.subscriptions) do urls[index] = subscription.url end
    return urls
end

function Library:find(url)
    for index, subscription in ipairs(self.data.subscriptions) do
        if subscription.url == url then return subscription, index end
    end
    return nil
end

--- The subscription that is the same feed as `url` for the user's purposes:
-- the same address but for scheme, host case, a default port or a fragment
-- (Opml.feed_key, which import and search already go by). nil when none is.
function Library:find_same_feed(url)
    local existing = self:find(url)
    if existing then return existing end
    local Opml = require("feed.opml")
    -- Remembered per URL: an OPML import subscribes to hundreds in a row.
    local keys = self._feed_keys or {}
    self._feed_keys = keys
    local function key_of(address)
        local key = keys[address]
        if key == nil then
            key = Opml.feed_key(address) or false
            keys[address] = key
        end
        return key
    end
    local key = key_of(url)
    if not key then return nil end
    for _, subscription in ipairs(self.data.subscriptions) do
        if key_of(subscription.url) == key then return subscription end
    end
    return nil
end

--- Adds a subscription, or updates the title of an existing one: the same
-- feed spelt differently (see find_same_feed) is the existing one, not a
-- second row. Returns subscription, was_new.
function Library:subscribe(url, channel)
    local existing = self:find_same_feed(url)
    if existing then
        if channel and channel.title then existing.title = channel.title end
        return existing, false
    end
    local subscription = {
        url = url,
        -- Until a refresh names it: the address without what a private
        -- feed's carries (a token, a password), which the URL keeps.
        title = (channel and channel.title) or require("feed.url").redact(url),
        author = channel and channel.author,
        image = channel and channel.image,
        added_at = os.time(),
        last_refreshed = nil,
        episode_count = 0,
    }
    table.insert(self.data.subscriptions, subscription)
    return subscription, true
end

function Library:unsubscribe(url)
    local _, index = self:find(url)
    if not index then return false end
    table.remove(self.data.subscriptions, index)
    if type(self.data.new_episodes) == "table" then self.data.new_episodes[url] = nil end
    return true
end

--- Conditional-request validators from the last full refresh, as the opts
-- `Fetch:get` takes.
function Library:validators(url)
    local subscription = self:find(url)
    if not subscription then return {} end
    return { etag = subscription.etag, last_modified = subscription.last_modified }
end

--- Folds `from`, an episode's state under a feed's old URL, into `into`,
-- its state under the new one. Played beats unplayed; otherwise the later
-- place wins; a download, transcript or chapters only one side has is kept.
local function merge_state(into, from)
    if from.played and not into.played then
        into.played, into.played_at, into.position = true, from.played_at, nil
    elseif not into.played and (tonumber(from.position) or 0) > (tonumber(into.position) or 0) then
        into.position = from.position
    end
    if into.path == nil and from.path ~= nil then
        into.path, into.size, into.downloaded_at = from.path, from.size, from.downloaded_at
        into.track_paths = from.track_paths
    end
    for _, key in ipairs({ "transcript", "chapters", "title", "tracks_done", "partial_tracks" }) do
        if into[key] == nil then into[key] = from[key] end
    end
end

--- The URL a feed has now, following any permanent redirect this library
-- recorded since it was loaded. Stored state is renamed when the move is
-- made; this is for episode tables made before it.
function Library:current_feed_url(feed_url)
    local moves = self.moves
    if not moves or feed_url == nil then return feed_url end
    local hops = 0
    while moves[feed_url] and hops < 32 do
        feed_url = moves[feed_url]
        hops = hops + 1
    end
    return feed_url
end

--- Moves a subscription to a new URL after a permanent redirect, taking its
-- episode state along. If the new URL is already a subscription of its own,
-- the two are merged into that one. Returns the subscription now at `new_url`.
function Library:rename_feed(old_url, new_url)
    local subscription, index = self:find(old_url)
    if not subscription or old_url == new_url then return subscription end

    local by_feed = self.data.episodes_by_feed
    local moving = by_feed[old_url]
    by_feed[old_url] = nil
    if moving then
        local target = by_feed[new_url] or {}
        for guid, state in pairs(moving) do
            if target[guid] == nil then
                target[guid] = state
            else
                merge_state(target[guid], state)
            end
        end
        by_feed[new_url] = target
    end

    -- The download queue and up next hold slim episodes with their feed's
    -- URL: left alone, a queued download landed under the old URL, where the
    -- episode list no longer looks, and up next lost its place marks. An
    -- entry already there under the new URL keeps its place, which comes
    -- first; the lists are checked again when next read (queue.lua,
    -- upnext.lua), which drops the later copy.
    for _, list_key in ipairs({ "queue", "up_next" }) do
        local list = self.data[list_key]
        if type(list) == "table" then
            local renamed = {}
            for index, entry in ipairs(list) do
                if type(entry) == "table" and entry.feed_url == old_url then entry.feed_url = new_url end
                renamed[index] = entry
            end
            -- A new table, so a list already checked is checked again.
            self.data[list_key] = renamed
        end
    end

    -- Episode tables already handed out (the one playing, a download
    -- running, a list on screen) still carry the old URL; lookups follow
    -- the move for the rest of this session (see Library:current_feed_url).
    self.moves = self.moves or {}
    for from, to in pairs(self.moves) do
        if to == old_url then self.moves[from] = new_url end
    end
    self.moves[old_url] = new_url
    self.moves[new_url] = nil

    local inbox = self.data.new_episodes
    if type(inbox) == "table" and inbox[old_url] ~= nil then
        local moved = {}
        -- Not ipairs over the pair: the first is often nil.
        for _, key in ipairs({ new_url, old_url }) do
            local list = inbox[key]
            if type(list) == "table" then
                for _, entry in ipairs(list) do
                    if type(entry) == "table" then entry.feed_url = new_url end
                    moved[#moved + 1] = entry
                end
            end
        end
        inbox[old_url] = nil
        inbox[new_url] = moved
    end

    local existing = self:find(new_url)
    if existing then
        -- The speed chosen for the show goes with it, unless the one it
        -- merges into has its own.
        if existing.speed == nil then existing.speed = subscription.speed end
        table.remove(self.data.subscriptions, index)
        return existing
    end
    subscription.url = new_url
    -- Validators belong to the old URL's responses.
    subscription.etag, subscription.last_modified = nil, nil
    return subscription
end

--- Applies what a refresh learned about a show.
--
-- `info.count` is the episode count, or nil when the feed was parsed with a
-- max_episodes cap -- recording a capped count would tell the user a
-- thousand-episode show has fifteen. Taking a count rather than a feed is what
-- lets a bulk refresh report counts without carrying every episode table back
-- across a subprocess boundary.
--
-- Also carries what the fetch learned: `info.moved_to` renames the
-- subscription (see rename_feed); `info.not_modified` means the server said 304,
-- so only the refresh time changes; and when `info.validators` is set,
-- `info.etag` and `info.last_modified` replace the stored pair -- together, so
-- a server that stops sending one does not leave a stale one behind. Only a
-- full, uncapped refresh should store validators: a 304 later keeps the count
-- that refresh recorded.
function Library:apply_refresh(url, info)
    info = info or {}
    if info.moved_to then
        self:rename_feed(url, info.moved_to)
        url = info.moved_to
    end
    local subscription = self:find(url)
    if not subscription then return end
    subscription.last_refreshed = os.time()
    if info.validators then
        subscription.etag = info.etag
        subscription.last_modified = info.last_modified
    end
    if info.not_modified then return subscription end
    if info.count then subscription.episode_count = info.count end
    if info.title then subscription.title = info.title end
    subscription.author = subscription.author or info.author
    subscription.image = subscription.image or info.image
    return subscription
end

--- Convenience wrapper for callers that already hold a parsed feed.
-- `complete` must be false when the parse was capped.
function Library:record_refresh(url, feed, complete)
    self:apply_refresh(url, {
        title = feed.channel.title,
        author = feed.channel.author,
        image = feed.channel.image,
        count = complete and #feed.episodes or nil,
    })
end

--- Looks up an episode's state, migrating a legacy guid-only entry into its
-- feed on the way. With `create`, a missing entry is made; otherwise nil.
local function lookup(self, episode, create)
    local guid = episode and episode.guid
    if not guid then return nil end
    local legacy = self.data.episode_state
    local feed_url = self:current_feed_url(episode.feed_url)
    if not feed_url then
        if create and not legacy[guid] then legacy[guid] = {} end
        return legacy[guid]
    end

    local by_feed = self.data.episodes_by_feed
    local feed = by_feed[feed_url]
    local state = feed and feed[guid]
    if state then return state end

    state = legacy[guid]
    if state then
        legacy[guid] = nil
    elseif create then
        state = {}
    else
        return nil
    end
    if not feed then
        feed = {}
        by_feed[feed_url] = feed
    end
    feed[guid] = state
    return state
end

--- Per-episode state, created on first access. Takes the episode table, since
-- the key is its feed_url and guid together.
function Library:episode(episode)
    return lookup(self, episode, true) or {}
end

--- A short, stable tag for a feed URL, so two feeds' episode "1" do not
-- download to the same file. Not cryptographic; it only has to differ.
local function feed_tag(feed_url)
    local hash = 5381
    for index = 1, #feed_url do
        hash = (hash * 33 + feed_url:byte(index)) % 4294967296
    end
    return string.format("%08x", hash)
end

Library.feed_tag = feed_tag

--- Where an episode's audio lives once downloaded. Derived from the feed and
-- guid so it is stable across refreshes, and sanitised because a guid is
-- publisher-supplied and may contain anything at all -- including `../`.
--
-- Sanitising and truncating lose information: "ep/1" and "ep?1" both become
-- "ep_1", every non-ASCII guid of the same length looks alike, and two long
-- guids can share their last 96 bytes. So the name carries a tag of the whole
-- guid as well, and the readable part is only a hint for someone browsing the
-- folder. Without it, the second episode's download resumed onto the first's
-- file and forgetting either deleted both.
--
-- Only the download step asks for this path; once complete, the path is stored
-- in the episode's state and read back from there. Downloads made under the
-- old naming therefore keep working unchanged.
function Library:episode_path(episode)
    local identity = tostring(episode.guid or episode.url)
    local stem = feed_tag(identity) .. "-" .. identity
        :gsub("[^%w%-%._]", "_")
        :sub(-96)
    if episode.feed_url then stem = feed_tag(episode.feed_url) .. "-" .. stem end
    -- An Audiobookshelf file's URL has no extension; the server says it.
    local extension = type(episode.ext) == "string" and episode.ext:match("^%w+$")
        or (tostring(episode.url):gsub("[?#].*$", ""):match("%.([%w]+)$") or "mp3")
    if #extension > 5 then extension = "mp3" end
    return self.download_dir .. "/" .. stem .. "." .. extension:lower()
end

local function exists(path)
    local handle = type(path) == "string" and io.open(path, "rb")
    if not handle then return false end
    handle:close()
    return true
end

--- A book's downloaded files as its state records them (`track_paths`), or
-- nil: only a list of paths inside the download folder counts.
local function recorded_tracks(self, state)
    local paths = state and state.track_paths
    if type(paths) ~= "table" or #paths == 0 then return nil end
    for _, path in ipairs(paths) do
        if not self:in_download_dir(path) then return nil end
    end
    return paths
end

function Library:is_downloaded(episode)
    local state = lookup(self, episode)
    if not state or not state.path then return false end
    local tracks = recorded_tracks(self, state)
    if tracks then
        for _, path in ipairs(tracks) do
            if not exists(path) then return false end
        end
        return true
    end
    return exists(state.path)
end

--- Where each file of a book of several (`episode.tracks`) goes: beside
-- where its one file would, numbered in order, each with its own extension.
function Library:track_paths(episode)
    local base = self:episode_path(episode):gsub("%.[%w]+$", "")
    local paths = {}
    for index, track in ipairs(episode.tracks or {}) do
        local ext = type(track.ext) == "string" and track.ext:match("^%w+$") and #track.ext <= 5 and track.ext
            or "mp3"
        paths[index] = string.format("%s-%03d.%s", base, index, ext:lower())
    end
    return paths
end

--- A downloaded book's files, in order, when every one is on disk; else nil.
-- nil for anything but a book of several files.
function Library:track_files(episode)
    local state = lookup(self, episode)
    local paths = recorded_tracks(self, state)
    if not paths then return nil end
    for _, path in ipairs(paths) do
        if not exists(path) then return nil end
    end
    return paths
end

--- Records a finished download. The title goes into its state too, so
-- retention can say what it deleted without the feed at hand. A book of
-- several files passes them all as `track_paths`; `path` is the first.
function Library:mark_downloaded(episode, path, size, track_paths)
    local state = self:episode(episode)
    state.path = path
    state.track_paths = track_paths
    state.tracks_done, state.partial_tracks = nil, nil
    state.size = size
    state.downloaded_at = os.time()
    if type(episode.title) == "string" then state.title = episode.title end
end

--- Whether `path` names something inside the download folder: below it, with
-- no "." or ".." segment and no empty one. Retention deletes nothing else,
-- whatever a hand-edited or corrupt library says a download's path is.
function Library:in_download_dir(path)
    local dir = self.download_dir
    if type(path) ~= "string" or type(dir) ~= "string" or dir == "" then return false end
    dir = dir:gsub("/+$", "")
    if path:sub(1, #dir + 1) ~= dir .. "/" then return false end
    local rest = path:sub(#dir + 2)
    if rest == "" or rest:find("%z") then return false end
    for segment in (rest .. "/"):gmatch("([^/]*)/") do
        if segment == "" or segment == "." or segment == ".." then return false end
    end
    return true
end

--- Whether any episode other than `own` records `path` as its download.
-- Downloads made before episode_path tagged the guid can share a file.
local function shared_download(self, path, own)
    local function in_table(states)
        for _, state in pairs(states or {}) do
            if state ~= own and state.path == path then return true end
        end
        return false
    end
    if in_table(self.data.episode_state) then return true end
    for _, states in pairs(self.data.episodes_by_feed) do
        if in_table(states) then return true end
    end
    return false
end

--- Deletes an episode's download, and its transcript with it.
function Library:forget_download(episode)
    local state = lookup(self, episode)
    if not state then return end
    if state.path and self:in_download_dir(state.path) and not shared_download(self, state.path, state) then
        os.remove(state.path)
    end
    -- A book's other files, and any finished before a download stopped.
    local tracks = recorded_tracks(self, state) or {}
    for _, path in ipairs(type(state.partial_tracks) == "table" and state.partial_tracks or {}) do
        if self:in_download_dir(path) then tracks[#tracks + 1] = path end
    end
    for _, path in ipairs(tracks) do
        if path ~= state.path then os.remove(path) end
    end
    state.track_paths, state.partial_tracks, state.tracks_done = nil, nil, nil
    -- Only ever files this plugin wrote beside the audio (Transcript.fetch,
    -- Chapters.keep).
    if state.transcript and self:in_download_dir(state.transcript) then
        os.remove(state.transcript)
    end
    if state.chapters and self:in_download_dir(state.chapters) then
        os.remove(state.chapters)
    end
    state.path, state.size, state.downloaded_at, state.transcript = nil, nil, nil, nil
    state.chapters = nil
end

--- Where an episode's transcript is kept, without an extension: beside its
-- audio, whether or not the audio is downloaded yet.
function Library:transcript_stem(episode)
    local state = lookup(self, episode)
    local audio = state and state.path or self:episode_path(episode)
    return (audio:gsub("%.[%w]+$", ""))
end

function Library:mark_transcript(episode, path)
    self:episode(episode).transcript = path
end

--- The episode's kept transcript, or nil when there is none on disk.
function Library:transcript_path(episode)
    local state = lookup(self, episode)
    local path = state and state.transcript
    if type(path) ~= "string" then return nil end
    local handle = io.open(path, "rb")
    if not handle then return nil end
    handle:close()
    return path
end

--- The episode's downloaded audio file, or nil when it is not on disk.
function Library:download_path(episode)
    local state = lookup(self, episode)
    if not state or type(state.path) ~= "string" then return nil end
    local handle = io.open(state.path, "rb")
    if not handle then return nil end
    handle:close()
    return state.path
end

function Library:mark_chapters(episode, path)
    self:episode(episode).chapters = path
end

--- The episode's kept chapters file, or nil when there is none on disk.
function Library:chapters_path(episode)
    local state = lookup(self, episode)
    local path = state and state.chapters
    if type(path) ~= "string" then return nil end
    local handle = io.open(path, "rb")
    if not handle then return nil end
    handle:close()
    return path
end

--- Playback position, in whole seconds. This is the field that makes a podcast
-- app usable, and the reason episode state is not thrown away on refresh.
-- This and `set_played` call `self.on_progress(episode)` when it is set: the
-- hook that queues the place for Audiobookshelf (abs/sync.lua).
function Library:set_position(episode, seconds)
    local value = 0
    if seconds ~= nil then
        value = tonumber(seconds)
        if not value or value ~= value or value == math.huge or value == -math.huge then
            return
        end
    end
    local state = self:episode(episode)
    state.position = math.max(0, math.floor(value))
    -- Within a minute of the end counts as finished; chasing the exact last
    -- second means an episode never leaves the "in progress" list.
    if episode.duration and episode.duration > 0
        and state.position >= (episode.duration - 60) then
        if not state.played then state.played_at = os.time() end
        state.played = true
    end
    if self.on_progress then self.on_progress(episode) end
end

function Library:position(episode)
    local state = lookup(self, episode)
    return state and state.position or 0
end

function Library:is_played(episode)
    local state = lookup(self, episode)
    return state ~= nil and state.played == true
end

--- Marks an episode played or unplayed. `played_at` is when it was marked,
-- which is what retention's grace period counts from.
function Library:set_played(episode, played)
    local state = self:episode(episode)
    if played and not state.played then state.played_at = os.time() end
    state.played = played and true or nil
    if played then
        state.position = nil
    else
        state.played_at = nil
    end
    if self.on_progress then self.on_progress(episode) end
end

--- Retention defaults: off, and when switched on, keep the latest five
-- downloads of each show and delete played ones a week after they were played.
local RETENTION_DEFAULTS = { enabled = false, keep_latest = 5, played_days = 7 }

Library.RETENTION_DEFAULTS = RETENTION_DEFAULTS

--- The retention settings, defaults filled in. `keep_latest` 0 means no cap;
-- `played_days` nil (or negative) means played episodes are kept.
function Library:retention()
    local stored = type(self.data.settings) == "table"
        and type(self.data.settings.retention) == "table"
        and self.data.settings.retention or {}
    local function whole(value, fallback)
        value = tonumber(value)
        if not value or value ~= value or value < 0 or value > 1e6 then return fallback end
        return math.floor(value)
    end
    local played_days = stored.played_days
    if played_days == false or (tonumber(played_days) or 0) < 0 then
        played_days = nil
    else
        played_days = whole(played_days, RETENTION_DEFAULTS.played_days)
    end
    return {
        enabled = stored.enabled == true,
        keep_latest = whole(stored.keep_latest, RETENTION_DEFAULTS.keep_latest),
        played_days = played_days,
    }
end

--- Changes retention settings. Takes any of enabled, keep_latest and
-- played_days; `played_days = false` keeps played episodes for good.
function Library:set_retention(changes)
    if type(self.data.settings) ~= "table" then self.data.settings = {} end
    local current = self:retention()
    for key, value in pairs(changes) do current[key] = value end
    if current.played_days == nil then current.played_days = false end
    self.data.settings.retention = current
    return self:retention()
end

--- The default playback speed for every show without one of its own, 1x
-- unless set. A saved value that is not a usable rate reads as 1x.
function Library:default_speed()
    local playback = type(self.data.settings) == "table" and self.data.settings.playback
    return type(playback) == "table" and Speed.normalize(playback.speed) or Speed.DEFAULT
end

--- Sets the default speed; returns the rate stored, or nil (and stores
-- nothing) for one that is not usable.
function Library:set_default_speed(rate)
    rate = Speed.normalize(rate)
    if not rate then return nil end
    if type(self.data.settings) ~= "table" then self.data.settings = {} end
    local playback = self.data.settings.playback
    if type(playback) ~= "table" then
        playback = {}
        self.data.settings.playback = playback
    end
    playback.speed = rate
    return rate
end

--- The speed a show remembers, or nil when it has none of its own (or its
-- saved one is not usable). Kept on the subscription, so it follows a
-- permanent redirect and goes with an unsubscribe.
function Library:show_speed(feed_url)
    local subscription = feed_url and self:find(self:current_feed_url(feed_url))
    return subscription and Speed.normalize(subscription.speed) or nil
end

--- The speed an episode of `feed_url` plays at: the show's own, else the
-- default.
function Library:speed_for(feed_url)
    return self:show_speed(feed_url) or self:default_speed()
end

--- Remembers `rate` for a show; nil forgets it, so the show follows the
-- default again. Returns false for a feed that is not subscribed, or a rate
-- that is not usable.
function Library:set_show_speed(feed_url, rate)
    local subscription = feed_url and self:find(self:current_feed_url(feed_url))
    if not subscription then return false end
    if rate == nil then
        subscription.speed = nil
        return true
    end
    rate = Speed.normalize(rate)
    if not rate then return false end
    subscription.speed = rate
    return true
end

--- A finite number, or nil: the library file is hand-editable, and NaN or inf
-- must not reach a comparison or the screen.
local function finite(value)
    if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
        return nil
    end
    return value
end

Library.finite = finite

local MAX_TITLE_BYTES = 300
local TRANSCRIPT_KINDS = { srt = true, vtt = true, html = true, json = true, text = true }

--- `text` cut to at most `limit` bytes without splitting a UTF-8 character.
local function cap_bytes(text, limit)
    if #text <= limit then return text end
    local cut = limit
    while cut > 1 and (text:byte(cut + 1) or 0) >= 0x80 and text:byte(cut + 1) < 0xC0 do
        cut = cut - 1
    end
    return text:sub(1, cut)
end

local function http_url(value)
    return type(value) == "string" and #value <= 4096 and value:match("^https?://[^/%s]") ~= nil
        and not value:find("[%c ]")
end

local function short_string(value, limit)
    if type(value) ~= "string" or value == "" or #value > limit then return nil end
    return value
end

--- Just enough of an episode to list, play, download or queue it with the feed
-- out of reach, checked field by field: what this returns is stored in the
-- library file and read back from it. Show notes are left out on purpose.
-- Returns nil when there is no usable guid, feed or audio URL.
function Library.slim_episode(episode, feed_url)
    if type(episode) ~= "table" then return nil end
    feed_url = feed_url or episode.feed_url
    local guid = short_string(episode.guid, 2048)
    if not guid or not short_string(feed_url, 4096) or not http_url(episode.url) then return nil end
    local title = type(episode.title) == "string" and episode.title or ""
    -- Valid UTF-8 without control characters, as the parser's own titles are
    -- not guaranteed to be.
    local Xml = require("feed.xml")
    title = cap_bytes(Xml.valid_utf8(title:sub(1, 4 * MAX_TITLE_BYTES)):gsub("%c", " "), MAX_TITLE_BYTES)
    if not title:find("%S") then title = "(untitled episode)" end
    local slim = {
        guid = guid,
        feed_url = feed_url,
        url = episode.url,
        title = title,
        published = finite(episode.published),
        duration = finite(episode.duration),
        size = finite(episode.size),
    }
    if type(episode.ext) == "string" and #episode.ext <= 5 and episode.ext:match("^%w+$") then
        slim.ext = episode.ext
    end
    if slim.duration and slim.duration < 0 then slim.duration = nil end
    if slim.size and slim.size < 0 then slim.size = nil end
    local chapters = episode.chapters
    if type(chapters) == "table" and http_url(chapters.url) then
        slim.chapters = { url = chapters.url, type = short_string(chapters.type, 200) }
    end
    -- A book of several files: each one, in order. One that cannot be used
    -- makes the book unusable (every position after it would be wrong).
    if episode.tracks ~= nil then
        local tracks = type(episode.tracks) == "table" and episode.tracks or {}
        if #tracks < 1 or #tracks > 2000 then return nil end
        slim.tracks = {}
        for index, track in ipairs(tracks) do
            local duration = type(track) == "table" and finite(track.duration)
            if not duration or duration <= 0 or not http_url(track.url) then return nil end
            local size = finite(track.size)
            local ext = type(track.ext) == "string" and #track.ext <= 5 and track.ext:match("^%w+$") or nil
            slim.tracks[index] = { url = track.url, duration = duration, size = size and size >= 0 and size or nil,
                ext = ext }
        end
    end
    -- A book's chapters, which come with it rather than from a URL.
    if type(episode.chapter_list) == "table" then
        slim.chapter_list = require("feed.chapters").normalize(episode.chapter_list)
    end
    local transcript = episode.transcript
    if type(transcript) == "table" and http_url(transcript.url)
        and TRANSCRIPT_KINDS[transcript.kind] then
        slim.transcript = {
            url = transcript.url,
            kind = transcript.kind,
            type = short_string(transcript.type, 200),
            language = short_string(transcript.language, 50),
        }
    end
    return slim
end

--- Auto-refresh defaults: off, and when switched on, at most every six hours,
-- listing up to three new episodes of each show.
local AUTO_REFRESH_DEFAULTS = { enabled = false, interval_hours = 6, per_show = 3 }

Library.AUTO_REFRESH_DEFAULTS = AUTO_REFRESH_DEFAULTS
Library.AUTO_REFRESH_LIMITS = { interval_hours = { 1, 168 }, per_show = { 1, 50 } }

--- The auto-refresh settings, defaults filled in and out-of-range values
-- replaced: `enabled`, `interval_hours`, `per_show`, and `last_run`, when the
-- last automatic refresh finished (nil if never).
function Library:auto_refresh()
    local stored = type(self.data.settings) == "table"
        and type(self.data.settings.auto_refresh) == "table"
        and self.data.settings.auto_refresh or {}
    local function whole(key)
        local value = finite(stored[key])
        local limits = Library.AUTO_REFRESH_LIMITS[key]
        if not value or value < limits[1] or value > limits[2] then
            return AUTO_REFRESH_DEFAULTS[key]
        end
        return math.floor(value)
    end
    return {
        enabled = stored.enabled == true,
        interval_hours = whole("interval_hours"),
        per_show = whole("per_show"),
        last_run = finite(stored.last_run),
    }
end

--- Changes auto-refresh settings: any of enabled, interval_hours, per_show and
-- last_run.
function Library:set_auto_refresh(changes)
    if type(self.data.settings) ~= "table" then self.data.settings = {} end
    local current = self:auto_refresh()
    for key, value in pairs(changes) do current[key] = value end
    self.data.settings.auto_refresh = current
    return self:auto_refresh()
end

--- The new episodes auto-refresh found for one show, newest first, each
-- checked as `Library.slim_episode` checks it, played ones left out. With no
-- `feed_url`, every subscribed show's, newest first across shows.
function Library:new_episodes(feed_url)
    local inbox = self.data.new_episodes
    if type(inbox) ~= "table" then return {} end
    local cap = self:auto_refresh().per_show
    local out = {}
    local function collect(url)
        local list = inbox[url]
        if type(list) ~= "table" then return end
        local seen, count = {}, 0
        for _, entry in ipairs(list) do
            -- The cap applies to what was listed before it was lowered, too.
            if count >= cap then break end
            local slim = Library.slim_episode(entry, url)
            if slim and slim.feed_url == url and not seen[slim.guid] and not self:is_played(slim) then
                seen[slim.guid] = true
                count = count + 1
                out[#out + 1] = slim
            end
        end
    end
    if feed_url then
        collect(feed_url)
        return out
    end
    for _, subscription in ipairs(self.data.subscriptions) do collect(subscription.url) end
    -- Stable: equal dates keep their show's order.
    for index, entry in ipairs(out) do entry.order = index end
    table.sort(out, function(a, b)
        local a_time, b_time = a.published or 0, b.published or 0
        if a_time ~= b_time then return a_time > b_time end
        return a.order < b.order
    end)
    for _, entry in ipairs(out) do entry.order = nil end
    return out
end

--- How many new episodes there are, for one show or for all.
function Library:new_count(feed_url)
    return #self:new_episodes(feed_url)
end

--- Replaces a show's new episodes with `list` (slim episodes).
function Library:set_new_episodes(feed_url, list)
    if type(self.data.new_episodes) ~= "table" then self.data.new_episodes = {} end
    self.data.new_episodes[feed_url] = (list and #list > 0) and list or nil
end

--- Takes one episode off the new list.
function Library:dismiss_new(episode)
    local inbox = self.data.new_episodes
    local feed_url = episode and episode.feed_url
    if type(inbox) ~= "table" or type(feed_url) ~= "string" then return end
    local kept = {}
    for _, entry in ipairs(self:new_episodes(feed_url)) do
        if entry.guid ~= episode.guid then kept[#kept + 1] = entry end
    end
    self:set_new_episodes(feed_url, kept)
end

--- Empties the new list, for every show.
function Library:clear_new()
    self.data.new_episodes = nil
end

return Library

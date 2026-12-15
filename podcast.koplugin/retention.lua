--[[--
Retention: deleting downloads the user no longer needs, so an e-reader's few
gigabytes are not quietly filled by a daily show.

Off by default. When on, two rules apply to each subscribed show:

  * **Played, after a grace period.** A played episode is deleted `played_days`
    days after it was marked played (0 deletes it at the next sweep). An
    episode marked played before retention existed has no date; the first
    sweep that sees it starts its grace period instead of deleting it (with
    a grace of 0, it goes).
  * **Keep the latest N.** A show keeps at most `keep_latest` downloads (0 is
    no cap). Over it, the downloads past the newest N are deleted oldest
    first.
  * **A fresh download does not count toward N.** A download never started
    (not played, no saved position) is *fresh* for FRESH_DAYS after it was
    downloaded, and while fresh it is neither counted nor deleted. So a queue
    run that brings more episodes of a show than N keeps all of them until
    you have had a week to play them; after that each counts like any other
    download, and the cap deletes the oldest. Starting one ends its freshness
    at once: it counts from then on, under the partly played rule below.

And the policy that decides what is safe:

  * **The episode playing now is never deleted,** by either rule, and nor
    is an episode in the download queue -- waiting, or downloaded by the
    queue run still in progress (`Queue.protected`).
  * **A partly played episode is never deleted by the grace rule,** which only
    takes played ones.
  * **Past the cap, a partly played episode goes only if it is the oldest
    download the show has left.** Anything older that survives -- the episode
    playing now, a fresh download, or another partly played one -- protects
    it. So the cap gives up the episode you abandoned last spring, but not the
    one you paused yesterday while an older one is still playing.
  * **A fresh download is never deleted,** by either rule: the played rule
    only takes played episodes, and the cap does not count it.
  * Only finished downloads count. A download in progress has no recorded
    path yet, so it is neither counted nor touched.
  * Only subscribed shows are swept: unsubscribing promises that downloads are
    left on the device.
  * **Nothing outside the download folder is ever deleted,** whatever the
    library file says a download's path is (`Library:in_download_dir`). The
    deletion itself is `Library:forget_download`, which also keeps a file that
    another episode still records as its own (see `Library:episode_path`).

"Latest" is by download time, not publication date: an old episode you have
just chosen to download is one you mean to listen to, and ranking it by its
date would make it the first thing the cap deletes. A download time more than
FRESH_DAYS in the future (a clock that was wrong) is not fresh, so a bad clock
cannot pin a download for good.

Why freshness rather than ranking played episodes first: the cap's job is
storage, and what it must never do is delete an episode before you could play
it. Fresh downloads stepping outside the count does exactly that and nothing
more. Making played or started episodes go first instead would delete the
episode you are halfway through whenever a batch of new ones arrived.

Sweeps run after a download finishes, after "Refresh all", when the podcast
list opens, and from "Clean up now". None of them needs the network.
]]

local Retention = {}

local DAY = 24 * 60 * 60

--- Days a download stays fresh (see above): never counted by the cap, never
-- deleted, until it is started or this long has passed since it was downloaded.
Retention.FRESH_DAYS = 7

local function partly_played(state)
    return not state.played and (tonumber(state.position) or 0) > 0
end

--- The order a show's downloads are kept in: most recently downloaded first,
-- ties broken by guid so a plan is the same on every run.
local function newer(a, b)
    if a.time ~= b.time then return a.time > b.time end
    return a.guid < b.guid
end

--- A finite number, or `fallback`: a hand-edited library can hold anything.
local function number_or(value, fallback)
    value = tonumber(value)
    if not value or value ~= value or value == math.huge or value == -math.huge then
        return fallback
    end
    return value
end

--- Whether a download is fresh: never started, and downloaded less than
-- FRESH_DAYS ago (or less than that far in the future, for a clock that has
-- since gone back a little). `time` is its download time, already finite.
function Retention.is_fresh(state, time, now)
    if state.played or partly_played(state) then return false end
    local window = Retention.FRESH_DAYS * DAY
    return time > now - window and time < now + window
end

--- Works out what a sweep would delete, without deleting anything.
--
-- `opts.settings` overrides the library's own (used by "Clean up now" and
-- tests); `opts.now` is the clock; `opts.playing` is the episode playing now
-- (its feed_url and guid) and `opts.playing_path` the file the player has
-- open; `opts.protected` is a set of "feed_url\0guid" keys never to delete,
-- by default the download queue's (`Queue.protected`). Returns `deletions`, a
-- list of { feed_url, guid, state, reason } with
-- reason "played" or "cap", and `stamps`, the played episodes whose grace
-- period starts now.
function Retention.plan(library, opts)
    opts = opts or {}
    local settings = opts.settings or library:retention()
    local now = opts.now or os.time()
    local deletions, stamps = {}, {}
    if not settings.enabled then return deletions, stamps end

    local keep = math.max(0, math.floor(number_or(settings.keep_latest, 0)))
    local grace = settings.played_days and number_or(settings.played_days, nil)
    local playing = opts.playing
    local playing_path = opts.playing_path
    local protected = opts.protected or require("queue").protected(library)

    -- "Playing" stands for everything that must stay: the episode playing,
    -- and the queue's.
    local function is_playing(feed_url, guid, state)
        if protected[feed_url .. "\0" .. guid] then return true end
        if playing_path and state.path == playing_path then return true end
        return playing ~= nil and playing.guid == guid
            and (playing.feed_url == nil or playing.feed_url == feed_url)
    end

    local by_feed = library.data.episodes_by_feed or {}
    for _, subscription in ipairs(library:subscriptions()) do
        local feed_url = subscription.url
        local states = by_feed[feed_url]
        local downloads = {}
        if type(states) == "table" then
            for guid, state in pairs(states) do
                if type(guid) == "string" and type(state) == "table"
                    and type(state.path) == "string" and library:in_download_dir(state.path) then
                    downloads[#downloads + 1] = {
                        guid = guid,
                        state = state,
                        time = number_or(state.downloaded_at, 0),
                        playing = is_playing(feed_url, guid, state),
                    }
                end
            end
        end
        table.sort(downloads, newer)

        local remaining = {}
        for _, download in ipairs(downloads) do
            local state = download.state
            local deleted = false
            if grace and state.played == true and not download.playing then
                local played_at = number_or(state.played_at, nil)
                if not played_at and grace > 0 then
                    stamps[#stamps + 1] = { feed_url = feed_url, guid = download.guid, state = state }
                elseif not played_at or now - played_at >= grace * DAY then
                    deletions[#deletions + 1] = {
                        feed_url = feed_url, guid = download.guid, state = state, reason = "played",
                    }
                    deleted = true
                end
            end
            if not deleted then remaining[#remaining + 1] = download end
        end

        -- The cap counts every download but the fresh ones, newest first.
        local counted = 0
        for _, download in ipairs(remaining) do
            if Retention.is_fresh(download.state, download.time, now) then
                download.fresh = true
            else
                counted = counted + 1
                download.rank = counted
            end
        end
        if keep > 0 and counted > keep then
            -- Oldest first, so that whether anything older survives is known
            -- by the time a partly played download is reached.
            local older_survivor = false
            for index = #remaining, 1, -1 do
                local download = remaining[index]
                if download.playing or download.fresh or download.rank <= keep
                    or (partly_played(download.state) and older_survivor) then
                    older_survivor = true
                else
                    deletions[#deletions + 1] = {
                        feed_url = feed_url, guid = download.guid,
                        state = download.state, reason = "cap",
                    }
                end
            end
        end
    end
    return deletions, stamps
end

--- Plans and deletes. Returns { deleted = { ... }, bytes = freed }; the caller
-- saves the library when anything was deleted or stamped (`changed`).
function Retention.sweep(library, opts)
    opts = opts or {}
    local deletions, stamps = Retention.plan(library, opts)
    local now = opts.now or os.time()
    for _, stamp in ipairs(stamps) do stamp.state.played_at = now end

    local deleted, bytes = {}, 0
    for _, deletion in ipairs(deletions) do
        -- Checked again at the point of deletion, not only when planning.
        if library:in_download_dir(deletion.state.path) then
            bytes = bytes + math.max(0, number_or(deletion.state.size, 0))
            library:forget_download({ feed_url = deletion.feed_url, guid = deletion.guid })
            deleted[#deleted + 1] = deletion
        end
    end
    return { deleted = deleted, bytes = bytes, changed = #deleted > 0 or #stamps > 0 }
end

return Retention

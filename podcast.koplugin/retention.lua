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

And the policy that decides what is safe:

  * **The episode playing now is never deleted,** by either rule, and nor
    is an episode in the download queue -- waiting, or downloaded by the
    queue run still in progress (`Queue.protected`).
  * **A partly played episode is never deleted by the grace rule,** which only
    takes played ones.
  * **Past the cap, a partly played episode goes only if it is the oldest
    download the show has left.** Anything older that survives -- the episode
    playing now, or another partly played one -- protects it. So the cap gives
    up the episode you abandoned last spring, but not the one you paused
    yesterday while an older one is still playing.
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
date would make it the first thing the cap deletes.

Sweeps run after a download finishes, after "Refresh all", when the podcast
list opens, and from "Clean up now". None of them needs the network.
]]

local Retention = {}

local DAY = 24 * 60 * 60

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

        if keep > 0 and #remaining > keep then
            -- Oldest first through the downloads past the newest `keep`.
            local older_survivor = false
            for index = #remaining, keep + 1, -1 do
                local download = remaining[index]
                if download.playing or (partly_played(download.state) and older_survivor) then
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

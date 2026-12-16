--[[--
Listening progress shared with Audiobookshelf: the rule for whose place wins,
and the queue of updates still to send.

**The queue.** Every time the place in an Audiobookshelf episode changes here
(a save while playing, a pause, a stop, Mark played), `note` records it in
`library.data.abs_progress`, one entry per episode, the latest winning. It is
saved with the library, so an update made offline -- on a train, or with the
Wi-Fi off to save the battery -- waits there until the next connection, and
`flush` sends it then. An entry leaves the queue once the server has it, or
once the server has said it never will (the episode is gone, or not this
account's): only a network error, a server error or a lost sign-in keep it.

**Whose place wins.** The newer one, by Audiobookshelf's `lastUpdate`. To keep
a wrong clock on the reader from throwing away a place, the clocks are only
compared when both sides changed: each episode remembers the server's
`lastUpdate` from the last time the two agreed (`abs_seen`, the server's own
clock). If the server's has not moved since then, the change here is the
newer one, whatever the reader's clock says; if nothing changed here, the
server's is; only when both changed are the server's `lastUpdate` and the
time of the change here compared. See `Progress.resolve`.

**Books** go through the same queue and the same rule. A book is one
"episode" whose id is its item's (abs/client.lua), so its key is
"<item id>/<item id>", and it is read and sent at `/api/me/progress/<item
id>`, without an episode id; the server's progress for it has a null
`episodeId`.

Episode state gains two fields: `abs_at`, when the place last changed here
(this device's clock), and `abs_seen` (the server's).

Everything here is plain data in and out, so `flush` can run in a forked
child and hand its results back to the parent, which applies them
(`Progress.apply_results`), checking each entry against the queue as it is by
then: a place noted while the flush ran is newer and stays queued.
]]

local Client = require("abs.client")

local Progress = {}

--- At most this many episodes wait to be sent; the oldest go first.
Progress.MAX_PENDING = 500

--- How many server progress entries a pull reads.
Progress.MAX_PULLED = 5000

local function finite(value)
    value = tonumber(value)
    if value == nil or value ~= value or value == math.huge or value == -math.huge then return nil end
    return value
end

local function non_negative(value, limit)
    value = finite(value)
    if value == nil or value < 0 or value > (limit or 1e12) then return nil end
    return value
end

--- The queue key for an episode: "<item id>/<episode id>".
function Progress.key(item_id, episode_id)
    return tostring(item_id) .. "/" .. tostring(episode_id)
end

--- The item and episode ids of an Audiobookshelf episode, or nil for any
-- other (an RSS episode, or one whose ids are not plain).
function Progress.ids(episode)
    if type(episode) ~= "table" or not Client.is_abs(episode) then return nil end
    local item_id = Client.item_of(episode.feed_url)
    local episode_id = episode.guid
    if not item_id or not Client.valid_id(item_id) or not Client.valid_id(episode_id) then return nil end
    return item_id, episode_id
end

-- One saved queue entry, checked; nil when it is not one.
local function checked_entry(key, entry)
    if type(key) ~= "string" or type(entry) ~= "table" then return nil end
    local item_id, episode_id = entry.item, entry.episode
    if not Client.valid_id(item_id) or not Client.valid_id(episode_id) then return nil end
    if key ~= Progress.key(item_id, episode_id) then return nil end
    local at = non_negative(entry.at)
    if not at then return nil end
    local position = non_negative(entry.position, 1e7) or 0
    return {
        item = item_id,
        episode = episode_id,
        position = math.floor(position),
        duration = non_negative(entry.duration, 1e7),
        finished = entry.finished == true or nil,
        at = math.floor(at),
    }
end

--- The queue, checked: entries that are not well-formed are dropped, and the
-- library's copy is replaced by the checked one. A map of key → entry.
function Progress.pending(library)
    local stored = library.data.abs_progress
    local out, count = {}, 0
    if type(stored) == "table" then
        for key, entry in pairs(stored) do
            local clean = checked_entry(key, entry)
            if clean then
                out[key] = clean
                count = count + 1
            end
        end
    end
    -- Over the cap: the oldest go.
    while count > Progress.MAX_PENDING do
        local oldest_key, oldest_at
        for key, entry in pairs(out) do
            if not oldest_at or entry.at < oldest_at or (entry.at == oldest_at and key < oldest_key) then
                oldest_key, oldest_at = key, entry.at
            end
        end
        out[oldest_key] = nil
        count = count - 1
    end
    -- Not written at all when empty, so a library that never met
    -- Audiobookshelf does not grow the field.
    library.data.abs_progress = next(out) ~= nil and out or nil
    return out
end

--- The queue as a list, oldest first.
function Progress.entries(library)
    local list = {}
    for _key, entry in pairs(Progress.pending(library)) do list[#list + 1] = entry end
    table.sort(list, function(a, b)
        if a.at ~= b.at then return a.at < b.at end
        return Progress.key(a.item, a.episode) < Progress.key(b.item, b.episode)
    end)
    return list
end

function Progress.count(library)
    local count = 0
    for _ in pairs(Progress.pending(library)) do count = count + 1 end
    return count
end

-- The library's state table for a queued entry's episode.
local function state_of(library, item_id, episode_id)
    return library:episode{ feed_url = Client.feed_url(item_id), guid = episode_id }
end

--- Records the place in `episode` as changed here at `now`, and queues it.
-- Does nothing for an episode that is not from Audiobookshelf. Returns the
-- queued entry, or nil.
function Progress.note(library, episode, now)
    local item_id, episode_id = Progress.ids(episode)
    if not item_id then return nil end
    now = math.floor(finite(now) or os.time())
    local state = library:episode(episode)
    state.abs_at = now
    local pending = Progress.pending(library)
    local entry = {
        item = item_id,
        episode = episode_id,
        position = math.floor(non_negative(state.position, 1e7) or 0),
        duration = non_negative(episode.duration, 1e7),
        finished = state.played == true or nil,
        at = now,
    }
    pending[Progress.key(item_id, episode_id)] = entry
    library.data.abs_progress = pending
    Progress.pending(library)
    return entry
end

--- One progress object from the server, checked: { item, episode, position,
-- duration, finished, at } with `at` its `lastUpdate` in seconds (with the
-- milliseconds as a fraction), or nil. A book's (no `episodeId`) has the
-- item id as its episode.
function Progress.parse(data)
    if type(data) ~= "table" then return nil end
    local item_id, episode_id = data.libraryItemId, data.episodeId
    if episode_id == nil then episode_id = item_id end
    if not Client.valid_id(item_id) or not Client.valid_id(episode_id) then return nil end
    local last = non_negative(data.lastUpdate, 1e15)
    if not last or last <= 0 then return nil end
    local duration = non_negative(data.duration, 1e7)
    local position = non_negative(data.currentTime, 1e7) or 0
    if duration and duration > 0 then position = math.min(position, duration) end
    return {
        item = item_id,
        episode = episode_id,
        position = math.floor(position),
        duration = duration,
        finished = data.isFinished == true or nil,
        -- Seconds, keeping the milliseconds: two updates in one second are
        -- still two.
        at = last / 1000,
    }
end

--- The server's progress for one show (`GET /api/me/progress`), checked: a
-- map of episode id → progress. Entries for other items, or that do not
-- parse, are left out.
function Progress.parse_list(data, item_id)
    local out = {}
    local list = type(data) == "table" and data.mediaProgress
    if type(list) ~= "table" then return out end
    for index, raw in ipairs(list) do
        if index > Progress.MAX_PULLED then break end
        local parsed = Progress.parse(raw)
        if parsed and parsed.item == item_id then
            local existing = out[parsed.episode]
            if not existing or parsed.at > existing.at then out[parsed.episode] = parsed end
        end
    end
    return out
end

--- The server's progress for every book (`GET /api/me/progress`), checked:
-- a map of item id → progress. Podcast episodes are left out.
function Progress.parse_books(data)
    local out = {}
    local list = type(data) == "table" and data.mediaProgress
    if type(list) ~= "table" then return out end
    for index, raw in ipairs(list) do
        if index > Progress.MAX_PULLED then break end
        local parsed = Progress.parse(raw)
        if parsed and parsed.item == parsed.episode then
            local existing = out[parsed.item]
            if not existing or parsed.at > existing.at then out[parsed.item] = parsed end
        end
    end
    return out
end

--- Whose place wins. `here` is this device's: { at = when it changed here,
-- pending = whether that change is still to send }, `seen` the server's
-- `lastUpdate` (seconds) when the two last agreed, and `server` the server's
-- progress or nil. Returns "server" (take the server's place), "local" (send
-- the place here), or "same" (nothing to do).
function Progress.resolve(here, seen, server)
    here = here or {}
    if not server then return here.pending and "local" or "same" end
    local server_moved = not seen or server.at > seen
    if not server_moved then return here.pending and "local" or "same" end
    if not here.pending then return "server" end
    -- Both changed since they last agreed: the newer one.
    if (tonumber(here.at) or 0) > server.at then return "local" end
    return "server"
end

--- Takes the server's place for `episode` (finished, or a position), and
-- remembers its `lastUpdate` as agreed. Returns whether anything changed
-- what the list shows.
function Progress.adopt(library, episode, server)
    local state = library:episode(episode)
    local changed
    if server.finished then
        changed = state.played ~= true or state.position ~= nil
        if not state.played then state.played_at = server.at end
        state.played = true
        state.position = nil
    else
        local position = server.position > 0 and server.position or nil
        changed = state.played == true or state.position ~= position
        state.played = nil
        state.played_at = nil
        state.position = position
    end
    state.abs_seen = server.at
    state.abs_at = math.max(tonumber(state.abs_at) or 0, server.at)
    return changed
end

--- Applies a pull: the server's progress for `episodes` (a map of episode
-- id → progress), by `resolve`. An episode for which `skip(episode)` is true
-- (the one playing) is left alone. Returns how many places changed.
function Progress.apply_pulled(library, episodes, by_episode, skip)
    local pending = Progress.pending(library)
    local changed = 0
    for _index, episode in ipairs(episodes or {}) do
        local item_id, episode_id = Progress.ids(episode)
        local server = item_id and by_episode[episode_id]
        if server and not (skip and skip(episode)) then
            local key = Progress.key(item_id, episode_id)
            local state = library:episode(episode)
            local queued = pending[key]
            local verdict = Progress.resolve({ at = queued and queued.at or state.abs_at, pending = queued ~= nil },
                tonumber(state.abs_seen), server)
            if verdict == "server" then
                if Progress.adopt(library, episode, server) then changed = changed + 1 end
                pending[key] = nil
            end
        end
    end
    Progress.pending(library)
    return changed
end

--- The PATCH body for a queued entry.
function Progress.body(entry)
    if entry.finished then
        local body = { isFinished = true }
        if entry.duration and entry.duration > 0 then body.duration = entry.duration end
        return body
    end
    local body = { isFinished = false, currentTime = entry.position }
    if entry.duration and entry.duration > 0 then
        body.duration = entry.duration
        body.progress = math.min(1, entry.position / entry.duration)
    end
    return body
end

-- Errors after which the rest of the queue would fail the same way.
local STOP_KINDS = { network = true, signed_out = true, redirect = true, rate_limited = true }
-- Answers that mean the server will never take this entry.
local DROP_KINDS = { not_found = true, denied = true, rejected = true }

local function path_of(entry)
    -- A book: no episode id.
    if entry.episode == entry.item then return "/api/me/progress/" .. entry.item end
    return "/api/me/progress/" .. entry.item .. "/" .. entry.episode
end

--- The server's progress for one episode: the progress, or false when it has
-- none, or nil, err, kind.
function Progress.fetch(client, item_id, episode_id)
    if not Client.valid_id(item_id) or not Client.valid_id(episode_id) then return nil, "not an id", "not_found" end
    local data, err, kind = client:request("GET", path_of{ item = item_id, episode = episode_id })
    if data == nil then
        if kind == "not_found" then return false end
        return nil, err, kind
    end
    local parsed = Progress.parse(data)
    if not parsed then return nil, "the server's answer could not be read", "garbled" end
    return parsed
end

--- The server's progress for every episode of a show: a map of episode id →
-- progress, or nil, err, kind. (For a book, the one entry is under its own
-- id.)
function Progress.fetch_show(client, item_id)
    local data, err, kind = client:request("GET", "/api/me/progress")
    if data == nil then return nil, err, kind end
    return Progress.parse_list(data, item_id)
end

--- The server's progress for every book: a map of item id → progress, or
-- nil, err, kind.
function Progress.fetch_books(client)
    local data, err, kind = client:request("GET", "/api/me/progress")
    if data == nil then return nil, err, kind end
    return Progress.parse_books(data)
end

local function patch(client, entry, body)
    local ok, err, kind = client:request("PATCH", path_of(entry), { json = body, raw = true })
    if ok == nil and kind == "server" and tostring(err):find("HTTP 400", 1, true) then kind = "rejected" end
    return ok, err, kind
end

--- Sends the queued `entries` (a list, as `Progress.entries` gives it) with
-- `client`, by `resolve` against what the server has. Runs in a child: returns
-- a list of plain results, one per entry it got to, each { key, at, action }
-- with action "sent" (and `seen`, the server's new lastUpdate, when it could
-- be read back), "server" (and `server`: the server's is newer), "drop" or
-- "keep" (and `err`). Stops at an error the rest would hit too.
function Progress.flush(client, entries, seen_by_key)
    local results = {}
    seen_by_key = seen_by_key or {}
    for _index, entry in ipairs(entries) do
        local key = Progress.key(entry.item, entry.episode)
        local result = { key = key, at = entry.at }
        results[#results + 1] = result
        local server, err, kind = Progress.fetch(client, entry.item, entry.episode)
        if server == nil then
            result.action = DROP_KINDS[kind] and "drop" or "keep"
            result.err = err
            if STOP_KINDS[kind] then break end
        elseif Progress.resolve({ at = entry.at, pending = true }, seen_by_key[key], server or nil) == "server" then
            result.action, result.server = "server", server
        else
            local ok, patch_err, patch_kind = true, nil, nil
            -- Unfinishing resets the place on the server: say so first, then
            -- send the place.
            if server and server.finished and not entry.finished then
                ok, patch_err, patch_kind = patch(client, entry, { isFinished = false })
            end
            if ok ~= nil then ok, patch_err, patch_kind = patch(client, entry, Progress.body(entry)) end
            if ok == nil then
                result.action = DROP_KINDS[patch_kind] and "drop" or "keep"
                result.err = patch_err
                if STOP_KINDS[patch_kind] then break end
            else
                result.action = "sent"
                local after = Progress.fetch(client, entry.item, entry.episode)
                if after then result.seen = after.at end
            end
        end
    end
    return results
end

--- Applies `flush`'s results in the parent. An entry noted again while the
-- flush ran (its `at` moved) stays queued. `skip(episode)` as for
-- `apply_pulled`. Returns { sent, dropped, kept, adopted, changed }.
function Progress.apply_results(library, results, skip)
    local pending = Progress.pending(library)
    local summary = { sent = 0, dropped = 0, kept = 0, adopted = 0, changed = 0 }
    for _index, result in ipairs(type(results) == "table" and results or {}) do
        local entry = type(result) == "table" and type(result.key) == "string" and pending[result.key]
        local same = entry and entry.at == result.at
        if not entry then
            -- Gone already (signed out, say): nothing to do.
        elseif result.action == "keep" then
            summary.kept = summary.kept + 1
        elseif not same then
            -- Noted again while the flush ran: the newer stays for next time.
            summary.kept = summary.kept + 1
        else
            local episode = { feed_url = Client.feed_url(entry.item), guid = entry.episode }
            local state = state_of(library, entry.item, entry.episode)
            if result.action == "sent" then
                pending[result.key] = nil
                local seen = non_negative(result.seen, 1e13)
                if seen then state.abs_seen = seen end
                summary.sent = summary.sent + 1
            elseif result.action == "server" then
                local server = Progress.parse_checked(result.server)
                pending[result.key] = nil
                if server and server.item == entry.item and server.episode == entry.episode
                    and not (skip and skip(episode)) then
                    if Progress.adopt(library, episode, server) then summary.changed = summary.changed + 1 end
                end
                summary.adopted = summary.adopted + 1
            elseif result.action == "drop" then
                pending[result.key] = nil
                summary.dropped = summary.dropped + 1
            end
        end
    end
    Progress.pending(library)
    return summary
end

--- A progress as `parse` returns it, passed back from a child, checked
-- again: nil when it is not one.
function Progress.parse_checked(value)
    if type(value) ~= "table" then return nil end
    if not Client.valid_id(value.item) or not Client.valid_id(value.episode) then return nil end
    local at = non_negative(value.at, 1e13)
    if not at then return nil end
    return {
        item = value.item,
        episode = value.episode,
        position = math.floor(non_negative(value.position, 1e7) or 0),
        duration = non_negative(value.duration, 1e7),
        finished = value.finished == true or nil,
        at = at,
    }
end

return Progress

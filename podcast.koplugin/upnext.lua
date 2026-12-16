--[[--
Up next: the episodes to play after the one playing, in order.

The download queue (queue.lua) is about getting audio onto the device; this
is about what plays when an episode ends. On an e-reader the episode usually
ends with the book open and now playing closed, so the useful thing is for
the next one to start by itself rather than leave the reader in silence.

  * **Adding.** An episode's actions offer "Play next" (to the front) and
    "Add to up next" (to the end), or "Remove from up next" once it is there.
    Any show, RSS or Audiobookshelf, and a book as well as an episode.
  * **Advancing.** When the episode playing runs to its end
    (`UpNext.ran_to_end`), it is marked played and the first episode here
    that can play starts, from its saved place: a download plays offline, a
    stream needs the network. One that cannot play right now stays where it
    is, so going offline does not empty the list. Starting an episode any
    other way also takes it out of up next.
  * **Never on a stop.** A stop by hand, the sleep timer, a stream that drops
    and an error all leave the list alone. A sleep timer set to the end of the
    chapter or episode holds the end too: that is the moment it was set for.
    A timer of N minutes does not: it keeps running into the next episode.
  * **It survives restarts.** The list is part of the library file, and like
    the download queue it is checked entry by entry when it is read back
    (`UpNext.normalize`): an entry that is not usable, a duplicate, or
    anything past MAX_ENTRIES is dropped, and a value that is not a list at
    all reads as an empty one, so a hand-edited or half-written file never
    stops playback.

Each entry is a slim episode (Library.slim_episode), so it plays with the
feed out of reach: an Audiobookshelf episode keeps its stream URL, and gets
its sign-in when it starts.
]]

local Library = require("library")

local UpNext = {}

UpNext.MAX_ENTRIES = 50
--- Media seconds from the end within which an episode that stops on its own
-- has run to its end: the last minute, which the library already counts as
-- played (Library:set_position), or a tenth of a short episode, but never
-- under END_MIN_TOLERANCE, since the last position seen can be a tick old.
UpNext.END_TOLERANCE = 60
UpNext.END_MIN_TOLERANCE = 10

local finite = Library.finite

local function key_of(feed_url, guid)
    return feed_url .. "\0" .. guid
end

UpNext.key = key_of

--- One stored entry, checked: a slim episode with `added_at`. nil when
-- unusable.
function UpNext.entry(raw)
    local entry = Library.slim_episode(raw)
    if not entry then return nil end
    entry.added_at = finite(raw.added_at) or 0
    return entry
end

--- A saved list, checked: entries that cannot be used dropped, duplicates
-- (same feed and guid) dropped after the first, at most MAX_ENTRIES.
function UpNext.normalize(raw)
    local out, seen = {}, {}
    if type(raw) ~= "table" then return out end
    for _, item in ipairs(raw) do
        if #out >= UpNext.MAX_ENTRIES then break end
        local entry = UpNext.entry(item)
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

--- Lists this module checked and stored, so reading the list again (once a
-- row, in a long episode list) does not check it all over again. Weak: a
-- list replaced, or read afresh from the file, is checked anew.
local checked = setmetatable({}, { __mode = "k" })

local function store(library, entries)
    if #entries > 0 then
        checked[entries] = true
        library.data.up_next = entries
    else
        library.data.up_next = nil
    end
end

--- The list, checked, and stored back in its checked form.
function UpNext.entries(library)
    local stored = library.data.up_next
    if stored ~= nil and checked[stored] then return stored end
    local entries = UpNext.normalize(stored)
    store(library, entries)
    return entries
end

function UpNext.count(library)
    return #UpNext.entries(library)
end

--- The index of `episode` in the list and its entry, or nil.
function UpNext.find(library, episode)
    if type(episode) ~= "table" or type(episode.feed_url) ~= "string"
        or type(episode.guid) ~= "string" then
        return nil
    end
    -- An episode table from before a permanent redirect has the old URL.
    local feed_url = library.current_feed_url and library:current_feed_url(episode.feed_url) or episode.feed_url
    for index, entry in ipairs(UpNext.entries(library)) do
        if entry.feed_url == feed_url and entry.guid == episode.guid then return index, entry end
    end
    return nil
end

function UpNext.contains(library, episode)
    return UpNext.find(library, episode) ~= nil
end

--- Adds `episode` at the end. Returns true, or false and why: "queued",
-- "full" or "invalid".
function UpNext.add(library, episode, now)
    local entry = Library.slim_episode(episode)
    if not entry then return false, "invalid" end
    -- An episode table from before a permanent redirect has the old URL.
    if library.current_feed_url then entry.feed_url = library:current_feed_url(entry.feed_url) end
    if UpNext.contains(library, entry) then return false, "queued" end
    local entries = UpNext.entries(library)
    if #entries >= UpNext.MAX_ENTRIES then return false, "full" end
    entry.added_at = now or os.time()
    entries[#entries + 1] = entry
    store(library, entries)
    return true
end

--- Puts `episode` first, adding it if it is not there. Returns true, or
-- false and why: "full" or "invalid".
function UpNext.play_next(library, episode, now)
    local index = UpNext.find(library, episode)
    if not index then
        local ok, why = UpNext.add(library, episode, now)
        if not ok then return false, why end
        index = #UpNext.entries(library)
    end
    UpNext.move(library, index, 1)
    return true
end

--- Takes the entry at `index` out. Returns it.
function UpNext.remove(library, index)
    local entries = UpNext.entries(library)
    local entry = entries[index]
    if not entry then return nil end
    table.remove(entries, index)
    store(library, entries)
    return entry
end

--- Takes `episode` out, if it is there. Returns the entry taken.
function UpNext.remove_episode(library, episode)
    local index = UpNext.find(library, episode)
    if index then return UpNext.remove(library, index) end
    return nil
end

--- Moves the entry at `from` to position `to` (clamped). Returns the new
-- index, or nil when there is no entry at `from`.
function UpNext.move(library, from, to)
    local entries = UpNext.entries(library)
    local entry = entries[from]
    if not entry then return nil end
    to = math.max(1, math.min(#entries, math.floor(tonumber(to) or from)))
    table.remove(entries, from)
    table.insert(entries, to, entry)
    store(library, entries)
    return to
end

function UpNext.clear(library)
    store(library, {})
end

--- The first entry for which `can_play(entry)` is true, and its index; nil
-- when there is none. The entries before it stay where they are.
function UpNext.first_playable(library, can_play)
    for index, entry in ipairs(UpNext.entries(library)) do
        if not can_play or can_play(entry) then return entry, index end
    end
    return nil
end

local function number(value)
    value = tonumber(value)
    if not value or value ~= value or value == math.huge or value == -math.huge then return nil end
    return value
end

--- Whether playback that just stopped ran to the end of the episode, as
-- opposed to being stopped. `state` and `status` are what the player
-- reported, `item` what it had open then (Player:stop() clears it first, so
-- a stop by hand or by the sleep timer has none), `last_elapsed` the last
-- position seen while it played and `duration` the episode's length.
--
-- mpv reports the end of a file as an "error" with no message (its end-file
-- reason is "eof", not "quit"), a book's last file as the same with the
-- position at the book's end (multitrack.lua), and a stream that drops or a
-- file cut short as an error with a message. The length has to be known:
-- without it, a stream that drops looks the same as one that ended.
function UpNext.ran_to_end(state, status, item, last_elapsed, duration)
    if item == nil then return false end
    if state ~= "stopped" and state ~= "error" then return false end
    status = type(status) == "table" and status or {}
    if state == "error" then
        local message = status.error
        if message ~= nil and message ~= "" then return false end
    end
    duration = number(duration)
    if not duration or duration <= 0 then return false end
    local elapsed = number(status.elapsed)
    local last = number(last_elapsed)
    if not elapsed or (last and last > elapsed) then elapsed = last end
    local tolerance = math.min(UpNext.END_TOLERANCE, math.max(UpNext.END_MIN_TOLERANCE, duration / 10))
    return elapsed ~= nil and elapsed >= duration - tolerance
end

return UpNext

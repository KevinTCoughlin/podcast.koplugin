--[[--
One timeline over several audio files.

An audiobook on Audiobookshelf is often many files -- a CD rip, an MP3 per
chapter -- that play as one book: one position, one duration, chapters that
run across the files. Everything above the player (the resume point, the
scrubber, chapters, the sleep timer, progress sync) works in that one
timeline, the *global* position; only the backend sees a file and an offset
into it.

A track is { url, duration, ... }. `Timeline.normalize` lays the tracks end
to end: each gets `start`, the sum of the durations before it, recomputed
here rather than taken from the server, so a list that skips or repeats a
startOffset still adds up. A file's own length is all that counts.

  * `locate(tracks, position)` -- the track playing at a global position, and
    how far into it. A position on a boundary belongs to the track that
    starts there; one at or past the end is the end of the last track.
  * `position(tracks, index, offset)` -- back again.

The two are inverses for every position in [0, total) (spec/timeline_spec.lua
checks it over random track lengths).
]]

local Timeline = {}

--- At most this many tracks in one book: enough for any CD rip, small
-- enough that a list read from a file stays cheap.
Timeline.MAX_TRACKS = 2000
--- Longest a book may be, in seconds (as for chapters).
Timeline.MAX_SECONDS = 1000 * 3600

local function finite(value)
    if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then return nil end
    return value
end

--- The tracks laid end to end: a new list of copies, each with `start`, or
-- nil when there is no track, or one has no usable length (without every
-- length the positions after it cannot be known).
function Timeline.normalize(tracks)
    if type(tracks) ~= "table" or #tracks == 0 or #tracks > Timeline.MAX_TRACKS then return nil end
    local out, start = {}, 0
    for index, track in ipairs(tracks) do
        local duration = type(track) == "table" and finite(track.duration)
        if not duration or duration <= 0 then return nil end
        local copy = {}
        for key, value in pairs(track) do copy[key] = value end
        copy.start, copy.duration = start, duration
        out[index] = copy
        start = start + duration
        if start > Timeline.MAX_SECONDS then return nil end
    end
    return out
end

--- The whole length of `tracks` (normalized).
function Timeline.total(tracks)
    local last = tracks[#tracks]
    return last.start + last.duration
end

--- The track index and the offset into it, in seconds, for a global
-- `position` in `tracks` (normalized). Clamped to the timeline.
function Timeline.locate(tracks, position)
    position = finite(tonumber(position)) or 0
    if position <= 0 then return 1, 0 end
    local count = #tracks
    local total = Timeline.total(tracks)
    if position >= total then return count, tracks[count].duration end
    -- The last track starting at or before the position.
    local low, high = 1, count
    while low < high do
        local middle = math.floor((low + high + 1) / 2)
        if tracks[middle].start <= position then low = middle else high = middle - 1 end
    end
    local offset = position - tracks[low].start
    -- Rounding can leave a position a hair past the end of its track.
    if offset >= tracks[low].duration and low < count then return low + 1, 0 end
    return low, offset
end

--- The global position of `offset` seconds into track `index`, the offset
-- clamped to the track.
function Timeline.position(tracks, index, offset)
    local track = tracks[index]
    if not track then return nil end
    offset = finite(tonumber(offset)) or 0
    if offset < 0 then offset = 0 elseif offset > track.duration then offset = track.duration end
    return track.start + offset
end

return Timeline

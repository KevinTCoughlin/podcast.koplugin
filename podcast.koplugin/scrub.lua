--[[--
The arithmetic behind the now-playing scrubber, kept apart from the widget so
it can be tested and fuzzed without KOReader.

The scrubber is a progress bar on now playing: **tap** it to jump to that
point, **hold** it to type an exact time. Chapter starts are marked on the
bar, and a tap within SNAP_FRACTION of the bar's width of a mark lands exactly
on that chapter's start -- a finger on e-ink is not precise, and the start of
a chapter is nearly always what someone tapping next to its mark wants.

Everything here takes publisher- and user-supplied numbers (a duration the
backend reported, chapters from a feed, text typed into a dialog) and gives
back a finite position inside the episode, or nil.
]]

local DateTime = require("feed.datetime")

local Scrub = {}

--- How close, as a fraction of the episode, a tap must land to a chapter mark
-- to snap to it: 1 % is about a finger's width on a six-inch screen.
Scrub.SNAP_FRACTION = 0.01
--- At most this many chapter marks are drawn; more would merge into one bar.
Scrub.MAX_TICKS = 200
--- Typed times longer than this are not times.
Scrub.MAX_INPUT_BYTES = 32

local function finite(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

--- The last second that can be sought to: a seek to the very end would end
-- the episode, which nobody tapping the bar means to do.
local function last_second(duration)
    return math.max(0, duration - 1)
end

--- The duration, if it is one the scrubber can use: finite and positive.
function Scrub.usable_duration(duration)
    duration = tonumber(duration)
    if not finite(duration) or duration <= 0 then return nil end
    return duration
end

--- The position a tap at `fraction` of the bar means, in seconds: snapped to
-- a chapter start nearby, and kept inside the episode. nil when there is no
-- usable duration or fraction.
function Scrub.target(fraction, duration, chapters)
    duration = Scrub.usable_duration(duration)
    if not duration or not finite(fraction) then return nil end
    fraction = math.max(0, math.min(1, fraction))
    local seconds = fraction * duration
    if type(chapters) == "table" then
        -- A scan rather than a search: a tap is rare, a list is at most
        -- Chapters.MAX_CHAPTERS long, and this way an unsorted or damaged
        -- list cannot send it wrong.
        local snap = Scrub.SNAP_FRACTION * duration
        local best, distance
        for _, chapter in ipairs(chapters) do
            local start = type(chapter) == "table" and chapter.start
            if finite(start) and start >= 0 and start <= duration then
                local away = math.abs(start - seconds)
                if away <= snap and (not distance or away < distance) then
                    best, distance = start, away
                end
            end
        end
        if best then seconds = best end
    end
    return math.min(seconds, last_second(duration))
end

--- The fraction of the bar `seconds` fills, in [0, 1].
function Scrub.fraction(seconds, duration)
    duration = Scrub.usable_duration(duration)
    seconds = tonumber(seconds)
    if not duration or not finite(seconds) then return 0 end
    return math.max(0, math.min(1, seconds / duration))
end

--- Where to draw chapter marks: the starts strictly inside the episode, in
-- order, at most MAX_TICKS of them (evenly thinned past that).
function Scrub.ticks(chapters, duration)
    duration = Scrub.usable_duration(duration)
    local inside = {}
    if not duration or type(chapters) ~= "table" then return inside end
    for _, chapter in ipairs(chapters) do
        local start = type(chapter) == "table" and chapter.start
        if finite(start) and start > 0 and start < duration then inside[#inside + 1] = start end
    end
    table.sort(inside)
    if #inside <= Scrub.MAX_TICKS then return inside end
    local thinned = {}
    for index = 1, Scrub.MAX_TICKS do
        thinned[index] = inside[math.floor((index - 1) * #inside / Scrub.MAX_TICKS) + 1]
    end
    return thinned
end

--- Reads a time typed into the "Go to" dialog: "1:02:03", "62:03", "45" or
-- "4.5" (minutes, since that is what someone typing a bare number into a
-- podcast means), or "50%". Returns seconds, inside the episode when its
-- duration is known; or nil and why.
function Scrub.parse_time(text, duration)
    if type(text) ~= "string" then return nil, "not a time" end
    if #text > Scrub.MAX_INPUT_BYTES * 4 then return nil, "not a time" end
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
    if text == "" or #text > Scrub.MAX_INPUT_BYTES then return nil, "not a time" end
    duration = Scrub.usable_duration(duration)

    local seconds
    local percent = text:match("^(%d+%.?%d*)%s*%%$")
    if percent then
        if not duration then return nil, "the length is not known yet" end
        local value = tonumber(percent)
        if not finite(value) or value > 100 then return nil, "past the end" end
        seconds = value / 100 * duration
    elseif text:find(":", 1, true) then
        seconds = DateTime.parse_duration(text)
    elseif not text:find("[^%d.]") and text:find("%d") and select(2, text:gsub("%.", "")) <= 1 then
        local minutes = tonumber(text)
        seconds = finite(minutes) and minutes * 60 or nil
    end
    if not finite(seconds) or seconds < 0 then return nil, "not a time" end
    if duration then
        if seconds > duration then return nil, "past the end" end
        seconds = math.min(seconds, last_second(duration))
    end
    return seconds
end

return Scrub

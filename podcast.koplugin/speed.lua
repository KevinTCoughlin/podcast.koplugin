--[[--
Playback speed: the rates offered, reading a saved or typed one, and the
conversions between media time and wall time.

Every position in this plugin is **media time**: where in the episode the
player is, as the backend reports it (`status.elapsed`), whatever the rate.
The saved resume point, the scrubber, chapter marks and transcript cues are
all media time, so none of them changes with the speed. Wall time only comes
in for what a person waits through: how long is left at this speed, and how
often now playing writes the position (by media time played, so a faster
rate saves no less often, and a paused one does not write at all).

Rates are kept between 0.8x and 2x, in 0.05 steps; the buttons move by 0.1.
A saved rate that is not a number in that range reads as unset, so a
hand-edited or corrupt library falls back to the default rather than raising.
]]

local Speed = {}

Speed.MIN = 0.8
Speed.MAX = 2.0
Speed.DEFAULT = 1.0
--- What the chooser offers, and where − and + go.
Speed.STEPS = { 0.8, 0.9, 1.0, 1.1, 1.2, 1.3, 1.4, 1.5, 1.6, 1.7, 1.8, 1.9, 2.0 }
--- Positions are saved every this many seconds of *media* played.
Speed.SAVE_EVERY = 15

local GRAIN = 0.05
local EPSILON = 1e-6

local function finite(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

--- A stored rate as one this plugin uses, or nil. Takes only a number (a
-- library value is a Lua literal, so a string there is already corrupt),
-- rounds it to 0.05 and refuses one outside [MIN, MAX].
function Speed.normalize(value)
    if not finite(value) then return nil end
    local rounded = math.floor(value / GRAIN + 0.5) * GRAIN
    -- Kept to two decimals, so 1.1 is 1.1 and compares equal to a step.
    rounded = tonumber(string.format("%.2f", rounded))
    if rounded < Speed.MIN - EPSILON or rounded > Speed.MAX + EPSILON then return nil end
    return rounded
end

--- Reads a typed rate: "1.5", "1.5x", "1.5×", "x1.5" or "150%". Returns the
-- rate, or nil and a reason.
function Speed.parse(text)
    if type(text) == "number" then text = tostring(text) end
    if type(text) ~= "string" then return nil, "not a speed" end
    if #text > 32 then return nil, "not a speed" end
    local trimmed = text:match("^%s*(.-)%s*$")
    local number, percent
    number = trimmed:match("^(%d+%.?%d*)%s*[xX]$")
        or trimmed:match("^(%d+%.?%d*)%s*\195\151$")
        or trimmed:match("^[xX]%s*(%d+%.?%d*)$")
        or trimmed:match("^(%d+%.?%d*)$")
        or trimmed:match("^(%.%d+)$")
    if not number then
        number = trimmed:match("^(%d+%.?%d*)%s*%%$")
        percent = number ~= nil
    end
    local value = tonumber(number)
    if not value then return nil, "not a speed: try 1.5 or 150%" end
    if percent then value = value / 100 end
    local rate = Speed.normalize(value)
    if not rate then
        return nil, string.format("speed must be between %s and %s",
            Speed.label(Speed.MIN), Speed.label(Speed.MAX))
    end
    return rate
end

--- "1.5×", "1×", "1.25×", "0.8×".
function Speed.label(rate)
    rate = Speed.normalize(rate) or Speed.DEFAULT
    local text = string.format("%.2f", rate):gsub("0+$", ""):gsub("%.$", "")
    return text .. "×"
end

--- The next step above (`direction` > 0) or below `rate`, or `rate` itself
-- at the end of the range. A rate between steps goes to the nearer one in
-- that direction.
function Speed.step(rate, direction)
    rate = Speed.normalize(rate) or Speed.DEFAULT
    if direction > 0 then
        for _, step in ipairs(Speed.STEPS) do
            if step > rate + EPSILON then return step end
        end
        return Speed.STEPS[#Speed.STEPS]
    end
    for index = #Speed.STEPS, 1, -1 do
        local step = Speed.STEPS[index]
        if step < rate - EPSILON then return step end
    end
    return Speed.STEPS[1]
end

--- Whether `a` and `b` are the same rate.
function Speed.same(a, b)
    return math.abs((Speed.normalize(a) or Speed.DEFAULT) - (Speed.normalize(b) or Speed.DEFAULT)) < EPSILON
end

--- Wall seconds it takes to play `media` seconds at `rate`.
function Speed.wall_seconds(media, rate)
    if not finite(media) then return nil end
    return media / (Speed.normalize(rate) or Speed.DEFAULT)
end

--- Media seconds played in `wall` seconds at `rate`.
function Speed.media_seconds(wall, rate)
    if not finite(wall) then return nil end
    return wall * (Speed.normalize(rate) or Speed.DEFAULT)
end

--- Wall seconds left to the end of an episode `duration` long, `elapsed` in,
-- at `rate`; nil when either is not a usable number.
function Speed.remaining(elapsed, duration, rate)
    elapsed, duration = tonumber(elapsed), tonumber(duration)
    if not finite(elapsed) or not finite(duration) or duration <= 0 then return nil end
    local left = duration - math.max(0, elapsed)
    if left < 0 then left = 0 end
    return Speed.wall_seconds(left, rate)
end

--- Whether now playing should write the position: a position the backend
-- has really reported (a whole, positive, finite number of seconds) that is
-- at least SAVE_EVERY media seconds from the one last written, either way --
-- so a seek is saved at the next tick, and a pause writes nothing.
function Speed.save_due(last_saved, elapsed)
    elapsed = tonumber(elapsed)
    if not finite(elapsed) or elapsed <= 0 then return false end
    if not finite(last_saved) then return true end
    return math.abs(elapsed - last_saved) >= Speed.SAVE_EVERY
end

return Speed

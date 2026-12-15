--[[--
The scrubber on now playing: a progress bar you tap to jump to that point,
and hold to type an exact time. Chapter starts are marked on it.

A bar rather than a slider you drag: on e-ink a drag repaints at every step
and lags behind the finger, while a tap is one repaint. It is the shape
KOReader itself uses for "go to a point in something long" -- the skim dialog
and the reader footer are both a ProgressWidget with chapter ticks that you
tap -- so it looks and behaves like the rest of the reader. Where a tap is not
precise enough, holding the bar asks for a time instead (see scrub.lua for
what it accepts), and the ±30 s and chapter buttons stay for fine steps.

The arithmetic -- where a tap lands, snapping to chapters, reading a typed
time -- lives in scrub.lua, which runs without KOReader.
]]

local Device = require("device")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local ProgressWidget = require("ui/widget/progresswidget")
local Size = require("ui/size")

local ScrubBar = InputContainer:extend{
    width = nil,
    --- How far through the episode, in [0, 1].
    fraction = 0,
    --- Chapter starts in seconds, and the duration they are measured against.
    ticks = nil,
    duration = nil,
    --- on_tap(fraction) when the bar is tapped; on_hold() when it is held.
    on_tap = nil,
    on_hold = nil,
    -- Not a stop for key navigation: the buttons below already seek.
    not_focusable = true,
}

function ScrubBar:init()
    self.bar = ProgressWidget:new{
        width = self.width,
        -- A finger-sized target, as tall as a menu item.
        height = Size.item.height_default,
        percentage = self.fraction,
        ticks = self.ticks,
        tick_width = Size.line.medium,
        last = self.duration,
    }
    self[1] = self.bar
    if Device:isTouchDevice() then
        local function range() return self.bar.dimen end
        self.ges_events = {
            TapScrub = { GestureRange:new{ ges = "tap", range = range } },
            HoldScrub = { GestureRange:new{ ges = "hold", range = range } },
        }
    end
end

function ScrubBar:getSize()
    return self.bar:getSize()
end

function ScrubBar:onTapScrub(_arg, ges)
    local fraction = ges and ges.pos and self.bar:getPercentageFromPosition(ges.pos)
    if fraction and self.on_tap then self.on_tap(fraction) end
    return true
end

function ScrubBar:onHoldScrub()
    if self.on_hold then self.on_hold() end
    return true
end

return ScrubBar

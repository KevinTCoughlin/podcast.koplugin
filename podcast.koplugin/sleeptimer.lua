--[[--
The sleep timer: stop the episode after a while, keeping the place.

Three kinds, as now playing offers them:

  * **N minutes** (15, 30, 45, 60, 90). Wall time, because you fall asleep in
    real minutes: at 1.5× thirty minutes is still thirty minutes, and about
    45 minutes of the episode.
  * **End of chapter**, for an episode with chapters: the next chapter start
    (or the end of the episode in the last one). A position in media time, so
    the time left is the media time to it divided by the speed
    (Speed.wall_seconds), and a speed change mid-way moves the stop exactly
    as it should. Seeking into another chapter, by the scrubber, the chapter
    buttons or ±30 s, aims it at the end of that chapter instead.
  * **End of episode**: the same, to the episode's end.

**Paused time does not count.** Pausing for a phone call should not use up
the timer, and nothing plays while paused anyway. The minutes are banked at
the pause and run again on resume; a position-based timer is frozen by
nature, since the position does not move. A timer set while paused starts
counting when playback resumes.

**The fade is optional.** The last minute ramps the volume down, but only on
a backend that can change the volume live (mpv). On one that cannot
(GStreamer bakes it into its pipeline) the timer just stops at the end.

The timer never stops anything itself: `tick` reports "expired" and the owner
(listening.lua) saves the position, stops, and then cancels the timer, which
puts the volume back -- after the stop, so the last fraction of a second is
not heard at full volume. Everything takes the player and a clock, so the
whole thing is testable with a fake of each.
]]

local Chapters = require("feed.chapters")
local Speed = require("speed")

local SleepTimer = {}
SleepTimer.__index = SleepTimer

--- The fade length in wall seconds, or the whole timer if that is shorter.
SleepTimer.FADE_SECONDS = 60
--- Longer than this is not a sleep timer.
SleepTimer.MAX_MINUTES = 24 * 60
--- The durations now playing offers.
SleepTimer.CHOICES = { 15, 30, 45, 60, 90 }
--- A position further than this (media seconds) from where playing on would
-- have put it was a seek, not playback.
SleepTimer.JUMP_SECONDS = 10

local function finite(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

--- The player's position in media seconds, or nil while it has not reported
-- a usable one.
local function position(player)
    local elapsed = player and player.status and tonumber(player.status.elapsed)
    if not finite(elapsed) or elapsed < 0 then return nil end
    return elapsed
end

--- The rate the episode is playing at: the player's own where it can change
-- it, otherwise 1.
local function rate_of(player)
    if player and player.can_change_speed and player:can_change_speed() then
        return Speed.normalize(player.speed) or Speed.DEFAULT
    end
    return 1
end

local function can_fade(player)
    if not player or not player.capabilities then return false end
    local caps = player:capabilities()
    return type(caps) == "table" and caps.volume == true
end

function SleepTimer.new(opts)
    opts = opts or {}
    return setmetatable({
        clock = opts.clock or os.time,
        fade_seconds = opts.fade_seconds or SleepTimer.FADE_SECONDS,
        mode = nil,          -- "minutes" | "chapter" | "episode" | nil
        -- Minutes: wall seconds left as of `counting_since` (or now, paused).
        left = nil,
        -- Chapter and episode: the media position to stop at.
        target = nil,
        chapters = nil,
        duration = nil,
        -- When counting last (re)started, or nil while paused.
        counting_since = nil,
        -- Wall seconds counted before `counting_since`, since the start.
        counted = 0,
        -- Where the position was, and the counted time then, at the last
        -- look; a seek shows up as a position that does not match.
        last_position = nil,
        last_counted = nil,
        fade_length = 0,
        -- The volume when the fade began, put back afterwards so the next
        -- episode does not start silent.
        fade_base = nil,
        last_set = nil,
        last_now = nil,
    }, SleepTimer)
end

--- Current clock time, banking elapsed running time and rebasing
-- `counting_since` when the wall clock jumped backward so remaining time
-- never inflates past what was left.
function SleepTimer:_now()
    local now = self.clock()
    if self.counting_since and self.last_now and now < self.last_now then
        local ran = math.max(0, self.last_now - self.counting_since)
        self.counted = self.counted + ran
        if self.left then self.left = math.max(0, self.left - ran) end
        self.counting_since = now
    end
    self.last_now = now
    return now
end

--- Wall seconds counted since the timer started: playing or loading, never
-- paused.
function SleepTimer:_counted()
    local running = self.counting_since and math.max(0, self:_now() - self.counting_since) or 0
    return self.counted + running
end

--- Follows the player: counting stops while it is paused and runs otherwise.
-- Called with every state the player reports (listening.lua subscribes it);
-- the same state twice is a no-op.
function SleepTimer:observe(state)
    if not self.mode then return end
    local now = self:_now()
    if state == "paused" then
        if self.counting_since then
            local ran = math.max(0, now - self.counting_since)
            self.counted = self.counted + ran
            if self.left then self.left = math.max(0, self.left - ran) end
            self.counting_since = nil
        end
    elseif not self.counting_since then
        self.counting_since = now
    end
end

--- Clears everything but the clock and the fade setting.
function SleepTimer:_reset()
    self.mode, self.left, self.target, self.chapters, self.duration = nil, nil, nil, nil, nil
    self.counting_since, self.counted = nil, 0
    self.last_position, self.last_counted = nil, nil
    self.fade_length = 0
    self.last_now = nil
end

--- Common to every start: put back a fade in progress, begin counting
-- unless the player is paused, remember where it is.
function SleepTimer:_begin(mode, player)
    self:_restore(player)
    self:_reset()
    self.mode = mode
    local now = self.clock()
    self.last_now = now
    if not (player and player.state == "paused") then self.counting_since = now end
    self.last_position = position(player)
    self.last_counted = 0
end

--- Starts (or restarts) an N-minute timer. False for anything that is not a
-- positive number of minutes up to MAX_MINUTES.
function SleepTimer:start_minutes(minutes, player)
    minutes = tonumber(minutes)
    if not finite(minutes) or minutes <= 0 or minutes > SleepTimer.MAX_MINUTES then return false end
    self:_begin("minutes", player)
    self.left = minutes * 60
    self.fade_length = math.min(self.fade_seconds, self.left)
    return true
end

--- Where "the end of the chapter" is from `at` seconds: the next chapter's
-- start, or the episode's end in the last chapter. Nil when neither is known.
local function chapter_end(chapters, at, duration)
    local following = Chapters.next_start(chapters, at)
    if finite(following) and following > at then return following end
    if finite(duration) and duration > at then return duration end
    return nil
end

--- The episode's length in seconds when it is a usable one, else nil.
local function usable_duration(duration)
    duration = tonumber(duration)
    if finite(duration) and duration > 0 then return duration end
    return nil
end

--- Starts a timer that stops at the end of the chapter playing. `chapters`
-- is a normalized list (feed/chapters.lua); `duration` ends the last one.
-- False when there are no chapters, no position yet, or no end to stop at.
function SleepTimer:start_chapter(chapters, duration, player)
    -- Sorted, deduplicated and bounded whatever it was handed.
    chapters = type(chapters) == "table" and Chapters.normalize(chapters) or nil
    if not chapters then return false end
    local at = position(player)
    if not at then return false end
    duration = usable_duration(duration)
    local target = chapter_end(chapters, at, duration)
    if not target then return false end
    self:_begin("chapter", player)
    self.chapters, self.duration, self.target = chapters, duration, target
    self.fade_length = math.min(self.fade_seconds, self:remaining(player) or 0)
    return true
end

--- Starts a timer that stops at the end of the episode. False without a
-- usable duration or position, or at the end already.
function SleepTimer:start_episode(duration, player)
    duration = usable_duration(duration)
    local at = position(player)
    if not duration or not at or at >= duration then return false end
    self:_begin("episode", player)
    self.duration, self.target = duration, duration
    self.fade_length = math.min(self.fade_seconds, self:remaining(player) or 0)
    return true
end

function SleepTimer:is_active()
    return self.mode ~= nil
end

--- Wall seconds left, or nil when off. Never negative. For chapter and
-- episode, the media time to the stop divided by the speed.
function SleepTimer:remaining(player)
    if not self.mode then return nil end
    if self.mode == "minutes" then
        local running = self.counting_since and math.max(0, self:_now() - self.counting_since) or 0
        return math.max(0, self.left - running)
    end
    local at = position(player) or self.last_position or 0
    return Speed.wall_seconds(math.max(0, self.target - at), rate_of(player)) or 0
end

--- Whole minutes left, rounded up, for display: "1 min" stays until the end
-- rather than turning into "0 min" with a minute to go, and the label
-- changes once a minute.
function SleepTimer:remaining_minutes(player)
    local seconds = self:remaining(player)
    if not seconds then return nil end
    return math.ceil(seconds / 60)
end

function SleepTimer:is_fading()
    return self.fade_base ~= nil
end

function SleepTimer:_restore(player)
    if self.fade_base and player then player:set_volume(self.fade_base) end
    self.fade_base = nil
    self.last_set = nil
end

--- Turns the timer off and puts back any fade.
function SleepTimer:cancel(player)
    self:_restore(player)
    self:_reset()
end

--- For chapter and episode: notices a seek (the position is not where
-- playing on would have put it) and, for a chapter, aims at the end of the
-- chapter it landed in. Returns whether the stop point has been reached by
-- playing up to it.
function SleepTimer:_follow_position(player)
    local at = position(player)
    if not at then return false end
    local counted = self:_counted()
    local expected
    if self.last_position then
        expected = self.last_position + (counted - (self.last_counted or counted)) * rate_of(player)
    end
    local jumped = expected ~= nil and math.abs(at - expected) > SleepTimer.JUMP_SECONDS
    self.last_position, self.last_counted = at, counted
    if jumped and self.mode == "chapter" then
        local target = chapter_end(self.chapters, at, self.duration)
        if target then
            if target ~= self.target then self:_restore(player) end
            self.target = target
            return false
        end
    end
    if jumped and at >= self.target then
        -- Seeked past the end of the episode itself: that is the end.
        return self.mode == "episode"
    end
    return at >= self.target
end

--- Advances the timer. Returns "expired" once the end is reached (the caller
-- stops, then cancels), "fading" while ramping the volume down, or nil.
function SleepTimer:tick(player)
    if not self.mode then return nil end
    if player and player.state then self:observe(player.state) end
    local reached
    if self.mode == "minutes" then
        reached = self:remaining(player) <= 0
    else
        reached = self:_follow_position(player)
    end
    if reached then return "expired" end

    local remaining = self:remaining(player)
    if remaining > self.fade_length or not can_fade(player) then
        -- A seek or a slower speed can move the end back out of the fade.
        if self.fade_base then self:_restore(player) end
        return nil
    end
    if not self.fade_base then self.fade_base = tonumber(player.volume) or 0 end
    local level = math.floor(self.fade_base * remaining / math.max(1, self.fade_length))
    if level > self.fade_base then level = self.fade_base end
    -- One command per change, not per tick: a backend command is a file write.
    if level ~= self.last_set then
        self.last_set = level
        player:set_volume(level)
    end
    return "fading"
end

--- Wall seconds until the timer next needs a tick: one while fading, else
-- the start of the fade or, on a backend that cannot fade, the end. Nil when
-- off or paused (nothing changes until playback resumes, which is observed).
function SleepTimer:next_wake(player)
    if not self.mode then return nil end
    if player and player.state == "paused" then return nil end
    local remaining = self:remaining(player)
    if not can_fade(player) then return remaining end
    if self.fade_base then return math.min(1, remaining) end
    return math.max(0, remaining - self.fade_length)
end

--- What now playing shows: "23 min", "end of chapter · 4 min".
function SleepTimer:describe(player, gettext)
    local _ = gettext or function(text) return text end
    local minutes = self:remaining_minutes(player)
    if not minutes then return nil end
    if self.mode == "chapter" then
        return string.format(_("end of chapter · %d min"), minutes)
    elseif self.mode == "episode" then
        return string.format(_("end of episode · %d min"), minutes)
    end
    return string.format(_("%d min"), minutes)
end

return SleepTimer

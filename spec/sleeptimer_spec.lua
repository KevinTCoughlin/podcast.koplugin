-- The sleep timer on a fake clock and a fake player whose position moves at
-- its rate per wall second while it plays, floored as mpv_control.lua writes
-- it. Wall time for minutes; media time over the speed for the end of a
-- chapter or an episode; paused time never counts.

local Chapters = require("feed.chapters")
local SleepTimer = require("sleeptimer")

local CHAPTERS = Chapters.normalize({
    { start = 0, title = "Cold open" }, { start = 120, title = "Interview" }, { start = 900, title = "Mail" },
})
local DURATION = 1800

--- A clock, a player at `rate` from `at` media seconds, and a timer on them.
local function setup(opts)
    opts = opts or {}
    local clock = { now = 1000 }
    local player = {
        state = opts.state or "playing", volume = 60, speed = opts.rate or 1,
        position = opts.at or 0, sets = {},
        caps = { pause = true, volume = opts.volume ~= false, speed = true },
    }
    player.status = { elapsed = tostring(math.floor(player.position)) }
    function player:capabilities() return self.caps end
    function player:can_change_speed() return true end
    function player:set_volume(level) self.volume = level; self.sets[#self.sets + 1] = level end
    local timer = SleepTimer.new{ clock = function() return clock.now end }

    local sim = { clock = clock, player = player, timer = timer, fired_at = nil }
    --- Moves `seconds` of wall time one second at a time, ticking the timer
    -- each second like the background does near the end. Stops at "expired".
    function sim.run(seconds)
        for _ = 1, seconds do
            clock.now = clock.now + 1
            if player.state == "playing" then player.position = player.position + player.speed end
            player.status.elapsed = tostring(math.floor(player.position))
            if timer:tick(player) == "expired" then
                sim.fired_at = clock.now
                return true
            end
        end
        return false
    end
    function sim.pause() player.state = "paused"; timer:observe("paused") end
    function sim.resume() player.state = "playing"; timer:observe("playing") end
    function sim.seek(to)
        player.position = to
        player.status.elapsed = tostring(math.floor(to))
    end
    return sim
end

describe("Sleep timer: minutes", function()
    it("counts wall time at 1×", function()
        local sim = setup{}
        assert_.truthy(sim.timer:start_minutes(15, sim.player))
        assert_.equal(15, sim.timer:remaining_minutes(sim.player))
        assert_.falsy(sim.run(899))
        assert_.equal(1, sim.timer:remaining_minutes(sim.player), "1 min stays up to the end")
        assert_.truthy(sim.run(1))
        assert_.equal(1900, sim.fired_at)
    end)

    it("counts wall time at 1.5×, so about 45 minutes of a 30-minute timer's episode", function()
        local sim = setup{ rate = 1.5 }
        assert_.truthy(sim.timer:start_minutes(30, sim.player))
        assert_.truthy(sim.run(2000))
        assert_.equal(1000 + 1800, sim.fired_at)
        assert_.equal(2700, math.floor(sim.player.position))
    end)

    it("does not count paused time", function()
        local sim = setup{}
        sim.timer:start_minutes(15, sim.player)
        sim.run(300)
        sim.pause()
        sim.run(600)
        assert_.equal(600, sim.timer:remaining(sim.player), "the paused ten minutes were counted")
        assert_.nil_(sim.timer:next_wake(sim.player), "a paused timer asked to be woken")
        assert_.equal(10, sim.timer:remaining_minutes(sim.player))
        sim.resume()
        assert_.truthy(sim.run(600))
        assert_.equal(1000 + 1500, sim.fired_at)
    end)

    it("set while paused, starts counting on resume", function()
        local sim = setup{ state = "paused" }
        sim.timer:start_minutes(15, sim.player)
        sim.run(1200)
        assert_.equal(900, sim.timer:remaining(sim.player))
        sim.resume()
        assert_.truthy(sim.run(900))
    end)

    it("refuses what is not a duration", function()
        local sim = setup{}
        for _, bad in ipairs({ 0, -5, 0 / 0, 1 / 0, "soon", {}, SleepTimer.MAX_MINUTES + 1 }) do
            assert_.falsy(sim.timer:start_minutes(bad, sim.player), "accepted " .. tostring(bad))
        end
        assert_.falsy(sim.timer:is_active())
        assert_.nil_(sim.timer:remaining(sim.player))
    end)

    it("rebases running timer and preserves fade when the wall clock rolls back", function()
        local sim = setup{}
        assert_.truthy(sim.timer:start_minutes(1, sim.player))
        assert_.falsy(sim.run(30))
        local faded = sim.player.volume
        assert_.truthy(faded < 60, "expected fade to have lowered volume")
        assert_.equal(30, sim.timer:remaining(sim.player))

        sim.clock.now = sim.clock.now - 3600
        assert_.equal(30, sim.timer:remaining(sim.player))
        assert_.equal(1, sim.timer:remaining_minutes(sim.player))
        assert_.equal(1, sim.timer:next_wake(sim.player))
        assert_.equal(faded, sim.player.volume)

        assert_.falsy(sim.run(29))
        assert_.truthy(sim.player.volume < faded, "expected fade to continue after rollback")
        assert_.truthy(sim.run(1))
        sim.timer:cancel(sim.player)
        assert_.equal(60, sim.player.volume)
    end)
end)

describe("Sleep timer: end of chapter and episode", function()
    it("stops at the end of the chapter at 1.5×, dividing the media time left by the speed", function()
        local sim = setup{ rate = 1.5, at = 200 }
        assert_.truthy(sim.timer:start_chapter(CHAPTERS, DURATION, sim.player))
        -- 700 media seconds to the next chapter, at 1.5×: 466.7 wall seconds.
        assert_.truthy(math.abs(sim.timer:remaining(sim.player) - 700 / 1.5) < 1e-6)
        assert_.equal(8, sim.timer:remaining_minutes(sim.player))
        assert_.equal("end of chapter · 8 min", sim.timer:describe(sim.player))
        assert_.falsy(sim.run(466))
        assert_.truthy(sim.run(1))
        assert_.equal(1000 + 467, sim.fired_at)
        assert_.truthy(sim.player.position >= 900 and sim.player.position < 902,
            "stopped at " .. sim.player.position)
    end)

    it("follows a speed change half-way", function()
        local sim = setup{ at = 200 }
        sim.timer:start_chapter(CHAPTERS, DURATION, sim.player)
        sim.run(350)
        sim.player.speed = 2
        -- 350 media seconds left, at 2×.
        assert_.equal(175, sim.timer:remaining(sim.player))
        assert_.truthy(sim.run(175))
        assert_.equal(1000 + 525, sim.fired_at)
    end)

    it("aims at the end of the chapter a seek lands in", function()
        local sim = setup{ at = 30 }
        sim.timer:start_chapter(CHAPTERS, DURATION, sim.player)
        assert_.equal(120, sim.timer.target)
        sim.run(5)
        sim.seek(1000)
        assert_.falsy(sim.run(1), "a seek past the chapter end fired the timer")
        assert_.equal(DURATION, sim.timer.target, "the last chapter ends with the episode")
        sim.seek(150)
        sim.run(1)
        assert_.equal(900, sim.timer.target)
        assert_.truthy(sim.run(760))
    end)

    it("in the last chapter stops at the end of the episode, and needs its length to", function()
        local sim = setup{ at = 1000 }
        assert_.truthy(sim.timer:start_chapter(CHAPTERS, DURATION, sim.player))
        assert_.equal(DURATION, sim.timer.target)
        local other = setup{ at = 1000 }
        assert_.falsy(other.timer:start_chapter(CHAPTERS, nil, other.player))
        assert_.falsy(other.timer:start_chapter(nil, DURATION, other.player))
        assert_.falsy(other.timer:start_chapter({}, DURATION, other.player))
    end)

    it("needs a position before it can aim anywhere", function()
        local sim = setup{}
        sim.player.status.elapsed = nil
        assert_.falsy(sim.timer:start_chapter(CHAPTERS, DURATION, sim.player))
        assert_.falsy(sim.timer:start_episode(DURATION, sim.player))
    end)

    it("stops at the end of the episode at 1.5×", function()
        local sim = setup{ rate = 1.5, at = 1500 }
        assert_.truthy(sim.timer:start_episode(DURATION, sim.player))
        assert_.equal(200, sim.timer:remaining(sim.player))
        assert_.equal("end of episode · 4 min", sim.timer:describe(sim.player))
        assert_.truthy(sim.run(200))
        assert_.equal(1200, sim.fired_at)
    end)

    it("refuses an episode with no length, or one already at its end", function()
        local sim = setup{ at = 1800 }
        assert_.falsy(sim.timer:start_episode(nil, sim.player))
        assert_.falsy(sim.timer:start_episode(0 / 0, sim.player))
        assert_.falsy(sim.timer:start_episode(DURATION, sim.player))
    end)

    it("does not move while paused", function()
        local sim = setup{ at = 200 }
        sim.timer:start_chapter(CHAPTERS, DURATION, sim.player)
        sim.run(100)
        sim.pause()
        sim.run(3000)
        assert_.equal(600, sim.timer:remaining(sim.player))
        sim.resume()
        assert_.truthy(sim.run(600))
    end)
end)

describe("Sleep timer: fade", function()
    it("ramps the volume down over the last minute, then the owner puts it back", function()
        local sim = setup{}
        sim.timer:start_minutes(2, sim.player)
        sim.run(59)
        assert_.len(0, sim.player.sets, "faded before the last minute")
        assert_.equal(1, sim.timer:next_wake(sim.player), "not woken for the fade")
        assert_.truthy(sim.run(61))
        local previous = 60
        for _, level in ipairs(sim.player.sets) do
            assert_.truthy(level <= previous, "the fade went up")
            previous = level
        end
        assert_.truthy(sim.player.volume <= 1, "not faded out: " .. sim.player.volume)
        sim.timer:cancel(sim.player)
        assert_.equal(60, sim.player.volume)
        assert_.falsy(sim.timer:is_active())
    end)

    it("does not fade where the volume cannot change live, and wakes only for the end", function()
        local sim = setup{ volume = false }
        sim.timer:start_minutes(2, sim.player)
        assert_.equal(120, sim.timer:next_wake(sim.player))
        assert_.truthy(sim.run(120))
        assert_.len(0, sim.player.sets)
    end)

    it("puts the volume back when cancelled mid-fade, or when a seek moves the end away", function()
        local sim = setup{ at = 850 }
        sim.timer:start_chapter(CHAPTERS, DURATION, sim.player)
        sim.run(30)
        assert_.truthy(sim.timer:is_fading())
        assert_.truthy(sim.player.volume < 60)
        sim.seek(150)
        sim.run(1)
        assert_.falsy(sim.timer:is_fading())
        assert_.equal(60, sim.player.volume)
        sim.seek(870)
        sim.run(5)
        assert_.truthy(sim.player.volume < 60)
        sim.timer:cancel(sim.player)
        assert_.equal(60, sim.player.volume)
    end)
end)

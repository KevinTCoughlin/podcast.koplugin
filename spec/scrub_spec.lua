local Chapters = require("feed.chapters")
local Scrub = require("scrub")

local HOUR = 3600
local CHAPTERS = Chapters.normalize({
    { start = 0, title = "Cold open" },
    { start = 600, title = "Interview" },
    { start = 2700, title = "Listener mail" },
})

describe("Scrub.target (a tap on the bar)", function()
    it("maps a fraction of the bar to that point of the episode", function()
        assert_.equal(1800, Scrub.target(0.5, HOUR))
        assert_.equal(0, Scrub.target(0, HOUR))
        assert_.equal(900, Scrub.target(0.25, HOUR))
    end)

    it("never lands on the very end, and clamps what is off the bar", function()
        assert_.equal(HOUR - 1, Scrub.target(1, HOUR))
        assert_.equal(HOUR - 1, Scrub.target(7, HOUR))
        assert_.equal(0, Scrub.target(-0.2, HOUR))
        assert_.equal(0, Scrub.target(1, 0.5))
    end)

    it("snaps to a chapter start within 1% of the bar, and only then", function()
        -- 1% of an hour is 36 s either side of the mark.
        assert_.equal(600, Scrub.target(620 / HOUR, HOUR, CHAPTERS))
        assert_.equal(600, Scrub.target(570 / HOUR, HOUR, CHAPTERS))
        assert_.equal(640, Scrub.target(640 / HOUR, HOUR, CHAPTERS))
        assert_.equal(2700, Scrub.target(2680 / HOUR, HOUR, CHAPTERS))
        assert_.equal(0, Scrub.target(20 / HOUR, HOUR, CHAPTERS))
        assert_.equal(1800, Scrub.target(0.5, HOUR, CHAPTERS))
    end)

    it("takes the nearer of two chapter marks", function()
        local close = Chapters.normalize({ { start = 0 }, { start = 100 }, { start = 130 } })
        assert_.equal(130, Scrub.target(120 / HOUR, HOUR, close))
        assert_.equal(100, Scrub.target(110 / HOUR, HOUR, close))
    end)

    it("refuses a duration or fraction it cannot use", function()
        for _, duration in ipairs({ 0, -5, 0 / 0, math.huge, "x" }) do
            assert_.nil_(Scrub.target(0.5, duration), "duration " .. tostring(duration))
        end
        assert_.nil_(Scrub.target(0 / 0, HOUR))
        assert_.nil_(Scrub.target(nil, HOUR))
        assert_.equal(1800, Scrub.target(0.5, "3600"))
    end)
end)

describe("Scrub.ticks and fraction", function()
    it("marks the chapter starts inside the episode", function()
        local ticks = Scrub.ticks(CHAPTERS, HOUR)
        assert_.equal("600 2700", table.concat(ticks, " "))
        assert_.len(1, Scrub.ticks(CHAPTERS, 1000))
        assert_.len(0, Scrub.ticks(nil, HOUR))
        assert_.len(0, Scrub.ticks(CHAPTERS, 0))
    end)

    it("thins more marks than can be drawn, evenly and in order", function()
        local many = {}
        for index = 1, 1000 do many[index] = { start = index } end
        local ticks = Scrub.ticks(many, 2000)
        assert_.len(Scrub.MAX_TICKS, ticks)
        for index = 2, #ticks do assert_.truthy(ticks[index] > ticks[index - 1]) end
        assert_.truthy(ticks[#ticks] > 900)
    end)

    it("fills the bar as far as the position, within [0, 1]", function()
        assert_.equal(0.5, Scrub.fraction(1800, HOUR))
        assert_.equal(1, Scrub.fraction(9000, HOUR))
        assert_.equal(0, Scrub.fraction(-1, HOUR))
        assert_.equal(0, Scrub.fraction("x", HOUR))
        assert_.equal(0, Scrub.fraction(10, 0))
    end)
end)

describe("Scrub.parse_time (the Go to dialog)", function()
    it("reads clock times, bare minutes and percentages", function()
        assert_.equal(3723, Scrub.parse_time("1:02:03", 2 * HOUR))
        assert_.equal(3723, Scrub.parse_time(" 62:03 ", 2 * HOUR))
        assert_.equal(45 * 60, Scrub.parse_time("45", HOUR))
        assert_.equal(270, Scrub.parse_time("4.5", HOUR))
        assert_.equal(1800, Scrub.parse_time("50%", HOUR))
        assert_.equal(1800, Scrub.parse_time("50 %", HOUR))
        assert_.equal(0, Scrub.parse_time("0", HOUR))
    end)

    it("keeps inside the episode, and says when a time is past the end", function()
        assert_.equal(HOUR - 1, Scrub.parse_time("100%", HOUR))
        assert_.equal(HOUR - 1, Scrub.parse_time("60", HOUR))
        local seconds, err = Scrub.parse_time("1:00:01", HOUR)
        assert_.nil_(seconds)
        assert_.equal("past the end", err)
        assert_.equal("past the end", select(2, Scrub.parse_time("101%", HOUR)))
    end)

    it("needs the length for a percentage, not for a time", function()
        assert_.equal("the length is not known yet", select(2, Scrub.parse_time("50%")))
        assert_.equal(90, Scrub.parse_time("1:30"))
    end)

    it("refuses what is not a time", function()
        for _, text in ipairs({ "", "  ", "abc", "-5", "1e3", "0x10", "nan", "inf", "1..2", "1:2:3:4",
            "1:-2", "5 min", "%", "12%%", ("9"):rep(40), ("1:"):rep(100) .. "1", "1:02:03x" }) do
            assert_.nil_(Scrub.parse_time(text, HOUR), "accepted " .. text)
        end
        assert_.nil_(Scrub.parse_time(nil, HOUR))
        assert_.nil_(Scrub.parse_time(42, HOUR))
    end)
end)

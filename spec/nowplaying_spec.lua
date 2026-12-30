-- Now playing at 1.5×: every place that turns a position into something --
-- the saved resume point, chapters, the scrubber, "Go to", ±30 s, the resume
-- seek, the time left -- works in media time, not wall time.
--
-- ui/nowplaying.lua and ui/episodes.lua load against stand-ins for
-- KOReader's widgets and a UIManager whose clock the spec moves, and play
-- through a fake backend whose position advances at its rate per wall
-- second, the way mpv's time-pos does.

local Chapters = require("feed.chapters")
local Library = require("library")
local Player = require("koaudio.player")
local Speed = require("speed")

local TEMP_ROOT = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-nowplaying-spec-" .. tostring(os.time())
local counter = 0

local function fresh_library()
    counter = counter + 1
    local dir = TEMP_ROOT .. "/" .. counter
    os.execute("mkdir -p '" .. dir .. "'")
    return Library.new{ path = dir .. "/library.lua", download_dir = dir .. "/episodes" }, dir
end

-- A UIManager on a clock the spec moves.
local clock = { now = 0 }
local UIManager = { tasks = {}, shown = {} }
function UIManager:scheduleIn(seconds, fn) self.tasks[#self.tasks + 1] = { at = clock.now + seconds, fn = fn } end
function UIManager:unschedule(fn)
    for index = #self.tasks, 1, -1 do
        if self.tasks[index].fn == fn then table.remove(self.tasks, index) end
    end
end
function UIManager:show(widget) self.shown[#self.shown + 1] = widget end
function UIManager:close(widget)
    for index = #self.shown, 1, -1 do
        if self.shown[index] == widget then table.remove(self.shown, index) end
    end
end
--- Runs every task due up to `seconds` from now, in order, moving the clock.
function UIManager.advance(seconds)
    local stop = clock.now + seconds
    while true do
        local next_index
        for index, task in ipairs(UIManager.tasks) do
            if task.at <= stop and (not next_index or task.at < UIManager.tasks[next_index].at) then
                next_index = index
            end
        end
        if not next_index then break end
        local task = table.remove(UIManager.tasks, next_index)
        clock.now = math.max(clock.now, task.at)
        task.fn()
    end
    clock.now = stop
end

local function widget_class()
    local class = {}
    function class:new(fields)
        local widget = setmetatable(fields or {}, { __index = self })
        if widget.init then widget:init() end
        return widget
    end
    return class
end

local ButtonDialog = widget_class()
function ButtonDialog:getAddedWidgetAvailableWidth() return 500 end
function ButtonDialog:addWidget(widget) self.added = widget end

local STUBS = {
    ["ui/uimanager"] = UIManager,
    ["ui/widget/buttondialog"] = ButtonDialog,
    ["ui/widget/infomessage"] = widget_class(),
    ["ui/widget/inputdialog"] = widget_class(),
    ["ui/widget/confirmbox"] = widget_class(),
    ["ui/widget/menu"] = widget_class(),
    ["ui/scrubber"] = widget_class(),
    ["ui/transcript"] = { open = function() end, show = function() end },
    ["ui/trapper"] = {},
    ["ui/network/manager"] = { isConnected = function() return true end },
    ["device"] = { screen = { scaleBySize = function(_, n) return n end, getWidth = function() return 600 end } },
    ["logger"] = { dbg = function() end, warn = function() end, info = function() end },
    ["gettext"] = function(text) return text end,
}
for name, stub in pairs(STUBS) do package.loaded[name] = stub end
local NowPlaying = require("ui/nowplaying")
local Episodes = require("ui/episodes")
for name in pairs(STUBS) do package.loaded[name] = nil end
package.loaded["ui/nowplaying"], package.loaded["ui/episodes"] = nil, nil

--- A backend whose position advances at its rate per wall second; `elapsed`
-- is floored, as mpv_control.lua writes it.
local function rate_backend(duration)
    local backend = {
        name = "fake",
        capabilities = { pause = true, seek = true, volume = true, speed = true },
        position = 0, rate = 1, calls = {}, running = false,
    }
    local function advance(self)
        if self.running and not self.paused then
            self.position = self.position + (clock.now - self.last) * self.rate
        end
        self.last = clock.now
    end
    local function record(self, verb, arg) self.calls[#self.calls + 1] = { verb = verb, arg = arg } end
    function backend:play(_, opts)
        self.running, self.paused, self.position, self.last = true, false, 0, clock.now
        self.rate = opts.speed or 1
        record(self, "play", self.rate)
        return true
    end
    function backend:poll()
        advance(self)
        return { state = self.paused and "paused" or "playing",
            elapsed = tostring(math.floor(self.position)), duration = tostring(duration) }
    end
    function backend:set_speed(rate) advance(self); self.rate = rate; record(self, "speed", rate); return true end
    function backend:seek_to(n) advance(self); self.position = n; record(self, "seek_to", n); return true end
    function backend:seek(n) advance(self); self.position = math.max(0, self.position + n); record(self, "seek", n); return true end
    function backend:pause() advance(self); self.paused = true; return true end
    function backend:resume() advance(self); self.paused = false; return true end
    function backend:stop() self.running = false; return true end
    function backend:set_volume() return true end
    function backend:is_running() return self.running end
    return backend
end

local FEED = "http://x.example/feed.xml"
local EPISODE = { guid = "g-1", feed_url = FEED, title = "Episode", url = "http://x.example/1.mp3", duration = 1800 }
local CHAPTERS = Chapters.normalize({
    { start = 0, title = "Cold open" }, { start = 120, title = "Interview" }, { start = 900, title = "Mail" },
})

--- A library with the show subscribed, a player at `rate` on the fake
-- backend, and now playing open on it, chapters loaded.
local function playing_at(rate, opts)
    opts = opts or {}
    UIManager.tasks, UIManager.shown, clock.now = {}, {}, 0
    local library, dir = fresh_library()
    library:subscribe(FEED, { title = "Show" })
    local writes = 0
    local save = library.save
    library.save = function(self) writes = writes + 1; return save(self) end
    local backend = rate_backend(1800)
    if opts.no_speed then backend.capabilities.speed = nil; backend.set_speed = nil end
    local player = Player.new{ backend_instance = backend }
    player:set_speed(rate)
    player:play{ url = EPISODE.url, title = EPISODE.title, kind = "file" }
    player:tick()
    local screen = NowPlaying.new{ player = player, library = library, episode = EPISODE }
    screen.chapters_loaded, screen.transcript_loaded, screen.chapters = true, true, CHAPTERS
    screen:show()
    return {
        screen = screen, player = player, backend = backend, library = library, dir = dir,
        writes = function() return writes end,
    }
end

local function button(screen, text)
    for _, row in ipairs(screen:_buttons()) do
        for _, candidate in ipairs(row) do
            if candidate.text == text then return candidate end
        end
    end
end

describe("now playing at 1.5×", function()
    it("saves the position in media time, every 15 s of the episode", function()
        local t = playing_at(1.5)
        UIManager.advance(9)
        assert_.equal(0, t.writes(), "saved before 15 s of the episode had played")
        UIManager.advance(1)
        -- 10 wall seconds at 1.5× is 15 s of the episode.
        assert_.equal(1, t.writes())
        assert_.equal(15, t.library:position(EPISODE))
        UIManager.advance(10)
        assert_.equal(2, t.writes())
        assert_.equal(30, t.library:position(EPISODE))
        assert_.equal(30, Library.new{ path = t.dir .. "/library.lua" }:position(EPISODE))
        t.screen:close()
    end)

    it("writes nothing while paused", function()
        local t = playing_at(1.5)
        UIManager.advance(10)
        local writes = t.writes()
        t.player:pause()
        UIManager.advance(120)
        assert_.equal(writes, t.writes(), "a paused episode kept writing")
        t.screen:close()
    end)

    it("does not write the start over the resume point while the resume seek is pending", function()
        local t = playing_at(1.5)
        t.library:set_position(EPISODE, 600)
        UIManager.advance(5)
        assert_.equal(600, t.library:position(EPISODE))
        t.backend:seek_to(600)
        UIManager.advance(1)
        assert_.equal(601, t.library:position(EPISODE), "the resumed position was not saved promptly")
        t.screen:close()
    end)

    it("shows the chapter and the transcript line by media time", function()
        local t = playing_at(1.5)
        -- 80 wall seconds is 120 s of the episode: the second chapter starts.
        UIManager.advance(79)
        assert_.contains(t.screen:_status_text(), "Chapter 1/3: Cold open")
        UIManager.advance(1)
        assert_.contains(t.screen:_status_text(), "Chapter 2/3: Interview")
        t.screen.cues = { { start = 100, stop = 130, text = "Spoken at 1:50" } }
        assert_.contains(t.screen:_status_text(), "Spoken at 1:50")
        t.screen:close()
    end)

    it("jumps between chapters by their media start", function()
        local t = playing_at(1.5)
        UIManager.advance(100) -- 150 s in
        button(t.screen, "Chapter »").callback()
        assert_.equal("seek_to", t.backend.calls[#t.backend.calls].verb)
        assert_.equal(900, t.backend.calls[#t.backend.calls].arg)
        -- "«" within three heard seconds of a start goes to the chapter
        -- before: 2 wall seconds is 3 s of the episode, still inside it.
        UIManager.advance(2)
        assert_.equal("903", t.player.status.elapsed)
        button(t.screen, "« Chapter").callback()
        assert_.equal(120, t.backend.calls[#t.backend.calls].arg)
        -- After four heard seconds it restarts the chapter playing.
        t.backend:seek_to(900)
        UIManager.advance(4)
        button(t.screen, "« Chapter").callback()
        assert_.equal(900, t.backend.calls[#t.backend.calls].arg)
        t.screen:close()
    end)

    it("fills the scrubber, and seeks a tap or a typed time, in media time", function()
        local t = playing_at(1.5)
        UIManager.advance(200) -- 300 s in
        local bar = t.screen:_scrubber(500)
        assert_.equal(300 / 1800, bar.fraction)
        assert_.equal(1800, bar.duration)
        assert_.equal(900, t.screen:_scrub_to(0.5))
        assert_.equal(900, t.backend.calls[#t.backend.calls].arg)
        local Scrub = require("scrub")
        t.screen:_seek_to(Scrub.parse_time("25:00", 1800))
        assert_.equal(1500, t.backend.calls[#t.backend.calls].arg)
        t.screen:close()
    end)

    it("steps ±30 s of the episode", function()
        local t = playing_at(1.5)
        UIManager.advance(40) -- 60 s in
        button(t.screen, "+ 30s").callback()
        assert_.equal(30, t.backend.calls[#t.backend.calls].arg)
        UIManager.advance(1) -- the repaint after a seek
        assert_.equal(91, math.floor(t.backend.position))
        button(t.screen, "− 30s").callback()
        assert_.equal(-30, t.backend.calls[#t.backend.calls].arg)
        t.screen:close()
    end)

    it("shows the speed and the time left at it", function()
        local t = playing_at(1.5)
        UIManager.advance(200) -- 300 s of 1800 in: 1500 s left, 1000 s at 1.5×
        local text = t.screen:_status_text()
        assert_.contains(text, "5:00 / 30:00")
        assert_.contains(text, "1.5× · 16:40 left")
        t.screen:_set_speed(1)
        assert_.falsy(t.screen:_status_text():find("left", 1, true), "a time-left line at 1×")
        t.screen:close()
    end)
end)

describe("now playing speed control", function()
    it("steps the speed, remembers it for the show, and starts the next episode at it", function()
        local t = playing_at(1)
        local middle = button(t.screen, "1×")
        assert_.truthy(middle, "no speed button showing 1×")
        button(t.screen, "Speed +").callback()
        assert_.equal(1.1, t.player.speed)
        assert_.equal(1.1, t.backend.rate)
        assert_.equal(1.1, Library.new{ path = t.dir .. "/library.lua" }:show_speed(FEED))
        assert_.truthy(button(t.screen, "1.1×"), "the button does not show the new speed")
        t.screen:close()

        -- Episodes:_play starts an episode of the show at the show's speed.
        local again = Library.new{ path = t.dir .. "/library.lua" }
        local backend = rate_backend(1800)
        local player = Player.new{ backend_instance = backend }
        UIManager.tasks, UIManager.shown = {}, {}
        Episodes.new{ library = again, get_player = function() return player end }:_play(EPISODE, false)
        assert_.equal(1.1, backend.rate)
        assert_.equal(1.1, backend.calls[1].arg, "the episode did not start at the show's speed")
    end)

    it("stops at the ends of the range", function()
        local t = playing_at(2)
        assert_.falsy(button(t.screen, "Speed +").enabled)
        t.screen:_set_speed(0.8)
        assert_.falsy(button(t.screen, "Speed −").enabled)
        t.screen:close()
    end)

    it("chooses a speed, goes back to the default, and makes one the default", function()
        local t = playing_at(1)
        t.library:set_default_speed(1.2)
        local chooser = t.screen:_choose_speed()
        assert_.truthy(t.screen.asking, "now playing would repaint over the chooser")
        local function pick(text)
            for _, row in ipairs(chooser.buttons) do
                for _, candidate in ipairs(row) do
                    if candidate.text == text then return candidate end
                end
            end
            error("no " .. text .. " in the chooser")
        end
        pick("1.7×").callback()
        assert_.falsy(t.screen.asking)
        assert_.equal(1.7, t.library:show_speed(FEED))
        assert_.equal(1.7, t.backend.rate)

        chooser = t.screen:_choose_speed()
        assert_.contains(chooser.title, "for this show")
        pick("Make 1.7× the default").callback()
        assert_.equal(1.7, t.library:default_speed())

        chooser = t.screen:_choose_speed()
        t.library:set_default_speed(1.2)
        chooser = t.screen:_choose_speed()
        pick("Default (1.2×)").callback()
        assert_.nil_(t.library:show_speed(FEED))
        assert_.equal(1.2, t.player.speed)

        -- A tap outside closes it with no choice, and repainting resumes.
        chooser = t.screen:_choose_speed()
        chooser.tap_close_callback()
        assert_.falsy(t.screen.asking)
        t.screen:close()
    end)

    it("is not offered where the backend has no speed", function()
        local t = playing_at(1, { no_speed = true })
        assert_.nil_(button(t.screen, "Speed +"))
        assert_.nil_(button(t.screen, "1×"))
        assert_.falsy(t.screen:_status_text():find("×", 1, true), "a speed shown with no control")
        t.screen:close()
    end)

    it("keeps the speed for the session when the episode's show is not subscribed", function()
        local t = playing_at(1)
        t.screen.episode = { guid = EPISODE.url, title = "Episode", url = EPISODE.url }
        assert_.truthy(t.screen:_set_speed(1.5))
        assert_.equal(1.5, t.player.speed)
        assert_.nil_(t.library:show_speed(FEED))
        t.screen:close()
    end)
end)

describe("Speed and the poll", function()
    it("keeps saving every 15 s of the episode at any rate", function()
        for _, rate in ipairs({ 0.8, 1, 1.5, 2 }) do
            local t = playing_at(rate)
            UIManager.advance(60)
            local played = math.floor(Speed.media_seconds(60, rate))
            local saved = t.library:position(EPISODE)
            assert_.truthy(played - saved < Speed.SAVE_EVERY + rate,
                string.format("at %s× saved %d of %d", rate, saved, played))
            t.screen:close()
        end
    end)

    it("does not write a resume position back when a poll reports playback ended", function()
        local t = playing_at(1)
        -- Simulate Listening:_on_state marking the episode played and clearing
        -- its resume position when the backend reports EOF as error with "".
        t.player:subscribe(function(state)
            if state == "error" then
                t.library:set_played(EPISODE, true)
            end
        end)
        local orig_poll = t.backend.poll
        t.backend.poll = function(self)
            if clock.now >= 1 then
                return { state = "error", error = "", elapsed = "1795", duration = "1800" }
            end
            return orig_poll(self)
        end
        UIManager.advance(1)
        assert_.truthy(t.library:is_played(EPISODE))
        assert_.equal(0, t.library:position(EPISODE), "poll wrote a resume position onto a finished episode")
        assert_.nil_(t.screen.dialog)
    end)

    it("stops polling immediately if a player listener closes the screen during tick", function()
        local t = playing_at(1)
        local closed = false
        t.player:subscribe(function()
            if not closed and clock.now >= 1 then
                closed = true
                t.screen:close()
            end
        end)
        UIManager.advance(1)
        assert_.truthy(closed)
        assert_.nil_(t.screen.dialog)
        assert_.len(0, UIManager.tasks, "poll rescheduled itself after close during tick")
    end)
end)

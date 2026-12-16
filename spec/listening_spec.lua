-- Playback across KOReader's file manager and reader: main.lua and
-- listening.lua against stand-ins for KOReader's widgets and a UIManager on a
-- clock the spec moves.
--
-- KOReader builds a plugin instance per screen and closes the old one on
-- every switch. These check that the episode belongs to the one shared owner,
-- survives the file manager's instance closing as a book opens, keeps its
-- place in the background, and stops only when KOReader does. The emulator
-- run (`just emulator-smoke`, 2-podcast-switch.lua) does the same in a real
-- KOReader with real screens.

local Chapters = require("feed.chapters")
local Library = require("library")
local MultiTrack = require("multitrack")
local NullBackend = require("koaudio.backends.null")
local Player = require("koaudio.player")

local TEMP_ROOT = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-listening-spec-" .. tostring(os.time())
local counter = 0

local function fresh_library()
    counter = counter + 1
    local dir = TEMP_ROOT .. "/" .. counter
    os.execute("mkdir -p '" .. dir .. "'")
    return Library.new{ path = dir .. "/library.lua", download_dir = dir .. "/episodes" }
end

-- A UIManager on a clock the spec moves, with KOReader's quit().
local clock = { now = 0 }
local UI = { tasks = {}, shown = {}, quits = 0 }
function UI:scheduleIn(seconds, fn) self.tasks[#self.tasks + 1] = { at = clock.now + seconds, fn = fn } end
function UI:nextTick(fn) return self:scheduleIn(0, fn) end
function UI:unschedule(fn)
    for index = #self.tasks, 1, -1 do
        if self.tasks[index].fn == fn then table.remove(self.tasks, index) end
    end
end
function UI:show(widget) self.shown[#self.shown + 1] = widget end
function UI:close(widget)
    for index = #self.shown, 1, -1 do
        if self.shown[index] == widget then table.remove(self.shown, index) end
    end
end
function UI:quit() self.quits = self.quits + 1 end
--- How many scheduled tasks are `fn`.
function UI:count(fn)
    local count = 0
    for _, task in ipairs(self.tasks) do
        if task.fn == fn then count = count + 1 end
    end
    return count
end
--- Runs every task due in the next `seconds`, in order, moving the clock.
function UI.advance(seconds)
    local stop = clock.now + seconds
    while true do
        local next_index
        for index, task in ipairs(UI.tasks) do
            if task.at <= stop and (not next_index or task.at < UI.tasks[next_index].at) then
                next_index = index
            end
        end
        if not next_index then break end
        local task = table.remove(UI.tasks, next_index)
        clock.now = math.max(clock.now, task.at)
        task.fn()
    end
    clock.now = stop
end
--- The last widget shown that has a `kind` of `kind`.
function UI:last(kind)
    for index = #self.shown, 1, -1 do
        if self.shown[index].kind == kind then return self.shown[index] end
    end
end

local function widget(kind)
    local class = {}
    function class:new(fields)
        fields = fields or {}
        fields.kind = kind
        local object = setmetatable(fields, { __index = self })
        if object.init then object:init() end
        return object
    end
    return class
end

local ButtonDialog = widget("ButtonDialog")
function ButtonDialog:getAddedWidgetAvailableWidth() return 500 end
function ButtonDialog:addWidget(added) self.added = added end

local STUBS = {
    ["ui/uimanager"] = UI,
    ["ui/widget/buttondialog"] = ButtonDialog,
    ["ui/widget/infomessage"] = widget("InfoMessage"),
    ["ui/widget/inputdialog"] = widget("InputDialog"),
    ["ui/widget/confirmbox"] = widget("ConfirmBox"),
    ["ui/widget/menu"] = widget("Menu"),
    ["ui/scrubber"] = widget("ScrubBar"),
    ["ui/transcript"] = { open = function() end, show = function() end },
    ["ui/trapper"] = {},
    ["ui/network/manager"] = { isConnected = function() return true end },
    ["ui/episodes"] = {},
    ["ui/subscriptions"] = {},
    ["ui/queue"] = {},
    ["ui/search"] = {},
    ["ui/abs"] = {},
    ["device"] = { screen = { scaleBySize = function(_, n) return n end, getWidth = function() return 600 end } },
    ["logger"] = { dbg = function() end, warn = function() end, info = function() end },
    ["gettext"] = function(text) return text end,
    ["ui/widget/container/widgetcontainer"] = {
        extend = function(base, class)
            class.__index = class
            return setmetatable(class, { __index = base })
        end,
        new = function(class, fields)
            local object = setmetatable(fields or {}, class)
            if object.init then object:init() end
            return object
        end,
    },
}
local UNDER_TEST = { "main", "listening", "ui/nowplaying" }
for name, stub in pairs(STUBS) do package.loaded[name] = stub end
for _, name in ipairs(UNDER_TEST) do package.loaded[name] = nil end
local Podcasts = require("main")
local Listening = require("listening")
local SleepTimer = require("sleeptimer")

local EPISODE = { guid = "g-1", feed_url = "http://x.example/feed.xml", title = "Episode One",
    url = "http://x.example/1.mp3", duration = 1800 }

--- A backend whose position advances at its rate per wall second while it
-- plays, floored as mpv_control.lua writes it.
local function moving_backend()
    local backend = NullBackend.new{}
    backend.position, backend.last = 0, clock.now
    local function advance(self)
        if self.running and not self.paused then
            self.position = self.position + (clock.now - self.last) * (self.speed or 1)
        end
        self.last = clock.now
    end
    function backend:set_speed(rate) advance(self); return NullBackend.set_speed(self, rate) end
    function backend:play(item, opts)
        self.position, self.last, self.paused = 0, clock.now, false
        return NullBackend.play(self, item, opts)
    end
    function backend:poll()
        advance(self)
        if not self.running then return { state = "stopped" } end
        return { state = self.paused and "paused" or "playing",
            elapsed = tostring(math.floor(self.position)), duration = "1800" }
    end
    function backend:pause() advance(self); self.paused = true; return NullBackend.pause(self) end
    function backend:resume() advance(self); self.paused = false; return NullBackend.resume(self) end
    function backend:seek_to(n) advance(self); self.position = n; return true end
    return backend
end

--- moving_backend, ending each file at its length the way mpv does (an
-- `error` with no message). `ended_at` and `opened_at` record the clock.
local function file_backend()
    local backend = moving_backend()
    local play, poll = backend.play, backend.poll
    backend.ended_at, backend.opened_at = {}, {}
    function backend:play(item, opts)
        self.length = item.duration
        self.opened_at[#self.opened_at + 1] = clock.now
        return play(self, item, opts)
    end
    function backend:poll()
        local status = poll(self)
        if self.running and self.length and self.position >= self.length then
            -- When it actually ran out, not when someone looked.
            self.ended_at[#self.ended_at + 1] = clock.now - (self.position - self.length) / (self.speed or 1)
            self.running = false
        end
        if not self.running and self.length then return { state = "error", error = "" } end
        return status
    end
    return backend
end

--- A fresh process: a new shared owner over a fresh library, whose players
-- play through a moving fake backend. `listening.built` counts players.
local function fresh_process()
    UI.tasks, UI.shown, clock.now = {}, {}, 0
    Listening._reset_shared()
    local library = fresh_library()
    local listening = Listening.shared{ library = library }
    listening.sleep = SleepTimer.new{ clock = function() return clock.now end }
    listening.built = 0
    listening._new_player = function()
        listening.built = listening.built + 1
        return Player.new{ backend_instance = moving_backend() }
    end
    return listening, library
end

--- A plugin instance, as KOReader builds one per screen.
local function instance(screen)
    return Podcasts:new{ ui = { name = screen, menu = { registerToMainMenu = function() end } } }
end

--- KOReader's switch as the plugin sees it: CloseWidget to the old screen's
-- instance, then a new instance for the next.
local function switch(from, to_screen)
    if from.onCloseWidget then from:onCloseWidget() end
    return instance(to_screen)
end

local function entry(plugin, text)
    local items = {}
    plugin:addToMainMenu(items)
    for _, e in ipairs(items.podcasts.sub_item_table) do
        if e.text == text then return e end
    end
end

--- Plays EPISODE the way ui/episodes.lua does: the player, then the owner.
local function play(plugin, episode)
    local player = plugin:_get_player()
    assert(player:play{ url = (episode or EPISODE).url, title = (episode or EPISODE).title, kind = "file" })
    player:tick()
    plugin.listening:started(episode or EPISODE)
    return player
end

describe("Playback across the file manager and the reader", function()
    it("gives every screen's instance the same owner and library", function()
        local listening = fresh_process()
        local fm, reader = instance("filemanager"), instance("reader")
        assert_.equal(listening, fm.listening)
        assert_.equal(listening, reader.listening)
        assert_.equal(fm.library, reader.library)
    end)

    it("keeps playing when the file manager closes for a book", function()
        local listening = fresh_process()
        local fm = instance("filemanager")
        local player = play(fm)
        assert_.truthy(listening:is_active())
        local reader = switch(fm, "reader")
        assert_.truthy(listening:is_active(), "opening a book stopped the episode")
        assert_.truthy(player.backend:is_running(), "opening a book stopped the backend")
        assert_.equal("playing", player.state)
        assert_.truthy(entry(reader, "Now playing").enabled_func(), "Now playing is disabled in the reader")
        assert_.truthy(entry(reader, "Stop playback").enabled_func())
        local fm2 = switch(reader, "filemanager")
        assert_.truthy(listening:is_active(), "going back to the file manager stopped it")
        assert_.truthy(entry(fm2, "Now playing").enabled_func())
        listening:stop()
    end)

    it("builds one player and keeps one background tick, however many screens come and go", function()
        local listening = fresh_process()
        local current = instance("filemanager")
        play(current)
        for index = 1, 6 do
            current = switch(current, index % 2 == 1 and "reader" or "filemanager")
            play(current, { guid = "g-" .. index, title = "E" .. index, url = "http://x/" .. index .. ".mp3" })
            assert_.equal(1, UI:count(listening._background), "background ticks after switch " .. index)
        end
        assert_.equal(1, listening.built, "built a player per screen")
        listening:stop()
        assert_.equal(0, UI:count(listening._background), "a tick outlived Stop")
    end)

    it("opens Now playing from the reader's menu for what the file manager started", function()
        local listening = fresh_process()
        local fm = instance("filemanager")
        play(fm)
        assert_.truthy(listening.now_playing, "starting did not open Now playing")
        listening.now_playing:close()
        assert_.nil_(listening.now_playing, "a closed screen is still remembered")
        local reader = switch(fm, "reader")
        entry(reader, "Now playing").callback()
        assert_.truthy(listening.now_playing and listening.now_playing.dialog, "Now playing did not open")
        assert_.equal(EPISODE, listening.now_playing.episode)
        assert_.contains(UI:last("ButtonDialog").title, "Episode One")
        entry(reader, "Stop playback").callback()
        assert_.falsy(listening:is_active())
        assert_.nil_(listening.now_playing, "Stop left Now playing open")
    end)

    it("keeps the place in the background with Now playing closed, by media time", function()
        local listening, library = fresh_process()
        local fm = instance("filemanager")
        play(fm)
        listening.now_playing:close()
        switch(fm, "reader")
        UI.advance(60)
        local saved = Library.new{ path = library.path, download_dir = library.download_dir }:position(EPISODE)
        assert_.truthy(saved >= 45 and saved <= 60, "saved " .. saved .. " after a minute")
        -- Paused: no more writes.
        listening.player:pause()
        local writes = 0
        local save = library.save
        library.save = function(self) writes = writes + 1; return save(self) end
        UI.advance(120)
        assert_.equal(0, writes, "a paused episode kept writing")
        library.save = save
        listening:stop()
    end)

    it("does not write twice while Now playing saves for itself", function()
        local listening, library = fresh_process()
        local fm = instance("filemanager")
        play(fm)
        local writes = 0
        local save = library.save
        library.save = function(self) writes = writes + 1; return save(self) end
        UI.advance(60)
        library.save = save
        -- Now playing writes every 15 s of media; the background adds none.
        assert_.truthy(writes <= 4, writes .. " writes in a minute")
        listening:stop()
    end)

    it("stops ticking when the episode ends on its own", function()
        local listening = fresh_process()
        local fm = instance("filemanager")
        local player = play(fm)
        listening.now_playing:close()
        player.backend.running = false
        UI.advance(10)
        assert_.falsy(listening:is_active())
        assert_.equal(0, UI:count(listening._background))
        assert_.falsy(entry(fm, "Now playing").enabled_func())
    end)

    for _, speed in ipairs({ 1, 1.5 }) do
        it(string.format("at %g×, opens a book's next file within a moment of the last one ending, " ..
            "with Now playing closed", speed), function()
            local listening = fresh_process()
            local backend = file_backend()
            listening._new_player = function()
                return MultiTrack.install(Player.new{ backend_instance = backend })
            end
            local fm = instance("filemanager")
            local player = fm:_get_player()
            player:set_speed(speed)
            local book = { guid = "book-1", feed_url = "abs://book", title = "A Book", kind = "file",
                url = "track-1", tracks = { { url = "track-1", duration = 31.6 },
                    { url = "track-2", duration = 47.3 }, { url = "track-3", duration = 20 } } }
            assert(player:play(book))
            player:tick()
            listening:started(book)
            listening.now_playing:close()
            UI.advance(95 / speed)
            assert_.len(2, backend.ended_at)
            assert_.len(3, backend.opened_at)
            for index = 1, 2 do
                local gap = backend.opened_at[index + 1] - backend.ended_at[index]
                assert_.truthy(gap >= 0 and gap <= 0.3,
                    string.format("file %d: the next opened %.2f s after it ended", index, gap))
            end
            listening:stop()
        end)
    end

    for _, event in ipairs({ "onExit", "onRestart", "onPowerOff", "onReboot" }) do
        it("stops on " .. event:sub(3) .. " from whichever screen is up, and keeps the place", function()
            local listening, library = fresh_process()
            local fm = instance("filemanager")
            local player = play(fm)
            listening.now_playing:close()
            local reader = switch(fm, "reader")
            UI.advance(8)
            reader[event](reader)
            assert_.falsy(listening:is_active())
            assert_.falsy(player.backend:is_running())
            assert_.equal(0, UI:count(listening._background))
            local saved = Library.new{ path = library.path, download_dir = library.download_dir }:position(EPISODE)
            assert_.equal(8, saved)
        end)
    end

    it("stops when KOReader quits with no event at all", function()
        local listening = fresh_process()
        local player = play(instance("filemanager"))
        local quits = UI.quits
        UI:quit()
        assert_.falsy(listening:is_active())
        assert_.falsy(player.backend:is_running())
        assert_.equal(quits + 1, UI.quits, "KOReader's own quit was not called")
    end)

    it("wraps quit once, however many owners and instances there are", function()
        fresh_process()
        local wrapped = UI.quit
        Listening._hook_quit()
        fresh_process()
        instance("filemanager")
        instance("reader")
        assert_.equal(wrapped, UI.quit)
    end)

    it("still quits when stopping fails", function()
        local listening = fresh_process()
        listening.stop = function() error("backend wedged") end
        local quits = UI.quits
        UI:quit()
        assert_.equal(quits + 1, UI.quits)
        listening.stop = nil
    end)

    it("says so when nothing is playing", function()
        local listening = fresh_process()
        local fm = instance("filemanager")
        assert_.falsy(entry(fm, "Now playing").enabled_func())
        assert_.nil_(listening:show_now_playing())
        assert_.contains(UI:last("InfoMessage").text, "Nothing is playing")
    end)
end)

local CHAPTERS = Chapters.normalize({
    { start = 0, title = "Cold open" }, { start = 120, title = "Interview" }, { start = 900, title = "Mail" },
})

local function saved(library)
    return Library.new{ path = library.path, download_dir = library.download_dir }:position(EPISODE)
end

--- Every button text in a ButtonDialog's rows.
local function texts(dialog)
    local list = {}
    for _, row in ipairs(dialog.buttons) do
        for _, button in ipairs(row) do list[#list + 1] = button.text end
    end
    return list
end

local function button(dialog, text)
    for _, row in ipairs(dialog.buttons) do
        for _, b in ipairs(row) do
            if b.text == text then return b end
        end
    end
end

describe("The sleep timer across screens", function()
    it("fires with Now playing closed and a book open: keeps the place, stops, says so, restores the volume", function()
        local listening, library = fresh_process()
        local fm = instance("filemanager")
        local player = play(fm)
        listening.now_playing:close()
        switch(fm, "reader")
        local volume = player.volume
        assert_.truthy(listening:set_sleep(15))
        UI.advance(899)
        assert_.truthy(listening:is_active(), "stopped early")
        assert_.truthy(player.volume < 5, "no fade in the last minute: " .. player.volume)
        UI.advance(2)
        assert_.falsy(listening:is_active(), "the timer never fired")
        assert_.falsy(player.backend:is_running())
        assert_.contains(UI:last("InfoMessage").text, "Sleep timer")
        assert_.truthy(math.abs(saved(library) - 900) <= 1, "saved " .. saved(library))
        assert_.equal(volume, player.volume, "the next episode would start faded")
        assert_.falsy(listening.sleep:is_active())
        assert_.equal(0, UI:count(listening._background))
    end)

    it("at 1.5×, stops at the end of the chapter after its media time over the speed", function()
        local listening, library = fresh_process()
        local fm = instance("filemanager")
        local player = fm:_get_player()
        player:set_speed(1.5)
        play(fm)
        UI.advance(100)
        -- 150 s into the episode; the chapter ends at 900: 750 media
        -- seconds, 500 wall seconds at 1.5×.
        assert_.truthy(listening:set_sleep("chapter", { chapters = CHAPTERS, duration = 1800 }))
        assert_.equal(9, listening:sleep_minutes())
        assert_.contains(listening:sleep_text(), "end of chapter")
        UI.advance(499)
        assert_.truthy(listening:is_active(), "stopped before the chapter ended")
        UI.advance(2)
        assert_.falsy(listening:is_active(), "did not stop at the end of the chapter")
        local at = saved(library)
        assert_.truthy(at >= 900 and at <= 902, "saved " .. at)
    end)

    it("at 1.5×, a timer of minutes still counts wall minutes", function()
        local listening, library = fresh_process()
        local fm = instance("filemanager")
        fm:_get_player():set_speed(1.5)
        play(fm)
        listening:set_sleep(30)
        UI.advance(1799)
        assert_.truthy(listening:is_active())
        UI.advance(2)
        assert_.falsy(listening:is_active())
        assert_.truthy(math.abs(saved(library) - 2700) <= 2, "saved " .. saved(library))
    end)

    it("holds its minutes while paused", function()
        local listening = fresh_process()
        local player = play(instance("filemanager"))
        listening:set_sleep(15)
        UI.advance(300)
        player:pause()
        UI.advance(600)
        assert_.equal(10, listening:sleep_minutes())
        player:resume()
        UI.advance(599)
        assert_.truthy(listening:is_active(), "the paused time was counted")
        UI.advance(2)
        assert_.falsy(listening:is_active())
    end)

    it("is cancelled by Stop on Now playing, by Stop playback, and by the episode ending", function()
        local listening = fresh_process()
        local fm = instance("filemanager")
        play(fm)
        listening:set_sleep(15)
        button(UI:last("ButtonDialog"), "Stop").callback()
        assert_.falsy(listening.sleep:is_active(), "Now playing's Stop left the timer running")

        play(fm)
        listening:set_sleep(15)
        entry(fm, "Stop playback").callback()
        assert_.falsy(listening.sleep:is_active())

        local player = play(fm)
        listening:set_sleep(15)
        listening.now_playing:close()
        player.backend.running = false
        UI.advance(10)
        assert_.falsy(listening.sleep:is_active(), "outlived the episode")
    end)

    it("keeps a timer of minutes for the next episode, but not an end-of-chapter one", function()
        local listening = fresh_process()
        local fm = instance("filemanager")
        play(fm)
        listening:set_sleep(15)
        play(fm, { guid = "g-2", title = "Two", url = "http://x.example/2.mp3", duration = 1800 })
        assert_.equal("minutes", listening.sleep.mode)
        UI.advance(10)
        listening:set_sleep("episode", { duration = 1800 })
        assert_.equal("episode", listening.sleep.mode)
        play(fm, { guid = "g-3", title = "Three", url = "http://x.example/3.mp3", duration = 1800 })
        assert_.falsy(listening.sleep:is_active())
    end)

    it("is offered on Now playing, the chapter end only with chapters", function()
        local listening = fresh_process()
        local fm = instance("filemanager")
        play(fm)
        local screen = listening.now_playing
        assert_.truthy(button(UI:last("ButtonDialog"), "Sleep timer"), "no Sleep timer button")
        local chooser = screen:_choose_sleep()
        local offered = table.concat(texts(chooser), "|")
        for _, minutes in ipairs(SleepTimer.CHOICES) do
            assert_.contains(offered, minutes .. " min")
        end
        assert_.contains(offered, "End of episode")
        assert_.falsy(offered:find("End of chapter", 1, true), "End of chapter without chapters")
        assert_.falsy(button(chooser, "Turn off").enabled, "Turn off with no timer")
        assert_.falsy(chooser.title:find("cannot fade", 1, true))
        button(chooser, "30 min").callback()
        assert_.equal(30, listening:sleep_minutes())
        assert_.truthy(button(UI:last("ButtonDialog"), "Sleep: 30 min"), "the button does not show the time")
        assert_.contains(UI:last("ButtonDialog").title, "Sleep timer: 30 min")

        screen.chapters = CHAPTERS
        UI.advance(5)
        chooser = screen:_choose_sleep()
        assert_.truthy(button(chooser, "End of chapter"), "no End of chapter with chapters")
        assert_.truthy(button(chooser, "Turn off").enabled)
        button(chooser, "End of chapter").callback()
        assert_.equal("chapter", listening.sleep.mode)
        chooser = screen:_choose_sleep()
        button(chooser, "Turn off").callback()
        assert_.falsy(listening.sleep:is_active())
        listening:stop()
    end)

    it("says it will just stop on a backend that cannot change the volume live", function()
        local listening = fresh_process()
        local player = play(instance("filemanager"))
        player.backend.capabilities = { pause = true, seek = true, volume = false }
        local chooser = listening.now_playing:_choose_sleep()
        assert_.contains(chooser.title, "cannot fade the volume")
        listening:stop()
    end)
end)

Listening._reset_shared()
for name in pairs(STUBS) do package.loaded[name] = nil end
for _, name in ipairs(UNDER_TEST) do package.loaded[name] = nil end
os.execute("rm -rf '" .. TEMP_ROOT .. "'")

describe("Telling Audiobookshelf where playback stopped", function()
    --- Records every call to listening.on_sync, with the place saved by then.
    local function recorder(listening, library)
        local calls = {}
        listening.on_sync = function(reason)
            calls[#calls + 1] = { reason = reason, saved = saved(library) }
        end
        return calls
    end

    it("sends on a pause, after saving the place, and once per pause", function()
        local listening, library = fresh_process()
        local calls = recorder(listening, library)
        local fm = instance("filemanager")
        local player = play(fm)
        listening.now_playing:close()
        UI.advance(20)
        player:pause()
        UI.advance(30)
        assert_.len(1, calls, "calls: " .. #calls)
        assert_.equal("pause", calls[1].reason)
        assert_.truthy(calls[1].saved >= 18, "the place was not saved before the send: " .. calls[1].saved)
        player:resume()
        UI.advance(10)
        player:pause()
        UI.advance(10)
        assert_.len(2, calls)
        listening:stop()
    end)

    it("sends on a stop, after saving the place", function()
        local listening, library = fresh_process()
        local calls = recorder(listening, library)
        local fm = instance("filemanager")
        play(fm)
        UI.advance(40)
        listening:stop()
        assert_.equal("stop", calls[#calls].reason)
        assert_.truthy(calls[#calls].saved >= 38, "saved " .. calls[#calls].saved)
    end)

    it("sends when the sleep timer stops playback", function()
        local listening, library = fresh_process()
        local calls = recorder(listening, library)
        local fm = instance("filemanager")
        play(fm)
        listening.now_playing:close()
        listening:set_sleep(15)
        UI.advance(901)
        assert_.falsy(listening:is_active())
        local reasons = {}
        for _, call in ipairs(calls) do reasons[call.reason] = call.saved end
        assert_.truthy(reasons.sleep, "no send when the timer fired")
        assert_.truthy(math.abs(reasons.sleep - 900) <= 1, "saved " .. tostring(reasons.sleep))
    end)

    it("keeps playing when the send fails", function()
        local listening = fresh_process()
        listening.on_sync = function() error("boom") end
        local fm = instance("filemanager")
        local player = play(fm)
        player:pause()
        UI.advance(5)
        player:resume()
        UI.advance(5)
        assert_.truthy(listening:is_active())
        listening:stop()
    end)
end)

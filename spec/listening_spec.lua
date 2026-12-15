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

local Library = require("library")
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

local EPISODE = { guid = "g-1", feed_url = "http://x.example/feed.xml", title = "Episode One",
    url = "http://x.example/1.mp3", duration = 1800 }

--- A backend whose position advances one second per wall second while it
-- plays, floored as mpv_control.lua writes it.
local function moving_backend()
    local backend = NullBackend.new{}
    backend.position, backend.last = 0, clock.now
    local function advance(self)
        if self.running and not self.paused then self.position = self.position + (clock.now - self.last) end
        self.last = clock.now
    end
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

--- A fresh process: a new shared owner over a fresh library, whose players
-- play through a moving fake backend. `listening.built` counts players.
local function fresh_process()
    UI.tasks, UI.shown, clock.now = {}, {}, 0
    Listening._reset_shared()
    local library = fresh_library()
    local listening = Listening.shared{ library = library }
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

Listening._reset_shared()
for name in pairs(STUBS) do package.loaded[name] = nil end
for _, name in ipairs(UNDER_TEST) do package.loaded[name] = nil end
os.execute("rm -rf '" .. TEMP_ROOT .. "'")

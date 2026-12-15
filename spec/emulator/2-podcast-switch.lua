-- Plays an episode at 1.5× in real KOReader and moves between the file
-- manager and books, checking that it survives every switch, keeps its place
-- in the background, that the sleep timer's chooser works on the real
-- widgets and the timer fires from the background tick in the reader, and
-- that it stops on exit. Not shipped; a dev harness, run by
-- `tools/emulator.sh smoke` in its own KOReader process after the widget
-- smoke test.
--
-- KOReader builds a new plugin instance for every screen and closes the old
-- one as it goes, so this needs the real FileManager and ReaderUI coming and
-- going, which takes UI ticks. Each step waits for a condition rather than
-- running straight through.
--
-- Environment:
--   PODCAST_SWITCH_BOOKS   directory holding book-a.txt and book-b.txt
--   PODCAST_SWITCH_EXIT    "event" (default): leave through KOReader's Exit
--                          event, as the menu and the Kobo do.
--                          "close": close the file manager with no event, as
--                          its own Exit confirmation does.
--   PODCAST_SMOKE_MPV_URL  optional: play this URL (a local HTTP MP3) through
--                          the backend this machine detects (mpv; silence it
--                          with an MPV_HOME holding "ao=null"), so a real
--                          player process has to survive. Unset: a fake
--                          backend whose position follows the wall clock,
--                          which is what CI runs.
--
-- 8-podcast-switch-exit.lua runs after KOReader's main loop has returned and
-- reports the result; the tally is shared through PODCAST_SWITCH.
local Event = require("ui/event")
local UIManager = require("ui/uimanager")
local logger = require("logger")

local PLUGIN_DIR = "plugins/podcast.koplugin"
package.path = PLUGIN_DIR .. "/?.lua;" .. package.path

local tally = { pass = 0, fail = 0 }
PODCAST_SWITCH = tally -- luacheck: ignore

local BOOKS = assert(os.getenv("PODCAST_SWITCH_BOOKS"), "PODCAST_SWITCH_BOOKS not set")
local URL = os.getenv("PODCAST_SMOKE_MPV_URL")
if URL == "" then URL = nil end
local EXIT = os.getenv("PODCAST_SWITCH_EXIT") or "event"

local function record(ok, name, err)
    if ok then
        tally.pass = tally.pass + 1
        logger.warn("SMOKE PASS: " .. name)
    else
        tally.fail = tally.fail + 1
        logger.warn("SMOKE FAIL: " .. name .. " -- " .. tostring(err))
    end
end
tally.record = record

local FileManager = require("apps/filemanager/filemanager")
local ReaderUI = require("apps/reader/readerui")
local Library = require("library")
local Listening = require("listening")

local EPISODE = { guid = "switch-guid-1", feed_url = "http://127.0.0.1:9/feed.xml",
    title = "Switch Episode", url = URL or "http://127.0.0.1:9/never.mp3", duration = 600 }

local listening, player
local backend_pids = {}

--- The one tick the owner keeps in the background, counted in UIManager's
-- queue: a second one would mean something built its own.
local function background_tasks()
    local count = 0
    for _, task in ipairs(UIManager._task_queue) do
        if listening._background and task.action == listening._background then count = count + 1 end
    end
    return count
end

--- This plugin's instance on a screen: KOReader keys it by the directory
-- name, so it is found by what it does.
local function plugin_of(ui)
    if not ui then return nil end
    for _, value in pairs(ui) do
        if type(value) == "table" and value.listening and value.addToMainMenu then return value end
    end
end

local function backend_pid()
    return listening.player.backend and listening.player.backend.pid
end

--- What has to hold wherever we are: one owner, one player, still playing,
-- the backend still running, one background tick.
local function assert_playing(where)
    local ui = ReaderUI.instance or FileManager.instance
    local plugin = plugin_of(ui)
    assert(plugin, where .. ": no podcast instance on the current screen")
    assert(plugin.listening == listening, where .. ": this screen has a different owner")
    assert(listening.player == player, where .. ": a second player was built")
    assert(listening:is_active(), where .. ": the episode stopped (state " .. tostring(player.state) .. ")")
    assert(player.backend:is_running(), where .. ": the backend is not running")
    if backend_pid() then backend_pids[backend_pid()] = true end
    local ticks = background_tasks()
    assert(ticks == 1, where .. ": expected one background tick, found " .. ticks)
end

local function menu_entry(plugin, text)
    local items = {}
    plugin:addToMainMenu(items)
    for _, entry in ipairs(items.podcasts.sub_item_table) do
        if entry.text == text then return entry end
    end
end

local function open_book(name)
    ReaderUI:showReader(BOOKS .. "/" .. name)
end

local function reader_open(name)
    return function()
        local reader = ReaderUI.instance
        return reader and reader.document and reader.document.file:match(name .. "$")
            and not FileManager.instance
    end
end

local function file_manager_open()
    return FileManager.instance ~= nil and ReaderUI.instance == nil
end

local function saved_position()
    return Library.new{ path = listening.library.path, download_dir = listening.library.download_dir }
        :position(EPISODE)
end

--- A fresh KOReader home starts with a notice under the file manager, which
-- would keep the window stack from emptying. Leaves only the current screen,
-- so closing it is what makes the main loop quit, as on a device in use.
local function close_leftovers()
    local screen = ReaderUI.instance or FileManager.instance
    for i = #UIManager._window_stack, 1, -1 do
        local widget = UIManager._window_stack[i].widget
        if widget ~= screen then
            logger.warn("SMOKE switch closing leftover: " .. tostring(widget.name or widget.text or widget))
            UIManager:close(widget)
        end
    end
end

--- Without a URL: a backend whose position follows the wall clock at its
-- rate while it plays, so the background save and the sleep timer have
-- something to go by.
local function wall_clock_backend()
    local NullBackend = require("koaudio.backends.null")
    local backend = NullBackend.new{}
    local started, paused_at, paused_for
    function backend:play(item, opts)
        started, paused_at, paused_for = os.time(), nil, 0
        return NullBackend.play(self, item, opts)
    end
    function backend:pause() paused_at = os.time(); return NullBackend.pause(self) end
    function backend:resume()
        if paused_at then paused_for = paused_for + os.time() - paused_at end
        paused_at = nil
        return NullBackend.resume(self)
    end
    function backend:poll()
        if not self.running then return { state = "stopped" } end
        local now = paused_at or os.time()
        return { state = paused_at and "paused" or "playing",
            elapsed = tostring(math.floor((now - started - paused_for) * (self.speed or 1))), duration = "600" }
    end
    return backend
end

local fm_instance
local steps = {
    { "start an episode from the file manager", function()
        assert(FileManager.instance, "KOReader did not start in the file manager")
        fm_instance = plugin_of(FileManager.instance)
        assert(fm_instance, "no podcast instance in the file manager")
        listening = fm_instance.listening
        assert(listening == Listening.shared(), "the instance is not using the shared owner")
        if not URL then
            local Player = require("koaudio.player")
            listening._new_player = function()
                return Player.new{ backend_instance = wall_clock_backend() }
            end
        end
        player = fm_instance:_get_player()
        logger.warn("SMOKE switch backend: " .. tostring(player.backend_name))
        assert(player:set_speed(1.5), "the backend cannot change speed")
        -- As ui/episodes.lua does: the player, then the owner.
        assert(player:play{ url = EPISODE.url, title = EPISODE.title, kind = "file" })
        listening:started(EPISODE)
        assert(listening.now_playing and listening.now_playing.dialog, "Now playing did not open")
    end, function() return player:tick() == "playing" end, 20 },

    { "playing in the file manager", function()
        assert_playing("file manager")
        if backend_pid() then logger.warn("SMOKE switch backend pid: " .. tostring(backend_pid())) end
        listening.now_playing:close()
    end },

    { "open a book: the episode survives", function() open_book("book-a.txt") end, reader_open("book%-a.txt") },

    { "in the reader: same owner, same player, one tick", function()
        assert_playing("reader")
        assert(plugin_of(ReaderUI.instance) ~= fm_instance, "expected a new instance for the reader")
    end },

    { "the reader's menu offers Podcasts, with Now playing and Stop enabled", function()
        local reader = ReaderUI.instance
        local plugin = plugin_of(reader)
        local registered = false
        for _, widget in ipairs(reader.menu.registered_widgets or {}) do
            if widget == plugin then registered = true end
        end
        assert(registered, "the plugin is not registered in the reader's main menu")
        local now = menu_entry(plugin, "Now playing")
        local stop = menu_entry(plugin, "Stop playback")
        assert(now and now.enabled_func(), "Now playing is not enabled in the reader")
        assert(stop and stop.enabled_func(), "Stop playback is not enabled in the reader")
        now.callback()
        assert(listening.now_playing and listening.now_playing.dialog, "Now playing did not open from the reader")
        assert(listening.now_playing.episode == EPISODE, "Now playing opened on another episode")
        listening.now_playing:close()
    end },

    { "the reader's own menu opens, lists Podcasts, and closes over the episode", function()
        local reader = ReaderUI.instance
        reader.menu:onShowMenu()
        assert(reader.menu.menu_container, "the reader menu did not open")
        local found = false
        for _, tab in ipairs(reader.menu.tab_item_table or {}) do
            for _, item in ipairs(tab) do
                if item.text == "Podcasts" then found = true end
            end
        end
        assert(found, "no Podcasts entry in any tab of the reader's menu")
        reader.menu:onCloseReaderMenu()
        assert_playing("after the reader menu")
    end },

    { "the place is kept in the background while reading, Now playing closed", function()
        assert(not listening.now_playing, "Now playing is still open")
    end, function() return saved_position() >= 15 end, 45 },

    { "back to the file manager", function() ReaderUI.instance:onHome() end, file_manager_open },

    { "in the file manager again: the same owner", function()
        assert_playing("file manager again")
        assert(plugin_of(FileManager.instance) ~= fm_instance, "expected a new file-manager instance")
        assert(menu_entry(plugin_of(FileManager.instance), "Now playing").enabled_func())
    end },

    { "open another book", function() open_book("book-b.txt") end, reader_open("book%-b.txt") },

    { "switch books from inside the reader", function()
        assert_playing("book b")
        ReaderUI.instance:switchDocument(BOOKS .. "/book-a.txt")
    end, reader_open("book%-a.txt") },

    { "suspend and resume", function()
        assert_playing("book a, second time")
        UIManager:broadcastEvent(Event:new("Suspend"))
        assert_playing("suspended")
        UIManager:broadcastEvent(Event:new("Resume"))
    end },

    { "after resume: still playing", function() assert_playing("resumed") end },

    { "the sleep timer's chooser on Now playing, with the real widgets", function()
        menu_entry(plugin_of(ReaderUI.instance), "Now playing").callback()
        local screen = listening.now_playing
        assert(screen and screen.dialog, "Now playing did not open")
        local function find(dialog, text)
            for _, row in ipairs(dialog.buttons) do
                for _, b in ipairs(row) do if b.text == text then return b end end
            end
        end
        assert(find(screen.dialog, "Sleep timer"), "no Sleep timer button")
        local chooser = screen:_choose_sleep()
        for _, text in ipairs({ "15 min", "30 min", "45 min", "60 min", "90 min", "End of episode", "Turn off" }) do
            assert(find(chooser, text), "the chooser has no " .. text)
        end
        find(chooser, "30 min").callback()
        assert(listening:sleep_minutes() == 30, "30 min was not set: " .. tostring(listening:sleep_minutes()))
        assert(find(screen.dialog, "Sleep: 30 min"), "Now playing does not show the timer")
        find(screen:_choose_sleep(), "Turn off").callback()
        assert(not listening.sleep:is_active(), "Turn off left it on")
        screen:close()
    end },

    { "at 1.5×, the end of a chapter stops it from the background tick in the reader", function()
        assert(not listening.now_playing, "Now playing is open")
        player:tick()
        local at = tonumber(player.status.elapsed)
        local Chapters = require("feed.chapters")
        -- Six media seconds to the next chapter: four wall seconds at 1.5×.
        tally.chapter_end = at + 6
        tally.volume = player.volume
        assert(listening:set_sleep("chapter", {
            chapters = Chapters.normalize({ { start = 0 }, { start = tally.chapter_end } }), duration = 600,
        }), "the chapter timer was refused")
        assert(listening.sleep:remaining(player) <= 4.01, "more than 4 s left: " .. listening.sleep:remaining(player))
        tally.slept_from = os.time()
    end, function() return not listening:is_active() end, 20 },

    { "slept: the place saved at the chapter end, stopped, the volume back, no tick left", function()
        local took = os.time() - tally.slept_from
        assert(took >= 2 and took <= 9, "stopped after " .. took .. " s, not about 4")
        local saved = saved_position()
        assert(saved >= tally.chapter_end and saved <= tally.chapter_end + 3,
            "saved " .. saved .. ", the chapter ends at " .. tally.chapter_end)
        assert(not player.backend:is_running(), "the backend is still running")
        assert(player.volume == tally.volume, "the volume was left at " .. tostring(player.volume))
        assert(background_tasks() == 0, "a background tick outlived the timer")
        assert(not listening.sleep:is_active())
        assert(ReaderUI.instance, "the reader closed")
        assert(not menu_entry(plugin_of(ReaderUI.instance), "Now playing").enabled_func())
    end },

    { "play again from the reader", function()
        assert(player:play{ url = EPISODE.url, title = EPISODE.title, kind = "file" })
        listening:started(EPISODE)
        listening.now_playing:close()
    end, function() return player:tick() == "playing" end, 20 },

    { "playing again in the reader", function() assert_playing("reader, replayed") end },
}

if EXIT == "close" then
    -- The file manager's own Exit confirmation closes it and sends no event;
    -- the main loop quits on the empty window stack.
    steps[#steps + 1] = { "back to the file manager to leave", function()
        ReaderUI.instance:onHome()
    end, file_manager_open }
    steps[#steps + 1] = { "close the file manager with no Exit event", function()
        assert_playing("file manager, before closing")
        close_leftovers()
        tally.closed_at = os.time()
        FileManager.instance:onClose()
    end }
else
    steps[#steps + 1] = { "the Exit event stops playback at once and keeps the place", function()
        close_leftovers()
        player:tick()
        local at = tonumber(player.status.elapsed) or 0
        tally.closed_at = os.time()
        UIManager:broadcastEvent(Event:new("Exit"))
        assert(not listening:is_active(), "still playing after Exit")
        assert(not player.backend:is_running(), "backend still running after Exit")
        assert(background_tasks() == 0, "a background tick survived Exit")
        local saved = saved_position()
        assert(saved >= at and saved <= at + 2, "saved " .. saved .. ", playing at " .. at)
    end }
end

tally.listening = function() return listening end
tally.saved_position = saved_position
tally.pids = backend_pids

-- One step at a time: run it, then poll its condition every quarter second.
local index = 0
local function run_next()
    index = index + 1
    local step = steps[index]
    if not step then return end
    local name, body, ready, timeout = step[1], step[2], step[3], step[4] or 15
    local ok, err = pcall(body)
    if not ok or not ready then
        record(ok, name, err)
        if ok then UIManager:scheduleIn(0.5, run_next) else UIManager:quit() end
        return
    end
    local deadline = os.time() + timeout
    local function wait()
        local done, result = pcall(ready)
        if done and result then
            record(true, name)
            UIManager:scheduleIn(0.5, run_next)
        elseif os.time() > deadline or not done then
            record(false, name, done and "timed out waiting" or result)
            UIManager:quit()
        else
            UIManager:scheduleIn(0.25, wait)
        end
    end
    UIManager:scheduleIn(0.25, wait)
end

-- Give the file manager a moment to finish starting.
UIManager:scheduleIn(1, run_next)

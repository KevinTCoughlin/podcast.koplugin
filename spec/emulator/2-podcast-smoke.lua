-- Smoke-tests podcast.koplugin's widgets inside real KOReader.
-- Priority 2 = runs after UIManager is ready. Not shipped; a dev harness.
local UIManager = require("ui/uimanager")
local logger = require("logger")

local PLUGIN_DIR = "plugins/podcast.koplugin"
package.path = PLUGIN_DIR .. "/?.lua;" .. package.path

local pass, fail, skipped = 0, 0, 0
--- Run before KOReader quits, whatever failed: a real player process must
-- not outlive the smoke test.
local cleanups = {}

-- Set PODCAST_SMOKE_OFFLINE=1 to skip the steps that fetch a real feed. The
-- widget steps are deterministic and must never fail quietly, so CI runs this
-- offline and hard-fails, and checks live feeds separately.
local OFFLINE = os.getenv("PODCAST_SMOKE_OFFLINE") == "1"

local FEED_URL = "https://feeds.npr.org/510289/podcast.xml"

local function step(name, body, needs_network)
    if needs_network and OFFLINE then
        skipped = skipped + 1
        logger.warn("SMOKE SKIP: " .. name .. " (offline)")
        return
    end
    local ok, err = pcall(body)
    if ok then
        pass = pass + 1
        logger.warn("SMOKE PASS: " .. name)
    else
        fail = fail + 1
        logger.warn("SMOKE FAIL: " .. name .. " -- " .. tostring(err))
    end
end

--- A step that has to wait for work running in the background: polls `ready`
-- every quarter second and runs `body` as a step once it is true, or once
-- `timeout` seconds have passed (when `body` is expected to fail).
local waiting = 0
local function step_when(name, ready, body, timeout)
    waiting = waiting + 1
    local deadline = os.time() + (timeout or 30)
    local function poll()
        local ok, is_ready = pcall(ready)
        if (ok and is_ready) or os.time() >= deadline then
            step(name, body)
            waiting = waiting - 1
        else
            UIManager:scheduleIn(0.25, poll)
        end
    end
    UIManager:scheduleIn(0.25, poll)
end

--- Drops `url` from the shared feed cache and leaves every other entry alone.
-- Steps share that cache with background work still to run: the auto-refresh
-- subprocess reads a copy primed for it seconds later, after the synchronous
-- steps below have finished, so no step may empty the whole cache.
local function forget_cached(url)
    local cache = require("net.feedcache").new{}
    local keep = {}
    for cached in pairs(cache.feeds) do
        if cached ~= url then keep[#keep + 1] = cached end
    end
    cache:prune(keep)
end

UIManager:scheduleIn(1, function()
    local DateTime, Episodes, Fetch, Library, NowPlaying, Parser, Subscriptions
    local NullBackend, Player

    step("require plugin modules", function()
        DateTime = require("feed.datetime")
        Episodes = require("ui/episodes")
        Fetch = require("net.fetch")
        Library = require("library")
        NowPlaying = require("ui/nowplaying")
        Parser = require("feed.parser")
        Subscriptions = require("ui/subscriptions")
        NullBackend = require("koaudio.backends.null")
        Player = require("koaudio.player")
    end)

    step("require main.lua the way PluginLoader does", function()
        assert(require("main"), "main.lua returned nothing")
    end)

    local library
    step("Library lands in KOReader's data directories", function()
        library = Library.new{}
        local DataStorage = require("datastorage")
        assert(library.path:find(DataStorage:getSettingsDir(), 1, true),
            "library path is not under the settings dir: " .. library.path)
        assert(library.download_dir:find(DataStorage:getDataDir(), 1, true),
            "download dir is not under the data dir: " .. library.download_dir)
    end)

    local episode
    step("subscribe and persist through a real save/load cycle", function()
        library:subscribe(FEED_URL, { title = "Smoke Show", author = "Tester" })
        library:apply_refresh(FEED_URL, { title = "Smoke Show", count = 42 })
        assert(library:save(), "save failed")

        local reloaded = Library.new{}
        assert(#reloaded:subscriptions() == 1)
        assert(reloaded:subscriptions()[1].title == "Smoke Show")
        assert(reloaded:subscriptions()[1].episode_count == 42)
    end)

    step("episode state survives a reload", function()
        episode = {
            guid = "smoke-guid-1",
            title = "Smoke Episode",
            url = "http://example.org/ep.mp3",
            duration = 1800,
            published = 1768452474,
            description = "Some show notes.",
        }
        library:set_position(episode, 125)
        library:save()
        assert(Library.new{}:position(episode) == 125)
    end)

    step("episode_path stays inside the download directory", function()
        local hostile = { guid = "../../etc/passwd", url = "http://x/a.mp3" }
        local path = library:episode_path(hostile)
        assert(not path:find("%.%./"), "path traversal survived: " .. path)
        assert(path:find(library.download_dir, 1, true) == 1, "escaped the download dir")
    end)

    local player
    step("Player with a null backend", function()
        player = Player.new{
            backend_instance = NullBackend.new{ scripted = {
                { state = "playing", elapsed = "130", duration = "1800" },
            } },
        }
        assert(player:play{ url = episode.url, title = episode.title, kind = "file" })
        assert(player:tick() == "playing")
    end)

    local now_playing
    step("NowPlaying:show builds a ButtonDialog with progress", function()
        now_playing = NowPlaying.new{ player = player, library = library, episode = episode }
        now_playing:show()
        assert(now_playing.dialog, "no dialog was created")
        local text = now_playing:_status_text()
        assert(text:find("2:10"), "elapsed time missing from: " .. text)
        assert(text:find("30:00"), "duration missing from: " .. text)
        assert(text:find("7%%"), "percentage missing from: " .. text)
    end)

    step("NowPlaying seek buttons exist and are callable for a file", function()
        local seen_seek = false
        for _, row in ipairs(now_playing:_buttons()) do
            for _, button in ipairs(row) do
                assert(type(button.text) == "string" and #button.text > 0)
                assert(type(button.callback) == "function")
                if button.text:find("30s") then
                    seen_seek = true
                    -- A file is seekable; the radio plugin's equivalent refuses.
                    assert(button.enabled ~= false, "seek disabled for a file")
                end
            end
        end
        assert(seen_seek, "no seek buttons")
    end)

    step("NowPlaying persists the position on close", function()
        player.status.elapsed = "600"
        now_playing:_save_position()
        assert(Library.new{}:position(episode) == 600,
            "position was not written on close")
    end)

    step("NowPlaying does not overwrite a position with a zero tick", function()
        -- A zero usually means the backend has not reported yet, and saving it
        -- would throw away the resume point.
        player.status.elapsed = "0"
        now_playing:_save_position()
        assert(Library.new{}:position(episode) == 600, "a zero tick clobbered the position")
        now_playing:close()
        assert(now_playing.dialog == nil)
        assert(now_playing._poll == nil)
    end)

    step("Episodes list builds a Menu from a parsed feed", function()
        local RSS = [==[<?xml version="1.0"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
        <channel><title>Smoke Show</title>
          <item><title>Smoke Episode</title><guid>smoke-guid-1</guid>
            <pubDate>Tue, 15 Jan 2026 04:47:54 +0000</pubDate>
            <itunes:duration>30:00</itunes:duration>
            <enclosure url="http://example.org/ep.mp3" type="audio/mpeg" length="29000000"/>
          </item>
          <item><title>Second Episode</title><guid>smoke-guid-2</guid>
            <enclosure url="http://example.org/ep2.mp3" type="audio/mpeg"/>
          </item>
        </channel></rss>]==]
        local feed = assert(Parser.parse(RSS))

        local episodes = Episodes.new{
            library = library,
            subscription = { url = FEED_URL, title = "Smoke Show" },
            get_player = function() return player end,
            user_agent = "podcast.koplugin-smoke/0.1",
        }
        episodes:_show_list(feed)
        assert(episodes.menu, "no menu was created")
        assert(#episodes.menu.item_table == 2)
        assert(episodes.menu.item_table[1].text == "Smoke Episode")
        -- The saved position must show up in the row, since that is how the
        -- user finds a part-listened episode.
        local described = episodes.menu.item_table[1].help_text
        assert(described:find("at 10:00"), "position missing from row: " .. described)
        assert(described:find("2026%-01%-15"), "date missing from row: " .. described)

        -- Refreshing in place must keep the list and focus the acted-on item.
        episodes:_refresh_list(feed, "smoke-guid-2")
        assert(#episodes.menu.item_table == 2)

        episodes:_show_actions(feed.episodes[1], feed)
        episodes:_close_menu()
        assert(episodes.menu == nil)
    end)

    step("Subscriptions list builds a Menu", function()
        local subscriptions = Subscriptions.new{
            library = library,
            get_player = function() return player end,
            user_agent = "podcast.koplugin-smoke/0.1",
        }
        subscriptions:show()
        assert(subscriptions.menu, "no menu was created")
        assert(subscriptions.menu.item_table[1].text == "Smoke Show")
        assert(subscriptions.menu.item_table[1].help_text:find("42 episodes"))
        subscriptions:_show_actions(library:subscriptions()[1])
        subscriptions:_close_menu()
    end)

    step("Import OPML through KOReader's file chooser", function()
        local DataStorage = require("datastorage")
        local dir = DataStorage:getDataDir() .. "/podcast-smoke-opml"
        os.execute("mkdir -p '" .. dir .. "'")
        local path = dir .. "/subs.opml"
        local handle = assert(io.open(path, "wb"))
        handle:write("\239\187\191", [[<?xml version="1.0" encoding="UTF-8"?>
<opml version="1.0"><head><title>Elsewhere</title></head><body>
  <outline text="News">
    <outline type="rss" text="Imported &amp; Nested" xmlUrl="feed://example.org/nested.xml"/>
  </outline>
  <outline type="rss" text="Smoke Show again" xmlUrl="]] .. FEED_URL .. [["/>
  <outline type="link" text="A web page" url="https://example.org/"/>
</body></opml>]])
        handle:close()

        local subscriptions = Subscriptions.new{
            library = library,
            get_player = function() return player end,
            user_agent = "podcast.koplugin-smoke/0.1",
        }
        subscriptions:import_opml()
        local chooser = subscriptions.path_chooser
        assert(chooser, "no file chooser was shown")
        assert(chooser.file_filter("subs.opml") and chooser.file_filter("x.XML"),
            "the chooser hides OPML files")
        assert(not chooser.file_filter("book.epub"), "the chooser shows non-OPML files")
        -- Long-press the file the way a user would; PathChooser then asks to
        -- confirm, and "Choose" calls back into the plugin.
        chooser:onMenuHold({ path = path })
        local confirm = chooser.button_dialog
        assert(confirm, "PathChooser did not ask to confirm the file")
        local choose
        for _, row in ipairs(confirm.buttons) do
            for _, button in ipairs(row) do
                if button.text == require("gettext")("Choose") then choose = button end
            end
        end
        assert(choose, "no Choose button on the confirmation")
        choose.callback()

        local imported = library:find("http://example.org/nested.xml")
        assert(imported, "the nested feed was not imported")
        assert(imported.title == "Imported & Nested", "title was " .. tostring(imported.title))
        assert(#library:subscriptions() == 2, "the duplicate feed was imported twice")
        assert(Library.new{}:find("http://example.org/nested.xml"), "the import was not saved")
        subscriptions:_close_menu()
    end)

    step("Export OPML writes every subscription and reads back", function()
        local DataStorage = require("datastorage")
        local Opml = require("feed.opml")
        local dir = DataStorage:getDataDir() .. "/podcast-smoke-opml"
        os.remove(dir .. "/podcasts.opml")
        local subscriptions = Subscriptions.new{
            library = library,
            get_player = function() return player end,
            user_agent = "podcast.koplugin-smoke/0.1",
        }
        subscriptions:export_opml()
        local chooser = subscriptions.path_chooser
        assert(chooser, "no folder chooser was shown")
        chooser.onConfirm(dir)
        UIManager:close(chooser)
        local result = assert(Opml.read_file(dir .. "/podcasts.opml"))
        assert(#result.feeds == #library:subscriptions(),
            "exported " .. #result.feeds .. " of " .. #library:subscriptions())
        -- Exporting again asks before replacing the file.
        subscriptions:export_opml()
        subscriptions.path_chooser.onConfirm(dir)
        UIManager:close(subscriptions.path_chooser)
    end)

    step("Auto-delete menu sets retention through real SpinWidgets", function()
        local Podcasts = require("main")
        local plugin = Podcasts:new{ ui = { menu = { registerToMainMenu = function() end } } }
        plugin.library = library
        local menu_items = {}
        plugin:addToMainMenu(menu_items)
        local entry
        for _, sub in ipairs(menu_items.podcasts.sub_item_table) do
            if sub.text == require("gettext")("Auto-delete downloads") then entry = sub end
        end
        assert(entry and entry.sub_item_table_func, "no Auto-delete submenu")
        local items = entry.sub_item_table_func()
        assert(items[1].checked_func() == false, "retention is not off by default")
        items[1].callback()
        assert(library:retention().enabled, "the checkbox did not turn retention on")
        for _, item in ipairs(items) do
            if item.text_func then assert(type(item.text_func()) == "string") end
            if item.enabled_func then item.enabled_func() end
        end

        -- The keep-latest item opens a SpinWidget; applying it stores the value.
        local shown
        local real_show = UIManager.show
        UIManager.show = function(manager, widget, ...)
            shown = widget
            return real_show(manager, widget, ...)
        end
        local ok, err = pcall(function()
            items[2].callback()
            assert(shown and shown.value_max, "keep-latest did not open a SpinWidget")
            shown.callback({ value = 2 })
            UIManager:close(shown)
            items[3].callback()
            assert(shown.extra_callback, "the played item has no Never button")
            shown.extra_callback()
            UIManager:close(shown)
        end)
        UIManager.show = real_show
        assert(ok, err)
        assert(library:retention().keep_latest == 2, "keep_latest was not set")
        assert(library:retention().played_days == nil, "Never did not keep played episodes")
        assert(items[2].text_func():find("2"), "the menu does not show the new cap")
    end)

    step("a sweep deletes past the cap but never the playing episode", function()
        local Podcasts = require("main")
        local plugin = Podcasts:new{ ui = { menu = { registerToMainMenu = function() end } } }
        plugin.library = library
        os.execute("mkdir -p '" .. library.download_dir .. "'")
        local made = {}
        for number = 1, 4 do
            local smoke = { guid = "retention-" .. number, feed_url = FEED_URL,
                url = "http://example.org/r" .. number .. ".mp3", title = "R" .. number }
            local path = library:episode_path(smoke)
            local handle = assert(io.open(path, "wb"))
            handle:write("x")
            handle:close()
            library:mark_downloaded(smoke, path, 1)
            library:episode(smoke).downloaded_at = 1000 + number
            made[number] = { episode = smoke, path = path }
        end
        -- The oldest is the one playing, on the owner every screen shares.
        local listening = plugin.listening
        local real_player, real_episode = listening.player, listening.episode
        listening.player = player
        listening.episode = made[1].episode
        player.item = { url = made[1].path }
        player.state = "playing"
        local result = plugin:_sweep()
        listening.player, listening.episode = real_player, real_episode
        assert(#result.deleted == 1, "expected one deletion, got " .. #result.deleted)
        assert(result.deleted[1].guid == "retention-2", "deleted " .. result.deleted[1].guid)
        assert(io.open(made[1].path, "rb"), "the playing episode's file was deleted")
        assert(not io.open(made[2].path, "rb"), "the file past the cap is still there")
        assert(Library.new{}:retention().keep_latest == 2, "settings were not saved")
        library:set_retention{ enabled = false }
        library:save()
    end)

    step("Auto-refresh menu is off by default and sets its values through SpinWidgets", function()
        local Podcasts = require("main")
        local plugin = Podcasts:new{ ui = { menu = { registerToMainMenu = function() end } } }
        plugin.library = library
        local menu_items = {}
        plugin:addToMainMenu(menu_items)
        local entry, new_entry
        for _, sub in ipairs(menu_items.podcasts.sub_item_table) do
            if sub.text == require("gettext")("Auto-refresh on connect") then entry = sub end
            if sub.text_func and sub.text_func():find(require("gettext")("New episodes"), 1, true) then
                new_entry = sub
            end
        end
        assert(entry and entry.sub_item_table_func, "no Auto-refresh submenu")
        assert(new_entry, "no New episodes entry")
        local items = entry.sub_item_table_func()
        assert(items[1].checked_func() == false, "auto-refresh is not off by default")
        local shown
        local real_show = UIManager.show
        UIManager.show = function(manager, widget, ...)
            shown = widget
            return real_show(manager, widget, ...)
        end
        local ok, err = pcall(function()
            items[2].callback()
            assert(shown and shown.value_max == 168, "the interval did not open a SpinWidget")
            shown.callback({ value = 12 })
            UIManager:close(shown)
            items[3].callback()
            assert(shown and shown.value_max == 50, "per show did not open a SpinWidget")
            shown.callback({ value = 4 })
            UIManager:close(shown)
            for _, item in ipairs(items) do
                if item.text_func then assert(type(item.text_func()) == "string") end
                if item.enabled_func then item.enabled_func() end
            end
            -- With nothing new, the entry says so rather than opening a list.
            new_entry.callback()
            assert(shown and shown.text and shown.text:find("No new episodes", 1, true),
                "no message for an empty list")
            UIManager:close(shown)
        end)
        UIManager.show = real_show
        assert(ok, err)
        assert(library:auto_refresh().interval_hours == 12, "interval was not set")
        assert(library:auto_refresh().per_show == 4, "per show was not set")
        assert(not library:auto_refresh().enabled, "setting values turned it on")
    end)

    step("NetworkConnected reaches the plugin in the file manager", function()
        local FileManager = require("apps/filemanager/filemanager")
        local Event = require("ui/event")
        local fm = assert(FileManager.instance, "no file manager")
        local instance
        for _, child in ipairs(fm) do
            if type(child) == "table" and child._auto_refresh then instance = child end
        end
        assert(instance, "the plugin is not one of the file manager's modules")
        UIManager:broadcastEvent(Event:new("NetworkConnected"))
        assert(instance._on_connect, "NetworkConnected did not schedule a refresh")
        -- That instance's own library has auto-refresh off; do not leave it pending.
        UIManager:unschedule(instance._on_connect)
        instance._on_connect = nil
    end)

    local auto_library, auto_plugin
    local AUTO_URL = "https://example.org/podcast-smoke-auto.xml"
    step("a connection starts a refresh in a background subprocess", function()
        local DataStorage = require("datastorage")
        local FeedCache = require("net.feedcache")
        local function rss(count)
            local items = {}
            for number = count, 1, -1 do
                items[#items + 1] = string.format("<item><title>Auto %d</title><guid>a%d</guid>" ..
                    "<pubDate>%s</pubDate><enclosure url=\"https://example.org/a%d.mp3\" " ..
                    "type=\"audio/mpeg\"/></item>", number, number,
                    os.date("!%a, %d %b %Y %H:%M:%S +0000", 1760000000 + number * 86400), number)
            end
            return "<rss><channel><title>Auto Smoke</title>" .. table.concat(items) .. "</channel></rss>"
        end
        -- A fresh cached copy, so the subprocess makes no request at all.
        local served = { get = function(_self, url)
            return rss(5), nil, 200, { url = url, max_age = 3600, etag = '"smoke"' }
        end }
        assert(FeedCache.new{}:get(served, AUTO_URL) == rss(5), "could not prime the feed cache")
        assert(FeedCache.new{}:is_fresh(AUTO_URL), "the primed copy is not fresh")

        auto_library = Library.new{
            path = DataStorage:getSettingsDir() .. "/podcast-auto-smoke.lua",
            download_dir = library.download_dir,
        }
        local subscription = auto_library:subscribe(AUTO_URL, { title = "Auto Smoke" })
        -- Seen up to episode 3 at the last refresh.
        subscription.seen_until = 1760000000 + 3 * 86400
        subscription.seen_guids = { "a3", "a2", "a1" }
        auto_library:set_auto_refresh{ enabled = true, per_show = 3 }
        auto_library:save()

        local Podcasts = require("main")
        auto_plugin = Podcasts:new{ ui = { menu = { registerToMainMenu = function() end } } }
        auto_plugin.library = auto_library
        auto_plugin:onNetworkConnected()
        assert(auto_plugin._on_connect, "no refresh was scheduled")
    end)

    step_when("the background refresh lists what is new, and the UI stayed free", function()
        return auto_library and auto_library:new_count(AUTO_URL) > 0
    end, function()
        assert(auto_library:new_count(AUTO_URL) == 2,
            "expected 2 new episodes, got " .. auto_library:new_count(AUTO_URL) ..
            (auto_library:auto_refresh().last_run and "" or " (the refresh reached no feed)"))
        local reloaded = Library.new{ path = auto_library.path }
        assert(reloaded:new_count(AUTO_URL) == 2, "the refresh was not saved")
        assert(reloaded:auto_refresh().last_run, "last_run was not recorded")
        assert(not require("autorefresh").is_running(), "the refresh is still marked running")
        -- No Trapper widget, no dialog: nothing was put over the page.
        for _, window in ipairs(UIManager._window_stack or {}) do
            local name = window.widget and window.widget.name
            assert(name ~= "TrapWidget", "a TrapWidget is up")
        end

        local view = auto_plugin:_show_new_episodes()
        assert(view and view.menu, "no New episodes list")
        local rows = view.menu.item_table
        assert(rows[1].text == require("gettext")("Mark all as seen"), "first row: " .. tostring(rows[1].text))
        assert(rows[2].text == "Auto 5" and rows[3].text == "Auto 4", "rows: " .. tostring(rows[2].text))
        local shown
        local real_show = UIManager.show
        UIManager.show = function(manager, widget, ...)
            shown = widget
            return real_show(manager, widget, ...)
        end
        local ok, err = pcall(function()
            view:_show_actions(rows[2].episode, { episodes = { rows[2].episode, rows[3].episode } })
            local remove
            for _, row in ipairs(shown.buttons) do
                for _, button in ipairs(row) do
                    if button.text == require("gettext")("Remove from new episodes") then remove = button end
                end
            end
            assert(remove, "no Remove from new episodes button")
            remove.callback()
            assert(auto_library:new_count(AUTO_URL) == 1, "Remove did not take it off the list")
            rows[1].action()
            assert(auto_library:new_count() == 0, "Mark all as seen left episodes listed")
        end)
        UIManager.show = real_show
        view:_close_menu()
        assert(ok, err)
        forget_cached(AUTO_URL)
    end, 30)

    step("offline, Download queues the episode for the next connection", function()
        local Queue = require("queue")
        local NetworkMgr = require("ui/network/manager")
        local episodes = Episodes.new{
            library = library,
            subscription = { url = FEED_URL, title = "Smoke Show" },
            get_player = function() return player end,
            user_agent = "podcast.koplugin-smoke/0.1",
        }
        local queued = { guid = "smoke-queue-1", feed_url = FEED_URL, title = "Queue me",
            url = "http://example.org/q1.mp3" }
        local shown
        local real_show = UIManager.show
        local real_connected = NetworkMgr.isConnected
        UIManager.show = function(manager, widget, ...)
            shown = widget
            return real_show(manager, widget, ...)
        end
        NetworkMgr.isConnected = function() return false end
        local function button(text)
            for _, row in ipairs(shown.buttons or {}) do
                for _, candidate in ipairs(row) do
                    if candidate.text == require("gettext")(text) then return candidate end
                end
            end
        end
        local ok, err = pcall(function()
            episodes:_show_actions(queued, { episodes = { queued } })
            assert(not button("Download"), "offline, the button still says Download")
            local add = button("Download on next connect")
            assert(add, "no Download on next connect button")
            add.callback()
            assert(Queue.contains(library, queued), "the episode was not queued")
            assert(Queue.contains(Library.new{}, queued), "the queue was not saved")
            assert(episodes:_describe(queued):find("queued", 1, true), "the row does not say queued")
            UIManager:close(shown)
            episodes:_show_actions(queued, { episodes = { queued } })
            local remove = button("Remove from download queue")
            assert(remove, "no Remove from download queue button once queued")
            UIManager:close(shown)
        end)
        UIManager.show = real_show
        NetworkMgr.isConnected = real_connected
        assert(ok, err)
    end)

    step("the download queue list reorders, retries and cancels", function()
        local Queue = require("queue")
        local Podcasts = require("main")
        local plugin = Podcasts:new{ ui = { menu = { registerToMainMenu = function() end } } }
        plugin.library = library
        for number = 2, 3 do
            Queue.add(library, { guid = "smoke-queue-" .. number, feed_url = FEED_URL,
                title = "Queue " .. number, url = "http://example.org/q" .. number .. ".mp3" })
        end
        Queue.record_failure(library, { feed_url = FEED_URL, guid = "smoke-queue-3" }, "HTTP 503")
        library:save()
        local menu_items = {}
        plugin:addToMainMenu(menu_items)
        local entry
        for _, sub in ipairs(menu_items.podcasts.sub_item_table) do
            if sub.text_func and sub.text_func():find(require("gettext")("Download queue"), 1, true) then entry = sub end
        end
        assert(entry, "no Download queue entry")
        assert(entry.text_func():find("3"), "the entry does not count the queue: " .. entry.text_func())
        local view = plugin:_show_queue()
        assert(view and view.menu, "no queue list")
        local rows = view.menu.item_table
        assert(rows[1].action, "no Download now row")
        assert(rows[2].text == "Queue me" and rows[4].text == "Queue 3", "rows: " .. rows[2].text)
        assert(rows[4].mandatory == require("gettext")("retry"), "status: " .. tostring(rows[4].mandatory))
        local dialog = view:_show_actions(rows[4].index, rows[4].entry)
        local function press(text)
            for _, row in ipairs(dialog.buttons) do
                for _, candidate in ipairs(row) do
                    if candidate.text == require("gettext")(text) then return candidate.callback() end
                end
            end
            error("no " .. text .. " button")
        end
        press("Move to top")
        assert(Queue.entries(library)[1].guid == "smoke-queue-3", "Move to top did not move it")
        dialog = view:_show_actions(1, Queue.entries(library)[1])
        press("Retry")
        assert(Queue.entries(library)[1].attempts == 0, "Retry kept the failure count")
        dialog = view:_show_actions(1, Queue.entries(library)[1])
        press("Move down")
        assert(Queue.entries(library)[2].guid == "smoke-queue-3", "Move down did not move it")
        for _ = 1, 3 do
            dialog = view:_show_actions(1, Queue.entries(library)[1])
            press("Cancel download")
        end
        assert(#Queue.entries(Library.new{}) == 0, "cancelling did not empty the saved queue")
        assert(view.menu == nil, "the list stayed open with nothing in it")
    end)

    step("up next: episode actions, the list, and the next episode starting at the end", function()
        local T = require("gettext")
        local UpNext = require("upnext")
        local Listening = require("listening")
        local Podcasts = require("main")
        local function press(dialog, text)
            for _, row in ipairs(dialog.buttons) do
                for _, candidate in ipairs(row) do
                    if candidate.text == T(text) then return candidate.callback() end
                end
            end
            error("no " .. text .. " button")
        end
        local function make(number)
            return { guid = "smoke-next-" .. number, feed_url = FEED_URL, title = "Next " .. number,
                url = "http://example.org/next" .. number .. ".mp3", duration = 30 }
        end
        UpNext.clear(library)

        -- The episode actions, in a real ButtonDialog over a real Menu.
        local feed = { channel = { title = "Smoke Show" }, episodes = { make(1), make(2) } }
        local episodes = Episodes.new{
            library = library,
            subscription = { url = FEED_URL, title = "Smoke Show" },
            get_player = function() return player end,
            user_agent = "podcast.koplugin-smoke/0.1",
        }
        episodes:_show_list(feed)
        press(episodes:_show_actions(feed.episodes[1], feed), "Add to up next")
        press(episodes:_show_actions(feed.episodes[2], feed), "Play next")
        assert(UpNext.entries(library)[1].guid == "smoke-next-2", "Play next did not go first")
        local row = episodes.menu.item_table[1].help_text
        assert(row:find("up next 2", 1, true), "the row does not say it is up next: " .. row)
        local dialog = episodes:_show_actions(feed.episodes[1], feed)
        local seen = false
        for _, buttons in ipairs(dialog.buttons) do
            for _, candidate in ipairs(buttons) do
                if candidate.text == T("Remove from up next") then seen = true end
            end
        end
        assert(seen, "no Remove from up next once it is there")
        UIManager:close(dialog)
        episodes:_close_menu()

        -- The list, from the menu.
        local plugin = Podcasts:new{ ui = { menu = { registerToMainMenu = function() end } } }
        plugin.library = library
        local menu_items = {}
        plugin:addToMainMenu(menu_items)
        local menu_entry
        for _, sub in ipairs(menu_items.podcasts.sub_item_table) do
            if sub.text_func and sub.text_func() == string.format(T("Up next (%d)"), 2) then menu_entry = sub end
        end
        assert(menu_entry, "no Up next (2) in the menu")
        local view = plugin:_show_up_next()
        assert(view and view.menu, "no up next list")
        local rows = view.menu.item_table
        assert(rows[1].action and rows[2].text == "1. Next 2", "rows: " .. tostring(rows[2].text))
        press(view:_show_actions(rows[3].entry), "Move to top")
        assert(UpNext.entries(library)[1].guid == "smoke-next-1", "Move to top did not move it")
        view:close()
        assert(UpNext.count(Library.new{}) == 2, "up next was not saved")

        -- The end: an owner of its own, so the switch runs' shared one is
        -- left alone, on a null backend that ends the way mpv does.
        local listening = Listening.new{ library = library, is_online = function() return true end }
        local backend = NullBackend.new{ scripted = {
            { state = "playing", elapsed = "28", duration = "30" },
        } }
        local backend_play = backend.play
        function backend:play(item, opts)
            self.scripted = { { state = "playing", elapsed = "1", duration = "30" } }
            return backend_play(self, item, opts)
        end
        listening._new_player = function() return Player.new{ backend_instance = backend } end
        cleanups[#cleanups + 1] = function() listening:stop() end
        local current = { guid = "smoke-next-0", feed_url = FEED_URL, title = "Playing",
            url = "http://example.org/next0.mp3" }
        local up_player = listening:get_player()
        assert(up_player:play{ url = current.url, title = current.title, kind = "file" })
        listening:started(current)
        backend.scripted = { { state = "playing", elapsed = "28", duration = "30" } }
        up_player:tick()
        local text = listening.now_playing:_status_text()
        assert(text:find("Up next: Next 1", 1, true), "now playing does not name what is next: " .. text)
        backend.scripted = { { state = "error", error = "" } }

        step_when("up next: the next starts at the end, and now playing follows it", function()
            return listening.episode and listening.episode.guid == "smoke-next-1"
        end, function()
            assert(listening.episode.guid == "smoke-next-1", "the next episode did not start")
            assert(library:is_played(current), "the episode that ended is not played")
            assert(UpNext.count(library) == 1, "the one started is still up next")
            assert(listening.now_playing and listening.now_playing.dialog, "now playing did not reopen")
            -- With now playing closed, the next one starts behind the book.
            listening.now_playing:close()
            backend.scripted = { { state = "playing", elapsed = "29", duration = "30" } }
            up_player:tick()
            backend.scripted = { { state = "error", error = "" } }
            listening:ensure_background()
            step_when("up next: with now playing closed, the next starts behind a notification", function()
                return listening.episode and listening.episode.guid == "smoke-next-2"
            end, function()
                assert(listening.episode.guid == "smoke-next-2", "the last episode did not start")
                assert(listening.now_playing == nil, "now playing opened over the page")
                assert(UpNext.count(library) == 0, "up next is not empty")
                listening:stop()
            end, 10)
        end, 10)
    end)

    local queue_library, server_pid
    local queue_episode
    local QUEUE_AUDIO = string.rep("0123456789", 3000)
    step("a connection downloads the queue in a background subprocess", function()
        local DataStorage = require("datastorage")
        local Queue = require("queue")
        local socket = require("socket")
        local ffiutil = require("ffi/util")
        -- A one-file web server in its own process, so nothing leaves the machine.
        local server = assert(socket.bind("127.0.0.1", 0))
        local _ip, port = server:getsockname()
        local vtt = "WEBVTT\n\n00:00:00.000 --> 00:00:05.000\nQueued hello.\n"
        server_pid = ffiutil.runInSubProcess(function()
            server:settimeout(60)
            for _ = 1, 6 do
                local client = server:accept()
                if not client then break end
                client:settimeout(10)
                local request = client:receive("*l") or ""
                repeat local line = client:receive("*l") until not line or line == ""
                local body = request:find("%.vtt") and vtt or QUEUE_AUDIO
                client:send("HTTP/1.1 200 OK\r\nContent-Length: " .. #body ..
                    "\r\nConnection: close\r\n\r\n" .. body)
                client:close()
            end
        end)
        server:close()
        assert(server_pid, "could not start the test server")

        queue_library = Library.new{
            path = DataStorage:getSettingsDir() .. "/podcast-queue-smoke.lua",
            download_dir = DataStorage:getDataDir() .. "/podcasts-queue-smoke",
        }
        queue_library:subscribe("http://127.0.0.1/feed.xml", { title = "Queue Smoke" })
        queue_episode = {
            guid = "q1", feed_url = "http://127.0.0.1/feed.xml", title = "Queued episode",
            url = "http://127.0.0.1:" .. port .. "/q1.mp3", size = #QUEUE_AUDIO,
            transcript = { url = "http://127.0.0.1:" .. port .. "/q1.vtt", kind = "vtt" },
        }
        assert(Queue.add(queue_library, queue_episode), "could not queue")
        queue_library:save()

        local Podcasts = require("main")
        local plugin = Podcasts:new{ ui = { menu = { registerToMainMenu = function() end } } }
        plugin.library = queue_library
        plugin:onNetworkConnected()
        assert(plugin._on_connect, "no download was scheduled")
    end)

    step_when("the queued episode lands with its transcript", function()
        return queue_library and queue_library:is_downloaded(queue_episode)
    end, function()
        local Queue = require("queue")
        if server_pid then
            local ffiutil = require("ffi/util")
            ffiutil.terminateSubProcess(server_pid)
            ffiutil.isSubProcessDone(server_pid, true)
        end
        assert(queue_library:is_downloaded(queue_episode), "the episode was not downloaded")
        local path = queue_library:episode(queue_episode).path
        local handle = assert(io.open(path, "rb"))
        local body = handle:read("*a")
        handle:close()
        assert(body == QUEUE_AUDIO, "downloaded " .. #body .. " bytes, not " .. #QUEUE_AUDIO)
        local transcript = queue_library:transcript_path(queue_episode)
        assert(transcript, "the transcript did not come with it")
        assert(#Queue.entries(Library.new{ path = queue_library.path }) == 0, "the queue was not emptied and saved")
        assert(not Queue.is_running(), "the run did not end")
    end, 40)

    -- The Download button goes through the queue runner: started at once
    -- when online, in the background, followed live in the list. Waits for
    -- the queue run above to end, since there is one run at a time.
    local DL_FEED = "http://127.0.0.1/download-smoke.xml"
    local DL_AUDIO = string.rep("abcdefghij", 20000)
    local dl = {}
    step_when("online, Download starts the queue runner in the background, with no modal", function()
        return queue_library and queue_library:is_downloaded(queue_episode) and not require("queue").is_running()
    end, function()
        local DataStorage = require("datastorage")
        local NetworkMgr = require("ui/network/manager")
        local Queue = require("queue")
        local socket = require("socket")
        local ffiutil = require("ffi/util")
        local server = assert(socket.bind("127.0.0.1", 0))
        local _ip, port = server:getsockname()
        dl.server_pid = ffiutil.runInSubProcess(function()
            server:settimeout(60)
            for _ = 1, 6 do
                local client = server:accept()
                if not client then break end
                client:settimeout(10)
                -- Honours Range, so a cancelled download resumes.
                local from = 0
                repeat
                    local line = client:receive("*l")
                    local start = line and line:lower():match("^range:%s*bytes=(%d+)%-")
                    if start then from = tonumber(start) end
                until not line or line == ""
                local body = DL_AUDIO:sub(from + 1)
                local status = from > 0 and ("206 Partial Content\r\nContent-Range: bytes " .. from .. "-" ..
                    (#DL_AUDIO - 1) .. "/" .. #DL_AUDIO) or "200 OK"
                client:send("HTTP/1.1 " .. status .. "\r\nContent-Length: " .. #body ..
                    "\r\nConnection: close\r\n\r\n" .. body)
                client:close()
            end
        end)
        server:close()
        assert(dl.server_pid, "could not start the test server")

        dl.library = Library.new{
            path = DataStorage:getSettingsDir() .. "/podcast-download-smoke.lua",
            download_dir = DataStorage:getDataDir() .. "/podcasts-download-smoke",
        }
        dl.library:subscribe(DL_FEED, { title = "Download Smoke" })
        -- A cap of one: the three episodes below are a batch bigger than it.
        dl.library:set_retention{ enabled = true, keep_latest = 1, played_days = 0 }
        dl.library:save()
        local Podcasts = require("main")
        local plugin = Podcasts:new{ ui = { menu = { registerToMainMenu = function() end } } }
        plugin.library = dl.library
        dl.episodes = {}
        for number = 1, 3 do
            dl.episodes[number] = { guid = "d" .. number, feed_url = DL_FEED, title = "Download " .. number,
                url = "http://127.0.0.1:" .. port .. "/d" .. number .. ".mp3", size = #DL_AUDIO }
        end
        dl.feed = { channel = { title = "Download Smoke" }, episodes = dl.episodes }
        dl.view = Episodes.new{
            library = dl.library,
            subscription = { url = DL_FEED, title = "Download Smoke" },
            get_player = function() return player end,
            start_queue = function() return plugin:_start_queue() end,
            user_agent = "podcast.koplugin-smoke/0.1",
        }
        dl.view:_show_list(dl.feed)

        local shown
        local real_show = UIManager.show
        local real_connected = NetworkMgr.isConnected
        UIManager.show = function(manager, widget, ...)
            shown = widget
            return real_show(manager, widget, ...)
        end
        NetworkMgr.isConnected = function() return true end
        local function press(text)
            for _, row in ipairs(shown.buttons or {}) do
                for _, candidate in ipairs(row) do
                    if candidate.text == require("gettext")(text) then return candidate.callback() end
                end
            end
            error("no " .. text .. " button")
        end
        local ok, err = pcall(function()
            dl.view:_show_actions(dl.episodes[1], dl.feed)
            press("Download")
            assert(Queue.is_running(), "Download did not start the queue")
            assert(Queue.is_downloading(dl.episodes[1]), "the episode is not the one downloading")
            for _, window in ipairs(UIManager._window_stack or {}) do
                local name = window.widget and window.widget.name
                assert(name ~= "TrapWidget", "a TrapWidget is up: the download is modal")
            end
            local row = dl.view.menu.item_table[1].help_text
            assert(row:find("downloading", 1, true), "the row does not say downloading: " .. row)
            assert(dl.view._watch_tick, "the list is not following the download")
            -- While it runs, the button on it cancels, and two more by hand
            -- line up behind it.
            dl.view:_show_actions(dl.episodes[1], dl.feed)
            press("Cancel download")
            assert(not Queue.contains(dl.library, dl.episodes[1]), "Cancel left it queued")
            for number = 1, 3 do
                dl.view:_show_actions(dl.episodes[number], dl.feed)
                press("Download")
            end
            assert(#Queue.entries(dl.library) == 3, "expected three queued, got " .. #Queue.entries(dl.library))
        end)
        UIManager.show = real_show
        NetworkMgr.isConnected = real_connected
        assert(ok, err)

        step_when("downloads by hand land, the list follows them, and retention keeps the whole batch", function()
            return dl.library:is_downloaded(dl.episodes[1]) and dl.library:is_downloaded(dl.episodes[2])
                and dl.library:is_downloaded(dl.episodes[3]) and not Queue.is_running()
                -- The list's last repaint, which comes at its next tick.
                and dl.view.menu and not dl.view._watch_tick
        end, function()
            if dl.server_pid then
                ffiutil.terminateSubProcess(dl.server_pid)
                ffiutil.isSubProcessDone(dl.server_pid, true)
            end
            for number = 1, 3 do
                local path = dl.library:episode(dl.episodes[number]).path
                assert(path, "episode " .. number .. " was deleted or never downloaded")
                local handle = assert(io.open(path, "rb"), "episode " .. number .. " is gone")
                local size = #handle:read("*a")
                handle:close()
                assert(size == #DL_AUDIO, "episode " .. number .. ": " .. size .. " bytes")
            end
            -- The run's sweep ran with a cap of one, and kept all three: none
            -- has been started yet.
            local reloaded = Library.new{ path = dl.library.path }
            for number = 1, 3 do
                assert(reloaded:is_downloaded(dl.episodes[number]), "retention deleted episode " .. number)
            end
            for index, row in ipairs(dl.view.menu.item_table) do
                assert(row.help_text:find("downloaded", 1, true), "row " .. index .. ": " .. row.help_text)
            end
            dl.view:_close_menu()
        end, 60)
    end, 60)

    step("now playing follows a timed transcript and opens it in a TextViewer", function()
        local Transcript = require("feed.transcript")
        local DataStorage = require("datastorage")
        local stem = DataStorage:getDataDir() .. "/podcasts/smoke-transcript"
        os.execute("mkdir -p '" .. DataStorage:getDataDir() .. "/podcasts'")
        local fake = { download = function(_self, _url, path)
            local handle = assert(io.open(path, "wb"))
            handle:write("WEBVTT\n\n00:00:00.000 --> 00:02:00.000\n<v Host>Welcome to the show.\n\n" ..
                "00:02:00.000 --> 00:20:00.000\n<v Guest>Thanks for having me.\n")
            handle:close()
            return 100
        end }
        local path = assert(Transcript.fetch(fake, { url = "https://example.org/t.vtt", kind = "vtt" }, stem))
        library:mark_transcript(episode, path)

        player.state = "playing"
        player.status.elapsed = "130"
        local screen = NowPlaying.new{ player = player, library = library, episode = episode }
        screen:show()
        local text = screen:_status_text()
        assert(text:find("Guest: Thanks for having me.", 1, true), "cue missing from: " .. text)

        local transcript_button
        for _, row in ipairs(screen:_buttons()) do
            for _, button in ipairs(row) do
                if button.text == require("gettext")("Transcript") then transcript_button = button end
            end
        end
        assert(transcript_button, "no Transcript button on now playing")

        local shown
        local real_show = UIManager.show
        UIManager.show = function(manager, widget, ...)
            shown = widget
            return real_show(manager, widget, ...)
        end
        local ok, err = pcall(function()
            transcript_button.callback()
            assert(screen.dialog == nil, "now playing stayed open under the transcript")
            assert(shown and shown.text, "no TextViewer was shown")
            assert(shown.text:find("[2:00] Guest: Thanks", 1, true), "viewer text: " .. tostring(shown.text))
            -- Closing the viewer comes back to now playing.
            shown:onClose()
            assert(screen.dialog, "closing the transcript did not reopen now playing")
        end)
        UIManager.show = real_show
        screen:close()
        assert(ok, err)
    end)

    step("now playing shows the chapter, seeks between chapters, and scrubs", function()
        local Chapters = require("feed.chapters")
        local DataStorage = require("datastorage")
        local stem = DataStorage:getDataDir() .. "/podcasts/smoke-chapters"
        local fake = { download = function(_self, _url, path)
            local handle = assert(io.open(path, "wb"))
            handle:write('{"version":"1.2.0","chapters":[{"startTime":0,"title":"Cold open"},' ..
                '{"startTime":95,"title":"Sponsor","toc":false},{"startTime":120,"title":"The interview"},' ..
                '{"startTime":900,"title":"Listener mail"}]}')
            handle:close()
            return 100
        end }
        local path = assert(Chapters.fetch(fake, { url = "https://example.org/c.json" }, stem))
        library:mark_chapters(episode, path)

        player.state = "playing"
        player.status.elapsed = "130"
        local screen = NowPlaying.new{ player = player, library = library, episode = episode }
        screen:show()
        local text = screen:_status_text()
        assert(text:find("Chapter 2/3: The interview", 1, true), "chapter missing from: " .. text)
        local function chapter_button(label)
            for _, row in ipairs(screen:_buttons()) do
                for _, button in ipairs(row) do
                    if button.text == require("gettext")(label) then return button end
                end
            end
        end
        local back, forward = chapter_button("« Chapter"), chapter_button("Chapter »")
        assert(back and forward, "no chapter buttons on now playing")
        local calls = player.backend.calls
        local before = #calls
        forward.callback()
        assert(calls[before + 1] and calls[before + 1].verb == "seek_to" and calls[before + 1].arg == 900,
            "next chapter did not seek to 900")
        back.callback()
        assert(calls[before + 2].arg == 120, "previous chapter did not go to this chapter's start")
        screen:close()

        -- The scrubber: a bar under the position, chapter starts marked on it.
        player.status.elapsed = "130"
        local scrubbed = NowPlaying.new{ player = player, library = library, episode = episode }
        scrubbed:show()
        local bar = scrubbed.scrubber
        assert(bar, "no scrubber on now playing")
        assert(table.concat(bar.ticks, " ") == "120 900", "chapter marks: " .. table.concat(bar.ticks, " "))
        assert(math.abs(bar.fraction - 130 / 1800) < 1e-9, "the bar is not filled to the position")
        -- Painted for real, then tapped through the dialog the way the
        -- reader delivers a tap, so the dialog's own tap handling is in play.
        local Event = require("ui/event")
        local Geom = require("ui/geometry")
        local Screen = require("device").screen
        scrubbed.dialog:paintTo(Screen.bb, 0, 0)
        local dimen = bar.bar.dimen
        assert(dimen and dimen.w > 0, "the bar was not laid out")
        local function gesture(kind, fraction)
            local inner = dimen.w - 2 * bar.bar.margin_h
            return Event:new("Gesture", { ges = kind, time = require("ui/time").now(), pos = Geom:new{
                x = math.floor(dimen.x + bar.bar.margin_h + fraction * inner + 0.5),
                y = dimen.y + math.floor(dimen.h / 2), w = 0, h = 0 } })
        end
        local count = #calls
        scrubbed.dialog:handleEvent(gesture("tap", 0.4))
        assert(#calls == count + 1 and calls[#calls].verb == "seek_to", "a tap on the bar did not seek")
        assert(math.abs(calls[#calls].arg - 720) <= 3, "the tap at 40% went to " .. tostring(calls[#calls].arg))
        -- Near a chapter mark, the tap lands on the chapter's start.
        scrubbed.dialog:handleEvent(gesture("tap", 905 / 1800))
        assert(calls[#calls].arg == 900, "a tap by the mark went to " .. tostring(calls[#calls].arg))
        assert(scrubbed.dialog, "tapping the bar closed now playing")

        -- Holding asks for a time; now playing stops repainting over it.
        local shown
        local real_show = UIManager.show
        UIManager.show = function(manager, widget, ...)
            shown = widget
            return real_show(manager, widget, ...)
        end
        local ok, err = pcall(function()
            scrubbed.dialog:handleEvent(gesture("hold", 0.5))
            local ask = scrubbed.time_dialog
            assert(ask and scrubbed.asking, "holding the bar did not ask for a time")
            local text_before = scrubbed.last_text
            player.status.elapsed = "140"
            scrubbed:refresh()
            assert(scrubbed.last_text == text_before, "now playing repainted over the time dialog")
            ask:setInputText("25:00")
            ask.buttons[1][2].callback()
            assert(calls[#calls].verb == "seek_to" and calls[#calls].arg == 1500,
                "Go to 25:00 went to " .. tostring(calls[#calls].arg))
            assert(not scrubbed.asking, "now playing still thinks it is asking")
            scrubbed.dialog:handleEvent(gesture("hold", 0.5))
            scrubbed.time_dialog:setInputText("2:00:00")
            scrubbed.time_dialog.buttons[1][2].callback()
            assert(shown and shown.text and shown.text:find("past the end", 1, true),
                "no message for a time past the end")
            UIManager:close(shown)
        end)
        UIManager.show = real_show
        scrubbed:close()
        assert(ok, err)

        -- Without a known length there is nothing to scrub across.
        local saved_duration, saved_episode_duration = player.status.duration, episode.duration
        player.status.duration, episode.duration = nil, nil
        local unknown = NowPlaying.new{ player = player, library = library, episode = episode }
        unknown:show()
        assert(unknown.scrubber == nil, "a scrubber with no duration")
        unknown:close()
        player.status.duration, episode.duration = saved_duration, saved_episode_duration

        -- A backend that cannot seek gets no chapter buttons, only the line.
        local real = player.backend.capabilities
        player.backend.capabilities = { pause = true, seek = false }
        local still = NowPlaying.new{ player = player, library = library, episode = episode }
        still:show()
        local found
        for _, row in ipairs(still:_buttons()) do
            for _, button in ipairs(row) do
                if button.text == require("gettext")("Chapter »") then found = true end
            end
        end
        assert(not found, "chapter buttons on a backend that cannot seek")
        assert(still.scrubber == nil, "a scrubber on a backend that cannot seek")
        assert(still:_status_text():find("The interview", 1, true), "the chapter line went with the buttons")
        still:close()
        player.backend.capabilities = real
        library:episode(episode).chapters = nil
        os.remove(path)
    end)

    step("chapters come from the MP3 itself when the feed has none", function()
        local Chapters = require("feed.chapters")
        local DataStorage = require("datastorage")
        local dir = DataStorage:getDataDir() .. "/podcasts"
        local id3 = "ID3\3\0\0"
        local function u32(n)
            return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256,
                math.floor(n / 256) % 256, n % 256)
        end
        local function syncsafe(n)
            return string.char(math.floor(n / 2097152) % 128, math.floor(n / 16384) % 128,
                math.floor(n / 128) % 128, n % 128)
        end
        local function frame(id, body) return id .. u32(#body) .. "\0\0" .. body end
        local frames = frame("CHAP", "a\0" .. u32(0) .. u32(1000) .. ("\255"):rep(8) ..
            frame("TIT2", "\3First\0")) .. frame("CHAP", "b\0" .. u32(61000) .. u32(90000) ..
            ("\255"):rep(8) .. frame("TIT2", "\1\255\254S\0e\0c\0o\0n\0d\0\0\0"))
        local audio = dir .. "/smoke-id3.mp3"
        local handle = assert(io.open(audio, "wb"))
        handle:write(id3 .. syncsafe(#frames) .. frames .. ("\0"):rep(1000))
        handle:close()
        local path = Chapters.for_download({ download = function() return 0, "offline" end }, nil, audio,
            dir .. "/smoke-id3")
        assert(path, "no chapters kept from the ID3 tag")
        local list = Chapters.load(path)
        assert(#list == 2 and list[2].title == "Second" and list[2].start == 61, "chapters: " .. #list)
    end)

    step("the episode actions offer a Transcript", function()
        local Transcript = require("feed.transcript")
        local episodes = Episodes.new{
            library = library,
            subscription = { url = FEED_URL, title = "Smoke Show" },
            get_player = function() return player end,
            user_agent = "podcast.koplugin-smoke/0.1",
        }
        local remote = {
            guid = "smoke-guid-remote", feed_url = FEED_URL, title = "Remote transcript",
            url = "http://example.org/r.mp3",
            transcript = Transcript.choose({ { url = "https://example.org/t.srt", type = "application/srt" } }),
        }
        local shown
        local real_show = UIManager.show
        UIManager.show = function(manager, widget, ...)
            shown = widget
            return real_show(manager, widget, ...)
        end
        local ok, err = pcall(function()
            for _, subject in ipairs({ episode, remote }) do
                episodes:_show_actions(subject, { episodes = { subject } })
                local found
                for _, row in ipairs(shown.buttons) do
                    for _, button in ipairs(row) do
                        if button.text == require("gettext")("Transcript") then found = button end
                    end
                end
                assert(found, "no Transcript button for " .. subject.title)
                UIManager:close(shown)
            end
            -- A kept transcript opens straight away, with no network.
            episodes:_show_transcript(episode)
            assert(shown and shown.text and shown.text:find("Welcome", 1, true), "kept transcript not shown")
            UIManager:close(shown)
        end)
        UIManager.show = real_show
        assert(ok, err)
    end)

    -- Search by show name. The directory is pointed at a server on
    -- 127.0.0.1 that answers like the iTunes Search API: the real API is
    -- never asked, here or in the specs.
    local search = {}
    step("Search for a podcast: results, subscribing, and what goes wrong", function()
        local Directory = require("net.directory")
        local Search = require("ui/search")
        local gettext = require("gettext")
        local found = assert(Directory.parse([[{"resultCount":2,"results":[
            {"kind":"podcast","collectionName":"Smoke Show","artistName":"Tester",
             "feedUrl":"]] .. FEED_URL .. [[","trackCount":42,"primaryGenreName":"Comedy"},
            {"kind":"podcast","collectionName":"Another Show","artistName":"Someone",
             "feedUrl":"https://example.org/another.xml","trackCount":7,"primaryGenreName":"News"}]}]]))
        local subscribed_to
        local searcher = Search.new{ library = library, user_agent = "podcast.koplugin-smoke/0.1",
            subscribe = function(url) subscribed_to = url end }
        local shown
        local real_show = UIManager.show
        UIManager.show = function(manager, widget, ...)
            shown = widget
            return real_show(manager, widget, ...)
        end
        local ok, err = pcall(function()
            local menu = assert(searcher:show_results("show", { results = found }), "no results list")
            assert(#menu.item_table == 2, "rows: " .. #menu.item_table)
            assert(menu.item_table[1].text == "Smoke Show")
            -- Already subscribed (the library above has it), and says so.
            assert(menu.item_table[1].help_text:find(gettext("subscribed"), 1, true), menu.item_table[1].help_text)
            assert(menu.item_table[2].help_text:find("Someone", 1, true)
                and menu.item_table[2].help_text:find("7 episodes", 1, true), menu.item_table[2].help_text)
            menu:onMenuSelect(menu.item_table[1])
            assert(shown and shown.text and shown.text:find("Already subscribed", 1, true), "no already-subscribed note")
            UIManager:close(shown)
            menu:onMenuSelect(menu.item_table[2])
            assert(shown and shown.ok_callback, "no confirmation before subscribing")
            shown.ok_callback()
            assert(subscribed_to == "https://example.org/another.xml", "subscribed to " .. tostring(subscribed_to))
            assert(searcher.menu == nil, "the results stayed open after subscribing")

            for kind, needle in pairs({ none = "No podcasts found", rate_limited = "20 searches a minute",
                garbled = "could not be read", network = "Could not reach" }) do
                shown = nil
                local result = kind == "none" and { results = {} } or { error = "x", kind = kind }
                assert(searcher:show_results("nothing", result) == nil, kind .. " made a list")
                assert(shown and shown.text and shown.text:find(needle, 1, true), kind .. ": " .. tostring(shown and shown.text))
                UIManager:close(shown)
            end

            -- "Add a podcast" takes a show's name and searches for it.
            local subscriptions = Subscriptions.new{ library = library, user_agent = "podcast.koplugin-smoke/0.1",
                get_player = function() return player end }
            local searched
            subscriptions.search = function(_self, text) searched = text end
            for _, case in ipairs({ { "  planet money  ", "planet money" }, { "99% Invisible", "99% Invisible" } }) do
                subscriptions:add()
                local dialog = shown
                dialog:setInputText(case[1])
                dialog.buttons[1][2].callback()
                assert(searched == case[2], "searched for " .. tostring(searched))
            end
            searched = nil
            subscriptions:add()
            shown:setInputText("feeds.example.org/podcast.xml")
            shown.buttons[1][2].callback()
            assert(searched == nil, "a bare host was searched for")
            assert(shown and shown.text and shown.text:find("http://", 1, true), "no hint for a bare host")
            UIManager:close(shown)
        end)
        UIManager.show = real_show
        assert(ok, err)

        local Podcasts = require("main")
        local plugin = Podcasts:new{ ui = { menu = { registerToMainMenu = function() end } } }
        local menu_items = {}
        plugin:addToMainMenu(menu_items)
        local entry
        for _, sub in ipairs(menu_items.podcasts.sub_item_table) do
            if sub.text == gettext("Search for a podcast") then entry = sub end
        end
        assert(entry and entry.callback, "no Search for a podcast in the menu")
    end)

    step("a search runs in a subprocess against a stand-in directory", function()
        local Directory = require("net.directory")
        local NetworkMgr = require("ui/network/manager")
        local Search = require("ui/search")
        local socket = require("socket")
        local ffiutil = require("ffi/util")
        local server = assert(socket.bind("127.0.0.1", 0))
        local _ip, port = server:getsockname()
        search.server_pid = ffiutil.runInSubProcess(function()
            server:settimeout(60)
            local client = server:accept()
            if not client then return end
            client:settimeout(10)
            local request = client:receive("*l") or ""
            repeat local line = client:receive("*l") until not line or line == ""
            -- The answer names the term it was asked for, so the step can
            -- check the request carried it.
            local term = (request:match("[?&]term=([^&%s]*)") or ""):gsub("+", " ")
            local body = '{"resultCount":1,"results":[{"kind":"podcast","collectionName":"Found: ' .. term ..
                '","artistName":"Stand-in","feedUrl":"https://example.org/found.xml","trackCount":3}]}'
            client:send("HTTP/1.1 200 OK\r\nContent-Type: text/javascript\r\nContent-Length: " .. #body ..
                "\r\nConnection: close\r\n\r\n" .. body)
            client:close()
        end)
        server:close()
        assert(search.server_pid, "could not start the stand-in directory")
        search.endpoint = Directory.ENDPOINT
        Directory.ENDPOINT = "http://127.0.0.1:" .. port .. "/search"
        search.run_when_online = NetworkMgr.runWhenOnline
        NetworkMgr.runWhenOnline = function(_self, callback) callback() end
        search.searcher = Search.new{ library = library, user_agent = "podcast.koplugin-smoke/0.1",
            subscribe = function() end }
        search.searcher:run("smoke test")
    end)

    step_when("the search lists what the directory answered", function()
        return search.searcher and search.searcher.menu
    end, function()
        local NetworkMgr = require("ui/network/manager")
        local ffiutil = require("ffi/util")
        require("net.directory").ENDPOINT = search.endpoint
        NetworkMgr.runWhenOnline = search.run_when_online
        if search.server_pid then
            ffiutil.terminateSubProcess(search.server_pid)
            ffiutil.isSubProcessDone(search.server_pid, true)
        end
        local rows = search.searcher.menu.item_table
        assert(#rows == 1 and rows[1].text == "Found: smoke test", "rows: " .. tostring(rows[1] and rows[1].text))
        assert(rows[1].help_text:find("Stand-in", 1, true), rows[1].help_text)
        search.searcher:close()
    end, 30)

    step("now playing changes the speed, remembers it per show, and hides it where it cannot", function()
        local Speed = require("speed")
        local _ = require("gettext")
        local show = { guid = "smoke-speed-1", feed_url = FEED_URL, title = "Speed Episode",
            url = "http://example.org/speed.mp3", duration = 1800 }
        local backend = NullBackend.new{ scripted = { { state = "playing", elapsed = "300", duration = "1800" } } }
        local speedy = Player.new{ backend_instance = backend }
        assert(speedy:play{ url = show.url, title = show.title, kind = "file" })
        speedy:tick()
        local screen = NowPlaying.new{ player = speedy, library = library, episode = show }
        screen:show()
        local function find(text)
            for _, row in ipairs(screen:_buttons()) do
                for _, b in ipairs(row) do if b.text == text then return b end end
            end
        end
        assert(find("1×"), "no speed button on now playing")
        -- Through the real ButtonDialog: + twice, then the chooser.
        find(_("Speed +")).callback()
        find(_("Speed +")).callback()
        assert(backend.speed == 1.2, "the backend is at " .. tostring(backend.speed))
        assert(Library.new{}:show_speed(FEED_URL) == 1.2, "the show's speed was not saved")
        assert(screen.dialog and find("1.2×"), "now playing did not show 1.2×")
        local text = screen:_status_text()
        assert(text:find("1.2× · 20:50 left", 1, true), "no time left at 1.2× in: " .. text)
        local chooser = screen:_choose_speed()
        assert(chooser.buttons and #chooser.buttons >= 4, "the chooser has no rows")
        local Screen = require("device").screen
        chooser:paintTo(Screen.bb, 0, 0)
        local picked
        for _, row in ipairs(chooser.buttons) do
            for _, b in ipairs(row) do if b.text == "1.5×" then picked = b end end
        end
        picked.callback()
        assert(backend.speed == 1.5 and not screen.asking, "the chooser did not set 1.5×")
        screen:close()

        -- The default, through the menu's real SpinWidget.
        local Podcasts = require("main")
        local plugin = Podcasts:new{ ui = { menu = { registerToMainMenu = function() end } } }
        -- The plugin's own (shared) copy of the library, as now playing uses.
        plugin.library:set_show_speed(FEED_URL, 1.5)
        local spin = plugin:_default_speed_dialog()
        spin.value = 1.3000000000000003
        spin.callback(spin)
        UIManager:close(spin)
        assert(Library.new{}:default_speed() == 1.3, "the default is " .. Library.new{}:default_speed())
        assert(Library.new{}:speed_for(FEED_URL) == 1.5, "the default overrode the show's own speed")
        -- Back to 1× for the steps after, in both copies of the library.
        for _, copy in ipairs({ plugin.library, library }) do
            copy:set_default_speed(Speed.DEFAULT)
            copy:set_show_speed(FEED_URL, nil)
        end
        library:save()

        -- A backend with no speed (GStreamer, ALSA) gets no control at all.
        local real = backend.capabilities
        backend.capabilities = { pause = true, seek = true, volume = true }
        local plain = NowPlaying.new{ player = speedy, library = library, episode = show }
        plain:show()
        for _, row in ipairs(plain:_buttons()) do
            for _, b in ipairs(row) do
                assert(not b.text:find("Speed", 1, true) and not b.text:find("×", 1, true),
                    "a speed button on a backend without speed: " .. b.text)
            end
        end
        plain:close()
        backend.capabilities = real
        speedy:stop()
    end)

    -- PODCAST_SMOKE_MPV_URL=http://127.0.0.1:.../ep.mp3 plays a local MP3
    -- through the real mpv backend (silence it with MPV_HOME holding
    -- "ao=null") and checks the speed reaches mpv and the position stays in
    -- media time. Unset, as in CI, this is skipped.
    local MPV_URL = os.getenv("PODCAST_SMOKE_MPV_URL")
    if MPV_URL and MPV_URL ~= "" then
        local Time = require("ui/time")
        local Util = require("koaudio.util")
        local real_player, real_screen, started_wall, started_media, mpv_pid
        local show = { guid = "smoke-mpv-1", feed_url = FEED_URL, title = "mpv Episode", url = MPV_URL }
        -- Each wait is scheduled by the step before it: step_when polls run
        -- side by side, and a later one must not time out ahead of its turn.
        local function stopped()
            step_when("mpv: stopping ends the player process", function()
                return not Util.pid_alive(mpv_pid)
            end, function()
                assert(mpv_pid, "no mpv pid")
                assert(not Util.pid_alive(mpv_pid), "mpv outlived stop")
            end, 5)
        end
        local function changed()
            step_when("mpv: a speed change reaches the running player", function()
                real_player:tick()
                return real_player.status.speed == "2.000"
            end, function()
                assert(real_player.status.speed == "2.000", "status speed " .. tostring(real_player.status.speed))
                mpv_pid = real_player.backend.pid
                real_screen:close()
                real_player:stop()
                library:set_show_speed(FEED_URL, nil)
                library:save()
                stopped()
            end, 10)
        end
        local function measured()
            step_when("mpv: the position runs at 1.5× wall time and saves in media time", function()
                return Time.to_s(Time.now() - started_wall) >= 6
            end, function()
                real_player:tick()
                local wall = Time.to_s(Time.now() - started_wall)
                local media = tonumber(real_player.status.elapsed) - started_media
                local ratio = media / wall
                logger.warn(string.format("SMOKE mpv %.1f s of media in %.1f s wall (%.2f×)", media, wall, ratio))
                assert(ratio > 1.25 and ratio < 1.75, string.format("played at %.2f×", ratio))
                real_screen:_save_position()
                local saved = Library.new{}:position(show)
                assert(math.abs(saved - tonumber(real_player.status.elapsed)) <= 1, "saved " .. saved)
                -- Chosen on now playing, it reaches the running mpv.
                assert(real_screen:_set_speed(2))
                changed()
            end, 20)
        end
        step("mpv: an episode starts at the show's speed", function()
            library:set_show_speed(FEED_URL, 1.5)
            library:save()
            real_player = Player.new{ backend = "mpv" }
            cleanups[#cleanups + 1] = function() real_player:stop() end
            assert(real_player.backend_name == "mpv", "not mpv: " .. tostring(real_player.backend_name))
            assert(real_player:can_change_speed(), "mpv does not offer speed")
            real_player:set_speed(library:speed_for(FEED_URL))
            assert(real_player:play{ url = MPV_URL, title = show.title, kind = "file" })
            logger.warn("SMOKE mpv backend pid: " .. tostring(real_player.backend.pid))
            step_when("mpv: playing at 1.5×", function()
                return real_player:tick() == "playing" and (tonumber(real_player.status.elapsed) or 0) >= 1
            end, function()
                assert(real_player.state == "playing", "mpv never played: " .. tostring(real_player.status.error))
                assert(real_player.status.speed == "1.500", "status speed " .. tostring(real_player.status.speed))
                -- Started at the rate, with pitch correction asked for outright.
                local handle = assert(io.open("/proc/" .. tostring(real_player.backend.pid) .. "/cmdline", "rb"))
                local cmdline = handle:read("*a"):gsub("%z", " ")
                handle:close()
                assert(cmdline:find("--speed=1.500", 1, true), "mpv was not started at 1.5×: " .. cmdline)
                assert(cmdline:find("--audio-pitch-correction=yes", 1, true), "no pitch correction: " .. cmdline)
                real_screen = NowPlaying.new{ player = real_player, library = library, episode = show }
                real_screen:show()
                started_wall, started_media = Time.now(), tonumber(real_player.status.elapsed)
                measured()
            end, 20)
        end)
    else
        skipped = skipped + 1
        logger.warn("SMOKE SKIP: mpv playback speed (set PODCAST_SMOKE_MPV_URL)")
    end


    -- PODCAST_SMOKE_ABS_URL=http://127.0.0.1:… (a throwaway Audiobookshelf
    -- with one podcast library holding a show of at least two episodes),
    -- PODCAST_SMOKE_ABS_USER and PODCAST_SMOKE_ABS_PASSWORD_FILE (a file
    -- holding the password) drive the real connect dialogs, browsing, a
    -- download through the queue and, where mpv is installed, a stream.
    -- Unset, as in CI, this is skipped: CI stays offline.
    local ABS_URL = os.getenv("PODCAST_SMOKE_ABS_URL")
    if ABS_URL and ABS_URL ~= "" then
        local abs = {}
        local function read_file(path)
            local handle = path and io.open(path, "rb")
            if not handle then return nil end
            local text = handle:read("*a")
            handle:close()
            return text
        end
        local function file_mode(path)
            local pipe = io.popen("stat -c %a '" .. path .. "' 2>/dev/null")
            local mode = pipe and pipe:read("*a"):gsub("%s", "") or ""
            if pipe then pipe:close() end
            return mode
        end
        abs.user = os.getenv("PODCAST_SMOKE_ABS_USER") or "root"
        abs.password = (read_file(os.getenv("PODCAST_SMOKE_ABS_PASSWORD_FILE")) or ""):gsub("[\r\n]+$", "")

        local function restore()
            local NetworkMgr = require("ui/network/manager")
            if abs.run_when_online then NetworkMgr.runWhenOnline = abs.run_when_online end
            if abs.is_connected then NetworkMgr.isConnected = abs.is_connected end
            abs.run_when_online, abs.is_connected = nil, nil
            if abs.player then pcall(abs.player.stop, abs.player) end
        end
        cleanups[#cleanups + 1] = restore

        -- After the downloads above: the queue runs one run at a time.
        step_when("Audiobookshelf: connect refuses public http, warns about local http, and signs in", function()
            return dl.view and dl.view.menu == nil and not require("queue").is_running()
        end, function()
            assert(abs.password ~= "", "PODCAST_SMOKE_ABS_PASSWORD_FILE is empty or unreadable")
            local DataStorage = require("datastorage")
            local NetworkMgr = require("ui/network/manager")
            local AbsSource = require("abs.source")
            local AbsView = require("ui/abs")
            abs.run_when_online, abs.is_connected = NetworkMgr.runWhenOnline, NetworkMgr.isConnected
            NetworkMgr.runWhenOnline = function(_self, callback) callback() end
            NetworkMgr.isConnected = function() return true end
            abs.library = Library.new{
                path = DataStorage:getSettingsDir() .. "/podcast-abs-smoke.lua",
                download_dir = DataStorage:getDataDir() .. "/podcasts-abs-smoke",
            }
            local Podcasts = require("main")
            local plugin = Podcasts:new{ ui = { menu = { registerToMainMenu = function() end } } }
            plugin.library = abs.library
            abs.source = AbsSource.shared()
            assert(plugin.abs == abs.source, "the plugin has a sign-in of its own")
            -- The progress queue on this step's library, sent through real
            -- background subprocesses.
            abs.sync = require("abs.sync").new{ library = abs.library, source = abs.source }
            abs.sync:attach()
            assert(abs.source.account.path == DataStorage:getSettingsDir() .. "/podcast-abs.lua",
                "the account file is at " .. tostring(abs.source.account.path))
            abs.view = AbsView.new{
                library = abs.library, source = abs.source, sync = abs.sync, user_agent = "podcast.koplugin-smoke/0.1",
                get_player = function() return abs.player end,
                started = function(episode) abs.started = episode end,
                start_queue = function() return plugin:_start_queue() end,
            }
            -- The menu offers to connect, and nothing else yet.
            local items = abs.view:menu_items()
            assert(items[1].text_func() == require("gettext")("Connect to a server"), items[1].text_func())

            local shown
            local real_show = UIManager.show
            UIManager.show = function(manager, widget, ...)
                shown = widget
                return real_show(manager, widget, ...)
            end
            local ok, err = pcall(function()
                abs.view:connect()
                shown:setInputText("http://abs.example.com")
                shown.buttons[1][2].callback()
                assert(shown.text and shown.text:find("only allowed", 1, true), "public http was not refused")
                UIManager:close(shown)
                abs.view:connect()
                shown:setInputText(ABS_URL)
                shown.buttons[1][2].callback()
                assert(shown.ok_callback and shown.text:find("plain HTTP", 1, true), "no warning about http")
                shown.ok_callback()
                local credentials = shown
                assert(credentials.input_fields and #credentials.input_fields == 2, "no username and password")
                assert(credentials.input_fields[2].text_type == "password", "the password is shown as typed")
                credentials.input_fields[1]:setText(abs.user)
                credentials.input_fields[2]:setText(abs.password)
                credentials.buttons[1][2].callback()
            end)
            UIManager.show = real_show
            assert(ok, err)
        end, 120)

        step_when("Audiobookshelf: the token is kept 0600, the password nowhere, and its library lists", function()
            return abs.source and abs.source:signed_in() and abs.view.menu ~= nil
        end, function()
            local path = abs.source.account.path
            assert(abs.source:signed_in(), "not signed in")
            local text = assert(read_file(path), "no account file")
            assert(file_mode(path) == "600", "account file mode " .. file_mode(path))
            assert(not text:find(abs.password, 1, true), "the password was saved")
            assert(not read_file(abs.library.path) or not read_file(abs.library.path):find(
                abs.source.account.data.access_token, 1, true), "a token in the library file")
            logger.warn("SMOKE abs signed in as " .. tostring(abs.source.account:username())
                .. " on " .. tostring(abs.source.account.data.server_version))
            local menu = abs.view.menu
            assert(menu.title:find("Audiobookshelf", 1, true), "title " .. tostring(menu.title))
            assert(#menu.item_table >= 1, "no shows")
            abs.show = menu.item_table[1].show
            logger.warn("SMOKE abs show: " .. tostring(abs.show.title) .. ", " .. tostring(abs.show.episodes) .. " episodes")
            -- The sources stay apart: nothing joined the podcast list.
            assert(#abs.library:subscriptions() == 0, "a server show became a subscription")
            local items = abs.view:menu_items()
            assert(items[1].text_func():find("127.0.0.1", 1, true), items[1].text_func())
            abs.view:open_show(abs.show)
        end, 60)

        step_when("Audiobookshelf: a show's episodes open in the episode list", function()
            return abs.view and abs.view.episodes and abs.view.episodes.menu ~= nil
        end, function()
            local rows = abs.view.episodes.menu.item_table
            assert(#rows >= 2, "rows: " .. #rows)
            abs.episodes = abs.view.feed.episodes
            for index, episode in ipairs(abs.episodes) do
                assert(episode.feed_url == "abs:" .. abs.show.id, "feed_url " .. tostring(episode.feed_url))
                assert(rows[index].text == episode.title, "row " .. index)
            end
            assert(abs.view.episodes.menu.title:find("Audiobookshelf", 1, true), "the list does not say where it is from")
            -- Download goes through the queue, with the sign-in as a header.
            abs.view.episodes:_download(abs.episodes[2], abs.view.feed)
            assert(require("queue").is_running(), "the download did not start")
        end, 60)

        step_when("Audiobookshelf: the download lands, whole, through the queue", function()
            return abs.library:is_downloaded(abs.episodes[2]) and not require("queue").is_running()
        end, function()
            local path = assert(abs.library:download_path(abs.episodes[2]), "not downloaded")
            local size = #assert(read_file(path))
            assert(size == abs.episodes[2].size, size .. " bytes, the server says " .. tostring(abs.episodes[2].size))
            assert(not read_file(abs.library.path):find(abs.source.account.data.access_token, 1, true),
                "a token in the library file")
            logger.warn("SMOKE abs downloaded " .. size .. " bytes")
            abs.downloaded = true
        end, 60)

        -- The server's place for an episode, read directly.
        local function server_place(episode)
            local client = abs.source:client()
            local data = client:request("GET", "/api/me/progress/" .. abs.show.id .. "/" .. episode.guid)
            abs.source:keep(client)
            return data
        end
        -- Another device moves the place on the server.
        local function elsewhere(episode, seconds)
            local client = abs.source:client()
            local ok, err = client:request("PATCH", "/api/me/progress/" .. abs.show.id .. "/" .. episode.guid,
                { json = { currentTime = seconds, duration = episode.duration, isFinished = false }, raw = true })
            abs.source:keep(client)
            assert(ok, "could not move the place on the server: " .. tostring(err))
        end

        step_when("Audiobookshelf: a place saved offline waits, and is sent in the background on connecting",
            function() return abs.downloaded end, function()
            local NetworkMgr = require("ui/network/manager")
            local Progress = require("abs.progress")
            -- The newest episode is the longest (70 s): 5 s in is not played.
            abs.sync_episode = abs.episodes[1]
            NetworkMgr.isConnected = function() return false end
            abs.library:set_position(abs.sync_episode, 5)
            abs.library:save()
            assert(abs.sync:pending_count() == 1, "not queued: " .. abs.sync:pending_count())
            assert(abs.sync:flush("pause") == false, "a flush ran offline")
            local item = abs.view:menu_items()[2]
            assert(item.text_func():find("1 waiting", 1, true), item.text_func())
            -- The queue is in the library file, for after a restart.
            local reloaded = Library.new{ path = abs.library.path }
            assert(Progress.count(reloaded) == 1, "the queue was not saved")
            NetworkMgr.isConnected = function() return true end
            assert(abs.sync:flush("connect"), "no flush on connecting")
            assert(abs.sync.running, "the flush is not running in the background")
            abs.flushing = true
        end, 30)

        step_when("Audiobookshelf: the server has the place, and the queue is empty", function()
            return abs.flushing and not abs.sync.running
        end, function()
            assert(abs.sync:pending_count() == 0, "still waiting: " .. abs.sync:pending_count()
                .. " " .. tostring(abs.sync.last and (abs.sync.last.error or abs.sync.last.kept)))
            local place = assert(server_place(abs.sync_episode), "the server has no place")
            assert(place.currentTime == 5 and place.isFinished == false,
                "the server has " .. tostring(place.currentTime))
            logger.warn("SMOKE abs progress sent: server at " .. tostring(place.currentTime) .. " s")
            -- Now another device moves it on, and the show is opened again.
            elsewhere(abs.sync_episode, 8)
            abs.old_episodes = abs.view.episodes
            abs.old_episodes:_close_menu()
            abs.view:open_show(abs.show)
        end, 60)

        step_when("Audiobookshelf: opening the show takes the newer place from the server", function()
            return abs.old_episodes ~= nil and abs.view.episodes ~= abs.old_episodes
                and abs.view.episodes.menu ~= nil
        end, function()
            assert(abs.library:position(abs.sync_episode) == 8,
                "the place here is " .. abs.library:position(abs.sync_episode))
            assert(abs.sync:pending_count() == 0, "taking the server's place queued it to send back")
            local row = abs.view.episodes.menu.item_table[1].help_text or ""
            logger.warn("SMOKE abs pulled 0:08 from the server: " .. row)

            local Util = require("koaudio.util")
            if not Util.has_command("mpv") then
                skipped = skipped + 1
                logger.warn("SMOKE SKIP: Audiobookshelf stream (no mpv)")
                return
            end
            local DataStorage = require("datastorage")
            local run_dir = DataStorage:getDataDir() .. "/abs-smoke-run"
            os.execute("mkdir -p '" .. run_dir .. "'")
            abs.player = Player.new{ backend = "mpv", runtime_dir = run_dir }
            -- Moved on again elsewhere just before Play: Play reads it first.
            elsewhere(abs.sync_episode, 9)
            abs.started = nil
            -- Not downloaded, so it streams.
            abs.view.episodes:_play(abs.episodes[1], true)
            abs.playing = true
        end, 60)

        step_when("Audiobookshelf: Play reads the server's place first and resumes there", function()
            return abs.playing and abs.started ~= nil
        end, function()
            assert(abs.started == abs.episodes[1], "the stream did not start")
            assert(abs.library:position(abs.sync_episode) == 9,
                "Play did not take the server's place: " .. abs.library:position(abs.sync_episode))
            abs.pid = abs.player.backend.pid
            logger.warn("SMOKE abs mpv pid: " .. tostring(abs.pid))
            local handle = assert(io.open("/proc/" .. tostring(abs.pid) .. "/cmdline", "rb"))
            abs.cmdline = handle:read("*a"):gsub("%z", " ")
            handle:close()

            step_when("Audiobookshelf: the stream plays with the token off mpv's command line", function()
                return abs.player:tick() == "playing" and (tonumber(abs.player.status.elapsed) or 0) >= 1
            end, function()
                local token = abs.source.account.data.access_token
                assert(abs.player.state == "playing", "mpv: " .. tostring(abs.player.status.error))
                assert(not abs.cmdline:find(token, 1, true), "the token is on mpv's command line")
                assert(not abs.cmdline:find("Bearer", 1, true), "a header is on mpv's command line")
                assert(abs.cmdline:find("--include=", 1, true), "no include file: " .. abs.cmdline)
                assert(not read_file(abs.player.backend.headers_path), "the headers file outlived the start")
                local log = read_file(abs.player.backend.log_path) or ""
                assert(not log:find(token, 1, true), "the token is in mpv's log")
                local pipe = io.popen("ps -eo args 2>/dev/null")
                local listing = pipe and pipe:read("*a") or ""
                if pipe then pipe:close() end
                assert(not listing:find(token, 1, true), "the token shows in ps")
                local duration = tonumber(abs.player.status.duration) or 0
                assert(math.abs(duration - (abs.episodes[1].duration or 0)) <= 1, "duration " .. duration)
                logger.warn("SMOKE abs streamed " .. tostring(abs.player.status.elapsed) .. " s, cmdline clean")
                abs.player:stop()
                restore()
            end, 30)
        end, 60)
    else
        skipped = skipped + 1
        logger.warn("SMOKE SKIP: Audiobookshelf (set PODCAST_SMOKE_ABS_URL)")
    end

    -- PODCAST_SMOKE_ABS_BOOKS_URL=http://127.0.0.1:… (a throwaway
    -- Audiobookshelf with a book library holding a book of at least two
    -- files in a series), with PODCAST_SMOKE_ABS_USER and
    -- PODCAST_SMOKE_ABS_PASSWORD_FILE: the book lists, a book's detail, a
    -- download of every file through the queue and, where mpv is installed,
    -- a stream that crosses from the first file into the second.
    local BOOKS_URL = os.getenv("PODCAST_SMOKE_ABS_BOOKS_URL")
    if BOOKS_URL and BOOKS_URL ~= "" then
        local books = {}
        local function read_file(path)
            local handle = path and io.open(path, "rb")
            if not handle then return nil end
            local text = handle:read("*a")
            handle:close()
            return text
        end
        local function restore()
            local NetworkMgr = require("ui/network/manager")
            if books.run_when_online then NetworkMgr.runWhenOnline = books.run_when_online end
            if books.is_connected then NetworkMgr.isConnected = books.is_connected end
            books.run_when_online, books.is_connected = nil, nil
            if books.player then pcall(books.player.stop, books.player) end
        end
        cleanups[#cleanups + 1] = restore

        step_when("Audiobookshelf books: signs in and lists a book library three ways", function()
            return dl.view and dl.view.menu == nil and not require("queue").is_running()
        end, function()
            local password = (read_file(os.getenv("PODCAST_SMOKE_ABS_PASSWORD_FILE")) or ""):gsub("[\r\n]+$", "")
            assert(password ~= "", "PODCAST_SMOKE_ABS_PASSWORD_FILE is empty or unreadable")
            local DataStorage = require("datastorage")
            local NetworkMgr = require("ui/network/manager")
            local AbsAccount = require("abs.account")
            local AbsSource = require("abs.source")
            local AbsView = require("ui/abs")
            books.run_when_online, books.is_connected = NetworkMgr.runWhenOnline, NetworkMgr.isConnected
            NetworkMgr.runWhenOnline = function(_self, callback) callback() end
            NetworkMgr.isConnected = function() return true end
            books.library = Library.new{
                path = DataStorage:getSettingsDir() .. "/podcast-abs-books-smoke.lua",
                download_dir = DataStorage:getDataDir() .. "/podcasts-abs-books-smoke",
            }
            books.source = AbsSource.new{ path = DataStorage:getSettingsDir() .. "/podcast-abs-books.lua" }
            local url, _why, insecure = AbsAccount.normalize_server(BOOKS_URL)
            books.source.account:set_server(assert(url, "not a local server address"), insecure)
            local client = books.source:client()
            assert(client:login(os.getenv("PODCAST_SMOKE_ABS_USER") or "root", password))
            books.source:keep(client)
            books.sync = require("abs.sync").new{ library = books.library, source = books.source }
            books.sync:attach()
            local Podcasts = require("main")
            local plugin = Podcasts:new{ ui = { menu = { registerToMainMenu = function() end } } }
            plugin.library = books.library
            plugin.abs = books.source
            books.view = AbsView.new{
                library = books.library, source = books.source, sync = books.sync,
                user_agent = "podcast.koplugin-smoke/0.1",
                get_player = function() return books.player end,
                started = function(episode) books.started = episode end,
                start_queue = function() return plugin:_start_queue() end,
            }
            books.view:browse()
        end, 60)

        step_when("Audiobookshelf books: by series, in series order, to a book's detail", function()
            local menu = books.view and books.view.menu
            return menu ~= nil and menu.item_table[1] and menu.item_table[1].view ~= nil
        end, function()
            local _ = require("gettext")
            local menu = books.view.menu
            local views = {}
            for _index, item in ipairs(menu.item_table) do views[#views + 1] = item.view end
            assert(table.concat(views, " ") == "title author series", "views: " .. table.concat(views, " "))
            local by_series = menu.item_table[3]
            menu:onMenuSelect(by_series)
            local series_menu = books.view.menu
            assert(series_menu ~= menu and series_menu.item_table[1].group, "no series list")
            series_menu:onMenuSelect(series_menu.item_table[1])
            local list = books.view.menu
            local first = list.item_table[1]
            assert(first.book and first.text:find("^#"), "a series' book without its number: " .. tostring(first.text))
            logger.warn("SMOKE abs book row: " .. first.text .. " / " .. tostring(first.help_text))
            list:onMenuSelect(first)
        end, 30)

        step_when("Audiobookshelf books: the book opens as one row, files and chapters on one timeline", function()
            return books.view.episodes and books.view.episodes.menu ~= nil
        end, function()
            books.book = books.view.feed.episodes[1]
            assert(#books.view.feed.episodes == 1, "a book is one row")
            assert(books.book.tracks and #books.book.tracks >= 2, "not a book of several files")
            assert(books.book.chapter_list and #books.book.chapter_list >= 2, "no chapters")
            assert(books.book.description:find("Chapters", 1, true), "the detail has no chapters")
            books.view.episodes:_download(books.book, books.view.feed)
            assert(require("queue").is_running(), "the download did not start")
        end, 60)

        step_when("Audiobookshelf books: every file lands through the queue, chapters beside them", function()
            return books.library:is_downloaded(books.book) and not require("queue").is_running()
        end, function()
            local files = assert(books.library:track_files(books.book), "the files are not recorded")
            assert(#files == #books.book.tracks, #files .. " files")
            for index, file in ipairs(files) do
                local size = #assert(read_file(file))
                assert(size == books.book.tracks[index].size, "file " .. index .. ": " .. size .. " bytes")
            end
            assert(books.library:chapters_path(books.book), "no chapters kept")
            assert(not read_file(books.library.path):find(books.source.account.data.access_token, 1, true),
                "a token in the library file")
            -- Played from the stream, not the files: forget them.
            books.library:forget_download(books.book)
            assert(not read_file(files[2]), "a file outlived Delete download")
            books.downloaded = true
        end, 60)

        step_when("Audiobookshelf books: a stream resumes in the first file and plays on into the second",
            function() return books.downloaded end, function()
            local Util = require("koaudio.util")
            if not Util.has_command("mpv") then
                skipped = skipped + 1
                logger.warn("SMOKE SKIP: Audiobookshelf book stream (no mpv)")
                return
            end
            local DataStorage = require("datastorage")
            local run_dir = DataStorage:getDataDir() .. "/abs-books-smoke-run"
            os.execute("mkdir -p '" .. run_dir .. "'")
            books.player = require("multitrack").install(Player.new{ backend = "mpv", runtime_dir = run_dir })
            books.boundary = books.book.tracks[1].duration
            -- Four seconds before the end of the first file.
            books.library:set_position(books.book, books.boundary - 4)
            books.library:save()
            -- Play checks the server's place first, in a subprocess: the
            -- place here is the newer.
            books.view.episodes:_play(books.book, true)

            step_when("Audiobookshelf books: into the second file, the place counted on the whole book", function()
                if books.started ~= books.book then return false end
                books.player:tick()
                local current = books.player.backend:current()
                return current and current.index == 2 and books.player.state == "playing"
                    and (tonumber(books.player.status.elapsed) or 0) >= books.boundary + 1
            end, function()
                local elapsed = tonumber(books.player.status.elapsed)
                local total = tonumber(books.player.status.duration)
                assert(math.abs(total - books.book.duration) <= 1, "duration " .. tostring(total))
                assert(elapsed >= books.boundary and elapsed < books.boundary + 15, "at " .. tostring(elapsed))
                local cmdline = read_file("/proc/" .. tostring(books.player.backend.inner.pid) .. "/cmdline") or ""
                assert(not cmdline:find(books.source.account.data.access_token, 1, true), "the token on mpv's command line")
                logger.warn(string.format("SMOKE abs book crossed into file 2 at %s of %s", elapsed, total))
                books.player:stop()
                restore()
            end, 40)
        end, 30)
    else
        skipped = skipped + 1
        logger.warn("SMOKE SKIP: Audiobookshelf books (set PODCAST_SMOKE_ABS_BOOKS_URL)")
    end

    step("plugin instantiates and registers a menu", function()
        local Podcasts = require("main")
        local registered
        local plugin = Podcasts:new{
            ui = { menu = { registerToMainMenu = function(_, p) registered = p end } },
        }
        assert(registered == plugin, "plugin did not register itself")

        local menu_items = {}
        plugin:addToMainMenu(menu_items)
        local entry = menu_items.podcasts
        assert(entry, "no podcasts menu entry")
        assert(entry.sorting_hint == "tools")
        assert(#entry.sub_item_table >= 6, "expected the full submenu")
        for _, sub in ipairs(entry.sub_item_table) do
            assert(sub.text or sub.text_func, "submenu entry with no label")
            if sub.text_func then assert(type(sub.text_func()) == "string") end
            if sub.enabled_func then sub.enabled_func() end
        end
    end)

    -- The paths that only exist on device: KOReader's own luasocket/luasec
    -- stack. curl covers neither, so nothing above has exercised what ships.
    step("Fetch auto-selects KOReader's own HTTP stack", function()
        assert(Fetch.new().kind == "koreader",
            "expected the koreader fetcher on device, got " .. tostring(Fetch.new().kind))
    end)

    step("a real feed over HTTPS through luasec", function()
        local body, err = Fetch.new("koreader"):get(FEED_URL, { timeout = 45 })
        assert(body, "luasec request failed: " .. tostring(err))
        local feed, parse_err = Parser.parse(body, { max_episodes = 5 })
        assert(feed, "parse failed: " .. tostring(parse_err))
        assert(#feed.episodes > 0, "no episodes parsed")
        logger.warn(string.format("SMOKE feed: %s, %d bytes, %d episodes",
            feed.channel.title, #body, #feed.episodes))
        for _, found in ipairs(feed.episodes) do
            assert(found.url and found.url ~= "", "episode with no audio survived")
            logger.warn("SMOKE   episode: " .. found.title:sub(1, 48) ..
                " (" .. (DateTime.format_duration(found.duration) or "?") .. ")")
        end
    end, true)

    -- luasocket cannot follow a redirect across schemes on its own, so this is
    -- the manual redirect loop against a real 301, through both clients.
    step("feed cache lands in KOReader's cache dir", function()
        local DataStorage = require("datastorage")
        local dir = require("net.feedcache").new{}.dir
        assert(dir:find(DataStorage:getDataDir() .. "/cache/", 1, true),
            "feed cache is not under the cache dir: " .. dir)
    end)

    step("feed cache revalidates over luasec", function()
        local FeedCache = require("net.feedcache")
        local cache = FeedCache.new{}
        -- Validators-only feed (no max-age), so the second get is a real 304.
        local url = "https://feeds.libsyn.com/60664/rss"
        local fetch = Fetch.new("koreader")
        local first, err = cache:get(fetch, url, { timeout = 45 })
        assert(first, "first fetch failed: " .. tostring(err))
        local second, err2, _, info = FeedCache.new{}:get(fetch, url, { timeout = 45 })
        assert(second == first, "second fetch did not return the cached body: " .. tostring(err2))
        logger.warn("SMOKE   feed cache: " .. tostring(info.from_cache or "refetched"))
        -- Only this feed: emptying the cache here deleted the copy primed for
        -- the auto-refresh subprocess, which only runs once these steps end.
        forget_cached(url)
    end, true)

    step("an http -> https permanent redirect through luasocket", function()
        local http_url = FEED_URL:gsub("^https:", "http:")
        local body, err, _code, info = Fetch.new("koreader"):get(http_url, { timeout = 45 })
        assert(body, "redirected request failed: " .. tostring(err))
        assert(info.url == FEED_URL, "ended at " .. tostring(info.url))
        assert(info.moved_to == FEED_URL, "moved_to was " .. tostring(info.moved_to))
    end, true)

    step("resumable download over KOReader's HTTP stack", function()
        local DataStorage = require("datastorage")
        local path = DataStorage:getDataDir() .. "/podcast-smoke.bin"
        os.remove(path)
        -- A small, stable file: this is testing the transport and the resume
        -- bookkeeping, not anyone's CDN.
        local size, err = Fetch.new("koreader")
            :download("https://feeds.npr.org/510289/podcast.xml", path)
        assert(not err, "download failed: " .. tostring(err))
        assert(size > 0, "downloaded nothing")
        assert(Fetch.file_size(path) == size, "reported size disagrees with the file")
        logger.warn(string.format("SMOKE downloaded %d bytes via luasec", size))
        os.remove(path)
    end, true)

    step("backend detection reports a reason on this device", function()
        local Detect = require("koaudio.detect")
        local _backend, name, rejections = Detect.select()
        logger.warn("SMOKE platform=" .. Detect.platform() .. " backend=" .. tostring(name))
        for backend, reason in pairs(rejections) do
            logger.warn("SMOKE   reject " .. backend .. ": " .. reason)
        end
    end)

    local function finish()
        if waiting > 0 then
            UIManager:scheduleIn(0.25, finish)
            return
        end
        for _, cleanup in ipairs(cleanups) do pcall(cleanup) end
        logger.warn(string.format("SMOKE RESULT: %d passed, %d failed, %d skipped",
            pass, fail, skipped))
        UIManager:scheduleIn(0.5, function() UIManager:quit() end)
    end
    finish()
end)

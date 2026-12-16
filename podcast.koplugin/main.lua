--[[--
podcast.koplugin -- podcasts for KOReader.

Menu wiring only; the work lives in ui/ and in the feed and library modules.

KOReader builds one instance of this plugin for the file manager and another
for every book it opens, closing the old one as it goes, so nothing that has
to outlive a screen lives here. Playback belongs to listening.lua, one per
KOReader process, which every instance shares: the same menu, with the same
Now playing and Stop, in the file manager and in the reader.

The player is shared with the radio plugin through koaudio, which is vendored
here from shoutkit.koplugin. Note the submodule requires below: KOReader's
PluginLoader puts only "<plugin>/?.lua" on package.path and never "?/init.lua"
(frontend/pluginloader.lua), so `require("koaudio")` cannot resolve the
directory from inside a plugin.
]]

local WidgetContainer = require("ui/widget/container/widgetcontainer")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local _ = require("gettext")

local AbsSource = require("abs.source")
local AbsSync = require("abs.sync")
local AbsView = require("ui/abs")
local AutoRefresh = require("autorefresh")
local Detect = require("koaudio.detect")
local Episodes = require("ui/episodes")
local Library = require("library")
local Listening = require("listening")
local Queue = require("queue")
local QueueView = require("ui/queue")
local Retention = require("retention")
local Speed = require("speed")
local Subscriptions = require("ui/subscriptions")
local UpNext = require("upnext")
local UpNextView = require("ui/upnext")

local USER_AGENT =
    "podcast.koplugin/0.1.0 (+https://github.com/KevinTCoughlin/podcast.koplugin)"

local Podcasts = WidgetContainer:extend{
    name = "podcasts",
    is_doc_only = false,
}

--- State shared by every instance. KOReader makes a plugin instance for the
-- file manager and another for each document, and work started in the
-- background outlives the instance that started it: with a library each, the
-- instance that finished a refresh and the one now open would each save its
-- own copy over the other's.
local shared = {}

function Podcasts:init()
    shared.library = shared.library or Library.new{}
    self.library = shared.library
    self.listening = Listening.shared{ library = shared.library }
    -- Audiobookshelf's sign-in: one owner per process, like the player.
    self.abs = AbsSource.shared{ user_agent = USER_AGENT }
    -- Its listening progress, queued and sent from here (abs/sync.lua).
    local listening = self.listening
    self.abs_sync = AbsSync.shared{
        library = shared.library,
        source = self.abs,
        -- The place in the episode playing is this device's while it plays.
        skip = function(episode)
            local playing = listening.episode
            return listening:is_active() and playing ~= nil
                and playing.feed_url == episode.feed_url and playing.guid == episode.guid
        end,
    }
    if not listening.on_sync then
        local sync = self.abs_sync
        listening.on_sync = function(reason) sync:flush(reason) end
    end
    -- An Audiobookshelf episode in up next streams with this sign-in.
    listening.source = listening.source or self.abs
    -- Anything left from last time goes once KOReader has settled, if
    -- online; otherwise at the next connection.
    if not shared.abs_flush_scheduled then
        shared.abs_flush_scheduled = true
        local sync = self.abs_sync
        UIManager:scheduleIn(AutoRefresh.CONNECT_DELAY, function() sync:flush("start") end)
    end
    self.ui.menu:registerToMainMenu(self)
end

--- The Audiobookshelf menus (ui/abs.lua).
function Podcasts:_abs_view()
    return AbsView.new{
        library = self.library,
        source = self.abs,
        sync = self.abs_sync,
        user_agent = USER_AGENT,
        get_player = function() return self:_get_player() end,
        started = function(episode) self.listening:started(episode) end,
        start_queue = function() return self:_start_queue() end,
    }
end

function Podcasts:_get_player()
    return self.listening:get_player()
end

function Podcasts:_subscriptions()
    return Subscriptions.new{
        library = self.library,
        user_agent = USER_AGENT,
        get_player = function() return self:_get_player() end,
        -- The shared owner remembers the episode, so "Now playing" reopens
        -- it from any screen, and keeps its place in the background.
        started = function(episode) self.listening:started(episode) end,
        sweep = function() return self:_sweep() end,
        start_queue = function() return self:_start_queue() end,
    }
end

--- Applies the retention settings (see retention.lua). Never touches the
-- episode the player has open. Returns the sweep's result; tells the user
-- when anything was deleted, unless `quiet`.
function Podcasts:_sweep(quiet)
    local playing, playing_path
    local player = self.listening.player
    if player and player.state ~= "stopped" then
        playing = self.listening.episode
        playing_path = player.item and player.item.url
    end
    local result = Retention.sweep(self.library, {
        playing = playing, playing_path = playing_path, protected = Queue.protected(self.library),
    })
    if result.changed then self.library:save() end
    if #result.deleted > 0 and not quiet then
        UIManager:show(InfoMessage:new{
            text = string.format(_("Auto-deleted %d downloaded episodes (%.0f MB)."),
                #result.deleted, result.bytes / 1048576),
            timeout = 3,
        })
    end
    return result
end

function Podcasts:_retention_menu()
    local library = self.library
    local function settings() return library:retention() end
    local function spin(title, info, value, min, max, apply, extra_text, extra)
        local SpinWidget = require("ui/widget/spinwidget")
        UIManager:show(SpinWidget:new{
            title_text = title,
            info_text = info,
            value = value,
            value_min = min,
            value_max = max,
            default_value = nil,
            ok_text = _("Set"),
            callback = function(widget) apply(widget.value) end,
            extra_text = extra_text,
            extra_callback = extra,
        })
    end
    return {
        {
            text = _("Auto-delete downloads"),
            checked_func = function() return settings().enabled end,
            callback = function()
                library:set_retention{ enabled = not settings().enabled }
                library:save()
            end,
        },
        {
            text_func = function()
                local keep = settings().keep_latest
                if keep == 0 then return _("Keep per show: no limit") end
                return string.format(_("Keep per show: latest %d"), keep)
            end,
            keep_menu_open = true,
            callback = function(touchmenu)
                local keep = settings().keep_latest
                spin(_("Downloads to keep per show"),
                    _("Older downloads past this are deleted. 0 keeps them all."),
                    keep > 0 and keep or Library.RETENTION_DEFAULTS.keep_latest, 0, 100,
                    function(value)
                        library:set_retention{ keep_latest = value }
                        library:save()
                        if touchmenu then touchmenu:updateItems() end
                    end)
            end,
        },
        {
            text_func = function()
                local days = settings().played_days
                if not days then return _("Delete played: never") end
                if days == 0 then return _("Delete played: right away") end
                return string.format(_("Delete played: after %d days"), days)
            end,
            keep_menu_open = true,
            callback = function(touchmenu)
                local days = settings().played_days
                spin(_("Delete played episodes after"),
                    _("Days after an episode is marked played. 0 deletes it at the next clean-up."),
                    days or Library.RETENTION_DEFAULTS.played_days, 0, 365,
                    function(value)
                        library:set_retention{ played_days = value }
                        library:save()
                        if touchmenu then touchmenu:updateItems() end
                    end,
                    _("Never"),
                    function()
                        library:set_retention{ played_days = false }
                        library:save()
                        if touchmenu then touchmenu:updateItems() end
                    end)
            end,
        },
        {
            text = _("Clean up now"),
            enabled_func = function() return settings().enabled end,
            callback = function()
                local result = self:_sweep(true)
                UIManager:show(InfoMessage:new{
                    text = #result.deleted == 0 and _("Nothing to delete.")
                        or string.format(_("Deleted %d downloaded episodes (%.0f MB)."),
                            #result.deleted, result.bytes / 1048576),
                    timeout = 3,
                })
            end,
        },
    }
end

--- KOReader broadcasts this whenever the network comes up, whoever brought it
-- up. Starting the work a moment later, as KOSync does, gives DNS time.
function Podcasts:onNetworkConnected()
    if self._on_connect then UIManager:unschedule(self._on_connect) end
    self._on_connect = function()
        self._on_connect = nil
        self:_start_queue()
        self:_auto_refresh()
        self.abs_sync:flush("connect")
    end
    UIManager:scheduleIn(AutoRefresh.CONNECT_DELAY, self._on_connect)
end

--- The Wi-Fi is going, or has gone: stop what needs it now rather than let it
-- time out. A download stopped this way keeps its partial file and is not
-- counted as a failure.
function Podcasts:onNetworkDisconnecting()
    if self._on_connect then
        UIManager:unschedule(self._on_connect)
        self._on_connect = nil
    end
    Queue.stop()
    AutoRefresh.cancel()
end

Podcasts.onNetworkDisconnected = Podcasts.onNetworkDisconnecting

--- A small notification, not a dialog: it does not take the page away from
-- whatever is being read.
local function notify(text)
    local ok, Notification = pcall(require, "ui/widget/notification")
    if ok then
        UIManager:show(Notification:new{ text = text })
    else
        UIManager:show(InfoMessage:new{ text = text, timeout = 3 })
    end
end

--- Refreshes in the background if auto-refresh is on and due (see
-- autorefresh.lua), or always with `force`. Returns AutoRefresh.start's result.
function Podcasts:_auto_refresh(force)
    return AutoRefresh.start(self.library, {
        force = force,
        user_agent = USER_AGENT,
        on_done = function(summary)
            if #summary.new > 0 then
                notify(string.format(_("Podcasts: %d new episodes"), #summary.new))
            elseif force then
                notify(summary.refreshed > 0 and _("Podcasts: nothing new")
                    or _("Podcasts: could not reach the feeds"))
            end
        end,
    })
end

--- Starts downloading the queue in the background, if there is anything to
-- download and no run already. Returns Queue.start's result.
function Podcasts:_start_queue()
    return Queue.start(self.library, {
        user_agent = USER_AGENT,
        -- An Audiobookshelf episode's sign-in, fetched fresh for each download.
        headers_for = function(entry) return self.abs:headers_for(entry) end,
        sweep = function() self:_sweep() end,
        -- Progress repaints on the queue list's own, slower timer.
        on_item = function()
            if self.queue_view then self.queue_view:refresh(true) end
        end,
        on_finished = function(summary)
            if self.queue_view then self.queue_view:refresh(true) end
            if summary.stopped then return end
            local downloaded, failed = #summary.downloaded, #summary.failed
            if downloaded == 0 and failed == 0 then return end
            local text = string.format(_("Podcasts: downloaded %d episodes"), downloaded)
            if failed > 0 then text = text .. string.format(_(", %d failed"), failed) end
            notify(text)
        end,
    })
end

function Podcasts:_show_queue()
    local NetworkMgr = require("ui/network/manager")
    self.queue_view = QueueView.new{
        library = self.library,
        start = function()
            NetworkMgr:runWhenOnline(function() self:_start_queue() end)
        end,
        stop = function() Queue.stop() end,
    }
    if not self.queue_view:show() then self.queue_view = nil end
    return self.queue_view
end

function Podcasts:_auto_refresh_menu()
    local library = self.library
    local function settings() return library:auto_refresh() end
    local function spin(title, info, value, limits, apply)
        local SpinWidget = require("ui/widget/spinwidget")
        UIManager:show(SpinWidget:new{
            title_text = title,
            info_text = info,
            value = value,
            value_min = limits[1],
            value_max = limits[2],
            ok_text = _("Set"),
            callback = function(widget) apply(widget.value) end,
        })
    end
    local limits = Library.AUTO_REFRESH_LIMITS
    return {
        {
            text = _("Refresh when Wi-Fi connects"),
            checked_func = function() return settings().enabled end,
            callback = function()
                library:set_auto_refresh{ enabled = not settings().enabled }
                library:save()
            end,
        },
        {
            text_func = function()
                return string.format(_("At most every %d hours"), settings().interval_hours)
            end,
            keep_menu_open = true,
            callback = function(touchmenu)
                spin(_("Refresh at most every"),
                    _("Hours between automatic refreshes, however often the Wi-Fi connects."),
                    settings().interval_hours, limits.interval_hours, function(value)
                        library:set_auto_refresh{ interval_hours = value }
                        library:save()
                        if touchmenu then touchmenu:updateItems() end
                    end)
            end,
        },
        {
            text_func = function()
                return string.format(_("New episodes per show: %d"), settings().per_show)
            end,
            keep_menu_open = true,
            callback = function(touchmenu)
                spin(_("New episodes per show"),
                    _("The most new episodes of one show that a refresh lists."),
                    settings().per_show, limits.per_show, function(value)
                        library:set_auto_refresh{ per_show = value }
                        library:save()
                        if touchmenu then touchmenu:updateItems() end
                    end)
            end,
        },
        {
            text_func = function()
                local last = settings().last_run
                if AutoRefresh.is_running() then return _("Refreshing in the background…") end
                if not last then return _("Refresh in the background now") end
                return string.format(_("Refresh in the background now (last %s)"),
                    os.date("%m-%d %H:%M", last))
            end,
            enabled_func = function()
                return not AutoRefresh.is_running() and #library:subscriptions() > 0
            end,
            callback = function()
                local NetworkMgr = require("ui/network/manager")
                NetworkMgr:runWhenOnline(function() self:_auto_refresh(true) end)
            end,
        },
    }
end

--- The new episodes auto-refresh listed, across every show, in the episode
-- list's own widget so the usual actions apply.
function Podcasts:_show_new_episodes()
    local list = self.library:new_episodes()
    if #list == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No new episodes.\n\nTurn on \"Auto-refresh on connect\" to have new " ..
                "episodes listed here when the Wi-Fi comes up."),
        })
        return
    end
    local library = self.library
    local episodes = Episodes.new{
        library = library,
        subscription = { title = _("New episodes") },
        get_player = function() return self:_get_player() end,
        started = function(episode) self.listening:started(episode) end,
        start_queue = function() return self:_start_queue() end,
        user_agent = USER_AGENT,
        inbox = true,
    }
    episodes.extra_items = {
        {
            text = _("Mark all as seen"),
            action = function()
                library:clear_new()
                library:save()
                episodes:_close_menu()
            end,
        },
    }
    episodes:_show_list({ channel = { title = _("New episodes") }, episodes = list })
    return episodes
end

--- Sets the speed every show without one of its own plays at.
function Podcasts:_default_speed_dialog(touchmenu)
    local SpinWidget = require("ui/widget/spinwidget")
    local library = self.library
    local widget = SpinWidget:new{
        title_text = _("Default playback speed"),
        info_text = _("Shows you set a speed for on now playing keep their own. " ..
            "Pitch is kept. Not every audio backend can change speed."),
        value = library:default_speed(),
        value_min = Speed.MIN,
        value_max = Speed.MAX,
        value_step = 0.1,
        value_hold_step = 0.5,
        precision = "%.2f",
        default_value = Speed.DEFAULT,
        ok_text = _("Set"),
        callback = function(spin)
            if library:set_default_speed(spin.value) then library:save() end
            if touchmenu then touchmenu:updateItems() end
        end,
    }
    UIManager:show(widget)
    return widget
end

--- The up next list (ui/upnext.lua).
function Podcasts:_show_up_next()
    local listening = self.listening
    local view = UpNextView.new{
        library = self.library,
        play = function(entry) listening:play_entry(entry) end,
    }
    if not view:show() then return nil end
    return view
end

function Podcasts:_show_now_playing()
    self:_get_player()
    return self.listening:show_now_playing()
end

function Podcasts:addToMainMenu(menu_items)
    menu_items.podcasts = {
        text = _("Podcasts"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Now playing"),
                enabled_func = function() return self.listening:is_active() end,
                callback = function() self:_show_now_playing() end,
            },
            {
                text_func = function()
                    local count = UpNext.count(self.library)
                    if count == 0 then return _("Up next") end
                    return string.format(_("Up next (%d)"), count)
                end,
                callback = function() self:_show_up_next() end,
            },
            {
                text = _("Podcasts"),
                callback = function() self:_subscriptions():show() end,
            },
            {
                text_func = function()
                    local count = self.library:new_count()
                    if count == 0 then return _("New episodes") end
                    return string.format(_("New episodes (%d)"), count)
                end,
                callback = function() self:_show_new_episodes() end,
            },
            {
                text_func = function()
                    local count = #Queue.entries(self.library)
                    if count == 0 then return _("Download queue") end
                    if Queue.is_running() then
                        return string.format(_("Download queue (%d, downloading)"), count)
                    end
                    return string.format(_("Download queue (%d)"), count)
                end,
                separator = true,
                callback = function() self:_show_queue() end,
            },
            {
                text = _("Search for a podcast"),
                callback = function() self:_subscriptions():search() end,
            },
            {
                text = _("Add a podcast"),
                callback = function() self:_subscriptions():add() end,
            },
            {
                text = _("Refresh all"),
                callback = function() self:_subscriptions():refresh_all() end,
            },
            {
                text = _("Import OPML"),
                callback = function() self:_subscriptions():import_opml() end,
            },
            {
                text = _("Export OPML"),
                separator = true,
                callback = function() self:_subscriptions():export_opml() end,
            },
            {
                -- A separate source: its shows are not subscriptions.
                text = _("Audiobookshelf"),
                separator = true,
                sub_item_table_func = function() return self:_abs_view():menu_items() end,
            },
            {
                text = _("Auto-refresh on connect"),
                sub_item_table_func = function() return self:_auto_refresh_menu() end,
            },
            {
                text = _("Auto-delete downloads"),
                sub_item_table_func = function() return self:_retention_menu() end,
            },
            {
                text_func = function()
                    return _("Default playback speed: ") .. Speed.label(self.library:default_speed())
                end,
                keep_menu_open = true,
                callback = function(touchmenu) self:_default_speed_dialog(touchmenu) end,
            },
            {
                text = _("Stop playback"),
                enabled_func = function() return self.listening:is_active() end,
                callback = function() self.listening:stop() end,
            },
            {
                text_func = function()
                    local _backend, name = Detect.select()
                    return _("Audio backend: ") .. tostring(name or _("none"))
                end,
                keep_menu_open = true,
                callback = function()
                    local _backend, name, rejections = Detect.select()
                    local lines = { _("Platform: ") .. Detect.platform() }
                    lines[#lines + 1] = _("Selected: ") .. tostring(name or _("none"))
                    for backend, reason in pairs(rejections) do
                        lines[#lines + 1] = backend .. ": " .. reason
                    end
                    UIManager:show(InfoMessage:new{ text = table.concat(lines, "\n") })
                end,
            },
        },
    }
end

--- This screen is closing: drop what this instance scheduled. Playback is
-- deliberately left alone -- a screen also closes on every switch between
-- the file manager and a book, and the episode outlives those (see
-- listening.lua).
function Podcasts:onCloseWidget()
    if self._on_connect then
        UIManager:unschedule(self._on_connect)
        self._on_connect = nil
    end
end

-- KOReader is exiting, restarting, or the device is powering off: keep the
-- place and stop now. None of these return true: other modules need the
-- same events.
function Podcasts:onExit() self.listening:shutdown() end
Podcasts.onRestart = Podcasts.onExit
Podcasts.onPowerOff = Podcasts.onExit
Podcasts.onReboot = Podcasts.onExit

return Podcasts

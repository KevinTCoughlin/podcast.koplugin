--[[--
podcast.koplugin -- podcasts for KOReader.

Menu wiring only; the work lives in ui/ and in the feed and library modules.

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

local Detect = require("koaudio.detect")
local Library = require("library")
local NowPlaying = require("ui/nowplaying")
local Player = require("koaudio.player")
local Retention = require("retention")
local Subscriptions = require("ui/subscriptions")

local USER_AGENT =
    "podcast.koplugin/0.1.0 (+https://github.com/KevinTCoughlin/podcast.koplugin)"

local Podcasts = WidgetContainer:extend{
    name = "podcasts",
    is_doc_only = false,
}

function Podcasts:init()
    self.library = Library.new{}
    -- Lazily constructed: building a Player probes every backend, and there is
    -- no reason to do that for a user who never opens the menu.
    self.player = nil
    self.playing_episode = nil
    self.ui.menu:registerToMainMenu(self)
end

function Podcasts:_get_player()
    if not self.player then
        self.player = Player.new{ volume = 60 }
    end
    return self.player
end

function Podcasts:_subscriptions()
    return Subscriptions.new{
        library = self.library,
        user_agent = USER_AGENT,
        get_player = function() return self:_get_player() end,
        -- Remembered so "Now playing" can reopen the right episode after the
        -- episode list has been closed.
        on_play = function(episode) self.playing_episode = episode end,
        sweep = function() return self:_sweep() end,
    }
end

--- Applies the retention settings (see retention.lua). Never touches the
-- episode the player has open. Returns the sweep's result; tells the user
-- when anything was deleted, unless `quiet`.
function Podcasts:_sweep(quiet)
    local playing, playing_path
    if self.player and self.player.state ~= "stopped" then
        playing = self.playing_episode
        playing_path = self.player.item and self.player.item.url
    end
    local result = Retention.sweep(self.library, { playing = playing, playing_path = playing_path })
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

function Podcasts:_show_now_playing()
    local player = self:_get_player()
    if player.state == "stopped" or not player.item then
        UIManager:show(InfoMessage:new{ text = _("Nothing is playing."), timeout = 3 })
        return
    end
    -- Reconstruct just enough of an episode for the widget: the guid is what
    -- the position is keyed by, and the player item carries the title.
    NowPlaying.new{
        player = player,
        library = self.library,
        episode = self.playing_episode or {
            guid = player.item.url,
            title = player.item.title or _("Episode"),
            url = player.item.url,
        },
    }:show()
end

function Podcasts:addToMainMenu(menu_items)
    menu_items.podcasts = {
        text = _("Podcasts"),
        sorting_hint = "tools",
        sub_item_table = {
            {
                text = _("Now playing"),
                enabled_func = function()
                    return self.player ~= nil and self.player.state ~= "stopped"
                end,
                callback = function() self:_show_now_playing() end,
            },
            {
                text = _("Podcasts"),
                separator = true,
                callback = function() self:_subscriptions():show() end,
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
                text = _("Auto-delete downloads"),
                sub_item_table_func = function() return self:_retention_menu() end,
            },
            {
                text = _("Stop playback"),
                enabled_func = function()
                    return self.player ~= nil and self.player.state ~= "stopped"
                end,
                callback = function()
                    if self.player then self.player:stop() end
                end,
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

--- Playback outlives the reader UI, so a closing document must not orphan the
-- backend process.
function Podcasts:onCloseWidget()
    if self.player then self.player:stop() end
end

return Podcasts

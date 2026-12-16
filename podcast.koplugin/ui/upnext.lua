--[[--
Up next: the episodes that play after the one playing, in order, and
playing, reordering or removing any of them.

A plain list that repaints only when something on it is done: nothing in it
changes in the background except the first entry leaving when it starts, and
the list is rebuilt from the library on every action, so a row tapped after
that still acts on the episode it names.
]]

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local Screen = require("device").screen
local _ = require("gettext")

local DateTime = require("feed.datetime")
local UpNext = require("upnext")

local UpNextView = {}
UpNextView.__index = UpNextView

--- `opts.library`; `opts.play(entry)` plays an entry now (listening.lua).
function UpNextView.new(opts)
    return setmetatable({
        library = opts.library,
        play = opts.play,
    }, UpNextView)
end

--- The row's right-hand text and its longer description.
function UpNextView:_describe(entry)
    local parts = {}
    if entry.published then parts[#parts + 1] = os.date("!%Y-%m-%d", entry.published) end
    local duration = DateTime.format_duration(entry.duration)
    if duration then parts[#parts + 1] = duration end
    local position = self.library:position(entry)
    if position > 0 then parts[#parts + 1] = _("at ") .. (DateTime.format_duration(position) or "0:00") end
    local downloaded = self.library:is_downloaded(entry)
    parts[#parts + 1] = downloaded and _("downloaded") or _("streams")
    return duration or "", table.concat(parts, "  \194\183  ")
end

function UpNextView:_items()
    local entries = UpNext.entries(self.library)
    local items = {}
    if #entries > 1 then
        items[#items + 1] = { text = _("Clear up next"), action = function() self:_confirm_clear() end }
    end
    for index, entry in ipairs(entries) do
        local mandatory, description = self:_describe(entry)
        items[#items + 1] = {
            text = string.format("%d. %s", index, entry.title),
            mandatory = mandatory,
            help_text = description,
            entry = entry,
        }
    end
    return items
end

function UpNextView:_title()
    return string.format(_("Up next (%d)"), UpNext.count(self.library))
end

function UpNextView:show()
    if UpNext.count(self.library) == 0 then
        UIManager:show(InfoMessage:new{
            text = _("Nothing is up next.\n\nOn an episode, \"Play next\" or \"Add to up next\" puts it " ..
                "here, and it starts by itself when the episode playing ends."),
        })
        return nil
    end
    self:close()
    self.menu = Menu:new{
        title = self:_title(),
        item_table = self:_items(),
        is_borderless = true,
        is_popout = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        onMenuSelect = function(_menu, item)
            if item.action then
                item.action()
            elseif item.entry then
                self:_show_actions(item.entry)
            end
            return true
        end,
        close_callback = function() self.menu = nil end,
    }
    UIManager:show(self.menu)
    return self
end

--- Rebuilds the list in place, keeping the page; closes it once empty.
function UpNextView:refresh()
    if not self.menu then return end
    if UpNext.count(self.library) == 0 then
        self:close()
        return
    end
    self.menu:switchItemTable(self:_title(), self:_items(), -1)
end

function UpNextView:close()
    if self.menu then
        UIManager:close(self.menu)
        self.menu = nil
    end
end

function UpNextView:_confirm_clear()
    local box = ConfirmBox:new{
        text = string.format(_("Take all %d episodes out of up next?"), UpNext.count(self.library)),
        ok_text = _("Clear"),
        ok_callback = function()
            UpNext.clear(self.library)
            self.library:save()
            self:close()
        end,
    }
    UIManager:show(box)
    return box
end

--- The actions on one entry, found again by its feed and guid when tapped:
-- the list may have moved under it.
function UpNextView:_show_actions(entry)
    local library = self.library
    local dialog
    local function act(body)
        return function()
            UIManager:close(dialog)
            local index = UpNext.find(library, entry)
            if not index then return self:refresh() end
            body(index)
            library:save()
            self:refresh()
        end
    end
    local index = UpNext.find(library, entry) or 1
    local count = UpNext.count(library)
    local buttons = {
        {
            { text = _("Play now"), callback = function()
                UIManager:close(dialog)
                self:close()
                if self.play then self.play(entry) end
            end },
        },
        {
            { text = _("Move to top"), enabled = index > 1, callback = act(function(at)
                UpNext.move(library, at, 1)
            end) },
            { text = _("Move up"), enabled = index > 1, callback = act(function(at)
                UpNext.move(library, at, at - 1)
            end) },
            { text = _("Move down"), enabled = index < count, callback = act(function(at)
                UpNext.move(library, at, at + 1)
            end) },
        },
        {
            { text = _("Remove from up next"), callback = act(function(at)
                UpNext.remove(library, at)
            end) },
        },
    }
    local _mandatory, description = self:_describe(entry)
    dialog = ButtonDialog:new{
        title = entry.title .. "\n" .. description,
        title_align = "center",
        buttons = buttons,
    }
    UIManager:show(dialog)
    return dialog
end

return UpNextView

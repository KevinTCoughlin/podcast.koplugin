--[[--
The download queue: what is waiting, what is downloading and how far it has
got, and reordering or cancelling any of it.

The list repaints itself while a download runs, but only every few seconds and
only when what it says has changed, which on e-ink is a whole-percent step.
Nothing repaints when the list is closed.
]]

local ButtonDialog = require("ui/widget/buttondialog")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local Screen = require("device").screen
local _ = require("gettext")

local DateTime = require("feed.datetime")
local Queue = require("queue")

local QueueView = {}
QueueView.__index = QueueView

--- Seconds between repaints while a download runs.
QueueView.REFRESH_INTERVAL = 5

--- `opts.library`; `opts.start()` starts a run (asking for the network if
-- need be); `opts.stop()` stops one.
function QueueView.new(opts)
    return setmetatable({
        library = opts.library,
        start = opts.start,
        stop = opts.stop,
    }, QueueView)
end

local function megabytes(bytes)
    return string.format("%.1f MB", (bytes or 0) / 1048576)
end

--- The short status on the right of a row, and the longer description.
function QueueView:_status(entry)
    local progress = Queue.progress()
    if progress and progress.feed_url == entry.feed_url and progress.guid == entry.guid then
        local total = progress.total
        -- The advertised size is only a guide: past it, show bytes alone.
        if total and total > 0 and progress.bytes <= total then
            return string.format("%d%%", math.floor(progress.bytes / total * 100)),
                string.format(_("Downloading: %s of about %s"), megabytes(progress.bytes), megabytes(total))
        end
        return megabytes(progress.bytes), string.format(_("Downloading: %s so far"), megabytes(progress.bytes))
    end
    if entry.failed then
        return _("failed"), string.format(_("Failed %d times: %s. Retry to try again."),
            entry.attempts, entry.last_error or "?")
    end
    if entry.attempts > 0 then
        return _("retry"), string.format(_("Attempt %d of %d failed: %s. Tried again on the next connection."),
            entry.attempts, Queue.MAX_ATTEMPTS, entry.last_error or "?")
    end
    local parts = { _("Waiting for a connection") }
    if entry.published then parts[#parts + 1] = os.date("!%Y-%m-%d", entry.published) end
    local duration = DateTime.format_duration(entry.duration)
    if duration then parts[#parts + 1] = duration end
    if entry.size then parts[#parts + 1] = megabytes(entry.size) end
    return _("waiting"), table.concat(parts, "  \194\183  ")
end

function QueueView:_items()
    local items = {}
    if Queue.is_running() then
        items[#items + 1] = { text = _("Stop downloading"), action = function()
            if self.stop then self.stop() end
            self:refresh(true)
        end }
    elseif Queue.pending(self.library) > 0 then
        items[#items + 1] = { text = _("Download now"), action = function()
            if self.start then self.start() end
            self:refresh(true)
        end }
    end
    for index, entry in ipairs(Queue.entries(self.library)) do
        local status, description = self:_status(entry)
        items[#items + 1] = {
            text = entry.title,
            mandatory = status,
            help_text = description,
            index = index,
            entry = entry,
        }
    end
    return items
end

--- A text that changes exactly when the list would look different.
local function fingerprint(items)
    local parts = {}
    for index, item in ipairs(items) do parts[index] = item.text .. "\0" .. (item.mandatory or "") end
    return table.concat(parts, "\1")
end

function QueueView:_title()
    local count = #Queue.entries(self.library)
    return string.format(_("Download queue (%d)"), count)
end

function QueueView:show()
    if #Queue.entries(self.library) == 0 then
        UIManager:show(InfoMessage:new{
            text = _("The download queue is empty.\n\nOn an episode, \"Download on next connect\" " ..
                "adds it here, and it downloads the next time the Wi-Fi is on."),
        })
        return nil
    end
    self:close()
    local items = self:_items()
    self.fingerprint = fingerprint(items)
    self.menu = Menu:new{
        title = self:_title(),
        item_table = items,
        is_borderless = true,
        is_popout = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        onMenuSelect = function(_menu, item)
            if item.action then
                item.action()
            elseif item.entry then
                self:_show_actions(item.index, item.entry)
            end
            return true
        end,
        close_callback = function() self:_stop_refreshing() self.menu = nil end,
    }
    UIManager:show(self.menu)
    self:_schedule_refresh()
    return self
end

--- Rebuilds the list when what it shows has changed (or always, with
-- `force`), keeping the page.
function QueueView:refresh(force)
    if not self.menu then return end
    if #Queue.entries(self.library) == 0 and not Queue.is_running() then
        self:close()
        return
    end
    local items = self:_items()
    local current = fingerprint(items)
    if not force and current == self.fingerprint then return end
    self.fingerprint = current
    self.menu:switchItemTable(self:_title(), items, -1)
end

function QueueView:_schedule_refresh()
    self:_stop_refreshing()
    self._tick = function()
        if not self.menu then return end
        self:refresh()
        UIManager:scheduleIn(QueueView.REFRESH_INTERVAL, self._tick)
    end
    UIManager:scheduleIn(QueueView.REFRESH_INTERVAL, self._tick)
end

function QueueView:_stop_refreshing()
    if self._tick then
        UIManager:unschedule(self._tick)
        self._tick = nil
    end
end

function QueueView:close()
    self:_stop_refreshing()
    if self.menu then
        UIManager:close(self.menu)
        self.menu = nil
    end
end

function QueueView:_show_actions(index, entry)
    local library = self.library
    local count = #Queue.entries(library)
    local dialog
    local function act(body)
        return function()
            UIManager:close(dialog)
            body()
            library:save()
            self:refresh(true)
        end
    end
    local buttons = {
        {
            { text = _("Move to top"), enabled = index > 1, callback = act(function()
                Queue.move(library, index, 1)
            end) },
            { text = _("Move up"), enabled = index > 1, callback = act(function()
                Queue.move(library, index, index - 1)
            end) },
            { text = _("Move down"), enabled = index < count, callback = act(function()
                Queue.move(library, index, index + 1)
            end) },
        },
    }
    if entry.attempts > 0 then
        table.insert(buttons, {
            { text = _("Retry"), callback = act(function() Queue.retry(library, index) end) },
        })
    end
    table.insert(buttons, {
        { text = _("Cancel download"), callback = act(function() Queue.cancel(library, index) end) },
    })
    local _status, description = self:_status(entry)
    dialog = ButtonDialog:new{
        title = entry.title .. "\n" .. description,
        title_align = "center",
        buttons = buttons,
    }
    UIManager:show(dialog)
    return dialog
end

return QueueView

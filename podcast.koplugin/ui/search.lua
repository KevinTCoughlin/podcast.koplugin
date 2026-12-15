--[[--
Searching for a podcast by name, and subscribing from the results.

The search runs in a dismissable subprocess, like adding a feed: the user
asked and is waiting, and a tap cancels it. Results are a plain list of rows
-- title, then author, genre and episode count -- with no artwork, since
loading a picture per row costs memory and e-ink repaints for nothing a
reader needs to choose a show. Tapping a row subscribes through the same path
as pasting a feed URL (Subscriptions:_subscribe), which fetches the feed and
checks it has audio before anything is saved.

The directory is Apple's iTunes Search API; see net/directory.lua for why,
and for what its terms and rate limit ask.
]]

local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Menu = require("ui/widget/menu")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local Screen = require("device").screen
local _ = require("gettext")

local Directory = require("net.directory")
local Fetch = require("net.fetch")
local Opml = require("feed.opml")

local Search = {}
Search.__index = Search

--- `opts.library`; `opts.subscribe(url)` subscribes to a feed URL the normal
-- way; `opts.user_agent`.
function Search.new(opts)
    return setmetatable({
        library = opts.library,
        subscribe = opts.subscribe,
        user_agent = opts.user_agent,
        fetch_kind = Fetch.new(nil, { user_agent = opts.user_agent }).kind,
    }, Search)
end

local function show(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout })
end

--- Asks for a show's name, then searches for it.
function Search:ask()
    local dialog
    dialog = InputDialog:new{
        title = _("Search for a podcast"),
        input_hint = _("Show name"),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            {
                text = _("Search"),
                is_enter_default = true,
                callback = function()
                    local text = dialog:getInputText()
                    UIManager:close(dialog)
                    self:run(text)
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
    self.dialog = dialog
    return dialog
end

--- What to tell the user when a search did not produce a list.
function Search.message(term, kind, err)
    if kind == "empty" then
        return _("Type part of a show's name to search for.")
    elseif kind == "rate_limited" then
        return _("The podcast directory is busy: Apple allows about 20 searches a minute.\n\n" ..
            "Try again in a minute.")
    elseif kind == "garbled" then
        return _("The podcast directory sent back something that could not be read.\n\n" ..
            "Try again later, or add the show by its feed URL.")
    elseif kind == "none" then
        return string.format(_("No podcasts found for “%s”."), term)
    end
    return _("Could not reach the podcast directory.\n\n") .. tostring(err or "")
end

--- Searches for `text` in a subprocess, asking for the network if need be,
-- and shows the results or what went wrong.
function Search:run(text)
    local term = Directory.term(text)
    if not term then
        show(Search.message(nil, "empty"), 3)
        return
    end
    local fetch_kind, user_agent = self.fetch_kind, self.user_agent
    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(function()
            local completed, result = Trapper:dismissableRunInSubprocess(function()
                local ChildDirectory = require("net.directory")
                local ChildFetch = require("net.fetch")
                local results, err, kind = ChildDirectory.search(
                    ChildFetch.new(fetch_kind, { user_agent = user_agent }), term)
                return { results = results, error = err, kind = kind }
            end, _("Searching…\n\nTap to cancel."))
            if not completed then return end
            self:show_results(term, result)
        end)
    end)
end

--- Shows a search's outcome: `result` is { results } or { error, kind }.
-- Returns the menu, when there is one.
function Search:show_results(term, result)
    if type(result) ~= "table" then
        show(Search.message(term, "network", "no answer"))
        return nil
    end
    if not result.results then
        show(Search.message(term, result.kind, result.error))
        return nil
    end
    if #result.results == 0 then
        show(Search.message(term, "none"), 4)
        return nil
    end
    self:close()
    self.menu = Menu:new{
        title = string.format(_("Podcasts: %s"), term),
        item_table = self:_items(result.results),
        is_borderless = true,
        is_popout = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        onMenuSelect = function(_menu, item)
            self:_choose(item.result)
            return true
        end,
        close_callback = function() self.menu = nil end,
    }
    UIManager:show(self.menu)
    return self.menu
end

--- Whether a feed with this URL is already subscribed, http and https alike.
function Search:_subscribed(url)
    local key = Opml.feed_key(url)
    for _index, subscription in ipairs(self.library:subscriptions()) do
        if Opml.feed_key(subscription.url) == key then return true end
    end
    return false
end

function Search:_items(results)
    local items = {}
    for _index, found in ipairs(results) do
        local parts = {}
        if self:_subscribed(found.url) then parts[#parts + 1] = _("subscribed") end
        if found.author then parts[#parts + 1] = found.author end
        if found.genre then parts[#parts + 1] = found.genre end
        if found.episodes and found.episodes > 0 then
            parts[#parts + 1] = string.format(_("%d episodes"), found.episodes)
        end
        items[#items + 1] = {
            text = found.title,
            help_text = table.concat(parts, "  \194\183  "),
            result = found,
        }
    end
    return items
end

--- Confirms, then subscribes through the normal path.
function Search:_choose(found)
    if self:_subscribed(found.url) then
        show(_("Already subscribed to ") .. found.title, 3)
        return nil
    end
    local box = ConfirmBox:new{
        text = string.format(_("Subscribe to %s?"), found.title) ..
            (found.author and ("\n" .. found.author) or "") .. "\n\n" .. found.url,
        ok_text = _("Subscribe"),
        ok_callback = function()
            self:close()
            if self.subscribe then self.subscribe(found.url) end
        end,
    }
    UIManager:show(box)
    return box
end

function Search:close()
    if self.menu then
        UIManager:close(self.menu)
        self.menu = nil
    end
end

return Search

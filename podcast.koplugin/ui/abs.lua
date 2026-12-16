--[[--
Audiobookshelf in the menu: connecting, and browsing its podcast and
audiobook libraries.

Kept apart from the RSS side on purpose. Tools → Podcasts → Audiobookshelf
has its own entries; its lists are titled "Audiobookshelf · …"; and nothing
from the server joins the podcast list, refresh, auto-refresh or retention.
Its episodes open in the usual episode list (ui/episodes.lua), so Play,
Download, the download queue and now playing are the same.

Connecting asks for the server address, then a username and password. The
password goes to the server once, from a subprocess, and is not kept: what
is kept is the token the server returns (abs/account.lua). A plain http://
address is refused unless it is on the local network, and warned about when
it is.

Every request runs in a dismissable subprocess, as a feed does, and hands
back the account if a token was refreshed on the way.

A book library opens on a choice of three lists, all from one read of the
library: by title, by author and by series (in series order). A book opens
in the same episode list as a podcast episode, as its one row, so Play,
Download, the queue, now playing, the speed and the sleep timer are the
same; its show notes are the book's detail: author, narrator, series,
length and its chapters. A book of several files plays and downloads as one
(multitrack.lua, queue.lua).

Listening progress (abs/sync.lua, abs/progress.lua): opening a show reads the
server's places for its episodes along with the episodes, and Play checks the
one episode again first, so a place left on another device is picked up
(a book list reads the places of every book, so the list shows them);
the newer place wins. The submenu sends what is waiting by hand, and says
how much is.
]]

local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local Screen = require("device").screen
local _ = require("gettext")

local Account = require("abs.account")
local Books = require("abs.books")
local Client = require("abs.client")
local DateTime = require("feed.datetime")
local Progress = require("abs.progress")
local Episodes = require("ui/episodes")

local AbsView = {}
AbsView.__index = AbsView

--- How many episodes of a show the list holds, as for a feed.
AbsView.EPISODE_LIMIT = 300

function AbsView.new(opts)
    return setmetatable({
        library = opts.library,
        source = opts.source,
        -- abs/sync.lua: the progress queue. Optional (specs).
        sync = opts.sync,
        get_player = opts.get_player,
        started = opts.started,
        start_queue = opts.start_queue,
        user_agent = opts.user_agent,
        -- How requests run: Trapper's dismissable subprocess, or (specs) inline.
        run = opts.run,
    }, AbsView)
end

--- An error can quote the address that failed: shown without its token.
local function show_error(message)
    UIManager:show(InfoMessage:new{ text = require("feed.url").redact_text(tostring(message)), timeout = 6 })
end

AbsView.TITLE = _("Audiobookshelf")

--- Runs `task(client)` away from the UI and hands its result to `done`,
-- adopting the account first when the task refreshed or lost the tokens.
-- `task` runs in a forked child: it gets a client of its own, on a copy of
-- the account, and returns plain data.
function AbsView:_call(message, task, done)
    local source = self.source
    local http_kind = source.http
    local user_agent = self.user_agent
    local function work()
        local ChildClient = require("abs.client")
        local client = ChildClient.new{ account = source.account:copy(), http = http_kind, user_agent = user_agent }
        local ok, value, err, kind = pcall(task, client)
        if not ok then value, err, kind = nil, tostring(value), "server" end
        return { value = value, err = err, kind = kind, account = client.changed and client.account.data or nil }
    end
    local function finish(result)
        if type(result) ~= "table" then
            show_error(_("Audiobookshelf: no answer."))
            return
        end
        if result.account then source:adopt(result.account) end
        if result.value == nil then
            show_error(_("Audiobookshelf: ") .. tostring(result.err or "?"))
            return
        end
        done(result.value)
    end
    if self.run then
        finish(self.run(work))
        return
    end
    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(function()
            local completed, result = Trapper:dismissableRunInSubprocess(work, message)
            if not completed then return end
            finish(result)
        end)
    end)
end

-- Connecting ---------------------------------------------------------------------------

--- Asks for the server address, then signs in.
function AbsView:connect()
    local dialog
    dialog = InputDialog:new{
        title = _("Audiobookshelf server"),
        input = self.source.account:server() or "",
        input_hint = "https://abs.example.com",
        description = _("The address you open Audiobookshelf at in a browser."),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            {
                text = _("Next"),
                is_enter_default = true,
                callback = function()
                    local text = dialog:getInputText()
                    UIManager:close(dialog)
                    self:_server_chosen(text)
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
    self.server_dialog = dialog
    return dialog
end

function AbsView:_server_chosen(text)
    local url, why, insecure = Account.normalize_server(text)
    if not url then
        if why == "insecure" then
            show_error(_("Plain http:// is only allowed for a server on your own network.\n\n" ..
                "Use the server's https:// address: over the internet, http would send your " ..
                "password and sign-in in the clear."))
        elseif why ~= "empty" then
            show_error(_("That is not a server address."))
        end
        return nil
    end
    if insecure then
        local box = ConfirmBox:new{
            text = _("This server uses plain HTTP.\n\nYour password and sign-in cross the network " ..
                "unencrypted. That is reasonable on your own Wi-Fi, but not on a network you " ..
                "share. Use https:// if the server has it.\n\nContinue?"),
            ok_text = _("Continue"),
            ok_callback = function() self:_ask_credentials(url, true) end,
        }
        UIManager:show(box)
        self.warning = box
        return box
    end
    return self:_ask_credentials(url, false)
end

--- Asks for a username and a password and signs in with them. The password
-- lives in the dialog and the sign-in subprocess, and nowhere else.
function AbsView:_ask_credentials(url, insecure)
    local same_server = self.source.account:server() == url
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Sign in to Audiobookshelf"),
        fields = {
            { text = same_server and self.source.account:username() or "", hint = _("Username") },
            { text = "", hint = _("Password"), text_type = "password" },
        },
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            {
                text = _("Sign in"),
                is_enter_default = true,
                callback = function()
                    local fields = dialog:getFields()
                    UIManager:close(dialog)
                    self:sign_in(url, insecure, fields[1], fields[2])
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
    self.credentials_dialog = dialog
    return dialog
end

--- Signs in to `url`; on success, saves the tokens and opens the libraries.
function AbsView:sign_in(url, insecure, username, password)
    username = (username or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if username == "" or (password or "") == "" then
        show_error(_("A username and a password are needed."))
        return
    end
    -- The child signs in on its own copy of the account; the parent keeps the
    -- result only if it worked.
    self:_call(_("Signing in…\n\nTap to cancel."), function(client)
        client.account:set_server(url, insecure)
        local tokens, err, kind = client:login(username, password)
        if not tokens then return nil, err, kind end
        client.changed = true
        return client.account:username() or username
    end, function(name)
        UIManager:show(InfoMessage:new{
            text = string.format(_("Signed in to %s as %s."), self.source:host() or url, name),
            timeout = 3,
        })
        self:browse()
    end)
end

--- Signs out: ends the session on the server where it can, and forgets the
-- tokens here either way.
function AbsView:sign_out()
    if NetworkMgr:isConnected() then
        local client = self.source:client()
        pcall(client.logout, client)
    end
    self.source.account:sign_out()
    self.source.account:save()
    UIManager:show(InfoMessage:new{ text = _("Signed out of Audiobookshelf."), timeout = 3 })
end

-- Browsing -------------------------------------------------------------------------------

function AbsView:_close_menu()
    if self.menu then
        UIManager:close(self.menu)
        self.menu = nil
    end
end

function AbsView:_menu(title, items, on_select)
    self:_close_menu()
    self.menu = Menu:new{
        title = title,
        item_table = items,
        is_borderless = true,
        is_popout = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        onMenuSelect = function(_menu, item)
            on_select(item)
            return true
        end,
        close_callback = function() self.menu = nil end,
    }
    UIManager:show(self.menu)
    return self.menu
end

--- The server's libraries; straight to the shows or books when there is
-- only one library.
function AbsView:browse()
    if not self.source:signed_in() then return self:connect() end
    self:_call(_("Loading Audiobookshelf libraries…\n\nTap to cancel."), function(client)
        local ChildProgress = require("abs.progress")
        local libraries, err, kind = client:libraries()
        if not libraries then return nil, err, kind end
        if #libraries.podcasts == 1 and #libraries.books == 0 then
            local shows, shows_err, shows_kind = client:shows(libraries.podcasts[1].id)
            if not shows then return nil, shows_err, shows_kind end
            libraries.shows = shows
        elseif #libraries.books == 1 and #libraries.podcasts == 0 then
            local books, books_err, books_kind = client:books(libraries.books[1].id)
            if not books then return nil, books_err, books_kind end
            libraries.books_list = books
            libraries.progress = ChildProgress.fetch_books(client)
        end
        return libraries
    end, function(libraries)
        self:_show_libraries(libraries)
    end)
end

function AbsView:_show_libraries(libraries)
    local books = libraries.books or {}
    if #libraries.podcasts == 0 and #books == 0 then
        show_error(_("This server has no podcast or audiobook libraries you can see."))
        return
    end
    if libraries.shows then return self:_show_shows(libraries.podcasts[1], libraries.shows) end
    if libraries.books_list then
        return self:_book_lists(books[1], libraries.books_list, libraries.progress)
    end
    local items = {}
    for _index, library in ipairs(libraries.podcasts) do
        items[#items + 1] = { text = library.name, mandatory = _("Podcasts"), library = library }
    end
    for _index, library in ipairs(books) do
        items[#items + 1] = { text = library.name, mandatory = _("Books"), library = library }
    end
    return self:_menu(AbsView.TITLE .. " \194\183 " .. (self.source:host() or ""), items, function(item)
        if item.library.kind == "book" then
            self:open_book_library(item.library)
        else
            self:open_library(item.library)
        end
    end)
end

function AbsView:open_library(library)
    self:_call(_("Loading shows…\n\nTap to cancel."), function(client)
        return client:shows(library.id)
    end, function(shows)
        self:_show_shows(library, shows)
    end)
end

local function describe_show(show)
    local parts = {}
    if show.author then parts[#parts + 1] = show.author end
    if show.episodes then parts[#parts + 1] = string.format(_("%d episodes"), show.episodes) end
    return table.concat(parts, "  \194\183  ")
end

function AbsView:_show_shows(library, shows)
    if #shows == 0 then
        show_error(_("No shows in this library yet."))
        return
    end
    local items = {}
    for _index, show in ipairs(shows) do
        items[#items + 1] = { text = show.title, help_text = describe_show(show), show = show }
    end
    return self:_menu(AbsView.TITLE .. " \194\183 " .. library.name, items, function(item)
        self:open_show(item.show)
    end)
end

--- Loads a show's episodes and opens them in the usual episode list.
function AbsView:open_show(show)
    local limit = AbsView.EPISODE_LIMIT
    self:_call(_("Loading episodes…\n\nTap to cancel."), function(client)
        local ChildProgress = require("abs.progress")
        local full, err, kind = client:show(show.id)
        if not full then return nil, err, kind end
        -- Only what crosses back to the parent: a long back catalogue is cut.
        while #full.episodes > limit do full.episodes[#full.episodes] = nil end
        -- The places on the server; the list opens without them if they
        -- cannot be read.
        full.progress = ChildProgress.fetch_show(client, full.id)
        return full
    end, function(full)
        if self.sync and full.progress then self.sync:apply_pulled(full.episodes, full.progress) end
        self:show_episodes(full)
    end)
end

function AbsView:show_episodes(show)
    if #show.episodes == 0 then
        show_error(_("No episodes of this show are on the server yet."))
        return nil
    end
    local title = AbsView.TITLE .. " \194\183 " .. show.title
    local episodes = Episodes.new{
        library = self.library,
        subscription = { title = title, url = Client.feed_url(show.id) },
        get_player = self.get_player,
        started = self.started,
        start_queue = self.start_queue,
        user_agent = self.user_agent,
        source = self.source,
        before_play = self.sync and function(episode, go) self:check_place(episode, go) end,
    }
    self.feed = { channel = { title = title }, episodes = show.episodes }
    episodes:_show_list(self.feed)
    self.episodes = episodes
    return episodes
end

-- Books ------------------------------------------------------------------------------------

--- Loads a book library's books, and the places in them.
function AbsView:open_book_library(library)
    self:_call(_("Loading books…\n\nTap to cancel."), function(client)
        local ChildProgress = require("abs.progress")
        local books, err, kind = client:books(library.id)
        if not books then return nil, err, kind end
        -- The list opens without the places if they cannot be read.
        return { books = books, progress = ChildProgress.fetch_books(client) }
    end, function(result)
        self:_book_lists(library, result.books, result.progress)
    end)
end

--- A book from the list as just enough of an episode for its state.
local function book_episode(book)
    return { feed_url = Client.feed_url(book.id), guid = book.id, duration = book.duration }
end

--- "Author · 11:02:15 · at 3:10:00" for a row.
function AbsView:_describe_book(book, with_author)
    local parts = {}
    if with_author and book.author then parts[#parts + 1] = book.author end
    local duration = DateTime.format_duration(book.duration)
    if duration then parts[#parts + 1] = duration end
    local episode = book_episode(book)
    if self.library:is_played(episode) then
        parts[#parts + 1] = _("finished")
    else
        local position = self.library:position(episode)
        if position > 0 then parts[#parts + 1] = _("at ") .. (DateTime.format_duration(position) or "0:00") end
    end
    if self.library:is_downloaded(episode) then parts[#parts + 1] = _("downloaded") end
    return table.concat(parts, "  \194\183  ")
end

--- The three ways into a book library: by title, author and series.
function AbsView:_book_lists(library, books, progress)
    if #books == 0 then
        show_error(_("No books in this library yet."))
        return
    end
    if self.sync and type(progress) == "table" then
        local episodes = {}
        for index, book in ipairs(books) do episodes[index] = book_episode(book) end
        self.sync:apply_pulled(episodes, progress)
    end
    local authors = Books.by_author(books)
    local series = Books.by_series(books)
    local title = AbsView.TITLE .. " \194\183 " .. library.name
    local items = { { text = _("By title"), mandatory = tostring(#books), view = "title" } }
    if #authors > 0 then
        items[#items + 1] = { text = _("By author"), mandatory = tostring(#authors), view = "author" }
    end
    if #series > 0 then
        items[#items + 1] = { text = _("By series"), mandatory = tostring(#series), view = "series" }
    end
    self.books_view = { library = library, books = books, authors = authors, series = series }
    return self:_menu(title, items, function(item)
        if item.view == "title" then
            self:_show_books(title, books, { with_author = true })
        elseif item.view == "author" then
            self:_show_groups(title .. " \194\183 " .. _("Authors"), authors, function(group)
                self:_show_books(group.name, group.books)
            end)
        else
            self:_show_groups(title .. " \194\183 " .. _("Series"), series, function(group)
                local sorted, sequence_of = Books.series_order(group.books, group.name)
                self:_show_books(group.name, sorted, { with_author = true, sequence_of = sequence_of })
            end)
        end
    end)
end

function AbsView:_show_groups(title, groups, on_group)
    local items = {}
    for _index, group in ipairs(groups) do
        items[#items + 1] = { text = group.name, mandatory = tostring(#group.books), group = group }
    end
    return self:_menu(title, items, function(item) on_group(item.group) end)
end

--- A list of books. `opts`: with_author, sequence_of(book) (a series' "#2").
function AbsView:_show_books(title, books, opts)
    opts = opts or {}
    local items = {}
    for _index, book in ipairs(books) do
        local text = book.title
        if opts.sequence_of then
            local _number, sequence = opts.sequence_of(book)
            if sequence then text = "#" .. sequence .. "  " .. text end
        end
        items[#items + 1] = { text = text, help_text = self:_describe_book(book, opts.with_author), book = book }
    end
    return self:_menu(AbsView.TITLE .. " \194\183 " .. title, items, function(item)
        self:open_book(item.book)
    end)
end

--- Loads a book, with the server's place in it, and opens it.
function AbsView:open_book(book)
    self:_call(_("Loading the book…\n\nTap to cancel."), function(client)
        local ChildProgress = require("abs.progress")
        local full, err, kind = client:book(book.id)
        if not full then return nil, err, kind end
        full.progress = ChildProgress.fetch(client, full.guid, full.guid) or nil
        return full
    end, function(full)
        local progress = full.progress
        full.progress = nil
        if self.sync and progress then self.sync:apply_pulled({ full }, { [full.guid] = progress }) end
        self:show_book(full)
    end)
end

--- A book in the episode list, as its one row.
function AbsView:show_book(book)
    local title = AbsView.TITLE .. " \194\183 " .. book.title
    local episodes = Episodes.new{
        library = self.library,
        subscription = { title = title, url = book.feed_url },
        get_player = self.get_player,
        started = self.started,
        start_queue = self.start_queue,
        user_agent = self.user_agent,
        source = self.source,
        before_play = self.sync and function(episode, go) self:check_place(episode, go) end,
    }
    self.feed = { channel = { title = title }, episodes = { book } }
    episodes:_show_list(self.feed)
    self.episodes = episodes
    return episodes
end

--- Before Play: the server's place for `episode`, taken if newer, then
-- `go()`. Offline, signed out, cancelled or failed, it goes straight on with
-- the place here.
function AbsView:check_place(episode, go)
    local item_id, episode_id = Progress.ids(episode)
    if not item_id or not self.source:signed_in() or not NetworkMgr:isConnected() then return go() end
    local source, sync = self.source, self.sync
    local http_kind, user_agent = source.http, self.user_agent
    local function work()
        local ChildClient = require("abs.client")
        local ChildProgress = require("abs.progress")
        local client = ChildClient.new{ account = source.account:copy(), http = http_kind, user_agent = user_agent }
        local server = ChildProgress.fetch(client, item_id, episode_id)
        return { server = server or nil, account = client.changed and client.account.data or nil }
    end
    local function finish(result)
        if type(result) == "table" then
            if type(result.account) == "table" then source:adopt(result.account) end
            if result.server then sync:apply_pulled({ episode }, { [episode_id] = result.server }) end
        end
        go()
    end
    if self.run then return finish(self.run(work)) end
    Trapper:wrap(function()
        local completed, result = Trapper:dismissableRunInSubprocess(work,
            _("Checking your place on Audiobookshelf…\n\nTap to skip."))
        finish(completed and result or nil)
    end)
end

--- "Send listening progress now", with how many places wait.
function AbsView:_sync_item()
    local sync = self.sync
    return {
        text_func = function()
            local count = sync:pending_count()
            if count == 0 then return _("Listening progress: up to date") end
            return string.format(_("Send listening progress now (%d waiting)"), count)
        end,
        enabled_func = function() return self.source:signed_in() and sync:pending_count() > 0 end,
        keep_menu_open = true,
        callback = function(touchmenu)
            NetworkMgr:runWhenOnline(function()
                sync:flush("manual", function(summary)
                    local text
                    if not summary then
                        text = _("Nothing was sent: offline or signed out.")
                    elseif summary.error then
                        text = _("Audiobookshelf: ") .. summary.error
                    elseif summary.kept > 0 then
                        text = string.format(_("Sent %d; %d still waiting for the server."),
                            summary.sent + summary.adopted, summary.kept)
                    else
                        text = _("Listening progress is up to date on the server.")
                    end
                    UIManager:show(InfoMessage:new{ text = text, timeout = 4 })
                    if touchmenu and touchmenu.updateItems then touchmenu:updateItems() end
                end)
            end)
        end,
    }
end

--- The Audiobookshelf submenu of Tools → Podcasts.
function AbsView:menu_items()
    local source = self.source
    local items = {
        {
            text_func = function()
                if source:signed_in() then
                    return string.format(_("Browse %s"), source:host() or "")
                end
                return _("Connect to a server")
            end,
            callback = function()
                if source:signed_in() then self:browse() else self:connect() end
            end,
        },
        {
            text_func = function()
                if source:signed_in() then
                    return string.format(_("Signed in as %s"), source.account:username() or "?")
                end
                return _("Not signed in")
            end,
            enabled_func = function() return false end,
            separator = true,
        },
        {
            text = _("Change server or sign in again"),
            enabled_func = function() return source:signed_in() end,
            callback = function() self:connect() end,
        },
        {
            text = _("Sign out"),
            enabled_func = function() return source:signed_in() end,
            callback = function()
                UIManager:show(ConfirmBox:new{
                    text = _("Sign out of Audiobookshelf?\n\nDownloaded episodes stay on the device."),
                    ok_text = _("Sign out"),
                    ok_callback = function() self:sign_out() end,
                })
            end,
        },
    }
    if self.sync then table.insert(items, 2, self:_sync_item()) end
    return items
end

return AbsView

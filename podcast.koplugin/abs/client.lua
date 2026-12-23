--[[--
An Audiobookshelf API client, for podcast and audiobook libraries.

Audiobookshelf (https://www.audiobookshelf.org/) is a self-hosted server that
already manages podcast libraries: it subscribes, downloads and keeps every
episode, and remembers how far each user got. With this client the plugin can
browse those libraries and play or download their episodes, as an
alternative to fetching the RSS feeds itself.

It browses audiobook libraries too. A book becomes one "episode" (see
`parse_book`): its guid is the item id itself, which is how the rest of the
plugin tells a book from a podcast episode (`Client.is_book`). A book of
several files carries them as `tracks`, laid end to end (timeline.lua), and
its chapters as `chapter_list`, both on the book's one timeline.

The endpoints used, checked against Audiobookshelf 2.39.0 (its published API
docs say themselves that they are out of date):

    POST /login               {username, password}, with x-return-tokens: true
    POST /auth/refresh        x-refresh-token: <refresh token>
    POST /logout              x-refresh-token: <refresh token>
    GET  /api/libraries
    GET  /api/libraries/<id>/items?limit=&page=&minified=1&sort=media.metadata.title
    GET  /api/items/<id>?expanded=1
    GET  /api/items/<id>/file/<ino>             stream (Range works)
    GET  /api/items/<id>/file/<ino>/download    download (needs the user's
                                                download permission)

A book's files are its `media.tracks`, in order, each with its `ino`; its
chapters are `media.chapters` ({ start, end, title }, seconds on the whole
book).

Every request but sign-in carries `Authorization: Bearer <access token>`. An
access token lasts an hour by default, so one about to expire is refreshed
before a request, and a 401 refreshes and retries once. The refresh token is
replaced on every refresh; a client in a subprocess hands the new pair back
(`changed`), since the parent's copy is the one that is saved.

Everything the server says is checked as it is read (`parse_*`): ids that go
into a path must be plain ids, titles are cleaned and bounded, numbers
finite, and an episode the server has no audio file for is left out. The
specs and the `abs` fuzz target drive these with mock and mutated replies.

Every method returns `value` or `nil, message, kind`, where kind is one of
"network", "signed_out", "credentials", "denied", "not_found",
"rate_limited", "redirect", "server" or "garbled". No message ever holds a
token or a password.
]]

local Account = require("abs.account")
local Http = require("abs.http")
local Json = require("abs.json")
local Xml = require("feed.xml")

local Client = {}
Client.__index = Client

--- The feed_url of an Audiobookshelf show: what episode state, the download
-- queue and (with sync) the progress queue key it by.
Client.FEED_PREFIX = "abs:"
Client.PAGE_SIZE = 100
Client.MAX_SHOWS = 1000
Client.MAX_EPISODES = 1000
Client.MAX_TITLE_BYTES = 300
Client.MAX_NOTES_BYTES = 20000
Client.MAX_ID_BYTES = 100
Client.MAX_BOOKS = 5000
Client.MAX_TRACKS = 2000

function Client.new(opts)
    opts = opts or {}
    return setmetatable({
        account = opts.account or Account.new{},
        http = opts.http_instance or Http.new(opts.http, { user_agent = opts.user_agent }),
        now = opts.now or os.time,
        -- Set when the tokens changed (a refresh, a sign-out by the server).
        changed = false,
    }, Client)
end

-- Checking what the server says ------------------------------------------------------

local function cap_bytes(text, limit)
    if #text <= limit then return text end
    local cut = limit
    while cut > 1 and (text:byte(cut + 1) or 0) >= 0x80 and text:byte(cut + 1) < 0xC0 do
        cut = cut - 1
    end
    return text:sub(1, cut)
end

--- Valid UTF-8, no control characters, single spaces, at most `limit` bytes;
-- nil when nothing is left.
local function clean(text, limit)
    if type(text) ~= "string" then return nil end
    text = Xml.valid_utf8(text:sub(1, 4 * limit)):gsub("%c", " ")
    local words = {}
    for word in text:gmatch("%S+") do words[#words + 1] = word end
    text = cap_bytes(table.concat(words, " "), limit):gsub("%s+$", "")
    return text ~= "" and text or nil
end

Client.clean = clean

--- An id that may go into a URL path as it is.
function Client.valid_id(id)
    return type(id) == "string" and #id >= 1 and #id <= Client.MAX_ID_BYTES and id:match("^[%w%-_]+$") ~= nil
end

local valid_id = Client.valid_id

local function finite(value)
    if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then return nil end
    return value
end

local function non_negative(value, limit)
    value = finite(value)
    if not value or value < 0 or value > limit then return nil end
    return value
end

function Client.feed_url(item_id)
    return Client.FEED_PREFIX .. item_id
end

--- The show id from a feed_url, or nil when it is not an Audiobookshelf one.
function Client.item_of(feed_url)
    if type(feed_url) ~= "string" or feed_url:sub(1, #Client.FEED_PREFIX) ~= Client.FEED_PREFIX then return nil end
    local id = feed_url:sub(#Client.FEED_PREFIX + 1)
    return valid_id(id) and id or nil
end

function Client.is_abs(episode)
    return type(episode) == "table" and Client.item_of(episode.feed_url) ~= nil
end

--- Whether `episode` is an Audiobookshelf book: its guid is its item's id.
-- (An episode's id is never its show's.)
function Client.is_book(episode)
    local item_id = type(episode) == "table" and Client.item_of(episode.feed_url)
    return item_id ~= nil and item_id ~= false and episode.guid == item_id
end

--- What /login and /auth/refresh return, as { access_token, refresh_token,
-- legacy, username, user_id, server_version }, or nil.
function Client.parse_login(data)
    local user = type(data) == "table" and data.user
    if type(user) ~= "table" then return nil end
    local tokens = {}
    if Account.valid_token(user.accessToken) then
        tokens.access_token = user.accessToken
        if Account.valid_token(user.refreshToken) then tokens.refresh_token = user.refreshToken end
    elseif Account.valid_token(user.token) then
        -- Before 2.26: one token, no expiry, no refresh.
        tokens.access_token, tokens.legacy = user.token, true
    else
        return nil
    end
    tokens.username = clean(user.username, 200)
    tokens.user_id = valid_id(user.id) and user.id or nil
    local settings = type(data.serverSettings) == "table" and data.serverSettings
    local version = settings and settings.version
    if type(version) == "string" and #version <= 40 and version:match("^[%w%.%-+]+$") then
        tokens.server_version = version
    end
    return tokens
end

--- GET /api/libraries: { podcasts = { { id, name, kind } }, books = { ... },
-- other = count of libraries of neither kind }.
function Client.parse_libraries(data)
    local list = type(data) == "table" and data.libraries
    if type(list) ~= "table" then return nil end
    local podcasts, books, other, seen = {}, {}, 0, {}
    for _, library in ipairs(list) do
        if type(library) == "table" and valid_id(library.id) and not seen[library.id] then
            seen[library.id] = true
            local into = (library.mediaType == "podcast" and podcasts) or (library.mediaType == "book" and books)
            if into then
                into[#into + 1] = {
                    id = library.id,
                    name = clean(library.name, Client.MAX_TITLE_BYTES) or library.id,
                    kind = library.mediaType,
                }
            else
                other = other + 1
            end
        end
    end
    return { podcasts = podcasts, books = books, other = other }
end

--- One page of GET /api/libraries/<id>/items: { shows = { { id, title,
-- author, episodes } }, total }.
function Client.parse_shows(data)
    local results = type(data) == "table" and data.results
    if type(results) ~= "table" then return nil end
    local shows = {}
    for _, item in ipairs(results) do
        if #shows >= Client.MAX_SHOWS then break end
        local media = type(item) == "table" and item.media
        local metadata = type(media) == "table" and media.metadata
        if type(metadata) == "table" and valid_id(item.id) and item.mediaType == "podcast" then
            local count = non_negative(media.numEpisodes, 1e7)
            if not count and type(media.episodes) == "table" then count = #media.episodes end
            shows[#shows + 1] = {
                id = item.id,
                title = clean(metadata.title, Client.MAX_TITLE_BYTES) or "(untitled show)",
                author = clean(metadata.author, 200),
                episodes = count and math.floor(count) or nil,
            }
        end
    end
    local total = non_negative(data.total, 1e7)
    return { shows = shows, total = total and math.floor(total) or #shows }
end

local function published_of(episode)
    local at = non_negative(episode.publishedAt, 1e14)
    if at and at > 0 then return math.floor(at / 1000) end
    if type(episode.pubDate) == "string" and #episode.pubDate <= 100 then
        return require("feed.datetime").parse(episode.pubDate)
    end
    return nil
end

--- GET /api/items/<id>?expanded=1 for a podcast: { id, title, author,
-- episodes }, newest first. Each episode is what the episode list, the
-- player and the download queue take: guid (the episode id), feed_url
-- ("abs:<show id>"), title, published, duration, size, description, url (the
-- stream) and download_url. `server` is the base every URL is built on.
function Client.parse_item(data, server)
    if type(data) ~= "table" or not valid_id(data.id) or type(server) ~= "string" then return nil end
    local media = data.media
    if type(media) ~= "table" then return nil end
    local metadata = type(media.metadata) == "table" and media.metadata or {}
    local show = {
        id = data.id,
        title = clean(metadata.title, Client.MAX_TITLE_BYTES) or "(untitled show)",
        author = clean(metadata.author, 200),
        episodes = {},
    }
    local feed_url = Client.feed_url(data.id)
    local seen = {}
    for _, episode in ipairs(type(media.episodes) == "table" and media.episodes or {}) do
        if #show.episodes >= Client.MAX_EPISODES then break end
        local audio = type(episode) == "table" and episode.audioFile
        local ino = type(audio) == "table" and audio.ino
        if type(ino) == "number" and ino >= 0 and ino < 2^53 and ino == math.floor(ino) then
            ino = string.format("%d", ino)
        end
        if ino and valid_id(ino) and valid_id(episode.id) and not seen[episode.id] then
            seen[episode.id] = true
            local file = server .. "/api/items/" .. data.id .. "/file/" .. ino
            local meta = type(audio.metadata) == "table" and audio.metadata or {}
            local notes = type(episode.description) == "string"
                and episode.description:sub(1, 4 * Client.MAX_NOTES_BYTES) or nil
            notes = notes and require("feed.parser").strip_html(notes)
            notes = notes and Xml.valid_utf8(cap_bytes(notes, Client.MAX_NOTES_BYTES)):gsub("[%z\1-\8\11\12\14-\31\127]", "")
            local duration = non_negative(audio.duration, 1e7) or non_negative(episode.duration, 1e7)
            local size = non_negative(meta.size, 1e13) or non_negative(episode.size, 1e13)
            show.episodes[#show.episodes + 1] = {
                guid = episode.id,
                feed_url = feed_url,
                title = clean(episode.title, Client.MAX_TITLE_BYTES) or "(untitled episode)",
                published = published_of(episode),
                duration = duration and math.floor(duration + 0.5) or nil,
                size = size and math.floor(size) or nil,
                description = notes ~= "" and notes or nil,
                url = file,
                download_url = file .. "/download",
                index = #show.episodes + 1,
            }
        end
    end
    -- Newest first, as a feed lists them; equal or unknown dates keep the
    -- server's order.
    table.sort(show.episodes, function(a, b)
        local a_time, b_time = a.published or 0, b.published or 0
        if a_time ~= b_time then return a_time > b_time end
        return a.index < b.index
    end)
    for _, episode in ipairs(show.episodes) do episode.index = nil end
    return show
end


--- "A, B" as { "A", "B" }: the names in one of the server's joined fields.
local function split_names(text, limit)
    local out = {}
    text = clean(text, 2000)
    if not text then return out end
    for name in (text .. ", "):gmatch("(.-), ") do
        name = clean(name, 200)
        if name and #out < limit then out[#out + 1] = name end
    end
    return out
end

--- The minified `seriesName` ("Saga #2, Other") as { { name, sequence } }.
-- A series name with ", " in it splits in two; the full item says it
-- unambiguously, and parse_book reads that.
local function parse_series_name(text)
    local out = {}
    for _, part in ipairs(split_names(text, 20)) do
        local name, sequence = part:match("^(.-) #([%w%.%-]+)$")
        out[#out + 1] = { name = name or part, sequence = sequence }
    end
    return out
end

--- A series sequence as a number for sorting ("2", "2.5", "1-3"), or nil.
function Client.sequence_number(sequence)
    local number = type(sequence) == "string" and tonumber(sequence:match("^%d+%.?%d*"))
    return finite(number)
end

--- One page of GET /api/libraries/<id>/items for a book library (minified):
-- { books = { { id, title, author, authors, series, duration, tracks } },
-- total }. `series` is { { name, sequence } }.
function Client.parse_books(data)
    local results = type(data) == "table" and data.results
    if type(results) ~= "table" then return nil end
    local books = {}
    for _, item in ipairs(results) do
        if #books >= Client.MAX_BOOKS then break end
        local media = type(item) == "table" and item.media
        local metadata = type(media) == "table" and media.metadata
        if type(metadata) == "table" and valid_id(item.id) and item.mediaType == "book" then
            local authors = split_names(metadata.authorName, 20)
            local duration = non_negative(media.duration, 1e7)
            local tracks = non_negative(media.numTracks, 1e5) or non_negative(media.numAudioFiles, 1e5)
            books[#books + 1] = {
                id = item.id,
                title = clean(metadata.title, Client.MAX_TITLE_BYTES) or "(untitled book)",
                author = authors[1] and table.concat(authors, ", ") or nil,
                authors = authors,
                series = parse_series_name(metadata.seriesName),
                duration = duration and math.floor(duration + 0.5) or nil,
                tracks = tracks and math.floor(tracks) or nil,
            }
        end
    end
    local total = non_negative(data.total, 1e7)
    return { books = books, total = total and math.floor(total) or #books }
end

local function ino_of(file)
    local ino = type(file) == "table" and file.ino
    if type(ino) == "number" and ino >= 0 and ino < 2^53 and ino == math.floor(ino) then
        ino = string.format("%d", ino)
    end
    return valid_id(ino) and ino or nil
end

--- A file extension from the server (".m4b"), as "m4b", or nil.
local function extension_of(file)
    local metadata = type(file) == "table" and type(file.metadata) == "table" and file.metadata or {}
    local ext = type(metadata.ext) == "string" and metadata.ext:match("^%.?(%w+)$")
    if ext and #ext <= 5 then return ext:lower() end
    return nil
end

local function format_seconds(seconds)
    seconds = math.floor(seconds + 0.5)
    local hours, minutes = math.floor(seconds / 3600), math.floor(seconds / 60) % 60
    if hours > 0 then return string.format("%d:%02d:%02d", hours, minutes, seconds % 60) end
    return string.format("%d:%02d", minutes, seconds % 60)
end

--- What a book's detail says: who wrote and reads it, the series, how long,
-- how many files, then the description and the chapters.
local function book_notes(book, metadata, description)
    local lines = {}
    if book.author then lines[#lines + 1] = "By " .. book.author end
    local narrators = {}
    for _, name in ipairs(type(metadata.narrators) == "table" and metadata.narrators or {}) do
        name = clean(name, 200)
        if name and #narrators < 10 then narrators[#narrators + 1] = name end
    end
    if #narrators > 0 then lines[#lines + 1] = "Read by " .. table.concat(narrators, ", ") end
    for _, series in ipairs(book.series) do
        lines[#lines + 1] = series.sequence and string.format("%s, book %s", series.name, series.sequence)
            or series.name
    end
    local year = metadata.publishedYear
    if type(year) == "string" and year:match("^%d%d%d%d$") then lines[#lines + 1] = "Published " .. year end
    if book.duration then
        local length = format_seconds(book.duration)
        local files = book.tracks and #book.tracks or 1
        lines[#lines + 1] = files > 1 and string.format("%s, in %d files", length, files) or length
    end
    if description then lines[#lines + 1] = "\n" .. description end
    if book.chapter_list and #book.chapter_list > 0 then
        lines[#lines + 1] = "\nChapters"
        for index, chapter in ipairs(book.chapter_list) do
            lines[#lines + 1] = string.format("%s  %s", format_seconds(chapter.start),
                chapter.title or ("Chapter " .. index))
        end
    end
    return table.concat(lines, "\n")
end

--- GET /api/items/<id>?expanded=1 for a book: the book as an episode the
-- episode list, the player and the download queue take, or nil.
--
--   guid, feed_url   the item id, and "abs:<item id>"
--   title, author, series, duration, size, description (the detail)
--   url, download_url  the first file: with one file, the whole book (and
--                    `ext`, its extension, for the downloaded file's name)
--   tracks           with more than one file: { url, download_url, duration,
--                    size, ext } in order; a file without a usable length
--                    leaves the book unplayable (nil), since every position
--                    after it would be wrong
--   chapter_list     { start, title }, seconds on the whole book
function Client.parse_book(data, server)
    if type(data) ~= "table" or not valid_id(data.id) or type(server) ~= "string" then return nil end
    if data.mediaType ~= nil and data.mediaType ~= "book" then return nil end
    local media = data.media
    if type(media) ~= "table" then return nil end
    local metadata = type(media.metadata) == "table" and media.metadata or {}
    local files = type(media.tracks) == "table" and #media.tracks > 0 and media.tracks or media.audioFiles
    if type(files) ~= "table" then return nil end
    local tracks, total, size, seen = {}, 0, 0, {}
    for _, file in ipairs(files) do
        if #tracks >= Client.MAX_TRACKS then return nil end
        local ino = ino_of(file)
        local duration = type(file) == "table" and non_negative(file.duration, 1e7)
        if ino and not seen[ino] and not (type(file) == "table" and file.exclude == true) then
            if not duration or duration <= 0 then return nil end
            seen[ino] = true
            local url = server .. "/api/items/" .. data.id .. "/file/" .. ino
            local file_size = non_negative(type(file.metadata) == "table" and file.metadata.size, 1e13)
            tracks[#tracks + 1] = {
                url = url,
                download_url = url .. "/download",
                duration = duration,
                size = file_size and math.floor(file_size) or nil,
                ext = extension_of(file),
            }
            total = total + duration
            size = size + (file_size or 0)
        end
    end
    -- Nothing to play, or longer than any timeline (timeline.lua) takes.
    if #tracks == 0 or total > require("timeline").MAX_SECONDS then return nil end

    local authors = {}
    for _, author in ipairs(type(metadata.authors) == "table" and metadata.authors or {}) do
        local name = type(author) == "table" and clean(author.name, 200)
        if name and #authors < 20 then authors[#authors + 1] = name end
    end
    if #authors == 0 then authors = split_names(metadata.authorName, 20) end
    local series = {}
    for _, entry in ipairs(type(metadata.series) == "table" and metadata.series or {}) do
        local name = type(entry) == "table" and clean(entry.name, 200)
        if name and #series < 20 then
            local sequence = type(entry.sequence) == "string" and entry.sequence:match("^[%w%.%-]+$")
                and #entry.sequence <= 20 and entry.sequence or nil
            series[#series + 1] = { name = name, sequence = sequence }
        end
    end
    if #series == 0 then series = parse_series_name(metadata.seriesName) end

    local raw_chapters = {}
    for _, chapter in ipairs(type(media.chapters) == "table" and media.chapters or {}) do
        if type(chapter) == "table" then
            local start = non_negative(chapter.start, 1e7)
            if start and start < total then raw_chapters[#raw_chapters + 1] = { start = start, title = chapter.title } end
        end
    end

    local description = type(metadata.description) == "string"
        and metadata.description:sub(1, 4 * Client.MAX_NOTES_BYTES) or nil
    description = description and require("feed.parser").strip_html(description)
    description = description and Xml.valid_utf8(cap_bytes(description, Client.MAX_NOTES_BYTES))
        :gsub("[%z\1-\8\11\12\14-\31\127]", "")
    if description == "" then description = nil end

    local book = {
        guid = data.id,
        feed_url = Client.feed_url(data.id),
        title = clean(metadata.title, Client.MAX_TITLE_BYTES) or "(untitled book)",
        author = authors[1] and table.concat(authors, ", ") or nil,
        series = series,
        duration = math.floor(total + 0.5),
        size = size > 0 and math.floor(size) or nil,
        url = tracks[1].url,
        download_url = tracks[1].download_url,
        tracks = #tracks > 1 and tracks or nil,
        ext = #tracks == 1 and tracks[1].ext or nil,
        chapter_list = require("feed.chapters").normalize(raw_chapters),
    }
    book.description = book_notes(book, metadata, description)
    return book
end

-- Requests -------------------------------------------------------------------------------

local KIND_BY_CODE = { [401] = "signed_out", [403] = "denied", [404] = "not_found", [429] = "rate_limited" }

local MESSAGES = {
    network = "could not reach the server",
    signed_out = "signed out: sign in to Audiobookshelf again",
    denied = "the server does not allow this for your account",
    not_found = "not found on the server",
    rate_limited = "the server is refusing requests for now; try again in a minute",
    redirect = "the server answered with a redirect; use the address it redirects to (https?)",
    server = "the server could not answer",
    garbled = "the server's answer could not be read",
}

Client.MESSAGES = MESSAGES

--- A request's outcome as `value` or `nil, message, kind`.
local function interpret(code, body, err, opts)
    if not code then return nil, tostring(err or MESSAGES.network), "network" end
    if code >= 300 and code < 400 then return nil, MESSAGES.redirect, "redirect" end
    local kind = KIND_BY_CODE[code]
    if kind then return nil, MESSAGES[kind], kind end
    if code < 200 or code >= 300 then return nil, MESSAGES.server .. " (HTTP " .. code .. ")", "server" end
    if opts.raw then return body or "" end
    local data = Json.decode(body or "")
    if data == nil then return nil, MESSAGES.garbled, "garbled" end
    return data
end

function Client:_send(method, path, opts)
    local headers = { Accept = "application/json" }
    for name, value in pairs(opts.headers or {}) do headers[name] = value end
    if not opts.anonymous then headers.Authorization = "Bearer " .. tostring(self.account.data.access_token) end
    local body
    if opts.json ~= nil then
        local encoded, err = Json.encode(opts.json)
        if not encoded then return nil, nil, err end
        body = encoded
        headers["Content-Type"] = "application/json"
    end
    return self.http:request{
        method = method,
        url = self.account:server() .. path,
        headers = headers,
        body = body,
        timeout = opts.timeout,
        max_bytes = opts.max_bytes,
    }
end

--- Sends a request to the signed-in server and reads the JSON reply.
-- `opts`: json (a body), headers, anonymous (no token), raw (the body as
-- text, not decoded), timeout, max_bytes.
function Client:request(method, path, opts)
    opts = opts or {}
    if not self.account:server() then return nil, "no server set", "signed_out" end
    if not opts.anonymous then
        if not self.account:signed_in() then return nil, MESSAGES.signed_out, "signed_out" end
        if self.account:needs_refresh(self.now()) and self.account.data.refresh_token then
            self:refresh()
            if not self.account:signed_in() then return nil, MESSAGES.signed_out, "signed_out" end
        end
    end
    local code, body, err = self:_send(method, path, opts)
    if code == 401 and not opts.anonymous and self.account.data.refresh_token then
        local refreshed = self:refresh()
        if refreshed then code, body, err = self:_send(method, path, opts) end
    end
    return interpret(code, body, err, opts)
end

--- Signs in, and keeps the tokens (never the password). Returns the
-- account's tokens, or nil, message, kind ("credentials" for a wrong
-- username or password).
function Client:login(username, password)
    if type(username) ~= "string" or username == "" or type(password) ~= "string" then
        return nil, "a username and a password are needed", "credentials"
    end
    local data, err, kind = self:request("POST", "/login", {
        anonymous = true,
        headers = { ["x-return-tokens"] = "true" },
        json = { username = username, password = password },
    })
    if not data then
        if kind == "signed_out" then return nil, "wrong username or password", "credentials" end
        return nil, err, kind
    end
    local tokens = Client.parse_login(data)
    if not tokens then return nil, MESSAGES.garbled, "garbled" end
    self.account:set_tokens(tokens)
    self.changed = true
    return tokens
end

--- Swaps the refresh token for a new pair. Returns true, or false and a
-- kind; a refresh token the server refuses signs the account out.
function Client:refresh()
    local refresh_token = self.account.data.refresh_token
    if not refresh_token then return false, "signed_out" end
    local code, body, err = self:_send("POST", "/auth/refresh", {
        anonymous = true,
        headers = { ["x-refresh-token"] = refresh_token },
    })
    local data, _, kind = interpret(code, body, err, {})
    if not data then
        if kind == "signed_out" then
            self.account:sign_out()
            self.changed = true
        end
        return false, kind
    end
    local tokens = Client.parse_login(data)
    if not tokens then return false, "garbled" end
    -- A refresh that does not return a refresh token keeps the old one.
    if not tokens.refresh_token then tokens.refresh_token = refresh_token end
    self.account:set_tokens(tokens)
    self.changed = true
    return true
end

--- Ends the session on the server (best effort) and forgets the tokens.
function Client:logout()
    local refresh_token = self.account.data.refresh_token
    if self.account:server() and refresh_token then
        self:_send("POST", "/logout", { anonymous = true, headers = { ["x-refresh-token"] = refresh_token },
            timeout = 10 })
    end
    self.account:sign_out()
    self.changed = true
    return true
end

--- The libraries: { podcasts = { { id, name, kind } }, books = { ... },
-- other = count of libraries of neither kind }.
function Client:libraries()
    local data, err, kind = self:request("GET", "/api/libraries")
    if not data then return nil, err, kind end
    local libraries = Client.parse_libraries(data)
    if not libraries then return nil, MESSAGES.garbled, "garbled" end
    return libraries
end

--- Every item in a library, by title, a page at a time, read by `parse`
-- (which returns { [field] = list, total }), up to `limit`.
function Client:_all_items(library_id, parse, field, limit)
    if not valid_id(library_id) then return nil, "not a library id", "not_found" end
    local out, page = {}, 0
    while #out < limit do
        local data, err, kind = self:request("GET", string.format(
            "/api/libraries/%s/items?limit=%d&page=%d&minified=1&sort=media.metadata.title",
            library_id, Client.PAGE_SIZE, page))
        if not data then return nil, err, kind end
        local parsed = parse(data)
        if not parsed then return nil, MESSAGES.garbled, "garbled" end
        for _, item in ipairs(parsed[field]) do
            if #out >= limit then break end
            out[#out + 1] = item
        end
        page = page + 1
        local results = #(type(data.results) == "table" and data.results or {})
        if results < Client.PAGE_SIZE or page * Client.PAGE_SIZE >= parsed.total then break end
    end
    return out
end

--- Every show in a podcast library, by title.
function Client:shows(library_id)
    return self:_all_items(library_id, Client.parse_shows, "shows", Client.MAX_SHOWS)
end

--- Every book in a book library, by title (see parse_books).
function Client:books(library_id)
    return self:_all_items(library_id, Client.parse_books, "books", Client.MAX_BOOKS)
end

--- One book, ready to play or download (see parse_book).
function Client:book(item_id)
    if not valid_id(item_id) then return nil, "not a book id", "not_found" end
    local data, err, kind = self:request("GET", "/api/items/" .. item_id .. "?expanded=1")
    if not data then return nil, err, kind end
    local book = Client.parse_book(data, self.account:server())
    if not book then return nil, "this book has no audio that can be played", "garbled" end
    return book
end

--- One show with its episodes (see parse_item).
function Client:show(item_id)
    if not valid_id(item_id) then return nil, "not a show id", "not_found" end
    local data, err, kind = self:request("GET", "/api/items/" .. item_id .. "?expanded=1")
    if not data then return nil, err, kind end
    local show = Client.parse_item(data, self.account:server())
    if not show then return nil, MESSAGES.garbled, "garbled" end
    return show
end

--- Whether `url` is on the signed-in server's API, the only place the
-- token may be sent.
function Client:owns(url)
    local server = self.account:server()
    if type(url) ~= "string" or not server then return false end
    if Account.origin(url) ~= Account.origin(server) then return false end
    local base_path = server:match("^https?://[^/]+(.*)$") or ""
    local path = url:match("^https?://[^/]+(.*)$") or ""
    if path:sub(1, #base_path + 5) ~= base_path .. "/api/" or path:find("[?#\\]") then
        return false
    end
    local rest = path:sub(#base_path + 6)
    local decoded = rest:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
    if decoded:find("[?#\\%c]") then return false end
    for segment in (decoded .. "/"):gmatch("([^/]*)/") do
        if segment == "." or segment == ".." then return false end
    end
    return true
end

--- The headers that authorize a request for `url` (a stream or a
-- download), refreshing the access token first when it is about to expire.
-- Returns the headers, or nil, message, kind: never for a URL off the
-- server.
function Client:auth_headers(url)
    if not self:owns(url) then return nil, "not an address on the Audiobookshelf server", "denied" end
    if not self.account:signed_in() then return nil, MESSAGES.signed_out, "signed_out" end
    if self.account:needs_refresh(self.now()) and self.account.data.refresh_token then
        local ok, kind = self:refresh()
        if not ok and kind == "signed_out" then return nil, MESSAGES.signed_out, "signed_out" end
    end
    if not self.account:signed_in() then return nil, MESSAGES.signed_out, "signed_out" end
    return { Authorization = "Bearer " .. self.account.data.access_token }
end

return Client

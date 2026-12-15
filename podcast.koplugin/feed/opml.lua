--[[--
OPML import and export: the one format every podcast app agrees on, so moving
subscriptions in and out of this plugin is never a trap.

    local result = Opml.parse(document)
    -- result.feeds:      { { url =, title = }, ... }, deduplicated
    -- result.skipped:    outlines that had no usable feed URL
    -- result.duplicates: feeds listed more than once
    local text = Opml.serialize(library:subscriptions())

Built on the same pull parser as the feed parser (feed/xml.lua), and so on its
hardening: entity decoding that only takes real character references, and
attribute parsing that stays linear on hostile input.

Real exports are messier than the spec, and each of these is handled:

  * Feeds nested in category outlines, to any depth. The nesting is dropped:
    this plugin has no folders.
  * `xmlUrl` (the spec, any letter case), or `url` on an outline whose `type`
    says it is a feed. A `type="link"` outline is a web page, and an
    `include` is another OPML file; neither is followed.
  * `feed://`, `feed:https://`, `itpc://`, `pcast://` and `podcast://`, which
    are how browsers and old iTunes links spell "subscribe to this".
  * A byte order mark, UTF-16 files (Windows tools write them), and Latin-1
    files that say so in their XML declaration.
  * The same feed twice, including as http and https, or with a different
    letter case in the host.

Import never fetches anything. A subscription made from OPML has the title the
file gave it, and gets its episodes on the next refresh -- fetching fifty feeds
in a row the moment a file is chosen would hold an e-reader's Wi-Fi on for
minutes for no reason.
]]

local Url = require("feed.url")
local Xml = require("feed.xml")

local Opml = {}

--- A subscription list is kilobytes. Anything this big is not one, and reading
-- it whole on a 256 MB device is not worth finding out.
Opml.MAX_BYTES = 4 * 1024 * 1024
--- More feeds than anybody follows; past it the rest are ignored.
Opml.MAX_FEEDS = 5000
local MAX_URL_BYTES = 2048
local MAX_TITLE_BYTES = 300

--- Schemes that mean "subscribe to the feed at the rest of this URL".
local SUBSCRIBE_SCHEMES = { feed = true, itpc = true, pcast = true, podcast = true }

--- `type` values on an outline that say its `url` is a feed. Outlines with no
-- type at all are taken too: some exporters leave it off.
local FEED_TYPES = { rss = true, atom = true, feed = true, podcast = true }

--- Replaces anything that is not well-formed UTF-8 with "?", so a title from a
-- mis-encoded file cannot hand the renderer a broken byte sequence.
local function valid_utf8(text)
    if not text:find("[\128-\255]") then return text end
    local out, position, length = {}, 1, #text
    while position <= length do
        local byte = text:byte(position)
        local width
        if byte < 0x80 then width = 1
        elseif byte >= 0xC2 and byte <= 0xDF then width = 2
        elseif byte >= 0xE0 and byte <= 0xEF then width = 3
        elseif byte >= 0xF0 and byte <= 0xF4 then width = 4
        end
        local ok = width ~= nil and position + width - 1 <= length
        if ok and width > 1 then
            for offset = 1, width - 1 do
                local continuation = text:byte(position + offset)
                if continuation < 0x80 or continuation > 0xBF then ok = false break end
            end
            local second = text:byte(position + 1)
            -- Overlong three- and four-byte forms, surrogates, and past U+10FFFF.
            if ok and ((byte == 0xE0 and second < 0xA0) or (byte == 0xED and second > 0x9F)
                or (byte == 0xF0 and second < 0x90) or (byte == 0xF4 and second > 0x8F)) then
                ok = false
            end
        end
        if ok then
            out[#out + 1] = text:sub(position, position + width - 1)
            position = position + width
        else
            out[#out + 1] = "?"
            position = position + 1
        end
    end
    return table.concat(out)
end

Opml.valid_utf8 = valid_utf8

local function utf8_char(code)
    if code < 0x80 then return string.char(code) end
    if code < 0x800 then
        return string.char(0xC0 + math.floor(code / 0x40), 0x80 + code % 0x40)
    end
    if code < 0x10000 then
        return string.char(0xE0 + math.floor(code / 0x1000),
            0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
    end
    return string.char(0xF0 + math.floor(code / 0x40000),
        0x80 + math.floor(code / 0x1000) % 0x40,
        0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
end

--- UTF-16 to UTF-8. A lone surrogate becomes U+FFFD; an odd trailing byte is
-- dropped.
local function from_utf16(bytes, little_endian)
    local out = {}
    local index, length = 1, #bytes - 1
    while index <= length do
        local a, b = bytes:byte(index, index + 1)
        local unit = little_endian and (b * 256 + a) or (a * 256 + b)
        index = index + 2
        if unit >= 0xD800 and unit <= 0xDBFF and index <= length then
            local c, d = bytes:byte(index, index + 1)
            local low = little_endian and (d * 256 + c) or (c * 256 + d)
            if low >= 0xDC00 and low <= 0xDFFF then
                unit = 0x10000 + (unit - 0xD800) * 0x400 + (low - 0xDC00)
                index = index + 2
            else
                unit = 0xFFFD
            end
        elseif unit >= 0xD800 and unit <= 0xDFFF then
            unit = 0xFFFD
        end
        out[#out + 1] = utf8_char(unit)
    end
    return table.concat(out)
end

local function from_latin1(bytes)
    return (bytes:gsub("[\128-\255]", function(char) return utf8_char(char:byte()) end))
end

--- The document as UTF-8, without a byte order mark.
function Opml.to_utf8(document)
    local head = document:sub(1, 3)
    if head == "\239\187\191" then return document:sub(4) end
    local two = document:sub(1, 2)
    if two == "\255\254" then return from_utf16(document:sub(3), true) end
    if two == "\254\255" then return from_utf16(document:sub(3), false) end
    -- No BOM, but an XML declaration naming a single-byte encoding.
    local declaration = document:match("^%s*<%?xml[^>]*%?>")
    local encoding = declaration and declaration:lower():match("encoding%s*=%s*[\"']([^\"']+)")
    if encoding == "iso-8859-1" or encoding == "latin1" or encoding == "latin-1"
        or encoding == "windows-1252" or encoding == "cp1252" then
        return from_latin1(document)
    end
    return document
end

--- Normalises a feed URL from an OPML file. Returns nil for anything that is
-- not an http(s) URL once the subscribe-scheme spellings are undone.
function Opml.normalize_url(raw)
    if type(raw) ~= "string" then return nil end
    local url = Url.trim(raw)
    if url == "" or #url > MAX_URL_BYTES then return nil end

    for _ = 1, 2 do
        local scheme, rest = url:match("^(%a[%w+.%-]*):(.*)$")
        if not scheme then return nil end
        scheme = scheme:lower()
        if SUBSCRIBE_SCHEMES[scheme] then
            -- feed:https://host/x, or feed://host/x meaning http.
            if rest:match("^%a[%w+.%-]*:") then
                url = rest
            else
                url = "http:" .. rest
            end
        else
            url = scheme .. ":" .. rest
            break
        end
    end

    local scheme, host = url:match("^(https?)://([^/?#]+)")
    if not scheme then return nil end
    -- Whitespace or control characters anywhere are not a URL a server will
    -- answer, and would end up in a curl command line.
    if url:find("[%c%s]") then return nil end
    -- userinfo@ is not something a feed URL needs, and hides the real host.
    -- A non-ASCII host would need IDNA, which is not worth carrying for this.
    if host:find("[@\128-\255]") then return nil end
    -- Non-ASCII in the path or query (an IRI) is percent-encoded, as a browser
    -- would, so the URL is plain ASCII from here to the command line.
    local rest = url:sub(#scheme + 4 + #host):gsub("[\128-\255]", function(char)
        return string.format("%%%02X", char:byte())
    end)
    url = scheme .. "://" .. host:lower() .. rest
    -- Checked again after encoding, which can triple the length: the fuzzer
    -- found a URL that imported but then failed to import from the export.
    if #url > MAX_URL_BYTES then return nil end
    return url
end

--- The identity two URLs share when they are the same feed for import's
-- purposes: scheme-insensitive, host case-insensitive, default port and
-- fragment dropped.
function Opml.feed_key(url)
    if type(url) ~= "string" then return nil end
    local normalized = Opml.normalize_url(url) or url
    local scheme, host, rest = normalized:match("^(https?)://([^/?#]+)(.*)$")
    if not scheme then return normalized end
    host = host:lower()
    if (scheme == "http" and host:match(":80$")) or (scheme == "https" and host:match(":443$")) then
        host = host:gsub(":%d+$", "")
    end
    rest = rest:gsub("#.*$", "")
    if rest == "" then rest = "/" end
    return host .. rest
end

local function clean_title(text)
    if not text then return nil end
    text = valid_utf8(text):gsub("%c", " ")
    -- Collapse runs of spaces without a pattern that rescans each run.
    local words = {}
    for word in text:gmatch("%S+") do words[#words + 1] = word end
    text = table.concat(words, " ")
    if text == "" then return nil end
    if #text > MAX_TITLE_BYTES then
        local cut = MAX_TITLE_BYTES
        -- Back up to the start of a UTF-8 character.
        while cut > 1 and text:byte(cut + 1) and text:byte(cut + 1) >= 0x80
            and text:byte(cut + 1) < 0xC0 do
            cut = cut - 1
        end
        -- The cut can leave a trailing space, which a second import would trim.
        text = Url.trim(text:sub(1, cut))
    end
    return text
end

--- Parses an OPML document. Returns { feeds =, title =, skipped =,
-- duplicates = }, or nil and an error. Never raises.
function Opml.parse(document)
    if type(document) ~= "string" then return nil, "not an OPML file" end
    if #document > Opml.MAX_BYTES then return nil, "file is too large to be a subscription list" end
    document = Opml.to_utf8(document)

    local feeds, seen = {}, {}
    local skipped, duplicates = 0, 0
    local saw_root = false
    local title, in_head_title, title_chunks = nil, false, nil

    for event in Xml.events(document) do
        if event.type == "open" then
            local name = event.name
            if name == "opml" then
                saw_root = true
            elseif name == "title" and not title then
                in_head_title, title_chunks = true, {}
            elseif name == "outline" then
                local attrs = event.attrs
                local kind = attrs.type and attrs.type:lower()
                local raw = attrs.xmlurl
                if not raw and attrs.url and (kind == nil or FEED_TYPES[kind]) then
                    raw = attrs.url
                end
                if raw then
                    local url = Opml.normalize_url(raw)
                    if not url then
                        skipped = skipped + 1
                    else
                        local key = Opml.feed_key(url)
                        if seen[key] then
                            duplicates = duplicates + 1
                        elseif #feeds < Opml.MAX_FEEDS then
                            seen[key] = true
                            feeds[#feeds + 1] = {
                                url = url,
                                title = clean_title(attrs.text) or clean_title(attrs.title),
                            }
                        else
                            skipped = skipped + 1
                        end
                    end
                end
            end
        elseif event.type == "text" then
            if in_head_title then title_chunks[#title_chunks + 1] = event.text end
        elseif event.type == "close" then
            if event.name == "title" and in_head_title then
                title = clean_title(table.concat(title_chunks))
                in_head_title, title_chunks = false, nil
            end
        end
    end

    if not saw_root then return nil, "not an OPML file" end
    return { feeds = feeds, title = title, skipped = skipped, duplicates = duplicates }
end

--- Reads and parses an OPML file, refusing one too large to be a subscription
-- list before reading it.
function Opml.read_file(path)
    local handle, err = io.open(path, "rb")
    if not handle then return nil, tostring(err) end
    local size = handle:seek("end")
    if not size or size > Opml.MAX_BYTES then
        handle:close()
        return nil, "file is too large to be a subscription list"
    end
    handle:seek("set", 0)
    local document = handle:read("*a")
    handle:close()
    return Opml.parse(document)
end

--- Subscribes `library` to each feed it does not already have. Returns the
-- number added and the number already subscribed. Fetches nothing.
function Opml.import(library, feeds)
    local have = {}
    for _, subscription in ipairs(library:subscriptions()) do
        local key = Opml.feed_key(subscription.url)
        if key then have[key] = true end
    end
    local added, existing = 0, 0
    for _, feed in ipairs(feeds or {}) do
        local key = Opml.feed_key(feed.url)
        if have[key] then
            existing = existing + 1
        else
            have[key] = true
            library:subscribe(feed.url, { title = feed.title })
            added = added + 1
        end
    end
    return added, existing
end

--- Escapes text for an XML attribute value. Control characters are not
-- allowed in XML 1.0 at all, so they become spaces.
local function attribute(text)
    text = valid_utf8(tostring(text or ""))
    return (text:gsub("[%c&<>\"']", function(char)
        if char == "&" then return "&amp;" end
        if char == "<" then return "&lt;" end
        if char == ">" then return "&gt;" end
        if char == '"' then return "&quot;" end
        if char == "'" then return "&apos;" end
        return " "
    end))
end

--- Writes subscriptions as OPML 2.0. `opts.title` names the list, and
-- `opts.now` (epoch seconds) dates it.
function Opml.serialize(subscriptions, opts)
    opts = opts or {}
    local lines = {
        '<?xml version="1.0" encoding="UTF-8"?>',
        '<opml version="2.0">',
        "  <head>",
        "    <title>" .. attribute(opts.title or "Podcasts") .. "</title>",
        "    <dateCreated>" .. os.date("!%a, %d %b %Y %H:%M:%S GMT", opts.now or os.time())
            .. "</dateCreated>",
        "  </head>",
        "  <body>",
    }
    for _, subscription in ipairs(subscriptions or {}) do
        if type(subscription) == "table" and type(subscription.url) == "string" then
            local title = attribute(subscription.title or subscription.url)
            lines[#lines + 1] = string.format(
                '    <outline type="rss" text="%s" title="%s" xmlUrl="%s"/>',
                title, title, attribute(subscription.url))
        end
    end
    lines[#lines + 1] = "  </body>"
    lines[#lines + 1] = "</opml>"
    return table.concat(lines, "\n") .. "\n"
end

return Opml

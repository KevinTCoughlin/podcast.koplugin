--[[--
A pull parser for XML, sized for podcast feeds.

It emits a flat stream of events instead of building a tree, and that is the
whole design. Podcast feeds are not small: a long-running show's feed is
several megabytes and carries a thousand `<item>` elements, each with a
description that may hold an entire HTML show-notes document. On a device with
256 MB of RAM and no swap, materialising that as nested Lua tables is how you
get an out-of-memory kill; consuming it one event at a time is not.

    for event in Xml.events(document) do
        -- event.type: "open" | "close" | "text"
        -- open:  event.name, event.attrs
        -- close: event.name
        -- text:  event.text  (entities already decoded)
    end

Deliberately not a conforming XML parser. It does not validate, it does not
resolve namespace prefixes to URIs (it hands back `itunes:duration` verbatim,
which is what every consumer actually matches on), and it does not process
internal DTD entities. Real-world podcast feeds are frequently not well-formed
anyway, and rejecting them would be worse than being lenient.
]]

local Xml = {}

local NAMED_ENTITIES = {
    amp = "&", lt = "<", gt = ">", quot = '"', apos = "'",
    -- The handful that show up unescaped-but-named in real show notes.
    nbsp = "\194\160", ndash = "\226\128\147", mdash = "\226\128\148",
    lsquo = "\226\128\152", rsquo = "\226\128\153",
    ldquo = "\226\128\156", rdquo = "\226\128\157",
    hellip = "\226\128\166", trade = "\226\132\162",
    copy = "\194\169", reg = "\194\174", deg = "\194\176",
}

local function utf8_encode(code)
    if code < 0x80 then
        return string.char(code)
    elseif code < 0x800 then
        return string.char(0xC0 + math.floor(code / 0x40), 0x80 + code % 0x40)
    elseif code < 0x10000 then
        return string.char(
            0xE0 + math.floor(code / 0x1000),
            0x80 + math.floor(code / 0x40) % 0x40,
            0x80 + code % 0x40)
    end
    return string.char(
        0xF0 + math.floor(code / 0x40000),
        0x80 + math.floor(code / 0x1000) % 0x40,
        0x80 + math.floor(code / 0x40) % 0x40,
        0x80 + code % 0x40)
end

Xml.utf8_encode = utf8_encode

--- Replaces anything that is not well-formed UTF-8 with "?", so a title from a
-- mis-encoded file cannot hand the renderer a broken byte sequence.
function Xml.valid_utf8(text)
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

--- Expands character and named entity references.
-- An unrecognised reference is left as written rather than dropped: a bare `&`
-- in a title is common, and turning "AT&T" into "ATT" is worse than leaving it.
function Xml.decode_entities(text)
    if not text or not text:find("&", 1, true) then return text end
    return (text:gsub("&(#?[%w]+);", function(reference)
        if reference:sub(1, 1) == "#" then
            -- Only plain digits: tonumber would also take "&#1e5;", "&#0x41;"
            -- and "&#inf;", none of which is a character reference.
            local code
            local hex = reference:match("^#[xX](%x+)$")
            if hex then
                code = tonumber(hex, 16)
            else
                local decimal = reference:match("^#(%d+)$")
                code = decimal and tonumber(decimal)
            end
            if code and code > 0 and code < 0x110000 then return utf8_encode(code) end
            return nil
        end
        return NAMED_ENTITIES[reference:lower()]
    end))
end

local function parse_attributes(source)
    local attrs = {}
    -- Handles both quote styles; unquoted attribute values are not valid XML
    -- and are not supported.
    --
    -- Equivalent to gmatching `([%w:_%-%.]+)%s*=%s*(["'])(.-)%2`, but finds the
    -- name and what follows it in separate steps: that single pattern rescans a
    -- long "="-less word from each of its characters, which is quadratic.
    local position = 1
    while true do
        local name_start, name_end = source:find("[%w:_%-%.]+", position)
        if not name_start then break end
        position = name_end + 1
        local _, open_end, quote = source:find("^%s*=%s*([\"'])", position)
        if quote then
            local close = source:find(quote, open_end + 1, true)
            if close then
                attrs[source:sub(name_start, name_end):lower()] =
                    Xml.decode_entities(source:sub(open_end + 1, close - 1))
                position = close + 1
            end
        end
    end
    return attrs
end

--- Whether a quoted attribute value is still open at the end of `text`. Only
-- a quote following "=" opens a value, so an apostrophe in an unquoted HTML
-- attribute (`title=don't`) is not mistaken for one.
local function value_left_open(text)
    local position = 1
    while true do
        local _, quote_at, quote = text:find("=%s*([\"'])", position)
        if not quote_at then return false end
        local close = text:find(quote, quote_at + 1, true)
        if not close then return true end
        position = close + 1
    end
end

--- Finds the ">" that ends the tag opening at `open_at`. A ">" inside a quoted
-- attribute value does not: `text="Before > After"` is legal XML, and OPML
-- titles do it. A value can never contain "<", so the search stops at the
-- next one, and a quote that a broken document leaves open falls back to the
-- first ">", which is what this parser always did. No stretch of the document
-- is searched twice, so it stays linear.
local function tag_end(document, open_at)
    local first = document:find(">", open_at + 1, true)
    if not first then return nil end
    if not value_left_open(document:sub(open_at + 1, first - 1)) then return first end

    local limit = document:find("<", open_at + 1, true) or (#document + 1)
    local segment = document:sub(open_at + 1, limit - 1)
    local position, stop = 1, first - open_at
    while true do
        if stop < position then
            stop = segment:find(">", position, true)
            if not stop then return first end
        end
        local _, quote_at, quote = segment:find("=%s*([\"'])", position)
        if not quote_at or quote_at > stop then return open_at + stop end
        local close = segment:find(quote, quote_at + 1, true)
        if not close then return first end
        position = close + 1
    end
end

--- Returns an iterator over the document's events.
function Xml.events(document)
    if type(document) ~= "string" then
        return function() return nil end
    end

    local position = 1
    local length = #document
    -- Set when a self-closing tag has emitted its "open" and still owes a "close".
    local pending_close = nil

    return function()
        if pending_close then
            local name = pending_close
            pending_close = nil
            return { type = "close", name = name }
        end

        while position <= length do
            local open_at = document:find("<", position, true)

            if not open_at then
                local text = document:sub(position)
                position = length + 1
                if text:find("%S") then
                    return { type = "text", text = Xml.decode_entities(text) }
                end
                return nil
            end

            -- Character data before this tag.
            if open_at > position then
                local text = document:sub(position, open_at - 1)
                position = open_at
                if text:find("%S") then
                    return { type = "text", text = Xml.decode_entities(text) }
                end
            end

            local prefix4 = document:sub(open_at, open_at + 3)

            if prefix4 == "<!--" then
                local stop = document:find("-->", open_at + 4, true)
                position = stop and (stop + 3) or (length + 1)

            elseif document:sub(open_at, open_at + 8) == "<![CDATA[" then
                local stop = document:find("]]>", open_at + 9, true)
                local text = document:sub(open_at + 9, (stop or length + 1) - 1)
                position = stop and (stop + 3) or (length + 1)
                -- CDATA is literal: entities inside it are not references.
                if text ~= "" then return { type = "text", text = text } end

            elseif prefix4 == "<!DO" or prefix4 == "<!do" then
                local stop = document:find(">", open_at, true)
                position = stop and (stop + 1) or (length + 1)

            elseif document:sub(open_at + 1, open_at + 1) == "?" then
                local stop = document:find("?>", open_at, true)
                position = stop and (stop + 2) or (length + 1)

            else
                local stop = tag_end(document, open_at)
                if not stop then
                    position = length + 1
                    return nil
                end
                local body = document:sub(open_at + 1, stop - 1)
                position = stop + 1

                if body:sub(1, 1) == "/" then
                    local name = body:match("^/%s*([%w:_%-%.]+)")
                    if name then return { type = "close", name = name:lower() } end
                else
                    local self_closing = body:sub(-1) == "/"
                    if self_closing then body = body:sub(1, -2) end
                    local name, rest = body:match("^([%w:_%-%.]+)(.*)$")
                    if name then
                        name = name:lower()
                        if self_closing then pending_close = name end
                        return { type = "open", name = name, attrs = parse_attributes(rest) }
                    end
                end
            end
        end
        return nil
    end
end

return Xml

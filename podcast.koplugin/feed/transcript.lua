--[[--
Podcast transcripts (`<podcast:transcript>`): choosing one, reading it, and
keeping a copy beside the episode.

A feed may offer the same transcript in several formats. In order of
preference, since timing is what lets the now-playing screen follow along:

  1. SRT or WebVTT: timed captions.
  2. HTML: the Podcasting 2.0 shape (`<cite>` speaker, `<time>`, `<p>`) keeps
     its timings; any other HTML is read as plain text.
  3. JSON: the Podcasting 2.0 segments format, often one segment per word,
     which are merged into readable cues.
  4. Plain text, when that is all there is.

Whatever the format, `Transcript.fetch` turns it into one of two files next to
the episode's audio: a WebVTT file written by this module when it has timings,
or plain text when it does not. The device then only ever reads those two
back, and parsing a megabytes-long JSON file happens once, in the download's
subprocess, rather than on every open.

Transcripts are publisher-supplied, so all of it is defensive: a download is
capped at MAX_BYTES, cues at MAX_CUES of at most MAX_CUE_BYTES each,
timestamps must be finite and under a hundred hours, nesting in JSON is
limited, and text is made valid UTF-8 without control characters.
]]

local Url = require("feed.url")
local Xml = require("feed.xml")

local Transcript = {}

Transcript.MAX_BYTES = 4 * 1024 * 1024
Transcript.MAX_CUES = 20000
Transcript.MAX_CUE_BYTES = 1000
--- What a text viewer is given at most; beyond this, the transcript is cut.
Transcript.MAX_DISPLAY_BYTES = 1024 * 1024
local MAX_SECONDS = 100 * 3600
local MAX_JSON_DEPTH = 32

local TYPES = {
    ["application/x-subrip"] = "srt", ["application/srt"] = "srt", ["text/srt"] = "srt",
    ["application/x-srt"] = "srt", ["text/x-srt"] = "srt",
    ["text/vtt"] = "vtt", ["text/webvtt"] = "vtt",
    ["text/html"] = "html", ["application/xhtml+xml"] = "html",
    ["application/json"] = "json", ["text/json"] = "json",
    ["text/plain"] = "text",
}

local EXTENSIONS = {
    srt = "srt", vtt = "vtt", html = "html", htm = "html", json = "json", txt = "text",
}

--- Lower is better: SRT and VTT, then HTML, JSON, plain text.
local RANK = { srt = 1, vtt = 1, html = 2, json = 3, text = 4 }

--- The format of a transcript, from its declared MIME type or else its URL's
-- extension. nil when it is neither.
function Transcript.kind(mime, url)
    if type(mime) == "string" then
        local base = Url.trim(mime:lower():match("^[^;]*") or "")
        if TYPES[base] then return TYPES[base] end
    end
    if type(url) == "string" then
        local path = url:gsub("[?#].*$", "")
        local extension = path:match("%.(%w+)$")
        if extension then return EXTENSIONS[extension:lower()] end
    end
    return nil
end

--- Chooses among a feed item's `<podcast:transcript>` candidates, each
-- { url =, type =, language =, rel = }. Returns the best one with its `kind`
-- set, or nil. Earlier wins a tie, which is the publisher's own order.
function Transcript.choose(candidates)
    local best, best_rank
    for _, candidate in ipairs(candidates or {}) do
        local url = candidate.url
        if type(url) == "string" and url:match("^https?://[^/%s]") then
            local kind = Transcript.kind(candidate.type, url)
            local rank = kind and RANK[kind]
            if rank and (not best_rank or rank < best_rank) then
                best, best_rank = {
                    url = url, type = candidate.type, kind = kind,
                    language = candidate.language,
                }, rank
            end
        end
    end
    return best
end

local utf8_char = Xml.utf8_encode

--- Cue text made safe to show: tags gone, entities decoded, valid UTF-8,
-- control characters and runs of spaces collapsed, length capped.
local function clean(text)
    if not text then return nil end
    -- Bounded before any pattern runs: the voice-span pattern below backtracks
    -- over a long unclosed span. Loose enough that text this module escaped
    -- ("&" is five bytes as "&amp;") still decodes to all it kept.
    local raw_cap = 6 * Transcript.MAX_CUE_BYTES
    if #text > raw_cap then text = text:sub(1, raw_cap) end
    -- WebVTT voice spans name the speaker: <v Alice>Hi</v> -> "Alice: Hi".
    text = text:gsub("<[vV][^%s<>]*%s+([^<>]+)>", "%1: ")
    text = text:gsub("<[^<>]*>", "")
    text = Xml.valid_utf8(Xml.decode_entities(text)):gsub("%c", " ")
    local words = {}
    for word in text:gmatch("%S+") do words[#words + 1] = word end
    text = table.concat(words, " ")
    if text == "" then return nil end
    if #text > Transcript.MAX_CUE_BYTES then
        local cut = Transcript.MAX_CUE_BYTES
        while cut > 1 and (text:byte(cut + 1) or 0) >= 0x80 and text:byte(cut + 1) < 0xC0 do
            cut = cut - 1
        end
        text = text:sub(1, cut) .. "…"
    end
    return text
end

Transcript.clean = clean

--- "01:02:03,456", "02:03.456", "1:02:03" or plain seconds "123.4" to seconds.
-- nil for anything else, or for anything past a hundred hours.
function Transcript.parse_time(text)
    if type(text) ~= "string" then return nil end
    text = Url.trim(text)
    local hours, minutes, seconds, fraction =
        text:match("^(%d%d?%d?):(%d%d?):(%d%d?)[,.](%d+)$")
    if not hours then hours, minutes, seconds = text:match("^(%d%d?%d?):(%d%d?):(%d%d?)$") end
    if not hours then
        minutes, seconds, fraction = text:match("^(%d%d?%d?%d?):(%d%d?)[,.](%d+)$")
        if not minutes then minutes, seconds = text:match("^(%d%d?%d?%d?):(%d%d?)$") end
        if minutes then hours = "0" end
    end
    local value
    if hours then
        if tonumber(seconds) >= 60 then return nil end
        value = tonumber(hours) * 3600 + tonumber(minutes) * 60 + tonumber(seconds)
            + (fraction and tonumber("0." .. fraction:sub(1, 3)) or 0)
    else
        local plain = text:match("^(%d%d?%d?%d?%d?%d?%.?%d*)$")
        if not plain or plain == "" or plain == "." then return nil end
        value = tonumber(plain)
    end
    if not value or value ~= value or value < 0 or value >= MAX_SECONDS then return nil end
    return value
end

--- Adds a cue, keeping the list bounded and its times sane. Returns false once
-- the list is full.
local function add_cue(cues, start, stop, text)
    text = clean(text)
    if not text or not start then return true end
    if #cues >= Transcript.MAX_CUES then return false end
    if not stop or stop < start then stop = start end
    cues[#cues + 1] = { start = start, stop = stop, text = text }
    return true
end

local TIMING = "^%s*([%d:,.]+)%s*%-%->%s*([%d:,.]+)"

--- SRT and WebVTT, which differ in nothing this needs: a timing line starts a
-- cue, the lines after it are its text, and a blank line ends it. Anything
-- outside a cue -- SRT's numbers, VTT's header, identifiers, NOTE and STYLE
-- blocks -- is skipped.
local function parse_captions(text)
    local cues = {}
    local open, start, stop, lines = false, nil, nil, nil
    local function close()
        if open then
            -- An SRT cue number that lost its blank line ends up as text.
            if #lines > 1 and lines[#lines]:match("^%s*%d+%s*$") then lines[#lines] = nil end
            add_cue(cues, start, stop, table.concat(lines, " "))
        end
        open = false
    end
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        local from, to = line:match(TIMING)
        if from then
            close()
            if #cues >= Transcript.MAX_CUES then break end
            start, stop = Transcript.parse_time(from), Transcript.parse_time(to)
            open, lines = start ~= nil, {}
        elseif not line:find("%S") then
            close()
        elseif open then
            lines[#lines + 1] = line
        end
    end
    close()
    return cues
end

--- A small, strict JSON decoder: enough for transcripts, bounded in depth, and
-- never raising. Returns the value, or nil and an error.
local function decode_json(text)
    local position = 1
    local length = #text
    local fail

    local function skip()
        position = text:find("[^ \t\r\n]", position) or (length + 1)
    end

    local value
    local function string_value()
        -- position is at the opening quote.
        local parts = {}
        position = position + 1
        while true do
            local stop = text:find('["\\%c]', position)
            if not stop then fail = "unterminated string" return nil end
            parts[#parts + 1] = text:sub(position, stop - 1)
            local char = text:sub(stop, stop)
            if char == '"' then
                position = stop + 1
                return table.concat(parts)
            elseif char == "\\" then
                local escape = text:sub(stop + 1, stop + 1)
                local simple = ({ ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b",
                    f = "\f", n = "\n", r = "\r", t = "\t" })[escape]
                if simple then
                    parts[#parts + 1] = simple
                    position = stop + 2
                elseif escape == "u" then
                    local hex = text:match("^%x%x%x%x", stop + 2)
                    if not hex then fail = "bad \\u escape" return nil end
                    local code = tonumber(hex, 16)
                    position = stop + 6
                    if code >= 0xD800 and code <= 0xDBFF then
                        local low = text:match("^\\u(%x%x%x%x)", position)
                        low = low and tonumber(low, 16)
                        if low and low >= 0xDC00 and low <= 0xDFFF then
                            code = 0x10000 + (code - 0xD800) * 0x400 + (low - 0xDC00)
                            position = position + 6
                        else
                            code = 0xFFFD
                        end
                    elseif code >= 0xDC00 and code <= 0xDFFF then
                        code = 0xFFFD
                    end
                    parts[#parts + 1] = utf8_char(code)
                else
                    fail = "bad escape" return nil
                end
            else
                fail = "control character in string" return nil
            end
        end
    end

    function value(depth)
        if depth > MAX_JSON_DEPTH then fail = "nested too deeply" return nil end
        skip()
        local char = text:sub(position, position)
        if char == "{" then
            local object = {}
            position = position + 1
            skip()
            if text:sub(position, position) == "}" then position = position + 1 return object end
            while true do
                skip()
                if text:sub(position, position) ~= '"' then fail = "expected a key" return nil end
                local key = string_value()
                if fail then return nil end
                skip()
                if text:sub(position, position) ~= ":" then fail = "expected :" return nil end
                position = position + 1
                local member = value(depth + 1)
                if fail then return nil end
                object[key] = member
                skip()
                local separator = text:sub(position, position)
                position = position + 1
                if separator == "}" then return object end
                if separator ~= "," then fail = "expected , or }" return nil end
            end
        elseif char == "[" then
            local array = {}
            position = position + 1
            skip()
            if text:sub(position, position) == "]" then position = position + 1 return array end
            while true do
                local element = value(depth + 1)
                if fail then return nil end
                array[#array + 1] = element
                skip()
                local separator = text:sub(position, position)
                position = position + 1
                if separator == "]" then return array end
                if separator ~= "," then fail = "expected , or ]" return nil end
            end
        elseif char == '"' then
            return string_value()
        elseif text:find("^true", position) then
            position = position + 4 return true
        elseif text:find("^false", position) then
            position = position + 5 return false
        elseif text:find("^null", position) then
            position = position + 4 return nil
        else
            local number = text:match("^-?%d+%.?%d*[eE]?[-+]?%d*", position)
            local parsed = number and tonumber(number)
            if not parsed or parsed ~= parsed or parsed == math.huge or parsed == -math.huge then
                fail = "unexpected " .. (char == "" and "end of input" or char) return nil
            end
            position = position + #number
            return parsed
        end
    end

    local result = value(1)
    if fail then return nil, fail end
    skip()
    if position <= length then return nil, "trailing data" end
    return result
end

Transcript.decode_json = decode_json

--- The Podcasting 2.0 JSON format: { segments = { { speaker, startTime,
-- endTime, body } } }. Segments are often single words; consecutive ones are
-- merged into a cue until the speaker changes, a sentence ends, the cue gets
-- long or the audio pauses.
local function parse_json(text)
    local data = decode_json(text)
    if type(data) ~= "table" or type(data.segments) ~= "table" then return nil end
    local cues = {}
    local current
    local function flush()
        if current then
            add_cue(cues, current.start, current.stop,
                (current.speaker and (current.speaker .. ": ") or "") .. table.concat(current.words, " "))
            current = nil
        end
    end
    for _, segment in ipairs(data.segments) do
        if #cues >= Transcript.MAX_CUES then break end
        if type(segment) == "table" and type(segment.body) == "string" then
            local start = tonumber(segment.startTime)
            local stop = tonumber(segment.endTime)
            if start and (start ~= start or start < 0 or start >= MAX_SECONDS) then start = nil end
            if stop and (stop ~= stop or stop < 0 or stop >= MAX_SECONDS) then stop = nil end
            local speaker = type(segment.speaker) == "string" and clean(segment.speaker) or nil
            if current and (speaker ~= current.speaker
                or (start and current.stop and start - current.stop > 1.5)
                or current.bytes > 200) then
                flush()
            end
            if start then
                if not current then
                    current = { start = start, stop = stop or start, speaker = speaker,
                        words = {}, bytes = 0 }
                end
                current.words[#current.words + 1] = segment.body
                current.bytes = current.bytes + #segment.body
                current.stop = math.max(current.stop, stop or start)
                if segment.body:match("[.?!]%s*$") then flush() end
            end
        end
    end
    flush()
    return cues
end

--- HTML. The Podcasting 2.0 shape is a `<cite>` speaker, a `<time>` and a
-- `<p>` per turn, and keeps its timings; anything else is plain text.
local function parse_html(text)
    local cues = {}
    local speaker, start
    local field, chunks
    local paragraphs = 0
    for event in Xml.events(text) do
        if event.type == "open" then
            local name = event.name
            if name == "cite" or name == "time" or name == "p" then
                field, chunks = name, {}
            elseif name == "br" and chunks then
                chunks[#chunks + 1] = " "
            end
        elseif event.type == "text" and chunks then
            chunks[#chunks + 1] = event.text
        elseif event.type == "close" and event.name == field then
            local value = table.concat(chunks)
            if field == "cite" then
                speaker = clean((value:gsub(":%s*$", "")))
            elseif field == "time" then
                start = Transcript.parse_time(value)
            else
                paragraphs = paragraphs + 1
                if start then
                    if not add_cue(cues, start, start,
                        (speaker and (speaker .. ": ") or "") .. value) then break end
                    start = nil
                end
            end
            field, chunks = nil, nil
        end
    end
    if #cues > 0 and #cues >= paragraphs / 2 then return cues end
    return nil
end

local function plain_text(text, is_html)
    if is_html then
        text = text:gsub("<br%s*/?>", "\n"):gsub("</[pP]>", "\n\n"):gsub("<[^<>]*>", "")
        text = Xml.decode_entities(text)
    end
    text = Xml.valid_utf8(text):gsub("\r\n?", "\n"):gsub("[%z\1-\8\11\12\14-\31\127]", " ")
    -- Collapse blank-line runs without a pattern that rescans each run.
    local lines, blank = {}, false
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
        local trimmed = Url.trim(line)
        if trimmed == "" then
            blank = #lines > 0
        else
            if blank then lines[#lines + 1] = "" end
            blank = false
            lines[#lines + 1] = trimmed
        end
    end
    local joined = table.concat(lines, "\n")
    return joined ~= "" and joined or nil
end

--- What a document looks like when its declared kind is missing or wrong.
local function sniff(text)
    local head = text:sub(1, 512)
    if head:match("^%s*WEBVTT") then return "vtt" end
    if head:find("%d+:%d%d[,.]%d+%s*%-%->") then return "srt" end
    if head:match("^%s*[{%[]") then return "json" end
    if head:match("^%s*<") then return "html" end
    return "text"
end

--- Parses a transcript. Returns { cues = list or nil, text = string or nil },
-- with `cues` set only for a timed transcript; or nil and an error.
function Transcript.parse(text, kind)
    if type(text) ~= "string" then return nil, "no transcript" end
    if #text > Transcript.MAX_BYTES then return nil, "transcript too large" end
    if text:sub(1, 3) == "\239\187\191" then text = text:sub(4) end
    text = text:gsub("\r\n?", "\n")
    local sniffed = sniff(text)
    -- A declared kind the content plainly contradicts loses to the content.
    if not kind or (sniffed ~= "text" and sniffed ~= kind
        and not (RANK[kind] == 1 and RANK[sniffed] == 1)) then
        kind = sniffed
    end

    local cues
    if kind == "srt" or kind == "vtt" then
        cues = parse_captions(text)
    elseif kind == "json" then
        cues = parse_json(text)
    elseif kind == "html" then
        cues = parse_html(text)
    end
    if cues and #cues > 0 then
        -- Out-of-order cues happen; a stable sort by start keeps ties in order.
        for index, cue in ipairs(cues) do cue.index = index end
        table.sort(cues, function(a, b)
            if a.start ~= b.start then return a.start < b.start end
            return a.index < b.index
        end)
        for _, cue in ipairs(cues) do cue.index = nil end
        return { cues = cues }
    end
    if kind == "json" then return nil, "not a transcript" end
    local plain = plain_text(text, kind == "html")
    if not plain then return nil, "empty transcript" end
    return { text = plain }
end

--- The index of the cue playing at `seconds`, or nil before the first. Keeps
-- showing a cue through a gap until the next one starts.
function Transcript.cue_at(cues, seconds)
    seconds = tonumber(seconds)
    if not cues or #cues == 0 or not seconds or seconds ~= seconds then return nil end
    if seconds < cues[1].start then return nil end
    local low, high = 1, #cues
    while low < high do
        local middle = math.floor((low + high + 1) / 2)
        if cues[middle].start <= seconds then low = middle else high = middle - 1 end
    end
    return low
end

local function vtt_time(seconds)
    local millis = math.floor(seconds * 1000 + 0.5)
    return string.format("%02d:%02d:%02d.%03d", math.floor(millis / 3600000),
        math.floor(millis / 60000) % 60, math.floor(millis / 1000) % 60, millis % 1000)
end

--- The file a parsed transcript is kept as: WebVTT with timings, plain text
-- without. Returns text, extension.
function Transcript.serialize(parsed)
    if parsed.cues then
        local parts = { "WEBVTT", "" }
        for _, cue in ipairs(parsed.cues) do
            parts[#parts + 1] = vtt_time(cue.start) .. " --> " .. vtt_time(cue.stop)
            -- Escaped as WebVTT requires, so text such as "<3 and >" is not
            -- read back as a tag (found by fuzzing). A cue's text is one line,
            -- and with ">" escaped it cannot hold a "-->" that starts a cue.
            parts[#parts + 1] = (cue.text:gsub("[&<>]", { ["&"] = "&amp;", ["<"] = "&lt;", [">"] = "&gt;" }))
            parts[#parts + 1] = ""
        end
        return table.concat(parts, "\n"), "vtt"
    end
    return parsed.text or "", "txt"
end

local function format_clock(seconds)
    seconds = math.floor(seconds)
    if seconds >= 3600 then
        return string.format("%d:%02d:%02d", math.floor(seconds / 3600),
            math.floor(seconds / 60) % 60, seconds % 60)
    end
    return string.format("%d:%02d", math.floor(seconds / 60), seconds % 60)
end

--- The transcript as one text for a viewer. Timed cues are joined into
-- paragraphs, each headed by its start time, broken where the speaker changes
-- or the audio pauses. Capped at MAX_DISPLAY_BYTES.
function Transcript.display_text(parsed)
    local out
    if parsed.cues then
        local paragraphs, current, bytes = {}, nil, 0
        local function speaker_of(text) return text:match("^([^:]+): ") end
        for _, cue in ipairs(parsed.cues) do
            local speaker = speaker_of(cue.text)
            if not current or (speaker and speaker ~= current.speaker)
                or cue.start - current.stop > 3 or current.bytes > 600 then
                current = { start = cue.start, stop = cue.stop, speaker = speaker, parts = {}, bytes = 0 }
                paragraphs[#paragraphs + 1] = current
            end
            current.parts[#current.parts + 1] = cue.text
            current.bytes = current.bytes + #cue.text
            current.stop = math.max(current.stop, cue.stop)
            bytes = bytes + #cue.text
            if bytes > Transcript.MAX_DISPLAY_BYTES then break end
        end
        local lines = {}
        for index, paragraph in ipairs(paragraphs) do
            lines[index] = "[" .. format_clock(paragraph.start) .. "] " .. table.concat(paragraph.parts, " ")
        end
        out = table.concat(lines, "\n\n")
    else
        out = parsed.text or ""
    end
    if #out > Transcript.MAX_DISPLAY_BYTES then
        local cut = Transcript.MAX_DISPLAY_BYTES
        while cut > 1 and (out:byte(cut + 1) or 0) >= 0x80 and out:byte(cut + 1) < 0xC0 do
            cut = cut - 1
        end
        out = out:sub(1, cut) .. "\n\n(Transcript cut short: it is too long to show whole.)"
    end
    return out
end

--- Reads a transcript file this module wrote (or any transcript file),
-- refusing one too large before reading it.
function Transcript.load(path)
    local handle, err = io.open(path, "rb")
    if not handle then return nil, tostring(err) end
    local size = handle:seek("end")
    if not size or size > Transcript.MAX_BYTES then
        handle:close()
        return nil, "transcript too large"
    end
    handle:seek("set", 0)
    local text = handle:read("*a")
    handle:close()
    return Transcript.parse(text, Transcript.kind(nil, path))
end

--- Downloads `transcript` (as chosen by Transcript.choose), parses it and
-- keeps it as `<stem>.vtt` or `<stem>.txt`. Returns the path, or nil and an
-- error. Never resumes: a transcript is small, and a stale partial one would
-- be appended to.
function Transcript.fetch(fetch, transcript, stem)
    local part = stem .. ".transcript.part"
    os.remove(part)
    local size, err = fetch:download(transcript.url, part, {
        max_bytes = Transcript.MAX_BYTES, timeout = 60,
    })
    if err then
        os.remove(part)
        return nil, err
    end
    if not size or size > Transcript.MAX_BYTES then
        os.remove(part)
        return nil, "transcript too large"
    end
    local handle = io.open(part, "rb")
    local text = handle and handle:read("*a")
    if handle then handle:close() end
    os.remove(part)
    local parsed, parse_err = Transcript.parse(text, transcript.kind)
    if not parsed then return nil, parse_err end
    local body, extension = Transcript.serialize(parsed)
    local path = stem .. "." .. extension
    local out = io.open(path, "wb")
    if not out then return nil, "cannot write " .. path end
    local ok = out:write(body)
    out:close()
    if not ok then
        os.remove(path)
        return nil, "cannot write " .. path
    end
    -- A transcript kept before under the other extension is now stale.
    os.remove(stem .. "." .. (extension == "vtt" and "txt" or "vtt"))
    return path
end

return Transcript

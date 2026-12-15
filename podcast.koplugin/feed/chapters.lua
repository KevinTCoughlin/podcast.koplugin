--[[--
Chapters: `<podcast:chapters>` (the Podcasting 2.0 JSON chapters format), and
the ID3v2 CHAP/CTOC frames many MP3s carry instead (feed/id3.lua).

Whichever the source, `Chapters.fetch` and `Chapters.keep` leave one file next
to the episode's audio, `<stem>.chapters.json`, written by this module in the
same JSON format with only what is used: each chapter's start and title. Now
playing reads that file back, so the publisher's document is parsed once, in
the download's subprocess.

A chapter list is a sorted list of { start = seconds, title = string or nil }.
Chapters marked `"toc": false` are hidden from navigation by the format's own
rules, so they are dropped. Publisher-supplied, so bounded throughout: the
download at MAX_BYTES, at most MAX_CHAPTERS chapters, titles at
MAX_TITLE_BYTES of valid UTF-8 without control characters, starts finite and
under a hundred hours, and two chapters never start at the same second.
]]

local Transcript = require("feed.transcript")
local Url = require("feed.url")
local Xml = require("feed.xml")

local Chapters = {}

Chapters.MAX_BYTES = 1024 * 1024
Chapters.MAX_CHAPTERS = 1000
Chapters.MAX_TITLE_BYTES = 200
local MAX_SECONDS = 100 * 3600

--- Picks a `<podcast:chapters url type>` to use: an http(s) URL whose type, if
-- given, is JSON. Returns { url, type } or nil.
function Chapters.choose(attrs)
    if type(attrs) ~= "table" then return nil end
    local url = attrs.url
    if type(url) ~= "string" or not url:match("^https?://[^/%s]") or #url > 4096 or url:find("[%c ]") then
        return nil
    end
    local mime = type(attrs.type) == "string" and attrs.type:lower() or nil
    if mime and not mime:find("json", 1, true) then return nil end
    return { url = url, type = attrs.type }
end

--- A title made safe to show, or nil when nothing is left of it.
local function clean_title(text)
    if type(text) ~= "string" then return nil end
    text = Xml.valid_utf8(text:sub(1, 4 * Chapters.MAX_TITLE_BYTES)):gsub("%c", " ")
    local words = {}
    for word in text:gmatch("%S+") do words[#words + 1] = word end
    text = table.concat(words, " ")
    if text == "" then return nil end
    if #text > Chapters.MAX_TITLE_BYTES then
        local cut = Chapters.MAX_TITLE_BYTES
        while cut > 1 and (text:byte(cut + 1) or 0) >= 0x80 and text:byte(cut + 1) < 0xC0 do
            cut = cut - 1
        end
        text = Url.trim(text:sub(1, cut))
    end
    return text
end

Chapters.clean_title = clean_title

--- Turns raw { start, title } pairs into a chapter list: bad starts dropped,
-- sorted (stably), one chapter per start, at most MAX_CHAPTERS. Returns the
-- list, or nil when nothing is left.
function Chapters.normalize(raw)
    local list = {}
    for index, item in ipairs(raw or {}) do
        local start = type(item) == "table" and item.start
        if type(start) == "number" and start == start and start >= 0 and start < MAX_SECONDS then
            list[#list + 1] = { start = start, title = clean_title(item.title), order = index }
        end
        -- Enough to fill the cap even after duplicates go; bounded either way.
        if #list >= 4 * Chapters.MAX_CHAPTERS then break end
    end
    table.sort(list, function(a, b)
        if a.start ~= b.start then return a.start < b.start end
        return a.order < b.order
    end)
    local out = {}
    for _, chapter in ipairs(list) do
        local previous = out[#out]
        -- Starts are compared to the millisecond, which is what is kept.
        if not previous or math.floor(chapter.start * 1000 + 0.5) > math.floor(previous.start * 1000 + 0.5) then
            out[#out + 1] = { start = chapter.start, title = chapter.title }
            if #out >= Chapters.MAX_CHAPTERS then break end
        end
    end
    if #out == 0 then return nil end
    return out
end

--- Parses the JSON chapters format. Returns a chapter list, or nil and an
-- error. Never raises.
function Chapters.parse_json(text)
    if type(text) ~= "string" then return nil, "no chapters" end
    if #text > Chapters.MAX_BYTES then return nil, "chapters too large" end
    if text:sub(1, 3) == "\239\187\191" then text = text:sub(4) end
    local data, err = Transcript.decode_json(text)
    if type(data) ~= "table" then return nil, err or "not a chapters document" end
    if type(data.chapters) ~= "table" then return nil, "no chapters in the document" end
    local raw = {}
    for _, chapter in ipairs(data.chapters) do
        if type(chapter) == "table" and chapter.toc ~= false then
            raw[#raw + 1] = { start = tonumber(chapter.startTime), title = chapter.title }
        end
        if #raw >= 4 * Chapters.MAX_CHAPTERS then break end
    end
    local list = Chapters.normalize(raw)
    if not list then return nil, "no usable chapters" end
    return list
end

local function json_string(text)
    return '"' .. text:gsub('[%c"\\]', function(char)
        if char == '"' then return '\\"' end
        if char == "\\" then return "\\\\" end
        return string.format("\\u%04x", char:byte())
    end) .. '"'
end

--- The JSON this module keeps beside the audio.
function Chapters.serialize(list)
    local parts = {}
    for index, chapter in ipairs(list) do
        -- Milliseconds are as fine as either source goes.
        local start = math.floor(chapter.start * 1000 + 0.5) / 1000
        local item = '{"startTime":' .. string.format("%.3f", start)
        if chapter.title then item = item .. ',"title":' .. json_string(chapter.title) end
        parts[index] = item .. "}"
    end
    return '{"version":"1.2.0","chapters":[' .. table.concat(parts, ",") .. "]}\n"
end

--- The index of the chapter playing at `seconds`, or nil before the first.
function Chapters.at(list, seconds)
    seconds = tonumber(seconds)
    if not list or #list == 0 or not seconds or seconds ~= seconds then return nil end
    if seconds < list[1].start then return nil end
    local low, high = 1, #list
    while low < high do
        local middle = math.floor((low + high + 1) / 2)
        if list[middle].start <= seconds then low = middle else high = middle - 1 end
    end
    return low
end

--- Where "previous chapter" goes from `seconds`: the start of the chapter
-- playing, unless that was under `grace` seconds ago (default 3), in which
-- case the one before. Returns seconds, or nil when there is nowhere to go.
function Chapters.previous_start(list, seconds, grace)
    local index = Chapters.at(list, seconds)
    if not index then return nil end
    if seconds - list[index].start >= (grace or 3) then return list[index].start end
    if index > 1 then return list[index - 1].start end
    return list[1].start
end

--- Where "next chapter" goes from `seconds`, or nil after the last start.
function Chapters.next_start(list, seconds)
    local index = Chapters.at(list, seconds)
    local next_index = index and index + 1 or 1
    local chapter = list and list[next_index]
    return chapter and chapter.start or nil
end

--- Reads a chapters file (this module's or a publisher's), refusing one too
-- large before reading it. Returns a list, or nil and an error.
function Chapters.load(path)
    local handle, err = io.open(path, "rb")
    if not handle then return nil, tostring(err) end
    local size = handle:seek("end")
    if not size or size > Chapters.MAX_BYTES then
        handle:close()
        return nil, "chapters too large"
    end
    handle:seek("set", 0)
    local text = handle:read("*a")
    handle:close()
    return Chapters.parse_json(text)
end

--- Writes `list` as `<stem>.chapters.json`. Returns the path, or nil and an
-- error.
function Chapters.keep(list, stem)
    local path = stem .. ".chapters.json"
    local out = io.open(path, "wb")
    if not out then return nil, "cannot write " .. path end
    local ok = out:write(Chapters.serialize(list))
    out:close()
    if not ok then
        os.remove(path)
        return nil, "cannot write " .. path
    end
    return path
end

--- Downloads `chapters` (as Chapters.choose picked it), parses it and keeps it
-- beside the audio. Returns the path, or nil and an error. Never resumes: the
-- file is small, and a stale partial one would be appended to.
function Chapters.fetch(fetch, chapters, stem)
    local part = stem .. ".chapters.part"
    os.remove(part)
    local size, err = fetch:download(chapters.url, part, { max_bytes = Chapters.MAX_BYTES, timeout = 60 })
    if err then
        os.remove(part)
        return nil, err
    end
    if not size or size > Chapters.MAX_BYTES then
        os.remove(part)
        return nil, "chapters too large"
    end
    local handle = io.open(part, "rb")
    local text = handle and handle:read("*a")
    if handle then handle:close() end
    os.remove(part)
    local list, parse_err = Chapters.parse_json(text)
    if not list then return nil, parse_err end
    return Chapters.keep(list, stem)
end

--- What a download does about chapters, after the audio is on disk at
-- `audio_path`: the feed's `<podcast:chapters>` when it has one, else the
-- audio's own ID3 chapter frames. Returns the kept path or nil. Failing to get
-- chapters never fails the download.
function Chapters.for_download(fetch, chapters, audio_path, stem)
    if chapters then
        local path = Chapters.fetch(fetch, chapters, stem)
        if path then return path end
    end
    local list = require("feed.id3").chapters_from_file(audio_path)
    if list then return (Chapters.keep(list, stem)) end
    return nil
end

return Chapters

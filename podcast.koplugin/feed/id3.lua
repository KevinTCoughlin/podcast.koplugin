--[[--
Chapter frames (CHAP and CTOC, the ID3v2 Chapter Frame Addendum) read from the
ID3v2 tag at the start of an MP3.

Only what chapters need: the tag header, the frame headers, and inside a CHAP
its start time and the title (TIT2) among its sub-frames. Every other frame is
skipped by seeking past it, which matters: a tag often carries cover art, and
chapter-heavy files carry a picture per chapter, so tags of tens of megabytes
exist. This reads at most MAX_FRAME_READ bytes of any one frame and
MAX_TOTAL_READ in all, looks at no more than MAX_FRAMES frame headers, and
otherwise reads only headers.

ID3v2.3 and v2.4 are read (v2.2 predates chapters). Compressed or encrypted
frames are skipped; per-frame unsynchronisation (v2.4) and the data length
indicator are handled; a v2.3 tag unsynchronised as a whole is read whole, and
only when it is under MAX_TOTAL_READ. When there is a CTOC, only the chapters
it lists are kept, as the addendum intends; without one, every CHAP is.
Titles come from TIT2 in any of the four ID3 text encodings.

Never raises: a broken tag gives nil, or whatever chapters were read before
the damage.
]]

local Chapters = require("feed.chapters")
local Opml = require("feed.opml")

local Id3 = {}

Id3.MAX_FRAMES = 4096
Id3.MAX_FRAME_READ = 64 * 1024
Id3.MAX_TOTAL_READ = 2 * 1024 * 1024
--- Element IDs are short strings; one of more than this is junk.
local MAX_ELEMENT_ID = 255

local function u32(bytes, at)
    local a, b, c, d = bytes:byte(at, at + 3)
    if not d then return nil end
    return ((a * 256 + b) * 256 + c) * 256 + d
end

--- A syncsafe integer: four bytes of seven bits. nil when a byte has its top
-- bit set, which a syncsafe integer never does.
local function syncsafe(bytes, at)
    local a, b, c, d = bytes:byte(at, at + 3)
    if not d or a >= 0x80 or b >= 0x80 or c >= 0x80 or d >= 0x80 then return nil end
    return ((a * 128 + b) * 128 + c) * 128 + d
end

local function unsynchronise(bytes)
    return (bytes:gsub("\255%z", "\255"))
end

--- The text of a text frame (TIT2 and the like): an encoding byte, then the
-- text, ended by a terminator or the frame.
function Id3.decode_text(body)
    if not body or #body < 1 then return nil end
    local encoding = body:byte(1)
    local text = body:sub(2)
    if encoding == 0 or encoding == 3 then
        text = text:match("^([^%z]*)")
        if encoding == 0 then text = Opml.from_latin1(text) end
        return text
    elseif encoding == 1 or encoding == 2 then
        -- Cut at the first two-byte NUL that is aligned to a code unit.
        local index = 1
        while index + 1 <= #text do
            if text:byte(index) == 0 and text:byte(index + 1) == 0 then break end
            index = index + 2
        end
        text = text:sub(1, index - 1)
        local little = false
        if encoding == 1 then
            local bom = text:sub(1, 2)
            if bom == "\255\254" then little, text = true, text:sub(3)
            elseif bom == "\254\255" then text = text:sub(3) end
        end
        return Opml.from_utf16(text, little)
    end
    return nil
end

--- Reads the frames in `bytes` from `at` to `stop` (exclusive), calling
-- `visit(id, body)` for each wanted one. Used for sub-frames inside CHAP and
-- CTOC, which are already in memory.
local function each_subframe(bytes, at, stop, major, visit)
    local count = 0
    while at + 10 <= stop and count < 64 do
        count = count + 1
        local id = bytes:sub(at, at + 3)
        if not id:match("^[A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9]$") then return end
        local size = major == 4 and syncsafe(bytes, at + 4) or u32(bytes, at + 4)
        if not size then return end
        local body_at = at + 10
        local available = math.min(size, stop - body_at)
        if available < 0 then return end
        visit(id, bytes:sub(body_at, body_at + available - 1), bytes:byte(at + 9) or 0)
        at = body_at + size
    end
end

local function frame_body(body, major, format_flags)
    -- v2.4: 0x40 grouping, 0x08 compression, 0x04 encryption, 0x02
    -- unsynchronisation, 0x01 data length indicator.
    if major == 4 then
        if format_flags % 16 >= 4 then return nil end
        if format_flags >= 0x40 and format_flags % 0x80 >= 0x40 then body = body:sub(2) end
        if format_flags % 2 == 1 then body = body:sub(5) end
        if format_flags % 4 >= 2 then body = unsynchronise(body) end
    else
        -- v2.3: 0x80 compression, 0x40 encryption, 0x20 grouping.
        if format_flags >= 0x40 then return nil end
        if format_flags >= 0x20 then body = body:sub(2) end
    end
    return body
end

local function element_id(body)
    local stop = body:find("\0", 1, true)
    if not stop or stop == 1 or stop > MAX_ELEMENT_ID + 1 then return nil end
    return body:sub(1, stop - 1), stop + 1
end

local function read_chap(body, major, chapters)
    local id, at = element_id(body)
    if not id or at + 15 > #body then return end
    local start_ms = u32(body, at)
    local chapter = { id = id, start = start_ms and start_ms / 1000 }
    each_subframe(body, at + 16, #body + 1, major, function(sub_id, sub_body, flags)
        if sub_id == "TIT2" and not chapter.title then
            sub_body = frame_body(sub_body, major, flags)
            chapter.title = sub_body and Id3.decode_text(sub_body)
        end
    end)
    chapters[#chapters + 1] = chapter
end

local function read_ctoc(body, listed)
    local id, at = element_id(body)
    if not id or at + 1 > #body then return end
    local count = body:byte(at + 1)
    at = at + 2
    for _ = 1, count do
        local stop = body:find("\0", at, true)
        if not stop then return end
        if stop > at and stop - at <= MAX_ELEMENT_ID then listed[body:sub(at, stop - 1)] = true end
        at = stop + 1
    end
end

--- Reads chapters through `read(offset, length)`, which returns up to `length`
-- bytes from zero-based `offset` (fewer at the end). Returns a chapter list
-- (see feed/chapters.lua), or nil.
function Id3.chapters(read)
    local header = read(0, 10)
    if not header or #header < 10 or header:sub(1, 3) ~= "ID3" then return nil end
    local major = header:byte(4)
    if major ~= 3 and major ~= 4 then return nil end
    local flags = header:byte(6)
    local tag_size = syncsafe(header, 7)
    if not tag_size or tag_size == 0 then return nil end
    local tag_end = 10 + tag_size
    local budget = Id3.MAX_TOTAL_READ

    local function take(offset, length)
        length = math.min(length, budget)
        if length <= 0 then return nil end
        local bytes = read(offset, length)
        if bytes then budget = budget - #bytes end
        return bytes
    end

    -- A v2.3 tag unsynchronised as a whole: its frame sizes count the bytes
    -- after undoing that, so it has to be read in one piece.
    if major == 3 and flags >= 0x80 then
        if tag_size > Id3.MAX_TOTAL_READ then return nil end
        local whole = take(10, tag_size)
        if not whole then return nil end
        local body = unsynchronise(whole)
        read = function(offset, length)
            if offset < 10 then return nil end
            return body:sub(offset - 9, offset - 10 + length)
        end
        tag_end = 10 + #body
        budget = Id3.MAX_TOTAL_READ
    end

    local at = 10
    if flags % 0x80 >= 0x40 then
        -- Extended header: v2.3 gives its size less the four size bytes,
        -- v2.4 its whole size, syncsafe.
        local size_bytes = read(10, 4)
        if not size_bytes or #size_bytes < 4 then return nil end
        if major == 4 then
            local size = syncsafe(size_bytes, 1)
            if not size or size < 6 then return nil end
            at = at + size
        else
            local size = u32(size_bytes, 1)
            if not size then return nil end
            at = at + 4 + size
        end
    end

    local chapters, listed, saw_toc = {}, {}, false
    local frames = 0
    while at + 10 <= tag_end and frames < Id3.MAX_FRAMES do
        frames = frames + 1
        local frame_header = read(at, 10)
        if not frame_header or #frame_header < 10 then break end
        local id = frame_header:sub(1, 4)
        -- Padding, or the end of what was written.
        if not id:match("^[A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9]$") then break end
        local size = major == 4 and syncsafe(frame_header, 5) or u32(frame_header, 5)
        if not size then break end
        local body_at = at + 10
        if body_at + size > tag_end then break end
        if (id == "CHAP" or id == "CTOC") and size > 0 then
            local body = take(body_at, math.min(size, Id3.MAX_FRAME_READ))
            if not body then break end
            body = frame_body(body, major, frame_header:byte(10))
            -- v2.4 says the tag flag means every frame is unsynchronised, and
            -- some writers set only that.
            if body and major == 4 and flags >= 0x80 and frame_header:byte(10) % 4 < 2 then
                body = unsynchronise(body)
            end
            if body then
                if id == "CHAP" then
                    read_chap(body, major, chapters)
                else
                    saw_toc = true
                    read_ctoc(body, listed)
                end
            end
            if #chapters >= Chapters.MAX_CHAPTERS * 4 then break end
        end
        at = body_at + size
    end

    local raw = {}
    for _, chapter in ipairs(chapters) do
        if not saw_toc or listed[chapter.id] then raw[#raw + 1] = chapter end
    end
    return Chapters.normalize(raw)
end

function Id3.chapters_from_string(bytes)
    return Id3.chapters(function(offset, length)
        if offset >= #bytes then return "" end
        return bytes:sub(offset + 1, offset + length)
    end)
end

--- Reads chapters from the MP3 at `path`. nil when there are none or the file
-- cannot be read.
function Id3.chapters_from_file(path)
    if type(path) ~= "string" then return nil end
    local handle = io.open(path, "rb")
    if not handle then return nil end
    local ok, list = pcall(Id3.chapters, function(offset, length)
        if not handle:seek("set", offset) then return nil end
        return handle:read(length) or ""
    end)
    handle:close()
    return ok and list or nil
end

return Id3

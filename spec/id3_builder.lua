--[[--
Builds ID3v2 tags with chapter frames, for the specs and the fuzz harness.

    Builder.tag{
        version = 3 or 4,
        chapters = { { id = "ch1", start = 0, stop = 1000, title = "Intro",
                       encoding = 0..3, picture = bytes } },
        toc = true | { "ch1", ... } | nil,   -- CTOC listing all, some, or none
        unsync = false,                      -- tag-level unsynchronisation
        extended = false,                    -- an extended header
        picture = bytes,                     -- an APIC frame before the chapters
        padding = 0,
    }
]]

local Builder = {}

local function u32(value)
    return string.char(math.floor(value / 16777216) % 256, math.floor(value / 65536) % 256,
        math.floor(value / 256) % 256, value % 256)
end

local function syncsafe(value)
    return string.char(math.floor(value / 2097152) % 128, math.floor(value / 16384) % 128,
        math.floor(value / 128) % 128, value % 128)
end

Builder.u32, Builder.syncsafe = u32, syncsafe

local function frame(version, id, body, flags)
    local size = version == 4 and syncsafe(#body) or u32(#body)
    return id .. size .. "\0" .. string.char(flags or 0) .. body
end

Builder.frame = frame

--- `text` (UTF-8, ASCII in practice for Latin-1) in ID3 encoding `encoding`.
function Builder.text(text, encoding)
    encoding = encoding or 3
    if encoding == 0 or encoding == 3 then return string.char(encoding) .. text .. "\0" end
    -- UTF-16 for ASCII text: each byte becomes a code unit.
    local units = {}
    for index = 1, #text do
        local byte = text:byte(index)
        units[index] = encoding == 2 and ("\0" .. string.char(byte)) or (string.char(byte) .. "\0")
    end
    local bom = encoding == 1 and "\255\254" or ""
    return string.char(encoding) .. bom .. table.concat(units) .. "\0\0"
end

function Builder.tag(opts)
    local version = opts.version or 3
    local frames = {}
    if opts.picture then
        frames[#frames + 1] = frame(version, "APIC", "\0image/jpeg\0\3\0" .. opts.picture)
    end
    frames[#frames + 1] = frame(version, "TIT2", Builder.text("Episode", 3))
    local ids = {}
    for index, chapter in ipairs(opts.chapters or {}) do
        local id = chapter.id or ("ch" .. index)
        ids[#ids + 1] = id
        local sub = ""
        if chapter.title then sub = frame(version, "TIT2", Builder.text(chapter.title, chapter.encoding)) end
        if chapter.picture then sub = sub .. frame(version, "APIC", "\0image/png\0\0\0" .. chapter.picture) end
        frames[#frames + 1] = frame(version, "CHAP", id .. "\0" .. u32(chapter.start or 0) ..
            u32(chapter.stop or 0) .. "\255\255\255\255\255\255\255\255" .. sub)
    end
    if opts.toc then
        local listed = opts.toc == true and ids or opts.toc
        frames[#frames + 1] = frame(version, "CTOC", "toc\0" .. "\3" .. string.char(#listed) ..
            table.concat(listed, "\0") .. "\0")
    end
    if opts.unsync and version == 4 then
        -- v2.4 unsynchronises frame by frame, and sizes count what is stored.
        for index, data in ipairs(frames) do
            local stored = data:sub(11):gsub("\255", "\255\0")
            frames[index] = data:sub(1, 4) .. syncsafe(#stored) .. data:sub(9, 10) .. stored
        end
    end
    local body = table.concat(frames) .. string.rep("\0", opts.padding or 0)
    local flags = 0
    if opts.extended then
        flags = flags + 0x40
        if version == 4 then
            body = syncsafe(6) .. "\1\0" .. body
        else
            body = u32(6) .. "\0\0\0\0\0\0" .. body
        end
    end
    if opts.unsync then
        flags = flags + 0x80
        if version == 3 then body = body:gsub("\255", "\255\0") end
    end
    return "ID3" .. string.char(version, 0, flags) .. syncsafe(#body) .. body
end

return Builder

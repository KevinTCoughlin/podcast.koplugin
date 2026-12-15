--[[--
JSON for the Audiobookshelf API.

Decoding is the transcript module's bounded decoder (feed/transcript.lua):
strict, depth-limited and never raising, which is what a reply from a server
on the network deserves. Encoding is only ever of the small request bodies
this plugin builds itself (a login, a progress update), so it handles
strings, finite numbers, booleans and tables of those, and nothing else.
]]

local Transcript = require("feed.transcript")

local Json = {}

--- Decodes `text`; returns the value, or nil and an error. Never raises.
function Json.decode(text)
    if type(text) ~= "string" then return nil, "not text" end
    return Transcript.decode_json(text)
end

local ESCAPES = { ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f",
    ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }

local function encode_string(text)
    return '"' .. text:gsub('[%c"\\]', function(char)
        return ESCAPES[char] or string.format("\\u%04x", char:byte())
    end) .. '"'
end

local encode

local function is_array(value)
    local count = 0
    for _ in pairs(value) do count = count + 1 end
    return count == #value and (count > 0 or getmetatable(value) == Json.array_mt)
end

--- Marks an empty table as an array, so it encodes as [] rather than {}.
Json.array_mt = {}
function Json.array(list) return setmetatable(list or {}, Json.array_mt) end

function encode(value, depth)
    depth = depth or 0
    if depth > 16 then error("nested too deeply", 0) end
    local kind = type(value)
    if kind == "string" then return encode_string(value) end
    if kind == "boolean" then return tostring(value) end
    if kind == "number" then
        if value ~= value or value == math.huge or value == -math.huge then
            error("not a finite number", 0)
        end
        if value == math.floor(value) and math.abs(value) < 2^53 then
            return string.format("%d", value)
        end
        return string.format("%.17g", value)
    end
    if kind == "table" then
        local parts = {}
        if is_array(value) then
            for index = 1, #value do parts[index] = encode(value[index], depth + 1) end
            return "[" .. table.concat(parts, ",") .. "]"
        end
        local keys = {}
        for key in pairs(value) do
            if type(key) ~= "string" then error("a key that is not a string", 0) end
            keys[#keys + 1] = key
        end
        -- Sorted, so a body is the same bytes every time (and in the specs).
        table.sort(keys)
        for index, key in ipairs(keys) do
            parts[index] = encode_string(key) .. ":" .. encode(value[key], depth + 1)
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end
    error("cannot encode a " .. kind, 0)
end

--- Encodes `value`; returns the text, or nil and an error.
function Json.encode(value)
    local ok, text = pcall(encode, value)
    if not ok then return nil, text end
    return text
end

return Json

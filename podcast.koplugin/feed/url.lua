--[[--
Resolves a URL reference against a base URL, per RFC 3986 section 5.2.

Feeds are allowed to use relative URLs -- for enclosures, links and artwork --
and they mean "relative to the feed's own URL", or to an Atom `xml:base` in
scope. A reader that hands `episodes/1.mp3` straight to the downloader has
nothing to download.

Why not `socket.url.absolute`: luasocket is not available where the test suite
runs (plain LuaJIT, no luarocks), and its resolver follows the older RFC 2396,
which disagrees with 3986 on cases such as a query-only reference (`?y`). Forty
lines of the RFC's own algorithm, tested against the RFC's own examples, is the
smaller dependency.
]]

local Url = {}

--- Splits a URL into scheme, authority, path, query and fragment. A component
-- that is absent is nil; one that is present but empty is "".
function Url.split(reference)
    local scheme, rest = reference:match("^(%a[%w+.%-]*):(.*)$")
    if not scheme then rest = reference end

    local fragment
    local hash = rest:find("#", 1, true)
    if hash then fragment, rest = rest:sub(hash + 1), rest:sub(1, hash - 1) end

    local query
    local question = rest:find("?", 1, true)
    if question then query, rest = rest:sub(question + 1), rest:sub(1, question - 1) end

    local authority
    if rest:sub(1, 2) == "//" then
        local slash = rest:find("/", 3, true)
        authority = rest:sub(3, (slash or #rest + 1) - 1)
        rest = slash and rest:sub(slash) or ""
    end
    return scheme, authority, rest, query, fragment
end

--- RFC 3986 5.2.4. Each output entry is one segment with its leading "/", so
-- "remove the last segment" is removing the last entry.
local function remove_dot_segments(path)
    local input, output = path, {}
    while input ~= "" do
        if input:sub(1, 3) == "../" then
            input = input:sub(4)
        elseif input:sub(1, 2) == "./" then
            input = input:sub(3)
        elseif input:sub(1, 3) == "/./" then
            input = input:sub(3)
        elseif input == "/." then
            input = "/"
        elseif input:sub(1, 4) == "/../" then
            input = input:sub(4)
            output[#output] = nil
        elseif input == "/.." then
            input = "/"
            output[#output] = nil
        elseif input == "." or input == ".." then
            input = ""
        else
            local segment = input:match("^/?[^/]*")
            output[#output + 1] = segment
            input = input:sub(#segment + 1)
        end
    end
    return table.concat(output)
end

local function merge(base_authority, base_path, path)
    if base_authority and base_path == "" then return "/" .. path end
    return (base_path:match("^(.*/)") or "") .. path
end

--- Returns `reference` resolved against `base`. Whitespace around the
-- reference is dropped, since feeds pad URLs with newlines often enough. If
-- the base is missing or itself relative, the reference is returned as is:
-- there is nothing better to resolve it against.
--- Strips surrounding whitespace. Not gsub("%s+$", ""): that restarts at each
-- character of an interior whitespace run, which is quadratic in its length.
local function trim(text)
    local first = text:find("%S")
    if not first then return "" end
    return text:sub(first, text:match(".*()%S"))
end

Url.trim = trim

function Url.resolve(base, reference)
    if not reference then return nil end
    reference = trim(reference)
    if not base or base == "" then return reference end

    local r_scheme, r_authority, r_path, r_query, r_fragment = Url.split(reference)
    local scheme, authority, path, query

    if r_scheme then
        scheme, authority, path, query = r_scheme, r_authority, remove_dot_segments(r_path), r_query
    else
        local b_scheme, b_authority, b_path, b_query = Url.split(base)
        if not b_scheme then return reference end
        scheme = b_scheme
        if r_authority then
            authority, path, query = r_authority, remove_dot_segments(r_path), r_query
        else
            authority = b_authority
            if r_path == "" then
                path = b_path
                query = r_query or b_query
            else
                if r_path:sub(1, 1) == "/" then
                    path = remove_dot_segments(r_path)
                else
                    path = remove_dot_segments(merge(b_authority, b_path, r_path))
                end
                query = r_query
            end
        end
    end

    return scheme .. ":"
        .. (authority and ("//" .. authority) or "")
        .. path
        .. (query and ("?" .. query) or "")
        .. (r_fragment and ("#" .. r_fragment) or "")
end

--- A path segment that reads like a credential rather than a name: twenty or
-- more letters, digits and underscores, with at least one of each of the
-- first two. Dated slugs such as `2026-12-episode-title` have separators and
-- are kept.
local function secret_segment(stem)
    return #stem >= 20 and not stem:find("[^%w_]") and stem:find("%d") ~= nil and stem:find("%a") ~= nil
end

local function uuid_segment(stem)
    return stem:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil
end

local ELLIPSIS = "\226\128\166"

local function redact_segment(segment)
    local stem, extension = segment:match("^(.-)(%.%w%w?%w?%w?%w?)$")
    if not stem then stem, extension = segment, "" end
    if secret_segment(stem) or uuid_segment(stem) then return ELLIPSIS .. extension end
    return segment
end

--- An address as it may be shown or logged: no user or password, no query
-- string (`?token=`, `?auth=`), no fragment, and no path segment that looks
-- like a key or a UUID. What is left still says which host and which file.
-- The same scheme as podr's `redactUrl`. Anything that is not an http(s)
-- address (a guid, an `abs:` id) is returned as it is.
function Url.redact(value)
    if type(value) ~= "string" or not value:lower():match("^https?://") then return value end
    local scheme, authority, path, query = Url.split(value)
    local host = (authority or ""):match("([^@]*)$"):lower()
    local segments = {}
    for segment in (path .. "/"):gmatch("([^/]*)/") do segments[#segments + 1] = redact_segment(segment) end
    return scheme:lower() .. "://" .. host .. table.concat(segments, "/")
        .. ((query and query ~= "") and ("?" .. ELLIPSIS) or "")
end

--- `text` with every http(s) address in it redacted (see Url.redact): for an
-- error message, which can quote the address that failed.
function Url.redact_text(text)
    if type(text) ~= "string" then return text end
    return (text:gsub("[Hh][Tt][Tt][Pp][Ss]?://[^%s\"'<>]+", Url.redact))
end

return Url

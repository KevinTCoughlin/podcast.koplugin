--[[--
HTTP for feeds and episode downloads.

Two operations with very different shapes, which is why this is not the same
module as a plain API client:

  * `get` pulls a feed into memory. Feeds are megabytes, which is fine.
  * `download` streams an episode to disk and **resumes**. Episodes are tens to
    hundreds of megabytes over an e-reader's Wi-Fi, which drops, and KOReader
    powers the radio down aggressively. Re-downloading 200 MB because the
    screen blanked at 90% is not acceptable, so every download is a Range
    request continuing whatever is already on disk.

Same two-implementation seam as the radio plugin's transport: curl for
development and CI, luasocket for on-device. Tests inject a fake.

`get` is a polite feed reader (https://kevincox.ca/2022/05/06/rss-feed-best-practices/):

  * **Conditional requests.** Pass the `etag` and `last_modified` a previous
    fetch returned, and an unchanged feed costs a 304 with no body instead of
    megabytes. That comes back as `nil, Fetch.NOT_MODIFIED, 304, info`.
  * **Redirects, and remembering them.** Both paths follow up to
    MAX_REDIRECTS hops. When every hop was permanent (301/308), `info.moved_to`
    is the new URL, and the caller should update the subscription so the old
    one can eventually be retired by its publisher.

  * **Cache-Control.** `info.max_age` is how many more seconds the response
    may be reused without asking again (max-age less Age; 0 for no-cache),
    and `info.no_store` is set when the server asked for it not to be kept.
    `net/feedcache.lua` is what acts on them.

The full return is `body, err, code, info`, with `info` holding `url` (where the
body actually came from), `moved_to`, `etag`, `last_modified`, `max_age` and
`no_store`.

`download` takes `opts.headers` for a server that wants a sign-in (an
Audiobookshelf token). Those headers are never put on a command line, and a
download that carries them does not follow redirects, so they are only ever
sent to the URL they were given for: luasocket gets them in memory, and curl
reads them from a file made mode 0600 and deleted when it exits.
]]

local Url = require("feed.url")

local Fetch = {}
Fetch.__index = Fetch

local DEFAULT_TIMEOUT = 30
local MAX_REDIRECTS = 10

--- The largest feed `get` takes into memory. Real feeds run to a few
-- megabytes; one that never ends, or a 500 MB file at a feed's address, was
-- read whole into a device with no swap.
Fetch.MAX_FEED_BYTES = 32 * 1024 * 1024

--- Distinct from every other error string, so callers can compare against it.
Fetch.NOT_MODIFIED = "not modified"

local REDIRECT_CODES = { [301] = true, [302] = true, [303] = true, [307] = true, [308] = true }
local PERMANENT_CODES = { [301] = true, [308] = true }

--- Header values go on a command line and into a request; a stored validator
-- with a line break in it must not be able to inject a header.
local function header_value(value)
    if value == nil then return nil end
    value = tostring(value):gsub("[\r\n]", "")
    if value == "" then return nil end
    return value
end

local function conditional_headers(headers, opts)
    headers["If-None-Match"] = header_value(opts.etag)
    headers["If-Modified-Since"] = header_value(opts.last_modified)
    return headers
end

--- The URL a redirect chain should be remembered as, or nil: only when every
-- hop was permanent, and the chain actually went somewhere else.
local function permanent_target(original, hops, final)
    if #hops == 0 or final == original then return nil end
    for _, code in ipairs(hops) do
        if not PERMANENT_CODES[code] then return nil end
    end
    return final
end

--- The common tail of both `get` implementations.
local function finish_get(code, body, info)
    if code == 304 then return nil, Fetch.NOT_MODIFIED, code, info end
    if code < 200 or code >= 300 then return nil, "HTTP " .. code, code, info end
    return body, nil, code, info
end

--- Reads the freshness a response grants from its Cache-Control and Age
-- headers. Returns max_age, no_store: max_age is seconds of reuse left (0 when
-- the response must be revalidated every time, nil when the header says
-- nothing about it). s-maxage is for shared caches and does not apply here.
function Fetch.parse_cache_control(value, age)
    if not value then return nil, false end
    value = tostring(value):lower()
    local max_age, no_cache, no_store
    for directive in value:gmatch("[^,]+") do
        directive = Url.trim(directive)
        local seconds = directive:match('^max%-age%s*=%s*"?(%d+)"?$')
        if seconds then
            max_age = tonumber(seconds)
        elseif directive:match("^no%-cache") then
            no_cache = true
        elseif directive == "no-store" then
            no_store = true
        end
    end
    -- no-cache wins over a max-age in the same header: reuse only after asking.
    if no_cache then max_age = 0 end
    age = tonumber(age)
    if max_age and age and age > 0 then max_age = math.max(0, max_age - age) end
    return max_age, no_store or false
end

--- The `info` fields that come straight from the final response's headers,
-- which both transports give as a table of lowercase names.
local function header_info(info, headers)
    info.etag = headers["etag"]
    info.last_modified = headers["last-modified"]
    info.max_age, info.no_store =
        Fetch.parse_cache_control(headers["cache-control"], headers["age"])
    return info
end

--- Parses `curl -D` output: one block per response, redirects included.
-- Returns a list of { code =, headers = { lowercase-name = value } }.
-- Interim 1xx responses are dropped; they say nothing about the result.
function Fetch.parse_header_dump(text)
    local responses = {}
    local current
    for line in ((text or "") .. "\n"):gmatch("([^\n]*)\n") do
        line = line:gsub("\r$", "")
        local code = line:match("^HTTP/[%d%.]+%s+(%d%d%d)")
        if code then
            current = { code = tonumber(code), headers = {} }
            if current.code >= 200 then responses[#responses + 1] = current end
        elseif current then
            local name, value = line:match("^([^:%s]+):(.*)$")
            if name then current.headers[name:lower()] = Url.trim(value) end
        end
    end
    return responses
end

local function shell_escape(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function file_size(path)
    local handle = io.open(path, "rb")
    if not handle then return 0 end
    local size = handle:seek("end") or 0
    handle:close()
    return size
end

--- Cuts the file at `path` back to `length` bytes, which is how an error page
-- that luasocket wrote after a partial download is taken out again. Where the
-- file cannot be truncated it is deleted, so the next attempt starts over
-- rather than resuming from the wrong bytes. Returns the size left.
local function truncate(path, length)
    if length <= 0 then
        os.remove(path)
        return 0
    end
    local ok, done = pcall(function()
        local ffi = require("ffi")
        if not pcall(require, "ffi/posix_h") then
            pcall(ffi.cdef, "int open(const char *, int, ...); int ftruncate(int, long); int close(int);")
        end
        local fd = ffi.C.open(path, 1)   -- O_WRONLY
        if fd < 0 then return false end
        local result = ffi.C.ftruncate(fd, length)
        ffi.C.close(fd)
        return result == 0
    end)
    if ok and done and file_size(path) == length then return length end
    os.remove(path)
    return 0
end

Fetch.truncate = truncate

local CurlFetch = {}
CurlFetch.__index = CurlFetch

local function parse_timeout(value, default, allow_zero)
    if value == nil then return default end
    if type(value) ~= "number" and type(value) ~= "string" then return nil end
    local n = tonumber(value)
    if not n or n ~= n or n == math.huge or n == -math.huge then return nil end
    if allow_zero then
        if n < 0 then return nil end
    elseif n <= 0 then
        return nil
    end
    return n
end

local function parse_max_bytes(value)
    if value == nil then return nil, true end
    if type(value) ~= "number" and type(value) ~= "string" then return nil, false end
    local n = tonumber(value)
    if not n or n ~= n or n <= 0 or n == math.huge then return nil, false end
    return math.floor(n), true
end

function CurlFetch:get(url, opts)
    opts = opts or {}
    local timeout = parse_timeout(opts.timeout, DEFAULT_TIMEOUT, false)
    if not timeout then return nil, "invalid timeout" end
    local temp = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-" .. tostring(math.random(1e9))
    local body_path, header_path = temp, temp .. ".headers"
    local parts = {
        "curl", "-sS", "-L", "--max-redirs", tostring(MAX_REDIRECTS),
        "--proto", "'=http,https'", "--proto-redir", "'=http,https'",
        "--max-time", tostring(timeout),
        "-A", shell_escape(self.user_agent),
        "-o", shell_escape(body_path),
        -- Every response's headers, redirects included: the hop codes are
        -- what says whether a move was permanent.
        "-D", shell_escape(header_path),
        "-w", "'%{http_code} %{url_effective}'",
        "--max-filesize", tostring(Fetch.MAX_FEED_BYTES),
    }
    for name, value in pairs(conditional_headers({}, opts)) do
        parts[#parts + 1] = "-H"
        parts[#parts + 1] = shell_escape(name .. ": " .. value)
    end
    parts[#parts + 1] = "--"
    parts[#parts + 1] = shell_escape(url)

    local pipe = io.popen(table.concat(parts, " ") .. " 2>/dev/null")
    if not pipe then
        os.remove(body_path)
        return nil, "cannot spawn curl"
    end
    local written = pipe:read("*a") or ""
    pipe:close()
    local code, final_url = written:match("^(%d+)%s*(%S*)")
    code = tonumber(code)

    -- --max-filesize only stops a response that says how long it is.
    local too_large = file_size(body_path) > Fetch.MAX_FEED_BYTES
    local handle = not too_large and io.open(body_path, "r")
    local body = handle and handle:read("*a") or nil
    if handle then handle:close() end
    os.remove(body_path)

    handle = io.open(header_path, "r")
    local responses = Fetch.parse_header_dump(handle and handle:read("*a"))
    if handle then handle:close() end
    os.remove(header_path)

    local last = responses[#responses] or { headers = {} }
    -- One that says it is too long is refused by curl before any of it is
    -- written, leaving no body and a 200.
    local length = tonumber(last.headers["content-length"])
    if too_large or (length and length > Fetch.MAX_FEED_BYTES) then return nil, "feed too large" end
    if not code or code == 0 then return nil, "request failed" end

    local hops = {}
    for index = 1, #responses - 1 do
        if REDIRECT_CODES[responses[index].code] then hops[#hops + 1] = responses[index].code end
    end
    if final_url == "" then final_url = url end
    return finish_get(code, body, header_info({
        url = final_url,
        moved_to = permanent_target(url, hops, final_url),
    }, last.headers))
end

--- The extra headers a download sends, checked: names of letters, digits
-- and dashes, values without control characters. nil when there are none;
-- false when one is unsafe.
local function extra_headers(headers)
    if type(headers) ~= "table" or next(headers) == nil then return nil end
    local out = {}
    for name, value in pairs(headers) do
        if type(name) ~= "string" or not name:match("^[%w%-]+$") or type(value) ~= "string"
            or value:find("%c") then
            return false
        end
        out[name] = value
    end
    return out
end

--- Streams `url` into `path`, continuing a partial file if one is there.
-- Returns bytes_now_on_disk, err. With `opts.max_bytes`, a file that grows
-- past it is deleted and the error is "file too large". `opts.headers` are
-- sent with the request (see the top of this file).
function CurlFetch:download(url, path, opts)
    opts = opts or {}
    local headers = extra_headers(opts.headers)
    if headers == false then return file_size(path), "unsafe request header" end
    local timeout = parse_timeout(opts.timeout, 0, true)
    if not timeout then return file_size(path), "invalid timeout" end
    local max_bytes, max_ok = parse_max_bytes(opts.max_bytes)
    if not max_ok then return file_size(path), "invalid max_bytes" end
    local already = file_size(path)

    local parts = {
        -- --fail: without it an error page (a 404, say) is saved as the
        -- episode and reported as a successful download.
        "curl", "-sS", "--fail",
        "--proto", "'=http,https'", "--proto-redir", "'=http,https'",
        "--max-time", tostring(timeout),   -- 0 = no overall limit
        "--connect-timeout", "20",
        -- Give up on a connection that has stalled below 1 KiB/s for 30 s
        -- rather than holding the Wi-Fi radio on indefinitely.
        "--speed-limit", "1024", "--speed-time", "30",
        "-A", shell_escape(self.user_agent),
        "-o", shell_escape(path),
    }
    if already > 0 then
        -- `-C -` asks curl to work out the resume offset itself; a server that
        -- ignores Range makes curl restart from zero, which is correct, if slow.
        parts[#parts + 1] = "-C"
        parts[#parts + 1] = "-"
    end
    if max_bytes then
        parts[#parts + 1] = "--max-filesize"
        parts[#parts + 1] = tostring(max_bytes)
    end
    local header_path
    if headers then
        -- `-H @file`: the values stay off the command line, in a file only
        -- this user can read, gone when curl is.
        local Http = require("abs.http")
        header_path = Http.private_dir() .. "/kopod-headers-" .. tostring(math.random(1e9))
        local lines = {}
        for name, value in pairs(headers) do lines[#lines + 1] = name .. ": " .. value end
        if not Http.write_private(header_path, table.concat(lines, "\n") .. "\n") then
            return already, "cannot write a private file"
        end
        parts[#parts + 1] = "-H"
        parts[#parts + 1] = shell_escape("@" .. header_path)
    else
        -- Redirects only without headers: a signed-in download must not
        -- carry its token to wherever a redirect points.
        parts[#parts + 1] = "-L"
    end
    parts[#parts + 1] = "--"
    parts[#parts + 1] = shell_escape(url)

    local ok = os.execute(table.concat(parts, " ") .. " >/dev/null 2>&1")
    if header_path then os.remove(header_path) end
    local size = file_size(path)
    -- Older curl only enforces --max-filesize against a Content-Length.
    if max_bytes and size > max_bytes then
        os.remove(path)
        return 0, "file too large"
    end

    local succeeded = (ok == true or ok == 0)
    if not succeeded then
        -- A partial file is kept on purpose: it is what the next attempt
        -- resumes from.
        if size > already then
            return size, "download interrupted (partial file kept)"
        end
        return size, "download failed"
    end
    if size == 0 then
        os.remove(path)
        return 0, "server returned an empty file"
    end
    return size, nil
end

--- The lowercase scheme when `url` is http or https with a non-empty host and
-- no control characters or whitespace, else nil.
local function http_scheme(url)
    if type(url) ~= "string" or url:find("[%c%s]") then return nil end
    local scheme, authority = url:match("^([Hh][Tt][Tt][Pp][Ss]?)://([^/?#]+)")
    if not scheme or not authority:match("^[^/%s?#:@]") then return nil end
    local hostport = authority:gsub("^.*@", "")
    local host = hostport:match("^(%[[%x:%.]+%])") or (hostport:sub(1, 1) ~= "[" and hostport:match("^([^:]+)"))
    if not host or host == "" then return nil end
    return scheme:lower()
end

local KoreaderFetch = {}
KoreaderFetch.__index = KoreaderFetch

function KoreaderFetch:get(url, opts)
    opts = opts or {}
    local timeout = parse_timeout(opts.timeout, DEFAULT_TIMEOUT, false)
    if not timeout then return nil, "invalid timeout" end
    local ltn12 = require("ltn12")
    local socketutil = require("socketutil")
    local headers = conditional_headers({ ["User-Agent"] = self.user_agent }, opts)

    -- Redirects are followed here rather than by luasocket, which cannot
    -- follow one across schemes -- and http -> https is the commonest
    -- redirect a feed has. It would also hide the hop codes we need.
    local current, hops, last_code = url, {}, nil
    socketutil:set_timeout(timeout, timeout)
    while true do
        local scheme = http_scheme(current)
        if not scheme then
            socketutil:reset_timeout()
            return nil, "unsupported protocol", last_code
        end
        local client = scheme == "https" and require("ssl.https") or require("socket.http")
        local sink = {}
        local table_sink, received, too_large = ltn12.sink.table(sink), 0, false
        local called_ok, ok, code, response_headers = pcall(client.request, {
            url = current,
            method = "GET",
            headers = headers,
            sink = function(chunk, err)
                if chunk then
                    received = received + #chunk
                    if received > Fetch.MAX_FEED_BYTES then
                        too_large = true
                        return nil, "feed too large"
                    end
                end
                return table_sink(chunk, err)
            end,
            redirect = false,
        })
        if not called_ok then
            socketutil:reset_timeout()
            return nil, tostring(ok or "request failed")
        end
        if too_large then
            socketutil:reset_timeout()
            return nil, "feed too large"
        end
        if not ok then
            socketutil:reset_timeout()
            return nil, tostring(code or "request failed")
        end
        code = tonumber(code)
        response_headers = response_headers or {}

        local location = REDIRECT_CODES[code] and type(response_headers) == "table"
            and response_headers["location"]
        if type(location) == "string" and location:find("%S") then
            if #hops >= MAX_REDIRECTS then
                socketutil:reset_timeout()
                return nil, "too many redirects", code
            end
            hops[#hops + 1] = code
            last_code = code
            current = Url.resolve(current, location)
        else
            socketutil:reset_timeout()
            if not code then return nil, "HTTP " .. tostring(code) end
            return finish_get(code, table.concat(sink), header_info({
                url = current,
                moved_to = permanent_target(url, hops, current),
            }, response_headers))
        end
    end
end

function KoreaderFetch:download(url, path, opts)
    opts = opts or {}
    local scheme = http_scheme(url)
    if not scheme then return file_size(path), "unsupported protocol" end
    local extra = extra_headers(opts.headers)
    if extra == false then return file_size(path), "unsafe request header" end
    local timeout = parse_timeout(opts.timeout, DEFAULT_TIMEOUT, false)
    if not timeout then return file_size(path), "invalid timeout" end
    local max_bytes, max_ok = parse_max_bytes(opts.max_bytes)
    if not max_ok then return file_size(path), "invalid max_bytes" end
    local socketutil = require("socketutil")
    local client = scheme == "https" and require("ssl.https") or require("socket.http")

    local already = file_size(path)
    local headers = { ["User-Agent"] = self.user_agent }
    for name, value in pairs(extra or {}) do headers[name] = value end
    if already > 0 then
        headers["Range"] = string.format("bytes=%d-", already)
    end

    -- Appending only makes sense if the server honours the Range request; a
    -- 200 instead of a 206 means it sent the whole body and we must overwrite.
    local mode = (already > 0) and "ab" or "wb"
    local handle, open_err = io.open(path, mode)
    if not handle then return already, tostring(open_err) end

    -- Not ltn12.sink.file, which ignores what closing the file says: a full
    -- disk often shows only when the last buffer is flushed, and the
    -- download was reported complete with the end of the file missing.
    local write_error
    local function file_sink(chunk)
        if io.type(handle) ~= "file" then return nil, write_error or "file closed" end
        if chunk == nil then
            local closed, close_err = handle:close()
            if not closed then write_error = tostring(close_err or "cannot write the file") end
            return 1
        end
        local written, err = handle:write(chunk)
        if not written then
            write_error = tostring(err or "cannot write the file")
            return nil, write_error
        end
        return 1
    end
    local sink = file_sink
    local too_large = false
    if max_bytes then
        -- Stops the transfer, rather than filling the disk, once a response
        -- outgrows what the caller will accept.
        local written, file_sink = already, sink
        sink = function(chunk, err)
            if chunk then
                written = written + #chunk
                if written > max_bytes then
                    too_large = true
                    file_sink(nil)
                    return nil, "file too large"
                end
            end
            return file_sink(chunk, err)
        end
    end

    local redirect
    if extra then redirect = false end
    socketutil:set_timeout(timeout, timeout)
    local called_ok, ok, code, response_headers = pcall(client.request, {
        url = url,
        method = "GET",
        headers = headers,
        sink = sink,
        -- luasocket resends every header to a redirect's target, a sign-in
        -- included; with one, a redirect is an error instead.
        redirect = redirect,
    })
    socketutil:reset_timeout()
    -- An error part way leaves the sink unclosed.
    if io.type(handle) == "file" then
        local closed, close_err = handle:close()
        if not closed and not write_error then write_error = tostring(close_err or "cannot write the file") end
    end
    if not called_ok then
        return file_size(path), tostring(ok or "request failed")
    end

    if too_large then
        os.remove(path)
        return 0, "file too large"
    end
    if write_error then
        -- What did reach the disk is the start of the file, and is kept to
        -- resume from once there is room.
        return file_size(path), "cannot write the file: " .. write_error
    end
    code = tonumber(code)
    if not ok then
        local size = file_size(path)
        if size > already then return size, "download interrupted (partial file kept)" end
        return size, tostring(code or "request failed")
    end

    if already > 0 and code == 416 then
        -- Nothing left to send: the whole file is already here, which is
        -- where a download cut off after its last byte (or killed before it
        -- was recorded) resumes. curl reads it the same way. Every attempt
        -- used to fail with "HTTP 416", until the queue gave up on it. When
        -- the server's length disagrees, what is here is not that file.
        local size = truncate(path, already)
        local range = type(response_headers) == "table" and response_headers["content-range"]
        local total = type(range) == "string" and tonumber(range:match("^%s*bytes%s+%*/(%d+)"))
        if size == already and (not total or total == already) then return size, nil end
        os.remove(path)
        return 0, "HTTP 416; retry from the beginning"
    end

    if already > 0 and code == 200 then
        -- Range was ignored: what is on disk now is the full body written after
        -- the stale prefix, so it is garbage. Start over.
        os.remove(path)
        return 0, "server ignored Range; retry from the beginning"
    end
    if code ~= 200 and code ~= 206 then
        -- luasocket wrote the error page into the file too. Take it out, or
        -- the next attempt resumes after it and the episode is corrupt (and
        -- the download queue would count the page as progress).
        return truncate(path, already), "HTTP " .. tostring(code)
    end
    local size = file_size(path)
    if size == 0 then
        os.remove(path)
        return 0, "server returned an empty file"
    end
    return size, nil
end

--- `kind` is "auto", "curl", "koreader", or a table implementing get/download.
function Fetch.new(kind, opts)
    opts = opts or {}
    local user_agent = opts.user_agent or "podcast.koplugin/0.1.0"
    if type(kind) == "table" then return kind end

    if kind == nil or kind == "auto" then
        kind = pcall(require, "socketutil") and "koreader" or "curl"
    end
    if kind == "koreader" then
        return setmetatable({ user_agent = user_agent, kind = "koreader" }, KoreaderFetch)
    end
    return setmetatable({ user_agent = user_agent, kind = "curl" }, CurlFetch)
end

Fetch.file_size = file_size

return Fetch

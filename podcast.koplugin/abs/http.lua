--[[--
HTTP for the Audiobookshelf API: small JSON requests that carry a token.

net/fetch.lua is for feeds and episodes, which are public. These requests
carry a bearer token or, once, a password, so this layer has one rule the
other does not: **no secret reaches a command line, a log or a file anyone
else can read.**

  * **On device** (KOReader's luasocket and luasec) the headers and body stay
    in this process's memory.
  * **Under curl** (the CLI harness and the specs' fallback) the whole request
    -- URL, method, headers, body -- goes in a curl config file read with
    `-K`, created mode 0600 before a byte is written, and deleted as soon as
    curl exits. `ps` shows `curl -K /run/user/…/kopod-abs-….curl` and nothing
    else. The response body comes back through a file made the same way.
  * **Redirects are not followed.** An API answering with a redirect is
    usually a reverse proxy sending http to https, and following it would send
    the Authorization header wherever the Location points. The caller gets
    the 3xx and says so.
  * **Bounded.** A response bigger than `max_bytes` (default MAX_BODY_BYTES)
    is an error, not something to decode.

`request(spec)` takes { method, url, headers, body, timeout, max_bytes } and
returns `code, body, err`: `code` is nil when no response came back at all.
Error strings never include a header value.
]]

local Http = {}
Http.__index = Http

Http.MAX_BODY_BYTES = 8 * 1024 * 1024
Http.DEFAULT_TIMEOUT = 20

local function shell_escape(text)
    return "'" .. tostring(text):gsub("'", "'\\''") .. "'"
end

Http.shell_escape = shell_escape

--- A directory only this user can read, where there is one: the runtime
-- directory (tmpfs, mode 0700, gone at logout), else TMPDIR, else /tmp.
function Http.private_dir()
    for _, name in ipairs({ "XDG_RUNTIME_DIR", "TMPDIR" }) do
        local dir = os.getenv(name)
        if dir and dir ~= "" then return (dir:gsub("/+$", "")) end
    end
    return "/tmp"
end

--- Writes `text` to `path`, readable and writable by this user only. The file
-- is created empty under umask 077 first and then filled, so it is never
-- readable by anyone else, not even for a moment. Returns true, or false.
-- (On a FAT partition, as a Kobo's user storage is, there are no modes.)
--
-- Whatever is already at `path` is removed first and the new file is made
-- with noclobber (O_EXCL), so a file left there with a looser mode, or put
-- there by someone else, is never written into, and a link there is never
-- followed. Another user's file in a shared /tmp cannot be removed, and then
-- this fails rather than write into it. What is there afterwards must be a
-- plain file, not a link or a pipe raced in between the two: noclobber still
-- opens one of those, and io.open would follow it.
function Http.write_private(path, text)
    local quoted = shell_escape(path)
    local made = os.execute("(umask 077 && rm -f -- " .. quoted .. " && set -C && : > " .. quoted
        .. " && [ -f " .. quoted .. " ] && [ ! -L " .. quoted .. " ]) 2>/dev/null")
    -- 0 from LuaJIT and Lua 5.1 (KOReader's), true from 5.2 and later.
    if made ~= true and made ~= 0 then return false end
    local handle = io.open(path, "wb")
    if not handle then return false end
    local ok = handle:write(text)
    handle:close()
    if not ok then
        os.remove(path)
        return false
    end
    return true
end

--- A header value is safe to send when it has no control characters, so it
-- cannot end the line and start another header.
function Http.safe_header(name, value)
    return type(name) == "string" and name:match("^[%w%-]+$") ~= nil
        and type(value) == "string" and not value:find("%c")
end

--- The headers that may be sent, or nil and an error naming the bad one.
local function checked_headers(headers)
    local out = {}
    for name, value in pairs(headers or {}) do
        if not Http.safe_header(name, value) then return nil, "unsafe header " .. tostring(name) end
        out[name] = value
    end
    return out
end

Http.checked_headers = checked_headers

local function valid_url(url)
    return type(url) == "string" and url:match("^https?://[^/%s?#:@]") ~= nil and not url:find("[%c%s]")
end

-- curl -------------------------------------------------------------------------

--- A value in a curl config file: double-quoted, with backslash and quote
-- escaped (curl undoes exactly these).
local function curl_quote(text)
    return '"' .. tostring(text):gsub('[\\"]', "\\%0") .. '"'
end

local Curl = setmetatable({}, Http)
Curl.__index = Curl

function Curl:request(spec)
    if not valid_url(spec.url) then return nil, nil, "not an http(s) URL" end
    local headers, header_err = checked_headers(spec.headers)
    if not headers then return nil, nil, header_err end
    local max_bytes = spec.max_bytes or Http.MAX_BODY_BYTES

    local base = Http.private_dir() .. "/kopod-abs-" .. tostring(math.random(1e9)) .. "-" .. tostring(os.time())
    local config_path, out_path = base .. ".curl", base .. ".out"
    local lines = {
        "silent",
        -- http and https only, including for anything curl might be told by a
        -- redirect (which it is not told to follow).
        'proto = "=http,https"',
        "url = " .. curl_quote(spec.url),
        "request = " .. curl_quote(spec.method or "GET"),
        "max-time = " .. tostring(math.floor(spec.timeout or Http.DEFAULT_TIMEOUT)),
        "connect-timeout = 15",
        "max-filesize = " .. tostring(math.floor(max_bytes)),
        "output = " .. curl_quote(out_path),
        'write-out = "%{http_code}"',
        "header = " .. curl_quote("User-Agent: " .. (self.user_agent or "podcast.koplugin")),
    }
    for name, value in pairs(headers) do
        lines[#lines + 1] = "header = " .. curl_quote(name .. ": " .. value)
    end
    if spec.body then lines[#lines + 1] = "data-binary = " .. curl_quote(spec.body) end
    if not Http.write_private(config_path, table.concat(lines, "\n") .. "\n") then
        return nil, nil, "cannot write a private file in " .. Http.private_dir()
    end
    -- The body file is made private before curl writes into it; if it cannot
    -- be, curl must not write the reply (tokens, after a sign-in) anywhere else.
    if not Http.write_private(out_path, "") then
        os.remove(config_path)
        return nil, nil, "cannot write a private file in " .. Http.private_dir()
    end

    local pipe = io.popen("curl -K " .. shell_escape(config_path) .. " 2>/dev/null; echo \" $?\"")
    local written = pipe and pipe:read("*a") or ""
    if pipe then pipe:close() end
    os.remove(config_path)

    local handle = io.open(out_path, "rb")
    local body = handle and handle:read("*a") or ""
    if handle then handle:close() end
    os.remove(out_path)

    local code, status = written:match("^(%d+)%s+(%d+)")
    code, status = tonumber(code), tonumber(status)
    if status == 63 or #body > max_bytes then return nil, nil, "response too large" end
    if not code or code == 0 then
        return nil, nil, status == 28 and "timed out" or "no response from the server"
    end
    return code, body
end

-- KOReader (luasocket, luasec) ---------------------------------------------------

local Socket = setmetatable({}, Http)
Socket.__index = Socket

-- luasocket's table form returns `1, code, headers, status`, which pcall
-- shifts by one: wrap it so Socket:request sees the code itself.
local function socket_request(client, params)
    local one, code = client.request(params)
    if not one then return nil, code end
    return code
end

function Socket:request(spec)
    if not valid_url(spec.url) then return nil, nil, "not an http(s) URL" end
    local headers, header_err = checked_headers(spec.headers)
    if not headers then return nil, nil, header_err end
    local ltn12 = require("ltn12")
    local socketutil = require("socketutil")
    local client = spec.url:match("^https:") and require("ssl.https") or require("socket.http")
    local max_bytes = spec.max_bytes or Http.MAX_BODY_BYTES

    headers["User-Agent"] = self.user_agent or "podcast.koplugin"
    local source
    if spec.body then
        headers["Content-Length"] = tostring(#spec.body)
        source = ltn12.source.string(spec.body)
    end
    local chunks, size, too_large = {}, 0, false
    local function sink(chunk)
        if chunk then
            size = size + #chunk
            if size > max_bytes then
                too_large = true
                return nil, "response too large"
            end
            chunks[#chunks + 1] = chunk
        end
        return 1
    end

    local timeout = spec.timeout or Http.DEFAULT_TIMEOUT
    socketutil:set_timeout(timeout, timeout)
    local ok, code, err = pcall(socket_request, client, {
        url = spec.url,
        method = spec.method or "GET",
        headers = headers,
        source = source,
        sink = sink,
        redirect = false,
    })
    socketutil:reset_timeout()
    if too_large then return nil, nil, "response too large" end
    code = ok and tonumber(code) or nil
    if not code then
        -- luasocket's message ("connection refused", "timeout") names no header.
        return nil, nil, ok and tostring(err or "no response from the server") or "request failed"
    end
    return code, table.concat(chunks)
end

--- `kind` is "auto", "curl", "koreader", or a table with a `request` method
-- (the specs' fake server).
function Http.new(kind, opts)
    opts = opts or {}
    if type(kind) == "table" then return kind end
    if kind == nil or kind == "auto" then
        kind = pcall(require, "socketutil") and "koreader" or "curl"
    end
    local impl = kind == "koreader" and Socket or Curl
    return setmetatable({ kind = kind == "koreader" and "koreader" or "curl", user_agent = opts.user_agent }, impl)
end

return Http

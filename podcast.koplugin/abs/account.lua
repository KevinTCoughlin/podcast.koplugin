--[[--
The Audiobookshelf account: which server, who is signed in, and the tokens.

**The password is never stored.** Signing in sends it once, in a POST body,
and keeps what the server gives back: an access token (an hour by default on
Audiobookshelf 2.26 and later) and a refresh token (30 days, replaced on
every refresh). A server too old to hand out refresh tokens gives a single
token that does not expire, and that is kept instead.

The tokens live in their own file, `podcast-abs.lua` beside the library in
KOReader's settings folder (`abs.lua` in $KOPOD_HOME under the CLI), written
mode 0600 -- never in the library file, whose queue and state are read and
written far more often, and never in a log. On a Kobo the settings folder is
on the FAT user partition, where modes do not exist: anyone who mounts the
device over USB can read the file, as they can KOReader's other saved
sign-ins. Signing out deletes the tokens, and tells the server to end the
session.

Server URLs: https anywhere; plain http only for an address on the local
network (a private, link-local, loopback or tailnet address, or a name such
as `nas`, `nas.local` or `nas.lan`), and the UI warns before using one. The
address is judged as typed; this is a guard against a mistake, not a
resolver.
]]

local Account = {}
Account.__index = Account

--- Refresh the access token when it has less than this left.
Account.REFRESH_MARGIN = 300

local function default_path()
    local ok, DataStorage = pcall(require, "datastorage")
    if ok then return DataStorage:getSettingsDir() .. "/podcast-abs.lua" end
    return (os.getenv("KOPOD_HOME") or (os.getenv("HOME") or ".") .. "/.kopod") .. "/abs.lua"
end

--- A token as Audiobookshelf issues them (a JWT), and nothing that could
-- break a header or a config file.
function Account.valid_token(token)
    return type(token) == "string" and #token >= 8 and #token <= 4096
        and token:match("^[%w%-_%.=+/]+$") ~= nil
end

-- Hosts --------------------------------------------------------------------------

-- A dotted quad as written canonically: four decimal parts, no leading zeros.
local function ipv4(host)
    local a, b, c, d = host:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
    if not a then return nil end
    local parts = { tonumber(a), tonumber(b), tonumber(c), tonumber(d) }
    for index, part in ipairs({ a, b, c, d }) do
        if parts[index] > 255 or (#part > 1 and part:sub(1, 1) == "0") then return nil end
    end
    return parts
end

-- Whether every dot-separated label of `host` is a number, decimal or 0x hex:
-- what curl and the system resolver (inet_aton) read as an IPv4 address in
-- one of its other forms, where "010" is octal 8 and "0x08080808" is
-- 8.8.8.8. Such a host is only judged as a canonical dotted quad. A name
-- with any other label ("1password.lan", "0xcafe.local") is a name.
local function numeric_host(host)
    -- A trailing dot ends a name without changing it: "10.0.0.1." is numeric.
    host = host:gsub("%.$", "")
    for label in (host .. "."):gmatch("([^.]*)%.") do
        if not (label:match("^%d+$") or label:match("^0[xX]%x*$")) then return false end
    end
    return true
end

local function lan_ipv4(parts)
    local a, b = parts[1], parts[2]
    return a == 10 or a == 127 or (a == 172 and b >= 16 and b <= 31) or (a == 192 and b == 168)
        or (a == 169 and b == 254) or (a == 100 and b >= 64 and b <= 127)
end

local LAN_SUFFIXES = { ".local", ".lan", ".home", ".home.arpa", ".internal", ".localdomain", ".ts.net" }

--- Whether `host` (as in a URL: lower case, IPv6 in brackets) names
-- something on the local network: loopback, a private or link-local address,
-- a tailnet address (100.64/10, Tailscale, which encrypts anyway), a name with
-- no dots, or a local-only suffix.
function Account.is_lan_host(host)
    if type(host) ~= "string" or host == "" then return false end
    host = host:lower()
    local v4 = ipv4(host)
    if v4 then return lan_ipv4(v4) end
    local v6 = host:match("^%[([%x:%.]+)%]$")
    if v6 then
        -- An IPv4-mapped address is that IPv4 address.
        local mapped = v6:match("^::ffff:(%d+%.%d+%.%d+%.%d+)$")
        if mapped then
            v4 = ipv4(mapped)
            return v4 ~= nil and lan_ipv4(v4)
        end
        return v6 == "::1" or v6:match("^fe[89ab]%x:") ~= nil or v6:match("^f[cd]%x%x:") ~= nil
    end
    if numeric_host(host) then return false end
    if host == "localhost" or not host:find(".", 1, true) then return true end
    for _, suffix in ipairs(LAN_SUFFIXES) do
        if host:sub(-#suffix) == suffix then return true end
    end
    return false
end

--- Normalizes a server address as typed. Returns url, host, insecure: the
-- URL without a trailing slash, its host, and whether it is plain http (only
-- ever on the local network). Or nil and why: "empty", "invalid",
-- "insecure" (http to a host outside the local network).
--
-- No scheme means https, except for a local address, where it means http
-- (Audiobookshelf's own default is http on port 13378).
function Account.normalize_server(text)
    if type(text) ~= "string" then return nil, "empty" end
    text = text:gsub("^%s+", ""):gsub("%s+$", "")
    if text == "" then return nil, "empty" end
    if #text > 2048 or text:find("[%c%s]") then return nil, "invalid" end
    local scheme, rest = text:match("^(%a[%w+.%-]*)://(.*)$")
    if not scheme then rest = text end
    local authority, path = rest:match("^([^/?#]*)(.*)$")
    if not authority or authority == "" or authority:find("@", 1, true) then return nil, "invalid" end
    -- A path of URL path characters only (no quotes, brackets or spaces).
    if not path:match("^[%w%-%._~!$&()*+,;=:@/%%]*$") then return nil, "invalid" end
    local host, port
    if authority:sub(1, 1) == "[" then
        host, port = authority:match("^(%[[%x:%.]+%])(.*)$")
        if not host or (not host:find("%x") and host ~= "[::]") then return nil, "invalid" end
    else
        host, port = authority:match("^([^:]+)(.*)$")
        if not host or not host:match("^[%w%-%.]+$") then return nil, "invalid" end
    end
    if port ~= "" then
        local number = port:match("^:(%d+)$")
        if not number or tonumber(number) < 1 or tonumber(number) > 65535 then return nil, "invalid" end
    end
    host = host:lower()
    if not scheme then
        scheme = Account.is_lan_host(host) and "http" or "https"
    end
    scheme = scheme:lower()
    if scheme ~= "http" and scheme ~= "https" then return nil, "invalid" end
    if scheme == "http" and not Account.is_lan_host(host) then return nil, "insecure" end
    path = path:gsub("/+$", "")
    return scheme .. "://" .. host .. port .. path, host, scheme == "http"
end

--- "https://host:port" of a URL, lower-cased, or nil.
function Account.origin(url)
    if type(url) ~= "string" then return nil end
    local scheme, authority = url:match("^(https?)://([^/?#]+)")
    if not scheme then return nil end
    return scheme:lower() .. "://" .. authority:lower()
end

-- Tokens -------------------------------------------------------------------------

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_VALUE = {}
for index = 1, #B64 do B64_VALUE[B64:byte(index)] = index - 1 end
B64_VALUE[("-"):byte()] = 62
B64_VALUE[("_"):byte()] = 63

local function base64url_decode(text)
    local out, bits, count = {}, 0, 0
    for index = 1, #text do
        local value = B64_VALUE[text:byte(index)]
        if not value then
            if text:sub(index, index) ~= "=" then return nil end
        else
            bits = bits * 64 + value
            count = count + 6
            if count >= 8 then
                count = count - 8
                local byte = math.floor(bits / 2 ^ count)
                out[#out + 1] = string.char(byte % 256)
                bits = bits % 2 ^ count
            end
        end
    end
    return table.concat(out)
end

--- When a JWT expires, in seconds since the epoch, from its payload (the
-- signature is the server's business). nil when it does not say.
function Account.token_expiry(token)
    if type(token) ~= "string" or #token > 4096 then return nil end
    local payload = token:match("^[%w%-_]+%.([%w%-_]+)%.[%w%-_]*$")
    if not payload then return nil end
    local decoded = base64url_decode(payload)
    if not decoded then return nil end
    local data = require("abs.json").decode(decoded)
    local exp = type(data) == "table" and data.exp
    if type(exp) ~= "number" or exp ~= exp or exp <= 0 or exp >= 1e11 then return nil end
    return exp
end

-- The account file -----------------------------------------------------------------

function Account.new(opts)
    opts = opts or {}
    local self = setmetatable({ path = opts.path or default_path(), data = {} }, Account)
    self:load()
    return self
end

local FIELDS = {
    server = "string", username = "string", user_id = "string", server_version = "string",
    access_token = "string", refresh_token = "string", legacy = "boolean", insecure = "boolean",
}

--- `data` with only the fields an account file may hold, each checked.
local function checked(data)
    local out = {}
    if type(data) ~= "table" then return out end
    for key, kind in pairs(FIELDS) do
        if type(data[key]) == kind then out[key] = data[key] end
    end
    if out.server then
        local url, _why, insecure = Account.normalize_server(out.server)
        if not url then return {} end
        out.server, out.insecure = url, insecure or nil
    end
    for _, key in ipairs({ "access_token", "refresh_token" }) do
        if out[key] and not Account.valid_token(out[key]) then out[key] = nil end
    end
    return out
end

function Account:load()
    self.data = {}
    local chunk = loadfile(self.path)
    if not chunk then return false end
    -- Plain data: nothing in the file gets to call anything.
    setfenv(chunk, {})
    local ok, data = pcall(chunk)
    if not ok or type(data) ~= "table" then return false end
    self.data = checked(data)
    return true
end

--- Replaces the account with `data` (what a subprocess signed in or refreshed
-- to), through the same checks as a load. Does not save.
function Account:replace(data)
    self.data = checked(data)
end

function Account:save()
    local dir = self.path:match("^(.*)/[^/]+$")
    if dir then os.execute("mkdir -p '" .. dir:gsub("'", "'\\''") .. "' 2>/dev/null") end
    local Http = require("abs.http")
    local Library = require("library")
    local tmp = self.path .. ".tmp"
    local text = "-- podcast.koplugin: Audiobookshelf sign-in. No password is kept here.\nreturn "
        .. Library.serialize(self.data) .. "\n"
    if not Http.write_private(tmp, text) then return false end
    return os.rename(tmp, self.path)
end

--- A copy that saves to the same file: what a subprocess signs in on, so a
-- failed attempt leaves this one as it was.
function Account:copy()
    local copy = setmetatable({ path = self.path, data = {} }, Account)
    copy.data = checked(self.data)
    return copy
end

function Account:server() return self.data.server end
function Account:username() return self.data.username end

--- Whether there is a server and a token to use with it.
function Account:signed_in()
    return self.data.server ~= nil and Account.valid_token(self.data.access_token)
end

--- Remembers the server (forgetting any sign-in to another one).
function Account:set_server(url, insecure)
    if url ~= self.data.server then
        self.data = { server = url }
    end
    self.data.insecure = insecure or nil
end

--- Stores what a sign-in or a refresh returned. `tokens` has access_token
-- and, from a current server, refresh_token; `legacy` marks a single token
-- that never expires.
function Account:set_tokens(tokens)
    self.data.access_token = tokens.access_token
    if tokens.refresh_token ~= nil or tokens.legacy then
        self.data.refresh_token = tokens.refresh_token
    end
    self.data.legacy = tokens.legacy or nil
    if tokens.username then self.data.username = tokens.username end
    if tokens.user_id then self.data.user_id = tokens.user_id end
    if tokens.server_version then self.data.server_version = tokens.server_version end
end

--- Forgets the tokens and the user, keeping the server address.
function Account:sign_out()
    self.data = { server = self.data.server, insecure = self.data.insecure }
end

--- The tokens, as plain data a subprocess can hand back.
function Account:tokens()
    return { access_token = self.data.access_token, refresh_token = self.data.refresh_token,
        legacy = self.data.legacy }
end

--- Whether the access token has expired or will within `margin` seconds.
-- A token that does not say (a legacy one) never needs refreshing.
function Account:needs_refresh(now, margin)
    if self.data.legacy then return false end
    local expiry = Account.token_expiry(self.data.access_token)
    if not expiry then return false end
    return expiry - (margin or Account.REFRESH_MARGIN) <= (now or os.time())
end

return Account

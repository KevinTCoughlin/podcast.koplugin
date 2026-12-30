-- Audiobookshelf: the account file, the API client against a mock server,
-- and the places a token travels (curl, luasocket, mpv, the download queue),
-- each checked for where the token ends up and where it must not.

local Account = require("abs.account")
local Client = require("abs.client")
local Http = require("abs.http")
local Json = require("abs.json")
local Library = require("library")
local Queue = require("queue")
local Source = require("abs.source")

local TEMP_ROOT = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-abs-spec-" .. tostring(os.time())
os.execute("mkdir -p '" .. TEMP_ROOT .. "'")
local counter = 0
local function temp_path(name)
    counter = counter + 1
    local dir = TEMP_ROOT .. "/" .. counter
    os.execute("mkdir -p '" .. dir .. "'")
    return dir .. "/" .. name
end

local function read(path)
    local handle = io.open(path, "rb")
    if not handle then return nil end
    local text = handle:read("*a")
    handle:close()
    return text
end

local function mode_of(path)
    -- GNU stat, else BSD stat (macOS).
    local pipe = io.popen("stat -c %a '" .. path .. "' 2>/dev/null || stat -f %Lp '" .. path .. "' 2>/dev/null")
    local mode = pipe:read("*a"):gsub("%s", "")
    pipe:close()
    return mode
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
local function b64url(text)
    local out = {}
    for index = 1, #text, 3 do
        local a, b, c = text:byte(index, index + 2)
        local n = a * 65536 + (b or 0) * 256 + (c or 0)
        local chars = 2 + (b and 1 or 0) + (c and 1 or 0)
        for k = 1, chars do
            local shift = 18 - 6 * (k - 1)
            local v = math.floor(n / 2 ^ shift) % 64
            out[#out + 1] = B64:sub(v + 1, v + 1)
        end
    end
    return table.concat(out)
end

--- A JWT-shaped token that expires at `exp` (the signature is junk: only the
-- server checks it).
local function jwt(exp, id)
    return b64url('{"alg":"HS256","typ":"JWT"}') .. "." ..
        b64url(Json.encode({ userId = "u1", type = "access", exp = exp, jti = id or "x" })) .. ".c2ln"
end

local SERVER = "https://abs.example.com"
local NOW = 2000000000

--- A mock Audiobookshelf: `routes["METHOD /path"] = function(spec) return
-- code, body end` (or a { code, body } table). Records every request.
local function mock_server(routes)
    local server = { requests = {}, routes = routes or {} }
    function server:request(spec)
        self.requests[#self.requests + 1] = spec
        local path = spec.url:sub(#SERVER + 1)
        local route = self.routes[spec.method .. " " .. path] or self.routes[spec.method .. " " .. path:gsub("%?.*$", "")]
        if not route then return 404, "Not Found" end
        if type(route) == "function" then return route(spec) end
        return route[1], route[2]
    end
    return server
end

local function login_body(access, refresh, extra)
    local user = { id = "u1", username = "kevin", accessToken = access, refreshToken = refresh }
    for key, value in pairs(extra or {}) do user[key] = value end
    return Json.encode({ user = user, serverSettings = { version = "2.39.0" } })
end

local function signed_in_client(server, opts)
    opts = opts or {}
    local account = Account.new{ path = temp_path("abs.lua") }
    account:set_server(SERVER)
    account:set_tokens{ access_token = opts.access or jwt(NOW + 3600, "a1"), refresh_token = opts.refresh or jwt(NOW + 86400, "r1"),
        username = "kevin" }
    return Client.new{ account = account, http_instance = server, now = function() return opts.now or NOW end }, account
end

local ITEM = Json.encode({
    id = "li-1", mediaType = "podcast",
    media = {
        metadata = { title = "  Tone   Show ", author = "Someone" },
        episodes = {
            { id = "ep-old", title = "Old", publishedAt = 1000 * 1000, description = "<p>Old <b>notes</b></p>",
                audioFile = { ino = "111", duration = 50.4, metadata = { size = 2048 } } },
            { id = "ep-new", title = "New", publishedAt = 3000 * 1000,
                audioFile = { ino = "333", duration = 70, metadata = { size = 4096 } } },
            { id = "ep-none", title = "Not downloaded on the server", publishedAt = 4000 * 1000 },
            { id = "../evil", title = "Bad id", audioFile = { ino = "9" } },
            { id = "ep-mid", title = "Mid", pubDate = "Tue, 08 Dec 2026 10:00:00 GMT", audioFile = { ino = 222 } },
        },
    },
})

describe("Account: server addresses", function()
    it("takes https anywhere and keeps a path, without the trailing slash", function()
        local url, host, insecure = Account.normalize_server(" https://abs.example.com/audiobookshelf/ ")
        assert_.equal("https://abs.example.com/audiobookshelf", url)
        assert_.equal("abs.example.com", host)
        assert_.falsy(insecure)
    end)

    it("refuses plain http to a host outside the local network", function()
        local url, why = Account.normalize_server("http://abs.example.com")
        assert_.nil_(url)
        assert_.equal("insecure", why)
    end)

    it("allows plain http on the local network, and says it is insecure", function()
        for _, address in ipairs({ "http://192.168.1.10:13378", "http://10.0.0.2", "http://172.16.5.5",
            "http://127.0.0.1:8080", "http://nas:13378", "http://nas.local", "http://abs.lan",
            "http://100.101.102.103", "http://[::1]:13378", "http://[fd12:3456::1]", "http://box.tail1234.ts.net" }) do
            local url, _host, insecure = Account.normalize_server(address)
            assert_.equal(address, url, address)
            assert_.truthy(insecure, address)
        end
        for _, address in ipairs({ "http://172.32.0.1", "http://100.128.0.1", "http://8.8.8.8",
            "http://example.com", "http://[2001:db8::1]" }) do
            assert_.nil_((Account.normalize_server(address)), address)
        end
    end)

    it("judges a numeric host as the resolver reads it, not as it looks", function()
        -- curl and inet_aton read "010" as octal and "0x08080808" as one
        -- number: these are 8.0.0.1 and 8.8.8.8, not addresses on the LAN.
        for _, address in ipairs({ "http://010.0.0.1", "http://0x08080808", "http://0xa000001",
            "http://0x7f.0.0.1", "http://192.168.01.1", "http://10.0.0.1." }) do
            assert_.nil_((Account.normalize_server(address)), address)
        end
        assert_.truthy(Account.normalize_server("http://10.0.0.1"))
        assert_.truthy(Account.normalize_server("http://192.168.0.1"))
        -- One number is an address too ("1234" is 0.0.4.210), so never a bare LAN name.
        for _, address in ipairs({ "http://1234", "http://0xcafe", "http://2130706433" }) do
            assert_.nil_((Account.normalize_server(address)), address)
        end
        -- A name with any label that is not a number is a name.
        for _, address in ipairs({ "http://1password.lan", "http://0xcafe.local", "http://10.0.0.1.lan" }) do
            assert_.equal(address, (Account.normalize_server(address)), address)
        end
    end)

    it("judges an IPv4-mapped IPv6 address as the IPv4 address", function()
        for _, address in ipairs({ "http://[::ffff:192.168.1.10]:13378", "http://[::ffff:127.0.0.1]" }) do
            assert_.equal(address, (Account.normalize_server(address)), address)
        end
        for _, address in ipairs({ "http://[::ffff:8.8.8.8]", "http://[::ffff:010.0.0.1]",
            "http://[::ffff:0a00:1]", "http://[::10.0.0.1]" }) do
            assert_.nil_((Account.normalize_server(address)), address)
        end
    end)

    it("guesses https for a public name and http for a local one", function()
        assert_.equal("https://abs.example.com", (Account.normalize_server("abs.example.com")))
        assert_.equal("http://192.168.1.10:13378", (Account.normalize_server("192.168.1.10:13378")))
    end)

    it("refuses what is not a server address", function()
        for _, text in ipairs({ "", "   ", "ftp://x.example", "https://user:pw@x.example", "https://x.example/?a=1",
            "https://x.example:99999", "https://x .example", "https://", "javascript:alert(1)",
            "https://[]", "https://[not-ipv6]", "https://[/api", "https://[:]", "https://[::1]evil",
            "https://a]b.example", "https://a[b.example" }) do
            assert_.nil_((Account.normalize_server(text)), text)
        end
    end)
end)

describe("Account: tokens and the account file", function()
    it("reads a JWT's expiry and refreshes ahead of it", function()
        local account = Account.new{ path = temp_path("abs.lua") }
        account:set_server(SERVER)
        account:set_tokens{ access_token = jwt(NOW + 3600), refresh_token = jwt(NOW + 9999) }
        assert_.equal(NOW + 3600, Account.token_expiry(account.data.access_token))
        assert_.falsy(account:needs_refresh(NOW))
        assert_.truthy(account:needs_refresh(NOW + 3600 - 60))
        account:set_tokens{ access_token = "legacytoken123", legacy = true }
        assert_.falsy(account:needs_refresh(NOW + 1e9), "a legacy token never expires")
        assert_.nil_(Account.token_expiry("not.a.jwt!"))
    end)

    it("saves mode 0600 and reads back, keeping no password", function()
        local path = temp_path("abs.lua")
        local server = mock_server{ ["POST /login"] = { 200, login_body(jwt(NOW + 3600), jwt(NOW + 86400)) } }
        local account = Account.new{ path = path }
        account:set_server(SERVER)
        local client = Client.new{ account = account, http_instance = server }
        assert_.truthy(client:login("kevin", "hunter2-secret"))
        assert_.truthy(account:save())
        assert_.equal("600", mode_of(path))
        local text = read(path)
        assert_.falsy(text:find("hunter2-secret", 1, true), "the password was saved")
        assert_.contains(text, account.data.access_token)
        local again = Account.new{ path = path }
        assert_.truthy(again:signed_in())
        assert_.equal("kevin", again:username())
        assert_.equal("2.39.0", again.data.server_version)
    end)

    it("reads the file as plain data, dropping what is not", function()
        local path = temp_path("abs.lua")
        local handle = io.open(path, "wb")
        handle:write('return { server = "https://abs.example.com", access_token = "bad token\\n", ' ..
            'username = 5, refresh_token = "r123456789", extra = true }')
        handle:close()
        local account = Account.new{ path = path }
        assert_.equal("https://abs.example.com", account:server())
        assert_.nil_(account.data.access_token)
        assert_.nil_(account.data.username)
        assert_.falsy(account:signed_in())
        -- A file that would call something reads as nothing.
        handle = io.open(path, "wb")
        handle:write('os.remove("' .. path .. '") return {}')
        handle:close()
        assert_.falsy(Account.new{ path = path }:signed_in())
        assert_.truthy(read(path), "the account file ran code")
    end)

    it("forgets the sign-in when the server changes, and on sign-out", function()
        local account = Account.new{ path = temp_path("abs.lua") }
        account:set_server(SERVER)
        account:set_tokens{ access_token = jwt(NOW + 10), refresh_token = jwt(NOW + 20), username = "kevin" }
        account:set_server(SERVER)
        assert_.truthy(account:signed_in(), "the same server keeps it")
        account:set_server("https://other.example.com")
        assert_.falsy(account:signed_in())
        account:set_server(SERVER)
        account:set_tokens{ access_token = jwt(NOW + 10), refresh_token = jwt(NOW + 20) }
        account:sign_out()
        assert_.falsy(account:signed_in())
        assert_.equal(SERVER, account:server())
        assert_.nil_(account.data.refresh_token)
    end)
end)

describe("Client: signing in", function()
    it("posts the credentials once, asks for refresh tokens, and keeps the tokens", function()
        local access, refresh = jwt(NOW + 3600, "a"), jwt(NOW + 86400, "r")
        local server = mock_server{ ["POST /login"] = { 200, login_body(access, refresh) } }
        local account = Account.new{ path = temp_path("abs.lua") }
        account:set_server(SERVER)
        local client = Client.new{ account = account, http_instance = server }
        local tokens = assert(client:login("kevin", 'pa"ss\\word'))
        assert_.equal(access, tokens.access_token)
        local request = server.requests[1]
        assert_.equal("true", request.headers["x-return-tokens"])
        assert_.nil_(request.headers.Authorization)
        local body = Json.decode(request.body)
        assert_.equal('pa"ss\\word', body.password)
        assert_.equal(access, account.data.access_token)
        assert_.equal(refresh, account.data.refresh_token)
        assert_.equal("u1", account.data.user_id)
        assert_.truthy(client.changed)
    end)

    it("says when the username or password is wrong", function()
        local server = mock_server{ ["POST /login"] = { 401, "Unauthorized" } }
        local account = Account.new{ path = temp_path("abs.lua") }
        account:set_server(SERVER)
        local tokens, err, kind = Client.new{ account = account, http_instance = server }:login("kevin", "nope")
        assert_.nil_(tokens)
        assert_.equal("credentials", kind)
        assert_.contains(err, "wrong username or password")
        assert_.falsy(account:signed_in())
    end)

    it("takes the single token of a server before 2.26", function()
        local server = mock_server{ ["POST /login"] = { 200,
            Json.encode({ user = { id = "u1", username = "kevin", token = "legacy.token.value" } }) } }
        local account = Account.new{ path = temp_path("abs.lua") }
        account:set_server(SERVER)
        assert_.truthy(Client.new{ account = account, http_instance = server }:login("kevin", "pw"))
        assert_.truthy(account.data.legacy)
        assert_.equal("legacy.token.value", account.data.access_token)
        assert_.nil_(account.data.refresh_token)
    end)

    it("refuses a reply it cannot read", function()
        for _, body in ipairs({ "<html>", "{}", '{"user":{"accessToken":"bad token"}}', "" }) do
            local server = mock_server{ ["POST /login"] = { 200, body } }
            local account = Account.new{ path = temp_path("abs.lua") }
            account:set_server(SERVER)
            local tokens, _err, kind = Client.new{ account = account, http_instance = server }:login("k", "p")
            assert_.nil_(tokens, body)
            assert_.equal("garbled", kind, body)
        end
    end)

    it("does not follow a redirect", function()
        local server = mock_server{ ["POST /login"] = { 301, "" } }
        local account = Account.new{ path = temp_path("abs.lua") }
        account:set_server(SERVER)
        local _tokens, err, kind = Client.new{ account = account, http_instance = server }:login("k", "p")
        assert_.equal("redirect", kind)
        assert_.contains(err, "redirect")
    end)
end)

describe("Client: tokens on every request", function()
    it("sends the access token as a bearer header", function()
        local server = mock_server{ ["GET /api/libraries"] = { 200, '{"libraries":[]}' } }
        local client, account = signed_in_client(server)
        assert_.truthy(client:libraries())
        assert_.equal("Bearer " .. account.data.access_token, server.requests[1].headers.Authorization)
    end)

    it("refreshes on a 401 and retries once, with the rotated tokens", function()
        local fresh_access, fresh_refresh = jwt(NOW + 3600, "a2"), jwt(NOW + 86400, "r2")
        local server = mock_server{
            ["GET /api/libraries"] = function(spec)
                if spec.headers.Authorization == "Bearer " .. fresh_access then return 200, '{"libraries":[]}' end
                return 401, "Unauthorized"
            end,
            ["POST /auth/refresh"] = function(spec)
                assert_.equal(jwt(NOW + 86400, "r1"), spec.headers["x-refresh-token"])
                assert_.nil_(spec.headers.Authorization)
                return 200, login_body(fresh_access, fresh_refresh)
            end,
        }
        local client, account = signed_in_client(server)
        assert_.truthy(client:libraries())
        assert_.len(3, server.requests)
        assert_.equal(fresh_access, account.data.access_token)
        assert_.equal(fresh_refresh, account.data.refresh_token)
        assert_.truthy(client.changed)
    end)

    it("refreshes ahead of a request when the access token is about to expire", function()
        local fresh = jwt(NOW + 3600, "a2")
        local server = mock_server{
            ["POST /auth/refresh"] = { 200, login_body(fresh, nil) },
            ["GET /api/libraries"] = { 200, '{"libraries":[]}' },
        }
        local client, account = signed_in_client(server, { access = jwt(NOW + 30, "a1") })
        assert_.truthy(client:libraries())
        assert_.equal("POST", server.requests[1].method)
        assert_.equal("Bearer " .. fresh, server.requests[2].headers.Authorization)
        assert_.equal(jwt(NOW + 86400, "r1"), account.data.refresh_token, "a reply without one keeps the old")
    end)

    it("signs out when the refresh token is refused", function()
        local server = mock_server{
            ["GET /api/libraries"] = { 401, "Unauthorized" },
            ["POST /auth/refresh"] = { 401, '{"error":"Invalid refresh token"}' },
        }
        local client, account = signed_in_client(server)
        local value, err, kind = client:libraries()
        assert_.nil_(value)
        assert_.equal("signed_out", kind)
        assert_.contains(err, "sign in")
        assert_.falsy(account:signed_in())
        assert_.truthy(client.changed)
    end)

    it("never puts a token in an error", function()
        local server = mock_server{
            ["GET /api/libraries"] = { 500, "boom" },
            ["GET /api/libraries/lib-1/items"] = { 200, "{not json" },
        }
        local client, account = signed_in_client(server)
        for _, call in ipairs({ function() return client:libraries() end, function() return client:shows("lib-1") end,
            function() return client:show("../x") end }) do
            local _value, err = call()
            assert_.truthy(err)
            assert_.falsy(err:find(account.data.access_token, 1, true))
            assert_.falsy(err:find(account.data.refresh_token, 1, true))
        end
    end)

    it("logs out on the server and forgets the tokens", function()
        local server = mock_server{ ["POST /logout"] = { 200, "OK" } }
        local client, account = signed_in_client(server)
        client:logout()
        assert_.equal(jwt(NOW + 86400, "r1"), server.requests[1].headers["x-refresh-token"])
        assert_.falsy(account:signed_in())
    end)
end)

describe("Client: libraries, shows and episodes", function()
    it("lists podcast and book libraries apart, and counts the rest", function()
        local server = mock_server{ ["GET /api/libraries"] = { 200, Json.encode({ libraries = {
            { id = "lib-1", name = "Podcasts", mediaType = "podcast" },
            { id = "lib-2", name = "Books", mediaType = "book" },
            { id = "lib-4", name = "Comics", mediaType = "comic" },
            { id = "lib 3", name = "Bad id", mediaType = "podcast" },
            { id = "lib-1", name = "Twice", mediaType = "podcast" },
        } }) } }
        local libraries = assert(signed_in_client(server):libraries())
        assert_.len(1, libraries.podcasts)
        assert_.equal("Podcasts", libraries.podcasts[1].name)
        assert_.len(1, libraries.books)
        assert_.equal("Books", libraries.books[1].name)
        assert_.equal("book", libraries.books[1].kind)
        assert_.equal(1, libraries.other)
    end)

    it("pages through a library's shows", function()
        local old_page = Client.PAGE_SIZE
        Client.PAGE_SIZE = 2
        local server = mock_server{ ["GET /api/libraries/lib-1/items"] = function(spec)
            local page = tonumber(spec.url:match("page=(%d+)"))
            local results = {}
            for index = page * 2 + 1, math.min(5, page * 2 + 2) do
                results[#results + 1] = { id = "li-" .. index, mediaType = "podcast",
                    media = { numEpisodes = index, metadata = { title = "Show " .. index } } }
            end
            return 200, Json.encode({ results = Json.array(results), total = 5 })
        end }
        local shows = assert(signed_in_client(server):shows("lib-1"))
        Client.PAGE_SIZE = old_page
        assert_.len(5, shows)
        assert_.equal("Show 5", shows[5].title)
        assert_.equal(3, #server.requests)
        assert_.contains(server.requests[1].url, "minified=1")
    end)

    it("reads a show's episodes newest first, with stream and download URLs", function()
        local server = mock_server{ ["GET /api/items/li-1"] = { 200, ITEM } }
        local show = assert(signed_in_client(server):show("li-1"))
        assert_.equal("Tone Show", show.title)
        assert_.len(3, show.episodes)
        assert_.equal("ep-mid", show.episodes[1].guid, "the pubDate one, 2026, is newest")
        assert_.equal("ep-new", show.episodes[2].guid)
        local old = show.episodes[3]
        assert_.equal("abs:li-1", old.feed_url)
        assert_.equal(SERVER .. "/api/items/li-1/file/111", old.url)
        assert_.equal(SERVER .. "/api/items/li-1/file/111/download", old.download_url)
        assert_.equal(50, old.duration)
        assert_.equal(2048, old.size)
        assert_.equal(1000, old.published)
        assert_.equal("Old notes", old.description)
        assert_.equal(SERVER .. "/api/items/li-1/file/222", show.episodes[1].url, "a numeric ino")
        assert_.contains(server.requests[1].url, "expanded=1")
    end)

    it("refuses an id that is not a plain id before asking", function()
        local server = mock_server{}
        local client = signed_in_client(server)
        assert_.nil_((client:show("../etc")))
        assert_.nil_((client:shows("a/b")))
        assert_.len(0, server.requests)
    end)
end)

describe("Client: where the token may go", function()
    it("only authorizes URLs on the server's API", function()
        local client = signed_in_client(mock_server{})
        assert_.truthy(client:auth_headers(SERVER .. "/api/items/li-1/file/1"))
        for _, url in ipairs({ "https://evil.example/api/items/x", "http://abs.example.com/api/items/x",
            "https://abs.example.com.evil.example/api/x", SERVER .. "/feed/x", SERVER .. "/api/../x",
            SERVER .. "/api/items/x?token=1", "https://abs.example.com:444/api/items/x" }) do
            local headers, _err, kind = client:auth_headers(url)
            assert_.nil_(headers, url)
            assert_.equal("denied", kind, url)
        end
    end)

    it("keeps to the server's base path", function()
        local account = Account.new{ path = temp_path("abs.lua") }
        account:set_server("https://host.example/abs")
        account:set_tokens{ access_token = jwt(NOW + 3600) }
        local client = Client.new{ account = account, http_instance = mock_server{}, now = function() return NOW end }
        assert_.truthy(client:owns("https://host.example/abs/api/items/x/file/1"))
        assert_.falsy(client:owns("https://host.example/other/api/items/x/file/1"))
    end)

    it("refuses trailing, encoded, or backslash path traversal out of /api/", function()
        local client = signed_in_client(mock_server{})
        for _, url in ipairs({
            SERVER .. "/api/..",
            SERVER .. "/api/.",
            SERVER .. "/api/items/..",
            SERVER .. "/api/%2e%2e/secret",
            SERVER .. "/api/%2E%2E/secret",
            SERVER .. "/api/.%2e/secret",
            SERVER .. "/api/items/x%2f..%2f..%2fsecret",
            SERVER .. "/api/..\\secret",
            SERVER .. "/api/items/x%3ftoken=1",
        }) do
            local headers, _err, kind = client:auth_headers(url)
            assert_.nil_(headers, url)
            assert_.equal("denied", kind, url)
        end
    end)
end)

--- Runs `body` with io.popen and os.execute replaced: each command is
-- recorded with the content and mode of any private file it names, and
-- `answer(command)` is what popen reads back.
local function capture_commands(answer, body)
    local commands = {}
    local real_popen, real_execute = io.popen, os.execute
    local function snapshot(command)
        local record = { command = command, files = {} }
        for path in command:gmatch("'(/[^']*)'") do
            path = path:gsub("^@", "")
            local text = read(path)
            if text then record.files[path] = { text = text, mode = mode_of(path) } end
        end
        for path in command:gmatch("'@(/[^']*)'") do
            local text = read(path)
            if text then record.files[path] = { text = text, mode = mode_of(path) } end
        end
        commands[#commands + 1] = record
        return record
    end
    io.popen = function(command, mode)
        if command:find("^stat ") then return real_popen(command, mode) end
        snapshot(command)
        local text = answer and answer(command) or ""
        return { read = function() return text end, close = function() return true end }
    end
    os.execute = function(command)
        if command:find("^%(?umask 077") or command:find("^mkdir") then return real_execute(command) end
        snapshot(command)
        return 0
    end
    local ok, err = pcall(body, commands)
    io.popen, os.execute = real_popen, real_execute
    if not ok then error(err, 0) end
    return commands
end

describe("Http (curl): the request stays off the command line", function()
    it("passes URL, headers and body in a 0600 config file, gone afterwards", function()
        local http = Http.new("curl")
        local secret = jwt(NOW + 3600, "secret")
        capture_commands(function(command)
            return "200 0"
        end, function(commands)
            local code = http:request{ method = "PATCH", url = SERVER .. "/api/me/progress/a/b",
                headers = { Authorization = "Bearer " .. secret }, body = '{"x":"pa\\"ss"}' }
            assert_.equal(200, code)
            local record = commands[1]
            assert_.falsy(record.command:find(secret, 1, true), "token on the command line")
            assert_.falsy(record.command:find("Bearer", 1, true))
            assert_.contains(record.command, "curl -K '")
            local config
            for path, file in pairs(record.files) do
                if path:match("%.curl$") then
                    config = file
                    assert_.falsy(read(path), "the config file outlived curl")
                end
            end
            assert_.truthy(config, "no config file")
            assert_.equal("600", config.mode)
            assert_.contains(config.text, 'header = "Authorization: Bearer ' .. secret .. '"')
            assert_.contains(config.text, 'request = "PATCH"')
            assert_.contains(config.text, 'data-binary = "{\\"x\\":\\"pa\\\\\\"ss\\"}"')
            assert_.falsy(config.text:find("location", 1, true), "follows redirects")
        end)
    end)

    it("never writes a secret through a file or a link already at the path", function()
        -- A file left there with a looser mode keeps that mode if it is
        -- written into, and a link points the secret somewhere else.
        local path = temp_path("left-over.curl")
        local handle = io.open(path, "wb")
        handle:write("old")
        handle:close()
        os.execute("chmod 644 '" .. path .. "'")
        assert_.truthy(Http.write_private(path, "secret-1"))
        assert_.equal("600", mode_of(path))
        assert_.equal("secret-1", read(path))

        local elsewhere = temp_path("elsewhere")
        handle = io.open(elsewhere, "wb")
        handle:write("untouched")
        handle:close()
        local link = temp_path("link.curl")
        os.execute("ln -s '" .. elsewhere .. "' '" .. link .. "'")
        assert_.truthy(Http.write_private(link, "secret-2"))
        assert_.equal("untouched", read(elsewhere), "wrote through the link")
        assert_.equal("secret-2", read(link))
        assert_.equal("600", mode_of(link))
    end)

    it("refuses a header that could start another", function()
        local code, _body, err = Http.new("curl"):request{ url = SERVER .. "/x", headers = { X = "a\r\nEvil: 1" } }
        assert_.nil_(code)
        assert_.contains(err, "unsafe header")
    end)

    it("falls back to TMPDIR and /tmp when XDG_RUNTIME_DIR is unset", function()
        local real_getenv = os.getenv
        local env = { TMPDIR = "/tmp/kopod-test-dir/" }
        os.getenv = function(name) return env[name] end
        local ok, err = pcall(function()
            assert_.equal("/tmp/kopod-test-dir", Http.private_dir())
            env.TMPDIR = ""
            assert_.equal("/tmp", Http.private_dir())
            env.TMPDIR = nil
            assert_.equal("/tmp", Http.private_dir())
            env.XDG_RUNTIME_DIR = "/run/user/1000/"
            assert_.equal("/run/user/1000", Http.private_dir())
        end)
        os.getenv = real_getenv
        if not ok then error(err, 0) end
    end)
end)

describe("Fetch: a download with a sign-in", function()
    it("curl reads the headers from a private file and follows no redirect", function()
        local Fetch = require("net.fetch")
        local fetch = Fetch.new("curl", { user_agent = "spec" })
        local path = temp_path("episode.mp3")
        local secret = jwt(NOW + 3600, "dl")
        capture_commands(nil, function(commands)
            fetch:download(SERVER .. "/api/items/li-1/file/1/download", path,
                { headers = { Authorization = "Bearer " .. secret } })
            local record = commands[#commands]
            assert_.falsy(record.command:find(secret, 1, true), "token on the command line")
            assert_.falsy(record.command:find(" -L ", 1, true), "a signed-in download followed redirects")
            assert_.contains(record.command, "-H '@")
            local found
            for file_path, file in pairs(record.files) do
                if file.text:find(secret, 1, true) then
                    found = true
                    assert_.equal("600", file.mode)
                    assert_.nil_(read(file_path), "the header file outlived curl")
                end
            end
            assert_.truthy(found, "no header file")
        end)
        capture_commands(nil, function(commands)
            fetch:download("https://feeds.example/1.mp3", path)
            assert_.contains(commands[#commands].command, " -L ")
        end)
    end)

    it("luasocket sends them in memory and turns redirects off", function()
        local Fetch = require("net.fetch")
        local requests = {}
        local function request(params)
            requests[#requests + 1] = params
            params.sink("abc")
            params.sink(nil)
            return 1, 200, {}
        end
        local saved = {}
        local fakes = {
            ["socketutil"] = { set_timeout = function() end, reset_timeout = function() end },
            ["ltn12"] = { sink = { file = function(handle)
                return function(chunk) if chunk then handle:write(chunk) else handle:close() end return 1 end
            end } },
            ["socket.http"] = { request = request },
            ["ssl.https"] = { request = request },
        }
        for name, fake in pairs(fakes) do saved[name] = package.loaded[name]; package.loaded[name] = fake end
        local ok, err = pcall(function()
            local fetch = Fetch.new("koreader", { user_agent = "spec" })
            fetch:download(SERVER .. "/api/items/x/file/1/download", temp_path("a.mp3"),
                { headers = { Authorization = "Bearer tok" } })
            assert_.equal("Bearer tok", requests[1].headers.Authorization)
            assert_.equal(false, requests[1].redirect)
            fetch:download("https://feeds.example/1.mp3", temp_path("b.mp3"))
            assert_.nil_(requests[2].headers.Authorization)
            assert_.nil_(requests[2].redirect)
            local size, download_err = fetch:download(SERVER .. "/x", temp_path("c.mp3"),
                { headers = { Authorization = "a\nb" } })
            assert_.equal(0, size)
            assert_.contains(download_err, "unsafe")
            assert_.len(2, requests)
        end)
        for name in pairs(fakes) do package.loaded[name] = saved[name] end
        if not ok then error(err, 0) end
    end)
end)

describe("mpv: a stream with a sign-in", function()
    local Mpv = require("koaudio.backends.mpv")

    it("puts the headers in a 0600 include file, never on the command line", function()
        local dir = temp_path("run")
        os.execute("mkdir -p '" .. dir .. "'")
        local backend = Mpv.new{ runtime_dir = dir }
        local secret = jwt(NOW + 3600, "mpv")
        local headers_file
        capture_commands(nil, function(commands)
            -- The fake spawn writes no pid file, so play() fails after
            -- building the command; the command is what is checked.
            local ok = backend:play({ url = SERVER .. "/api/items/li/file/1", kind = "file",
                headers = { Authorization = "Bearer " .. secret } }, {})
            assert_.falsy(ok)
            local spawn = commands[#commands].command
            assert_.falsy(spawn:find(secret, 1, true), "token on mpv's command line")
            assert_.falsy(spawn:find("Bearer", 1, true))
            assert_.falsy(spawn:find("http-header-fields", 1, true))
            assert_.contains(spawn, "--include=")
            for path, file in pairs(commands[#commands].files) do
                if path:match("headers%.conf$") then headers_file = file end
            end
        end)
        assert_.truthy(headers_file, "no include file")
        local fields = "Authorization: Bearer " .. secret
        assert_.equal("http-header-fields=%" .. #fields .. "%" .. fields .. "\n", headers_file.text)
        assert_.equal("600", headers_file.mode)
        assert_.nil_(read(backend.headers_path), "a failed start left the headers file")
    end)

    it("refuses a header that could break out of the option", function()
        local backend = Mpv.new{ runtime_dir = temp_path("run2"):match("^(.*)/") }
        for _, value in ipairs({ "a,b", "a\nb", "a\rb" }) do
            local ok, err = backend:play({ url = "https://x.example/a", headers = { Authorization = value } }, {})
            assert_.falsy(ok)
            assert_.contains(err, "unsafe")
        end
        assert_.nil_(Mpv.header_fields({ ["Bad Name"] = "x" }))
    end)

    it("deletes the include file once mpv reports, and at stop", function()
        local dir = temp_path("run3"):match("^(.*)/")
        local backend = Mpv.new{ runtime_dir = dir }
        local function plant()
            local handle = io.open(backend.headers_path, "wb")
            handle:write("x")
            handle:close()
        end
        local Util = require("koaudio.util")
        local real_alive = Util.pid_alive
        Util.pid_alive = function() return true end
        backend.pid = 424242
        plant()
        assert_.nil_(backend:poll(), "nothing to report yet")
        assert_.truthy(read(backend.headers_path), "deleted before mpv read it")
        local handle = io.open(backend.status_path, "wb")
        handle:write("state=playing\n")
        handle:close()
        assert_.truthy(backend:poll())
        Util.pid_alive = real_alive
        assert_.nil_(read(backend.headers_path))
        backend.pid = nil
        plant()
        backend:stop()
        assert_.nil_(read(backend.headers_path))
    end)
end)

describe("Source and the download queue", function()
    local function abs_library()
        local dir = temp_path("lib"):match("^(.*)/")
        return Library.new{ path = dir .. "/library.lua", download_dir = dir .. "/episodes" }
    end
    local EPISODE = { guid = "ep-1", feed_url = "abs:li-1", title = "Tone",
        url = SERVER .. "/api/items/li-1/file/1", download_url = SERVER .. "/api/items/li-1/file/1/download" }

    it("queues an Audiobookshelf episode with its download URL", function()
        local queued = Source.queue_episode(EPISODE)
        assert_.equal(EPISODE.download_url, queued.url)
        assert_.equal(EPISODE.url, EPISODE.url, "the original is left alone")
        local rss = { guid = "g", feed_url = "https://feeds.example/f", url = "https://feeds.example/1.mp3" }
        assert_.equal(rss, Source.queue_episode(rss))
    end)

    it("hands the queue a sign-in only for the server, and none is saved", function()
        local library = abs_library()
        local client = signed_in_client(mock_server{})
        local source = Source.new{ account = client.account, now = function() return NOW end }
        source.http = nil
        local seen = {}
        local fetch = { download = function(_self, url, path, opts)
            seen[#seen + 1] = { url = url, headers = opts and opts.headers }
            local handle = io.open(path, "wb")
            handle:write("audio")
            handle:close()
            return 5
        end }
        assert_.truthy(Queue.add(library, Source.queue_episode(EPISODE)))
        assert_.truthy(Queue.add(library, { guid = "g2", feed_url = "https://feeds.example/f", title = "RSS",
            url = "https://feeds.example/2.mp3" }))
        assert_.truthy(Queue.add(library, { guid = "ep-x", feed_url = "abs:li-1", title = "Elsewhere",
            url = "https://evil.example/api/items/li-1/file/2/download" }))
        Queue.start(library, {
            run = require("background").run_inline,
            fetch = fetch,
            headers_for = function(entry) return source:headers_for(entry) end,
        })
        assert_.len(2, seen)
        assert_.equal(EPISODE.download_url, seen[1].url)
        assert_.equal("Bearer " .. client.account.data.access_token, seen[1].headers.Authorization)
        assert_.nil_(seen[2].headers, "an RSS download got a sign-in")
        local _index, entry = Queue.find(library, { feed_url = "abs:li-1", guid = "ep-x" })
        assert_.contains(entry.last_error, "Audiobookshelf")
        library:save()
        local text = read(library.path)
        assert_.falsy(text:find(client.account.data.access_token, 1, true), "a token in the library file")
        assert_.truthy(library:is_downloaded(EPISODE))
    end)

    it("fails a queued download when signed out, saying why", function()
        local library = abs_library()
        local account = Account.new{ path = temp_path("abs.lua") }
        account:set_server(SERVER)
        local source = Source.new{ account = account }
        local headers, err = source:headers_for(Source.queue_episode(EPISODE))
        assert_.nil_(headers)
        assert_.contains(err, "sign in")
        assert_.nil_((source:headers_for({ feed_url = "https://feeds.example/f", url = "https://feeds.example/1" })))
        local _ = library
    end)

    it("needs a backend that can send headers to stream", function()
        local account = signed_in_client(mock_server{}).account
        local source = Source.new{ account = account, now = function() return NOW end }
        local item = { url = EPISODE.url }
        local no_headers = { capabilities = function() return { seek = true } end }
        local ok, why = source:stream_item(EPISODE, item, no_headers)
        assert_.nil_(ok)
        assert_.contains(why, "Download the episode")
        local mpv_like = { capabilities = function() return { headers = true } end }
        assert_.truthy(source:stream_item(EPISODE, item, mpv_like))
        assert_.equal("Bearer " .. account.data.access_token, item.headers.Authorization)
        local rss_item = { url = "https://feeds.example/1.mp3" }
        assert_.truthy(source:stream_item({ feed_url = "https://feeds.example/f" }, rss_item, no_headers))
        assert_.nil_(rss_item.headers)
    end)
end)

describe("Json", function()
    it("encodes what the requests need and refuses the rest", function()
        assert_.equal('{"a":1,"b":[true,"x\\n"],"c":1.5}', Json.encode({ c = 1.5, a = 1, b = { true, "x\n" } }))
        assert_.equal("[]", Json.encode(Json.array()))
        assert_.nil_((Json.encode({ x = 0 / 0 })))
        assert_.nil_((Json.encode({ x = print })))
        assert_.equal("\1", Json.decode(Json.encode("\1")))
    end)
end)

local Fetch = require("net.fetch")

--- Installs fake luasocket modules that serve `routes[url]` =
-- { code, headers, body }, and records each request.
local function with_fake_socket(routes, body)
    local requests = {}
    local function request(params)
        requests[#requests + 1] = params
        local route = routes[params.url]
        if not route then return nil, "connection refused" end
        if route.body then params.sink(route.body) end
        return 1, route.code, route.headers or {}
    end
    local saved = {}
    local fakes = {
        ["socketutil"] = { set_timeout = function() end, reset_timeout = function() end },
        ["ltn12"] = { sink = { table = function(t)
            return function(chunk) if chunk then t[#t + 1] = chunk end return 1 end
        end } },
        ["socket.http"] = { request = request },
        ["ssl.https"] = { request = request },
    }
    for name, fake in pairs(fakes) do
        saved[name] = package.loaded[name]
        package.loaded[name] = fake
    end
    local ok, err = pcall(body, Fetch.new("koreader", { user_agent = "spec" }), requests)
    for name in pairs(fakes) do package.loaded[name] = saved[name] end
    if not ok then error(err, 0) end
end

describe("Fetch (luasocket) conditional requests", function()
    it("sends the validators it is given", function()
        with_fake_socket({
            ["https://x.org/feed"] = { code = 200, body = "<rss/>",
                headers = { etag = '"v2"', ["last-modified"] = "Tue, 15 Jan 2026 04:47:54 GMT" } },
        }, function(fetch, requests)
            local body, err, code, info = fetch:get("https://x.org/feed",
                { etag = '"v1"', last_modified = "Mon, 14 Jan 2026 00:00:00 GMT" })
            assert_.equal("<rss/>", body)
            assert_.nil_(err)
            assert_.equal(200, code)
            assert_.equal('"v1"', requests[1].headers["If-None-Match"])
            assert_.equal("Mon, 14 Jan 2026 00:00:00 GMT", requests[1].headers["If-Modified-Since"])
            assert_.equal('"v2"', info.etag)
            assert_.equal("Tue, 15 Jan 2026 04:47:54 GMT", info.last_modified)
            assert_.equal("https://x.org/feed", info.url)
            assert_.nil_(info.moved_to)
        end)
    end)

    it("sends no validators when it has none", function()
        with_fake_socket({ ["https://x.org/feed"] = { code = 200, body = "x" } },
            function(fetch, requests)
                fetch:get("https://x.org/feed")
                assert_.nil_(requests[1].headers["If-None-Match"])
                assert_.nil_(requests[1].headers["If-Modified-Since"])
            end)
    end)

    it("strips line breaks so a stored validator cannot inject a header", function()
        with_fake_socket({ ["https://x.org/feed"] = { code = 200, body = "x" } },
            function(fetch, requests)
                fetch:get("https://x.org/feed", { etag = '"a"\r\nX-Evil: 1' })
                assert_.equal('"a"X-Evil: 1', requests[1].headers["If-None-Match"])
            end)
    end)

    it("reports a 304 as not modified, distinct from an error", function()
        with_fake_socket({ ["https://x.org/feed"] = { code = 304, headers = { etag = '"v1"' } } },
            function(fetch)
                local body, err, code, info = fetch:get("https://x.org/feed", { etag = '"v1"' })
                assert_.nil_(body)
                assert_.equal(Fetch.NOT_MODIFIED, err)
                assert_.equal(304, code)
                assert_.equal('"v1"', info.etag)
            end)
    end)

    it("still reports other failures as HTTP errors", function()
        with_fake_socket({ ["https://x.org/feed"] = { code = 404 } }, function(fetch)
            local body, err, code = fetch:get("https://x.org/feed")
            assert_.nil_(body)
            assert_.equal("HTTP 404", err)
            assert_.equal(404, code)
        end)
    end)
end)

describe("Fetch (luasocket) redirects", function()
    it("follows http to https and reports a permanent move", function()
        with_fake_socket({
            ["http://x.org/feed"] = { code = 301, headers = { location = "https://x.org/feed" } },
            ["https://x.org/feed"] = { code = 200, body = "ok" },
        }, function(fetch, requests)
            local body, _, _, info = fetch:get("http://x.org/feed")
            assert_.equal("ok", body)
            assert_.equal(false, requests[1].redirect)
            assert_.equal("https://x.org/feed", info.url)
            assert_.equal("https://x.org/feed", info.moved_to)
        end)
    end)

    it("resolves a relative Location", function()
        with_fake_socket({
            ["https://x.org/old/feed"] = { code = 308, headers = { location = "../new/feed" } },
            ["https://x.org/new/feed"] = { code = 200, body = "ok" },
        }, function(fetch)
            local _, _, _, info = fetch:get("https://x.org/old/feed")
            assert_.equal("https://x.org/new/feed", info.moved_to)
        end)
    end)

    it("does not remember a chain that includes a temporary hop", function()
        for _, temporary in ipairs({ 302, 303, 307 }) do
            with_fake_socket({
                ["http://x.org/a"] = { code = 301, headers = { location = "http://x.org/b" } },
                ["http://x.org/b"] = { code = temporary, headers = { location = "https://cdn.x.org/c" } },
                ["https://cdn.x.org/c"] = { code = 200, body = "ok" },
            }, function(fetch)
                local body, _, _, info = fetch:get("http://x.org/a")
                assert_.equal("ok", body)
                assert_.equal("https://cdn.x.org/c", info.url)
                assert_.nil_(info.moved_to, "after a " .. temporary)
            end)
        end
    end)

    it("gives up on a redirect loop", function()
        with_fake_socket({
            ["http://x.org/a"] = { code = 302, headers = { location = "http://x.org/b" } },
            ["http://x.org/b"] = { code = 302, headers = { location = "http://x.org/a" } },
        }, function(fetch, requests)
            local body, err = fetch:get("http://x.org/a")
            assert_.nil_(body)
            assert_.equal("too many redirects", err)
            assert_.truthy(#requests <= 11)
        end)
    end)
end)

describe("Fetch.parse_header_dump", function()
    it("splits curl -D output into one entry per response", function()
        local dump = table.concat({
            "HTTP/1.1 301 Moved Permanently", "Location: https://x.org/feed", "",
            "HTTP/1.1 100 Continue", "",
            "HTTP/2 200", "ETag: \"abc\"", "Last-Modified: Tue, 15 Jan 2026 04:47:54 GMT", "",
        }, "\r\n")
        local responses = Fetch.parse_header_dump(dump)
        assert_.len(2, responses)
        assert_.equal(301, responses[1].code)
        assert_.equal("https://x.org/feed", responses[1].headers.location)
        assert_.equal(200, responses[2].code)
        assert_.equal('"abc"', responses[2].headers.etag)
        assert_.equal("Tue, 15 Jan 2026 04:47:54 GMT", responses[2].headers["last-modified"])
    end)

    it("copes with nothing at all", function()
        assert_.len(0, Fetch.parse_header_dump(nil))
    end)
end)

describe("Fetch.parse_cache_control", function()
    it("reads max-age", function()
        assert_.equal(600, (Fetch.parse_cache_control("public, max-age=600")))
    end)

    it("takes Age off what is left", function()
        assert_.equal(500, (Fetch.parse_cache_control("max-age=600", "100")))
        assert_.equal(0, (Fetch.parse_cache_control("max-age=600", "9000")))
    end)

    it("treats no-cache as zero, whatever max-age says", function()
        assert_.equal(0, (Fetch.parse_cache_control("max-age=600, no-cache")))
    end)

    it("reports no-store", function()
        local max_age, no_store = Fetch.parse_cache_control("No-Store")
        assert_.nil_(max_age)
        assert_.truthy(no_store)
    end)

    it("ignores s-maxage and a missing header", function()
        assert_.nil_((Fetch.parse_cache_control("s-maxage=600")))
        assert_.nil_((Fetch.parse_cache_control(nil)))
    end)
end)

describe("Fetch (luasocket) cache headers", function()
    it("reports max-age less Age, and no-store, from the final response", function()
        with_fake_socket({
            ["https://x.org/feed"] = { code = 200, body = "x",
                headers = { ["cache-control"] = "max-age=300, no-store", age = "60" } },
        }, function(fetch)
            local _, _, _, info = fetch:get("https://x.org/feed")
            assert_.equal(240, info.max_age)
            assert_.truthy(info.no_store)
        end)
    end)

    it("reports nothing when there is no Cache-Control", function()
        with_fake_socket({ ["https://x.org/feed"] = { code = 200, body = "x" } }, function(fetch)
            local _, _, _, info = fetch:get("https://x.org/feed")
            assert_.nil_(info.max_age)
            assert_.falsy(info.no_store)
        end)
    end)
end)

describe("Fetch fuzz findings", function()
    local ws = string.rep(" ", 40000)

    it("parses a header with a long whitespace run in linear time", function()
        assert_.quick("parse_header_dump", function()
            local responses = Fetch.parse_header_dump("HTTP/1.1 200 OK\nX-A:  a" .. ws .. "b \r\nX-B: \n")
            assert_.equal("a" .. ws .. "b", responses[1].headers["x-a"])
            assert_.equal("", responses[1].headers["x-b"])
        end)
    end)

    it("parses Cache-Control with a long whitespace run in linear time", function()
        assert_.quick("parse_cache_control", function()
            assert_.equal(60, (Fetch.parse_cache_control("x" .. ws .. "y, max-age=60 ")))
        end)
    end)
end)

describe("Fetch (luasocket) download size cap", function()
    local function with_fake_download(chunks, body, code)
        local fakes = {
            ["socketutil"] = { set_timeout = function() end, reset_timeout = function() end },
            ["ltn12"] = { sink = { file = function(handle)
                return function(chunk)
                    if not chunk then handle:close() return 1 end
                    handle:write(chunk)
                    return 1
                end
            end } },
            ["socket.http"] = { request = function(params)
                for _, chunk in ipairs(chunks) do
                    local ok, err = params.sink(chunk)
                    if not ok then return nil, err end
                end
                params.sink(nil)
                return 1, code or 200, {}
            end },
        }
        local saved = {}
        for name, fake in pairs(fakes) do
            saved[name] = package.loaded[name]
            package.loaded[name] = fake
        end
        local ok, err = pcall(body, Fetch.new("koreader", { user_agent = "spec" }))
        for name in pairs(fakes) do package.loaded[name] = saved[name] end
        if not ok then error(err, 0) end
    end

    local path = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-fetch-cap-" .. tostring(os.time())

    it("stops and deletes a download that outgrows max_bytes", function()
        with_fake_download({ "12345", "67890", "abcde" }, function(fetch)
            os.remove(path)
            local size, err = fetch:download("http://x.org/t.srt", path, { max_bytes = 8 })
            assert_.equal(0, size)
            assert_.equal("file too large", err)
            assert_.nil_(io.open(path, "rb"))
        end)
    end)

    it("does not keep an error page, before or after a partial download", function()
        with_fake_download({ "<html>Not Found</html>" }, function(fetch)
            os.remove(path)
            local size, err = fetch:download("http://x.org/a.mp3", path)
            assert_.equal("HTTP 404", err)
            assert_.equal(0, size)
            assert_.nil_(io.open(path, "rb"))
            local handle = assert(io.open(path, "wb"))
            handle:write("partial audio")
            handle:close()
            size, err = fetch:download("http://x.org/a.mp3", path)
            assert_.equal("HTTP 404", err)
            -- Cut back to what was there, or (without ffi) started over.
            local left = io.open(path, "rb")
            local text = left and left:read("*a") or ""
            if left then left:close() end
            assert_.truthy(text == "partial audio" or text == "", "left " .. text)
            assert_.equal(#text, size)
            os.remove(path)
        end, 404)
    end)

    it("keeps one within it", function()
        with_fake_download({ "12345", "678" }, function(fetch)
            os.remove(path)
            local size, err = fetch:download("http://x.org/t.srt", path, { max_bytes = 8 })
            assert_.nil_(err)
            assert_.equal(8, size)
            os.remove(path)
        end)
    end)
end)

describe("Fetch (luasocket) download edge cases", function()
    --- Fake luasocket answering every request with `code`, `headers` and
    -- `chunks`; records the request headers.
    local function with_server(response, body)
        local seen = {}
        local fakes = {
            ["socketutil"] = { set_timeout = function() end, reset_timeout = function() end },
            ["ltn12"] = { sink = { table = function(t)
                return function(chunk) if chunk then t[#t + 1] = chunk end return 1 end
            end } },
            ["socket.http"] = { request = function(params)
                seen[#seen + 1] = params.headers
                for _, chunk in ipairs(response.chunks or {}) do
                    local ok, err = params.sink(chunk)
                    if not ok then return nil, err end
                end
                if response.fail then return nil, response.fail end
                params.sink(nil)
                return 1, response.code or 200, response.headers or {}
            end },
        }
        local saved = {}
        for name, fake in pairs(fakes) do
            saved[name] = package.loaded[name]
            package.loaded[name] = fake
        end
        local ok, err = pcall(body, Fetch.new("koreader", { user_agent = "spec" }), seen)
        for name in pairs(fakes) do package.loaded[name] = saved[name] end
        if not ok then error(err, 0) end
    end

    local path = os.tmpname() .. "-edge.mp3"
    local function put(text)
        local handle = assert(io.open(path, "wb"))
        handle:write(text)
        handle:close()
    end
    local function contents()
        local handle = io.open(path, "rb")
        if not handle then return nil end
        local text = handle:read("*a")
        handle:close()
        return text
    end

    it("counts a 416 to a resume of the whole file as the download done", function()
        put("0123456789")
        with_server({ code = 416, headers = { ["content-range"] = "bytes */10" }, chunks = { "<html>416</html>" } },
            function(fetch, seen)
                local size, err = fetch:download("http://x.org/a.mp3", path)
                assert_.nil_(err, "a complete file failed every attempt")
                assert_.equal(10, size)
                assert_.equal("bytes=10-", seen[1]["Range"])
                assert_.equal("0123456789", contents(), "the error page was left in the file")
            end)
        os.remove(path)
    end)

    it("starts over after a 416 that says the file is another length", function()
        put("0123456789")
        with_server({ code = 416, headers = { ["content-range"] = "bytes */4" } }, function(fetch)
            local size, err = fetch:download("http://x.org/a.mp3", path)
            assert_.truthy(err)
            assert_.equal(0, size)
            assert_.nil_(contents())
        end)
    end)

    it("reports an empty 200 as a failure, as the curl transport does", function()
        os.remove(path)
        with_server({ code = 200, chunks = {} }, function(fetch)
            local size, err = fetch:download("http://x.org/a.mp3", path)
            assert_.equal("server returned an empty file", err)
            assert_.equal(0, size)
        end)
    end)

    it("reports a full disk, rather than a complete download", function()
        local full = io.open("/dev/full", "wb")
        if not full then return end  -- not Linux
        full:close()
        with_server({ code = 200, chunks = { string.rep("x", 100000) } }, function(fetch)
            local _, err = fetch:download("http://x.org/a.mp3", "/dev/full")
            assert_.truthy(err, "a write that failed was reported as a finished download")
            assert_.contains(err, "cannot write the file")
        end)
    end)

    it("refuses a feed past MAX_FEED_BYTES without holding it all", function()
        local saved = Fetch.MAX_FEED_BYTES
        Fetch.MAX_FEED_BYTES = 1000
        local ok, err = pcall(with_server, { code = 200, chunks = { string.rep("<", 600), string.rep("<", 600),
            string.rep("<", 600) } }, function(fetch)
            local body, get_err = fetch:get("http://x.org/feed")
            assert_.nil_(body)
            assert_.equal("feed too large", get_err)
        end)
        Fetch.MAX_FEED_BYTES = saved
        assert_.truthy(ok, err)
    end)

    it("takes a feed within it", function()
        with_server({ code = 200, chunks = { "<rss>", "</rss>" } }, function(fetch)
            assert_.equal("<rss></rss>", (fetch:get("http://x.org/feed")))
        end)
    end)
end)

describe("Fetch (curl) option terminator and protocol restriction", function()
    it("restricts protocols to http/https and terminates options with -- in get", function()
        local real_popen = io.popen
        local seen_cmd
        io.popen = function(cmd)
            seen_cmd = cmd
            return { read = function() return "" end, close = function() return true end }
        end
        local ok, err = pcall(function()
            local fetch = Fetch.new("curl", { user_agent = "spec" })
            fetch:get("--config=/etc/passwd")
            assert_.truthy(seen_cmd, "expected curl command")
            assert_.contains(seen_cmd, "--proto '=http,https'")
            assert_.contains(seen_cmd, "--proto-redir '=http,https'")
            assert_.contains(seen_cmd, " -- '--config=/etc/passwd'")
        end)
        io.popen = real_popen
        if not ok then error(err, 0) end
    end)

    it("restricts protocols to http/https and terminates options with -- in download", function()
        local real_execute = os.execute
        local seen_cmd
        os.execute = function(cmd)
            seen_cmd = cmd
            return 1
        end
        local path = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-spec-curl-dl-" .. tostring(os.time())
        local ok, err = pcall(function()
            local fetch = Fetch.new("curl", { user_agent = "spec" })
            fetch:download("--config=/etc/passwd", path)
            assert_.truthy(seen_cmd, "expected curl command")
            assert_.contains(seen_cmd, "--proto '=http,https'")
            assert_.contains(seen_cmd, "--proto-redir '=http,https'")
            assert_.contains(seen_cmd, " -- '--config=/etc/passwd'")
        end)
        os.execute = real_execute
        os.remove(path)
        if not ok then error(err, 0) end
    end)

    it("rejects unsafe or invalid timeout and max_bytes without invoking curl", function()
        local real_popen = io.popen
        local real_execute = os.execute
        local calls = 0
        io.popen = function() calls = calls + 1 return nil end
        os.execute = function() calls = calls + 1 return 1 end
        local path = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-spec-curl-badopts-" .. tostring(os.time())
        local ok, err = pcall(function()
            local fetch = Fetch.new("curl", { user_agent = "spec" })
            for _, bad_timeout in ipairs({ "10; echo pwned", "inf", "nan", -1, 0 / 0, math.huge, {} }) do
                local body, get_err = fetch:get("https://x.org/feed", { timeout = bad_timeout })
                assert_.nil_(body)
                assert_.equal("invalid timeout", get_err, "get timeout " .. tostring(bad_timeout))
                local size, dl_err = fetch:download("https://x.org/ep.mp3", path, { timeout = bad_timeout })
                assert_.equal(0, size)
                assert_.equal("invalid timeout", dl_err, "download timeout " .. tostring(bad_timeout))
            end
            local body, get_err = fetch:get("https://x.org/feed", { timeout = 0 })
            assert_.nil_(body)
            assert_.equal("invalid timeout", get_err, "get timeout 0")
            for _, bad_max in ipairs({ "10; echo pwned", "inf", "nan", 0, -5, 0 / 0, math.huge, {} }) do
                local size, dl_err = fetch:download("https://x.org/ep.mp3", path, { max_bytes = bad_max })
                assert_.equal(0, size)
                assert_.equal("invalid max_bytes", dl_err, "download max_bytes " .. tostring(bad_max))
            end
            assert_.equal(0, calls, "curl must not be spawned for invalid timeout or max_bytes")
        end)
        io.popen = real_popen
        os.execute = real_execute
        os.remove(path)
        if not ok then error(err, 0) end
    end)
end)

describe("Fetch (luasocket) protocol restriction", function()
    local function with_split_sockets(routes, body)
        local calls = {}
        local function make_client(name)
            return { request = function(params)
                calls[#calls + 1] = { client = name, url = params.url }
                local route = routes[params.url]
                if not route then return nil, "connection refused" end
                if route.body then params.sink(route.body) end
                if params.sink then params.sink(nil) end
                return 1, route.code, route.headers or {}
            end }
        end
        local saved = {}
        local fakes = {
            ["socketutil"] = { set_timeout = function() end, reset_timeout = function() end },
            ["ltn12"] = { sink = { table = function(t)
                return function(chunk) if chunk then t[#t + 1] = chunk end return 1 end
            end } },
            ["socket.http"] = make_client("http"),
            ["ssl.https"] = make_client("https"),
        }
        for name, fake in pairs(fakes) do
            saved[name] = package.loaded[name]
            package.loaded[name] = fake
        end
        local ok, err = pcall(body, Fetch.new("koreader", { user_agent = "spec" }), calls)
        for name in pairs(fakes) do package.loaded[name] = saved[name] end
        if not ok then error(err, 0) end
    end

    it("refuses non-http(s) URLs in get without calling a client", function()
        for _, bad in ipairs({
            "file:///etc/passwd",
            "ftp://x.org/feed",
            "javascript:alert(1)",
            "http:///empty",
            "http://?token=1",
            "http://#frag",
            "http://:8080/feed",
            "http://@x.org/feed",
            "http://user@/feed",
            "http://user:pass@:8080/feed",
            "http://[]/feed",
            "https://user@[]/feed",
            "https://[not-ipv6]/feed",
            "https://[/feed",
            "https://x.org/feed\r\nX-Injected: 1",
            "https://x.org/my feed",
        }) do
            with_split_sockets({}, function(fetch, calls)
                local body, err = fetch:get(bad)
                assert_.nil_(body)
                assert_.equal("unsupported protocol", err, "unexpected err for " .. bad)
                assert_.len(0, calls, "client called for " .. bad)
            end)
        end
    end)

    it("refuses redirects to non-http(s) schemes in get", function()
        for _, target in ipairs({
            "file:///etc/passwd",
            "ftp://evil.org/feed",
            "http://?token=1",
            "http://user@/feed",
            "http://[]/feed",
            "https://user@[]/feed",
            "https://[not-ipv6]/feed",
            "https://[/feed",
            "https://evil.org/\r\nX-Injected: 1",
        }) do
            with_split_sockets({
                ["https://x.org/feed"] = { code = 302, headers = { location = target } },
            }, function(fetch, calls)
                local body, err, code = fetch:get("https://x.org/feed")
                assert_.nil_(body)
                assert_.equal("unsupported protocol", err)
                assert_.equal(302, code)
                assert_.len(1, calls, "followed redirect to " .. target)
            end)
        end
    end)

    it("does not crash or loop on non-string or empty Location headers in get", function()
        for _, bad_location in ipairs({ "", "   ", 123, { "https://evil.org/feed" } }) do
            local resets, calls = 0, 0
            local saved = {}
            local fakes = {
                ["socketutil"] = {
                    set_timeout = function() end,
                    reset_timeout = function() resets = resets + 1 end,
                },
                ["ltn12"] = { sink = { table = function(t)
                    return function(chunk) if chunk then t[#t + 1] = chunk end return 1 end
                end } },
                ["socket.http"] = { request = function() return nil, "unexpected http" end },
                ["ssl.https"] = { request = function()
                    calls = calls + 1
                    return 1, 302, { location = bad_location }
                end },
            }
            for name, fake in pairs(fakes) do
                saved[name] = package.loaded[name]
                package.loaded[name] = fake
            end
            local fetch = Fetch.new("koreader", { user_agent = "spec" })
            local ok, body, err, code = pcall(fetch.get, fetch, "https://x.org/feed")
            for name in pairs(fakes) do package.loaded[name] = saved[name] end
            assert_.truthy(ok, "get() should not raise for location type " .. type(bad_location))
            assert_.nil_(body)
            assert_.equal("HTTP 302", err)
            assert_.equal(302, code)
            assert_.equal(1, calls)
            assert_.equal(1, resets)
        end
    end)

    it("routes uppercase HTTPS redirects and URLs through ssl.https", function()
        with_split_sockets({
            ["http://x.org/feed"] = { code = 301, headers = { location = "HTTPS://x.org/feed" } },
            ["HTTPS://x.org/feed"] = { code = 200, body = "ok" },
        }, function(fetch, calls)
            local body, err = fetch:get("http://x.org/feed")
            assert_.nil_(err)
            assert_.equal("ok", body)
            assert_.len(2, calls)
            assert_.equal("http", calls[1].client)
            assert_.equal("https", calls[2].client)
        end)
    end)

    it("refuses non-http(s) URLs in download without creating the file or calling a client", function()
        for _, bad in ipairs({
            "file:///etc/passwd",
            "http://[]/ep.mp3",
            "https://user@[]/ep.mp3",
            "https://[not-ipv6]/ep.mp3",
            "https://[/ep.mp3",
        }) do
            local path = os.tmpname() .. "-proto.mp3"
            os.remove(path)
            with_split_sockets({}, function(fetch, calls)
                local size, err = fetch:download(bad, path)
                assert_.equal(0, size, bad)
                assert_.equal("unsupported protocol", err, bad)
                assert_.len(0, calls, bad)
                assert_.nil_(io.open(path, "rb"), bad)
            end)
        end
    end)

    it("routes uppercase HTTPS download URLs through ssl.https", function()
        local path = os.tmpname() .. "-proto-https.mp3"
        os.remove(path)
        with_split_sockets({
            ["HTTPS://x.org/ep.mp3"] = { code = 200, body = "audio" },
        }, function(fetch, calls)
            local size, err = fetch:download("HTTPS://x.org/ep.mp3", path)
            assert_.nil_(err)
            assert_.equal(5, size)
            assert_.len(1, calls)
            assert_.equal("https", calls[1].client)
        end)
        os.remove(path)
    end)

    it("resets socketutil timeout when client.request raises in get", function()
        local resets = 0
        local saved = {}
        local fakes = {
            ["socketutil"] = {
                set_timeout = function() end,
                reset_timeout = function() resets = resets + 1 end,
            },
            ["ltn12"] = { sink = { table = function(t)
                return function(chunk) if chunk then t[#t + 1] = chunk end return 1 end
            end } },
            ["socket.http"] = { request = function() error("boom") end },
            ["ssl.https"] = { request = function() error("boom") end },
        }
        for name, fake in pairs(fakes) do
            saved[name] = package.loaded[name]
            package.loaded[name] = fake
        end
        local fetch = Fetch.new("koreader", { user_agent = "spec" })
        local ok, body, err = pcall(fetch.get, fetch, "https://x.org/feed")
        for name in pairs(fakes) do package.loaded[name] = saved[name] end
        assert_.truthy(ok, "get() should return error instead of raising")
        assert_.nil_(body)
        assert_.contains(err, "boom")
        assert_.equal(1, resets)
    end)

    it("resets socketutil timeout and closes handle when client.request raises in download", function()
        local base = os.tmpname()
        os.remove(base)
        local path = base .. "-raise.mp3"
        os.remove(path)
        local resets = 0
        local saved = {}
        local fakes = {
            ["socketutil"] = {
                set_timeout = function() end,
                reset_timeout = function() resets = resets + 1 end,
            },
            ["socket.http"] = { request = function() error("tls explode") end },
            ["ssl.https"] = { request = function() error("tls explode") end },
        }
        for name, fake in pairs(fakes) do
            saved[name] = package.loaded[name]
            package.loaded[name] = fake
        end
        local fetch = Fetch.new("koreader", { user_agent = "spec" })
        local ok, size, err = pcall(fetch.download, fetch, "https://x.org/ep.mp3", path)
        for name in pairs(fakes) do package.loaded[name] = saved[name] end
        os.remove(path)
        assert_.truthy(ok, "download() should return error instead of raising")
        assert_.equal(0, size)
        assert_.contains(err, "tls explode")
        assert_.equal(1, resets)
    end)
end)

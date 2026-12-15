local Directory = require("net.directory")
local Opml = require("feed.opml")

-- Shaped like a real iTunes Search API answer for media=podcast, trimmed.
local RESPONSE = [[
{
 "resultCount":4,
 "results": [
{"wrapperType":"track", "kind":"podcast", "collectionId":290783428, "trackId":290783428,
 "artistName":"NPR", "collectionName":"Planet Money", "trackName":"Planet Money",
 "collectionViewUrl":"https://podcasts.apple.com/us/podcast/planet-money/id290783428?uo=4",
 "feedUrl":"https://feeds.npr.org/510289/podcast.xml", "artworkUrl100":"https://is1-ssl.mzstatic.com/x/100x100bb.jpg",
 "trackCount":300, "primaryGenreName":"Business", "genres":["Business", "Podcasts", "News"]},
{"wrapperType":"track", "kind":"podcast", "artistName":"Café 🎙 Media",
 "collectionName":"  The\n Money   Show\t", "feedUrl":"http://example.org/money.rss",
 "trackCount":12.0, "primaryGenreName":"Business"},
{"wrapperType":"track", "kind":"podcast", "collectionName":"No feed here", "artistName":"Nobody"},
{"wrapperType":"track", "kind":"podcast", "collectionName":"Planet Money again",
 "feedUrl":"http://FEEDS.npr.org/510289/podcast.xml"}
 ]
}
]]

--- A fetch whose get answers `body` (or nothing, with `err` and `code`), and
-- records the URLs it was asked for.
local function fake_fetch(body, err, code)
    local fetch = { asked = {} }
    function fetch.get(_self, url, opts)
        fetch.asked[#fetch.asked + 1] = url
        fetch.timeout = opts and opts.timeout
        if body then return body, nil, 200, { url = url } end
        return nil, err, code, { url = url }
    end
    return fetch
end

describe("Directory.url", function()
    it("asks for podcasts, encoding the term with + for spaces", function()
        local url = Directory.url("  Planet   Money & co/ü  ")
        assert_.equal("https://itunes.apple.com/search?media=podcast&entity=podcast&limit=25"
            .. "&term=Planet+Money+%26+co%2F%C3%BC", url)
    end)

    it("bounds the limit and the term, and takes a two-letter country", function()
        assert_.contains(Directory.url("x", { limit = 999 }), "limit=200&")
        assert_.contains(Directory.url("x", { limit = -4 }), "limit=1&")
        assert_.contains(Directory.url("x", { limit = 0 / 0 }), "limit=25&")
        assert_.contains(Directory.url("x", { country = "GB" }), "&country=gb")
        assert_.falsy(Directory.url("x", { country = "gb&x=1" }):find("country", 1, true))
        local long = Directory.url(("é"):rep(300))
        assert_.truthy(#long < 1000)
        assert_.falsy(long:find("%%C3$"), "cut a character in half")
    end)

    it("refuses a term that is only spaces or control characters", function()
        assert_.equal("empty", select(2, Directory.url("   \n\t ")))
        assert_.equal("empty", select(2, Directory.url(nil)))
    end)
end)

describe("Directory.parse", function()
    it("keeps title, author, genre, episode count and feed URL", function()
        local results = assert(Directory.parse(RESPONSE))
        assert_.len(2, results)
        local first = results[1]
        assert_.equal("Planet Money", first.title)
        assert_.equal("NPR", first.author)
        assert_.equal("Business", first.genre)
        assert_.equal(300, first.episodes)
        assert_.equal("https://feeds.npr.org/510289/podcast.xml", first.url)
        assert_.nil_(first.artwork, "artwork is not kept")
    end)

    it("cleans titles, drops results without a feed, and lists a feed once", function()
        local results = Directory.parse(RESPONSE)
        assert_.equal("The Money Show", results[2].title)
        assert_.equal("Caf\195\169 \240\159\142\153 Media", results[2].author)
        assert_.equal(12, results[2].episodes)
        for _, result in ipairs(results) do
            assert_.falsy(result.title == "No feed here")
            assert_.falsy(result.title == "Planet Money again", "the same feed twice")
        end
    end)

    it("gives an empty list for no results", function()
        local results = Directory.parse('{"resultCount":0,"results":[]}')
        assert_.len(0, results)
    end)

    it("refuses garbled JSON and the wrong shape", function()
        for _, body in ipairs({ "", "<html>Rate limit</html>", '{"results":', '{"results":{}', "[]",
            '{"resultCount":1}', '{"results":"x"}', ("["):rep(100000), "null" }) do
            local results, err = Directory.parse(body)
            if results then
                -- {"results":{}} is an empty object: an empty list is fine.
                assert_.len(0, results, "accepted " .. body:sub(1, 40))
            else
                assert_.equal("garbled", err)
            end
        end
        assert_.nil_(Directory.parse(("x"):rep(Directory.MAX_BODY_BYTES + 1)))
        assert_.nil_(Directory.parse(nil))
    end)

    it("drops what is not an http(s) feed, and odd field types", function()
        local results = Directory.parse([[{"results":[
            {"collectionName":"js","feedUrl":"javascript:alert(1)"},
            {"collectionName":"file","feedUrl":"file:///etc/passwd"},
            {"collectionName":"spaces","feedUrl":"https://a.example/a b"},
            {"collectionName":"user","feedUrl":"https://me@evil.example/f"},
            {"collectionName":7,"trackName":"From trackName","feedUrl":"feed://c.example/f",
             "artistName":["x"],"trackCount":-3,"primaryGenreName":{}},
            {"collectionName":"","feedUrl":"https://d.example/f"},
            "junk", 5, null,
            {"collectionName":"big","feedUrl":"https://e.example/f","trackCount":1e300}
        ]}]])
        assert_.len(2, results)
        assert_.equal("From trackName", results[1].title)
        assert_.equal("http://c.example/f", results[1].url)
        assert_.nil_(results[1].author)
        assert_.nil_(results[1].episodes)
        assert_.nil_(results[1].genre)
        assert_.nil_(results[2].episodes)
    end)

    it("keeps at most MAX_RESULTS", function()
        local items = {}
        for index = 1, 120 do
            items[index] = string.format('{"collectionName":"S%d","feedUrl":"https://x.example/%d"}', index, index)
        end
        local results = Directory.parse('{"results":[' .. table.concat(items, ",") .. "]}")
        assert_.len(Directory.MAX_RESULTS, results)
    end)
end)

describe("Directory.search", function()
    it("searches through the fetch it is given", function()
        local fetch = fake_fetch(RESPONSE)
        local results = Directory.search(fetch, "planet money")
        assert_.len(2, results)
        assert_.len(1, fetch.asked)
        assert_.contains(fetch.asked[1], "term=planet+money")
        assert_.equal(20, fetch.timeout)
    end)

    it("tells a rate limit from a network failure, and garbled answers from both", function()
        for _, code in ipairs({ 429, 403 }) do
            local results, err, kind = Directory.search(fake_fetch(nil, "HTTP " .. code, code), "x")
            assert_.nil_(results)
            assert_.equal("rate_limited", kind)
            assert_.truthy(err)
        end
        assert_.equal("network", select(3, Directory.search(fake_fetch(nil, "timeout", nil), "x")))
        assert_.equal("network", select(3, Directory.search(fake_fetch(nil, "HTTP 500", 500), "x")))
        assert_.equal("garbled", select(3, Directory.search(fake_fetch("<html>oops</html>"), "x")))
    end)

    it("makes no request for an empty term", function()
        local fetch = fake_fetch(RESPONSE)
        assert_.equal("empty", select(3, Directory.search(fetch, "  ")))
        assert_.len(0, fetch.asked)
    end)

    it("gives back URLs the subscribe path and OPML agree on", function()
        for _, result in ipairs(Directory.search(fake_fetch(RESPONSE), "money")) do
            assert_.equal(result.url, Opml.normalize_url(result.url))
        end
    end)
end)

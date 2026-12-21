-- Sibling bugs of podr#233/#234, checked here: credentials in addresses that
-- reach the screen or the library file, duplicate shows, strict durations and
-- dates, and a show's speed that has to follow a redirect.
local DateTime = require("feed.datetime")
local Library = require("library")
local Playback = require("playback")
local Queue = require("queue")
local Url = require("feed.url")

local TEMP_ROOT = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-sweep-spec-" .. tostring(os.time())
local counter = 0

local function fresh_library()
    counter = counter + 1
    local dir = TEMP_ROOT .. "/" .. counter
    os.execute("mkdir -p '" .. dir .. "'")
    return Library.new{ path = dir .. "/library.lua", download_dir = dir .. "/episodes" }, dir
end

local SECRET = "S3cr3tT0k3nAbCdEfGhIjKlMn0p"
local ELLIPSIS = "\226\128\166"

describe("Url.redact", function()
    it("drops userinfo, the query, the fragment and key-like path segments, as podr does", function()
        local cases = {
            { "https://cdn.example.com/ep.mp3?token=" .. SECRET, "https://cdn.example.com/ep.mp3?" .. ELLIPSIS },
            { "https://cdn.example.com/ep.mp3#t=" .. SECRET, "https://cdn.example.com/ep.mp3" },
            { "https://me:pw@cdn.example.com/ep.mp3", "https://cdn.example.com/ep.mp3" },
            { "https://cdn.example.com/feeds/" .. SECRET .. ".rss", "https://cdn.example.com/feeds/" .. ELLIPSIS .. ".rss" },
            { "https://cdn.example.com/2026/12/episode-twelve-the-long-title.mp3",
                "https://cdn.example.com/2026/12/episode-twelve-the-long-title.mp3" },
            { "https://example.com/feed.rss", "https://example.com/feed.rss" },
            { "https://feeds.example.com/listener/0f8fad5b-d9cb-469f-a165-70867728950e/feed",
                "https://feeds.example.com/listener/" .. ELLIPSIS .. "/feed" },
            { "HTTP://User:pw@Feeds.Example.com", "http://feeds.example.com" },
            { "https://example.com/show/", "https://example.com/show/" },
        }
        for _, case in ipairs(cases) do
            assert_.equal(case[2], Url.redact(case[1]), case[1])
        end
    end)

    it("leaves what is not a web address as it is", function()
        assert_.equal("episode-42", Url.redact("episode-42"))
        assert_.equal("", Url.redact(""))
        assert_.equal("abs:li_1/ep_2", Url.redact("abs:li_1/ep_2"))
        assert_.nil_(Url.redact(nil))
    end)

    it("redacts every address quoted in a message", function()
        local text = "curl: (22) https://u:p@x.example/a.mp3?auth=" .. SECRET .. " failed; see http://y.example/b"
        local redacted = Url.redact_text(text)
        assert_.falsy(redacted:find(SECRET, 1, true), redacted)
        assert_.falsy(redacted:find("u:p@", 1, true), redacted)
        assert_.truthy(redacted:find("https://x.example/a.mp3?" .. ELLIPSIS .. " failed", 1, true), redacted)
        assert_.truthy(redacted:find("http://y.example/b", 1, true), redacted)
    end)
end)

describe("Credentials in addresses stay off the screen and out of extra copies", function()
    it("does not keep a private feed's address as its title", function()
        local library, dir = fresh_library()
        local url = "https://me:pw@private.example.com/feed.rss?token=" .. SECRET
        local subscription = library:subscribe(url, nil)
        assert_.falsy(subscription.title:find(SECRET, 1, true), subscription.title)
        assert_.falsy(subscription.title:find("me:pw", 1, true), subscription.title)
        assert_.equal(url, subscription.url)
        library:save()
        local handle = assert(io.open(dir .. "/library.lua", "rb"))
        local text = handle:read("*a")
        handle:close()
        local _, copies = text:gsub(SECRET, "")
        assert_.equal(1, copies, "the token is written more than once")
    end)

    it("keeps a failed download's error without the address it quotes", function()
        local library = fresh_library()
        local feed = "https://x.example/feed.xml"
        library:subscribe(feed, { title = "Show" })
        local episode = { guid = "g1", feed_url = feed, title = "One",
            url = "https://cdn.example.com/1.mp3?token=" .. SECRET }
        assert_.truthy(Queue.add(library, episode, 0))
        local entry = Queue.record_failure(library, episode,
            "HTTP 403 from https://cdn.example.com/1.mp3?token=" .. SECRET, false)
        assert_.falsy(entry.last_error:find(SECRET, 1, true), entry.last_error)
        assert_.truthy(entry.last_error:find("HTTP 403", 1, true))
    end)

    it("says why an episode could not play without its address", function()
        local message = Playback.message("play", "cannot open https://x.example/1.mp3?key=" .. SECRET)
        assert_.falsy(message:find(SECRET, 1, true), message)
        message = Playback.message("backend", "no backend for https://a:b@x.example/1.mp3")
        assert_.falsy(message:find("a:b@", 1, true), message)
    end)
end)

describe("One row per show", function()
    it("treats a feed address that differs only in host case, default port or scheme as the same show", function()
        local library = fresh_library()
        local first = library:subscribe("https://feeds.example.com/show.xml", { title = "Show" })
        for _, url in ipairs({
            "https://FEEDS.Example.com/show.xml",
            "https://feeds.example.com:443/show.xml",
            "http://feeds.example.com/show.xml",
            "https://feeds.example.com/show.xml#top",
        }) do
            local subscription, was_new = library:subscribe(url, { title = "Show" })
            assert_.falsy(was_new, url)
            assert_.equal(first, subscription, url)
        end
        assert_.equal(1, #library:subscriptions())
        -- A different path is a different show.
        local _, was_new = library:subscribe("https://feeds.example.com/other.xml", { title = "Other" })
        assert_.truthy(was_new)
    end)

    it("reads a library file that lists a show twice as one show", function()
        local library, dir = fresh_library()
        library:subscribe("https://x.example/feed.xml", { title = "Show" })
        library:find("https://x.example/feed.xml").speed = 1.5
        table.insert(library.data.subscriptions,
            { url = "https://x.example/feed.xml", title = "Show again", episode_count = 0 })
        library:save()
        local again = Library.new{ path = dir .. "/library.lua" }
        assert_.equal(1, #again:subscriptions())
        assert_.equal("Show", again:subscriptions()[1].title)
        assert_.equal(1.5, again:show_speed("https://x.example/feed.xml"))
    end)
end)

describe("Durations, strictly: plain seconds or [HH:]MM:SS", function()
    it("still reads every form a feed means", function()
        local cases = { { "90", 90 }, { " 90 ", 90 }, { "3600.7", 3600 }, { "42:15", 2535 },
            { "1:02:33", 3753 }, { "75:00", 4500 }, { "0:00:59.5", 59 }, { "100:00:00", 360000 } }
        for _, case in ipairs(cases) do
            assert_.equal(case[2], DateTime.parse_duration(case[1]), case[1])
        end
    end)

    it("reads nothing from what is not one", function()
        for _, text in ipairs({ "+16", "1e3", "12abc", "0x10", "-5", "1:+2", "1:2x", "1:75:00",
            "1:-2", "1::2", ":30", "1:2:", "1:2:3:4", "Infinity", "99999999999999999999",
            "1:60", "1:.5", "1:02:.5", "1.5:30", "1:30.5:10", "1:002:03", "1:2:003" }) do
            assert_.nil_(DateTime.parse_duration(text), text)
        end
    end)
end)

describe("Publication dates, strictly: a four-digit year and a real day", function()
    it("reads nothing from what is not a date", function()
        for _, text in ipairs({ "+12026", "12026", "+012026-01-01", "Mon, 02 Jan 12006 15:04:05 GMT",
            "Episode 12", "1", "2024", "2026-02-30", "Mon, 30 Feb 2026 10:00:00 GMT", "31 Apr 2026",
            "2026-04-31T10:00:00Z", "29 Feb 2025", "2025-02-29", "2026-13-01", "2026-01-01T25:00:00Z",
            "yesterday" }) do
            assert_.nil_(DateTime.parse(text), text)
        end
    end)

    it("still reads the last day of each month, leap days included", function()
        assert_.equal(DateTime.parse("2024-03-01") - 86400, DateTime.parse("29 Feb 2024"))
        assert_.equal(DateTime.parse("2000-03-01") - 86400, DateTime.parse("2000-02-29"))
        assert_.nil_(DateTime.parse("1900-02-29"))
        assert_.equal(DateTime.parse("2026-05-01") - 86400, DateTime.parse("Thu, 30 Apr 2026 00:00:00 GMT"))
        assert_.equal(DateTime.parse("2027-01-01") - 86400, DateTime.parse("2026-12-31"))
    end)
end)

describe("A show's own speed through a redirect", function()
    local OLD, NEW = "http://x.example/feed.xml", "https://x.example/feed.xml"

    it("is set and read through the address an episode on screen still carries", function()
        local library = fresh_library()
        library:subscribe(OLD, { title = "Show" })
        library:rename_feed(OLD, NEW)
        -- Now playing holds the episode it opened with, under the old address.
        assert_.truthy(library:set_show_speed(OLD, 1.4))
        assert_.equal(1.4, library:show_speed(NEW))
        assert_.equal(1.4, library:show_speed(OLD))
        assert_.equal(1.4, library:speed_for(OLD))
    end)

    it("is kept when the show merges into one already subscribed at the new address", function()
        local library = fresh_library()
        library:subscribe(OLD, { title = "Show" })
        library:set_show_speed(OLD, 1.6)
        library:subscribe("https://other.example/feed.xml", { title = "Same show" })
        library:rename_feed(OLD, "https://other.example/feed.xml")
        assert_.equal(1, #library:subscriptions())
        assert_.equal(1.6, library:show_speed("https://other.example/feed.xml"))
    end)

    it("does not override the speed the surviving show already had", function()
        local library = fresh_library()
        library:subscribe(OLD, { title = "Show" })
        library:set_show_speed(OLD, 1.6)
        library:subscribe("https://other.example/feed.xml", { title = "Same show" })
        library:set_show_speed("https://other.example/feed.xml", 1.2)
        library:rename_feed(OLD, "https://other.example/feed.xml")
        assert_.equal(1.2, library:show_speed("https://other.example/feed.xml"))
    end)
end)

local AutoRefresh = require("autorefresh")
local Background = require("background")
local FeedCache = require("net.feedcache")
local Fetch = require("net.fetch")
local Library = require("library")

local TEMP_ROOT = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-autorefresh-spec-" .. tostring(os.time())
local counter = 0
local FEED = "https://x.example/feed.xml"
local OTHER = "https://y.example/feed.xml"
local DAY = 86400
local NOW = 1800000000

local function fresh_dir()
    counter = counter + 1
    local dir = TEMP_ROOT .. "/" .. counter
    os.execute("mkdir -p '" .. dir .. "'")
    return dir
end

local function fresh_library(urls)
    local dir = fresh_dir()
    local library = Library.new{ path = dir .. "/library.lua", download_dir = dir .. "/episodes" }
    for _, url in ipairs(urls or { FEED }) do library:subscribe(url, { title = url }) end
    return library, dir
end

--- An RSS feed whose items are numbered `from` down to `to`, newest first;
-- item n is published n days after the epoch of NOW - 100 days.
local function rss(from, to, opts)
    opts = opts or {}
    local items = {}
    for number = from, to, -1 do
        local date = opts.no_dates and "" or
            ("<pubDate>" .. os.date("!%a, %d %b %Y %H:%M:%S +0000", NOW - (100 - number) * DAY) .. "</pubDate>")
        items[#items + 1] = string.format(
            '<item><title>Episode %d</title><guid>g%d</guid>%s' ..
            '<enclosure url="https://x.example/%d.mp3" type="audio/mpeg" length="1000"/></item>',
            number, number, date, number)
    end
    return '<rss version="2.0"><channel><title>' .. (opts.title or "Show") .. '</title>' ..
        table.concat(items) .. '</channel></rss>'
end

--- A fetch that serves `routes[url]` = { body, info } (or { err, code }), and
-- records each request with its opts.
local function fake_fetch(routes)
    local fetch = { requests = {} }
    function fetch.get(_self, url, opts)
        fetch.requests[#fetch.requests + 1] = { url = url, opts = opts }
        local route = routes[url]
        if not route then return nil, "connection refused" end
        if type(route) == "function" then route = route(opts) end
        local info = {}
        for key, value in pairs(route.info or {}) do info[key] = value end
        info.url = info.url or url
        return route.body, route.err, route.code or (route.body and 200), info
    end
    return fetch
end

--- One refresh through fetch_all and apply, as the plugin does it.
local function refresh(library, routes, cache_dir, now)
    local fetch = fake_fetch(routes)
    local request = AutoRefresh.request(library, { cache_dir = cache_dir or fresh_dir() })
    local results = AutoRefresh.fetch_all(request, fetch)
    return AutoRefresh.apply(library, results, now or NOW), fetch, results
end

local function guids(list)
    local out = {}
    for index, entry in ipairs(list) do out[index] = entry.guid end
    return table.concat(out, " ")
end

describe("Auto-refresh settings", function()
    it("is off by default, every six hours and three per show when on", function()
        local settings = fresh_library():auto_refresh()
        assert_.falsy(settings.enabled)
        assert_.equal(6, settings.interval_hours)
        assert_.equal(3, settings.per_show)
        assert_.nil_(settings.last_run)
    end)

    it("persists", function()
        local library, dir = fresh_library()
        library:set_auto_refresh{ enabled = true, interval_hours = 12, per_show = 5 }
        library:save()
        local settings = Library.new{ path = dir .. "/library.lua" }:auto_refresh()
        assert_.truthy(settings.enabled)
        assert_.equal(12, settings.interval_hours)
        assert_.equal(5, settings.per_show)
    end)

    it("ignores nonsense in a hand-edited file", function()
        local library = fresh_library()
        library.data.settings = { auto_refresh = {
            enabled = "yes", interval_hours = 0 / 0, per_show = 1e9, last_run = math.huge,
        } }
        local settings = library:auto_refresh()
        assert_.falsy(settings.enabled)
        assert_.equal(6, settings.interval_hours)
        assert_.equal(3, settings.per_show)
        assert_.nil_(settings.last_run)
        library.data.settings = { auto_refresh = "on" }
        assert_.equal(6, library:auto_refresh().interval_hours)
    end)
end)

describe("AutoRefresh.due", function()
    it("never runs while off, or with nothing subscribed", function()
        local library = fresh_library()
        assert_.falsy(AutoRefresh.due(library, NOW))
        library:set_auto_refresh{ enabled = true }
        library:unsubscribe(FEED)
        local due, why = AutoRefresh.due(library, NOW)
        assert_.falsy(due)
        assert_.equal("empty", why)
    end)

    it("runs once per interval", function()
        local library = fresh_library()
        library:set_auto_refresh{ enabled = true, interval_hours = 6 }
        assert_.truthy(AutoRefresh.due(library, NOW))
        library:set_auto_refresh{ last_run = NOW }
        local due, why = AutoRefresh.due(library, NOW + 6 * 3600 - 1)
        assert_.falsy(due)
        assert_.equal("recent", why)
        assert_.truthy(AutoRefresh.due(library, NOW + 6 * 3600))
    end)

    it("treats a last run in the future as due: the clock went backwards", function()
        local library = fresh_library()
        library:set_auto_refresh{ enabled = true, last_run = NOW + 30 * DAY }
        assert_.truthy(AutoRefresh.due(library, NOW))
    end)
end)

describe("AutoRefresh.fetch_all", function()
    it("goes through the episode cache: a fresh feed costs no request", function()
        local library = fresh_library()
        local cache_dir = fresh_dir()
        local routes = { [FEED] = { body = rss(10, 1), info = { max_age = 3600, etag = '"a"' } } }
        local _summary, first = refresh(library, routes, cache_dir)
        assert_.len(1, first.requests)
        local _again, second, results = refresh(library, routes, cache_dir)
        assert_.len(0, second.requests)
        assert_.equal("fresh", results[FEED].from_cache)
    end)

    it("revalidates a stale copy and reuses it on a 304", function()
        local library = fresh_library()
        local cache_dir = fresh_dir()
        refresh(library, { [FEED] = { body = rss(10, 1), info = { etag = '"a"' } } }, cache_dir)
        local _summary, fetch, results = refresh(library, {
            [FEED] = { err = Fetch.NOT_MODIFIED, code = 304, info = {} },
        }, cache_dir)
        assert_.equal('"a"', fetch.requests[1].opts.etag)
        assert_.equal("revalidated", results[FEED].from_cache)
        assert_.len(10, results[FEED].episodes)
    end)

    it("parses only per_show plus the lookahead", function()
        local library = fresh_library()
        library:set_auto_refresh{ per_show = 2 }
        local _summary, _fetch, results = refresh(library, { [FEED] = { body = rss(80, 1) } })
        assert_.len(2 + AutoRefresh.LOOKAHEAD, results[FEED].episodes)
    end)

    it("carries on past a feed that fails", function()
        local library = fresh_library({ OTHER, FEED })
        local summary, _fetch, results = refresh(library, { [FEED] = { body = rss(3, 1) } })
        assert_.truthy(results[OTHER].error)
        assert_.len(3, results[FEED].episodes)
        assert_.equal(1, summary.refreshed)
        assert_.equal(1, summary.failed)
    end)

    it("keeps only episodes it can store, with the transcript and no show notes", function()
        local library = fresh_library()
        local body = '<rss><channel><title>S</title><item><guid>t1</guid><title>T</title>' ..
            '<description>Long notes</description>' ..
            '<podcast:transcript url="https://x.example/t.srt" type="application/srt"/>' ..
            '<enclosure url="https://x.example/1.mp3" type="audio/mpeg"/></item>' ..
            '<item><guid>bad</guid><enclosure url="ftp://x.example/2.mp3" type="audio/mpeg"/></item>' ..
            '</channel></rss>'
        local _summary, _fetch, results = refresh(library, { [FEED] = { body = body } })
        local episodes = results[FEED].episodes
        assert_.len(1, episodes)
        assert_.equal("srt", episodes[1].transcript.kind)
        assert_.nil_(episodes[1].description)
        assert_.equal(FEED, episodes[1].feed_url)
    end)
end)

describe("AutoRefresh.apply", function()
    it("lists nothing on a show's first refresh, then what is new since", function()
        local library = fresh_library()
        local summary = refresh(library, { [FEED] = { body = rss(10, 1) } })
        assert_.len(0, summary.new)
        assert_.equal(0, library:new_count())

        summary = refresh(library, { [FEED] = { body = rss(12, 1) } })
        assert_.equal("g12 g11", guids(summary.new))
        assert_.equal("g12 g11", guids(library:new_episodes(FEED)))
    end)

    it("lists at most per_show, newest first, and keeps older new ones below", function()
        local library = fresh_library()
        library:set_auto_refresh{ per_show = 3 }
        refresh(library, { [FEED] = { body = rss(10, 1) } })
        refresh(library, { [FEED] = { body = rss(11, 1) } })
        local summary = refresh(library, { [FEED] = { body = rss(16, 1) } })
        assert_.equal("g16 g15 g14", guids(summary.new))
        assert_.equal("g16 g15 g14", guids(library:new_episodes(FEED)))

        library:set_auto_refresh{ per_show = 5 }
        summary = refresh(library, { [FEED] = { body = rss(17, 1) } })
        assert_.equal("g17", guids(summary.new))
        assert_.equal("g17 g16 g15 g14", guids(library:new_episodes(FEED)))
    end)

    it("does not list the same episode twice", function()
        local library = fresh_library()
        refresh(library, { [FEED] = { body = rss(10, 1) } })
        refresh(library, { [FEED] = { body = rss(11, 1) } })
        local summary = refresh(library, { [FEED] = { body = rss(11, 1) } })
        assert_.len(0, summary.new)
        assert_.equal("g11", guids(library:new_episodes(FEED)))
    end)

    it("leaves played episodes off the list", function()
        local library = fresh_library()
        refresh(library, { [FEED] = { body = rss(10, 1) } })
        refresh(library, { [FEED] = { body = rss(12, 1) } })
        library:set_played({ feed_url = FEED, guid = "g12" }, true)
        assert_.equal("g11", guids(library:new_episodes(FEED)))
        local summary = refresh(library, { [FEED] = { body = rss(12, 1) } })
        assert_.len(0, summary.new)
        assert_.equal("g11", guids(library:new_episodes()))
    end)

    it("works on a feed without dates, by the guids at its top", function()
        local library = fresh_library()
        refresh(library, { [FEED] = { body = rss(30, 1, { no_dates = true }) } })
        local summary = refresh(library, { [FEED] = { body = rss(32, 1, { no_dates = true }) } })
        assert_.equal("g32 g31", guids(summary.new))
    end)

    it("does not list an episode seen before, even moved to the top with a new date", function()
        local library = fresh_library()
        refresh(library, { [FEED] = { body = rss(10, 1) } })
        local body = rss(10, 1):gsub("<item><title>Episode 5</title>.-</item>", "")
        body = body:gsub("<channel><title>Show</title>", "<channel><title>Show</title>" ..
            "<item><title>Episode 5</title><guid>g5</guid><pubDate>" ..
            os.date("!%a, %d %b %Y %H:%M:%S +0000", NOW - DAY) .. "</pubDate>" ..
            '<enclosure url="https://x.example/5.mp3" type="audio/mpeg"/></item>')
        local summary = refresh(library, { [FEED] = { body = body } })
        assert_.len(0, summary.new)
    end)

    it("leaves a show's list alone when its feed fails, and the clock when all fail", function()
        local library = fresh_library()
        library:set_auto_refresh{ enabled = true }
        refresh(library, { [FEED] = { body = rss(10, 1) } }, nil, NOW - DAY)
        refresh(library, { [FEED] = { body = rss(11, 1) } }, nil, NOW - DAY)
        local summary = refresh(library, {}, nil, NOW)
        assert_.equal(1, summary.failed)
        assert_.equal("g11", guids(library:new_episodes(FEED)))
        assert_.equal(NOW - DAY, library:auto_refresh().last_run)
    end)

    it("follows a permanent redirect, list and all", function()
        local library = fresh_library()
        local moved = "https://z.example/feed.xml"
        refresh(library, { [FEED] = { body = rss(10, 1) } })
        refresh(library, { [FEED] = { body = rss(11, 1) } })
        refresh(library, { [FEED] = { body = rss(12, 1), info = { moved_to = moved } } })
        assert_.truthy(library:find(moved))
        assert_.falsy(library:find(FEED))
        assert_.equal("g12 g11", guids(library:new_episodes(moved)))
        assert_.equal(moved, library:new_episodes(moved)[2].feed_url)
    end)

    it("drops the list of a show that is unsubscribed", function()
        local library = fresh_library({ FEED, OTHER })
        local routes = { [FEED] = { body = rss(10, 1) }, [OTHER] = { body = rss(5, 1) } }
        refresh(library, routes)
        refresh(library, { [FEED] = { body = rss(11, 1) }, [OTHER] = { body = rss(6, 1) } })
        assert_.equal(2, library:new_count())
        library:unsubscribe(OTHER)
        assert_.equal("g11", guids(library:new_episodes()))
        assert_.nil_(library.data.new_episodes[OTHER])
    end)

    it("does not count a copy that needed no request as a refresh", function()
        local library = fresh_library()
        local cache_dir = fresh_dir()
        local routes = { [FEED] = { body = rss(3, 1), info = { max_age = 3600 } } }
        refresh(library, routes, cache_dir)
        library:find(FEED).last_refreshed = 1
        refresh(library, routes, cache_dir)
        assert_.equal(1, library:find(FEED).last_refreshed)
    end)

    it("lists every show's new episodes newest first, and survives a reload", function()
        local library, dir = fresh_library({ FEED, OTHER })
        refresh(library, { [FEED] = { body = rss(10, 1) }, [OTHER] = { body = rss(20, 1) } })
        refresh(library, { [FEED] = { body = rss(11, 1) }, [OTHER] = { body = rss(21, 1) } })
        library:save()
        local reloaded = Library.new{ path = dir .. "/library.lua" }
        assert_.equal("g21 g11", guids(reloaded:new_episodes()))
        reloaded:dismiss_new({ feed_url = OTHER, guid = "g21" })
        assert_.equal("g11", guids(reloaded:new_episodes()))
        reloaded:clear_new()
        assert_.equal(0, reloaded:new_count())
    end)

    it("skips entries a hand-edited file broke", function()
        local library = fresh_library()
        library.data.new_episodes = { [FEED] = {
            "junk",
            { guid = "a", url = "javascript:alert(1)", title = "x" },
            { guid = "b", url = "https://x.example/b.mp3", title = "B", published = 0 / 0 },
            { guid = "b", url = "https://x.example/b.mp3", title = "B again" },
            { guid = 7, url = "https://x.example/c.mp3" },
        }, [OTHER] = "nope" }
        local list = library:new_episodes()
        assert_.equal("b", guids(list))
        assert_.nil_(list[1].published)
    end)
end)

describe("Library.slim_episode", function()
    it("keeps what playing and downloading need, checked", function()
        local slim = Library.slim_episode({
            guid = "g", url = "https://x.example/a.mp3", title = "T\1itle \255",
            duration = -5, size = 1 / 0, published = 5, description = "notes",
            transcript = { url = "https://x.example/t.vtt", kind = "vtt", type = "text/vtt" },
        }, FEED)
        assert_.equal("T itle ?", slim.title)
        assert_.nil_(slim.duration)
        assert_.nil_(slim.size)
        assert_.equal(5, slim.published)
        assert_.nil_(slim.description)
        assert_.equal("vtt", slim.transcript.kind)
    end)

    it("refuses an episode with no usable identity or audio", function()
        assert_.nil_(Library.slim_episode({ guid = "g", url = "file:///etc/passwd" }, FEED))
        assert_.nil_(Library.slim_episode({ url = "https://x.example/a.mp3" }, FEED))
        assert_.nil_(Library.slim_episode({ guid = "g", url = "https://x.example/a.mp3" }))
        assert_.nil_(Library.slim_episode("g", FEED))
    end)

    it("caps a long title without splitting a character", function()
        local slim = Library.slim_episode({ guid = "g", url = "https://x.example/a.mp3",
            title = string.rep("\195\169", 400) }, FEED)
        assert_.truthy(#slim.title <= 300)
        assert_.equal(0, #slim.title % 2)
    end)
end)

describe("AutoRefresh.start", function()
    it("runs when due, saves, and then waits for the interval", function()
        local library, dir = fresh_library()
        library:set_auto_refresh{ enabled = true }
        local fetch = fake_fetch({ [FEED] = { body = rss(5, 1) } })
        local done
        local started = AutoRefresh.start(library, {
            run = Background.run_inline, fetch = fetch, cache_dir = fresh_dir(),
            now = function() return NOW end, on_done = function(summary) done = summary end,
        })
        assert_.truthy(started)
        assert_.equal(1, done.refreshed)
        assert_.falsy(AutoRefresh.is_running())
        assert_.equal(NOW, Library.new{ path = dir .. "/library.lua" }:auto_refresh().last_run)

        local again, why = AutoRefresh.start(library, {
            run = Background.run_inline, fetch = fetch, now = function() return NOW + 60 end,
        })
        assert_.falsy(again)
        assert_.equal("recent", why)
        assert_.truthy(AutoRefresh.start(library, {
            run = Background.run_inline, fetch = fetch, cache_dir = fresh_dir(), force = true,
            now = function() return NOW + 60 end,
        }))
    end)

    it("runs one refresh at a time, and can be cancelled", function()
        local library = fresh_library()
        library:set_auto_refresh{ enabled = true }
        local cancelled = false
        local pending
        local function deferred(task, on_done)
            pending = function() on_done(true, task()) end
            return { cancel = function() cancelled = true end }
        end
        local fetch = fake_fetch({ [FEED] = { body = rss(5, 1) } })
        assert_.truthy(AutoRefresh.start(library, { run = deferred, fetch = fetch, cache_dir = fresh_dir() }))
        assert_.truthy(AutoRefresh.is_running())
        local second, why = AutoRefresh.start(library, { run = deferred, fetch = fetch, force = true })
        assert_.falsy(second)
        assert_.equal("running", why)
        pending()
        assert_.falsy(AutoRefresh.is_running())

        assert_.truthy(AutoRefresh.start(library, { run = deferred, fetch = fetch, force = true,
            cache_dir = fresh_dir() }))
        AutoRefresh.cancel()
        assert_.truthy(cancelled)
        assert_.falsy(AutoRefresh.is_running())
    end)

    it("reports a task that failed without touching the library", function()
        local library = fresh_library()
        local summary
        AutoRefresh.start(library, {
            force = true,
            run = function(_task, on_done) on_done(false, "boom") return {} end,
            on_done = function(result) summary = result end,
        })
        assert_.equal("boom", summary.error)
        assert_.nil_(library:auto_refresh().last_run)
    end)
end)

-- Keeps the cache module referenced: fetch_all builds one from the request.
assert(FeedCache.new)

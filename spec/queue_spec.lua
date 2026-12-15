local Background = require("background")
local Library = require("library")
local Queue = require("queue")
local Retention = require("retention")

local TEMP_ROOT = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-queue-spec-" .. tostring(os.time())
local counter = 0
local FEED = "https://x.example/feed.xml"

local function fresh_library()
    counter = counter + 1
    local dir = TEMP_ROOT .. "/" .. counter
    os.execute("mkdir -p '" .. dir .. "'")
    local library = Library.new{ path = dir .. "/library.lua", download_dir = dir .. "/episodes" }
    library:subscribe(FEED, { title = "Show" })
    return library, dir
end

local function episode(number, extra)
    local made = {
        guid = "g" .. number, feed_url = FEED, title = "Episode " .. number,
        url = "https://x.example/" .. number .. ".mp3", size = 1000,
    }
    for key, value in pairs(extra or {}) do made[key] = value end
    return made
end

local function titles(library)
    local out = {}
    for index, entry in ipairs(Queue.entries(library)) do out[index] = entry.guid end
    return table.concat(out, " ")
end

local function read(path)
    local handle = io.open(path, "rb")
    if not handle then return nil end
    local text = handle:read("*a")
    handle:close()
    return text
end

--- A fetch whose download serves `routes[url]`: a string body, or
-- { partial = bytes, err = message } to fail after writing some of it.
-- Records the URLs in the order they were asked for.
local function fake_fetch(routes)
    local fetch = { order = {} }
    function fetch.download(_self, url, path)
        fetch.order[#fetch.order + 1] = url
        local route = routes[url]
        if route == nil then return 0, "connection refused" end
        if type(route) == "table" then
            local handle = assert(io.open(path, "ab"))
            handle:write(route.partial or "")
            handle:close()
            local size = handle and #(read(path) or "")
            return size, route.err
        end
        local handle = assert(io.open(path, "wb"))
        handle:write(route)
        handle:close()
        return #route
    end
    return fetch
end

--- A runner that holds each job until the spec releases it.
local function deferred_runner()
    local runner = { jobs = {} }
    function runner.run(task, on_done, opts)
        local job = { cancelled = false, opts = opts }
        function job.cancel() job.cancelled = true end
        function job.finish() on_done(true, task()) end
        function job.poll() if opts and opts.on_poll then opts.on_poll(job) end end
        runner.jobs[#runner.jobs + 1] = job
        return job
    end
    function runner.last() return runner.jobs[#runner.jobs] end
    return runner
end

describe("Queue state", function()
    it("adds once, refuses what it cannot use, and survives a restart", function()
        local library, dir = fresh_library()
        assert_.truthy(Queue.add(library, episode(1), 100))
        local again, why = Queue.add(library, episode(1))
        assert_.falsy(again)
        assert_.equal("queued", why)
        assert_.equal("invalid", select(2, Queue.add(library, episode(2, { url = "file:///etc/passwd" }))))
        assert_.equal("invalid", select(2, Queue.add(library, { guid = "x", url = "https://x.example/x.mp3" })))
        library:save()
        local reloaded = Library.new{ path = dir .. "/library.lua" }
        local entries = Queue.entries(reloaded)
        assert_.len(1, entries)
        assert_.equal("Episode 1", entries[1].title)
        assert_.equal(100, entries[1].added_at)
        assert_.equal(0, entries[1].attempts)
    end)

    it("refuses an episode already downloaded, and a full queue", function()
        local library = fresh_library()
        local path = library:episode_path(episode(1))
        os.execute("mkdir -p '" .. library.download_dir .. "'")
        local handle = io.open(path, "wb") handle:write("x") handle:close()
        library:mark_downloaded(episode(1), path, 1)
        assert_.equal("downloaded", select(2, Queue.add(library, episode(1))))
        local saved = Queue.MAX_ENTRIES
        Queue.MAX_ENTRIES = 2
        Queue.add(library, episode(2))
        Queue.add(library, episode(3))
        local ok, why = Queue.add(library, episode(4))
        Queue.MAX_ENTRIES = saved
        assert_.falsy(ok)
        assert_.equal("full", why)
    end)

    it("reorders and cancels", function()
        local library = fresh_library()
        for number = 1, 4 do Queue.add(library, episode(number)) end
        assert_.equal(1, Queue.move(library, 3, 1))
        assert_.equal("g3 g1 g2 g4", titles(library))
        assert_.equal(4, Queue.move(library, 1, 99))
        assert_.equal("g1 g2 g4 g3", titles(library))
        assert_.equal("g2", Queue.cancel(library, 2).guid)
        assert_.equal("g1 g4 g3", titles(library))
        Queue.remove_episode(library, episode(3))
        assert_.equal("g1 g4", titles(library))
        assert_.nil_(Queue.move(library, 9, 1))
    end)

    it("checks a saved queue entry by entry", function()
        local library = fresh_library()
        library.data.queue = {
            "junk",
            { guid = "a", feed_url = FEED, url = "https://x.example/a.mp3", title = "A",
                attempts = 0 / 0, last_error = "bad\nline\255", failed = true },
            { guid = "a", feed_url = FEED, url = "https://x.example/a.mp3", title = "A twice" },
            { guid = "b", feed_url = FEED, url = "https://x.example/b.mp3", attempts = 99 },
            { guid = "c", feed_url = FEED, url = "javascript:x" },
            { guid = "d", url = "https://x.example/d.mp3" },
        }
        local entries = Queue.entries(library)
        assert_.len(2, entries)
        assert_.equal(0, entries[1].attempts)
        -- "failed" is what the count says, not what the file says.
        assert_.nil_(entries[1].failed)
        assert_.equal("bad line?", entries[1].last_error)
        assert_.equal(Queue.MAX_ATTEMPTS, entries[2].attempts)
        assert_.truthy(entries[2].failed)
        assert_.equal("(untitled episode)", entries[2].title)
        library.data.queue = "not a list"
        assert_.len(0, Queue.entries(library))
    end)

    it("counts failures up to the cap; progress does not count; retry clears", function()
        local library = fresh_library()
        Queue.add(library, episode(1))
        Queue.record_failure(library, episode(1), "HTTP 500", false)
        Queue.record_failure(library, episode(1), "interrupted", true)
        local entry = Queue.entries(library)[1]
        assert_.equal(1, entry.attempts)
        assert_.equal("interrupted", entry.last_error)
        for _ = 1, Queue.MAX_ATTEMPTS do Queue.record_failure(library, episode(1), "HTTP 500") end
        entry = Queue.entries(library)[1]
        assert_.truthy(entry.failed)
        assert_.nil_(Queue.next(library))
        assert_.equal(0, Queue.pending(library))
        Queue.retry(library, 1)
        assert_.equal(0, Queue.entries(library)[1].attempts)
        assert_.equal("g1", Queue.next(library).guid)
    end)
end)

describe("Queue.download_now (the Download button)", function()
    it("puts a new episode first, or moves a queued one first, clearing its failures", function()
        local library = fresh_library()
        Queue.add(library, episode(1))
        Queue.add(library, episode(2))
        assert_.truthy(Queue.download_now(library, episode(3), 100))
        assert_.equal("g3 g1 g2", titles(library))
        for _ = 1, Queue.MAX_ATTEMPTS do Queue.record_failure(library, episode(2), "HTTP 500") end
        assert_.truthy(Queue.entries(library)[3].failed)
        assert_.truthy(Queue.download_now(library, episode(2)))
        assert_.equal("g2 g3 g1", titles(library))
        assert_.equal(0, Queue.entries(library)[1].attempts)
        assert_.nil_(Queue.entries(library)[1].failed)
        assert_.equal("invalid", select(2, Queue.download_now(library, episode(4, { url = "ftp://x/4.mp3" }))))
        assert_.equal("g2 g3 g1", titles(library))
    end)

    it("refuses an episode already downloaded", function()
        local library = fresh_library()
        local path = library:episode_path(episode(1))
        os.execute("mkdir -p '" .. library.download_dir .. "'")
        local handle = io.open(path, "wb") handle:write("x") handle:close()
        library:mark_downloaded(episode(1), path, 1)
        assert_.equal("downloaded", select(2, Queue.download_now(library, episode(1))))
        assert_.len(0, Queue.entries(library))
    end)

    it("is picked next by a run already going, and reports itself downloading", function()
        local library = fresh_library()
        Queue.add(library, episode(1))
        Queue.add(library, episode(2))
        local runner = deferred_runner()
        local fetch = fake_fetch({ ["https://x.example/1.mp3"] = "1", ["https://x.example/2.mp3"] = "2",
            ["https://x.example/3.mp3"] = "3" })
        Queue.start(library, { run = runner.run, fetch = fetch })
        assert_.truthy(Queue.is_downloading(episode(1)))
        -- The Download button, mid-run: episode 3 goes after the one running.
        Queue.download_now(library, episode(3))
        assert_.equal("running", select(2, Queue.start(library, { run = runner.run })))
        runner.last().finish()
        assert_.truthy(Queue.is_downloading(episode(3)))
        assert_.falsy(Queue.is_downloading(episode(2)))
        runner.last().finish()
        runner.last().finish()
        assert_.equal("https://x.example/1.mp3 https://x.example/3.mp3 https://x.example/2.mp3",
            table.concat(fetch.order, " "))
        assert_.falsy(Queue.is_downloading(episode(3)))
    end)

    it("a failed download by hand stays queued and is retried on the next run", function()
        local library = fresh_library()
        Queue.download_now(library, episode(1))
        Queue.start(library, { run = Background.run_inline, fetch = fake_fetch({}) })
        local entry = Queue.entries(library)[1]
        assert_.equal("g1", entry.guid)
        assert_.equal(1, entry.attempts)
        Queue.start(library, { run = Background.run_inline,
            fetch = fake_fetch({ ["https://x.example/1.mp3"] = "one" }) })
        assert_.truthy(library:is_downloaded(episode(1)))
        assert_.len(0, Queue.entries(library))
    end)
end)

describe("Queue runs", function()
    it("downloads in order, one at a time, with transcripts, then sweeps once", function()
        local library, dir = fresh_library()
        Queue.add(library, episode(2))
        Queue.add(library, episode(1, { transcript = { url = "https://x.example/1.srt", kind = "srt" } }))
        local fetch = fake_fetch({
            ["https://x.example/2.mp3"] = "two",
            ["https://x.example/1.mp3"] = "one",
            ["https://x.example/1.srt"] = "1\n00:00:01,000 --> 00:00:02,000\nHello\n",
        })
        local sweeps, finished = 0, nil
        assert_.truthy(Queue.start(library, {
            run = Background.run_inline, fetch = fetch,
            sweep = function() sweeps = sweeps + 1 end,
            on_finished = function(summary) finished = summary end,
        }))
        assert_.equal("https://x.example/2.mp3 https://x.example/1.mp3 https://x.example/1.srt",
            table.concat(fetch.order, " "))
        assert_.len(2, finished.downloaded)
        assert_.equal(1, sweeps)
        assert_.falsy(Queue.is_running())
        local reloaded = Library.new{ path = dir .. "/library.lua" }
        assert_.len(0, Queue.entries(reloaded))
        assert_.truthy(reloaded:is_downloaded(episode(1)))
        assert_.equal("one", read(reloaded:episode(episode(1)).path))
        assert_.truthy(reloaded:transcript_path(episode(1)))
        assert_.equal("Episode 2", reloaded:episode(episode(2)).title)
    end)

    it("tries each episode once a run, and records what failed", function()
        local library = fresh_library()
        Queue.add(library, episode(1))
        Queue.add(library, episode(2))
        Queue.add(library, episode(3))
        local fetch = fake_fetch({
            ["https://x.example/2.mp3"] = "two",
            ["https://x.example/3.mp3"] = { partial = "th", err = "download interrupted (partial file kept)" },
        })
        local finished
        Queue.start(library, { run = Background.run_inline, fetch = fetch,
            on_finished = function(summary) finished = summary end })
        assert_.len(3, fetch.order)
        assert_.len(1, finished.downloaded)
        assert_.len(2, finished.failed)
        local entries = Queue.entries(library)
        assert_.equal("g1 g3", titles(library))
        assert_.equal(1, entries[1].attempts)
        assert_.equal("connection refused", entries[1].last_error)
        -- Episode 3 got part of the way: no attempt counted, partial kept.
        assert_.equal(0, entries[2].attempts)
        assert_.equal("th", read(library:episode_path(episode(3))))

        -- The next run resumes episode 3 from its partial file.
        local resumed = fake_fetch({ ["https://x.example/3.mp3"] = { partial = "ree" } })
        Queue.start(library, { run = Background.run_inline, fetch = resumed })
        assert_.equal("three", read(library:episode(episode(3)).path))
        assert_.equal("g1", titles(library))
    end)

    it("gives up after MAX_ATTEMPTS runs until retried", function()
        local library = fresh_library()
        Queue.add(library, episode(1))
        local fetch = fake_fetch({})
        for _ = 1, Queue.MAX_ATTEMPTS do
            assert_.truthy(Queue.start(library, { run = Background.run_inline, fetch = fetch }))
        end
        assert_.len(Queue.MAX_ATTEMPTS, fetch.order)
        local started, why = Queue.start(library, { run = Background.run_inline, fetch = fetch })
        assert_.falsy(started)
        assert_.equal("empty", why)
        Queue.retry(library, 1)
        assert_.truthy(Queue.start(library, { run = Background.run_inline, fetch = fetch }))
    end)

    it("drops an episode downloaded some other way since it was queued", function()
        local library = fresh_library()
        Queue.add(library, episode(1))
        local path = library:episode_path(episode(1))
        os.execute("mkdir -p '" .. library.download_dir .. "'")
        local handle = io.open(path, "wb") handle:write("x") handle:close()
        library:mark_downloaded(episode(1), path, 1)
        local fetch = fake_fetch({})
        Queue.start(library, { run = Background.run_inline, fetch = fetch })
        assert_.len(0, fetch.order)
        assert_.len(0, Queue.entries(library))
    end)

    it("runs one at a time, reports progress, and stops without counting a failure", function()
        local library = fresh_library()
        Queue.add(library, episode(1, { size = 10 }))
        Queue.add(library, episode(2))
        local runner = deferred_runner()
        local finished
        local fetch = fake_fetch({ ["https://x.example/1.mp3"] = "0123456789", ["https://x.example/2.mp3"] = "two" })
        assert_.truthy(Queue.start(library, { run = runner.run, fetch = fetch,
            on_finished = function(summary) finished = summary end }))
        assert_.len(1, runner.jobs)
        assert_.equal("running", select(2, Queue.start(library, { run = runner.run })))

        -- Progress is the size on disk at the last poll.
        local path = library:episode_path(episode(1))
        os.execute("mkdir -p '" .. library.download_dir .. "'")
        local handle = io.open(path, "wb") handle:write("01234") handle:close()
        runner.last().poll()
        local progress = Queue.progress()
        assert_.equal("g1", progress.guid)
        assert_.equal(5, progress.bytes)
        assert_.equal(10, progress.total)

        assert_.truthy(Queue.stop())
        assert_.truthy(runner.jobs[1].cancelled)
        assert_.truthy(finished.stopped)
        assert_.falsy(Queue.is_running())
        assert_.nil_(Queue.progress())
        assert_.equal(0, Queue.entries(library)[1].attempts)
        assert_.equal("01234", read(path))
    end)

    it("cancelling the episode downloading moves on to the next", function()
        local library = fresh_library()
        Queue.add(library, episode(1))
        Queue.add(library, episode(2))
        local runner = deferred_runner()
        local fetch = fake_fetch({ ["https://x.example/2.mp3"] = "two" })
        Queue.start(library, { run = runner.run, fetch = fetch })
        Queue.cancel(library, 1)
        assert_.truthy(runner.jobs[1].cancelled)
        assert_.len(2, runner.jobs)
        assert_.equal("g2", Queue.progress().guid)
        runner.last().finish()
        assert_.falsy(Queue.is_running())
        assert_.truthy(library:is_downloaded(episode(2)))
        assert_.falsy(library:is_downloaded(episode(1)))
        -- A late result from the cancelled job changes nothing.
        runner.jobs[1].finish()
        assert_.falsy(library:is_downloaded(episode(1)))
    end)
end)

describe("Queue and retention", function()
    local function downloaded(library, number, day)
        local made = episode(number)
        local path = library:episode_path(made)
        os.execute("mkdir -p '" .. library.download_dir .. "'")
        local handle = io.open(path, "wb") handle:write("x") handle:close()
        library:mark_downloaded(made, path, 1)
        library:episode(made).downloaded_at = day * 86400
        return made, path
    end

    it("never deletes a queued episode, and keeps a run's downloads until it ends", function()
        local library = fresh_library()
        library:set_retention{ enabled = true, keep_latest = 1, played_days = 0 }
        local old = downloaded(library, 1, 1)
        library:set_played(old, true)
        downloaded(library, 2, 2)
        -- Episode 1 is played and over the cap, but queued again (say, to
        -- replace a file that went bad): it stays.
        library.data.queue = { Library.slim_episode(old) }
        local plan = Retention.plan(library)
        for _, deletion in ipairs(plan) do assert_.falsy(deletion.guid == "g1", "deleted a queued episode") end

        library.data.queue = nil
        Queue.add(library, episode(3))
        Queue.add(library, episode(4))
        local runner = deferred_runner()
        local fetch = fake_fetch({ ["https://x.example/3.mp3"] = "3", ["https://x.example/4.mp3"] = "4" })
        local swept = {}
        Queue.start(library, { run = runner.run, fetch = fetch, sweep = function()
            swept = Retention.sweep(library, { protected = Queue.protected(library) }).deleted
        end })
        runner.last().finish()
        -- Mid-run, with episode 3 downloaded and 4 still queued, a sweep from
        -- elsewhere (opening the podcast list) leaves both alone.
        local mid = Retention.sweep(library, { protected = Queue.protected(library) })
        for _, deletion in ipairs(mid.deleted) do
            assert_.falsy(deletion.guid == "g3" or deletion.guid == "g4", "deleted " .. deletion.guid)
        end
        assert_.truthy(library:is_downloaded(episode(3)))
        runner.last().finish()
        -- The run's own sweep, at the end, keeps both: they are fresh, so the
        -- cap does not count them until they have had a week to be played.
        assert_.falsy(Queue.is_running())
        assert_.len(0, swept)
        assert_.truthy(library:is_downloaded(episode(3)))
        assert_.truthy(library:is_downloaded(episode(4)))
        -- A week on, the cap applies to them as to any download.
        local later = os.time() + Retention.FRESH_DAYS * 86400 + 60
        Retention.sweep(library, { now = later })
        local left = (library:is_downloaded(episode(3)) and 1 or 0) + (library:is_downloaded(episode(4)) and 1 or 0)
        assert_.equal(1, left)
    end)
end)

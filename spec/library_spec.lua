local Library = require("library")

local TEMP_ROOT = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-spec-" .. tostring(os.time())
local counter = 0

local function fresh_library()
    counter = counter + 1
    local dir = TEMP_ROOT .. "/" .. counter
    os.execute("mkdir -p '" .. dir .. "'")
    return Library.new{
        path = dir .. "/library.lua",
        download_dir = dir .. "/episodes",
    }, dir
end

local function episode(overrides)
    local base = { guid = "guid-1", url = "http://x/ep1.mp3", duration = 600 }
    for key, value in pairs(overrides or {}) do base[key] = value end
    return base
end

describe("Library.serialize", function()
    it("writes NaN and infinity so that the file still loads", function()
        local library, dir = fresh_library()
        library:subscribe("http://x/feed.xml", { title = "Show" })
        local subscription = library:find("http://x/feed.xml")
        subscription.a, subscription.b, subscription.c = 0 / 0, math.huge, -math.huge
        assert_.truthy(library:save())
        local reloaded = Library.new{ path = dir .. "/library.lua" }
        local again = reloaded:find("http://x/feed.xml")
        assert_.truthy(again, "the library did not load")
        assert_.truthy(again.a ~= again.a)
        assert_.equal(math.huge, again.b)
        assert_.equal(-math.huge, again.c)
    end)

    it("round-trips through load()", function()
        local library, dir = fresh_library()
        library:subscribe("http://x/feed.xml", { title = "Show \"quoted\"", author = "A" })
        library:set_position(episode(), 42)
        assert_.truthy(library:save())

        local reloaded = Library.new{ path = dir .. "/library.lua" }
        assert_.len(1, reloaded:subscriptions())
        assert_.equal('Show "quoted"', reloaded:subscriptions()[1].title)
        assert_.equal(42, reloaded:position(episode()))
    end)

    it("emits a stable, sorted file so writes are diffable", function()
        local text = Library.serialize{ b = 1, a = 2, list = { "x", "y" } }
        assert_.truthy(text:find('%["a"%]') < text:find('%["b"%]'))
        assert_.contains(text, '"x"')
    end)

    it("starts empty when there is no file yet", function()
        local library = Library.new{ path = TEMP_ROOT .. "/nonexistent/library.lua" }
        assert_.len(0, library:subscriptions())
    end)
end)

describe("Library subscriptions", function()
    it("adds once and reports whether it was new", function()
        local library = fresh_library()
        local _, first = library:subscribe("http://x/feed.xml", { title = "Show" })
        local _, second = library:subscribe("http://x/feed.xml", { title = "Show Renamed" })
        assert_.truthy(first)
        assert_.falsy(second)
        assert_.len(1, library:subscriptions())
        assert_.equal("Show Renamed", library:subscriptions()[1].title)
    end)

    it("removes by URL", function()
        local library = fresh_library()
        library:subscribe("http://x/feed.xml", { title = "Show" })
        assert_.truthy(library:unsubscribe("http://x/feed.xml"))
        assert_.falsy(library:unsubscribe("http://x/feed.xml"))
        assert_.len(0, library:subscriptions())
    end)

    it("records the episode count only from a complete parse", function()
        local library = fresh_library()
        library:subscribe("http://x/feed.xml", { title = "Show" })
        local capped = { channel = { title = "Show" }, episodes = { {}, {} } }
        library:record_refresh("http://x/feed.xml", capped, false)
        assert_.equal(0, library:subscriptions()[1].episode_count)
        library:record_refresh("http://x/feed.xml", capped, true)
        assert_.equal(2, library:subscriptions()[1].episode_count)
    end)
end)

describe("Library:episode_path", function()
    it("derives a stable name from the guid", function()
        local library = fresh_library()
        local first = library:episode_path(episode())
        assert_.equal(first, library:episode_path(episode()))
        assert_.contains(first, "guid-1.mp3")
    end)

    it("sanitises a guid that would escape the download directory", function()
        -- A guid is publisher-supplied text, and this one is a path traversal.
        local path = fresh_library():episode_path(episode{ guid = "../../etc/passwd" })
        assert_.falsy(path:find("%.%./"), "traversal must not survive: " .. path)
    end)

    it("keeps the audio extension, and falls back to mp3", function()
        local library = fresh_library()
        assert_.contains(library:episode_path(episode{ url = "http://x/a.m4a" }), ".m4a")
        assert_.contains(library:episode_path(episode{ url = "http://x/a.mp3?t=1" }), ".mp3")
        assert_.contains(library:episode_path(episode{ url = "http://x/stream" }), ".mp3")
    end)
end)

describe("Library episode state", function()
    it("survives a refresh replacing the episode list", function()
        -- The reason state is keyed by guid and stored apart from the feed.
        local library = fresh_library()
        library:set_position(episode(), 120)
        library:record_refresh("http://x/feed.xml",
            { channel = {}, episodes = {} }, true)
        assert_.equal(120, library:position(episode()))
    end)

    it("marks an episode played within a minute of the end", function()
        local library = fresh_library()
        library:set_position(episode{ duration = 600 }, 300)
        assert_.falsy(library:is_played(episode()))
        library:set_position(episode{ duration = 600 }, 545)
        assert_.truthy(library:is_played(episode()))
    end)

    it("does not mark played when the duration is unknown", function()
        local library = fresh_library()
        -- Built explicitly: `episode{ duration = nil }` cannot remove the
        -- default, since a nil value in a table literal is simply absent.
        library:set_position({ guid = "guid-1", url = "http://x/ep1.mp3" }, 99999)
        assert_.falsy(library:is_played(episode()))
    end)

    it("clears the position when explicitly marked played", function()
        local library = fresh_library()
        library:set_position(episode(), 120)
        library:set_played(episode(), true)
        assert_.equal(0, library:position(episode()))
        assert_.truthy(library:is_played(episode()))
        library:set_played(episode(), false)
        assert_.falsy(library:is_played(episode()))
    end)

    it("never returns a negative position", function()
        local library = fresh_library()
        library:set_position(episode(), -50)
        assert_.equal(0, library:position(episode()))
    end)

    it("ignores non-finite and unparseable positions without overwriting saved state or marking played", function()
        local library = fresh_library()
        local ep = episode{ duration = 600 }
        local notified = 0
        library.on_progress = function() notified = notified + 1 end
        library:set_position(ep, 120)
        assert_.equal(1, notified)
        for _, bad in ipairs({ 0 / 0, math.huge, -math.huge, "nan", "inf", "abc" }) do
            library:set_position(ep, bad)
            assert_.equal(120, library:position(ep), tostring(bad))
            assert_.falsy(library:is_played(ep), tostring(bad))
        end
        assert_.equal(1, notified)
    end)

    it("reports a download only while the file is actually there", function()
        local library, dir = fresh_library()
        local path = dir .. "/episodes/ep.mp3"
        os.execute("mkdir -p '" .. dir .. "/episodes'")
        assert_.falsy(library:is_downloaded(episode()))

        local handle = io.open(path, "w")
        handle:write("audio")
        handle:close()
        library:mark_downloaded(episode(), path, 5)
        assert_.truthy(library:is_downloaded(episode()))

        -- A file deleted behind our back, e.g. by the user tidying up storage.
        os.remove(path)
        assert_.falsy(library:is_downloaded(episode()))
    end)

    it("forgetting a download removes the file and the state", function()
        local library, dir = fresh_library()
        os.execute("mkdir -p '" .. dir .. "/episodes'")
        local path = dir .. "/episodes/ep.mp3"
        local handle = io.open(path, "w"); handle:write("x"); handle:close()
        library:mark_downloaded(episode(), path, 1)
        library:forget_download(episode())
        assert_.falsy(library:is_downloaded(episode()))
        assert_.nil_(io.open(path, "r"))
    end)

    it("never deletes a download file the library says lives outside download_dir", function()
        local library, dir = fresh_library()
        local outside = dir .. "/precious.mp3"
        local handle = io.open(outside, "w"); handle:write("keep"); handle:close()
        library:mark_downloaded(episode(), outside, 4)
        library:forget_download(episode())
        assert_.falsy(library:is_downloaded(episode()))
        local check = io.open(outside, "r")
        assert_.truthy(check, "file outside download_dir must not be deleted")
        assert_.equal("keep", check:read("*a"))
        check:close()
    end)
end)

describe("Library episode state across feeds", function()
    local A, B = "https://a.org/feed", "https://b.org/feed"

    it("keeps the same guid in two feeds apart", function()
        local library = fresh_library()
        library:set_position(episode{ feed_url = A }, 100)
        library:set_position(episode{ feed_url = B }, 200)
        assert_.equal(100, library:position(episode{ feed_url = A }))
        assert_.equal(200, library:position(episode{ feed_url = B }))
    end)

    it("migrates a legacy guid-only entry to the first feed that asks", function()
        local library, dir = fresh_library()
        local handle = io.open(dir .. "/library.lua", "w")
        handle:write('return { subscriptions = {}, episode_state = { ["guid-1"] = { position = 42 } } }')
        handle:close()
        library = Library.new{ path = dir .. "/library.lua" }

        assert_.equal(42, library:position(episode{ feed_url = A }))
        -- Claimed: it now belongs to A, and B does not inherit it.
        assert_.equal(0, library:position(episode{ feed_url = B }))
        assert_.nil_(library.data.episode_state["guid-1"])

        assert_.truthy(library:save())
        local reloaded = Library.new{ path = dir .. "/library.lua" }
        assert_.equal(42, reloaded:position(episode{ feed_url = A }))
        local text = io.open(dir .. "/library.lua"):read("*a")
        assert_.falsy(text:find("episode_state", 1, true), "empty legacy table is dropped")
    end)

    it("still serves an episode with no feed from the legacy table", function()
        local library = fresh_library()
        library:set_position(episode(), 30)
        assert_.equal(30, library.data.episode_state["guid-1"].position)
        assert_.equal(30, library:position(episode()))
    end)

    it("gives same-guid episodes of different feeds different files", function()
        local library = fresh_library()
        local a = library:episode_path(episode{ feed_url = A })
        local b = library:episode_path(episode{ feed_url = B })
        assert_.truthy(a ~= b)
        assert_.contains(a, "guid-1.mp3")
    end)
end)

describe("Library redirects and conditional refresh", function()
    local OLD, NEW = "http://x.org/feed", "https://x.org/feed"

    it("renames a subscription and carries its episode state", function()
        local library = fresh_library()
        library:subscribe(OLD, { title = "Show" })
        library:apply_refresh(OLD, { validators = true, etag = '"1"' })
        library:set_position(episode{ feed_url = OLD }, 77)

        local subscription = library:rename_feed(OLD, NEW)
        assert_.equal(NEW, subscription.url)
        assert_.nil_(library:find(OLD))
        assert_.nil_(subscription.etag, "validators belong to the old URL")
        assert_.equal(77, library:position(episode{ feed_url = NEW }))
    end)

    it("merges into an existing subscription at the new URL", function()
        local library = fresh_library()
        library:subscribe(OLD, { title = "Old" })
        library:subscribe(NEW, { title = "New" })
        library:set_position(episode{ feed_url = OLD, guid = "only-old" }, 5)
        local subscription = library:rename_feed(OLD, NEW)
        assert_.len(1, library:subscriptions())
        assert_.equal("New", subscription.title)
        assert_.equal(5, library:position(episode{ feed_url = NEW, guid = "only-old" }))
    end)

    it("follows moved_to from a refresh", function()
        local library = fresh_library()
        library:subscribe(OLD, { title = "Show" })
        library:apply_refresh(OLD, { moved_to = NEW, count = 3, validators = true, etag = '"n"' })
        local subscription = library:find(NEW)
        assert_.equal(3, subscription.episode_count)
        assert_.equal('"n"', subscription.etag)
        assert_.deep_equal({ etag = '"n"' }, library:validators(NEW))
    end)

    it("stores validators as a pair, and keeps the count on a 304", function()
        local library = fresh_library()
        library:subscribe(OLD, { title = "Show" })
        library:apply_refresh(OLD, { count = 9, validators = true,
            etag = '"1"', last_modified = "Tue, 15 Jan 2026 04:47:54 GMT" })
        library:apply_refresh(OLD, { not_modified = true, validators = true, etag = '"1"' })
        local subscription = library:find(OLD)
        assert_.equal(9, subscription.episode_count)
        assert_.nil_(subscription.last_modified, "server stopped sending it")
        assert_.truthy(subscription.last_refreshed)
    end)

    it("leaves validators alone on a refresh that does not set them", function()
        local library = fresh_library()
        library:subscribe(OLD, { title = "Show" })
        library:apply_refresh(OLD, { validators = true, etag = '"1"' })
        library:record_refresh(OLD, { channel = {}, episodes = {} }, false)
        assert_.equal('"1"', library:find(OLD).etag)
    end)
end)

describe("Library download paths (fuzz findings)", function()
    local FEED = "http://x/feed"

    local function distinct(guid_a, guid_b)
        local library = fresh_library()
        local a = library:episode_path(episode{ guid = guid_a, feed_url = FEED })
        local b = library:episode_path(episode{ guid = guid_b, feed_url = FEED })
        assert_.truthy(a ~= b, guid_a .. " and " .. guid_b .. " share " .. a)
    end

    it("gives guids that sanitise alike different files", function()
        distinct("日本", "中国")
        distinct("ep/1", "ep?1")
    end)

    it("gives long guids that share their last 96 bytes different files", function()
        local tail = string.rep("x", 96)
        distinct("https://a.example/1/" .. tail, "https://a.example/2/" .. tail)
    end)

    it("keeps a readable, bounded, sanitised name", function()
        local path = fresh_library():episode_path(episode{ guid = string.rep("é/", 200), feed_url = FEED })
        local name = path:match("[^/]+$")
        assert_.truthy(#name < 128, name)
        assert_.falsy(name:find("[^%w%-%._]"), name)
    end)

    it("finds a download made under the old naming through its stored path", function()
        local library, dir = fresh_library()
        os.execute("mkdir -p '" .. dir .. "/episodes'")
        local old = dir .. "/episodes/6e770aa3-guid-1.mp3"
        local handle = io.open(old, "w"); handle:write("x"); handle:close()
        library:mark_downloaded(episode{ feed_url = FEED }, old, 1)
        assert_.truthy(library:is_downloaded(episode{ feed_url = FEED }))
    end)

    it("does not delete a file another episode still records as its download", function()
        -- Two episodes downloaded to one file before the guid was tagged.
        local library, dir = fresh_library()
        os.execute("mkdir -p '" .. dir .. "/episodes'")
        local shared = dir .. "/episodes/6e770aa3-______.mp3"
        local handle = io.open(shared, "w"); handle:write("x"); handle:close()
        local a, b = episode{ guid = "日本", feed_url = FEED }, episode{ guid = "中国", feed_url = FEED }
        library:mark_downloaded(a, shared, 1)
        library:mark_downloaded(b, shared, 1)

        library:forget_download(b)
        assert_.falsy(library:is_downloaded(b))
        assert_.truthy(library:is_downloaded(a))

        library:forget_download(a)
        assert_.nil_(io.open(shared, "r"))
    end)
end)

describe("Library redirects: everything keyed by the feed's URL follows", function()
    local Queue = require("queue")
    local UpNext = require("upnext")
    local OLD, NEW = "http://x.org/feed", "https://x.org/feed"

    local function slim(feed_url, guid)
        return { guid = guid or "g1", feed_url = feed_url, url = "http://x.org/" .. (guid or "g1") .. ".mp3",
            title = "Episode", duration = 600 }
    end

    it("moves the download queue and up next to the new URL", function()
        local library = fresh_library()
        library:subscribe(OLD, { title = "Show" })
        assert_.truthy(Queue.add(library, slim(OLD), 1))
        assert_.truthy(UpNext.add(library, slim(OLD), 1))
        library:rename_feed(OLD, NEW)
        assert_.truthy(Queue.contains(library, slim(NEW)), "the queued download was left under the old URL")
        assert_.truthy(UpNext.contains(library, slim(NEW)), "up next was left under the old URL")
        assert_.equal(NEW, Queue.entries(library)[1].feed_url)
        assert_.equal(NEW, UpNext.entries(library)[1].feed_url)
    end)

    it("keeps one entry, in the earlier place, when both URLs were listed", function()
        local library = fresh_library()
        library:subscribe(OLD, { title = "Show" })
        UpNext.add(library, slim(NEW, "a"), 1)
        UpNext.add(library, slim(OLD, "b"), 1)
        UpNext.add(library, slim(OLD, "a"), 1)
        UpNext.entries(library)   -- checked, and so cached, before the move
        library:rename_feed(OLD, NEW)
        local entries = UpNext.entries(library)
        assert_.len(2, entries)
        assert_.equal("a", entries[1].guid)
        assert_.equal("b", entries[2].guid)
    end)

    it("saves the moved lists, and they read back under the new URL", function()
        local library, dir = fresh_library()
        library:subscribe(OLD, { title = "Show" })
        Queue.add(library, slim(OLD), 1)
        UpNext.add(library, slim(OLD, "u"), 1)
        library:rename_feed(OLD, NEW)
        library:save()
        local reloaded = Library.new{ path = dir .. "/library.lua", download_dir = dir .. "/episodes" }
        assert_.truthy(Queue.contains(reloaded, slim(NEW)))
        assert_.truthy(UpNext.contains(reloaded, slim(NEW, "u")))
    end)

    it("lets an episode table from before the move (the one playing) write under the new URL", function()
        local library = fresh_library()
        library:subscribe(OLD, { title = "Show" })
        local playing = slim(OLD)
        library:set_position(playing, 30)
        UpNext.add(library, slim(OLD, "next"), 1)
        library:rename_feed(OLD, NEW)
        library:set_position(playing, 90)
        assert_.equal(90, library:position(slim(NEW)), "the position went under the old URL")
        assert_.nil_(library.data.episodes_by_feed[OLD], "state was recreated under the old URL")
        assert_.truthy(UpNext.remove_episode(library, slim(OLD, "next")), "up next did not find it")
        library:set_played(playing, true)
        assert_.truthy(library:is_played(slim(NEW)))
    end)

    it("records a running download that finishes after the move under the new URL", function()
        local library = fresh_library()
        library:subscribe(OLD, { title = "Show" })
        local queued = slim(OLD)
        Queue.add(library, queued, 1)
        local entry = Queue.entries(library)[1]
        library:rename_feed(OLD, NEW)
        -- What the run does when the download it started before the move ends.
        library:mark_downloaded(entry, library.download_dir .. "/x.mp3", 10)
        assert_.truthy(Queue.remove_episode(library, entry), "the finished download stayed queued")
        assert_.equal(library.download_dir .. "/x.mp3", library:episode(slim(NEW)).path)
        Queue.add(library, slim(OLD, "f"), 1)
        local failing = Queue.entries(library)[1]
        library:rename_feed(NEW, "https://y.org/feed")
        assert_.truthy(Queue.record_failure(library, failing, "boom", false), "a failure was not recorded")
    end)

    it("follows a chain of moves, and a move back", function()
        local library = fresh_library()
        library:subscribe(OLD, { title = "Show" })
        local playing = slim(OLD)
        library:rename_feed(OLD, NEW)
        library:rename_feed(NEW, "https://z.org/feed")
        assert_.equal("https://z.org/feed", library:current_feed_url(OLD))
        library:rename_feed("https://z.org/feed", OLD)
        assert_.equal(OLD, library:current_feed_url(NEW))
        assert_.equal(OLD, library:current_feed_url(OLD))
        library:set_position(playing, 12)
        assert_.equal(12, library:position(slim(OLD)))
    end)

    it("merges state that is under both URLs: played wins, else the later place", function()
        local library = fresh_library()
        library:subscribe(OLD, { title = "Old" })
        library:subscribe(NEW, { title = "New" })
        library:set_played(slim(OLD, "p"), true)
        library:set_position(slim(NEW, "p"), 40)
        library:set_position(slim(OLD, "q"), 300)
        library:set_position(slim(NEW, "q"), 20)
        library:mark_downloaded(slim(OLD, "d"), library.download_dir .. "/d.mp3", 5)
        library:set_position(slim(NEW, "d"), 1)
        library:rename_feed(OLD, NEW)
        assert_.truthy(library:is_played(slim(NEW, "p")), "the played mark was lost")
        assert_.equal(300, library:position(slim(NEW, "q")))
        assert_.equal(library.download_dir .. "/d.mp3", library:episode(slim(NEW, "d")).path,
            "the download was forgotten, and its file left behind")
    end)
end)

describe("Library file corruption", function()
    local function write(path, text)
        local handle = assert(io.open(path, "wb"))
        handle:write(text)
        handle:close()
    end
    local function read(path)
        local handle = io.open(path, "rb")
        if not handle then return nil end
        local text = handle:read("*a")
        handle:close()
        return text
    end

    it("sets a file that does not read aside instead of saving over it", function()
        local library, dir = fresh_library()
        library:subscribe("http://x/a", { title = "A" })
        library:save()
        local path = dir .. "/library.lua"
        local good = read(path)
        write(path, good:sub(1, #good - 20))
        local reloaded = Library.new{ path = path }
        reloaded:save()
        assert_.equal(good:sub(1, #good - 20), read(path .. ".corrupt"), "the damaged file was lost")
    end)

    it("falls back on the copy the last save kept", function()
        local library, dir = fresh_library()
        local path = dir .. "/library.lua"
        library:subscribe("http://x/a", { title = "A" })
        library:save()
        library:subscribe("http://x/b", { title = "B" })
        library:save()
        assert_.truthy(read(path .. ".old"), "no copy kept")
        -- A power cut on FAT can leave the file empty.
        write(path, "")
        local reloaded = Library.new{ path = path }
        assert_.len(1, reloaded:subscriptions(), "the subscriptions were lost")
        assert_.equal("http://x/a", reloaded:subscriptions()[1].url)
        -- A crash between the save's two renames leaves no file at all.
        os.remove(path)
        os.remove(path .. ".corrupt")
        reloaded = Library.new{ path = path }
        assert_.len(1, reloaded:subscriptions())
    end)

    it("reads a library with values of the wrong type without raising", function()
        local _, dir = fresh_library()
        local path = dir .. "/library.lua"
        write(path, [[return { subscriptions = { "x", 5, { url = 7 }, { url = "http://x/a", title = "A" } },
            episodes_by_feed = { ["http://x/a"] = { g = 5, h = { position = 9 } }, [3] = {}, b = "x" },
            episode_state = "nope" }]])
        local ok, err = pcall(function()
            local library = Library.new{ path = path }
            assert_.deep_equal({ "http://x/a" }, library:feed_urls())
            assert_.equal(0, library:position({ guid = "g", feed_url = "http://x/a" }))
            assert_.equal(9, library:position({ guid = "h", feed_url = "http://x/a" }))
            assert_.equal(0, library:position({ guid = "g" }))
            library:set_played({ guid = "g", feed_url = "http://x/a" }, true)
            assert_.truthy(library:save())
        end)
        assert_.truthy(ok, err)
        ok, err = pcall(function()
            write(path, "return { subscriptions = 'x', episodes_by_feed = 5 }")
            local library = Library.new{ path = path }
            library:subscribe("http://x/b", {})
            library:position({ guid = "g", feed_url = "u" })
        end)
        assert_.truthy(ok, err)
    end)

    it("gives the file nothing to call", function()
        local _, dir = fresh_library()
        local path = dir .. "/library.lua"
        write(path, "os.remove(" .. string.format("%q", dir .. "/canary") .. ") return { subscriptions = {} }")
        write(dir .. "/canary", "x")
        Library.new{ path = path }
        assert_.truthy(read(dir .. "/canary"), "the library file ran code")
    end)

    it("leaves the file whole when two processes save it at once", function()
        local _, dir = fresh_library()
        local path = dir .. "/race.lua"
        local here = debug.getinfo(1, "S").source:match("^@(.*)/spec/[^/]+$") or "."
        local script = dir .. "/writer.lua"
        write(script, [[
package.path = arg[1] .. "/podcast.koplugin/?.lua;" .. package.path
local Library = require("library")
local text = "return " .. string.format("%q", string.rep(arg[3], 200000))
local failed = 0
for _ = 1, 40 do
    if not Library.write_atomically(arg[2], text) then failed = failed + 1 end
end
io.write(failed, " ")
]])
        local function quote(text) return "'" .. text:gsub("'", "'\\''") .. "'" end
        local command = string.format("(luajit %s %s %s A & luajit %s %s %s B & wait)",
            quote(script), quote(here), quote(path), quote(script), quote(here), quote(path))
        local pipe = io.popen(command)
        local failures = pipe:read("*a")
        pipe:close()
        -- A failed write is not harmless: the feed cache forgets the feed,
        -- deleting its body, when it cannot write one.
        assert_.equal("0 0 ", failures, "writes failed (each writer's count)")
        local chunk = loadfile(path)
        assert_.truthy(chunk, "the file was left broken")
        local value = chunk()
        assert_.truthy(value == string.rep("A", 200000) or value == string.rep("B", 200000),
            "the two writers' bytes were mixed")
        local leftovers = io.popen("ls " .. quote(dir)):read("*a")
        assert_.falsy(leftovers:find("%.tmp"), "a temporary file was left: " .. leftovers)
    end)
end)

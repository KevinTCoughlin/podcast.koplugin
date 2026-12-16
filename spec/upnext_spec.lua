-- Up next: the list itself (upnext.lua), whether playback ran to its end,
-- what it takes to start an episode (playback.lua), and the list surviving
-- the library file -- including a file that is missing, corrupt or edited by
-- hand.

local Library = require("library")
local NullBackend = require("koaudio.backends.null")
local Playback = require("playback")
local Player = require("koaudio.player")
local UpNext = require("upnext")

local TEMP_ROOT = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-upnext-spec-" .. tostring(os.time())
local counter = 0
local FEED = "https://x.example/feed.xml"

local function fresh_dir()
    counter = counter + 1
    local dir = TEMP_ROOT .. "/" .. counter
    os.execute("mkdir -p '" .. dir .. "'")
    return dir
end

local function fresh_library()
    local dir = fresh_dir()
    return Library.new{ path = dir .. "/library.lua", download_dir = dir .. "/episodes" }, dir
end

local function reload(library)
    return Library.new{ path = library.path, download_dir = library.download_dir }
end

local function write(path, text)
    local handle = assert(io.open(path, "wb"))
    handle:write(text)
    handle:close()
end

local function episode(number, extra)
    local made = {
        guid = "g" .. number, feed_url = FEED, title = "Episode " .. number,
        url = "https://x.example/" .. number .. ".mp3", duration = 1800,
    }
    for key, value in pairs(extra or {}) do made[key] = value end
    return made
end

local function guids(library)
    local out = {}
    for index, entry in ipairs(UpNext.entries(library)) do out[index] = entry.guid end
    return table.concat(out, " ")
end

describe("Up next: the list", function()
    it("adds to the end, puts Play next first, and never holds an episode twice", function()
        local library = fresh_library()
        assert_.truthy(UpNext.add(library, episode(1), 100))
        assert_.truthy(UpNext.add(library, episode(2), 101))
        local ok, why = UpNext.add(library, episode(1))
        assert_.falsy(ok)
        assert_.equal("queued", why)
        assert_.truthy(UpNext.play_next(library, episode(3)))
        assert_.equal("g3 g1 g2", guids(library))
        -- Play next on one already there moves it rather than adding it.
        assert_.truthy(UpNext.play_next(library, episode(2)))
        assert_.equal("g2 g3 g1", guids(library))
        assert_.equal(3, UpNext.count(library))
    end)

    it("keeps the same episode of two shows apart", function()
        local library = fresh_library()
        UpNext.add(library, episode(1))
        assert_.truthy(UpNext.add(library, episode(1, { feed_url = "https://y.example/feed" })))
        assert_.equal(2, UpNext.count(library))
    end)

    it("moves, removes and clears", function()
        local library = fresh_library()
        for number = 1, 4 do UpNext.add(library, episode(number)) end
        assert_.equal(1, UpNext.move(library, 3, -5))
        assert_.equal("g3 g1 g2 g4", guids(library))
        assert_.equal(4, UpNext.move(library, 1, 99))
        assert_.equal("g1 g2 g4 g3", guids(library))
        assert_.nil_(UpNext.move(library, 9, 1))
        assert_.equal("g2", UpNext.remove(library, 2).guid)
        assert_.equal("g4", UpNext.remove_episode(library, episode(4)).guid)
        assert_.nil_(UpNext.remove_episode(library, episode(9)))
        assert_.equal("g1 g3", guids(library))
        UpNext.clear(library)
        assert_.equal(0, UpNext.count(library))
        assert_.nil_(library.data.up_next, "an empty list is still written to the file")
    end)

    it("refuses an episode it could not play later, and one past the cap", function()
        local library = fresh_library()
        for _, bad in ipairs({
            episode(1, { url = "javascript:alert(1)" }),
            episode(1, { url = "file:///etc/passwd" }),
            episode(1, { guid = "" }),
            episode(1, { feed_url = 5 }),
            "not an episode",
        }) do
            local ok, why = UpNext.add(library, bad)
            assert_.falsy(ok)
            assert_.equal("invalid", why)
        end
        for number = 1, UpNext.MAX_ENTRIES do assert_.truthy(UpNext.add(library, episode(number))) end
        local ok, why = UpNext.add(library, episode(UpNext.MAX_ENTRIES + 1))
        assert_.falsy(ok)
        assert_.equal("full", why)
        ok, why = UpNext.play_next(library, episode(UpNext.MAX_ENTRIES + 1))
        assert_.falsy(ok)
        assert_.equal("full", why)
        -- Moving one already there to the front still works when full.
        assert_.truthy(UpNext.play_next(library, episode(7)))
        assert_.equal("g7", UpNext.entries(library)[1].guid)
    end)

    it("keeps only what it needs of an episode, an Audiobookshelf book's files included", function()
        local library = fresh_library()
        local book = episode(1, {
            feed_url = "abs:lib-1", description = ("notes "):rep(1000),
            tracks = { { url = "https://abs.example/api/items/1/file/1", duration = 600 },
                { url = "https://abs.example/api/items/1/file/2", duration = 700 } },
        })
        assert_.truthy(UpNext.add(library, book))
        local entry = UpNext.entries(library)[1]
        assert_.nil_(entry.description, "show notes went into the library file")
        assert_.len(2, entry.tracks)
        assert_.equal(700, entry.tracks[2].duration)
    end)

    it("finds the first entry that can play, leaving those before it", function()
        local library = fresh_library()
        for number = 1, 3 do UpNext.add(library, episode(number)) end
        local entry, index = UpNext.first_playable(library, function(candidate) return candidate.guid == "g2" end)
        assert_.equal("g2", entry.guid)
        assert_.equal(2, index)
        assert_.nil_(UpNext.first_playable(library, function() return false end))
        assert_.equal("g1 g2 g3", guids(library))
    end)
end)

describe("Up next: in the library file", function()
    it("survives a save and a reload, in order", function()
        local library = fresh_library()
        for number = 1, 3 do UpNext.add(library, episode(number), 1000 + number) end
        UpNext.move(library, 3, 1)
        assert_.truthy(library:save())
        local again = reload(library)
        assert_.equal("g3 g1 g2", guids(again))
        assert_.equal(1003, UpNext.entries(again)[1].added_at)
        assert_.equal("https://x.example/3.mp3", UpNext.entries(again)[1].url)
    end)

    it("is empty with no library file at all", function()
        local dir = fresh_dir()
        local library = Library.new{ path = dir .. "/missing/library.lua", download_dir = dir .. "/episodes" }
        assert_.equal(0, UpNext.count(library))
        assert_.truthy(UpNext.add(library, episode(1)))
        assert_.truthy(library:save(), "could not write a library where there was none")
        assert_.equal("g1", guids(reload(library)))
    end)

    it("is empty, and does not raise, with a corrupt library file", function()
        for _, text in ipairs({
            "return {",                              -- cut short mid-write
            "\0\1\2\255garbage",                       -- not Lua at all
            "error('boom')",                           -- raises when loaded
            "return 42",                               -- not a table
            "return { up_next = 'g1 g2' }",            -- not a list
            "return { up_next = 7 }",
            "return { up_next = { 1, true, 'x', {}, { guid = {} } } }",
        }) do
            local library = fresh_library()
            write(library.path, text)
            local again = reload(library)
            assert_.equal(0, UpNext.count(again), "read entries from: " .. text)
            assert_.truthy(UpNext.add(again, episode(1)), "could not add after: " .. text)
            assert_.truthy(again:save())
            assert_.equal("g1", guids(reload(again)), "did not write a clean list after: " .. text)
        end
    end)

    it("drops what a hand edit broke and keeps the rest", function()
        local library = fresh_library()
        write(library.path, [[return { up_next = {
            { guid = "g1", feed_url = "https://x.example/feed.xml", url = "https://x.example/1.mp3", title = "One" },
            { guid = "g2", feed_url = "https://x.example/feed.xml", url = "ftp://x.example/2.mp3", title = "Two" },
            { guid = "g1", feed_url = "https://x.example/feed.xml", url = "https://x.example/1b.mp3" },
            { guid = "g3", feed_url = "https://x.example/feed.xml", url = "https://x.example/3.mp3",
              title = "Three\0\n", duration = 0/0, added_at = 1/0 },
            "g4",
        } }]])
        local again = reload(library)
        assert_.equal("g1 g3", guids(again))
        local third = UpNext.entries(again)[2]
        assert_.equal("Three  ", third.title)
        assert_.nil_(third.duration, "kept a NaN duration")
        assert_.equal(0, third.added_at, "kept an infinite added_at")
    end)

    it("reads back at most MAX_ENTRIES", function()
        local library = fresh_library()
        local list = {}
        for number = 1, UpNext.MAX_ENTRIES + 20 do list[number] = episode(number) end
        library.data.up_next = list
        assert_.truthy(library:save())
        assert_.equal(UpNext.MAX_ENTRIES, UpNext.count(reload(library)))
    end)

    it("checks a list replaced under it, not only the first one it read", function()
        local library = fresh_library()
        UpNext.add(library, episode(1))
        assert_.equal(1, UpNext.count(library))
        library.data.up_next = { episode(2), { guid = "bad" } }
        assert_.equal("g2", guids(library))
    end)
end)

describe("Up next: whether playback ran to its end", function()
    local item = { url = "https://x.example/1.mp3" }

    it("is mpv's end of file: an error with no message, near the end", function()
        assert_.truthy(UpNext.ran_to_end("error", { error = "" }, item, 1795, 1800))
        assert_.truthy(UpNext.ran_to_end("error", {}, item, 1745, 1800))
        assert_.truthy(UpNext.ran_to_end("stopped", {}, item, 1790, 1800))
    end)

    it("takes a book's own end position over the last one seen", function()
        assert_.truthy(UpNext.ran_to_end("error", { error = "", elapsed = 3600 }, item, 3500, 3600))
        assert_.truthy(UpNext.ran_to_end("stopped", { elapsed = "1799" }, item, nil, 1800))
    end)

    it("is never a stop by hand or by the sleep timer, which clear the item", function()
        assert_.falsy(UpNext.ran_to_end("stopped", {}, nil, 1799, 1800))
    end)

    it("is never an error with a message, a cut-short file or a state that is still playing", function()
        assert_.falsy(UpNext.ran_to_end("error", { error = "HTTP 404" }, item, 1799, 1800))
        assert_.falsy(UpNext.ran_to_end("error", { error = "the audio ended early" }, item, 1799, 1800))
        assert_.falsy(UpNext.ran_to_end("error", { error = "" }, item, 900, 1800))
        assert_.falsy(UpNext.ran_to_end("playing", { elapsed = 1800 }, item, 1800, 1800))
        assert_.falsy(UpNext.ran_to_end("paused", {}, item, 1800, 1800))
    end)

    it("needs a length: without one a dropped stream looks like an end", function()
        assert_.falsy(UpNext.ran_to_end("error", { error = "" }, item, 1800, nil))
        assert_.falsy(UpNext.ran_to_end("error", { error = "" }, item, 1800, 0))
        assert_.falsy(UpNext.ran_to_end("error", { error = "" }, item, 1800, 0 / 0))
        assert_.falsy(UpNext.ran_to_end("error", { error = "" }, item, nil, 1800))
    end)

    it("scales the margin for a short episode, but not below ten seconds", function()
        assert_.truthy(UpNext.ran_to_end("error", { error = "" }, item, 31, 40))
        assert_.falsy(UpNext.ran_to_end("error", { error = "" }, item, 25, 40))
        assert_.truthy(UpNext.ran_to_end("error", { error = "" }, item, 290, 300))
        assert_.falsy(UpNext.ran_to_end("error", { error = "" }, item, 260, 300))
    end)
end)

describe("Starting an episode (playback.lua)", function()
    local function player()
        return Player.new{ backend_instance = NullBackend.new{ scripted = {
            { state = "playing", elapsed = "0", duration = "1800" },
        } } }
    end

    it("streams with the network up, and says so without it", function()
        local library = fresh_library()
        local p = player()
        local ok, why = Playback.start{ library = library, player = p, episode = episode(1), online = false }
        assert_.falsy(ok)
        assert_.equal("offline", why)
        assert_.contains(Playback.message(why), "no connection")
        assert_.falsy(Playback.can_play(library, episode(1), false))
        assert_.truthy(Playback.can_play(library, episode(1), true))
        assert_.truthy(Playback.start{ library = library, player = p, episode = episode(1), online = true })
        assert_.equal("https://x.example/1.mp3", p.item.url)
    end)

    it("plays the download offline, at the show's speed, from the saved place", function()
        local library, dir = fresh_library()
        library:subscribe(FEED, { title = "Show" })
        library:set_show_speed(FEED, 1.5)
        local path = dir .. "/1.mp3"
        write(path, "audio")
        library:mark_downloaded(episode(1), path, 5)
        library:set_position(episode(1), 600)
        assert_.truthy(Playback.can_play(library, episode(1), false))
        local p = player()
        local scheduled = {}
        assert_.truthy(Playback.start{
            library = library, player = p, episode = episode(1), online = false, resume = true,
            schedule = function(seconds, fn) scheduled[#scheduled + 1] = fn end,
        })
        assert_.equal(path, p.item.url)
        assert_.equal(1.5, p.speed)
        -- The seek waits for the backend to report that it plays.
        assert_.len(1, scheduled)
        scheduled[1]()
        local calls = p.backend.calls
        assert_.equal("seek_to", calls[#calls].verb)
        assert_.equal(600, calls[#calls].arg)
    end)

    it("does not seek an episode that was replaced before it opened", function()
        local library = fresh_library()
        library:set_position(episode(1), 600)
        local p = player()
        local scheduled = {}
        assert_.truthy(Playback.start{ library = library, player = p, episode = episode(1), online = true,
            resume = true, schedule = function(_seconds, fn) scheduled[#scheduled + 1] = fn end })
        assert_.truthy(Playback.start{ library = library, player = p, episode = episode(2), online = true })
        scheduled[1]()
        for _, call in ipairs(p.backend.calls) do
            assert_.falsy(call.verb == "seek_to", "seeked the episode that came after")
        end
    end)

    it("says why when there is no backend, or it will not start", function()
        local library = fresh_library()
        local none = Player.new{ backend_instance = NullBackend.new{} }
        none.backend = nil
        none.unavailable_reason = function() return "no mpv" end
        none.is_usable = function() return false end
        local ok, why, detail = Playback.start{ library = library, player = none, episode = episode(1), online = true }
        assert_.falsy(ok)
        assert_.equal("backend", why)
        assert_.contains(Playback.message(why, detail), "no mpv")

        local failing = player()
        failing.backend.fail_play = "device busy"
        ok, why, detail = Playback.start{ library = library, player = failing, episode = episode(1), online = true }
        assert_.falsy(ok)
        assert_.equal("play", why)
        assert_.contains(Playback.message(why, detail), "device busy")
    end)

    it("asks the source for an Audiobookshelf stream's sign-in, and stops when it has none", function()
        local library = fresh_library()
        local p = player()
        local source = { stream_item = function(_self, _episode, item)
            item.headers = { Authorization = "Bearer t" }
            return true
        end }
        assert_.truthy(Playback.start{ library = library, player = p, episode = episode(1, { feed_url = "abs:1" }),
            online = true, source = source })
        assert_.equal("Bearer t", p.item.headers.Authorization)
        source.stream_item = function() return nil, "signed out" end
        local ok, why, detail = Playback.start{ library = library, player = player(),
            episode = episode(1, { feed_url = "abs:1" }), online = true, source = source }
        assert_.falsy(ok)
        assert_.equal("play", why)
        assert_.contains(Playback.message(why, detail), "signed out")
    end)
end)

os.execute("rm -rf '" .. TEMP_ROOT .. "'")

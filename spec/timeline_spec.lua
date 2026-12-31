-- One timeline over several files (timeline.lua), and the backend wrapper
-- that plays a book of several files as one (multitrack.lua), driven by a
-- scripted backend that behaves like mpv: a status per poll, `error` with
-- no message at the end of a file, seeks lost before the file has opened.

local MultiTrack = require("multitrack")
local Player = require("koaudio.player")
local Timeline = require("timeline")

local function tracks_of(lengths)
    local list = {}
    for index, length in ipairs(lengths) do
        list[index] = { url = "https://abs.example.com/api/items/b/file/" .. index, duration = length }
    end
    return list
end

describe("Timeline: positions across files", function()
    local tracks = Timeline.normalize(tracks_of({ 90, 100, 30.5 }))

    it("lays the files end to end, whatever offsets the server sent", function()
        local raw = tracks_of({ 90, 100 })
        raw[2].start = 12345
        local laid = Timeline.normalize(raw)
        assert_.equal(0, laid[1].start)
        assert_.equal(90, laid[2].start)
        assert_.equal(190, Timeline.total(laid))
        assert_.equal(12345, raw[2].start, "the input was changed")
    end)

    it("finds the file and the offset for a place in the book, and back", function()
        assert_.deep_equal({ 1, 0 }, { Timeline.locate(tracks, 0) })
        assert_.deep_equal({ 1, 89.5 }, { Timeline.locate(tracks, 89.5) })
        -- A boundary belongs to the file that starts there.
        assert_.deep_equal({ 2, 0 }, { Timeline.locate(tracks, 90) })
        assert_.deep_equal({ 3, 10 }, { Timeline.locate(tracks, 200) })
        assert_.equal(200, Timeline.position(tracks, 3, 10))
        assert_.equal(90, Timeline.position(tracks, 2, 0))
    end)

    it("clamps places before the start and past the end", function()
        assert_.deep_equal({ 1, 0 }, { Timeline.locate(tracks, -5) })
        assert_.deep_equal({ 1, 0 }, { Timeline.locate(tracks, 0 / 0) })
        assert_.deep_equal({ 3, 30.5 }, { Timeline.locate(tracks, 1e9) })
        assert_.equal(220.5, Timeline.position(tracks, 3, 99))
        assert_.equal(90, Timeline.position(tracks, 2, -1))
        assert_.nil_(Timeline.position(tracks, 4, 0))
    end)

    it("refuses a book with a file of unknown length", function()
        assert_.nil_(Timeline.normalize({}))
        assert_.nil_(Timeline.normalize(tracks_of({ 90, 0 })))
        assert_.nil_(Timeline.normalize({ { url = "x", duration = 0 / 0 } }))
        assert_.nil_(Timeline.normalize({ { url = "x" } }))
        assert_.nil_(Timeline.normalize("tracks"))
    end)

    it("maps every place to a file and back, over random file lengths", function()
        -- Seeded, so a failure is the same failure next time.
        math.randomseed(20261215)
        for _round = 1, 300 do
            local lengths = {}
            for index = 1, math.random(1, 40) do
                -- From a 1-second file to a 3-hour one, fractions included.
                lengths[index] = math.random() < 0.2 and math.random(1, 5) or math.random() * 10800 + 0.001
            end
            local laid = assert(Timeline.normalize(tracks_of(lengths)))
            local total = Timeline.total(laid)
            local previous_index = 1
            local places = {}
            for probe = 1, 50 do places[probe] = math.random() * total end
            -- Every boundary, exactly, too.
            for index = 2, #laid do places[#places + 1] = laid[index].start end
            table.sort(places)
            for _, place in ipairs(places) do
                local index, offset = Timeline.locate(laid, place)
                assert_.truthy(index >= 1 and index <= #laid, "no such file")
                assert_.truthy(offset >= 0 and offset < laid[index].duration,
                    string.format("offset %s outside file %d of %s", offset, index, laid[index].duration))
                assert_.truthy(math.abs(Timeline.position(laid, index, offset) - place) < 1e-6,
                    "the place did not come back")
                assert_.truthy(index >= previous_index, "a later place in an earlier file")
                previous_index = index
            end
            -- And from the other side: every file and offset.
            for index = 1, #laid do
                local offset = math.random() * laid[index].duration * 0.999
                local back_index, back_offset = Timeline.locate(laid, Timeline.position(laid, index, offset))
                assert_.equal(index, back_index)
                assert_.truthy(math.abs(back_offset - offset) < 1e-6)
            end
        end
    end)
end)

--- A backend like mpv's, scripted: `report(status)` sets what the next
-- polls say; `finish()` ends the file the way mpv does.
local function fake_backend(opts)
    opts = opts or {}
    local backend = {
        name = "fake",
        capabilities = { pause = true, seek = true, volume = true, speed = true, headers = true },
        calls = {},
        status = nil,
        running = false,
    }
    function backend:play(item, play_opts)
        self.calls[#self.calls + 1] = { "play", item.url, item.headers, play_opts and play_opts.speed }
        self.running = true
        self.opened = false
        self.url = item.url
        self.status = { state = "buffering", elapsed = 0 }
        return true
    end
    function backend:stop() self.calls[#self.calls + 1] = { "stop" }; self.running = false; return true end
    function backend:pause() self.calls[#self.calls + 1] = { "pause" }; return true end
    function backend:resume() self.calls[#self.calls + 1] = { "resume" }; return true end
    function backend:set_volume(level) self.calls[#self.calls + 1] = { "volume", level }; return true end
    function backend:set_speed(rate) self.calls[#self.calls + 1] = { "speed", rate }; return true end
    function backend:seek(seconds)
        self.calls[#self.calls + 1] = { "seek", seconds }
        if self.opened then self.status.elapsed = (self.status.elapsed or 0) + seconds end
        return true
    end
    if not opts.no_seek_to then
        function backend:seek_to(seconds)
            self.calls[#self.calls + 1] = { "seek_to", seconds }
            -- Lost until the file has opened, as mpv drops it.
            if self.opened then self.status.elapsed = seconds end
            return true
        end
    end
    function backend:poll() return self.status end
    function backend:is_running() return self.running end
    --- The file opens and plays from `elapsed`.
    function backend:opens(elapsed)
        self.opened = true
        self.status = { state = "playing", elapsed = elapsed or 0, duration = 0 }
    end
    function backend:at(elapsed) self.status = { state = "playing", elapsed = elapsed } end
    function backend:finish() self.status = { state = "error", error = "" }; self.running = false end
    function backend:last(verb)
        for index = #self.calls, 1, -1 do
            if self.calls[index][1] == verb then return self.calls[index] end
        end
        return nil
    end
    return backend
end

local function book_player(lengths, backend_opts)
    local backend = fake_backend(backend_opts)
    local player = MultiTrack.install(Player.new{ backend_instance = backend })
    local item = { url = "first", title = "Book", kind = "file", tracks = tracks_of(lengths) }
    return player, backend, item
end

describe("MultiTrack: a book of several files as one", function()
    it("leaves anything without tracks alone", function()
        local backend = fake_backend()
        local player = MultiTrack.install(Player.new{ backend_instance = backend })
        assert_.truthy(player:play{ url = "https://x.example/ep.mp3", kind = "file" })
        backend:opens(42)
        player:tick()
        assert_.equal(42, player.status.elapsed)
        assert_.equal(0, player.status.duration)
        player.backend:seek_to(10)
        assert_.deep_equal({ "seek_to", 10 }, backend:last("seek_to"))
        MultiTrack.install(player)
        assert_.equal(backend, player.backend.inner, "installed twice")
        assert_.truthy(player:can_change_speed())
    end)

    it("has only the methods its backend has", function()
        local backend = fake_backend{ no_seek_to = true }
        local wrapped = MultiTrack.wrap(backend)
        assert_.nil_(wrapped.seek_to)
        assert_.truthy(wrapped.seek)
        assert_.deep_equal(backend.capabilities, wrapped.capabilities)
    end)

    it("starts in the file that holds the place, and reports the place in the book", function()
        local player, backend, item = book_player({ 90, 100, 30 })
        item.start = 130
        assert_.truthy(player:play(item))
        assert_.equal(tracks_of({ 0, 0 })[2].url, backend.calls[1][2])
        -- Before the file opens: the place, not the start of the file.
        player:tick()
        assert_.equal(130, player.status.elapsed)
        assert_.equal(220, player.status.duration)
        backend:opens(0)
        player:tick()
        assert_.deep_equal({ "seek_to", 40 }, backend:last("seek_to"))
        assert_.equal(130, player.status.elapsed)
        backend:at(45)
        player:tick()
        assert_.equal(135, player.status.elapsed)
    end)

    it("does not report the start of a file while a seek into it lands", function()
        local player, backend, item = book_player({ 90, 100 })
        item.start = 150
        player:play(item)
        backend:opens(0)
        player:tick()
        -- The backend has not moved yet: still the target.
        backend.status.elapsed = 0
        player:tick()
        assert_.equal(150, player.status.elapsed)
        backend:at(61)
        player:tick()
        assert_.equal(151, player.status.elapsed)
    end)

    it("moves on to the next file at the end of one, with the speed and fresh headers", function()
        local player, backend, item = book_player({ 90, 100, 30 })
        local asked = {}
        item.headers_for = function(url)
            asked[#asked + 1] = url
            return { Authorization = "Bearer token-" .. #asked }
        end
        player:set_speed(1.5)
        player:play(item)
        backend:opens(0)
        player:tick()
        backend:at(88)
        player:tick()
        backend:finish()
        player:tick()
        assert_.equal("buffering", player.state)
        assert_.equal(90, player.status.elapsed)
        local play = backend:last("play")
        assert_.equal(tracks_of({ 0, 0 })[2].url, play[2])
        assert_.equal("Bearer token-2", play[3].Authorization)
        assert_.equal(1.5, play[4])
        assert_.len(2, asked)
        backend:opens(0)
        player:tick()
        assert_.nil_(backend:last("seek_to"), "seeked at the start of a file")
        assert_.equal("playing", player.state)
        assert_.equal(90, player.status.elapsed)
        backend:at(100)
        player:tick()
        assert_.equal(190, player.status.elapsed)
    end)

    it("ends at the end of the last file", function()
        local player, backend, item = book_player({ 10, 20 })
        item.start = 15
        player:play(item)
        backend:opens(0)
        player:tick()
        backend:at(19)
        player:tick()
        backend:finish()
        player:tick()
        assert_.equal("error", player.state)
        assert_.equal(30, player.status.elapsed)
        assert_.equal(1, #(function()
            local plays = {}
            for _, call in ipairs(backend.calls) do if call[1] == "play" then plays[#plays + 1] = call end end
            return plays
        end)())
    end)

    it("does not skip ahead when a file is cut short, and keeps the place", function()
        local player, backend, item = book_player({ 600, 600 })
        player:play(item)
        backend:opens(0)
        player:tick()
        backend:at(200)
        player:tick()
        backend:finish()
        player:tick()
        assert_.equal("error", player.state)
        assert_.equal("the audio ended early", player.status.error)
        assert_.equal(200, player.status.elapsed)
        -- A real error is passed on as it is.
        local player2, backend2, item2 = book_player({ 600, 600 })
        player2:play(item2)
        backend2:opens(0)
        player2:tick()
        backend2.status = { state = "error", error = "loading failed" }
        player2:tick()
        assert_.equal("loading failed", player2.status.error)
    end)

    it("seeks within a file, and opens another for a place in it", function()
        local player, backend, item = book_player({ 90, 100, 30 })
        player:play(item)
        backend:opens(0)
        player:tick()
        player.backend:seek_to(60)
        assert_.deep_equal({ "seek_to", 60 }, backend:last("seek_to"))
        player:tick()
        assert_.equal(60, player.status.elapsed)
        -- +30 s across the boundary: the next file, 0 s in.
        player:seek(30)
        assert_.equal(tracks_of({ 0, 0 })[2].url, backend:last("play")[2])
        player:tick()
        assert_.equal(90, player.status.elapsed)
        backend:opens(0)
        player:tick()
        backend:at(5)
        player:tick()
        assert_.equal(95, player.status.elapsed)
        -- -30 s back across it: the first file, 65 s in, once it opens.
        player:seek(-30)
        assert_.equal(tracks_of({ 0 })[1].url, backend:last("play")[2])
        backend:opens(0)
        player:tick()
        assert_.deep_equal({ "seek_to", 65 }, backend:last("seek_to"))
        assert_.equal(65, player.status.elapsed)
        -- Past either end: clamped.
        player:seek(-1000)
        backend:opens(0)
        player:tick()
        assert_.equal(0, player.status.elapsed)
    end)

    it("seeks with a backend that can only seek relative", function()
        local player, backend, item = book_player({ 90, 100 }, { no_seek_to = true })
        item.start = 120
        player:play(item)
        backend:opens(0)
        player:tick()
        assert_.deep_equal({ "seek", 30 }, backend:last("seek"))
        player:tick()
        assert_.equal(120, player.status.elapsed)
        player:seek(-10)
        assert_.deep_equal({ "seek", -10 }, backend:last("seek"))
        player:tick()
        assert_.equal(110, player.status.elapsed)
    end)

    it("stops the book with the backend, and plays an episode after it untouched", function()
        local player, backend, item = book_player({ 90, 100 })
        player:play(item)
        player:stop()
        assert_.nil_(player.backend:current())
        assert_.truthy(player:play{ url = "https://x.example/ep.mp3", kind = "file" })
        backend:opens(7)
        player:tick()
        assert_.equal(7, player.status.elapsed)
    end)

    it("says how soon the file playing can end, so its end is looked for in time", function()
        local player, backend, item = book_player({ 90, 100 })
        player:set_speed(2)
        player:play(item)
        -- Not playing yet: no end to wait for.
        assert_.nil_(player.backend:next_wake())
        backend:opens(0)
        player:tick()
        backend:at(50)
        player:tick()
        -- 40 media seconds left at 2x is 20 wall seconds; the position is
        -- whole seconds and up to a second old, so the end can come sooner.
        local wake = player.backend:next_wake()
        assert_.truthy(wake >= 18 and wake < 20, "wake " .. tostring(wake))
        backend:at(89)
        player:tick()
        assert_.equal(0, player.backend:next_wake())
        player:pause()
        backend.status.state = "paused"
        player:tick()
        assert_.nil_(player.backend:next_wake(), "a paused file has no end coming")
        player:resume()
        backend:at(89)
        player:tick()
        backend:finish()
        player:tick()
        -- The last file: its end is the book's, which nothing waits for.
        backend:opens(0)
        player:tick()
        backend:at(10)
        player:tick()
        assert_.nil_(player.backend:next_wake())
        player:stop()
        assert_.nil_(player.backend:next_wake())
        -- An episode, not a book.
        player:play{ url = "https://x.example/ep.mp3", kind = "file" }
        backend:opens(5)
        player:tick()
        assert_.nil_(player.backend:next_wake())
    end)

    it("stops looking for a file's end once it has run well past it", function()
        local player, backend, item = book_player({ 90, 100 })
        player:play(item)
        backend:opens(0)
        player:tick()
        backend:at(95)
        player:tick()
        assert_.equal(0, player.backend:next_wake())
        backend:at(90 + MultiTrack.END_LATE + 1)
        player:tick()
        assert_.nil_(player.backend:next_wake(), "a file longer than its listed length kept fast polls")
    end)

    it("fails to start when a file cannot be signed", function()
        local player, _backend, item = book_player({ 90, 100 })
        item.headers_for = function() return nil, "signed out" end
        local ok, err = player:play(item)
        assert_.falsy(ok)
        assert_.equal("signed out", err)
        assert_.nil_(player.backend:current())
    end)

    it("restores book state when opening another file fails during seek_to or transition", function()
        local player, backend, item = book_player({ 90, 100 })
        player:play(item)
        backend:opens(0)
        player:tick()
        backend:at(30)
        player:tick()

        -- Cross-track seek fails in the inner backend: book state must stay on track 1 at 30 s.
        backend.play = function() return false, "cannot open file" end
        local ok, err = player.backend:seek_to(130)
        assert_.falsy(ok)
        assert_.equal("cannot open file", err)
        local book = player.backend:current()
        assert_.equal(1, book.index)
        assert_.equal(30, book.last)
        assert_.nil_(book.pending)
        assert_.truthy(book.playing)

        -- Automatic transition to track 2 fails at end of track 1: state stays
        -- on track 1 and poll() reports the global book position instead of raw elapsed.
        backend:at(88)
        player:tick()
        backend.status = { state = "stopped", elapsed = 0 }
        player:tick()
        assert_.equal("error", player.state)
        assert_.equal("cannot open file", player.status.error)
        assert_.equal(88, player.status.elapsed)
        assert_.equal(1, book.index)
        assert_.equal(88, book.last)
    end)
end)

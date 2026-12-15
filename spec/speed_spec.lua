-- Playback speed: speed.lua's arithmetic, the rates the library keeps (per
-- show and the default, corrupt values included), and the koaudio Player's
-- capability gate against each backend.
local Library = require("library")
local Player = require("koaudio.player")
local NullBackend = require("koaudio.backends.null")
local Speed = require("speed")

local TEMP_ROOT = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-speed-spec-" .. tostring(os.time())
local counter = 0

local function fresh_library()
    counter = counter + 1
    local dir = TEMP_ROOT .. "/" .. counter
    os.execute("mkdir -p '" .. dir .. "'")
    return Library.new{ path = dir .. "/library.lua", download_dir = dir .. "/episodes" }, dir
end

local FEED = "http://x.example/feed.xml"

describe("Speed.normalize", function()
    it("keeps a rate in range, to 0.05", function()
        assert_.equal(1.5, Speed.normalize(1.5))
        assert_.equal(1.25, Speed.normalize(1.25))
        assert_.equal(1.1, Speed.normalize(1.1000000000000001))
        assert_.equal(1.2, Speed.normalize(1.21))
        assert_.equal(0.8, Speed.normalize(0.8))
        assert_.equal(2, Speed.normalize(2))
    end)

    it("refuses what a corrupt library could hold", function()
        for _, value in ipairs({ 0.5, 2.5, 0, -1, 100, math.huge, -math.huge }) do
            assert_.nil_(Speed.normalize(value), tostring(value))
        end
        assert_.nil_(Speed.normalize(0 / 0))
        assert_.nil_(Speed.normalize("1.5"))
        assert_.nil_(Speed.normalize(true))
        assert_.nil_(Speed.normalize({}))
        assert_.nil_(Speed.normalize(nil))
    end)
end)

describe("Speed.parse", function()
    it("reads the forms the CLI takes", function()
        assert_.equal(1.5, Speed.parse("1.5"))
        assert_.equal(1.5, Speed.parse(" 1.5x "))
        assert_.equal(1.5, Speed.parse("1.5×"))
        assert_.equal(1.5, Speed.parse("x1.5"))
        assert_.equal(1.5, Speed.parse("150%"))
        assert_.equal(0.8, Speed.parse(".8"))
        assert_.equal(2, Speed.parse("2"))
        assert_.equal(1.25, Speed.parse(1.25))
    end)

    it("says why it refuses one", function()
        local rate, err = Speed.parse("3")
        assert_.nil_(rate)
        assert_.contains(err, "between 0.8× and 2×")
        for _, text in ipairs({ "", "fast", "1,5", "-1", "1.5.5", "nan", "inf", "0x2", ("1"):rep(40), "1e0" }) do
            local refused, reason = Speed.parse(text)
            assert_.nil_(refused, text)
            assert_.equal("string", type(reason))
        end
        assert_.nil_(Speed.parse(nil))
    end)
end)

describe("Speed.label and Speed.step", function()
    it("labels a rate without trailing zeros", function()
        assert_.equal("1×", Speed.label(1))
        assert_.equal("1.5×", Speed.label(1.5))
        assert_.equal("1.25×", Speed.label(1.25))
        assert_.equal("0.8×", Speed.label(0.8))
        assert_.equal("1×", Speed.label(0 / 0))
    end)

    it("reads back every label it writes", function()
        for _, step in ipairs(Speed.STEPS) do assert_.equal(step, Speed.parse(Speed.label(step))) end
    end)

    it("steps by the list, and stops at the ends", function()
        assert_.equal(1.1, Speed.step(1, 1))
        assert_.equal(0.9, Speed.step(1, -1))
        assert_.equal(2, Speed.step(2, 1))
        assert_.equal(0.8, Speed.step(0.8, -1))
        -- Between steps: the nearer step that way.
        assert_.equal(1.3, Speed.step(1.25, 1))
        assert_.equal(1.2, Speed.step(1.25, -1))
    end)
end)

describe("media time and wall time at 1.5×", function()
    it("converts both ways", function()
        assert_.equal(20, Speed.wall_seconds(30, 1.5))
        assert_.equal(30, Speed.media_seconds(20, 1.5))
        assert_.equal(30, Speed.wall_seconds(30, 1))
        -- A rate that is not usable counts as 1×.
        assert_.equal(30, Speed.wall_seconds(30, 7))
        assert_.nil_(Speed.wall_seconds(0 / 0, 1.5))
    end)

    it("gives the time left in wall time", function()
        assert_.equal(1000, Speed.remaining(300, 1800, 1.5))
        assert_.equal(750, Speed.remaining("300", "1800", 2))
        assert_.equal(0, Speed.remaining(2000, 1800, 1.5))
        assert_.nil_(Speed.remaining(300, 0, 1.5))
        assert_.nil_(Speed.remaining(0 / 0, 1800, 1.5))
    end)

    it("saves by media time played, either way, and never a zero", function()
        assert_.falsy(Speed.save_due(0, 14))
        assert_.truthy(Speed.save_due(0, 15))
        assert_.truthy(Speed.save_due(600, 30), "a seek back is saved")
        assert_.falsy(Speed.save_due(600, 600), "a pause writes nothing")
        assert_.falsy(Speed.save_due(0, 0))
        assert_.falsy(Speed.save_due(0, "0"))
        assert_.falsy(Speed.save_due(0, 0 / 0))
        assert_.falsy(Speed.save_due(0, nil))
        assert_.truthy(Speed.save_due(nil, 3))
    end)
end)

describe("Library playback speeds", function()
    it("defaults to 1× and keeps a default", function()
        local library = fresh_library()
        assert_.equal(1, library:default_speed())
        assert_.equal(1.2, library:set_default_speed(1.2))
        assert_.equal(1.2, library:default_speed())
        assert_.nil_(library:set_default_speed(9))
        assert_.equal(1.2, library:default_speed(), "a refused rate changed the default")
    end)

    it("remembers a speed per show, over the default, through a save", function()
        local library, dir = fresh_library()
        library:subscribe(FEED, { title = "Show" })
        library:subscribe("http://y.example/feed.xml", { title = "Other" })
        library:set_default_speed(1.2)
        assert_.truthy(library:set_show_speed(FEED, 1.5))
        assert_.equal(1.5, library:speed_for(FEED))
        assert_.equal(1.2, library:speed_for("http://y.example/feed.xml"))
        assert_.equal(1.2, library:speed_for(nil))
        library:save()

        local again = Library.new{ path = dir .. "/library.lua" }
        assert_.equal(1.5, again:speed_for(FEED))
        assert_.equal(1.2, again:default_speed())
        -- Back to the default.
        assert_.truthy(again:set_show_speed(FEED, nil))
        assert_.equal(1.2, again:speed_for(FEED))
        assert_.nil_(again:show_speed(FEED))
    end)

    it("keeps nothing for a show that is not subscribed, or a rate it cannot use", function()
        local library = fresh_library()
        assert_.falsy(library:set_show_speed(FEED, 1.5))
        library:subscribe(FEED, { title = "Show" })
        assert_.falsy(library:set_show_speed(FEED, 0.1))
        assert_.nil_(library:show_speed(FEED))
    end)

    it("follows a permanent redirect and goes with an unsubscribe", function()
        local library = fresh_library()
        library:subscribe(FEED, { title = "Show" })
        library:set_show_speed(FEED, 1.7)
        library:rename_feed(FEED, "https://x.example/feed.xml")
        assert_.equal(1.7, library:show_speed("https://x.example/feed.xml"))
        library:unsubscribe("https://x.example/feed.xml")
        library:subscribe("https://x.example/feed.xml", { title = "Show" })
        assert_.nil_(library:show_speed("https://x.example/feed.xml"))
    end)

    it("reads a corrupt saved speed as unset, and never raises", function()
        local corrupt = { "1.5", 0 / 0, math.huge, -1, 0, 50, true, { 1.5 }, "fast" }
        for _, value in ipairs(corrupt) do
            local library, dir = fresh_library()
            library:subscribe(FEED, { title = "Show" })
            library:find(FEED).speed = value
            library.data.settings = { playback = { speed = value } }
            library:save()
            local again = Library.new{ path = dir .. "/library.lua" }
            assert_.equal(1, again:default_speed(), tostring(value))
            assert_.nil_(again:show_speed(FEED), tostring(value))
            assert_.equal(1, again:speed_for(FEED), tostring(value))
        end
        for _, settings in ipairs({ { playback = "x" }, { playback = 3 }, "settings", 7 }) do
            local library = fresh_library()
            library.data.settings = settings
            assert_.equal(1, library:default_speed())
            assert_.equal(1.5, library:set_default_speed(1.5))
            assert_.equal(1.5, library:default_speed())
        end
    end)
end)

--- A backend instance of `module` that records calls but plays nothing.
local function instance_of(module)
    local calls = {}
    local backend = setmetatable({ calls = calls }, { __index = module })
    backend.play = function(_, item, opts) calls[#calls + 1] = { "play", item.url, opts }; return true end
    backend.stop = function() return true end
    backend.poll = function() return { state = "playing", elapsed = "1" } end
    backend.is_running = function() return true end
    return backend
end

describe("Player speed capability", function()
    it("changes the speed where the backend declares it", function()
        local backend = NullBackend.new{ scripted = { { state = "playing", elapsed = "10" } } }
        local player = Player.new{ backend_instance = backend }
        assert_.truthy(player:can_change_speed())
        assert_.truthy(player:set_speed(1.5))
        assert_.equal(1.5, player.speed)
        -- Not playing yet: remembered, and the next play starts at it.
        assert_.len(0, backend.calls)
        player:play{ url = "file:///ep.mp3", kind = "file" }
        assert_.equal(1.5, backend.speed)
        player:tick()
        assert_.truthy(player:set_speed(2))
        assert_.equal("speed", backend.calls[#backend.calls].verb)
        assert_.equal(2, backend.calls[#backend.calls].arg)
    end)

    it("refuses a rate that is not a number, and clamps a wild one", function()
        local player = Player.new{ backend_instance = NullBackend.new{} }
        assert_.falsy(player:set_speed("fast"))
        assert_.falsy(player:set_speed(0 / 0))
        assert_.truthy(player:set_speed(100))
        assert_.equal(Player.SPEED_MAX, player.speed)
    end)

    it("plays a live stream at 1×, and refuses to change it", function()
        local backend = NullBackend.new{ scripted = { { state = "playing" } } }
        local player = Player.new{ backend_instance = backend, speed = 1.5 }
        player:play{ url = "http://radio/stream", kind = "stream" }
        assert_.equal(1, backend.speed)
        assert_.falsy(player:can_change_speed())
        local ok, err = player:set_speed(1.2)
        assert_.falsy(ok)
        assert_.contains(err, "live stream")
    end)

    for _, name in ipairs({ "gstreamer", "alsa", "android" }) do
        it(name .. " has no speed control, and plays at 1×", function()
            local module = require("koaudio.backends." .. name)
            assert_.falsy(module.capabilities.speed)
            local backend = instance_of(module)
            local player = Player.new{ backend_instance = backend, speed = 1.5 }
            assert_.falsy(player:can_change_speed())
            local ok, err = player:set_speed(1.5)
            assert_.falsy(ok)
            assert_.contains(err, "cannot change speed")
            player:play{ url = "/ep.mp3", kind = "file" }
            assert_.equal(1, backend.calls[1][3].speed)
        end)
    end

    it("mpv declares it, and sends the rate", function()
        local Mpv = require("koaudio.backends.mpv")
        assert_.truthy(Mpv.capabilities.speed)
        local backend = Mpv.new{ runtime_dir = TEMP_ROOT }
        os.execute("mkdir -p '" .. TEMP_ROOT .. "'")
        -- A player "running" without a process: only the command file is read.
        backend.pid = "no-process"
        assert_.truthy(backend:set_speed(1.5))
        assert_.truthy(backend:set_speed(9))
        local handle = assert(io.open(backend.command_path))
        local text = handle:read("*a")
        handle:close()
        os.remove(backend.command_path)
        assert_.contains(text, "1 speed 1.500")
        assert_.contains(text, "2 speed 4.000")
    end)
end)

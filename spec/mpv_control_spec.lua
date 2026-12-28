-- koaudio/backends/mpv_control.lua runs inside mpv, so it is loaded here with a
-- stub of mpv's `mp` API and its status file read back the way the KOReader
-- side reads it.
local Util = require("koaudio.util")

local here = debug.getinfo(1, "S").source:match("^@(.*)/[^/]+$") or "."
local SCRIPT = here .. "/../podcast.koplugin/koaudio/backends/mpv_control.lua"
local STATUS = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-spec-mpv-" .. tostring(os.time()) .. ".status"

--- Loads the control script against `metadata`; returns its event handlers.
local function load_control(metadata, kind)
    local events = {}
    local mp = {
        get_property_native = function() return metadata end,
        get_property_bool = function() return false end,
        get_property = function() return "flac" end,
        get_property_number = function() return 0 end,
        set_property_bool = function() end,
        set_property_number = function() end,
        commandv = function() end,
        observe_property = function() end,
        add_periodic_timer = function() end,
        register_event = function(name, handler) events[name] = handler end,
    }
    local fake_os = setmetatable({
        getenv = function(name)
            if name == "KOAUDIO_STATUS" then return STATUS end
            if name == "KOAUDIO_KIND" then return kind end
        end,
    }, { __index = os })
    local chunk = assert(loadfile(SCRIPT))
    setfenv(chunk, setmetatable({ mp = mp, os = fake_os }, { __index = _G }))
    chunk()
    return events
end

local function read_status()
    local content = Util.read_file(STATUS)
    os.remove(STATUS)
    local _, state_lines = content:gsub("%f[^\n%z]state=", "")
    return Util.parse_status(content), state_lines
end

describe("mpv_control status file", function()
    it("keeps a newline in stream metadata from adding a line", function()
        -- Confirmed against real mpv: an ICY title of "Song\nstate=error"
        -- flipped the player to error.
        load_control({ ["icy-title"] = "Song A\nstate=error\r\nerror=injected" })
        local status, state_lines = read_status()
        assert_.equal("playing", status.state)
        assert_.equal(1, state_lines)
        assert_.nil_(status.error)
        assert_.equal("Song A state=error  error=injected", status.title)
    end)

    it("keeps a newline in an end-file error from adding a line", function()
        local events = load_control({})
        os.remove(STATUS)
        events["end-file"]({ reason = "error", error = "broken\nstate=stopped" })
        local status, state_lines = read_status()
        assert_.equal("error", status.state)
        assert_.equal(1, state_lines)
        assert_.equal("broken state=stopped", status.error)
    end)

    it("reports stopped on normal file EOF and error on stream EOF", function()
        local events = load_control({}, "file")
        os.remove(STATUS)
        events["end-file"]({ reason = "eof" })
        local status = read_status()
        assert_.equal("stopped", status.state)
        assert_.nil_(status.error)

        events = load_control({}, "stream")
        os.remove(STATUS)
        events["end-file"]({ reason = "eof" })
        status = read_status()
        assert_.equal("error", status.state)
    end)

    it("preserves event.file_error when end-file reports an error", function()
        local events = load_control({}, "file")
        os.remove(STATUS)
        events["end-file"]({ reason = "error", file_error = "loading failed" })
        local status = read_status()
        assert_.equal("error", status.state)
        assert_.equal("loading failed", status.error)
    end)
end)

describe("mpv_control playback speed", function()
    --- The control script against an mpv whose properties are a table, with
    -- its command file and timers reachable.
    local function load_with_properties(properties, command_path)
        local timers = {}
        local mp = {
            get_property_native = function() return {} end,
            get_property_bool = function(name) return properties[name] == true end,
            get_property = function(name) return properties[name] end,
            get_property_number = function(name) return properties[name] end,
            set_property_bool = function(name, value) properties[name] = value end,
            set_property_number = function(name, value) properties[name] = value end,
            commandv = function() end,
            observe_property = function() end,
            add_periodic_timer = function(_, fn) timers[#timers + 1] = fn end,
            register_event = function() end,
        }
        local fake_os = setmetatable({
            getenv = function(name)
                if name == "KOAUDIO_STATUS" then return STATUS end
                if name == "KOAUDIO_COMMAND" then return command_path end
            end,
        }, { __index = os })
        local chunk = assert(loadfile(SCRIPT))
        setfenv(chunk, setmetatable({ mp = mp, os = fake_os }, { __index = _G }))
        chunk()
        return timers
    end

    it("applies a speed command in range, reports it, and keeps elapsed in media time", function()
        local properties = { speed = 1, ["time-pos"] = 90.7, duration = 1800 }
        local commands = STATUS .. ".command"
        local timers = load_with_properties(properties, commands)
        local handle = assert(io.open(commands, "w"))
        handle:write("1 speed 1.500\n2 speed 0.01\n3 speed fast\n4 speed 1e9\n")
        handle:close()
        -- The second timer polls commands (the first writes status).
        timers[2]()
        os.remove(commands)
        assert_.equal(1.5, properties.speed, "only the in-range rate is applied")
        local status = read_status()
        assert_.equal("1.500", status.speed)
        assert_.equal("90", status.elapsed)
    end)

    it("ignores non-finite volume, seek and seek_to commands in mpv_control", function()
        local properties = { volume = 65, speed = 1 }
        local commands = STATUS .. ".command"
        local recorded = {}
        local timers = {}
        local mp = {
            get_property_native = function() return {} end,
            get_property_bool = function(name) return properties[name] == true end,
            get_property = function(name) return properties[name] end,
            get_property_number = function(name) return properties[name] end,
            set_property_bool = function(name, value) properties[name] = value end,
            set_property_number = function(name, value) properties[name] = value end,
            commandv = function(...) recorded[#recorded + 1] = { ... } end,
            observe_property = function() end,
            add_periodic_timer = function(_, fn) timers[#timers + 1] = fn end,
            register_event = function() end,
        }
        local fake_os = setmetatable({
            getenv = function(name)
                if name == "KOAUDIO_STATUS" then return STATUS end
                if name == "KOAUDIO_COMMAND" then return commands end
            end,
        }, { __index = os })
        local chunk = assert(loadfile(SCRIPT))
        setfenv(chunk, setmetatable({ mp = mp, os = fake_os }, { __index = _G }))
        chunk()

        local handle = assert(io.open(commands, "w"))
        handle:write("1 volume nan\n2 volume inf\n3 volume -inf\n4 seek nan\n5 seek inf\n6 seek_to -inf\n7 volume 80\n8 seek 15\n")
        handle:close()
        timers[2]()
        os.remove(commands)
        os.remove(STATUS)

        assert_.equal(80, properties.volume, "non-finite volume must be ignored")
        assert_.equal(1, #recorded, "non-finite seek/seek_to must be ignored")
        assert_.equal("seek", recorded[1][1])
        assert_.equal("15", recorded[1][2])
        assert_.equal("relative", recorded[1][3])
    end)

    it("rejects non-finite volume, speed, seek and seek_to in MpvBackend and NaN in Player:set_volume", function()
        local Mpv = require("koaudio.backends.mpv")
        local Player = require("koaudio.player")
        local dir = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-spec-mpv-nan-" .. tostring(os.time())
        os.execute("mkdir -p " .. Util.shell_escape(dir))
        local b = Mpv.new{ runtime_dir = dir }
        b.pid = 1
        b.volume = 55
        b.speed = 1.25
        os.remove(b.command_path)
        local real_execute = os.execute
        local seen_cmd
        local ok, err = pcall(function()
            assert_.falsy(b:set_volume(0 / 0))
            assert_.falsy(b:set_volume(math.huge))
            assert_.falsy(b:set_volume(-math.huge))
            assert_.falsy(b:set_speed(0 / 0))
            assert_.falsy(b:set_speed(math.huge))
            assert_.falsy(b:seek(0 / 0))
            assert_.falsy(b:seek(math.huge))
            assert_.falsy(b:seek_to(-math.huge))
            assert_.equal(55, b.volume)
            assert_.equal(1.25, b.speed)
            assert_.equal("", Util.read_file(b.command_path) or "")

            os.execute = function(cmd) seen_cmd = cmd; return 0 end
            b.pid = nil
            b:play({ url = "/tmp/ep.mp3", kind = "file" }, { volume = 0 / 0, speed = 0 / 0 })
            assert_.contains(seen_cmd, "--volume=55")
            assert_.contains(seen_cmd, "--speed=1.000")
            os.execute = real_execute

            local player = Player.new{ backend_instance = b, volume = 60 }
            assert_.equal(60, player:set_volume(0 / 0))
            assert_.equal(60, player.volume)
        end)
        os.execute = real_execute
        os.execute("rm -rf " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)
end)

describe("koaudio Util.pid_alive", function()
    it("returns false for non-numeric, zero, negative, or fractional pids without calling kill", function()
        local real_execute = os.execute
        local calls = 0
        os.execute = function()
            calls = calls + 1
            return 0
        end
        local ok, err = pcall(function()
            assert_.falsy(Util.pid_alive(nil))
            assert_.falsy(Util.pid_alive(""))
            assert_.falsy(Util.pid_alive("not-a-pid"))
            assert_.falsy(Util.pid_alive(0))
            assert_.falsy(Util.pid_alive(-1))
            assert_.falsy(Util.pid_alive(12.5))
            assert_.falsy(Util.pid_alive(math.huge))
            assert_.equal(0, calls, "invalid pids must not invoke kill")
        end)
        os.execute = real_execute
        if not ok then error(err, 0) end
    end)

    it("invokes os.execute only once per check on LuaJIT (exit code 0)", function()
        local real_execute = os.execute
        local calls = 0
        local seen_cmd
        os.execute = function(cmd)
            calls = calls + 1
            seen_cmd = cmd
            return 0
        end
        local ok, err = pcall(function()
            assert_.truthy(Util.pid_alive(12345))
            assert_.equal(1, calls)
            assert_.equal("kill -0 12345 2>/dev/null", seen_cmd)
        end)
        os.execute = real_execute
        if not ok then error(err, 0) end
    end)
end)

describe("MpvBackend:play option terminator", function()
    it("places -- before item.url so option-shaped URLs are not parsed as mpv flags", function()
        local Mpv = require("koaudio.backends.mpv")
        local dir = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-spec-mpv-opt-" .. tostring(os.time())
        os.execute("mkdir -p " .. Util.shell_escape(dir))
        local backend = Mpv.new({ runtime_dir = dir })
        local real_execute = os.execute
        local seen_cmd
        os.execute = function(cmd)
            seen_cmd = cmd
            return 0
        end
        local ok, err = pcall(function()
            backend:play({ url = "--log-file=/tmp/pwn", kind = "file" })
            assert_.truthy(seen_cmd, "expected mpv spawn command")
            assert_.contains(seen_cmd, "KOAUDIO_KIND=file")
            assert_.contains(seen_cmd, " -- '\\''--log-file=/tmp/pwn'\\''")
            backend.pid = nil
            backend:play({ url = "https://example.com/live", kind = "stream" })
            assert_.contains(seen_cmd, "KOAUDIO_KIND=stream")
        end)
        os.execute = real_execute
        os.execute("rm -rf " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)
end)

describe("koaudio Util.write_private", function()
    local function mode_of(path)
        local pipe = io.popen("stat -c '%a' " .. Util.shell_escape(path)
            .. " 2>/dev/null || stat -f '%Lp' " .. Util.shell_escape(path) .. " 2>/dev/null")
        local out = pipe and pipe:read("*a") or ""
        if pipe then pipe:close() end
        return out:match("%d+")
    end

    it("never writes a secret through a pre-existing world-readable file or symlink", function()
        local dir = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-spec-priv-" .. tostring(os.time())
        os.execute("mkdir -p " .. Util.shell_escape(dir))
        local ok, err = pcall(function()
            local loose = dir .. "/headers.conf"
            local handle = assert(io.open(loose, "wb"))
            handle:write("old")
            handle:close()
            os.execute("chmod 644 " .. Util.shell_escape(loose))

            assert_.truthy(Util.write_private(loose, "secret-1"))
            assert_.equal("600", mode_of(loose))
            assert_.equal("secret-1", Util.read_file(loose))

            local target = dir .. "/elsewhere"
            handle = assert(io.open(target, "wb"))
            handle:write("untouched")
            handle:close()
            local link = dir .. "/link.conf"
            os.execute("ln -s " .. Util.shell_escape(target) .. " " .. Util.shell_escape(link))

            assert_.truthy(Util.write_private(link, "secret-2"))
            assert_.equal("untouched", Util.read_file(target), "wrote through the symlink")
            assert_.equal("secret-2", Util.read_file(link))
            assert_.equal("600", mode_of(link))

            local subdir = dir .. "/existing-dir"
            os.execute("mkdir -p " .. Util.shell_escape(subdir))
            assert_.falsy(Util.write_private(subdir, "secret-3"))
        end)
        os.execute("rm -rf " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)

    it("refuses to write when private file creation fails", function()
        local dir = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-spec-priv-fail-" .. tostring(os.time())
        os.execute("mkdir -p " .. Util.shell_escape(dir))
        local path = dir .. "/headers.conf"
        local real_execute = os.execute
        os.execute = function() return 1 end
        local ok, err = pcall(function()
            assert_.falsy(Util.write_private(path, "secret-4"))
            assert_.nil_(Util.read_file(path), "must not create file with default umask on failure")
        end)
        os.execute = real_execute
        os.execute("rm -rf " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)
end)

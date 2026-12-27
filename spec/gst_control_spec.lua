-- koaudio/backends/gst_control.sh runs as a standalone POSIX shell script, so
-- these tests drive it with stub `date`, `gst-launch-1.0` and `dd` binaries on
-- PATH and inspect the status file it writes.
local Util = require("koaudio.util")

local here = debug.getinfo(1, "S").source:match("^@(.*)/[^/]+$") or "."
local SCRIPT = here .. "/../podcast.koplugin/koaudio/backends/gst_control.sh"

local function write_file(path, content)
    local handle = assert(io.open(path, "wb"))
    handle:write(content)
    handle:close()
end

local function wait_for(predicate, timeout_s)
    local deadline = os.time() + (timeout_s or 5)
    while os.time() <= deadline do
        local value = predicate()
        if value then return value end
        os.execute("sleep 0.05 2>/dev/null || sleep 1")
    end
    return nil
end

describe("gst_control.sh paused position", function()
    it("keeps the frozen pause position when paused again or sought while paused", function()
        local dir = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-spec-gst-" .. tostring(os.time())
        local bin = dir .. "/bin"
        local now_file = dir .. "/now"
        local status_path = dir .. "/status"
        local cmd_path = dir .. "/cmd"
        local log_path = dir .. "/log"
        local pid_path = dir .. "/pid"
        local audio_path = dir .. "/episode.mp3"

        os.execute("mkdir -p " .. Util.shell_escape(bin))
        write_file(now_file, "100\n")
        write_file(cmd_path, "")
        write_file(audio_path, "")

        local stub_date = bin .. "/date"
        write_file(stub_date, "#!/bin/sh\ncat " .. Util.shell_escape(now_file) .. "\n")
        local stub_gst = bin .. "/gst-launch-1.0"
        write_file(stub_gst, "#!/bin/sh\ntrap 'exit 0' TERM\nexec sleep 30\n")
        local stub_dd = bin .. "/dd"
        write_file(stub_dd, "#!/bin/sh\ntrap 'exit 0' TERM\nexec sleep 30\n")
        os.execute("chmod +x " .. Util.shell_escape(stub_date) .. " "
            .. Util.shell_escape(stub_gst) .. " " .. Util.shell_escape(stub_dd))

        local ok, err = pcall(function()
            local spawn = string.format(
                "PATH=%s:$PATH KOAUDIO_STATUS=%s KOAUDIO_COMMAND=%s KOAUDIO_LOG=%s "
                .. "KOAUDIO_URL=%s KOAUDIO_KIND=file KOAUDIO_SINK=fakesink "
                .. "KOAUDIO_VOLUME=70 KOAUDIO_FETCH=none KOAUDIO_START=10 "
                .. "KOAUDIO_BYTE_RATE=16000 sh %s >/dev/null 2>&1 & echo $! >%s",
                Util.shell_escape(bin),
                Util.shell_escape(status_path),
                Util.shell_escape(cmd_path),
                Util.shell_escape(log_path),
                Util.shell_escape(audio_path),
                Util.shell_escape(SCRIPT),
                Util.shell_escape(pid_path)
            )
            os.execute("sh -c " .. Util.shell_escape(spawn))

            local function read_status()
                return Util.parse_status(Util.read_file(status_path))
            end

            assert_.truthy(wait_for(function()
                local s = read_status()
                return s and s.state == "playing"
            end, 5), "pipeline never reached playing state")

            -- Pause 5 seconds into playback (started at 10s -> frozen at 15s).
            write_file(now_file, "105\n")
            write_file(cmd_path, "1 pause\n")
            local paused = wait_for(function()
                local s = read_status()
                return s and s.seq == "1" and s.state == "paused" and s
            end, 5)
            assert_.truthy(paused, "pipeline never paused")
            assert_.equal("15", paused.elapsed)

            -- Advance wall clock by 60 seconds while paused; pausing again must
            -- not pull the paused elapsed time forward by wall time.
            write_file(now_file, "165\n")
            local handle = assert(io.open(cmd_path, "a"))
            handle:write("2 pause\n")
            handle:close()
            local paused_again = wait_for(function()
                local s = read_status()
                return s and s.seq == "2" and s.state == "paused" and s
            end, 5)
            assert_.truthy(paused_again, "second pause was not applied")
            assert_.equal("15", paused_again.elapsed,
                "pausing while paused must keep PAUSED_AT instead of adding wall time")

            -- Seeking +5s while paused must offset from 15s (-> 20s) and resume
            -- cleanly rather than staying stuck in buffering.
            handle = assert(io.open(cmd_path, "a"))
            handle:write("3 seek 5\n")
            handle:close()
            local after_seek = wait_for(function()
                local s = read_status()
                return s and s.seq == "3" and s.state == "playing" and s
            end, 5)
            assert_.truthy(after_seek, "pipeline never resumed playing after seek")
            assert_.equal("20", after_seek.elapsed,
                "seek while paused must offset from frozen pause position, not wall clock")
        end)

        local pid = tonumber((Util.read_file(pid_path) or ""):match("%d+"))
        if pid then
            local handle = io.open(cmd_path, "a")
            if handle then
                handle:write("4 stop\n")
                handle:close()
            end
            wait_for(function() return not Util.pid_alive(pid) end, 5)
            if Util.pid_alive(pid) then
                os.execute("kill -KILL " .. tostring(pid) .. " 2>/dev/null")
            end
        end
        os.execute("rm -rf " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)
end)

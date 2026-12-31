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

describe("gst_control.sh file exit status and paused teardown", function()
    it("reports error with sanitized CR when a file pipeline exits non-zero", function()
        local dir = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-spec-gst-err-" .. tostring(os.time())
        local bin = dir .. "/bin"
        local status_path = dir .. "/status"
        local cmd_path = dir .. "/cmd"
        local log_path = dir .. "/log"
        local pid_path = dir .. "/pid"
        local audio_path = dir .. "/episode.mp3"

        os.execute("mkdir -p " .. Util.shell_escape(bin))
        write_file(cmd_path, "")
        write_file(audio_path, "")

        local stub_gst = bin .. "/gst-launch-1.0"
        write_file(stub_gst, "#!/bin/sh\nprintf 'decode failed\\rstate=stopped\\n' >&2\nexit 1\n")
        os.execute("chmod +x " .. Util.shell_escape(stub_gst))

        local ok, err = pcall(function()
            local spawn = string.format(
                "PATH=%s:$PATH KOAUDIO_STATUS=%s KOAUDIO_COMMAND=%s KOAUDIO_LOG=%s "
                .. "KOAUDIO_URL=%s KOAUDIO_KIND=file KOAUDIO_SINK=fakesink "
                .. "KOAUDIO_VOLUME=70 KOAUDIO_FETCH=none KOAUDIO_START=0 "
                .. "KOAUDIO_BYTE_RATE=0 sh %s >/dev/null 2>&1 & echo $! >%s",
                Util.shell_escape(bin),
                Util.shell_escape(status_path),
                Util.shell_escape(cmd_path),
                Util.shell_escape(log_path),
                Util.shell_escape(audio_path),
                Util.shell_escape(SCRIPT),
                Util.shell_escape(pid_path)
            )
            os.execute("sh -c " .. Util.shell_escape(spawn))

            local pid = tonumber((Util.read_file(pid_path) or ""):match("%d+"))
            assert_.truthy(wait_for(function() return pid and not Util.pid_alive(pid) end, 5),
                "control script never exited")

            local status = Util.parse_status(Util.read_file(status_path))
            assert_.truthy(status, "status file missing")
            assert_.equal("error", status.state, "non-zero file pipeline exit must report error")
            assert_.contains(status.error or "", "decode failed")
            assert_.falsy((status.error or ""):find("\r", 1, true), "CR must be stripped from error")
        end)

        os.execute("rm -rf " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)

    it("stops a paused file pipeline cleanly with SIGCONT after SIGTERM", function()
        local dir = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-spec-gst-stop-" .. tostring(os.time())
        local bin = dir .. "/bin"
        local status_path = dir .. "/status"
        local cmd_path = dir .. "/cmd"
        local log_path = dir .. "/log"
        local pid_path = dir .. "/pid"
        local audio_path = dir .. "/episode.mp3"
        local marker_path = dir .. "/clean-term"

        os.execute("mkdir -p " .. Util.shell_escape(bin))
        write_file(cmd_path, "")
        write_file(audio_path, "")

        local stub_gst = bin .. "/gst-launch-1.0"
        write_file(stub_gst,
            "#!/bin/sh\ntrap 'echo ok > \"$KOAUDIO_MARKER\"; exit 0' TERM\nsleep 30 &\nwait $!\n")
        os.execute("chmod +x " .. Util.shell_escape(stub_gst))
        -- macOS lacks setsid and /proc; provide a POSIX setsid shim when absent
        -- so process-group signaling matches Linux and Kobo firmware.
        if not Util.has_command("setsid") then
            local stub_setsid = bin .. "/setsid"
            write_file(stub_setsid,
                "#!/bin/sh\nexec python3 -c 'import os,sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' \"$@\"\n")
            os.execute("chmod +x " .. Util.shell_escape(stub_setsid))
        end

        local ok, err = pcall(function()
            local spawn = string.format(
                "PATH=%s:$PATH KOAUDIO_MARKER=%s KOAUDIO_STATUS=%s KOAUDIO_COMMAND=%s KOAUDIO_LOG=%s "
                .. "KOAUDIO_URL=%s KOAUDIO_KIND=file KOAUDIO_SINK=fakesink "
                .. "KOAUDIO_VOLUME=70 KOAUDIO_FETCH=none KOAUDIO_START=0 "
                .. "KOAUDIO_BYTE_RATE=0 sh %s >/dev/null 2>&1 & echo $! >%s",
                Util.shell_escape(bin),
                Util.shell_escape(marker_path),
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

            write_file(cmd_path, "1 pause\n")
            assert_.truthy(wait_for(function()
                local s = read_status()
                return s and s.seq == "1" and s.state == "paused"
            end, 5), "pipeline never paused")

            local handle = assert(io.open(cmd_path, "a"))
            handle:write("2 stop\n")
            handle:close()

            local pid = tonumber((Util.read_file(pid_path) or ""):match("%d+"))
            assert_.truthy(wait_for(function() return pid and not Util.pid_alive(pid) end, 5),
                "control script never stopped")
            assert_.truthy(Util.read_file(marker_path),
                "paused file pipeline must receive SIGCONT so it handles SIGTERM cleanly")
        end)

        local pid = tonumber((Util.read_file(pid_path) or ""):match("%d+"))
        if pid and Util.pid_alive(pid) then
            os.execute("kill -KILL " .. tostring(pid) .. " 2>/dev/null")
        end
        os.execute("rm -rf " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)

    it("restores the frozen offset when resuming a paused file whose pipeline exited", function()
        local dir = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-spec-gst-resume-" .. tostring(os.time())
        local bin = dir .. "/bin"
        local status_path = dir .. "/status"
        local cmd_path = dir .. "/cmd"
        local log_path = dir .. "/log"
        local pid_path = dir .. "/pid"
        local audio_path = dir .. "/episode.mp3"
        local now_file = dir .. "/now"
        local count_file = dir .. "/count"
        local gst_pid_file = dir .. "/gst-pid"

        os.execute("mkdir -p " .. Util.shell_escape(bin))
        write_file(now_file, "100\n")
        write_file(cmd_path, "")
        write_file(audio_path, string.rep("x", 1024))
        write_file(count_file, "0\n")

        local stub_date = bin .. "/date"
        write_file(stub_date, "#!/bin/sh\ncat " .. Util.shell_escape(now_file) .. "\n")
        local stub_dd = bin .. "/dd"
        write_file(stub_dd, "#!/bin/sh\ncat " .. Util.shell_escape(audio_path) .. "\n")
        local stub_gst = bin .. "/gst-launch-1.0"
        write_file(stub_gst,
            "#!/bin/sh\n"
            .. "echo $$ > " .. Util.shell_escape(gst_pid_file) .. "\n"
            .. "n=$(cat " .. Util.shell_escape(count_file) .. ")\n"
            .. "echo $((n + 1)) > " .. Util.shell_escape(count_file) .. "\n"
            .. "trap 'exit 0' TERM\nexec sleep 30\n")
        os.execute("chmod +x " .. Util.shell_escape(stub_date) .. " "
            .. Util.shell_escape(stub_dd) .. " " .. Util.shell_escape(stub_gst))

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
            end, 5), "file never reached playing")

            -- Advance 12s -> paused at 22s.
            write_file(now_file, "112\n")
            write_file(cmd_path, "1 pause\n")
            local paused = wait_for(function()
                local s = read_status()
                return s and s.seq == "1" and s.state == "paused" and s
            end, 5)
            assert_.truthy(paused, "file never paused")
            assert_.equal("22", paused.elapsed)

            -- Kill the paused pipeline wrapper (and its child) so resume must
            -- restart it via start_pipeline.
            local gst_pid = tonumber((Util.read_file(gst_pid_file) or ""):match("%d+"))
            assert_.truthy(gst_pid, "gst pid missing")
            local p = io.popen("ps -o ppid= -p " .. tostring(gst_pid) .. " 2>/dev/null")
            local wrapper_pid = p and tonumber((p:read("*a") or ""):match("%d+"))
            if p then p:close() end
            os.execute("kill -KILL " .. tostring(gst_pid) .. " 2>/dev/null")
            if wrapper_pid and wrapper_pid > 1 then
                os.execute("kill -KILL " .. tostring(wrapper_pid) .. " 2>/dev/null")
            end
            wait_for(function()
                return not Util.pid_alive(gst_pid) and (not wrapper_pid or not Util.pid_alive(wrapper_pid))
            end, 5)

            -- Wait for control script's new pipeline on resume.
            write_file(now_file, "200\n")
            local handle = assert(io.open(cmd_path, "a"))
            handle:write("2 resume\n")
            handle:close()

            local resumed = wait_for(function()
                local s = read_status()
                local n = tonumber((Util.read_file(count_file) or ""):match("%d+"))
                return s and s.seq == "2" and n and n >= 2 and (s.state == "playing" or s.state == "buffering") and s
            end, 5)
            assert_.truthy(resumed, "pipeline never restarted on resume")

            local playing = wait_for(function()
                local s = read_status()
                return s and s.seq == "2" and s.state == "playing" and s
            end, 5)
            assert_.truthy(playing, "restarted pipeline never reached playing")
            assert_.equal("22", playing.elapsed,
                "resuming a dead paused file must restore PAUSED_AT instead of restarting at START=10")
        end)

        local pid = tonumber((Util.read_file(pid_path) or ""):match("%d+"))
        if pid then
            local handle = io.open(cmd_path, "a")
            if handle then handle:write("3 stop\n") handle:close() end
            wait_for(function() return not Util.pid_alive(pid) end, 5)
            if Util.pid_alive(pid) then os.execute("kill -KILL " .. tostring(pid) .. " 2>/dev/null") end
        end
        os.execute("rm -rf " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)

    it("ignores invalid or empty seek, seek_to and volume arguments without crashing", function()
        local dir = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-spec-gst-badargs-" .. tostring(os.time())
        local bin = dir .. "/bin"
        local status_path = dir .. "/status"
        local cmd_path = dir .. "/cmd"
        local log_path = dir .. "/log"
        local pid_path = dir .. "/pid"
        local audio_path = dir .. "/episode.mp3"

        os.execute("mkdir -p " .. Util.shell_escape(bin))
        write_file(cmd_path, "")
        write_file(audio_path, string.rep("x", 1024))

        local stub_gst = bin .. "/gst-launch-1.0"
        write_file(stub_gst, "#!/bin/sh\ntrap 'exit 0' TERM\nexec sleep 30\n")
        os.execute("chmod +x " .. Util.shell_escape(stub_gst))

        local ok, err = pcall(function()
            local spawn = string.format(
                "PATH=%s:$PATH KOAUDIO_STATUS=%s KOAUDIO_COMMAND=%s KOAUDIO_LOG=%s "
                .. "KOAUDIO_URL=%s KOAUDIO_KIND=file KOAUDIO_SINK=fakesink "
                .. "KOAUDIO_VOLUME=70 KOAUDIO_FETCH=none KOAUDIO_START=10 "
                .. "KOAUDIO_BYTE_RATE=4096 sh %s >/dev/null 2>&1 & echo $! >%s",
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

            local handle = assert(io.open(cmd_path, "a"))
            handle:write("1 seek abc\n")
            handle:write("2 seek nan\n")
            handle:write("3 seek\n")
            handle:write("4 seek_to\n")
            handle:write("5 seek_to abc\n")
            handle:write("6 volume abc\n")
            handle:write("7 volume nan\n")
            handle:write("8 volume 150\n")
            handle:close()

            local s = wait_for(function()
                local st = read_status()
                return st and tonumber(st.seq) == 8 and st
            end, 5)
            assert_.truthy(s, "control script stopped responding after bad numeric args")
            assert_.equal("playing", s.state)
            assert_.equal("100", s.volume)
            local elapsed = tonumber(s.elapsed) or 0
            assert_.truthy(elapsed >= 10, "invalid seek_to must not reset OFFSET below 10, got " .. tostring(elapsed))
        end)

        local pid = tonumber((Util.read_file(pid_path) or ""):match("%d+"))
        if pid then
            local handle = io.open(cmd_path, "a")
            if handle then handle:write("9 stop\n") handle:close() end
            wait_for(function() return not Util.pid_alive(pid) end, 5)
            if Util.pid_alive(pid) then os.execute("kill -KILL " .. tostring(pid) .. " 2>/dev/null") end
        end
        os.execute("rm -rf " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)

    it("rejects non-finite seek offsets and ignores NaN volume in GstBackend", function()
        local GstBackend = require("koaudio.backends.gstreamer")
        local dir = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-spec-gst-nan-" .. tostring(os.time())
        os.execute("mkdir -p " .. Util.shell_escape(dir))
        local b = GstBackend.new{ runtime_dir = dir }
        b.pid = 1
        b.item = { url = "/tmp/x.mp3", kind = "file" }
        b.byte_rate = 16000
        b.volume = 55
        os.remove(b.command_path)
        local ok, err = pcall(function()
            assert_.falsy(b:seek(0 / 0))
            assert_.falsy(b:seek(math.huge))
            assert_.falsy(b:seek(-math.huge))
            assert_.falsy(b:seek_to(0 / 0))
            assert_.falsy(b:seek_to(math.huge))
            assert_.falsy(b:seek_to(-math.huge))
            b:set_volume(0 / 0)
            assert_.equal(55, b.volume)
            assert_.equal("", Util.read_file(b.command_path) or "")
        end)
        os.execute("rm -rf " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)

    it("sanitizes KOAUDIO_VOLUME, KOAUDIO_SINK and numeric env vars at startup", function()
        local dir = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-spec-gst-env-" .. tostring(os.time())
        local bin = dir .. "/bin"
        local status_path = dir .. "/status"
        local cmd_path = dir .. "/cmd"
        local log_path = dir .. "/log"
        local audio_path = dir .. "/episode.mp3"
        local calls_path = dir .. "/gst-calls"
        local pwn_vol = dir .. "/pwn-vol"
        local pwn_sink = dir .. "/pwn-sink"

        os.execute("mkdir -p " .. Util.shell_escape(bin))
        write_file(cmd_path, "")
        write_file(audio_path, "")

        local stub_gst = bin .. "/gst-launch-1.0"
        write_file(stub_gst, "#!/bin/sh\necho \"$*\" >> " .. Util.shell_escape(calls_path) .. "\nexit 0\n")
        os.execute("chmod +x " .. Util.shell_escape(stub_gst))

        local ok, err = pcall(function()
            local cmd = string.format(
                "PATH=%s:$PATH KOAUDIO_STATUS=%s KOAUDIO_COMMAND=%s KOAUDIO_LOG=%s "
                .. "KOAUDIO_URL=%s KOAUDIO_KIND=file KOAUDIO_SINK=%s "
                .. "KOAUDIO_VOLUME=%s KOAUDIO_FETCH=none KOAUDIO_START=08 "
                .. "KOAUDIO_BYTE_RATE=abc sh %s >/dev/null 2>&1",
                Util.shell_escape(bin),
                Util.shell_escape(status_path),
                Util.shell_escape(cmd_path),
                Util.shell_escape(log_path),
                Util.shell_escape(audio_path),
                Util.shell_escape("fakesink; touch " .. pwn_sink),
                Util.shell_escape('1+system("touch ' .. pwn_vol .. '")'),
                Util.shell_escape(SCRIPT)
            )
            os.execute(cmd)

            assert_.nil_(io.open(pwn_vol, "r"), "KOAUDIO_VOLUME executed awk code")
            assert_.nil_(io.open(pwn_sink, "r"), "KOAUDIO_SINK executed shell code")
            local status = Util.parse_status(Util.read_file(status_path))
            assert_.truthy(status, "status file missing")
            assert_.equal("70", status.volume)
            local invoked = Util.read_file(calls_path) or ""
            assert_.contains(invoked, "volume=0.700")
            assert_.contains(invoked, "! autoaudiosink")
        end)

        os.execute("rm -rf " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)

    it("stops processing queued commands after stop and restricts curl redirects", function()
        local dir = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-spec-gst-batch-" .. tostring(os.time())
        local bin = dir .. "/bin"
        local status_path = dir .. "/status"
        local cmd_path = dir .. "/cmd"
        local log_path = dir .. "/log"
        local first_path = dir .. "/first.mp3"
        local second_path = dir .. "/second.mp3"
        local calls_path = dir .. "/gst-calls"

        os.execute("mkdir -p " .. Util.shell_escape(bin))
        write_file(first_path, "")
        write_file(second_path, "")
        write_file(cmd_path, "1 stop\n2 volume 12\n3 loadfile " .. second_path .. "\n")

        local stub_gst = bin .. "/gst-launch-1.0"
        write_file(stub_gst, "#!/bin/sh\necho \"$*\" >> " .. Util.shell_escape(calls_path) .. "\nsleep 2\n")
        os.execute("chmod +x " .. Util.shell_escape(stub_gst))

        local ok, err = pcall(function()
            local cmd = string.format(
                "PATH=%s:$PATH KOAUDIO_STATUS=%s KOAUDIO_COMMAND=%s KOAUDIO_LOG=%s "
                .. "KOAUDIO_URL=%s KOAUDIO_KIND=file KOAUDIO_SINK=fakesink "
                .. "KOAUDIO_VOLUME=70 KOAUDIO_FETCH=none sh %s >/dev/null 2>&1",
                Util.shell_escape(bin),
                Util.shell_escape(status_path),
                Util.shell_escape(cmd_path),
                Util.shell_escape(log_path),
                Util.shell_escape(first_path),
                Util.shell_escape(SCRIPT)
            )
            os.execute(cmd)

            local status = Util.parse_status(Util.read_file(status_path)) or {}
            local invoked = Util.read_file(calls_path) or ""
            assert_.equal("stopped", status.state)
            assert_.equal("1", status.seq)
            assert_.equal("70", status.volume)
            assert_.falsy(invoked:find("second.mp3", 1, true), "loadfile ran after stop: " .. invoked)

            local script_text = Util.read_file(SCRIPT) or ""
            assert_.contains(script_text, "--proto-redir '=http,https'")
        end)

        os.execute("rm -rf " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)

    it("bounds volume, seek offsets, byte_rate and validates sink in GstBackend", function()
        local GstBackend = require("koaudio.backends.gstreamer")
        local dir = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-spec-gst-bounds-" .. tostring(os.time())
        os.execute("mkdir -p " .. Util.shell_escape(dir))
        local audio = dir .. "/tiny.mp3"
        write_file(audio, string.rep("x", 1000))

        local ok, err = pcall(function()
            local b = GstBackend.new{ runtime_dir = dir, sink = "fakesink; touch " .. dir .. "/bad" }
            local played, play_err = b:play{ url = audio, kind = "file" }
            assert_.falsy(played)
            assert_.equal("invalid sink element name", play_err)
            assert_.nil_(io.open(dir .. "/bad", "r"))

            local b2 = GstBackend.new{ runtime_dir = dir, sink = "fakesink" }
            assert_.equal(0, GstBackend._byte_rate{ url = audio, kind = "file", duration = 0 / 0 })
            assert_.equal(0, GstBackend._byte_rate{ url = audio, kind = "file", duration = 1e-12 })

            b2.pid = 1
            b2.item = { url = audio, kind = "file" }
            b2.byte_rate = 16000
            write_file(b2.command_path, "")
            b2:set_volume(55.7)
            b2:seek(1e15)
            b2:seek(-1e15)
            b2:seek_to(1e15)

            local cmds = Util.read_file(b2.command_path) or ""
            assert_.equal("1 volume 55\n2 seek 9999999999\n3 seek -9999999999\n4 seek_to 9999999999\n", cmds)
        end)

        os.execute("rm -rf " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)

    it("clamps forward seek at the 10-digit limit and avoids dd skip overflow in gst_control.sh", function()
        local dir = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-spec-gst-maxseek-" .. tostring(os.time())
        local bin = dir .. "/bin"
        local now_file = dir .. "/now"
        local status_path = dir .. "/status"
        local cmd_path = dir .. "/cmd"
        local log_path = dir .. "/log"
        local pid_path = dir .. "/pid"
        local audio_path = dir .. "/episode.mp3"
        local dd_args_path = dir .. "/dd-args"

        os.execute("mkdir -p " .. Util.shell_escape(bin))
        write_file(now_file, "100\n")
        write_file(cmd_path, "")
        write_file(audio_path, string.rep("x", 1024))

        local stub_date = bin .. "/date"
        write_file(stub_date, "#!/bin/sh\ncat " .. Util.shell_escape(now_file) .. "\n")
        local stub_dd = bin .. "/dd"
        write_file(stub_dd, "#!/bin/sh\necho \"$*\" >> " .. Util.shell_escape(dd_args_path) .. "\ntrap 'exit 0' TERM\nexec sleep 30\n")
        local stub_gst = bin .. "/gst-launch-1.0"
        write_file(stub_gst, "#!/bin/sh\ntrap 'exit 0' TERM\nexec sleep 30\n")
        os.execute("chmod +x " .. Util.shell_escape(stub_date) .. " "
            .. Util.shell_escape(stub_dd) .. " " .. Util.shell_escape(stub_gst))

        local ok, err = pcall(function()
            local spawn = string.format(
                "PATH=%s:$PATH KOAUDIO_STATUS=%s KOAUDIO_COMMAND=%s KOAUDIO_LOG=%s "
                .. "KOAUDIO_URL=%s KOAUDIO_KIND=file KOAUDIO_SINK=fakesink "
                .. "KOAUDIO_VOLUME=70 KOAUDIO_FETCH=none KOAUDIO_START=9999999995 "
                .. "KOAUDIO_BYTE_RATE=9999999999 sh %s >/dev/null 2>&1 & echo $! >%s",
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

            -- Seeking +10s past 9999999995 must clamp to 9999999999 instead of
            -- overflowing normalize_int and resetting OFFSET to 0.
            local handle = assert(io.open(cmd_path, "a"))
            handle:write("1 seek 10\n")
            handle:close()

            local after = wait_for(function()
                local s = read_status()
                return s and s.seq == "1" and s.state == "playing" and s
            end, 5)
            assert_.truthy(after, "pipeline never resumed after forward seek")
            assert_.equal("9999999999", after.elapsed,
                "forward seek past 10-digit limit must clamp instead of resetting to 0")

            local dd_args = Util.read_file(dd_args_path) or ""
            assert_.falsy(dd_args:find("skip=-", 1, true), "dd skip overflowed negative: " .. dd_args)
        end)

        local pid = tonumber((Util.read_file(pid_path) or ""):match("%d+"))
        if pid then
            local handle = io.open(cmd_path, "a")
            if handle then handle:write("2 stop\n") handle:close() end
            wait_for(function() return not Util.pid_alive(pid) end, 5)
            if Util.pid_alive(pid) then os.execute("kill -KILL " .. tostring(pid) .. " 2>/dev/null") end
        end
        os.execute("rm -rf " .. Util.shell_escape(dir))
        if not ok then error(err, 0) end
    end)
end)

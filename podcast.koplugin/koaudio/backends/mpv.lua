--[[--
mpv backend — the development and desktop target.

This is the reference implementation of the backend interface documented in
docs/BACKENDS.md. It is the one backend that needs nothing cross-compiled, so
it is where the UI and the directory client get built and debugged; the
Kindle (GStreamer), Kobo (ALSA/BlueALSA) and Android (MediaPlayer) backends
then implement the same protocol against the same controller code.

mpv owns the audio pipeline in its own process. We talk to it only through two
files, both created in the runtime directory:

  <base>.status   key=value, rewritten atomically by mpv_control.lua
  <base>.command  append-only "<seq> <verb> [arg]" lines we write

Nothing here blocks: the spawn returns as soon as the shell has backgrounded
mpv, and poll() is a single file read.

`item.headers` ({ name = value }) are sent with every HTTP request mpv makes
for the item, for a server that wants a sign-in. They never go on mpv's
command line, which any user can read with `ps`: they go in a config file
(`<base>.headers.conf`, `http-header-fields`) created mode 0600, passed with
`--include=<path>`, and deleted as soon as mpv reports in (it reads its
options before it runs the control script) and at stop.
]]

local Util = require("koaudio.util")

local PLUGIN_DIR = debug.getinfo(1, "S").source:match("@?(.*/)") or "./"
local CONTROL_SCRIPT = PLUGIN_DIR .. "mpv_control.lua"

local MpvBackend = {}
MpvBackend.__index = MpvBackend

MpvBackend.name = "mpv"
MpvBackend.capabilities = {
    pause = true,
    speed = true, -- `--speed`, pitch kept by `audio-pitch-correction`
    seek = true,
    volume = true,
    metadata = true,
    headers = true, -- `item.headers`, kept off the command line
}

--- mpv is the only backend that can be probed this cheaply; the device ones
-- have to look at firmware paths instead.
function MpvBackend.is_available()
    if Util.has_command("mpv") then return true end
    return false, "mpv not found on PATH"
end

function MpvBackend.new(opts)
    opts = opts or {}
    local base = (opts.runtime_dir or Util.runtime_dir()) .. "/koaudio-mpv"
    return setmetatable({
        status_path = base .. ".status",
        command_path = base .. ".command",
        pid_path = base .. ".pid",
        log_path = base .. ".log",
        headers_path = base .. ".headers.conf",
        seq = 0,
        pid = nil,
        volume = opts.volume or 70,
        speed = 1,
    }, MpvBackend)
end

--- Appends a command for mpv_control.lua to pick up on its next poll.
-- Returns false when no player is running, which doubles as the liveness check.
function MpvBackend:send(verb, arg)
    if not self.pid then return false, "no player running" end
    if type(verb) ~= "string" or not verb:match("^[%w_]+$") then
        return false, "invalid command"
    end
    local arg_str = arg ~= nil and tostring(arg) or ""
    if arg_str:find("%c") then
        return false, "invalid command argument"
    end
    local f = io.open(self.command_path, "a")
    if not f then return false, "cannot write command file" end
    self.seq = self.seq + 1
    f:write(self.seq, " ", verb, " ", arg_str, "\n")
    f:close()
    return true
end

--- `headers` as the value of mpv's `http-header-fields`, or nil and an error
-- for a header that could break out of it: a name that is not a token, or a
-- value with a control character or a comma (the list separator).
local function header_fields(headers)
    local fields = {}
    for name, value in pairs(headers) do
        if type(name) ~= "string" or not name:match("^[%w%-]+$")
            or type(value) ~= "string" or value:find("[%c,]") then
            return nil, "unsafe request header"
        end
        fields[#fields + 1] = name .. ": " .. value
    end
    table.sort(fields)
    return table.concat(fields, ",")
end

MpvBackend.header_fields = header_fields

local function finite_number(value)
    value = tonumber(value)
    if not value or value ~= value or value == math.huge or value == -math.huge then
        return nil
    end
    return value
end

function MpvBackend:play(item, opts)
    if not item or not item.url or item.url == "" then
        return false, "no URL"
    end
    opts = opts or {}
    self:stop()

    local include
    if type(item.headers) == "table" and next(item.headers) ~= nil then
        local fields, err = header_fields(item.headers)
        if not fields then return false, err end
        -- %N% quotes the value byte for byte, so nothing in it is read as
        -- config syntax.
        if not Util.write_private(self.headers_path,
            "http-header-fields=%" .. #fields .. "%" .. fields .. "\n") then
            return false, "cannot write " .. self.headers_path
        end
        include = self.headers_path
    end

    -- Truncated, not appended: sequence numbers restart with each player, so a
    -- leftover file from the last run would look like commands from the future.
    local f = io.open(self.command_path, "w")
    if f then f:close() end
    os.remove(self.status_path)
    self.seq = 0

    local volume = Util.clamp(finite_number(opts.volume) or finite_number(self.volume) or 70, 0, 100)
    local speed = Util.clamp(finite_number(opts.speed) or 1, 0.25, 4)

    local args = {
        "--no-video",
        "--really-quiet",
        "--no-terminal",
        "--idle=no",
        "--volume=" .. tostring(volume),
        -- A live stream that stalls should recover rather than end the file.
        "--stream-lavf-o=reconnect=1,reconnect_streamed=1,reconnect_delay_max=5",
        "--script=" .. Util.shell_escape(CONTROL_SCRIPT),
        -- Started at its rate rather than set once running, so the first
        -- second is not at 1x. Pitch correction is mpv's default (scaletempo2
        -- inserted when the rate is not 1); said explicitly so a user mpv.conf
        -- cannot turn a podcast into chipmunks.
        "--speed=" .. string.format("%.3f", speed),
        "--audio-pitch-correction=yes",
    }
    if include then args[#args + 1] = "--include=" .. Util.shell_escape(include) end
    if item.kind == "stream" then
        -- Radio needs a real buffer on a slow link; a file does not, and
        -- caching a whole podcast episode into RAM would be hostile on a device
        -- with 256 MB.
        args[#args + 1] = "--cache=yes"
        args[#args + 1] = "--demuxer-readahead-secs=10"
    end

    -- `--` ends the options: mpv reads any argument that starts with "-" as
    -- one, wherever it is, so a URL of "--log-file=<path>" overwrote that
    -- file with mpv's log.
    local kind = item.kind == "file" and "file" or "stream"
    local cmd = string.format(
        "KOAUDIO_STATUS=%s KOAUDIO_COMMAND=%s KOAUDIO_KIND=%s mpv %s -- %s >%s 2>&1 & echo $! >%s",
        Util.shell_escape(self.status_path),
        Util.shell_escape(self.command_path),
        kind,
        table.concat(args, " "),
        Util.shell_escape(item.url),
        Util.shell_escape(self.log_path),
        Util.shell_escape(self.pid_path)
    )

    os.execute("sh -c " .. Util.shell_escape(cmd))

    local pid = tonumber((Util.read_file(self.pid_path) or ""):match("%d+"))
    if not pid then
        os.remove(self.headers_path)
        return false, "failed to start mpv (see " .. self.log_path .. ")"
    end
    self.pid = pid
    self.volume = volume
    self.speed = speed
    return true
end

function MpvBackend:stop()
    if self.pid then
        self:send("stop")
        -- mpv_control.lua turns "stop" into a clean quit, but a wedged player
        -- that has stopped polling would never see it.
        os.execute("kill " .. self.pid .. " 2>/dev/null")
        self.pid = nil
    end
    os.remove(self.status_path)
    os.remove(self.headers_path)
    return true
end

function MpvBackend:pause() return self:send("pause") end
function MpvBackend:resume() return self:send("resume") end

function MpvBackend:set_volume(level)
    level = finite_number(level)
    if not level then return false, "invalid volume" end
    level = Util.clamp(level, 0, 100)
    self.volume = level
    return self:send("volume", level)
end

--- Playback rate, pitch kept. `elapsed` in the status file stays media time
-- (mpv's time-pos), so positions and seeks need no conversion.
function MpvBackend:set_speed(rate)
    rate = finite_number(rate)
    if not rate then return false, "invalid speed" end
    rate = Util.clamp(rate, 0.25, 4)
    self.speed = rate
    return self:send("speed", string.format("%.3f", rate))
end

--- Relative seek, in seconds. Meaningless on a live stream; the caller checks
-- capabilities and the item kind before offering it.
function MpvBackend:seek(seconds)
    seconds = finite_number(seconds)
    if not seconds then return false, "invalid seek offset" end
    return self:send("seek", seconds)
end

function MpvBackend:seek_to(seconds)
    seconds = finite_number(seconds)
    if not seconds then return false, "invalid seek offset" end
    return self:send("seek_to", seconds)
end

--- Non-blocking. Returns the parsed status table, or nil when there is nothing
-- to report yet (mpv still starting, or no player at all).
function MpvBackend:poll()
    if not self.pid then return nil end
    if not Util.pid_alive(self.pid) then
        os.remove(self.headers_path)
        self.pid = nil
        local status = Util.parse_status(Util.read_file(self.status_path))
        -- A player that exited without writing a terminal state died on us.
        if status and (status.state == "stopped" or status.state == "error") then
            return status
        end
        return { state = "error", error = "player exited unexpectedly" }
    end
    local status = Util.parse_status(Util.read_file(self.status_path))
    -- mpv has read its options by the time its control script writes a
    -- status, so the headers file has done its job.
    if status then os.remove(self.headers_path) end
    return status
end

function MpvBackend:is_running()
    return self.pid ~= nil and Util.pid_alive(self.pid)
end

return MpvBackend

--[[--
mpv-side half of the mpv backend. **This file is loaded by mpv, not KOReader** —
it runs inside mpv's own embedded Lua interpreter and only has mpv's `mp` API
available.

It implements both sides of the contract in docs/PROTOCOL.md:

  * writes the key=value status file, atomically, on every state change and
    once a second while playing;
  * polls the command file and applies any line whose sequence number it has
    not seen yet.

Using mpv's own scripting here rather than mpv's JSON IPC socket is deliberate:
it needs no socket library on the KOReader side, and it makes mpv speak exactly
the same file protocol the native Kindle/Kobo backends will speak, so the
controller code is identical across every platform.

Paths come in via environment variables set by the spawning process.
]]

local status_path = os.getenv("KOAUDIO_STATUS")
local command_path = os.getenv("KOAUDIO_COMMAND")
local item_kind = os.getenv("KOAUDIO_KIND") or "stream"

local last_seq = 0

--- A value for the key=value status file. Stream metadata (ICY titles above
-- all) and error strings come from the network: a newline in one would start a
-- line of its own, so "\nstate=error" in a station's title flips the player's
-- state. Control characters become spaces.
local function clean(value)
    return (tostring(value or ""):gsub("%c", " "))
end

local function write_status()
    if not status_path then return end
    local metadata = mp.get_property_native("metadata") or {}
    local idle = mp.get_property_bool("core-idle")
    local paused = mp.get_property_bool("pause")

    local state
    if paused then
        state = "paused"
    elseif idle then
        state = "buffering"
    else
        state = "playing"
    end

    local lines = {
        "state=" .. clean(state),
        "title=" .. clean(metadata["icy-title"] or metadata["title"]),
        "artist=" .. clean(metadata["artist"]),
        "name=" .. clean(metadata["icy-name"]),
        "codec=" .. clean(mp.get_property("audio-codec-name")),
        "bitrate=" .. clean(math.floor((mp.get_property_number("audio-bitrate") or 0) / 1000)),
        "volume=" .. clean(math.floor(mp.get_property_number("volume") or 0)),
        "elapsed=" .. clean(math.floor(mp.get_property_number("time-pos") or 0)),
        "duration=" .. clean(math.floor(mp.get_property_number("duration") or 0)),
        "seq=" .. clean(last_seq),
    }

    local tmp = status_path .. ".tmp"
    local f = io.open(tmp, "w")
    if not f then return end
    -- The playback rate. `elapsed` above is media time whatever it is.
    lines[#lines + 1] = string.format("speed=%.3f", mp.get_property_number("speed") or 1)
    f:write(table.concat(lines, "\n"), "\n")
    f:close()
    os.rename(tmp, status_path)
end

local function finite_number(value)
    value = tonumber(value)
    if not value or value ~= value or value == math.huge or value == -math.huge then
        return nil
    end
    return value
end

local function apply(verb, arg)
    if verb == "pause" then
        mp.set_property_bool("pause", true)
    elseif verb == "resume" then
        mp.set_property_bool("pause", false)
    elseif verb == "toggle" then
        mp.set_property_bool("pause", not mp.get_property_bool("pause"))
    elseif verb == "stop" then
        mp.commandv("quit")
    elseif verb == "volume" then
        local n = finite_number(arg)
        if n then
            if n < 0 then n = 0 elseif n > 100 then n = 100 end
            mp.set_property_number("volume", n)
        end
    elseif verb == "seek" then
        local n = finite_number(arg)
        if n then mp.commandv("seek", tostring(n), "relative") end
    elseif verb == "seek_to" then
        local n = finite_number(arg)
        if n then mp.commandv("seek", tostring(n), "absolute") end
    elseif verb == "speed" then
        local n = tonumber(arg)
        if n and n >= 0.25 and n <= 4 then mp.set_property_number("speed", n) end
    elseif verb == "loadfile" and arg and arg ~= "" then
        mp.commandv("loadfile", arg, "replace")
    end
    write_status()
end

local function poll_commands()
    if not command_path then return end
    local f = io.open(command_path, "r")
    if not f then return end
    local content = f:read("*a") or ""
    f:close()
    for line in content:gmatch("[^\r\n]+") do
        -- "<seq> <verb> [argument]" — the argument may itself contain spaces.
        local seq, verb, arg = line:match("^(%d+)%s+(%S+)%s*(.*)$")
        seq = tonumber(seq)
        if seq and seq > last_seq then
            last_seq = seq
            apply(verb, arg)
        end
    end
end

mp.observe_property("metadata", "native", write_status)
mp.observe_property("core-idle", "bool", write_status)
mp.observe_property("pause", "bool", write_status)
mp.add_periodic_timer(1, write_status)
mp.add_periodic_timer(0.25, poll_commands)

mp.register_event("end-file", function(event)
    if not status_path then return end
    -- Distinguish "the stream dropped" from a normal teardown (requested quit,
    -- or a local file reaching end-of-file): the former is an error the UI must
    -- surface, the latter ends cleanly as stopped.
    local reason = event and event.reason
    local stopped = reason == "quit" or (item_kind == "file" and reason == "eof")
    local state = stopped and "stopped" or "error"
    local err = (event and (event.error or event.file_error)) or ""
    local f = io.open(status_path .. ".tmp", "w")
    if f then
        f:write("state=", clean(state))
        if state == "error" then f:write("\nerror=", clean(err)) end
        f:write("\nseq=", clean(last_seq), "\n")
        f:close()
        os.rename(status_path .. ".tmp", status_path)
    end
end)

write_status()

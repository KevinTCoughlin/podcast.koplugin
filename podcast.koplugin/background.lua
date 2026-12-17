--[[--
Runs work in a forked subprocess **without** blocking or trapping the UI.

`Trapper:dismissableRunInSubprocess` is the right tool when the user asked for
something and is waiting for it: it shows a message, and a tap cancels. Work
the plugin starts on its own -- a refresh because the Wi-Fi came up, a queued
download -- must do neither. The user is reading; a message over the page, or a
tap that turns a page and silently cancels a download, would both be wrong.

So this forks the same way (KOReader's `ffiutil.runInSubProcess`, which also
lowers the child's priority), and polls for the result from a UIManager task
instead of a coroutine: nothing is shown, no input is captured, and the reader
carries on. The task's return value comes back through a pipe, serialized with
LuaJIT's `string.buffer` as Trapper does, so it must be plain data.

`cancel()` SIGKILLs the child and keeps collecting it so it does not linger as
a zombie. For a download that leaves the partial file, which is what the next
attempt resumes from.
]]

local Background = {}

--- SIGKILLs a child and its process group. `ffiutil.terminateSubProcess`
-- kills only the group, which the child makes for itself once it runs
-- (setpgid in runInSubProcess). A job cancelled before then -- the queue
-- moving on to the next download and being stopped in the same moment --
-- had no group yet: the kill missed, and the child ran its whole task,
-- downloading on into the file the next run resumes, while `reap` waited on
-- it. Call it before anything collects the child, so `pid` is still this
-- child's and no one else's.
function Background.kill(pid)
    pcall(function()
        local ffi = require("ffi")
        pcall(ffi.cdef, "int kill(int, int);")
        ffi.C.kill(-pid, 9)
        ffi.C.kill(pid, 9)
    end)
end

--- Starts `task` in a subprocess and returns a job, or nil and an error.
-- `on_done(ok, result)` runs on the UI loop when the child finishes: `ok` is
-- false with an error string when the task raised or returned nothing usable.
-- `opts.interval` is the poll interval in seconds (default 1), and
-- `opts.on_poll(job)` runs at every poll while the child is still working --
-- which is where a caller can look at a file growing on disk.
function Background.run(task, on_done, opts)
    opts = opts or {}
    local ffiutil = require("ffi/util")
    local buffer = require("string.buffer")
    local UIManager = require("ui/uimanager")
    local interval = opts.interval or 1

    local pid, read_fd = ffiutil.runInSubProcess(function(_pid, write_fd)
        local ok, result = pcall(task)
        local packed_ok, data = pcall(buffer.encode, { ok = ok, result = result })
        if not packed_ok then
            data = buffer.encode({ ok = false, result = "the result could not be passed back" })
        end
        ffiutil.writeToFD(write_fd, data, true)
    end, true)
    if not pid then return nil, tostring(read_fd) end

    local job = { pid = pid, done = false }

    local function collect()
        if ffiutil.isSubProcessDone(pid) then return end
        UIManager:scheduleIn(5, collect)
    end

    local poll
    local function finish(ok, result)
        job.done = true
        UIManager:unschedule(poll)
        on_done(ok, result)
    end

    poll = function()
        if job.done then return end
        local exited = ffiutil.isSubProcessDone(pid)
        local readable = read_fd and ffiutil.getNonBlockingReadSize(read_fd) ~= 0
        if not exited and not readable then
            if opts.on_poll then pcall(opts.on_poll, job) end
            UIManager:scheduleIn(interval, poll)
            return
        end
        -- The child writes once and closes, so this reads to its end; a result
        -- larger than the pipe buffer is still being written, and reading is
        -- what lets the child finish.
        local text = read_fd and ffiutil.readAllFromFD(read_fd) or ""
        read_fd = nil
        if not exited then collect() end
        local decoded_ok, decoded = pcall(buffer.decode, text)
        if not decoded_ok or type(decoded) ~= "table" then
            finish(false, "the background task stopped without a result")
        elseif not decoded.ok then
            finish(false, tostring(decoded.result))
        else
            finish(true, decoded.result)
        end
    end

    --- Kills the child. `on_done` is not called.
    function job.cancel()
        if job.done then return end
        job.done = true
        UIManager:unschedule(poll)
        Background.kill(pid)
        ffiutil.terminateSubProcess(pid)
        local fd = read_fd
        read_fd = nil
        local function reap()
            if fd and ffiutil.getNonBlockingReadSize(fd) ~= 0 then
                -- Unblock a child stuck writing, so it can exit.
                ffiutil.readAllFromFD(fd)
                fd = nil
            end
            if ffiutil.isSubProcessDone(pid) then
                if fd then ffiutil.readAllFromFD(fd) end
                return
            end
            UIManager:scheduleIn(2, reap)
        end
        reap()
    end

    UIManager:scheduleIn(interval, poll)
    return job
end

--- Runs `task` in this process and calls `on_done` straight away, with the same
-- arguments the subprocess runner would. For the CLI harness and the specs.
function Background.run_inline(task, on_done)
    local ok, result = pcall(task)
    local job = { done = true, cancel = function() end }
    on_done(ok, result)
    return job
end

return Background

-- Background.run's cancel against a stand-in for KOReader's ffi/util that
-- forks for real but, like a child that has not run yet, makes no process
-- group of its own. KOReader's terminateSubProcess kills only the group
-- (kill(-pid)), so a job cancelled straight after its fork survived and ran
-- its whole task: the soak saw cancelled downloads carry on for minutes.

local ffi = require("ffi")
for _, declaration in ipairs({
    "int fork(void);",
    "int kill(int, int);",
    "unsigned int sleep(unsigned int);",
    "int usleep(unsigned int);",
    "void _exit(int);",
    "int waitpid(int, int *, int);",
}) do
    pcall(ffi.cdef, declaration)
end

local WNOHANG = 1

local function collected(pid)
    local result = ffi.C.waitpid(pid, ffi.new("int[1]"), WNOHANG)
    return result == pid or result == -1
end

local function with_stand_ins(fn)
    local saved_util, saved_ui = package.loaded["ffi/util"], package.loaded["ui/uimanager"]
    local tasks = {}
    package.loaded["ui/uimanager"] = {
        scheduleIn = function(_, _seconds, task) tasks[#tasks + 1] = task end,
        unschedule = function(_, task)
            for index = #tasks, 1, -1 do
                if tasks[index] == task then table.remove(tasks, index) end
            end
        end,
    }
    local children = {}
    package.loaded["ffi/util"] = {
        runInSubProcess = function()
            local pid = ffi.C.fork()
            if pid == 0 then
                ffi.C.sleep(30)
                ffi.C._exit(0)
            end
            children[#children + 1] = pid
            return pid, nil
        end,
        isSubProcessDone = collected,
        -- KOReader's: the group only.
        terminateSubProcess = function(pid)
            if not collected(pid) then ffi.C.kill(-pid, 9) end
        end,
        getNonBlockingReadSize = function() return 0 end,
        readAllFromFD = function() return "" end,
    }
    local ok, err = pcall(fn, tasks)
    for _, pid in ipairs(children) do
        ffi.C.kill(pid, 9)
        ffi.C.waitpid(pid, ffi.new("int[1]"), 0)
    end
    package.loaded["ffi/util"], package.loaded["ui/uimanager"] = saved_util, saved_ui
    if not ok then error(err, 0) end
end

describe("Background", function()
    it("stops a job cancelled before its child has a process group", function()
        with_stand_ins(function(tasks)
            local Background = require("background")
            local finished = false
            local job = assert(Background.run(function() end, function() finished = true end))
            job.cancel()
            local gone = false
            for _ = 1, 100 do
                if collected(job.pid) then
                    gone = true
                    break
                end
                ffi.C.usleep(10000)
            end
            assert_.truthy(gone, "the cancelled child was still running a second later")
            assert_.falsy(finished, "on_done ran for a cancelled job")
            -- Whatever reaping was left to do finds it collected.
            for _, task in ipairs(tasks) do task() end
        end)
    end)
end)

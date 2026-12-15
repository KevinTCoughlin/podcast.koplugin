#!/usr/bin/env luajit
--[[--
Runs the seeded fuzz harness in spec/fuzz.lua for as long as you like.

    luajit tools/fuzz.lua [iterations] [seed] [target]   # default 20000 1 all
    luajit tools/fuzz.lua seeds <from> <to> [iterations] # many seeds
    luajit tools/fuzz.lua replay <target> <seed> <index> # one case, with a traceback

Exits non-zero on the first failure of any target and prints the command that
replays it.
]]

local here = arg[0]:match("^(.*)/tools/[^/]+$") or "."
package.path = table.concat({
    here .. "/podcast.koplugin/?.lua",
    here .. "/podcast.koplugin/?/init.lua",
    here .. "/spec/?.lua",
    package.path,
}, ";")

local Fuzz = require("fuzz")

if arg[1] == "replay" then
    local ok, err = xpcall(function()
        Fuzz.replay(arg[2], tonumber(arg[3]), tonumber(arg[4]))
    end, debug.traceback)
    print(ok and "case passes" or err)
    os.exit(ok and 0 or 1)
end

local from, to, iterations, only
if arg[1] == "seeds" then
    from, to = tonumber(arg[2]) or 1, tonumber(arg[3]) or 10
    iterations = tonumber(arg[4]) or 20000
else
    iterations = tonumber(arg[1]) or 20000
    from = tonumber(arg[2]) or 1
    to = from
    only = arg[3]
end

local started = os.clock()
local clean = true
for seed = from, to do
    local failures = Fuzz.run(iterations, seed, only)
    for _, failure in ipairs(failures) do
        print(string.format("FAIL %s seed=%d case=%d: %s",
            failure.target, failure.seed, failure.index, failure.err))
        print(string.format("  replay: luajit tools/fuzz.lua replay %s %d %d",
            failure.target, failure.seed, failure.index))
    end
    clean = clean and #failures == 0
    print(string.format("seed %d: %d cases per target, %s", seed, iterations,
        #failures == 0 and "clean" or (#failures .. " failing target(s)")))
    io.stdout:flush()
end
print(string.format("%.1f s", os.clock() - started))
os.exit(clean and 0 or 1)

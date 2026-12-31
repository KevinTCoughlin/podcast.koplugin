#!/usr/bin/env luajit
-- Entry point for the test suite: `luajit spec/run.lua` from the repo root.

local here = arg[0]:match("^(.*)/[^/]+$") or "."
local root = here:match("^(.*)/spec$") or (here .. "/..")

package.path = table.concat({
    root .. "/podcast.koplugin/?.lua",
    root .. "/podcast.koplugin/?/init.lua",
    here .. "/?.lua",
    package.path,
}, ";")

local Runner = require("runner")
local Scratch = require("scratch")

describe = Runner.describe
it = Runner.it
assert_ = Runner.assert

local specs = {
    "xml_spec",
    "datetime_spec",
    "url_spec",
    "sha256_spec",
    "parser_spec",
    "opml_spec",
    "transcript_spec",
    "chapters_spec",
    "scrub_spec",
    "speed_spec",
    "sweep_spec",
    "timeline_spec",
    "nowplaying_spec",
    "listening_spec",
    "sleeptimer_spec",
    "library_spec",
    "retention_spec",
    "autorefresh_spec",
    "queue_spec",
    "upnext_spec",
    "fetch_spec",
    "background_spec",
    "feedcache_spec",
    "directory_spec",
    "abs_spec",
    "abs_progress_spec",
    "abs_books_spec",
    "player_spec",
    "mpv_control_spec",
    "gst_control_spec",
    "fuzz_spec",
}

Scratch.start()

-- A spec that raises outside an `it` stops the run, but the scratch directory
-- still goes.
local loaded, err = xpcall(function()
    for _, spec in ipairs(specs) do
        io.write("\n", spec, " ")
        require(spec)
    end
end, debug.traceback)

local passed = Runner.report()
if not loaded then print("\nABORTED: " .. tostring(err)) end
Scratch.finish()
os.exit((loaded and passed) and 0 or 1)

-- Runs after KOReader's main loop has returned (userpatch priority 8, "before
-- exit"), for 2-podcast-switch.lua: whichever way KOReader was left, the
-- episode must have stopped by now, the backend with it, and its place kept.
local logger = require("logger")

local tally = PODCAST_SWITCH -- luacheck: ignore
if not tally then
    logger.warn("SMOKE RESULT: 0 passed, 1 failed, 0 skipped (the switch test never started)")
    return
end

-- Promptly, too: a run killed by the harness's timeout also ends in quit(),
-- and must not pass for one that quit on its own.
local waited = tally.closed_at and os.time() - tally.closed_at
tally.record(waited ~= nil and waited <= 10, "KOReader quit on its own after the last step",
    waited and ("took " .. waited .. " s") or "the last step never ran")

local listening = tally.listening()
tally.record(listening ~= nil and not listening:is_active(), "stopped by the time KOReader quits",
    "the episode is still playing")
local backend = listening and listening.player and listening.player.backend
tally.record(backend ~= nil and not backend:is_running(), "no backend left running after quit",
    "the backend is still running")
local saved = listening and tally.saved_position() or 0
tally.record(saved >= 15, "the place was kept on the way out", "saved " .. tostring(saved))
for pid in pairs(tally.pids or {}) do
    logger.warn("SMOKE switch backend pid: " .. tostring(pid))
end

logger.warn(string.format("SMOKE RESULT: %d passed, %d failed, 0 skipped", tally.pass, tally.fail))

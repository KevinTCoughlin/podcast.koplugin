--[[--
When listening progress goes to Audiobookshelf, and how (abs/progress.lua has
the rules).

One per KOReader process (`Sync.shared`), like the player. It hooks the
library (`library.on_progress`), so every place saved for an Audiobookshelf
episode is queued, and sends the queue:

  * **at once** on a pause, a stop, the sleep timer stopping playback, and
    when the network comes up (listening.lua and main.lua call `flush`);
  * **soon** after any other change -- the saves while an episode plays, a
    Mark played -- at most once a minute (`soon`), so a long episode keeps the
    server's place close without a request every few seconds.

A flush runs in a background subprocess (background.lua): nothing is shown and
nothing waits on it. Offline, or signed out, it does nothing and the queue
waits. One runs at a time; asking for another while one runs makes one more
run after it.
]]

local Background = require("background")
local Progress = require("abs.progress")

local Sync = {}
Sync.__index = Sync

--- The fewest seconds between two "soon" flushes.
Sync.MIN_INTERVAL = 60
--- How long "soon" waits for more changes before it sends.
Sync.DEBOUNCE = 10

local shared = nil

local function default_online()
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if not ok or not NetworkMgr then return true end
    return NetworkMgr:isConnected()
end

local function default_scheduler()
    local ok, UIManager = pcall(require, "ui/uimanager")
    if not ok or not UIManager or not UIManager.scheduleIn then return nil end
    return {
        schedule = function(seconds, fn) UIManager:scheduleIn(seconds, fn) end,
        unschedule = function(fn) UIManager:unschedule(fn) end,
    }
end

--- `opts`: library, source (abs/source.lua), and optionally run (a
-- Background.run-like runner), is_online(), clock(), scheduler { schedule,
-- unschedule }, skip(episode) (true for the episode playing, whose place is
-- not taken from the server while it plays).
function Sync.new(opts)
    local self = setmetatable({
        library = opts.library,
        source = opts.source,
        run = opts.run or Background.run,
        is_online = opts.is_online or default_online,
        clock = opts.clock or os.time,
        scheduler = opts.scheduler or default_scheduler(),
        skip = opts.skip,
        running = nil,
        again = false,
        last_flush = nil,
        _soon = nil,
        last = nil,
    }, Sync)
    return self
end

--- The Sync for this KOReader process, created on first use.
function Sync.shared(opts)
    if not shared then
        shared = Sync.new(opts)
        shared:attach()
    end
    return shared
end

--- Forgets the process-wide Sync. Specs only.
function Sync._reset_shared()
    if shared then shared:detach() end
    shared = nil
end

--- Hooks the library, so places saved for Audiobookshelf episodes queue.
function Sync:attach()
    self.library.on_progress = function(episode) self:noted(episode) end
end

function Sync:detach()
    if self.library.on_progress then self.library.on_progress = nil end
    self:_cancel_soon()
end

--- How many places wait to be sent.
function Sync:pending_count()
    return Progress.count(self.library)
end

--- The library's hook: queues `episode`'s place, and sends it soon.
function Sync:noted(episode)
    if Progress.note(self.library, episode, self.clock()) then self:soon() end
end

function Sync:_cancel_soon()
    if self._soon and self.scheduler then self.scheduler.unschedule(self._soon) end
    self._soon = nil
end

--- Sends the queue in a little while: after DEBOUNCE seconds, and no sooner
-- than MIN_INTERVAL after the last flush. One wait at a time.
function Sync:soon()
    if self._soon or not self.scheduler then return end
    local wait = Sync.DEBOUNCE
    if self.last_flush then
        local elapsed = self.clock() - self.last_flush
        if elapsed >= 0 then
            wait = math.max(wait, Sync.MIN_INTERVAL - elapsed)
        else
            self.last_flush = nil
        end
    end
    self._soon = function()
        self._soon = nil
        self:flush("periodic")
    end
    self.scheduler.schedule(wait, self._soon)
end

--- Sends the queue now, in the background. `on_done(summary)`, if given, is
-- called when it ends (with nil when nothing ran: offline, signed out,
-- nothing queued). Returns whether a flush started (or was lined up behind
-- the one running).
function Sync:flush(reason, on_done)
    if self.running then
        self.again = true
        if on_done then
            local previous = self.running.on_done
            self.running.on_done = function(summary)
                if previous then previous(summary) end
                on_done(summary)
            end
        end
        return true
    end
    local source = self.source
    local entries = Progress.entries(self.library)
    if #entries == 0 or not source:signed_in() or not self.is_online() then
        if on_done then on_done(nil) end
        return false
    end
    self:_cancel_soon()
    self.last_flush = self.clock()

    -- What the child needs, as plain data.
    local seen = {}
    for _index, entry in ipairs(entries) do
        local state = self.library:episode{ feed_url = "abs:" .. entry.item, guid = entry.episode }
        seen[Progress.key(entry.item, entry.episode)] = tonumber(state.abs_seen)
    end
    local account = source.account:copy()
    local http_kind, user_agent = source.http, source.user_agent
    local function task()
        local Client = require("abs.client")
        local ChildProgress = require("abs.progress")
        local client = Client.new{ account = account, http = http_kind, user_agent = user_agent }
        local results = ChildProgress.flush(client, entries, seen)
        return { results = results, account = client.changed and client.account.data or nil }
    end

    -- What the account was when the child started: its tokens are only
    -- taken back if the account here is still that one (Source:adopt).
    local running = { reason = reason, on_done = on_done, account = account:copy().data }
    self.running = running
    local job, err = self.run(task, function(ok, result)
        self:_finish(running, ok, result)
    end)
    if not job and self.running == running then
        -- The fork failed: try again later.
        self.running = nil
        self.last = { error = tostring(err) }
        if on_done then on_done(nil) end
        return false
    end
    return true
end

function Sync:_finish(running, ok, result)
    if self.running ~= running then return end
    self.running = nil
    local summary
    if ok and type(result) == "table" then
        if type(result.account) == "table" then self.source:adopt(result.account, running.account) end
        summary = Progress.apply_results(self.library, result.results, self.skip)
        self.library:save()
    else
        summary = { error = tostring(result) }
    end
    summary.at = self.clock()
    summary.reason = running.reason
    self.last = summary
    if running.on_done then running.on_done(summary) end
    if self.again then
        -- Asked for while this one ran: whatever was noted since goes now.
        self.again = false
        if Progress.count(self.library) > 0 then self:flush(running.reason) end
    end
end

--- Takes the server's places for a show's `episodes` where they are newer
-- (`by_episode` as Progress.fetch_show returns it), and saves. Returns how
-- many changed.
function Sync:apply_pulled(episodes, by_episode)
    if type(by_episode) ~= "table" then return 0 end
    -- It came back from a child: checked again.
    local checked = {}
    for episode_id, value in pairs(by_episode) do
        local server = Progress.parse_checked(value)
        if server and server.episode == episode_id then checked[episode_id] = server end
    end
    local changed = Progress.apply_pulled(self.library, episodes, checked, self.skip)
    self.library:save()
    return changed
end

return Sync

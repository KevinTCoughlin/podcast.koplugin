--[[--
The one long-lived owner of playback.

KOReader builds a fresh instance of every plugin for each screen: one for the
file manager, and another each time a book opens (ReaderUI), and it closes the
old instance as it goes. Anything an instance owns dies with its screen. The
player used to be the instance's, and the instance stopped it on
`CloseWidget`, so opening a book -- the moment a podcast matters on an
e-reader -- killed the episode, and the reader's menu showed Now playing
greyed out.

So the player, the episode playing, the now-playing screen and a background
tick live here, in one object per KOReader process (`Listening.shared()`), and
every plugin instance uses that one. Lua modules load once per process, which
is what keeps it alive across the switch. shoutkit.koplugin's radio does the
same (its playback/radio.lua).

The background tick reads the backend's status every few seconds while
something is playing, whether or not now playing is open, and saves the
position by media time played (Speed.save_due) when now playing is closed:
with the screen closed and the book open, the resume point still keeps up.
Now playing saves for itself while it is open.

Playback never stops because a screen closed, since an instance cannot tell a
screen being replaced from the last one going. It stops when KOReader does:

  * **`Exit`, `Restart`, `PowerOff`, `Reboot`.** The active screen's instance
    calls `shutdown()` at once.
  * **`UIManager:quit()`**, which every way out of KOReader ends in, with or
    without one of those events (the file manager's own Exit confirmation
    sends none). It is wrapped once per process, and the position is saved
    and the backend stopped first; a scheduled task would be too late, since
    `quit()` drops every task still queued.
]]

local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local _ = require("gettext")

local Library = require("library")
local NowPlaying = require("ui/nowplaying")
local Player = require("koaudio.player")
local Speed = require("speed")

local Listening = {}
Listening.__index = Listening

--- Seconds between background ticks while something plays. A tick is a read
-- of the status file, never a repaint.
Listening.TICK_SECONDS = 5

local shared = nil

function Listening.new(opts)
    opts = opts or {}
    return setmetatable({
        library = opts.library,
        -- Built lazily: building a Player probes every backend, and there is
        -- no reason to do that for a user who never plays anything.
        player = nil,
        episode = nil,
        now_playing = nil,
        -- Media seconds at the last background save (see Speed.save_due).
        saved_elapsed = 0,
        _background = nil,
    }, Listening)
end

--- The listening state for this KOReader process, created on first use with
-- `opts.library` (or a default Library).
function Listening.shared(opts)
    if not shared then
        opts = opts or {}
        shared = Listening.new{ library = opts.library or Library.new{} }
        Listening._hook_quit()
    end
    return shared
end

--- Forgets the process-wide state. Specs only.
function Listening._reset_shared()
    if shared then shared:shutdown() end
    shared = nil
end

--- Builds the Player. A method, so specs can hand in a scripted backend.
function Listening:_new_player()
    return Player.new{ volume = 60 }
end

function Listening:get_player()
    if not self.player then self.player = self:_new_player() end
    return self.player
end

--- Whether an episode is open in the player: playing, paused or loading.
function Listening:is_active()
    local player = self.player
    return player ~= nil and player.item ~= nil
        and player.state ~= "stopped" and player.state ~= "error"
end

-- Lifecycle -----------------------------------------------------------------

local quit_hooked = false
--- Every way out of KOReader ends in `UIManager:quit()`, including the ones
-- that send no event a plugin could hear. Wrapped once per process; a failure
-- to stop must never be what keeps KOReader from quitting.
function Listening._hook_quit()
    if quit_hooked or type(UIManager.quit) ~= "function" then return end
    quit_hooked = true
    local quit = UIManager.quit
    UIManager.quit = function(...)
        if shared then
            local ok, err = pcall(shared.shutdown, shared)
            if not ok then logger.warn("Podcasts: stopping on quit:", err) end
        end
        return quit(...)
    end
end

--- KOReader is going away: keep the place and stop the backend process
-- rather than orphan it.
function Listening:shutdown()
    self:stop()
end

-- Playback ------------------------------------------------------------------

--- Writes the player's position for the episode playing. A zero means "not
-- reported yet" more often than "at the very start", so it is not written
-- over a resume point.
function Listening:save_position()
    local player, episode = self.player, self.episode
    if not player or not episode then return false end
    local elapsed = tonumber(player.status and player.status.elapsed)
    if not elapsed or elapsed <= 0 or elapsed ~= elapsed then return false end
    self.library:set_position(episode, elapsed)
    self.library:save()
    self.saved_elapsed = elapsed
    return true
end

--- Called once `episode` has started playing (ui/episodes.lua): remembers
-- it, keeps the background tick going and opens now playing.
function Listening:started(episode)
    self.episode = episode
    self.saved_elapsed = 0
    self:ensure_background()
    return self:open_now_playing()
end

local function now_playing_open(self)
    return self.now_playing ~= nil and self.now_playing.dialog ~= nil
end

--- One background tick: the backend's status, and the position when now
-- playing is not saving it. Returns the player's state.
function Listening:tick()
    local player = self.player
    if not player then return nil end
    local state = player:tick()
    if self.episode and not now_playing_open(self)
        and Speed.save_due(self.saved_elapsed, player.status and player.status.elapsed) then
        self:save_position()
    end
    return state
end

--- Keeps one background tick scheduled while an episode is open. There is
-- only ever one, however many screens come and go.
function Listening:ensure_background()
    if self._background then return end
    self._background = function()
        self._background = nil
        self:tick()
        if self:is_active() then self:ensure_background() end
    end
    UIManager:scheduleIn(Listening.TICK_SECONDS, self._background)
end

function Listening:_stop_background()
    if self._background then
        UIManager:unschedule(self._background)
        self._background = nil
    end
end

--- Stops playback, keeping the place.
function Listening:stop()
    self:_stop_background()
    if self.now_playing then
        local screen = self.now_playing
        self.now_playing = nil
        screen:close()
    end
    if self.player and self.player.state ~= "stopped" then
        -- The latest position, not the one from the last tick, which can be
        -- seconds old.
        pcall(self.player.tick, self.player)
        self:save_position()
        self.player:stop()
    end
end

--- Opens now playing for what is playing, closing any other copy first.
function Listening:open_now_playing()
    local player = self:get_player()
    if self.now_playing then self.now_playing:close() end
    local episode = self.episode or {
        -- Just enough for the screen: the position is keyed by the guid.
        guid = player.item and player.item.url,
        title = player.item and player.item.title or _("Episode"),
        url = player.item and player.item.url,
    }
    local screen
    screen = NowPlaying.new{
        player = player,
        library = self.library,
        episode = episode,
        on_close = function()
            if self.now_playing == screen then self.now_playing = nil end
            -- Its saves are counted from where the screen last wrote.
            if screen.saved_elapsed and screen.saved_elapsed > 0 then
                self.saved_elapsed = screen.saved_elapsed
            end
        end,
    }
    self.now_playing = screen
    screen:show()
    return screen
end

--- The menu's Now playing: the screen for what is playing, or a message.
function Listening:show_now_playing()
    if not self:is_active() then
        UIManager:show(InfoMessage:new{ text = _("Nothing is playing."), timeout = 3 })
        return nil
    end
    return self:open_now_playing()
end

return Listening

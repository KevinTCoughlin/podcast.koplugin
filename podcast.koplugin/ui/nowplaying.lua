--[[--
The podcast player.

Differs from a radio now-playing screen in the two ways that matter: an episode
has a duration and a position, so it can be seeked and must be resumed; and the
position has to be *persisted*, because the whole point of a podcast client is
that closing it does not lose your place.

Position is written to the library on a timer rather than on every tick. A
LuaSettings flush is a file write, and doing one per second on a device with
slow flash and a finite flash lifetime is antisocial for no benefit.

Under the position sits the scrubber (ui/scrubber.lua): tap the bar to jump
there, hold it to type a time. Like the chapter buttons, it is only there when
the backend can seek and the episode's length is known.
]]

local ButtonDialog = require("ui/widget/buttondialog")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local UIManager = require("ui/uimanager")
local _ = require("gettext")

local Chapters = require("feed.chapters")
local DateTime = require("feed.datetime")
local ScrubBar = require("ui/scrubber")
local Scrub = require("scrub")
local Transcript = require("feed.transcript")
local TranscriptView = require("ui/transcript")

local NowPlaying = {}
NowPlaying.__index = NowPlaying

local POLL_INTERVAL = 1
--- How often the position is persisted while playing. Also written on close.
local SAVE_INTERVAL = 15
local SEEK_STEP = 30
--- How much of the line being spoken the screen shows.
local CUE_BYTES = 280

function NowPlaying.new(opts)
    return setmetatable({
        player = opts.player,
        library = opts.library,
        episode = opts.episode,
        dialog = nil,
        last_text = nil,
        ticks_since_save = 0,
    }, NowPlaying)
end

function NowPlaying:_status_text()
    local player = self.player
    local lines = { self.episode.title }

    local state = player.state
    if state == "opening" or state == "buffering" then
        lines[#lines + 1] = _("Loading…")
    elseif state == "error" then
        lines[#lines + 1] = _("Error: ") .. tostring(player.status.error or "?")
    else
        local elapsed = tonumber(player.status.elapsed) or 0
        local duration = self:_duration() or 0
        local position = DateTime.format_duration(elapsed) or "0:00"
        if duration > 0 then
            lines[#lines + 1] = string.format("%s / %s",
                position, DateTime.format_duration(duration) or "?")
            lines[#lines + 1] = string.format("%d%%", math.floor(elapsed / duration * 100))
        else
            lines[#lines + 1] = position
        end
        if state == "paused" then lines[#lines + 1] = _("Paused") end
        local chapter = self:_chapter_text(elapsed)
        if chapter then lines[#lines + 1] = chapter end
        local cue = self:_cue_text(elapsed)
        if cue then lines[#lines + 1] = "\n" .. cue end
    end
    return table.concat(lines, "\n")
end

--- The episode's length in seconds, or nil. The player's own duration beats
-- the feed's: publishers get the feed value wrong often enough that trusting
-- it misreports the position.
function NowPlaying:_duration()
    return Scrub.usable_duration(self.player.status.duration)
        or Scrub.usable_duration(self.episode.duration)
end

--- The scrubber for a dialog `width` wide, or nil where it cannot work: a
-- backend that cannot seek, a stream, or a length not known yet.
function NowPlaying:_scrubber(width)
    local duration = self:_duration()
    if not duration or not self:_can_seek() then return nil end
    return ScrubBar:new{
        width = width,
        fraction = Scrub.fraction(self.player.status.elapsed, duration),
        ticks = Scrub.ticks(self.chapters, duration),
        duration = duration,
        on_tap = function(fraction) self:_scrub_to(fraction) end,
        on_hold = function() self:_ask_time() end,
    }
end

--- Seeks to where a tap at `fraction` of the bar means (see Scrub.target).
function NowPlaying:_scrub_to(fraction)
    local target = Scrub.target(fraction, self:_duration(), self.chapters)
    if target then self:_seek_to(target) end
    return target
end

--- Asks for a time to go to. The screen stops repainting while the dialog is
-- up, since its repaint would put now playing back on top of it.
function NowPlaying:_ask_time()
    local dialog
    local function done()
        UIManager:close(dialog)
        self.asking = nil
        self.last_text = nil
        self:refresh()
    end
    self.asking = true
    dialog = InputDialog:new{
        title = _("Go to"),
        input_hint = _("1:02:03, 45 (minutes) or 50%"),
        description = string.format(_("Episode length %s."),
            DateTime.format_duration(self:_duration()) or "?"),
        buttons = {{
            { text = _("Cancel"), id = "close", callback = done },
            {
                text = _("Go"),
                is_enter_default = true,
                callback = function()
                    local seconds, err = Scrub.parse_time(dialog:getInputText(), self:_duration())
                    done()
                    if seconds then
                        self:_seek_to(seconds)
                    else
                        UIManager:show(InfoMessage:new{
                            text = _("Could not go there: ") .. tostring(err), timeout = 3,
                        })
                    end
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
    self.time_dialog = dialog
    return dialog
end

--- Loads the episode's kept transcript once. Only a timed one is followed on
-- this screen; any transcript gets the Transcript button.
function NowPlaying:_load_transcript()
    if self.transcript_loaded then return end
    self.transcript_loaded = true
    self.transcript_path = self.library:transcript_path(self.episode)
    if not self.transcript_path then return end
    local parsed = Transcript.load(self.transcript_path)
    self.cues = parsed and parsed.cues
end

--- Loads the episode's chapters once: the kept file a download wrote, or for
-- a download made before chapters existed, the MP3's own ID3 frames (a few
-- small reads, see feed/id3.lua).
function NowPlaying:_load_chapters()
    if self.chapters_loaded then return end
    self.chapters_loaded = true
    local path = self.library:chapters_path(self.episode)
    if path then
        self.chapters = Chapters.load(path)
        return
    end
    local audio = self.library:download_path(self.episode)
    if audio then self.chapters = require("feed.id3").chapters_from_file(audio) end
end

--- "Chapter 3/12: Title" for the chapter playing at `elapsed`. It changes
-- only at a chapter boundary, in the repaint the position already causes.
function NowPlaying:_chapter_text(elapsed)
    local list = self.chapters
    local index = list and Chapters.at(list, elapsed)
    if not index then return nil end
    local title = list[index].title
    if title then return string.format(_("Chapter %d/%d: %s"), index, #list, title) end
    return string.format(_("Chapter %d/%d"), index, #list)
end

--- Whether the backend can jump to a chapter. ALSA cannot seek at all, and a
-- stream never can; for those the chapter buttons are not shown.
function NowPlaying:_can_seek()
    local player = self.player
    local backend = player.backend
    if not backend or not player:capabilities().seek then return false end
    if player.item and player.item.kind == "stream" then return false end
    return backend.seek_to ~= nil or backend.seek ~= nil
end

--- Seeks to `seconds` from the start: absolutely where the backend can,
-- otherwise by the difference from where it is. Rounded up to a whole second,
-- because GStreamer seeks to whole seconds and rounding a chapter's start
-- down would land in the chapter before it.
function NowPlaying:_seek_to(seconds)
    seconds = math.ceil(seconds)
    local player = self.player
    local ok, err
    if player.backend.seek_to then
        ok, err = player.backend:seek_to(seconds)
    else
        ok, err = player:seek(seconds - (tonumber(player.status.elapsed) or 0))
    end
    self:_after_seek(ok, err)
end

function NowPlaying:_chapter_buttons()
    if not self.chapters or not self:_can_seek() then return nil end
    local elapsed = tonumber(self.player.status.elapsed) or 0
    local previous = Chapters.previous_start(self.chapters, elapsed)
    local following = Chapters.next_start(self.chapters, elapsed)
    return {
        {
            text = _("« Chapter"),
            enabled = previous ~= nil,
            callback = function()
                local target = Chapters.previous_start(self.chapters, tonumber(self.player.status.elapsed) or 0)
                if target then self:_seek_to(target) end
            end,
        },
        {
            text = _("Chapter »"),
            enabled = following ~= nil,
            callback = function()
                local target = Chapters.next_start(self.chapters, tonumber(self.player.status.elapsed) or 0)
                if target then self:_seek_to(target) end
            end,
        },
    }
end

--- The line being spoken at `elapsed`, shortened to fit. The screen already
-- repaints as the position ticks, so following the transcript costs no extra
-- e-ink refreshes: the line changes in the same repaint.
function NowPlaying:_cue_text(elapsed)
    if not self.cues then return nil end
    local index = Transcript.cue_at(self.cues, elapsed)
    if not index then return nil end
    local text = self.cues[index].text
    if #text > CUE_BYTES then
        local cut = CUE_BYTES
        while cut > 1 and (text:byte(cut + 1) or 0) >= 0x80 and text:byte(cut + 1) < 0xC0 do
            cut = cut - 1
        end
        text = text:sub(1, cut) .. "…"
    end
    return text
end

--- Swaps this screen for the transcript viewer, and comes back when it closes.
function NowPlaying:_show_transcript()
    self:_save_position()
    self:close()
    local viewer = TranscriptView.open(self.transcript_path, {
        title = self.episode.title,
        close_callback = function()
            if self.player.state ~= "stopped" then self:show() end
        end,
    })
    -- Could not be read: stay on this screen rather than leave none open.
    if not viewer then self:show() end
end

function NowPlaying:_seek(seconds)
    self:_after_seek(self.player:seek(seconds))
end

function NowPlaying:_after_seek(ok, err)
    if not ok then
        UIManager:show(InfoMessage:new{ text = tostring(err or _("Could not seek.")), timeout = 3 })
        return
    end
    -- Give the backend a moment to move before repainting, otherwise the
    -- screen flashes with the pre-seek position.
    UIManager:scheduleIn(0.3, function()
        self.player:tick()
        self:refresh()
    end)
end

function NowPlaying:_buttons()
    local buttons = self:_transport_buttons()
    local chapter_row = self:_chapter_buttons()
    if chapter_row then table.insert(buttons, 2, chapter_row) end
    if self.transcript_path then
        table.insert(buttons, #buttons, {
            {
                text = _("Transcript"),
                callback = function() self:_show_transcript() end,
            },
        })
    end
    return buttons
end

function NowPlaying:_transport_buttons()
    local player = self.player
    return {
        {
            {
                text = string.format(_("− %ds"), SEEK_STEP),
                enabled = player:capabilities().seek,
                callback = function() self:_seek(-SEEK_STEP) end,
            },
            {
                text = (player.state == "paused") and _("Resume") or _("Pause"),
                enabled = player:capabilities().pause and player.state ~= "error",
                callback = function()
                    player:toggle()
                    self:refresh()
                end,
            },
            {
                text = string.format(_("+ %ds"), SEEK_STEP),
                enabled = player:capabilities().seek,
                callback = function() self:_seek(SEEK_STEP) end,
            },
        },
        {
            {
                text = _("Volume −"),
                callback = function()
                    player:set_volume(player.volume - 10)
                    self:refresh()
                end,
            },
            {
                text = _("Volume +"),
                callback = function()
                    player:set_volume(player.volume + 10)
                    self:refresh()
                end,
            },
        },
        {
            {
                text = _("Mark played"),
                callback = function()
                    self.library:set_played(self.episode, true)
                    self.library:save()
                    player:stop()
                    self:close()
                end,
            },
            {
                -- Closing keeps playing and stops the polling; stopping ends it.
                -- Both save the position first.
                text = _("Stop"),
                callback = function()
                    self:_save_position()
                    player:stop()
                    self:close()
                end,
            },
            {
                text = _("Close"),
                callback = function()
                    self:_save_position()
                    self:close()
                end,
            },
        },
    }
end

function NowPlaying:_save_position()
    local elapsed = tonumber(self.player.status.elapsed)
    -- A zero here usually means "the backend has not reported yet" rather than
    -- "the user is at the very start", and saving it would throw away a resume
    -- point the user had before opening this screen.
    if not elapsed or elapsed <= 0 then return end
    self.library:set_position(self.episode, elapsed)
    self.library:save()
end

--- The dialog: the status text, the scrubber where it can work, the buttons.
function NowPlaying:_new_dialog(text)
    local dialog = ButtonDialog:new{
        title = text,
        title_align = "center",
        buttons = self:_buttons(),
    }
    self.scrubber = self:_scrubber(dialog:getAddedWidgetAvailableWidth())
    if self.scrubber then dialog:addWidget(self.scrubber) end
    return dialog
end

function NowPlaying:show()
    self:_load_transcript()
    self:_load_chapters()
    self.dialog = self:_new_dialog(self:_status_text())
    UIManager:show(self.dialog)
    self:_schedule_poll()
    return self
end

function NowPlaying:refresh()
    if not self.dialog or self.asking then return end
    local text = self:_status_text()
    if text == self.last_text then return end
    self.last_text = text

    UIManager:close(self.dialog)
    self.dialog = self:_new_dialog(text)
    UIManager:show(self.dialog)
end

function NowPlaying:_schedule_poll()
    self._poll = function()
        if not self.dialog then return end
        local state = self.player:tick()
        self:refresh()

        self.ticks_since_save = self.ticks_since_save + POLL_INTERVAL
        if self.ticks_since_save >= SAVE_INTERVAL then
            self.ticks_since_save = 0
            self:_save_position()
        end

        if state == "error" then
            UIManager:show(InfoMessage:new{
                text = _("Playback stopped: ") .. tostring(self.player.status.error or "?"),
            })
            self:close()
            return
        end
        if state == "stopped" then
            self:close()
            return
        end
        UIManager:scheduleIn(POLL_INTERVAL, self._poll)
    end
    UIManager:scheduleIn(POLL_INTERVAL, self._poll)
end

--- Closes the widget and stops polling. Does *not* stop playback.
function NowPlaying:close()
    if self.time_dialog and self.asking then
        UIManager:close(self.time_dialog)
        self.asking = nil
    end
    if self._poll then
        UIManager:unschedule(self._poll)
        self._poll = nil
    end
    if self.dialog then
        UIManager:close(self.dialog)
        self.dialog = nil
    end
end

return NowPlaying

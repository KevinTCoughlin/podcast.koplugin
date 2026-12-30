--[[--
The podcast player.

Differs from a radio now-playing screen in the two ways that matter: an episode
has a duration and a position, so it can be seeked and must be resumed; and the
position has to be *persisted*, because the whole point of a podcast client is
that closing it does not lose your place.

Position is written to the library every 15 seconds of the episode played
rather than on every tick. A library save is a file write, and doing one per
second on a device with slow flash and a finite flash lifetime is antisocial
for no benefit. Counting media time rather than ticks means a faster speed
saves no less of the episode, and a paused one writes nothing.

Every position here is media time, as the backend reports it, at any speed:
the resume point, the scrubber, chapters, the transcript line and the ±30 s
steps. Only "left" under the position is wall time (speed.lua).

Under the position sits the scrubber (ui/scrubber.lua): tap the bar to jump
there, hold it to type a time. Like the chapter buttons, it is only there when
the backend can seek and the episode's length is known.

With anything in up next (upnext.lua), the status names the episode that
plays next, and an "Up next »" row skips to it, keeping this one's place.
When the episode ends on its own this screen closes quietly, and the owner
opens it again for the next one.

The sleep timer button sits between Volume − and +. The timer itself lives in
the long-lived owner (listening.lua, passed in as `sleep`), so it runs on with
this screen closed and the book open; without an owner there is no button.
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
local SleepTimer = require("sleeptimer")
local Speed = require("speed")
local Transcript = require("feed.transcript")
local TranscriptView = require("ui/transcript")
local Url = require("feed.url")

local NowPlaying = {}
NowPlaying.__index = NowPlaying

local POLL_INTERVAL = 1
local SEEK_STEP = 30
--- "« Chapter" within this many seconds of a chapter's start goes to the one
-- before. Wall seconds, since it is about how long ago you heard it start.
local CHAPTER_GRACE = 3
--- How much of the line being spoken the screen shows.
local CUE_BYTES = 280

function NowPlaying.new(opts)
    return setmetatable({
        player = opts.player,
        library = opts.library,
        episode = opts.episode,
        -- Called once when the screen closes, however it closes.
        on_close = opts.on_close,
        -- The sleep timer's owner (listening.lua), or nil for no timer.
        sleep = opts.sleep,
        -- Up next's owner (listening.lua), or nil for none.
        up_next = opts.up_next,
        dialog = nil,
        last_text = nil,
        -- Media seconds at the last write (see Speed.save_due). Starts at the
        -- beginning, not at the saved resume point: until the resume seek
        -- lands the player is near 0, and that must not be written over it.
        saved_elapsed = 0,
    }, NowPlaying)
end

function NowPlaying:_status_text()
    local player = self.player
    local lines = { self.episode.title }

    local state = player.state
    if state == "opening" or state == "buffering" then
        lines[#lines + 1] = _("Loading…")
    elseif state == "error" then
        lines[#lines + 1] = _("Error: ") .. Url.redact_text(tostring(player.status.error or "?"))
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
        local speed = self:_speed_text(elapsed, duration)
        if speed then lines[#lines + 1] = speed end
        if state == "paused" then lines[#lines + 1] = _("Paused") end
        local sleep = self.sleep and self.sleep:sleep_text()
        if sleep then lines[#lines + 1] = _("Sleep timer: ") .. sleep end
        local chapter = self:_chapter_text(elapsed)
        if chapter then lines[#lines + 1] = chapter end
        local next_text = self:_up_next_text()
        if next_text then lines[#lines + 1] = next_text end
        local cue = self:_cue_text(elapsed)
        if cue then lines[#lines + 1] = "\n" .. cue end
    end
    return table.concat(lines, "\n")
end

--- How many bytes of the next episode's title the status shows.
local NEXT_TITLE_BYTES = 80

--- "Up next: <title>", and how many follow it; nil with nothing up next.
function NowPlaying:_up_next_text()
    local owner = self.up_next
    local count = owner and owner:up_next_count() or 0
    if count == 0 then return nil end
    local first = owner:up_next_first()
    local title = first and first.title or "?"
    if #title > NEXT_TITLE_BYTES then
        local cut = NEXT_TITLE_BYTES
        -- Not inside a UTF-8 character.
        while cut > 1 and (title:byte(cut + 1) or 0) >= 0x80 and title:byte(cut + 1) < 0xC0 do cut = cut - 1 end
        title = title:sub(1, cut) .. "…"
    end
    if count == 1 then return _("Up next: ") .. title end
    return string.format(_("Up next: %s (+%d)"), title, count - 1)
end

--- "1.5× · 14:26 left" when playing faster or slower than 1×: the time left
-- is what it takes at this speed, in wall time. Nothing at 1×, where the
-- position line already says it.
function NowPlaying:_speed_text(elapsed, duration)
    local player = self.player
    if not player:can_change_speed() or Speed.same(player.speed, 1) then return nil end
    local label = Speed.label(player.speed)
    local left = duration > 0 and Speed.remaining(elapsed, duration, player.speed)
    if not left then return label end
    return string.format(_("%s · %s left"), label, DateTime.format_duration(math.floor(left + 0.5)) or "0:00")
end

--- Sets the speed for what is playing, and remembers it for this show.
function NowPlaying:_set_speed(rate)
    rate = Speed.normalize(rate)
    if not rate then return false end
    local ok, err = self.player:set_speed(rate)
    if not ok then
        UIManager:show(InfoMessage:new{ text = tostring(err or _("Could not change the speed.")), timeout = 3 })
        return false
    end
    if self.library:set_show_speed(self.episode.feed_url, rate) then self.library:save() end
    self.last_text = nil
    self:refresh()
    return true
end

--- The speed chooser: every step, one tap each, then the show's way back to
-- the default and a way to make this speed the default. Like the "Go to"
-- dialog, now playing does not repaint over it while it is open.
function NowPlaying:_choose_speed()
    local dialog
    local function done()
        if self.speed_dialog then UIManager:close(self.speed_dialog) end
        self.speed_dialog = nil
        self.asking = nil
        self.last_text = nil
    end
    local function pick(rate)
        return function()
            done()
            if not self:_set_speed(rate) then self:refresh() end
        end
    end
    local rows, row = {}, {}
    for _, step in ipairs(Speed.STEPS) do
        row[#row + 1] = { text = Speed.label(step), callback = pick(step) }
        if #row == 5 then
            rows[#rows + 1] = row
            row = {}
        end
    end
    if #row > 0 then rows[#rows + 1] = row end
    local library, feed_url = self.library, self.episode.feed_url
    local default = library:default_speed()
    local current = self.player.speed
    rows[#rows + 1] = {
        {
            text = string.format(_("Default (%s)"), Speed.label(default)),
            callback = function()
                done()
                if library:set_show_speed(feed_url, nil) then library:save() end
                self.player:set_speed(default)
                self:refresh()
            end,
        },
        {
            text = string.format(_("Make %s the default"), Speed.label(current)),
            enabled = not Speed.same(current, default),
            callback = function()
                done()
                library:set_default_speed(current)
                library:save()
                self:refresh()
            end,
        },
    }
    local title = library:show_speed(feed_url)
        and string.format(_("Speed: %s for this show"), Speed.label(current))
        or string.format(_("Speed: %s"), Speed.label(current))
    dialog = ButtonDialog:new{
        title = title,
        title_align = "center",
        buttons = rows,
        -- A tap outside closes it without a choice; repaint again then.
        tap_close_callback = function()
            self.speed_dialog = nil
            self.asking = nil
            self.last_text = nil
            self:refresh()
        end,
    }
    self.speed_dialog = dialog
    self.asking = true
    UIManager:show(dialog)
    return dialog
end

--- The −, current and + speed buttons, or nil where the backend cannot change
-- the speed (GStreamer, ALSA) or for a stream.
function NowPlaying:_speed_buttons()
    local player = self.player
    if not player:can_change_speed() then return nil end
    local rate = player.speed
    return {
        {
            text = _("Speed −"),
            enabled = Speed.step(rate, -1) < rate - 1e-6,
            callback = function() self:_set_speed(Speed.step(self.player.speed, -1)) end,
        },
        {
            text = Speed.label(rate),
            callback = function() self:_choose_speed() end,
        },
        {
            text = _("Speed +"),
            enabled = Speed.step(rate, 1) > rate + 1e-6,
            callback = function() self:_set_speed(Speed.step(self.player.speed, 1)) end,
        },
    }
end

--- The sleep timer chooser: the durations, then the end of the chapter
-- (with chapters) and of the episode (with a known length), then off.
-- Like the speed chooser, now playing does not repaint over it.
function NowPlaying:_choose_sleep()
    local sleep = self.sleep
    local dialog
    local function done()
        if self.sleep_dialog then UIManager:close(self.sleep_dialog) end
        self.sleep_dialog = nil
        self.asking = nil
        self.last_text = nil
    end
    local function choose(choice)
        return function()
            done()
            local ok = sleep:set_sleep(choice, { chapters = self.chapters, duration = self:_duration() })
            if not ok then
                UIManager:show(InfoMessage:new{ text = _("Could not set the sleep timer."), timeout = 3 })
            end
            self:refresh()
        end
    end
    local rows, row = {}, {}
    for _i, minutes in ipairs(SleepTimer.CHOICES) do
        row[#row + 1] = { text = string.format(_("%d min"), minutes), callback = choose(minutes) }
        if #row == 3 then
            rows[#rows + 1] = row
            row = {}
        end
    end
    if #row > 0 then rows[#rows + 1] = row end
    local ends = {}
    if self.chapters and #self.chapters > 0 then
        ends[#ends + 1] = { text = _("End of chapter"), callback = choose("chapter") }
    end
    if self:_duration() then
        ends[#ends + 1] = { text = _("End of episode"), callback = choose("episode") }
    end
    if #ends > 0 then rows[#rows + 1] = ends end
    rows[#rows + 1] = {
        {
            text = _("Turn off"),
            enabled = sleep:sleep_text() ~= nil,
            callback = function()
                done()
                sleep:cancel_sleep()
                self:refresh()
            end,
        },
        {
            text = _("Cancel"),
            callback = function()
                done()
                self:refresh()
            end,
        },
    }
    -- Said up front, because "fades out" is the half people notice missing.
    local title = _("Stop playing after…")
    if not sleep:sleep_can_fade() then
        title = title .. "\n" .. _("(This device cannot fade the volume; it will just stop.)")
    end
    dialog = ButtonDialog:new{
        title = title,
        title_align = "center",
        buttons = rows,
        tap_close_callback = function()
            self.sleep_dialog = nil
            self.asking = nil
            self.last_text = nil
            self:refresh()
        end,
    }
    self.sleep_dialog = dialog
    self.asking = true
    UIManager:show(dialog)
    return dialog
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

--- Loads the episode's chapters once: the kept file a download wrote, a
-- book's own list, or for a download made before chapters existed, the
-- MP3's own ID3 frames (a few small reads, see feed/id3.lua).
function NowPlaying:_load_chapters()
    if self.chapters_loaded then return end
    self.chapters_loaded = true
    local path = self.library:chapters_path(self.episode)
    if path then
        self.chapters = Chapters.load(path)
        return
    end
    -- An Audiobookshelf book's, which come with it (on the whole book's
    -- timeline, however many files it is).
    if type(self.episode.chapter_list) == "table" then
        self.chapters = Chapters.normalize(self.episode.chapter_list)
        if self.chapters then return end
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

--- CHAPTER_GRACE in media seconds: at 2× three seconds heard is six of the
-- episode.
function NowPlaying:_chapter_grace()
    local rate = self.player:can_change_speed() and self.player.speed or 1
    return Speed.media_seconds(CHAPTER_GRACE, rate)
end

function NowPlaying:_chapter_buttons()
    if not self.chapters or not self:_can_seek() then return nil end
    local elapsed = tonumber(self.player.status.elapsed) or 0
    local previous = Chapters.previous_start(self.chapters, elapsed, self:_chapter_grace())
    local following = Chapters.next_start(self.chapters, elapsed)
    return {
        {
            text = _("« Chapter"),
            enabled = previous ~= nil,
            callback = function()
                local target = Chapters.previous_start(self.chapters,
                    tonumber(self.player.status.elapsed) or 0, self:_chapter_grace())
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
    local rows = {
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
    if self.sleep then
        local minutes = self.sleep:sleep_minutes()
        table.insert(rows[2], 2, {
            text = minutes and string.format(_("Sleep: %d min"), minutes) or _("Sleep timer"),
            callback = function() self:_choose_sleep() end,
        })
    end
    local speed_row = self:_speed_buttons()
    if speed_row then table.insert(rows, 3, speed_row) end
    if self.up_next and self.up_next:up_next_count() > 0 then
        table.insert(rows, #rows, {
            {
                text = _("Up next »"),
                -- The owner keeps this one's place and opens the screen
                -- again for the next.
                callback = function() self.up_next:skip_to_next() end,
            },
        })
    end
    return rows
end

function NowPlaying:_save_position()
    local elapsed = tonumber(self.player.status.elapsed)
    -- A zero here usually means "the backend has not reported yet" rather than
    -- "the user is at the very start", and saving it would throw away a resume
    -- point the user had before opening this screen.
    if not elapsed or elapsed <= 0 then return end
    self.library:set_position(self.episode, elapsed)
    self.library:save()
    self.saved_elapsed = elapsed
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
        if not self.dialog then return end
        self:refresh()

        -- Do not write a resume position back after playback has ended:
        -- Listening:_on_state marks a finished episode played and clears its
        -- position, and a stopped/failed poll must not overwrite it.
        if state ~= "stopped" and state ~= "error"
            and Speed.save_due(self.saved_elapsed, self.player.status.elapsed) then
            self:_save_position()
        end

        -- mpv reports the end of a file as an error with no message: that is
        -- the episode ending, not something to tell the user about.
        local message = self.player.status.error
        if state == "error" and message ~= nil and message ~= "" then
            UIManager:show(InfoMessage:new{
                -- The GStreamer backend's reason is the tail of its log,
                -- which can quote the address it was fetching.
                text = _("Playback stopped: ") .. Url.redact_text(tostring(message)),
            })
            self:close()
            return
        end
        if state == "error" then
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
    if self.speed_dialog then
        UIManager:close(self.speed_dialog)
        self.speed_dialog = nil
        self.asking = nil
    end
    if self.sleep_dialog then
        UIManager:close(self.sleep_dialog)
        self.sleep_dialog = nil
        self.asking = nil
    end
    if self._poll then
        UIManager:unschedule(self._poll)
        self._poll = nil
    end
    if self.dialog then
        UIManager:close(self.dialog)
        self.dialog = nil
        if self.on_close then self.on_close(self) end
    end
end

return NowPlaying

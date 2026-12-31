--[[--
Plays a book of several files as one, on any koaudio backend.

A backend plays one URL. An audiobook may be dozens of files with one
timeline (timeline.lua). Rather than teach every backend about playlists --
koaudio is shared with the radio plugin, and its device backends are written
elsewhere -- this wraps the backend the Player was built with, and is itself
a backend:

  * An item with `tracks` (two or more { url, duration }) plays the track
    holding `item.start`, from the right offset, and moves on to the next
    track when one ends.
  * `poll()` reports the global position and the book's length, so the
    Player, now playing, the scrubber, chapters, the sleep timer, the resume
    point and progress sync all see one timeline and need no change.
  * `seek_to` and `seek` take global positions: within the track playing
    they seek it; elsewhere they open the track that holds the target.
  * Anything else -- every podcast episode, every radio stream -- goes
    straight through, untouched.

A track "ends" when the backend reports it finished: `stopped`, or (mpv,
which says `error` with no message at the end of a file) an error with no
message. That only moves on when the last position seen was within
END_TOLERANCE of the track's end; earlier, the track was cut short (a
dropped stream), which is reported as an error rather than skipped past, so
the place is kept.

The backend only says a track ended when it is asked, and the host asks on
its own timer (every few seconds with now playing closed). `next_wake()`
says how soon the track playing can end, so the host can ask then rather
than leave a gap of up to a tick between files.

Seeking before a backend has opened a file is lost (mpv drops it), so a
seek into a newly opened track waits until it reports `playing`. Until the
backend has got there, `elapsed` says the target, not the start of the
track, so nothing saves the start of a file as the place in the book.

An item may carry `headers_for(url)`, which returns the request headers for
one track (or nil and an error): an Audiobookshelf token can expire during
a long book, so each track asks for fresh ones as it opens. Plain
`item.headers` are used as they are otherwise.
]]

local Timeline = require("timeline")

local MultiTrack = {}
MultiTrack.__index = MultiTrack

-- What only some backends can do: a wrapper has each of these only when its
-- backend does, since callers test for the method.
local Optional = {}

--- How close to a track's end, in media seconds, its last reported position
-- must be for the end to count as the end. Status arrives every second or
-- so, and the player may only look every few seconds at 2x.
MultiTrack.END_TOLERANCE = 45
--- How many polls a seek may take to show up before the backend's own
-- position is believed again.
MultiTrack.SETTLE_POLLS = 5
--- How far, in media seconds, a track may run past the length the server
-- gave before `next_wake` stops asking for quick polls: past that the length
-- was wrong, and the host's usual timer finds the end.
MultiTrack.END_LATE = 10

--- Wraps `inner`, a koaudio backend. Returns the wrapper.
function MultiTrack.wrap(inner)
    local self = setmetatable({
        inner = inner,
        name = inner.name,
        capabilities = inner.capabilities or (getmetatable(inner) or {}).capabilities or {},
        volume = inner.volume,
        speed = inner.speed,
        book = nil,
    }, MultiTrack)
    for name, method in pairs(Optional) do
        if inner[name] then self[name] = method end
    end
    return self
end

--- Puts a wrapper around `player`'s backend (once). Returns the player.
function MultiTrack.install(player)
    if player and player.backend and getmetatable(player.backend) ~= MultiTrack then
        player.backend = MultiTrack.wrap(player.backend)
    end
    return player
end

--- The book playing: { tracks, index, total, ... }, or nil.
function MultiTrack:current() return self.book end

function MultiTrack:_open(index, offset)
    local book = self.book
    local track = book.tracks[index]
    -- The file's length goes with it: GStreamer seeks a file by its
    -- bytes per second.
    local item = { url = track.url, title = book.item.title, kind = book.item.kind or "file",
        duration = track.duration }
    if type(book.item.headers_for) == "function" then
        local headers, err = book.item.headers_for(track.url)
        if err then return false, err end
        item.headers = headers
    elseif type(book.item.headers) == "table" then
        item.headers = book.item.headers
    end
    local prev_index, prev_last, prev_target = book.index, book.last, book.target
    local prev_pending, prev_settle, prev_playing = book.pending, book.settle, book.playing
    book.index = index
    book.last = offset
    book.target = track.start + offset
    -- Within a second of the start, the start will do.
    book.pending = offset >= 1 and offset or nil
    book.settle = nil
    book.playing = false
    local ok, err = self.inner:play(item, { volume = self.volume, speed = self.speed })
    if not ok then
        book.index, book.last, book.target = prev_index, prev_last, prev_target
        book.pending, book.settle, book.playing = prev_pending, prev_settle, prev_playing
        return false, err
    end
    return true
end

function MultiTrack:play(item, opts)
    opts = opts or {}
    if opts.volume then self.volume = opts.volume end
    if opts.speed then self.speed = opts.speed end
    local tracks = type(item) == "table" and Timeline.normalize(item.tracks)
    if not tracks or #tracks < 2 then
        self.book = nil
        return self.inner:play(item, opts)
    end
    self.book = { item = item, tracks = tracks, total = Timeline.total(tracks) }
    local index, offset = Timeline.locate(tracks, item.start)
    -- Starting on the very end of the book would end at once.
    if index == #tracks and offset >= tracks[index].duration then offset = 0 end
    local ok, err = self:_open(index, offset)
    if not ok then self.book = nil end
    return ok, err
end

function MultiTrack:stop()
    self.book = nil
    return self.inner:stop()
end

function MultiTrack:pause() return self.inner:pause() end
function MultiTrack:resume() return self.inner:resume() end

function Optional:set_volume(level)
    self.volume = level
    return self.inner:set_volume(level)
end

function Optional:set_speed(rate)
    self.speed = rate
    return self.inner:set_speed(rate)
end

--- The global position now: the target while a seek is on its way, else
-- where the track playing is.
function MultiTrack:_position()
    local book = self.book
    if book.pending or book.settle then return book.target end
    return Timeline.position(book.tracks, book.index, book.last)
end

--- Goes to the global position `seconds`. Within a book, the backend's
-- relative seek is enough (see `seek`).
function Optional:seek_to(seconds)
    local book = self.book
    if not book then return self.inner:seek_to(seconds) end
    local index, offset = Timeline.locate(book.tracks, seconds)
    if index == book.index and not book.pending then
        local from = book.last or 0
        book.target = Timeline.position(book.tracks, index, offset)
        book.settle = MultiTrack.SETTLE_POLLS
        book.last = offset
        if self.inner.seek_to then return self.inner:seek_to(offset) end
        return self.inner:seek(offset - from)
    end
    return self:_open(index, offset)
end

--- Moves by `seconds` (negative: back), across tracks as needed.
function Optional:seek(seconds)
    local book = self.book
    if not book then return self.inner:seek(seconds) end
    local target = self:_position() + (tonumber(seconds) or 0)
    if target < 0 then target = 0 elseif target > book.total then target = book.total end
    return Optional.seek_to(self, target)
end

local function copy(status)
    local out = {}
    for key, value in pairs(status) do out[key] = value end
    return out
end

--- Wall seconds until the track playing can end, at the earliest, when a
-- book is playing (or buffering) and another track follows it; else nil.
-- 0 means any moment now. The backend's position is whole seconds, written
-- about once a second, so the end can come up to a media second plus a wall
-- second sooner than the position says.
function MultiTrack:next_wake()
    local book = self.book
    if not book or not book.playing or book.pending or book.settle or book.index >= #book.tracks then
        return nil
    end
    local left = book.tracks[book.index].duration - (book.last or 0)
    if left < -MultiTrack.END_LATE then return nil end
    local speed = tonumber(self.speed) or 1
    if speed <= 0 then speed = 1 end
    return math.max(0, (left - 1) / speed - 1)
end

function MultiTrack:poll()
    local book = self.book
    if not book then return self.inner:poll() end
    local status = self.inner:poll()
    -- Buffering counts: a stall near the end of a file still ends it.
    book.playing = status ~= nil and (status.state == "playing" or status.state == "buffering")
    if not status then
        -- Between a track's start and its first report.
        if self.inner.is_running and not self.inner:is_running() then return nil end
        return { state = "buffering", elapsed = self:_position(), duration = book.total }
    end
    local track = book.tracks[book.index]
    local out = copy(status)
    out.duration = book.total
    local state = status.state
    if state == "stopped" or state == "error" then
        local message = status.error
        local finished = state == "stopped" or message == nil or message == ""
        local near_end = (book.last or 0) >= track.duration - MultiTrack.END_TOLERANCE
        if finished and near_end and not book.pending then
            if book.index < #book.tracks then
                local ok, err = self:_open(book.index + 1, 0)
                if ok then
                    return { state = "buffering", elapsed = self:_position(), duration = book.total }
                end
                out.state, out.error = "error", tostring(err or "could not open the next file")
                out.elapsed = self:_position()
            else
                out.elapsed = book.total
                book.last = track.duration
            end
        else
            if finished then
                out.state, out.error = "error", "the audio ended early"
            end
            out.elapsed = self:_position()
        end
        return out
    end
    local elapsed = tonumber(status.elapsed)
    if book.pending and state == "playing" then
        local offset = book.pending
        book.pending = nil
        book.settle = MultiTrack.SETTLE_POLLS
        book.last = offset
        if self.inner.seek_to then self.inner:seek_to(offset) else self.inner:seek(offset - (elapsed or 0)) end
    elseif book.settle and elapsed then
        -- Believed once the backend reports somewhere near the target.
        local wanted = book.target - track.start
        book.settle = book.settle - 1
        if math.abs(elapsed - wanted) <= 5 or book.settle <= 0 then
            book.settle = nil
            book.last = elapsed
        end
    elseif elapsed and not book.pending then
        book.last = elapsed
    end
    out.elapsed = self:_position()
    return out
end

function MultiTrack:is_running()
    if self.inner.is_running then return self.inner:is_running() end
    return true
end

return MultiTrack

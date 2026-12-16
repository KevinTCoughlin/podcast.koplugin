--[[--
Starting an episode: what to open (the download, or the stream), at what
speed, and where.

The episode list (ui/episodes.lua) starts an episode when it is tapped, and
the long-lived owner (listening.lua) starts the next one in up next when an
episode ends, with no list open. Both come here, so an episode played either
way opens the same file, at the show's speed, from the same place.

Streaming is the fallback, not the default: downloading once and playing with
the radio off is the whole reason to use a podcast client on an e-reader
rather than a phone. A book of several files that is downloaded plays as one
(multitrack.lua); an Audiobookshelf stream gets its sign-in from `source`
(abs/source.lua).
]]

local Fetch = require("net.fetch")
local Url = require("feed.url")

local Playback = {}

--- Seconds between looks at whether the backend has opened the file, and how
-- many looks before giving up on the resume seek.
Playback.SEEK_WAIT = 1
Playback.SEEK_ATTEMPTS = 15

--- Whether `episode` is on the device: its file, or every file of a book.
-- Returns downloaded, and for a book the list of its files.
function Playback.downloaded(library, episode)
    local state = library:episode(episode)
    if type(episode.tracks) == "table" then
        local files = library:track_files(episode)
        return files ~= nil and #files == #episode.tracks, files
    end
    return state.path ~= nil and Fetch.file_size(state.path) > 0, nil
end

--- Whether `episode` could start now: downloaded, or `online` to stream it.
-- Reads the library without adding state for an episode it has none for.
function Playback.can_play(library, episode, online)
    return online == true or library:is_downloaded(episode)
end

--- Starts `episode` on `opts.player`. Takes `library`, `player`, `episode`,
-- `resume` (from the saved place, else the start), `source` (for an
-- Audiobookshelf stream), `online` and `schedule(seconds, fn)` (for the
-- resume seek, which has to wait for the backend to open the file).
--
-- Returns true, or nil, why ("backend": no audio backend; "offline": not
-- downloaded and no network; "play": it would not start) and the detail.
function Playback.start(opts)
    local library, player, episode = opts.library, opts.player, opts.episode
    if not player:is_usable() then
        return nil, "backend", tostring(player:unavailable_reason())
    end

    local downloaded, files = Playback.downloaded(library, episode)
    local state = library:episode(episode)
    if not downloaded and not opts.online then
        return nil, "offline"
    end
    local source = downloaded and state.path or episode.url
    local item = { url = source, title = episode.title, kind = "file" }
    if downloaded and files then
        -- Played as one (multitrack.lua).
        item.tracks = {}
        for index, path in ipairs(files) do
            item.tracks[index] = { url = path, duration = episode.tracks[index].duration }
        end
    end
    if not downloaded and opts.source then
        -- The sign-in an Audiobookshelf stream needs, as request headers.
        local ok, why = opts.source:stream_item(episode, item, player)
        if not ok then return nil, "play", tostring(why) end
    end

    -- The show's own speed, else the default; started at it, so the first
    -- second is not at 1x. Where the backend has no speed this is a no-op.
    if player:capabilities().speed then
        player:set_speed(library:speed_for(episode.feed_url))
    end

    local start_at = opts.resume and library:position(episode) or 0
    -- A book of several files opens at the right file and place itself.
    if item.tracks then item.start = start_at end

    local ok, err = player:play(item)
    if not ok then return nil, "play", tostring(err) end

    if start_at > 5 and not item.tracks and player.backend.seek_to and opts.schedule then
        -- Seeking before the backend has opened the file is dropped, so wait
        -- for it to report that it is actually playing. Only while the same
        -- item is open: by then it may have ended or been replaced.
        local attempts = 0
        local function seek_when_ready()
            if player.item ~= item then return end
            attempts = attempts + 1
            if player:tick() == "playing" then
                player.backend:seek_to(start_at)
            elseif attempts < Playback.SEEK_ATTEMPTS then
                opts.schedule(Playback.SEEK_WAIT, seek_when_ready)
            end
        end
        opts.schedule(Playback.SEEK_WAIT, seek_when_ready)
    end
    return true
end

--- What to tell the user when Playback.start returns nil, `why`, `detail`;
-- `gettext` translates.
function Playback.message(why, detail, gettext)
    local _ = gettext or function(text) return text end
    -- A backend's reason can quote the address it could not open.
    detail = Url.redact_text(tostring(detail))
    if why == "backend" then return _("No audio backend on this device.\n\n") .. tostring(detail) end
    if why == "offline" then return _("Not downloaded, and no connection to stream it.") end
    return _("Could not play this episode.\n\n") .. tostring(detail)
end

return Playback

--[[--
Shows an episode's transcript in KOReader's TextViewer, fetching it first when
the feed offers one that is not on the device yet.

A text viewer rather than a page that scrolls itself along with playback: every
scroll on e-ink is a full refresh, and following the audio a line at a time
would flash the screen constantly. The now-playing screen shows the line being
spoken instead (see ui/nowplaying.lua), and the viewer's own Find takes you to
a time: each paragraph starts with one, like "[12:34]".
]]

local InfoMessage = require("ui/widget/infomessage")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local _ = require("gettext")

local Transcript = require("feed.transcript")

local TranscriptView = {}

--- An error can quote the address that failed: shown without its token.
local function show_error(message)
    UIManager:show(InfoMessage:new{ text = require("feed.url").redact_text(tostring(message)), timeout = 5 })
end

--- Opens the transcript file at `path`. `opts.title` names the viewer and
-- `opts.close_callback` runs when it closes. Returns the viewer, or nil.
function TranscriptView.open(path, opts)
    opts = opts or {}
    local parsed, err = Transcript.load(path)
    if not parsed then
        show_error(_("Could not read the transcript.\n\n") .. tostring(err))
        return nil
    end
    local TextViewer = require("ui/widget/textviewer")
    local viewer = TextViewer:new{
        title = opts.title or _("Transcript"),
        text = Transcript.display_text(parsed),
        text_type = "general",
        add_default_buttons = true,
        close_callback = opts.close_callback,
    }
    UIManager:show(viewer)
    return viewer
end

--- Shows `episode`'s transcript, downloading it first if need be.
-- `opts`: library, user_agent, fetch_kind, title, close_callback.
function TranscriptView.show(episode, opts)
    local library = opts.library
    local path = library:transcript_path(episode)
    if path then return TranscriptView.open(path, opts) end

    local transcript = episode.transcript
    if not transcript then
        show_error(_("This episode has no transcript."))
        return nil
    end
    local stem = library:transcript_stem(episode)
    local download_dir = library.download_dir
    local fetch_kind = opts.fetch_kind
    local user_agent = opts.user_agent

    NetworkMgr:runWhenOnline(function()
        Trapper:wrap(function()
            local completed, result = Trapper:dismissableRunInSubprocess(function()
                local lfs = require("libs/libkoreader-lfs")
                if lfs.attributes(download_dir, "mode") ~= "directory" then
                    lfs.mkdir(download_dir)
                end
                local ChildFetch = require("net.fetch")
                local ChildTranscript = require("feed.transcript")
                local fetched, err = ChildTranscript.fetch(
                    ChildFetch.new(fetch_kind, { user_agent = user_agent }), transcript, stem)
                return { path = fetched, error = err and tostring(err) or nil }
            end, _("Downloading the transcript…\n\nTap to cancel."))

            if not completed then return end
            if not result or not result.path then
                show_error(_("Could not download the transcript.\n\n") ..
                    tostring(result and result.error or "unknown error"))
                return
            end
            library:mark_transcript(episode, result.path)
            library:save()
            TranscriptView.open(result.path, opts)
        end)
    end)
end

return TranscriptView

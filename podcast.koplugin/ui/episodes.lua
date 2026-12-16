--[[--
The episode list, and the actions on an episode.

Two things shape this file, both of them device constraints rather than taste.

**Feeds are fetched and parsed in a subprocess.** `Trapper:dismissableRunInSubprocess`
forks, so a multi-megabyte parse cannot block the reader and the user can
dismiss it. It also caps the episode count: a 2983-episode feed serialized back
across the process boundary would be slow for no purpose, since nobody scrolls
that far.

**Downloads go through the download queue.** "Download" puts the episode
first in the queue (`Queue.download_now`) and, when the network is up, starts
the queue's background run, so nothing modal covers the list: the row shows
the download growing, a failure is retried on the next connection, and
"Cancel download" kills the subprocess and keeps the partial file that
`net/fetch.lua` resumes from. Offline, the button says "Download on next
connect" and does exactly that.

The same list shows an Audiobookshelf show (ui/abs.lua). Its `source`
(abs/source.lua) adds the sign-in to a stream and swaps in the download URL
for the queue; for an RSS show there is no source and nothing changes.
]]

local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local NetworkMgr = require("ui/network/manager")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local Screen = require("device").screen
local logger = require("logger")
local _ = require("gettext")

local DateTime = require("feed.datetime")
local FeedCache = require("net.feedcache")
local Fetch = require("net.fetch")
local NowPlaying = require("ui/nowplaying")
local Parser = require("feed.parser")
local Queue = require("queue")
local TranscriptView = require("ui/transcript")

local Episodes = {}
Episodes.__index = Episodes

--- How many episodes to pull into the list. Enough to scroll for a while,
-- small enough that the parse and the hand-back stay cheap.
local EPISODE_LIMIT = 100

function Episodes.new(opts)
    return setmetatable({
        library = opts.library,
        subscription = opts.subscription,
        get_player = opts.get_player,
        on_play = opts.on_play,
        -- Hands the playing episode to the long-lived owner (listening.lua),
        -- which opens now playing. Without it, now playing opens here.
        started = opts.started,
        start_queue = opts.start_queue,
        fetch = Fetch.new(nil, { user_agent = opts.user_agent }),
        cache_dir = opts.cache_dir,
        -- The list of new episodes rather than one show's feed.
        inbox = opts.inbox,
        -- Rows above the episodes: { text, action }.
        extra_items = opts.extra_items,
        -- Where the episodes come from when it is not a feed (abs/source.lua).
        source = opts.source,
        -- function(episode, go): runs before Play and calls go() to play
        -- (ui/abs.lua reads the server's place there).
        before_play = opts.before_play,
    }, Episodes)
end

local function show_error(message)
    UIManager:show(InfoMessage:new{ text = tostring(message), timeout = 5 })
end

function Episodes:_close_menu()
    self:_stop_watching()
    if self.menu then
        UIManager:close(self.menu)
        self.menu = nil
    end
end

--- The subtitle for a row. Everything here is what someone needs to decide
-- whether to tap: when, how long, whether it is already on the device, and how
-- far in they got.
function Episodes:_describe(episode)
    local parts = {}
    if episode.published then
        parts[#parts + 1] = os.date("!%Y-%m-%d", episode.published)
    end
    local duration = DateTime.format_duration(episode.duration)
    if duration then parts[#parts + 1] = duration end

    if self.library:is_played(episode) then
        parts[#parts + 1] = _("played")
    else
        local position = self.library:position(episode)
        if position > 0 then
            parts[#parts + 1] = _("at ") .. (DateTime.format_duration(position) or "0:00")
        end
    end
    local progress = Queue.progress()
    if self.library:is_downloaded(episode) then
        parts[#parts + 1] = _("downloaded")
    elseif Queue.is_downloading(episode) then
        -- The advertised size is only a guide: past it, show bytes alone.
        local total = progress.total
        if total and total > 0 and progress.bytes <= total then
            parts[#parts + 1] = string.format(_("downloading, %d%% of %.1f MB"),
                math.floor(progress.bytes / total * 100), total / 1048576)
        else
            parts[#parts + 1] = string.format(_("downloading, %.1f MB"), progress.bytes / 1048576)
        end
    elseif Queue.contains(self.library, episode) then
        local _index, entry = Queue.find(self.library, episode)
        if entry.failed then
            parts[#parts + 1] = _("download failed")
        elseif entry.attempts > 0 then
            parts[#parts + 1] = _("queued, retrying")
        else
            parts[#parts + 1] = _("queued")
        end
    elseif episode.size then
        parts[#parts + 1] = string.format("%.0f MB", episode.size / 1048576)
    end
    return table.concat(parts, "  \194\183  ")
end

--- Fetches and parses the feed in a subprocess. Returns the feed or nil.
-- The fetch goes through the feed cache: a fresh copy costs no request, a
-- stale one a conditional request (see net/feedcache.lua).
function Episodes:_load_feed()
    local url = self.subscription.url
    local fetch_kind = self.fetch.kind
    local user_agent = self.fetch.user_agent
    local cache_dir = self.cache_dir
    local keep = self.library:feed_urls()

    local completed, result = Trapper:dismissableRunInSubprocess(function()
        -- Runs in the forked child: no UIManager, no settings, no widgets.
        -- The cache is plain files, so writing it from here is safe.
        local ChildFeedCache = require("net.feedcache")
        local ChildFetch = require("net.fetch")
        local ChildParser = require("feed.parser")
        local cache = ChildFeedCache.new{ dir = cache_dir }
        local body, err, _code, info = cache:get(
            ChildFetch.new(fetch_kind, { user_agent = user_agent }), url, { timeout = 45 })
        if info and info.moved_to then keep[#keep + 1] = info.moved_to end
        cache:prune(keep)
        if not body then return { error = tostring(err) } end
        local feed_url = info and info.moved_to or url
        local feed, parse_err = ChildParser.parse(body, {
            max_episodes = EPISODE_LIMIT,
            base_url = info and info.url or url,
            feed_url = feed_url,
        })
        if not feed then return { error = tostring(parse_err) } end
        feed.moved_to = info and info.moved_to
        return feed
    end, _("Loading episodes…\n\nTap to cancel."))

    if not completed then return nil end
    if not result then
        show_error(_("Could not load this feed."))
        return nil
    end
    if result.error then
        show_error(_("Could not load this feed.\n\n") .. result.error)
        return nil
    end
    return result
end

function Episodes:show()
    local function load_and_show()
        Trapper:wrap(function()
            local feed = self:_load_feed()
            if not feed then return end

            if feed.moved_to then
                -- Permanently moved: follow it, episode state and all.
                self.subscription = self.library:rename_feed(self.subscription.url, feed.moved_to)
                    or self.subscription
            end
            self.library:record_refresh(self.subscription.url, feed, false)
            self.library:save()
            self:_show_list(feed)
        end)
    end
    -- A fresh cached copy needs no network, so do not wake the Wi-Fi for it.
    if FeedCache.new{ dir = self.cache_dir }:is_fresh(self.subscription.url) then
        load_and_show()
    else
        NetworkMgr:runWhenOnline(load_and_show)
    end
end

--- The menu rows: any extra rows, then one per episode. Returns the rows and
-- the index of the episode `focus_guid`, if given.
function Episodes:_items(feed, focus_guid)
    local items, focus_index = {}, nil
    for _index, extra in ipairs(self.extra_items or {}) do
        items[#items + 1] = { text = extra.text, action = extra.action }
    end
    for _index, episode in ipairs(feed.episodes) do
        items[#items + 1] = {
            text = episode.title,
            help_text = self:_describe(episode),
            episode = episode,
        }
        if focus_guid and episode.guid == focus_guid then focus_index = #items end
    end
    return items, focus_index
end

function Episodes:_show_list(feed)
    if #feed.episodes == 0 then
        show_error(_("This feed has no playable episodes."))
        return
    end

    self:_close_menu()
    self.menu = Menu:new{
        title = feed.channel.title or self.subscription.title,
        item_table = (self:_items(feed)),
        is_borderless = true,
        is_popout = false,
        width = Screen:getWidth(),
        height = Screen:getHeight(),
        onMenuSelect = function(_menu, item)
            if item.action then
                item.action()
            else
                self:_show_actions(item.episode, feed)
            end
            return true
        end,
        close_callback = function() self:_stop_watching() self.menu = nil end,
    }
    UIManager:show(self.menu)
    -- Opened while the queue is downloading: follow it.
    if Queue.is_running() then self:_watch(feed) end
end

--- Rebuilds the list in place so a download or a position change is visible
-- without re-fetching the feed.
--
-- `focus_guid` is the episode that was just acted on; switchItemTable's third
-- argument focuses an item *index*, which is what keeps the user on the page
-- they were looking at instead of throwing them back to the top of a
-- hundred-item list.
function Episodes:_refresh_list(feed, focus_guid)
    if not self.menu then return end
    local items, focus_index = self:_items(feed, focus_guid)
    self.menu:switchItemTable(nil, items, focus_index)
end

--- Downloads `episode` through the download queue. With the network up it
-- goes first in line and the run starts now; offline it joins the end of the
-- queue, in the order chosen, for the next connection. Nothing modal: the
-- list follows the download as it grows (`_watch`).
function Episodes:_download(episode, feed)
    local online = NetworkMgr:isConnected() and self.start_queue ~= nil
    -- An Audiobookshelf episode queues with its download URL.
    local queued = self.source and self.source.queue_episode(episode) or episode
    local ok, why
    if online then
        ok, why = Queue.download_now(self.library, queued)
    elseif Queue.contains(self.library, episode) then
        ok = true
    else
        ok, why = Queue.add(self.library, queued)
    end
    if not ok then
        show_error(({
            full = _("The download queue is full."),
            downloaded = _("This episode is already downloaded."),
        })[why] or _("This episode cannot be downloaded."))
        return
    end
    self.library:save()
    if online then
        local was_running = Queue.is_running()
        self.start_queue()
        if was_running and not Queue.is_downloading(episode) then
            UIManager:show(InfoMessage:new{
                text = _("Downloading next, after the episode downloading now."),
                timeout = 2,
            })
        end
    else
        UIManager:show(InfoMessage:new{
            text = _("Queued. It downloads as soon as the Wi-Fi is on."),
            timeout = 2,
        })
    end
    if feed then
        self:_refresh_list(feed, episode.guid)
        if Queue.is_running() then self:_watch(feed) end
    end
end

--- Takes `episode` out of the download queue, stopping its download if it is
-- the one running. The partial file stays, and a later download resumes it.
function Episodes:_cancel_download(episode, feed)
    local index = Queue.find(self.library, episode)
    if index then
        Queue.cancel(self.library, index)
        self.library:save()
    end
    if feed then self:_refresh_list(feed, episode.guid) end
end

--- Seconds between repaints of the list while the queue downloads.
Episodes.WATCH_INTERVAL = 5

--- What the rows say, as one string: a repaint is only worth it, on e-ink,
-- when this changes.
local function fingerprint(items)
    local parts = {}
    for index, item in ipairs(items) do parts[index] = (item.text or "") .. "\0" .. (item.help_text or "") end
    return table.concat(parts, "\1")
end

--- Repaints the list every WATCH_INTERVAL seconds while the queue runs, when
-- what it shows has changed, and once more when the run ends. Stops when the
-- list closes.
function Episodes:_watch(feed)
    self:_stop_watching()
    self._watch_tick = function()
        if not self.menu then return end
        local items = self:_items(feed)
        local current = fingerprint(items)
        if current ~= self._watch_fingerprint then
            self._watch_fingerprint = current
            self.menu:switchItemTable(nil, items, -1)
        end
        if Queue.is_running() then
            UIManager:scheduleIn(Episodes.WATCH_INTERVAL, self._watch_tick)
        else
            self._watch_tick = nil
        end
    end
    self._watch_fingerprint = self.menu and fingerprint(self:_items(feed)) or nil
    UIManager:scheduleIn(Episodes.WATCH_INTERVAL, self._watch_tick)
end

function Episodes:_stop_watching()
    if self._watch_tick then
        UIManager:unschedule(self._watch_tick)
        self._watch_tick = nil
    end
end

function Episodes:_play(episode, resume, checked)
    if self.before_play and not checked then
        return self.before_play(episode, function() self:_play(episode, resume, true) end)
    end
    local player = self.get_player()
    if not player:is_usable() then
        UIManager:show(InfoMessage:new{
            text = _("No audio backend on this device.\n\n") .. player:unavailable_reason(),
        })
        return
    end

    local state = self.library:episode(episode)
    local downloaded = state.path and Fetch.file_size(state.path) > 0
    -- A book of several files is downloaded when every file is.
    local files = type(episode.tracks) == "table" and self.library:track_files(episode)
    if type(episode.tracks) == "table" then
        downloaded = files and #files == #episode.tracks or false
    end

    -- Streaming is the fallback, not the default: downloading once and playing
    -- with the radio off is the whole reason to use a podcast client on an
    -- e-reader rather than a phone.
    local source = downloaded and state.path or episode.url
    if not downloaded then
        if not NetworkMgr:isConnected() then
            show_error(_("Not downloaded, and no connection to stream it."))
            return
        end
    end
    local item = { url = source, title = episode.title, kind = "file" }
    if downloaded and files then
        -- Played as one (multitrack.lua).
        item.tracks = {}
        for index, path in ipairs(files) do
            item.tracks[index] = { url = path, duration = episode.tracks[index].duration }
        end
    end
    if not downloaded and self.source then
        -- The sign-in an Audiobookshelf stream needs, as request headers.
        local ok, why = self.source:stream_item(episode, item, player)
        if not ok then
            show_error(_("Could not play this episode.\n\n") .. tostring(why))
            return
        end
    end

    -- The show's own speed, else the default; started at it, so the first
    -- second is not at 1x. Where the backend has no speed this is a no-op.
    if player:capabilities().speed then
        player:set_speed(self.library:speed_for(episode.feed_url))
    end

    local start_at = resume and self.library:position(episode) or 0
    -- A book of several files opens at the right file and place itself.
    if item.tracks then item.start = start_at end

    local ok, err = player:play(item)
    if not ok then
        show_error(_("Could not play this episode.\n\n") .. tostring(err))
        return
    end

    if start_at > 5 and not item.tracks and player.backend.seek_to then
        -- Seeking before the backend has opened the file is dropped, so wait
        -- for it to report that it is actually playing.
        local attempts = 0
        local function seek_when_ready()
            attempts = attempts + 1
            if player:tick() == "playing" then
                player.backend:seek_to(start_at)
            elseif attempts < 15 then
                UIManager:scheduleIn(1, seek_when_ready)
            else
                logger.dbg("Podcasts: gave up waiting to seek to", start_at)
            end
        end
        UIManager:scheduleIn(1, seek_when_ready)
    end

    if self.on_play then self.on_play(episode) end

    if self.started then
        self.started(episode)
        return
    end
    NowPlaying.new{
        player = player,
        library = self.library,
        episode = episode,
    }:show()
end

function Episodes:_show_transcript(episode)
    TranscriptView.show(episode, {
        library = self.library,
        fetch_kind = self.fetch.kind,
        user_agent = self.fetch.user_agent,
        title = episode.title,
    })
end

--- The download row of an episode's actions, which says what it will do:
--
--   downloaded                   Delete download
--   downloading now              Cancel download (the partial file stays)
--   queued, network up           Download now (first in line, starts now)
--   queued, offline              Remove from download queue
--   neither, network up          Download (starts now)
--   neither, offline             Download on next connect
function Episodes:_download_row(episode, feed, downloaded, close)
    local online = NetworkMgr:isConnected()
    local queued = Queue.contains(self.library, episode)
    local text, action
    if downloaded then
        text = _("Delete download")
        action = function()
            UIManager:show(ConfirmBox:new{
                text = _("Delete the downloaded audio for this episode?"),
                ok_text = _("Delete"),
                ok_callback = function()
                    self.library:forget_download(episode)
                    self.library:save()
                    self:_refresh_list(feed, episode.guid)
                end,
            })
        end
    elseif Queue.is_downloading(episode) then
        text = _("Cancel download")
        action = function() self:_cancel_download(episode, feed) end
    elseif queued and not online then
        text = _("Remove from download queue")
        action = function() self:_cancel_download(episode, feed) end
    else
        text = online and (queued and _("Download now") or _("Download")) or _("Download on next connect")
        action = function() self:_download(episode, feed) end
    end
    return {
        {
            text = text,
            callback = function()
                close()
                action()
            end,
        },
    }
end

function Episodes:_show_actions(episode, feed)
    local downloaded = self.library:is_downloaded(episode)
    local position = self.library:position(episode)
    local played = self.library:is_played(episode)

    local dialog
    local function close() UIManager:close(dialog) end

    local buttons = {
        {
            {
                text = (position > 0)
                    and (_("Resume at ") .. (DateTime.format_duration(position) or "0:00"))
                    or _("Play"),
                callback = function()
                    close()
                    -- From the place, read at play time: before_play may
                    -- have brought a newer one from elsewhere.
                    self:_play(episode, true)
                end,
            },
        },
        self:_download_row(episode, feed, downloaded, close),
        {
            {
                text = played and _("Mark unplayed") or _("Mark played"),
                callback = function()
                    close()
                    self.library:set_played(episode, not played)
                    self.library:save()
                    self:_refresh_list(feed, episode.guid)
                end,
            },
        },
    }

    if position > 0 then
        table.insert(buttons, 1, {
            {
                text = _("Play from the start"),
                callback = function()
                    close()
                    self:_play(episode, false)
                end,
            },
        })
    end

    if episode.transcript or self.library:transcript_path(episode) then
        table.insert(buttons, {
            {
                text = _("Transcript"),
                callback = function()
                    close()
                    self:_show_transcript(episode)
                end,
            },
        })
    end

    if not downloaded and Queue.contains(self.library, episode)
        and not Queue.is_downloading(episode) and NetworkMgr:isConnected() then
        -- Waiting in the queue with the network up: the row above offers to
        -- download it now, so offer taking it out here.
        table.insert(buttons, 3, {
            {
                text = _("Remove from download queue"),
                callback = function()
                    close()
                    self:_cancel_download(episode, feed)
                end,
            },
        })
    end

    if self.inbox then
        table.insert(buttons, {
            {
                text = _("Remove from new episodes"),
                callback = function()
                    close()
                    self.library:dismiss_new(episode)
                    self.library:save()
                    for index, listed in ipairs(feed.episodes) do
                        if listed == episode then
                            table.remove(feed.episodes, index)
                            break
                        end
                    end
                    if #feed.episodes == 0 then
                        self:_close_menu()
                    else
                        self:_refresh_list(feed)
                    end
                end,
            },
        })
    end

    if episode.description then
        table.insert(buttons, {
            {
                text = _("Show notes"),
                callback = function()
                    close()
                    UIManager:show(InfoMessage:new{ text = episode.description })
                end,
            },
        })
    end

    dialog = ButtonDialog:new{
        title = episode.title .. "\n" .. self:_describe(episode),
        title_align = "center",
        buttons = buttons,
    }
    UIManager:show(dialog)
end

return Episodes

--[[--
Audiobookshelf as a source of episodes, alongside the RSS subscriptions.

One per KOReader process (`Source.shared()`), like listening.lua, because
the tokens must have one owner: every plugin instance, the download queue
and the player ask this object, and only it saves the account file.

An Audiobookshelf episode is an ordinary episode table whose feed_url is
"abs:<show id>" and whose guid is the server's episode id, so episode state,
positions, the download queue and now playing work on it unchanged. What
differs is only how its audio is fetched:

  * **Streaming** sends `Authorization: Bearer …` with the request. The
    player passes it to the backend as `item.headers`; mpv keeps it off its
    command line (koaudio/backends/mpv.lua). A backend that cannot send
    headers cannot stream these, and the episode list says to download.
  * **Downloading** goes through the download queue with the episode's
    download URL. The queue asks `headers_for` just before each download,
    and only ever gets headers for a URL on the signed-in server.

A book is one such episode (its guid is the item id). A book of several
files carries `tracks`: streaming hands the player every file's stream URL
and a `headers_for(url)` that signs each as it opens (multitrack.lua plays
them as one), and the queue downloads every file's download URL.

The RSS side never sees any of this: subscriptions, refresh, auto-refresh
and retention go by the subscription list, which holds no Audiobookshelf
show. (So auto-delete leaves Audiobookshelf downloads alone; delete them
from the episode list.)
]]

local Account = require("abs.account")
local Client = require("abs.client")

local Source = {}
Source.__index = Source

local shared = nil

function Source.new(opts)
    opts = opts or {}
    local account = opts.account or Account.new{ path = opts.path }
    return setmetatable({
        account = account,
        http = opts.http,
        -- An HTTP object to use as is (specs).
        http_instance = opts.http_instance,
        user_agent = opts.user_agent,
        now = opts.now,
    }, Source)
end

--- The source for this KOReader process.
function Source.shared(opts)
    if not shared then shared = Source.new(opts) end
    return shared
end

--- Forgets the process-wide source. Specs only.
function Source._reset_shared() shared = nil end

--- A client on this source's account (in this process).
function Source:client()
    return Client.new{ account = self.account, http = self.http, http_instance = self.http_instance,
        user_agent = self.user_agent, now = self.now }
end

--- Saves the account when a client changed it (a refresh rotates the tokens).
function Source:keep(client)
    if client and client.changed then
        client.changed = false
        self.account:save()
    end
end

--- Takes the account a subprocess ended with: the tokens it signed in with
-- or refreshed to, checked as a load checks them, and saves it.
--
-- `since` is the account the subprocess started from (`Account:copy().data`),
-- for one that ran in the background. When the account here has changed
-- since -- signed out, signed in again, another server -- what the
-- subprocess ended with is stale and is dropped: a sign-out is never undone
-- by a refresh that finished after it.
function Source:adopt(data, since)
    if type(data) ~= "table" then return false end
    if type(since) == "table" then
        local now = self.account.data
        if now.server ~= since.server or now.access_token ~= since.access_token
            or now.refresh_token ~= since.refresh_token then
            return false
        end
    end
    self.account:replace(data)
    self.account:save()
    return true
end

function Source:signed_in() return self.account:signed_in() end

--- "abs.example.com" for the menu.
function Source:host()
    local server = self.account:server()
    return server and (server:match("^https?://([^/]+)") or server) or nil
end

--- Whether `episode` comes from Audiobookshelf.
function Source.is_abs(episode) return Client.is_abs(episode) end

--- Fills in `item.headers` so the player can stream `episode`. Returns true,
-- or nil and a message for the user.
function Source:stream_item(episode, item, player)
    if not Client.is_abs(episode) then return true end
    if player and not player:capabilities().headers then
        return nil, "This audio backend cannot stream from Audiobookshelf. Download the episode instead."
    end
    local client = self:client()
    local headers, err = client:auth_headers(item.url or episode.url)
    self:keep(client)
    if not headers then return nil, err end
    item.headers = headers
    if type(episode.tracks) == "table" and #episode.tracks > 1 then
        item.tracks = {}
        for index, track in ipairs(episode.tracks) do
            item.tracks[index] = { url = track.url, duration = track.duration }
        end
        -- Each file signed as it opens: the token may have been refreshed
        -- (or may need to be) hours into the book.
        item.headers_for = function(url)
            local track_client = self:client()
            local track_headers, track_err = track_client:auth_headers(url)
            self:keep(track_client)
            if not track_headers then return nil, track_err end
            return track_headers
        end
    end
    return true
end

--- The episode as the download queue should hold it: with the download URL,
-- which respects the account's download permission, rather than the stream.
function Source.queue_episode(episode)
    if not Client.is_abs(episode) or type(episode.download_url) ~= "string" then return episode end
    local copy = {}
    for key, value in pairs(episode) do copy[key] = value end
    copy.url = episode.download_url
    if type(episode.tracks) == "table" then
        copy.tracks = {}
        for index, track in ipairs(episode.tracks) do
            copy.tracks[index] = { url = track.download_url or track.url, duration = track.duration,
                size = track.size, ext = track.ext }
        end
    end
    return copy
end

--- For Queue.start: the headers a queued entry's download needs. nil for an
-- RSS episode; nil and a reason for an Audiobookshelf one that cannot have
-- them (signed out, or a URL that is not on the server).
function Source:headers_for(entry)
    if not Client.is_abs(entry) then return nil end
    local client = self:client()
    local headers, err = client:auth_headers(entry.url)
    self:keep(client)
    if not headers then return nil, "Audiobookshelf: " .. tostring(err) end
    return headers
end

return Source

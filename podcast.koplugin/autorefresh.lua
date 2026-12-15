--[[--
Auto-refresh: when KOReader reports that the network came up, refresh the
subscriptions in the background and list what is new.

Off by default. When on:

  * **It waits for a connection; it never makes one.** KOReader broadcasts
    `NetworkConnected` when the Wi-Fi comes up for any reason -- a sync, a
    dictionary lookup, the user turning it on -- and that is the only trigger.
  * **At most once per interval** (`interval_hours`, default 6), counted from
    the last refresh that reached at least one feed. A device clock that went
    backwards counts as due rather than as "refreshed in the future".
  * **Never blocks the UI.** The fetching and parsing run in a subprocess
    (`background.lua`) that shows nothing and captures no taps; the result is
    applied when it lands, and a small notification says how many episodes are
    new, if any are.
  * **Goes through the episode cache** (`net/feedcache.lua`). A feed still
    fresh under its Cache-Control max-age costs no request, a stale one costs
    a conditional request, and the body it gets is the one opening the show
    will use, so the show then opens with the Wi-Fi off.
  * **Lists at most `per_show` new episodes per show** (default 3). Each feed
    is parsed only that far plus LOOKAHEAD, never whole.

"New" is decided per show against what the previous refresh saw: the newest
publication date, and the guids at the top of the feed. Walking the feed from
the top, episodes are new until the first one that was seen before (feeds are
newest first). A show's first refresh only records that baseline, so
subscribing to a show, or turning this on, does not list its back catalogue.
Played episodes drop off the list, and the list belongs to subscribed shows
only.
]]

local Library = require("library")

local AutoRefresh = {}

--- How far past `per_show` a feed is parsed, so an episode seen before can be
-- found below a run of new ones.
AutoRefresh.LOOKAHEAD = 20
--- How many guids from the top of a feed are remembered as seen.
AutoRefresh.SEEN_GUIDS = 20
--- How long after `NetworkConnected` to start: the event can come before DNS
-- works (KOSync waits too).
AutoRefresh.CONNECT_DELAY = 3

local finite = Library.finite

--- Whether an automatic refresh should run now. Returns true, or false and a
-- reason: "off", "empty" or "recent".
function AutoRefresh.due(library, now)
    local settings = library:auto_refresh()
    if not settings.enabled then return false, "off" end
    if #library:subscriptions() == 0 then return false, "empty" end
    local last = settings.last_run
    if last and last <= now and now - last < settings.interval_hours * 3600 then
        return false, "recent"
    end
    return true
end

--- What the subprocess needs, as plain data.
function AutoRefresh.request(library, opts)
    opts = opts or {}
    local settings = library:auto_refresh()
    return {
        urls = library:feed_urls(),
        max_episodes = settings.per_show + AutoRefresh.LOOKAHEAD,
        cache_dir = opts.cache_dir,
        fetch_kind = opts.fetch_kind,
        user_agent = opts.user_agent,
    }
end

--- Fetches and parses every feed in `request`. Runs in the subprocess: it
-- touches no UI and writes nothing but the feed cache. `fetch` and `cache` may
-- be injected; by default they are made from the request. Returns results
-- keyed by URL: { error } or { episodes, title, author, image, moved_to,
-- from_cache }, episodes as `Library.slim_episode` makes them.
function AutoRefresh.fetch_all(request, fetch, cache)
    local Fetch = require("net.fetch")
    local FeedCache = require("net.feedcache")
    local Parser = require("feed.parser")
    fetch = fetch or Fetch.new(request.fetch_kind, { user_agent = request.user_agent })
    cache = cache or FeedCache.new{ dir = request.cache_dir }
    local out, keep = {}, {}
    for _, url in ipairs(request.urls or {}) do
        keep[#keep + 1] = url
        local body, err, _code, info = cache:get(fetch, url, { timeout = 45 })
        info = info or {}
        if info.moved_to then keep[#keep + 1] = info.moved_to end
        local feed_url = info.moved_to or url
        local feed, parse_err
        if body then
            feed, parse_err = Parser.parse(body, {
                max_episodes = request.max_episodes,
                base_url = info.url or url,
                feed_url = feed_url,
            })
        end
        if not feed then
            -- One dead show must not stop the rest.
            out[url] = { error = tostring(err or parse_err or "no feed") }
        else
            local episodes = {}
            for _, episode in ipairs(feed.episodes) do
                local slim = Library.slim_episode(episode, feed_url)
                if slim then episodes[#episodes + 1] = slim end
            end
            out[url] = {
                episodes = episodes,
                title = feed.channel.title,
                author = feed.channel.author,
                image = feed.channel.image,
                moved_to = info.moved_to,
                from_cache = info.from_cache,
            }
        end
    end
    cache:prune(keep)
    return out
end

--- The guids a subscription records as seen, as a set; nil when it has no
-- usable record (its first refresh).
local function seen_guids(subscription)
    local list = subscription.seen_guids
    if type(list) ~= "table" then return nil end
    local set = {}
    for _, guid in ipairs(list) do
        if type(guid) == "string" then set[guid] = true end
    end
    return set
end

--- The episodes in `episodes` (newest first) that `subscription` has not seen,
-- and the subscription's seen record moved on to include them. Does not
-- decide what is listed: that is `apply`, with the per-show cap.
function AutoRefresh.new_since(subscription, episodes)
    local seen = seen_guids(subscription)
    local seen_until = finite(subscription.seen_until)
    local fresh = {}
    if seen or seen_until then
        for _, episode in ipairs(episodes) do
            if seen and seen[episode.guid] then break end
            if seen_until and episode.published and episode.published <= seen_until then break end
            fresh[#fresh + 1] = episode
        end
    end

    local newest = seen_until
    local guids = {}
    for index, episode in ipairs(episodes) do
        if episode.published and (not newest or episode.published > newest) then
            newest = episode.published
        end
        if index <= AutoRefresh.SEEN_GUIDS then guids[index] = episode.guid end
    end
    subscription.seen_until = newest
    if #guids == 0 and type(subscription.seen_guids) == "table" then
        -- An empty feed this time: keep the record, cleaned of anything a
        -- hand-edited file put there.
        for _, guid in ipairs(subscription.seen_guids) do
            if type(guid) == "string" and #guids < AutoRefresh.SEEN_GUIDS then guids[#guids + 1] = guid end
        end
    end
    subscription.seen_guids = guids
    return fresh
end

--- Applies what `fetch_all` returned. Saves nothing; the caller saves.
-- Returns { refreshed, failed, new = list of the newly listed episodes }.
function AutoRefresh.apply(library, results, now)
    local settings = library:auto_refresh()
    local summary = { refreshed = 0, failed = 0, new = {} }
    results = type(results) == "table" and results or {}

    -- What is new is worked out at the end, against every list as it was
    -- before: two shows that redirect to one feed share a list, and the second
    -- can push the first's out of it.
    local function key(entry) return entry.guid .. "\0" .. entry.url end
    local listed_before = {}
    for _, entry in ipairs(library:new_episodes()) do listed_before[key(entry)] = true end

    local snapshot = {}
    for index, subscription in ipairs(library:subscriptions()) do snapshot[index] = subscription end
    for _, subscription in ipairs(snapshot) do
        local url = subscription.url
        local result = results[url]
        if type(result) ~= "table" or type(result.episodes) ~= "table" then
            summary.failed = summary.failed + 1
        else
            summary.refreshed = summary.refreshed + 1
            local moved_to = type(result.moved_to) == "string" and result.moved_to or nil
            if moved_to and moved_to ~= url then
                subscription = library:rename_feed(url, moved_to) or subscription
                url = subscription.url
            end
            -- A copy from the cache that needed no request is not a refresh.
            if result.from_cache ~= "fresh" then
                library:apply_refresh(url, {
                    title = type(result.title) == "string" and result.title or nil,
                    author = type(result.author) == "string" and result.author or nil,
                    image = type(result.image) == "string" and result.image or nil,
                })
            end

            local episodes = {}
            for _, episode in ipairs(result.episodes) do
                local slim = Library.slim_episode(episode, url)
                if slim then episodes[#episodes + 1] = slim end
            end
            local fresh = AutoRefresh.new_since(subscription, episodes)

            -- Newly found first, then what was listed before; no duplicates,
            -- nothing played, at most per_show.
            local listed, seen = {}, {}
            local function add(entry)
                if #listed >= settings.per_show or seen[entry.guid] then return end
                if library:is_played(entry) then return end
                seen[entry.guid] = true
                listed[#listed + 1] = entry
            end
            for _, entry in ipairs(fresh) do add(entry) end
            for _, entry in ipairs(library:new_episodes(url)) do add(entry) end
            library:set_new_episodes(url, listed)
        end
    end

    -- Only shows still subscribed keep a list.
    local inbox = library.data.new_episodes
    if type(inbox) == "table" then
        for url in pairs(inbox) do
            if not library:find(url) then inbox[url] = nil end
        end
    end
    for _, entry in ipairs(library:new_episodes()) do
        if not listed_before[key(entry)] then summary.new[#summary.new + 1] = entry end
    end
    -- A run that reached nothing (no DNS yet, say) leaves the clock alone, so
    -- the next connection tries again.
    if summary.refreshed > 0 then library:set_auto_refresh{ last_run = now } end
    return summary
end

--- The one automatic refresh in flight, shared by every plugin instance:
-- KOReader makes a new one for each document and the file manager.
local running = nil

function AutoRefresh.is_running()
    return running ~= nil
end

--- Starts a background refresh if one is due (or `opts.force`). `opts.run` is
-- the runner (Background.run by default; Background.run_inline in the CLI and
-- specs), `opts.on_done(summary)` is called after the library is saved.
-- Returns true when a refresh was started, else false and why.
function AutoRefresh.start(library, opts)
    opts = opts or {}
    local now = (opts.now or os.time)()
    if running then return false, "running" end
    if not opts.force then
        local due, why = AutoRefresh.due(library, now)
        if not due then return false, why end
    elseif #library:subscriptions() == 0 then
        return false, "empty"
    end

    local request = AutoRefresh.request(library, opts)
    local fetch, cache = opts.fetch, opts.cache
    local run = opts.run or require("background").run
    local token = {}
    running = token
    local job = run(function()
        return AutoRefresh.fetch_all(request, fetch, cache)
    end, function(ok, results)
        if running == token then running = nil end
        local summary
        if ok then
            summary = AutoRefresh.apply(library, results, (opts.now or os.time)())
            library:save()
        else
            summary = { refreshed = 0, failed = #request.urls, new = {}, error = results }
        end
        if opts.on_done then opts.on_done(summary) end
    end)
    token.job = job
    if not job and running == token then
        running = nil
        return false, "could not start"
    end
    return true
end

--- Stops a refresh in flight, if any.
function AutoRefresh.cancel()
    local job = running and running.job
    running = nil
    if job and job.cancel then job.cancel() end
end

return AutoRefresh

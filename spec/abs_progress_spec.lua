-- Audiobookshelf listening progress: whose place wins, the queue of places
-- still to send (offline included), and when they go, against a mock server
-- that keeps progress the way Audiobookshelf 2.39 does.

local Account = require("abs.account")
local Client = require("abs.client")
local Json = require("abs.json")
local Library = require("library")
local Progress = require("abs.progress")
local Source = require("abs.source")
local Sync = require("abs.sync")

local TEMP_ROOT = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-abs-progress-spec-" .. tostring(os.time())
os.execute("mkdir -p '" .. TEMP_ROOT .. "'")
local counter = 0
local function temp_path(name)
    counter = counter + 1
    local dir = TEMP_ROOT .. "/" .. counter
    os.execute("mkdir -p '" .. dir .. "'")
    return dir .. "/" .. name
end

local SERVER = "https://abs.example.com"
local ITEM = "li-1"
local NOW = 2000000000

local function episode(id, duration)
    return { feed_url = "abs:" .. ITEM, guid = id, title = "Episode " .. id, duration = duration or 3600,
        url = SERVER .. "/api/items/" .. ITEM .. "/file/1" }
end

--- A mock Audiobookshelf keeping progress per item/episode, with its own
-- clock (`server.ms`, which each update moves on). `server.online = false`
-- makes every request a network error; `server.status[path] = code` forces
-- an answer.
local function progress_server()
    local server = { requests = {}, progress = {}, ms = (NOW + 100) * 1000, online = true, status = {},
        known = { ["ep-1"] = true, ["ep-2"] = true, ["ep-3"] = true } }
    function server:set(episode_id, fields)
        local entry = self.progress[episode_id] or { id = "mp-" .. episode_id, libraryItemId = ITEM,
            episodeId = episode_id, duration = 0, progress = 0, currentTime = 0, isFinished = false }
        for key, value in pairs(fields) do entry[key] = value end
        self.ms = self.ms + 1000
        entry.lastUpdate = self.ms
        self.progress[episode_id] = entry
        return entry
    end
    function server:request(spec)
        self.requests[#self.requests + 1] = spec
        if not self.online then return nil, nil, "connection refused" end
        local path = spec.url:sub(#SERVER + 1)
        if self.status[path] then return self.status[path], "forced" end
        if spec.method == "GET" and path == "/api/me/progress" then
            local list = {}
            for _id, entry in pairs(self.progress) do list[#list + 1] = entry end
            return 200, Json.encode({ mediaProgress = Json.array(list) })
        end
        local item_id, episode_id = path:match("^/api/me/progress/([^/]+)/([^/?]+)$")
        if not item_id then return 404, "Not Found" end
        if item_id ~= ITEM or not self.known[episode_id] then return 404, "Episode not found" end
        if spec.method == "GET" then
            local entry = self.progress[episode_id]
            if not entry then return 404, "Not Found" end
            return 200, Json.encode(entry)
        elseif spec.method == "PATCH" then
            local body = Json.decode(spec.body or "")
            local entry = self.progress[episode_id]
            local fields = {}
            -- As the server does: unfinishing resets the place and drops the
            -- currentTime sent with it.
            if body.isFinished == false and entry and entry.isFinished then
                fields.isFinished, fields.currentTime, fields.progress = false, 0, 0
            else
                for key, value in pairs(body) do fields[key] = value end
            end
            self:set(episode_id, fields)
            return 200, "OK"
        end
        return 404, "Not Found"
    end
    return server
end

local function setup(opts)
    opts = opts or {}
    local server = opts.server or progress_server()
    local library = Library.new{ path = temp_path("library.lua"), download_dir = temp_path("downloads") }
    local account = Account.new{ path = temp_path("abs.lua") }
    account:set_server(SERVER)
    account:set_tokens{ access_token = "access-token-1234", username = "kevin", legacy = true }
    local source = Source.new{ account = account }
    source.http_instance = server
    -- Every client made from the source (in the "child" too) talks to the mock.
    local real_new = Client.new
    local clock = { now = NOW }
    local scheduled = {}
    local sync = Sync.new{
        library = library, source = source,
        run = function(task, on_done)
            local saved = Client.new
            Client.new = function(client_opts)
                client_opts.http_instance = server
                client_opts.now = function() return clock.now end
                return real_new(client_opts)
            end
            local ok, result = pcall(task)
            Client.new = saved
            on_done(ok, result)
            return { done = true }
        end,
        is_online = function() return server.online end,
        clock = function() return clock.now end,
        scheduler = {
            schedule = function(seconds, fn) scheduled[#scheduled + 1] = { at = clock.now + seconds, fn = fn } end,
            unschedule = function(fn)
                for index = #scheduled, 1, -1 do
                    if scheduled[index].fn == fn then table.remove(scheduled, index) end
                end
            end,
        },
        skip = opts.skip,
    }
    sync:attach()
    local env = { server = server, library = library, sync = sync, clock = clock, scheduled = scheduled,
        source = source }
    function env.advance(seconds)
        clock.now = clock.now + seconds
        local due = {}
        for index = #scheduled, 1, -1 do
            if scheduled[index].at <= clock.now then
                due[#due + 1] = scheduled[index].fn
                table.remove(scheduled, index)
            end
        end
        for _, fn in ipairs(due) do fn() end
    end
    function env.methods()
        local list = {}
        for _, request in ipairs(server.requests) do list[#list + 1] = request.method end
        return table.concat(list, " ")
    end
    return env
end

describe("Progress: whose place wins", function()
    local server = { at = 1000, position = 300 }

    it("sends the place here when the server has none, and does nothing when neither changed", function()
        assert_.equal("local", Progress.resolve({ at = 900, pending = true }, nil, nil))
        assert_.equal("same", Progress.resolve({ at = 900 }, nil, nil))
        assert_.equal("same", Progress.resolve({ at = 900 }, 1000, server))
    end)

    it("takes the server's when only the server changed", function()
        assert_.equal("server", Progress.resolve({ at = 5000 }, 900, server))
        assert_.equal("server", Progress.resolve({}, nil, server))
    end)

    it("sends the place here when only it changed, whatever the clocks say", function()
        -- The reader's clock is an hour behind the server's: its change is
        -- still the newer one, since the server's has not moved.
        assert_.equal("local", Progress.resolve({ at = 1000 - 3600, pending = true }, 1000, server))
    end)

    it("takes the newer lastUpdate when both changed", function()
        assert_.equal("local", Progress.resolve({ at = 1001, pending = true }, 900, server))
        assert_.equal("server", Progress.resolve({ at = 999, pending = true }, 900, server))
        -- A tie goes to the server: it is what every other device sees.
        assert_.equal("server", Progress.resolve({ at = 1000, pending = true }, 900, server))
        assert_.equal("server", Progress.resolve({ at = 999, pending = true }, nil, server))
    end)

    it("reads the server's progress, checked", function()
        local parsed = Progress.parse{ libraryItemId = ITEM, episodeId = "ep-1", currentTime = 312.7,
            duration = 3600, isFinished = false, lastUpdate = 1765000000123 }
        assert_.deep_equal({ item = ITEM, episode = "ep-1", position = 312, duration = 3600, at = 1765000000.123 },
            parsed)
        assert_.nil_(Progress.parse{ libraryItemId = "../x", episodeId = "ep-1", lastUpdate = 1 })
        assert_.nil_(Progress.parse{ libraryItemId = ITEM, episodeId = "ep-1" }, "no lastUpdate")
        assert_.nil_(Progress.parse{ libraryItemId = ITEM, episodeId = "ep-1", lastUpdate = 0 / 0 })
        assert_.equal(60, Progress.parse{ libraryItemId = ITEM, episodeId = "e", currentTime = 1e6, duration = 60,
            lastUpdate = 5 }.position, "a place past the end")
        local list = Progress.parse_list({ mediaProgress = {
            { libraryItemId = ITEM, episodeId = "ep-1", currentTime = 5, lastUpdate = 2000 },
            { libraryItemId = "other", episodeId = "ep-2", currentTime = 5, lastUpdate = 2000 },
            { libraryItemId = ITEM, episodeId = nil, currentTime = 5, lastUpdate = 2000 },
            "junk",
        } }, ITEM)
        assert_.truthy(list["ep-1"])
        assert_.nil_(list["ep-2"], "another show's progress")
    end)

    it("builds the update the server takes", function()
        assert_.deep_equal({ isFinished = false, currentTime = 900, duration = 3600, progress = 0.25 },
            Progress.body{ position = 900, duration = 3600 })
        assert_.deep_equal({ isFinished = false, currentTime = 900 }, Progress.body{ position = 900 })
        assert_.deep_equal({ isFinished = true, duration = 3600 },
            Progress.body{ position = 0, duration = 3600, finished = true })
    end)
end)

describe("Progress: the queue", function()
    it("queues a place saved for an Audiobookshelf episode, the latest winning, and never an RSS one", function()
        local env = setup()
        local ep = episode("ep-1")
        env.library:set_position(ep, 120)
        env.clock.now = NOW + 30
        env.library:set_position(ep, 150)
        env.library:set_position({ feed_url = "https://example.org/feed.xml", guid = "g", duration = 60 }, 30)
        local entries = Progress.entries(env.library)
        assert_.len(1, entries)
        assert_.deep_equal({ item = ITEM, episode = "ep-1", position = 150, duration = 3600, at = NOW + 30 },
            entries[1])
        env.library:set_played(ep, true)
        assert_.truthy(Progress.entries(env.library)[1].finished, "Mark played was not queued")
    end)

    it("is saved with the library and survives a restart", function()
        local env = setup()
        env.server.online = false
        env.library:set_position(episode("ep-1"), 400)
        env.library:save()
        local reloaded = Library.new{ path = env.library.path }
        assert_.equal(1, Progress.count(reloaded))
        assert_.equal(400, Progress.entries(reloaded)[1].position)
    end)

    it("drops what is not a well-formed entry, and keeps at most MAX_PENDING", function()
        local library = Library.new{ path = temp_path("library.lua") }
        library.data.abs_progress = {
            ["li-1/ep-1"] = { item = "li-1", episode = "ep-1", position = 10, at = 5 },
            ["li-1/ep-2"] = { item = "li-1", episode = "ep-3", position = 10, at = 5 },
            ["../x/ep"] = { item = "../x", episode = "ep", position = 10, at = 5 },
            ["li-1/ep-4"] = { item = "li-1", episode = "ep-4", position = 0 / 0, at = 5 },
            ["li-1/ep-5"] = { item = "li-1", episode = "ep-5", at = "soon" },
            ["li-1/ep-6"] = "junk",
        }
        local pending = Progress.pending(library)
        assert_.truthy(pending["li-1/ep-1"])
        assert_.equal(0, pending["li-1/ep-4"].position, "a NaN place")
        assert_.equal(2, Progress.count(library))

        local saved = Progress.MAX_PENDING
        Progress.MAX_PENDING = 3
        for index = 1, 5 do Progress.note(library, episode("e" .. index), 100 + index) end
        local entries = Progress.entries(library)
        Progress.MAX_PENDING = saved
        assert_.len(3, entries)
        assert_.equal("e5", entries[3].episode, "the newest went")
    end)
end)

describe("Sync: sending the queue", function()
    it("waits while offline and sends everything on the next connection", function()
        local env = setup()
        env.server.online = false
        env.library:set_position(episode("ep-1"), 100)
        env.library:set_position(episode("ep-2"), 200)
        env.sync:flush("pause")
        assert_.equal(2, env.sync:pending_count(), "offline sent something")
        assert_.len(0, env.server.requests, "offline made a request")

        env.server.online = true
        env.sync:flush("connect")
        assert_.equal(0, env.sync:pending_count())
        assert_.equal(100, env.server.progress["ep-1"].currentTime)
        assert_.equal(200, env.server.progress["ep-2"].currentTime)
        assert_.equal(3600, env.server.progress["ep-2"].duration)
        assert_.equal(false, env.server.progress["ep-2"].isFinished)
        -- The server's lastUpdate is remembered as agreed.
        local state = env.library:episode(episode("ep-2"))
        assert_.equal(env.server.progress["ep-2"].lastUpdate / 1000, state.abs_seen)
        local reloaded = Library.new{ path = env.library.path }
        assert_.equal(0, Progress.count(reloaded), "the emptied queue was not saved")
    end)

    it("keeps the queue on a network error, a server error or a lost sign-in", function()
        local env = setup()
        env.library:set_position(episode("ep-1"), 100)
        env.server.status["/api/me/progress/" .. ITEM .. "/ep-1"] = 503
        env.sync:flush("pause")
        assert_.equal(1, env.sync:pending_count(), "a 503 dropped the place")
        env.server.status = {}
        env.server.online = false
        env.sync.is_online = function() return true end   -- thinks it is online
        env.sync:flush("pause")
        assert_.equal(1, env.sync:pending_count(), "a network error dropped the place")
        assert_.truthy(env.sync.last.kept >= 1)
    end)

    it("stops at a network error rather than timing out once per entry", function()
        local env = setup()
        for index = 1, 3 do env.library:set_position(episode("ep-" .. index), 100) end
        env.server.online = false
        env.sync.is_online = function() return true end
        env.sync:flush("pause")
        assert_.len(1, env.server.requests, "it kept trying after the network failed")
        assert_.equal(3, env.sync:pending_count())
    end)

    it("drops a place the server will never take (gone, or not this account's)", function()
        local env = setup()
        env.library:set_position(episode("ep-gone"), 100)
        env.library:set_position(episode("ep-1"), 50)
        env.server.status["/api/me/progress/" .. ITEM .. "/ep-1"] = 403
        env.sync:flush("pause")
        assert_.equal(0, env.sync:pending_count())
        assert_.equal(2, env.sync.last.dropped)
    end)

    it("takes the server's place instead when it is newer than the one queued", function()
        local env = setup()
        local ep = episode("ep-1")
        env.server.online = false
        env.library:set_position(ep, 100)          -- here, at NOW
        env.server:set("ep-1", { currentTime = 1800, duration = 3600 })   -- elsewhere, later
        env.server.online = true
        env.sync:flush("connect")
        assert_.equal(0, env.sync:pending_count())
        assert_.equal(1800, env.library:position(ep), "the newer place was not taken")
        assert_.equal(1800, env.server.progress["ep-1"].currentTime, "the older place was sent over it")
        assert_.falsy(env.methods():find("PATCH"), "it sent the older place")
    end)

    it("sends the place here when it is the newer, even with the reader's clock behind", function()
        local env = setup()
        local ep = episode("ep-1")
        env.server:set("ep-1", { currentTime = 300, duration = 3600 })
        -- A pull: the two agree at the server's 300.
        env.sync:apply_pulled({ ep }, Progress.fetch_show(env.source:client(), ITEM))
        assert_.equal(300, env.library:position(ep))
        -- The reader's clock is two hours behind the server's.
        env.clock.now = NOW - 7200
        env.library:set_position(ep, 900)
        env.sync:flush("pause")
        assert_.equal(900, env.server.progress["ep-1"].currentTime, "a slow clock lost the place")
    end)

    it("tells apart two server updates in the same second", function()
        local env = setup()
        local ep = episode("ep-1")
        env.server:set("ep-1", { currentTime = 300, duration = 3600 })
        env.sync:apply_pulled({ ep }, Progress.fetch_show(env.source:client(), ITEM))
        -- Elsewhere, 200 ms later.
        env.server.ms = env.server.ms - 800
        env.server:set("ep-1", { currentTime = 310 })
        env.sync:apply_pulled({ ep }, Progress.fetch_show(env.source:client(), ITEM))
        assert_.equal(310, env.library:position(ep))
    end)

    it("unfinishes on the server before sending a place there", function()
        local env = setup()
        local ep = episode("ep-1")
        env.server:set("ep-1", { isFinished = true, currentTime = 3600, duration = 3600 })
        env.sync:apply_pulled({ ep }, Progress.fetch_show(env.source:client(), ITEM))
        assert_.truthy(env.library:is_played(ep))
        env.library:set_played(ep, false)
        env.library:set_position(ep, 42)
        env.sync:flush("pause")
        assert_.equal(false, env.server.progress["ep-1"].isFinished)
        assert_.equal(42, env.server.progress["ep-1"].currentTime, "the place was lost to the unfinish")
    end)

    it("marks an episode finished on the server", function()
        local env = setup()
        local ep = episode("ep-2")
        env.library:set_played(ep, true)
        env.sync:flush("stop")
        assert_.equal(true, env.server.progress["ep-2"].isFinished)
    end)

    it("keeps a place noted while a flush ran, for the next one", function()
        local env = setup()
        local ep = episode("ep-1")
        env.library:set_position(ep, 100)
        local real_run = env.sync.run
        env.sync.run = function(task, on_done)
            return real_run(function()
                local result = task()
                -- Played on while the child was sending 100.
                env.clock.now = env.clock.now + 5
                env.library:set_position(ep, 130)
                return result
            end, on_done)
        end
        env.sync:flush("pause")
        env.sync.run = real_run
        assert_.equal(100, env.server.progress["ep-1"].currentTime)
        assert_.equal(1, env.sync:pending_count(), "the newer place was dropped")
        assert_.equal(130, Progress.entries(env.library)[1].position)
    end)

    it("sends at most once a minute while playing, and soon after the last save", function()
        local env = setup()
        local ep = episode("ep-1")
        for second = 1, 30 do
            env.library:set_position(ep, second * 5)
            env.advance(5)
        end
        local patches = 0
        for _, request in ipairs(env.server.requests) do
            if request.method == "PATCH" then patches = patches + 1 end
        end
        -- 150 s of saves: a send after the first 10 s, then once a minute.
        assert_.truthy(patches >= 2 and patches <= 3, patches .. " sends in 150 s")
        env.advance(120)
        assert_.equal(0, env.sync:pending_count(), "the last place was never sent")
        assert_.equal(150, env.server.progress["ep-1"].currentTime)
    end)

    it("does not delay scheduled flushes when the clock rolls back", function()
        local env = setup()
        local ep = episode("ep-1")
        env.library:set_position(ep, 100)
        env.sync:flush("pause")
        assert_.equal(0, env.sync:pending_count())

        -- Simulate an NTP/clock rollback after the last flush.
        env.clock.now = NOW - 3600
        env.library:set_position(ep, 150)
        assert_.len(1, env.scheduled)
        assert_.equal(env.clock.now + Sync.DEBOUNCE, env.scheduled[1].at,
            "clock rollback stretched the debounce window")
        env.advance(Sync.DEBOUNCE)
        assert_.equal(0, env.sync:pending_count(), "rollback prevented periodic flush")
        assert_.equal(150, env.server.progress["ep-1"].currentTime)
    end)

    it("does nothing signed out, and leaves the queue", function()
        local env = setup()
        env.library:set_position(episode("ep-1"), 100)
        env.source.account:sign_out()
        local called
        env.sync:flush("manual", function(summary) called = { summary } end)
        assert_.truthy(called and called[1] == nil)
        assert_.equal(1, env.sync:pending_count())
        assert_.len(0, env.server.requests)
    end)

    it("does not undo a sign-out with tokens a flush refreshed meanwhile", function()
        local env = setup()
        env.library:set_position(episode("ep-1"), 100)
        local real_run = env.sync.run
        env.sync.run = function(task, on_done)
            return real_run(function()
                local result = task()
                -- The child refreshed its tokens on the way...
                result.account = { server = SERVER, access_token = "refreshed-access-5678",
                    refresh_token = "refreshed-refresh-5678", username = "kevin" }
                -- ...while the user signed out here.
                env.source.account:sign_out()
                env.source.account:save()
                return result
            end, on_done)
        end
        env.sync:flush("pause")
        env.sync.run = real_run
        assert_.falsy(env.source:signed_in(), "the sign-out was undone")
        assert_.nil_(env.source.account.data.refresh_token)
        assert_.falsy(Account.new{ path = env.source.account.path }:signed_in(), "the tokens were saved again")
    end)

    it("takes the tokens a flush refreshed when the account is unchanged", function()
        local env = setup()
        env.library:set_position(episode("ep-1"), 100)
        local real_run = env.sync.run
        env.sync.run = function(task, on_done)
            return real_run(function()
                local result = task()
                result.account = { server = SERVER, access_token = "refreshed-access-5678",
                    refresh_token = "refreshed-refresh-5678", username = "kevin" }
                return result
            end, on_done)
        end
        env.sync:flush("pause")
        env.sync.run = real_run
        assert_.equal("refreshed-access-5678", env.source.account.data.access_token)
    end)

    it("never sends the token in a body or a URL", function()
        local env = setup()
        env.library:set_position(episode("ep-1"), 100)
        env.sync:flush("pause")
        for _, request in ipairs(env.server.requests) do
            assert_.falsy(request.url:find("access-token", 1, true))
            assert_.falsy((request.body or ""):find("access-token", 1, true))
        end
    end)
end)

describe("Sync: pulling the server's places", function()
    it("takes newer places for a show and leaves the episode playing alone", function()
        local playing = episode("ep-2")
        local env = setup{ skip = function(ep) return ep.guid == playing.guid end }
        env.server:set("ep-1", { currentTime = 600, duration = 3600 })
        env.server:set("ep-2", { currentTime = 900, duration = 3600 })
        env.server:set("ep-3", { isFinished = true, duration = 3600, currentTime = 3600 })
        env.library:set_position(playing, 30)
        env.library.on_progress = nil
        local changed = env.sync:apply_pulled({ episode("ep-1"), playing, episode("ep-3") },
            Progress.fetch_show(env.source:client(), ITEM))
        assert_.equal(2, changed)
        assert_.equal(600, env.library:position(episode("ep-1")))
        assert_.equal(30, env.library:position(playing), "the playing episode jumped")
        assert_.truthy(env.library:is_played(episode("ep-3")))
    end)

    it("keeps a newer place here over an older one on the server", function()
        local env = setup()
        local ep = episode("ep-1")
        env.server:set("ep-1", { currentTime = 600, duration = 3600 })
        env.server.online = false
        env.clock.now = NOW + 10000
        env.library:set_position(ep, 1200)
        env.sync:apply_pulled({ ep }, { ["ep-1"] = Progress.parse(env.server.progress["ep-1"]) })
        assert_.equal(1200, env.library:position(ep))
        assert_.equal(1, env.sync:pending_count(), "the newer place here was forgotten")
    end)

    it("checks what comes back from a child before using it", function()
        local env = setup()
        local ep = episode("ep-1")
        local changed = env.sync:apply_pulled({ ep }, {
            ["ep-1"] = { item = ITEM, episode = "ep-1", position = 0 / 0, at = 5 },
            ["ep-2"] = { item = "../x", episode = "ep-2", position = 5, at = 5 },
        })
        assert_.equal(0, changed)
        assert_.equal(0, env.library:position(ep))
        assert_.equal(0, env.sync:apply_pulled({ ep }, "junk"))
    end)
end)

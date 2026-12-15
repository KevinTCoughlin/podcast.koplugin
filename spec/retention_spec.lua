local Library = require("library")
local Retention = require("retention")

local TEMP_ROOT = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-retention-spec-" .. tostring(os.time())
local counter = 0
local FEED = "http://x.example/feed.xml"
local DAY = 86400
local NOW = 1800000000

local function fresh_library()
    counter = counter + 1
    local dir = TEMP_ROOT .. "/" .. counter
    os.execute("mkdir -p '" .. dir .. "/episodes'")
    local library = Library.new{ path = dir .. "/library.lua", download_dir = dir .. "/episodes" }
    library:subscribe(FEED, { title = "Show" })
    return library, dir
end

local function exists(path)
    local handle = io.open(path, "rb")
    if handle then handle:close() end
    return handle ~= nil
end

--- Downloads episode `number` of FEED: a real file, downloaded `number` days
-- after the epoch so a higher number is newer.
local function download(library, number, extra)
    local episode = {
        guid = "g" .. number, feed_url = FEED, url = "http://x.example/" .. number .. ".mp3",
        title = "Episode " .. number, published = number * DAY, duration = 3600,
    }
    local path = library:episode_path(episode)
    local handle = assert(io.open(path, "wb"))
    handle:write(string.rep("a", 100))
    handle:close()
    library:mark_downloaded(episode, path, 100)
    local state = library:episode(episode)
    state.downloaded_at = number * DAY
    for key, value in pairs(extra or {}) do state[key] = value end
    return episode, path
end

local function enable(library, keep, days)
    library:set_retention{ enabled = true, keep_latest = keep, played_days = days }
end

local function kept(library)
    local guids = {}
    for guid, state in pairs(library.data.episodes_by_feed[FEED] or {}) do
        if state.path then guids[#guids + 1] = guid end
    end
    table.sort(guids)
    return table.concat(guids, " ")
end

describe("Retention settings", function()
    it("is off by default, with a cap of five and a week's grace ready", function()
        local library = fresh_library()
        local settings = library:retention()
        assert_.falsy(settings.enabled)
        assert_.equal(5, settings.keep_latest)
        assert_.equal(7, settings.played_days)
    end)

    it("persists, and played_days = false means keep played episodes", function()
        local library, dir = fresh_library()
        library:set_retention{ enabled = true, keep_latest = 2, played_days = false }
        library:save()
        local settings = Library.new{ path = dir .. "/library.lua" }:retention()
        assert_.truthy(settings.enabled)
        assert_.equal(2, settings.keep_latest)
        assert_.nil_(settings.played_days)
    end)

    it("ignores nonsense in a hand-edited file", function()
        local library = fresh_library()
        library.data.settings = { retention = { enabled = "yes", keep_latest = 0 / 0, played_days = "x" } }
        local settings = library:retention()
        assert_.falsy(settings.enabled)
        assert_.equal(5, settings.keep_latest)
        assert_.equal(7, settings.played_days)
    end)

    it("does nothing while switched off", function()
        local library = fresh_library()
        for number = 1, 8 do download(library, number, { played = true, played_at = 0 }) end
        local result = Retention.sweep(library, { now = NOW })
        assert_.len(0, result.deleted)
        assert_.equal("g1 g2 g3 g4 g5 g6 g7 g8", kept(library))
    end)
end)

describe("Retention played rule", function()
    it("deletes a played episode once the grace period has passed", function()
        local library = fresh_library()
        local _, old_path = download(library, 1, { played = true, played_at = NOW - 8 * DAY })
        download(library, 2, { played = true, played_at = NOW - 6 * DAY })
        download(library, 3)
        enable(library, 0, 7)
        local result = Retention.sweep(library, { now = NOW })
        assert_.len(1, result.deleted)
        assert_.equal("played", result.deleted[1].reason)
        assert_.equal(100, result.bytes)
        assert_.falsy(exists(old_path))
        assert_.equal("g2 g3", kept(library))
    end)

    it("with no grace, deletes played episodes at the next sweep", function()
        local library = fresh_library()
        download(library, 1, { played = true, played_at = NOW })
        enable(library, 0, 0)
        assert_.len(1, Retention.sweep(library, { now = NOW }).deleted)
    end)

    it("starts the grace period of an episode played before it was dated", function()
        local library = fresh_library()
        download(library, 1, { played = true })
        enable(library, 0, 7)
        local result = Retention.sweep(library, { now = NOW })
        assert_.len(0, result.deleted)
        assert_.truthy(result.changed)
        assert_.equal(NOW, library:episode({ feed_url = FEED, guid = "g1" }).played_at)
        assert_.len(1, Retention.sweep(library, { now = NOW + 7 * DAY }).deleted)
    end)

    it("keeps played episodes when the rule is off", function()
        local library = fresh_library()
        download(library, 1, { played = true, played_at = 0 })
        library:set_retention{ enabled = true, keep_latest = 0, played_days = false }
        assert_.len(0, Retention.sweep(library, { now = NOW }).deleted)
    end)

    it("dates marking played, and clears the date when unmarked", function()
        local library = fresh_library()
        local episode = download(library, 1)
        library:set_played(episode, true)
        assert_.truthy(library:episode(episode).played_at)
        library:set_played(episode, false)
        assert_.nil_(library:episode(episode).played_at)
        library:set_position(episode, 3590)
        assert_.truthy(library:episode(episode).played_at)
    end)
end)

describe("Retention cap", function()
    it("keeps the newest N downloads of a show", function()
        local library = fresh_library()
        for _, number in ipairs({ 3, 1, 5, 2, 4 }) do download(library, number) end
        enable(library, 2, false)
        local result = Retention.sweep(library, { now = NOW })
        assert_.len(3, result.deleted)
        assert_.equal("cap", result.deleted[1].reason)
        assert_.equal("g4 g5", kept(library))
    end)

    it("applies per show", function()
        local library = fresh_library()
        library:subscribe("http://y.example/feed.xml", { title = "Other" })
        for number = 1, 3 do download(library, number) end
        local other = { guid = "o1", feed_url = "http://y.example/feed.xml", url = "http://y/1.mp3", published = 1 }
        local path = library:episode_path(other)
        io.open(path, "wb"):close()
        library:mark_downloaded(other, path, 0)
        enable(library, 2, false)
        Retention.sweep(library, { now = NOW })
        assert_.equal("g2 g3", kept(library))
        assert_.truthy(library:is_downloaded(other))
    end)

    it("never deletes the episode playing now", function()
        local library = fresh_library()
        local playing = download(library, 1)
        download(library, 2)
        download(library, 3)
        enable(library, 1, 0)
        library:set_played(playing, true)
        local result = Retention.sweep(library, { now = NOW + DAY, playing = playing })
        assert_.equal("g1 g3", kept(library))
        assert_.len(1, result.deleted)
    end)

    it("recognises the playing episode by the file the player has open", function()
        local library = fresh_library()
        local _, path = download(library, 1)
        download(library, 2)
        enable(library, 1, false)
        Retention.sweep(library, { now = NOW, playing_path = path })
        assert_.equal("g1 g2", kept(library))
    end)

    it("deletes a partly played episode past the cap only when it is the oldest", function()
        local library = fresh_library()
        download(library, 1, { position = 600 })
        download(library, 2)
        download(library, 3)
        enable(library, 2, false)
        Retention.sweep(library, { now = NOW })
        assert_.equal("g2 g3", kept(library))
    end)

    it("spares a partly played episode while something older survives", function()
        local library = fresh_library()
        local playing = download(library, 1)
        download(library, 2, { position = 600 })
        download(library, 3)
        download(library, 4)
        enable(library, 2, false)
        local result = Retention.sweep(library, { now = NOW, playing = playing })
        assert_.len(0, result.deleted)
        assert_.equal("g1 g2 g3 g4", kept(library))
        -- Once nothing older survives, the cap takes it.
        Retention.sweep(library, { now = NOW })
        assert_.equal("g3 g4", kept(library))
    end)

    it("is stable: a second sweep deletes nothing more", function()
        local library = fresh_library()
        for number = 1, 6 do
            download(library, number, number % 2 == 0 and { position = 30 } or nil)
        end
        enable(library, 3, 7)
        Retention.sweep(library, { now = NOW })
        local after = kept(library)
        assert_.len(0, Retention.sweep(library, { now = NOW }).deleted)
        assert_.equal(after, kept(library))
    end)

    it("ranks by download time, so an old episode just downloaded is kept", function()
        local library = fresh_library()
        -- g1 is the oldest episode but the latest download.
        download(library, 1, { downloaded_at = 300 * DAY })
        download(library, 2)
        download(library, 3)
        enable(library, 2, false)
        Retention.sweep(library, { now = NOW })
        assert_.equal("g1 g3", kept(library))
    end)

    it("leaves an unsubscribed show's downloads alone", function()
        local library = fresh_library()
        for number = 1, 3 do download(library, number, { played = true, played_at = 0 }) end
        library:unsubscribe(FEED)
        enable(library, 1, 0)
        assert_.len(0, Retention.sweep(library, { now = NOW }).deleted)
    end)
end)

describe("Retention and fresh downloads", function()
    it("never deletes a download nobody has started in its first week", function()
        local library = fresh_library()
        for number = 1, 5 do download(library, number, { downloaded_at = NOW - number * 3600 }) end
        enable(library, 2, 0)
        local result = Retention.sweep(library, { now = NOW })
        assert_.len(0, result.deleted)
        assert_.equal("g1 g2 g3 g4 g5", kept(library))
        -- A week on, they count, and the cap keeps the newest two.
        Retention.sweep(library, { now = NOW + Retention.FRESH_DAYS * DAY })
        assert_.equal("g1 g2", kept(library))
    end)

    it("keeps a whole queue run of one show bigger than the cap, and still thins stale ones", function()
        local Background = require("background")
        local Queue = require("queue")
        local library = fresh_library()
        -- Three old downloads nobody played, from before the run.
        download(library, 1)
        download(library, 2)
        download(library, 0)
        enable(library, 2, 7)
        local fetch = { download = function(_self, url, path)
            local handle = assert(io.open(path, "wb"))
            handle:write(url)
            handle:close()
            return #url
        end }
        for number = 3, 7 do
            Queue.add(library, { guid = "g" .. number, feed_url = FEED, title = "Episode " .. number,
                url = "http://x.example/" .. number .. ".mp3" })
        end
        local swept
        Queue.start(library, { run = Background.run_inline, fetch = fetch, sweep = function()
            swept = Retention.sweep(library, { protected = Queue.protected(library) })
        end })
        -- The run's sweep thinned the stale downloads to the cap of two, and
        -- took none of the five it brought, although five is more than two.
        assert_.len(1, swept.deleted)
        assert_.equal("g0", swept.deleted[1].guid)
        assert_.equal("g1 g2 g3 g4 g5 g6 g7", kept(library))
    end)

    it("does not delete a started episode in favour of fresh ones", function()
        local library = fresh_library()
        -- The oldest of a batch, started; the rest of the batch untouched.
        download(library, 1, { downloaded_at = NOW - 3 * DAY, position = 300 })
        for number = 2, 5 do download(library, number, { downloaded_at = NOW - 3 * DAY + number }) end
        enable(library, 2, false)
        assert_.len(0, Retention.sweep(library, { now = NOW }).deleted)
        assert_.equal("g1 g2 g3 g4 g5", kept(library))
    end)

    it("counts a download once it is started, or once marked played", function()
        local library = fresh_library()
        download(library, 1, { downloaded_at = NOW - DAY, played = true, played_at = NOW })
        download(library, 2, { downloaded_at = NOW - DAY + 1, position = 30 })
        download(library, 3, { downloaded_at = NOW - DAY + 2 })
        download(library, 4, { downloaded_at = NOW - DAY + 3 })
        enable(library, 1, false)
        -- g1 (played) and g2 (started) are counted, g3 and g4 are fresh and
        -- not. Of the counted two, the cap of one keeps the newer, g2.
        local result = Retention.sweep(library, { now = NOW })
        assert_.len(1, result.deleted)
        assert_.equal("g1", result.deleted[1].guid)
        assert_.equal("g2 g3 g4", kept(library))
    end)

    it("does not let a wrong clock pin a download", function()
        local library = fresh_library()
        download(library, 1, { downloaded_at = NOW + 400 * DAY })
        download(library, 2, { downloaded_at = NOW - 30 * DAY })
        download(library, 3, { downloaded_at = NOW - 29 * DAY })
        enable(library, 1, false)
        Retention.sweep(library, { now = NOW })
        assert_.equal("g1", kept(library))
    end)
end)

describe("Retention stays inside the download folder", function()
    it("knows what is inside", function()
        local library = fresh_library()
        local dir = library.download_dir
        assert_.truthy(library:in_download_dir(dir .. "/a.mp3"))
        assert_.truthy(library:in_download_dir(dir .. "/sub/a.mp3"))
        assert_.falsy(library:in_download_dir(dir))
        assert_.falsy(library:in_download_dir(dir .. "/"))
        assert_.falsy(library:in_download_dir(dir .. "/../library.lua"))
        assert_.falsy(library:in_download_dir(dir .. "/sub/../../x"))
        assert_.falsy(library:in_download_dir(dir .. "/./a.mp3"))
        assert_.falsy(library:in_download_dir(dir .. "//a.mp3"))
        assert_.falsy(library:in_download_dir(dir .. "x/a.mp3"))
        assert_.falsy(library:in_download_dir("/etc/passwd"))
        assert_.falsy(library:in_download_dir(nil))
    end)

    it("never deletes a file the library says lives elsewhere", function()
        local library, dir = fresh_library()
        local outside = dir .. "/precious.txt"
        io.open(outside, "wb"):close()
        download(library, 1, { played = true, played_at = 0, path = outside })
        download(library, 2, { played = true, played_at = 0, path = library.download_dir .. "/../precious.txt" })
        download(library, 3)
        enable(library, 1, 0)
        Retention.sweep(library, { now = NOW })
        assert_.truthy(exists(outside))
    end)

    it("keeps a file another episode still records as its own", function()
        local library = fresh_library()
        local _, path = download(library, 1, { played = true, played_at = 0 })
        download(library, 2, { path = path })
        enable(library, 0, 0)
        Retention.sweep(library, { now = NOW })
        assert_.truthy(exists(path))
    end)
end)

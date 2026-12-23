-- Audiobookshelf audiobook libraries: the client's reading of book items
-- (fixtures cut from what Audiobookshelf 2.39.0 returned for a two-file
-- book in a series and a one-file .m4b with chapters), the lists by author
-- and series, streaming and downloading a book of several files, retention,
-- and listening progress for a book (no episode id), offline included.

local Account = require("abs.account")
local Books = require("abs.books")
local Client = require("abs.client")
local Json = require("abs.json")
local Library = require("library")
local Progress = require("abs.progress")
local Queue = require("queue")
local Background = require("background")
local Retention = require("retention")
local Source = require("abs.source")
local Sync = require("abs.sync")

local TEMP_ROOT = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-abs-books-spec-" .. tostring(os.time())
os.execute("mkdir -p '" .. TEMP_ROOT .. "'")
local counter = 0
local function temp_path(name)
    counter = counter + 1
    local dir = TEMP_ROOT .. "/" .. counter
    os.execute("mkdir -p '" .. dir .. "'")
    return dir .. "/" .. name
end

local function read(path)
    local handle = io.open(path, "rb")
    if not handle then return nil end
    local text = handle:read("*a")
    handle:close()
    return text
end

local SERVER = "https://abs.example.com"
local NOW = 2000000000
local BOOK_ONE = "5fa265c2-211e-4b7e-b50f-4fc8a73ad7c2"
local BOOK_TWO = "bc5bd369-9e1e-4fdc-a6b8-c1c478d9bda7"

-- GET /api/libraries/<id>/items?minified=1, as 2.39.0 sends it (trimmed).
local ITEMS = {
    results = {
        { id = BOOK_ONE, mediaType = "book", media = {
            metadata = { title = "Book One", authorName = "Ada Tone", authorNameLF = "Tone, Ada",
                narratorName = "Nat Reader", seriesName = "Sine Series #1", genres = {} },
            numTracks = 2, numAudioFiles = 2, numChapters = 2, duration = 190, size = 760942 } },
        { id = BOOK_TWO, mediaType = "book", media = {
            metadata = { title = "Book Two", authorName = "Bea Hum, Ada Tone", seriesName = "" },
            numTracks = 1, numAudioFiles = 1, numChapters = 3, duration = 30, size = 126995 } },
        { id = "bad id", mediaType = "book", media = { metadata = { title = "Bad" } } },
        { id = "pod-1", mediaType = "podcast", media = { metadata = { title = "A show" } } },
    },
    total = 4, limit = 100, page = 0, mediaType = "book", minified = true,
}

local function track(index, ino, start, duration, ext, size)
    return {
        index = index, ino = ino, startOffset = start, duration = duration,
        metadata = { filename = string.format("%02d Part %d.%s", index, index, ext), ext = "." .. ext, size = size },
        mimeType = ext == "m4b" and "audio/mp4" or "audio/mpeg", codec = ext == "m4b" and "aac" or "mp3",
        contentUrl = "/api/items/x/file/" .. ino, title = string.format("%02d Part %d.%s", index, index, ext),
    }
end

-- GET /api/items/<id>?expanded=1 for the two-file book in a series.
local function book_one_json()
    return {
        id = BOOK_ONE, mediaType = "book",
        media = {
            metadata = {
                title = "Book One", subtitle = nil,
                authors = { { id = "76ab4ea5-b5cf-427e-97f6-807ce8bdeb4d", name = "Ada Tone" } },
                narrators = { "Nat Reader" },
                series = { { id = "327fa02e-c908-43d5-ab57-960d98a83da2", name = "Sine Series", sequence = "1" } },
                description = "<p>A <b>test</b> book.</p>", authorName = "Ada Tone",
                seriesName = "Sine Series #1", publishedYear = "2026",
            },
            duration = 190, size = 760942,
            chapters = { { id = 0, start = 0, ["end"] = 90, title = "Part 1" },
                { id = 1, start = 90, ["end"] = 190, title = "Part 2" } },
            tracks = { track(1, "162638554", 0, 90, "mp3", 360461), track(2, "162638555", 90, 100, "mp3", 400481) },
            audioFiles = {},
        },
    }
end

-- The one-file .m4b with three chapters and no series.
local function book_two_json()
    return {
        id = BOOK_TWO, mediaType = "book",
        media = {
            metadata = { title = "Book Two", authors = { { id = "a2", name = "Bea Hum" } }, narrators = {},
                series = {}, description = nil, authorName = "Bea Hum", seriesName = "" },
            duration = 30, size = 126995,
            chapters = { { id = 0, start = 0, ["end"] = 10, title = "Opening" },
                { id = 1, start = 10, ["end"] = 20, title = "Middle" },
                { id = 2, start = 20, ["end"] = 30, title = "Ending" } },
            tracks = { track(1, "162638557", 0, 30, "m4b", 126995) },
        },
    }
end

describe("Client: book libraries", function()
    it("reads a book library's list: authors, series with their place, length, files", function()
        local parsed = assert(Client.parse_books(ITEMS))
        assert_.len(2, parsed.books)
        local one, two = parsed.books[1], parsed.books[2]
        assert_.equal(BOOK_ONE, one.id)
        assert_.equal("Ada Tone", one.author)
        assert_.deep_equal({ { name = "Sine Series", sequence = "1" } }, one.series)
        assert_.equal(190, one.duration)
        assert_.equal(2, one.tracks)
        assert_.deep_equal({ "Bea Hum", "Ada Tone" }, two.authors)
        assert_.len(0, two.series)
        assert_.equal(4, parsed.total)
        assert_.nil_(Client.parse_books({ results = "no" }))
    end)

    it("reads a book of several files as one episode on one timeline", function()
        local book = assert(Client.parse_book(book_one_json(), SERVER))
        assert_.equal(BOOK_ONE, book.guid)
        assert_.equal("abs:" .. BOOK_ONE, book.feed_url)
        assert_.truthy(Client.is_book(book))
        assert_.equal(190, book.duration)
        assert_.len(2, book.tracks)
        assert_.equal(SERVER .. "/api/items/" .. BOOK_ONE .. "/file/162638555", book.tracks[2].url)
        assert_.equal(book.tracks[2].url .. "/download", book.tracks[2].download_url)
        assert_.equal(100, book.tracks[2].duration)
        assert_.equal(400481, book.tracks[2].size)
        assert_.equal("mp3", book.tracks[2].ext)
        assert_.equal(book.tracks[1].url, book.url)
        assert_.equal(360461 + 400481, book.size)
        assert_.deep_equal({ { start = 0, title = "Part 1" }, { start = 90, title = "Part 2" } }, book.chapter_list)
        assert_.contains(book.description, "By Ada Tone")
        assert_.contains(book.description, "Read by Nat Reader")
        assert_.contains(book.description, "Sine Series, book 1")
        assert_.contains(book.description, "3:10, in 2 files")
        assert_.contains(book.description, "A test book.")
        assert_.contains(book.description, "1:30  Part 2")
        assert_.falsy(book.description:find("<b>", 1, true), "HTML left in the description")
    end)

    it("reads a one-file book as a plain episode, with its chapters and extension", function()
        local book = assert(Client.parse_book(book_two_json(), SERVER))
        assert_.nil_(book.tracks)
        assert_.equal(SERVER .. "/api/items/" .. BOOK_TWO .. "/file/162638557", book.url)
        assert_.equal(book.url .. "/download", book.download_url)
        assert_.equal("m4b", book.ext)
        assert_.len(3, book.chapter_list)
        assert_.equal(30, book.duration)
    end)

    it("refuses a book it cannot play right, and skips what it cannot use", function()
        local data = book_one_json()
        data.media.tracks[2].duration = nil
        assert_.nil_(Client.parse_book(data, SERVER), "a file of unknown length")
        data = book_one_json()
        data.media.tracks[1].ino = "../1"
        local book = assert(Client.parse_book(data, SERVER))
        assert_.nil_(book.tracks, "a file with a bad id")
        data = book_one_json()
        data.media.tracks = {}
        data.media.audioFiles = {}
        assert_.nil_(Client.parse_book(data, SERVER), "no audio")
        data = book_one_json()
        data.mediaType = "podcast"
        assert_.nil_(Client.parse_book(data, SERVER))
        data = book_one_json()
        data.media.chapters[2].start = 1e9
        assert_.len(1, Client.parse_book(data, SERVER).chapter_list, "a chapter past the end")
    end)

    it("is not fooled into calling a podcast episode a book", function()
        assert_.falsy(Client.is_book{ feed_url = "abs:li-1", guid = "ep-1" })
        assert_.falsy(Client.is_book{ feed_url = "https://x.example/feed", guid = "https://x.example/feed" })
        assert_.falsy(Client.is_book("abs:li-1"))
    end)

    it("pages through a book library and loads a book from the server", function()
        local requests = {}
        local server = {
            request = function(_self, spec)
                requests[#requests + 1] = spec
                local path = spec.url:sub(#SERVER + 1)
                if path:match("^/api/libraries/lib%-b/items") then return 200, Json.encode(ITEMS) end
                if path == "/api/items/" .. BOOK_ONE .. "?expanded=1" then return 200, Json.encode(book_one_json()) end
                return 404, "Not Found"
            end,
        }
        local account = Account.new{ path = temp_path("abs.lua") }
        account:set_server(SERVER)
        account:set_tokens{ access_token = "access-token-1234", legacy = true }
        local client = Client.new{ account = account, http_instance = server, now = function() return NOW end }
        local books = assert(client:books("lib-b"))
        assert_.len(2, books)
        assert_.contains(requests[1].url, "minified=1")
        local book = assert(client:book(BOOK_ONE))
        assert_.len(2, book.tracks)
        assert_.nil_(client:book("../x"))
        local missing, _err, kind = client:book("nope")
        assert_.nil_(missing)
        assert_.equal("not_found", kind)
    end)
end)

describe("Books: by author and by series", function()
    local books = {
        { id = "b3", title = "Third", authors = { "Ada Tone" }, series = { { name = "Saga", sequence = "3" } } },
        { id = "b1", title = "First", authors = { "Ada Tone", "Bea Hum" }, series = { { name = "Saga", sequence = "1" } } },
        { id = "b2", title = "Novella", authors = { "bea hum" }, series = { { name = "Saga", sequence = "1.5" },
            { name = "Other" } } },
        { id = "b4", title = "Aside", authors = {}, series = { { name = "Saga" } } },
    }

    it("groups by author, sorted, a book under each of its authors", function()
        local groups = Books.by_author(books)
        local names = {}
        for index, group in ipairs(groups) do names[index] = group.name .. ":" .. #group.books end
        assert_.equal("Ada Tone:2 Bea Hum:1 bea hum:1", table.concat(names, " "))
    end)

    it("lists a series in its order, unnumbered books last", function()
        local groups = Books.by_series(books)
        assert_.equal("Other", groups[1].name)
        assert_.equal("Saga", groups[2].name)
        local sorted, sequence_of = Books.series_order(groups[2].books, "Saga")
        local ids = {}
        for index, book in ipairs(sorted) do ids[index] = book.id end
        assert_.equal("b1 b2 b3 b4", table.concat(ids, " "))
        assert_.equal("1.5", select(2, sequence_of(books[3])))
        assert_.equal(1.5, Client.sequence_number("1.5"))
        assert_.equal(2, Client.sequence_number("2-3"))
        assert_.nil_(Client.sequence_number("Prequel"))
    end)
end)

describe("Source: streaming and queueing a book", function()
    local function signed_in_source()
        local account = Account.new{ path = temp_path("abs.lua") }
        account:set_server(SERVER)
        account:set_tokens{ access_token = "access-token-1234", legacy = true }
        return Source.new{ account = account }
    end

    it("hands the player every file, each signed as it opens", function()
        local source = signed_in_source()
        local book = Client.parse_book(book_one_json(), SERVER)
        local item = { url = book.url, kind = "file" }
        assert_.truthy(source:stream_item(book, item, { capabilities = function() return { headers = true } end }))
        assert_.len(2, item.tracks)
        assert_.equal(book.tracks[2].url, item.tracks[2].url)
        assert_.equal(100, item.tracks[2].duration)
        assert_.equal("Bearer access-token-1234", item.headers_for(item.tracks[2].url).Authorization)
        local refused, err = item.headers_for("https://elsewhere.example/api/items/x")
        assert_.nil_(refused, "signed a URL off the server")
        assert_.truthy(err)
    end)

    it("queues every file's download URL", function()
        local book = Client.parse_book(book_one_json(), SERVER)
        local queued = Source.queue_episode(book)
        assert_.equal(book.download_url, queued.url)
        assert_.equal(book.tracks[2].download_url, queued.tracks[2].url)
        assert_.equal(book.tracks[1].url, book.tracks[1].url, "the book itself was changed")
        local slim = Library.slim_episode(queued)
        assert_.len(2, slim.tracks)
        assert_.equal(100, slim.tracks[2].duration)
        assert_.equal("mp3", slim.tracks[2].ext)
        assert_.len(2, slim.chapter_list)
    end)

    it("will not keep a book whose files cannot all be used", function()
        local queued = Source.queue_episode(Client.parse_book(book_one_json(), SERVER))
        queued.tracks[2].url = "file:///etc/passwd"
        assert_.nil_(Library.slim_episode(queued))
        queued.tracks = {}
        assert_.nil_(Library.slim_episode(queued))
    end)
end)

--- A fetch that serves each URL's body and records what it was asked, with
-- which headers. `fail[url]` fails that URL once, after writing a little.
local function book_fetch(bodies, fail)
    local fetch = { order = {}, headers = {} }
    fail = fail or {}
    function fetch.download(_self, url, path, opts)
        fetch.order[#fetch.order + 1] = url
        fetch.headers[#fetch.headers + 1] = opts and opts.headers and opts.headers.Authorization
        if fail[url] then
            fail[url] = nil
            local handle = assert(io.open(path, "ab"))
            handle:write((bodies[url] or ""):sub(1, 2))
            handle:close()
            return 2, "connection reset"
        end
        local body = bodies[url]
        if not body then return 0, "not found" end
        local existing = read(path) or ""
        local handle = assert(io.open(path, "wb"))
        -- A resumed file keeps what it had.
        handle:write(existing .. body:sub(#existing + 1))
        handle:close()
        return #body
    end
    return fetch
end

describe("Queue: downloading a book of several files", function()
    local function setup()
        local dir = temp_path("x"):gsub("/x$", "")
        local library = Library.new{ path = dir .. "/library.lua", download_dir = dir .. "/episodes" }
        local book = Client.parse_book(book_one_json(), SERVER)
        local queued = Source.queue_episode(book)
        local bodies = { [queued.tracks[1].url] = "first file", [queued.tracks[2].url] = "second file" }
        return library, book, queued, bodies
    end

    it("downloads every file in order, each with fresh headers, then keeps the chapters", function()
        local library, book, queued, bodies = setup()
        assert_.truthy(Queue.download_now(library, queued))
        local fetch = book_fetch(bodies)
        local asked = 0
        local finished
        Queue.start(library, {
            run = Background.run_inline, fetch = fetch,
            headers_for = function()
                asked = asked + 1
                return { Authorization = "Bearer t" .. asked }
            end,
            on_finished = function(summary) finished = summary end,
        })
        assert_.deep_equal({ queued.tracks[1].url, queued.tracks[2].url }, fetch.order)
        assert_.deep_equal({ "Bearer t1", "Bearer t2" }, fetch.headers)
        assert_.truthy(library:is_downloaded(book))
        local files = assert(library:track_files(book))
        assert_.equal("first file", read(files[1]))
        assert_.equal("second file", read(files[2]))
        assert_.truthy(files[1]:match("%-001%.mp3$"))
        assert_.truthy(files[2]:match("%-002%.mp3$"))
        assert_.equal(#"first file" + #"second file", library:episode(book).size)
        local chapters = assert(library:chapters_path(book))
        assert_.contains(read(chapters), '"title":"Part 2"')
        assert_.len(1, finished.downloaded)
        assert_.len(0, Queue.entries(library))
        -- Survives a restart.
        local reloaded = Library.new{ path = library.path, download_dir = library.download_dir }
        assert_.truthy(reloaded:is_downloaded(book))
        assert_.len(2, reloaded:track_files(book))
    end)

    it("picks up at the file it was on after a failure, resuming it", function()
        local library, book, queued, bodies = setup()
        Queue.download_now(library, queued)
        local fetch = book_fetch(bodies, { [queued.tracks[2].url] = true })
        Queue.start(library, { run = Background.run_inline, fetch = fetch })
        assert_.falsy(library:is_downloaded(book))
        assert_.equal(1, library:episode(book).tracks_done)
        local entry = Queue.entries(library)[1]
        assert_.equal(0, entry.attempts, "a failure that got some of the file counted")
        Queue.start(library, { run = Background.run_inline, fetch = fetch })
        assert_.deep_equal({ queued.tracks[1].url, queued.tracks[2].url, queued.tracks[2].url }, fetch.order)
        assert_.truthy(library:is_downloaded(book))
        assert_.equal("second file", read(library:track_files(book)[2]))
    end)

    it("is not downloaded while a file is missing, and deletes every file", function()
        local library, book, queued, bodies = setup()
        Queue.download_now(library, queued)
        Queue.start(library, { run = Background.run_inline, fetch = book_fetch(bodies) })
        local files = library:track_files(book)
        os.remove(files[2])
        assert_.falsy(library:is_downloaded(book))
        assert_.nil_(library:track_files(book))
        local again = io.open(files[2], "wb")
        again:write("x")
        again:close()
        library:forget_download(book)
        assert_.nil_(read(files[1]))
        assert_.nil_(read(files[2]))
        assert_.falsy(library:is_downloaded(book))
    end)

    it("never deletes anything outside the download folder for a book", function()
        local library, book = setup()
        local outside = temp_path("keep.txt")
        local handle = io.open(outside, "wb")
        handle:write("keep")
        handle:close()
        local state = library:episode(book)
        state.path = library.download_dir .. "/x.mp3"
        state.track_paths = { library.download_dir .. "/x.mp3", outside }
        library:forget_download(book)
        assert_.equal("keep", read(outside))
    end)

    it("leaves a downloaded book alone in a retention sweep, in progress or not", function()
        local library, book, queued, bodies = setup()
        Queue.download_now(library, queued)
        Queue.start(library, { run = Background.run_inline, fetch = book_fetch(bodies) })
        library:set_position(book, 100)
        library:set_retention{ enabled = true, keep_latest = 1, played_days = 1 }
        local result = Retention.sweep(library, { now = os.time() + 365 * 86400 })
        assert_.len(0, result.deleted)
        assert_.truthy(library:is_downloaded(book))
    end)

    it("refuses to send a sign-in token to a track URL off the Audiobookshelf server", function()
        local library, book, queued, bodies = setup()
        local evil_url = "https://evil.example/api/items/" .. BOOK_ONE .. "/file/999/download"
        queued.tracks[2].url = evil_url
        bodies[evil_url] = "stolen"
        assert_.truthy(Queue.download_now(library, queued))

        local account = Account.new{ path = temp_path("abs.lua") }
        account:set_server(SERVER)
        account:set_tokens{ access_token = "secret-book-token-1234", legacy = true }
        local source = Source.new{ account = account }
        local fetch = book_fetch(bodies)
        local finished
        Queue.start(library, {
            run = Background.run_inline,
            fetch = fetch,
            headers_for = function(entry) return source:headers_for(entry) end,
            on_finished = function(summary) finished = summary end,
        })
        assert_.deep_equal({ queued.tracks[1].url }, fetch.order)
        assert_.deep_equal({ "Bearer secret-book-token-1234" }, fetch.headers)
        assert_.falsy(library:is_downloaded(book))
        assert_.len(1, finished.failed)
        local _index, entry = Queue.find(library, book)
        assert_.contains(entry.last_error, "Audiobookshelf")
    end)
end)

--- A mock Audiobookshelf keeping a book's progress as 2.39.0 does: at
-- /api/me/progress/<item id>, with a null episodeId.
local function book_server()
    local server = { requests = {}, progress = {}, ms = (NOW + 100) * 1000, online = true,
        known = { [BOOK_ONE] = true, [BOOK_TWO] = true } }
    function server:set(item_id, fields)
        local entry = self.progress[item_id] or { id = "mp-" .. item_id, libraryItemId = item_id,
            mediaItemType = "book", duration = 0, progress = 0, currentTime = 0, isFinished = false }
        for key, value in pairs(fields) do entry[key] = value end
        self.ms = self.ms + 1000
        entry.lastUpdate = self.ms
        self.progress[item_id] = entry
        return entry
    end
    function server:request(spec)
        self.requests[#self.requests + 1] = spec
        if not self.online then return nil, nil, "connection refused" end
        local path = spec.url:sub(#SERVER + 1)
        if spec.method == "GET" and path == "/api/me/progress" then
            local list = {}
            for _id, entry in pairs(self.progress) do list[#list + 1] = entry end
            list[#list + 1] = { libraryItemId = "pod-1", episodeId = "ep-1", currentTime = 5, lastUpdate = self.ms }
            return 200, Json.encode({ mediaProgress = Json.array(list) })
        end
        local item_id = path:match("^/api/me/progress/([^/]+)$")
        if not item_id or not self.known[item_id] then return 404, "Not Found" end
        if spec.method == "GET" then
            local entry = self.progress[item_id]
            if not entry then return 404, "Not Found" end
            return 200, Json.encode(entry)
        elseif spec.method == "PATCH" then
            local body = Json.decode(spec.body or "")
            local entry = self.progress[item_id]
            local fields = {}
            if body.isFinished == false and entry and entry.isFinished then
                fields.isFinished, fields.currentTime, fields.progress = false, 0, 0
            else
                for key, value in pairs(body) do fields[key] = value end
            end
            self:set(item_id, fields)
            return 200, "OK"
        end
        return 404, "Not Found"
    end
    return server
end

local function sync_setup()
    local server = book_server()
    local library = Library.new{ path = temp_path("library.lua"), download_dir = temp_path("downloads") }
    local account = Account.new{ path = temp_path("abs.lua") }
    account:set_server(SERVER)
    account:set_tokens{ access_token = "access-token-1234", username = "kevin", legacy = true }
    local source = Source.new{ account = account }
    source.http_instance = server
    local clock = { now = NOW }
    local real_new = Client.new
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
        scheduler = { schedule = function() end, unschedule = function() end },
    }
    sync:attach()
    local client = Client.new{ account = account, http_instance = server, now = function() return clock.now end }
    local book = Client.parse_book(book_one_json(), SERVER)
    return { server = server, library = library, sync = sync, clock = clock, client = client, book = book }
end

describe("Progress: a book's place", function()
    it("reads a book's progress, which has no episode id", function()
        local parsed = assert(Progress.parse(Json.decode(
            '{"id":"bdb069ba","libraryItemId":"' .. BOOK_ONE .. '","episodeId":null,"mediaItemType":"book",' ..
            '"duration":190,"progress":0.42,"currentTime":80,"isFinished":false,"lastUpdate":1797387777607}')))
        assert_.equal(BOOK_ONE, parsed.item)
        assert_.equal(BOOK_ONE, parsed.episode)
        assert_.equal(80, parsed.position)
        local books = Progress.parse_books({ mediaProgress = {
            { libraryItemId = BOOK_ONE, currentTime = 80, lastUpdate = 2000 },
            { libraryItemId = BOOK_ONE, currentTime = 90, lastUpdate = 3000 },
            { libraryItemId = "pod-1", episodeId = "ep-1", currentTime = 5, lastUpdate = 2000 },
        } })
        assert_.equal(90, books[BOOK_ONE].position, "the older of two kept")
        assert_.nil_(books["pod-1"], "a podcast episode read as a book")
    end)

    it("queues a book's place offline and sends it, without an episode id, on connecting", function()
        local env = sync_setup()
        env.server.online = false
        env.library:set_position(env.book, 100)
        env.sync:flush("pause")
        assert_.equal(1, env.sync:pending_count())
        assert_.len(0, env.server.requests)
        env.library:save()
        local reloaded = Library.new{ path = env.library.path }
        assert_.equal(1, Progress.count(reloaded), "the queue was not saved")

        env.server.online = true
        env.sync:flush("connect")
        assert_.equal(0, env.sync:pending_count())
        local entry = env.server.progress[BOOK_ONE]
        assert_.equal(100, entry.currentTime)
        assert_.equal(190, entry.duration)
        for _, request in ipairs(env.server.requests) do
            assert_.equal(SERVER .. "/api/me/progress/" .. BOOK_ONE, request.url)
        end
        assert_.equal(entry.lastUpdate / 1000, env.library:episode(env.book).abs_seen)
    end)

    it("takes the server's newer place when only the server moved", function()
        local env = sync_setup()
        env.library:set_position(env.book, 100)
        env.sync:flush("pause")
        env.server:set(BOOK_ONE, { currentTime = 150 })
        local server = assert(Progress.fetch(env.client, BOOK_ONE, BOOK_ONE))
        assert_.equal(1, env.sync:apply_pulled({ env.book }, { [BOOK_ONE] = server }))
        assert_.equal(150, env.library:position(env.book))
    end)

    it("keeps the place here when only it moved, whatever the clocks say", function()
        local env = sync_setup()
        env.library:set_position(env.book, 100)
        env.sync:flush("pause")
        -- The reader's clock is an hour behind; it moved on, the server did not.
        env.clock.now = NOW - 3600
        env.library:set_position(env.book, 120)
        local server = assert(Progress.fetch(env.client, BOOK_ONE, BOOK_ONE))
        assert_.equal(0, env.sync:apply_pulled({ env.book }, { [BOOK_ONE] = server }))
        assert_.equal(120, env.library:position(env.book))
        env.sync:flush("pause")
        assert_.equal(120, env.server.progress[BOOK_ONE].currentTime)
    end)

    it("takes the newer lastUpdate when both moved", function()
        local env = sync_setup()
        env.library:set_position(env.book, 100)
        env.sync:flush("pause")
        -- Here first, then the server, later: the server's wins.
        env.server.online = false
        env.library:set_position(env.book, 110)
        env.server.online = true
        env.server:set(BOOK_ONE, { currentTime = 170 })
        env.clock.now = env.server.ms / 1000 - 30
        env.sync:flush("connect")
        assert_.equal(170, env.library:position(env.book))
        assert_.equal(170, env.server.progress[BOOK_ONE].currentTime)
        assert_.equal(0, env.sync:pending_count())
        -- The server first, then here, later: here wins.
        env.server:set(BOOK_ONE, { currentTime = 175 })
        env.clock.now = env.server.ms / 1000 + 30
        env.server.online = false
        env.library:set_position(env.book, 60)
        env.server.online = true
        env.sync:flush("connect")
        assert_.equal(60, env.server.progress[BOOK_ONE].currentTime)
        assert_.equal(60, env.library:position(env.book))
    end)

    it("finishes and unfinishes a book on the server", function()
        local env = sync_setup()
        env.library:set_played(env.book, true)
        env.sync:flush("manual")
        assert_.equal(true, env.server.progress[BOOK_ONE].isFinished)
        env.library:set_position(env.book, 42)
        env.library:set_played(env.book, false)
        env.library:set_position(env.book, 42)
        env.sync:flush("manual")
        assert_.equal(false, env.server.progress[BOOK_ONE].isFinished)
        assert_.equal(42, env.server.progress[BOOK_ONE].currentTime)
    end)

    it("reads every book's place for a library list", function()
        local env = sync_setup()
        env.server:set(BOOK_ONE, { currentTime = 33 })
        local books = assert(Progress.fetch_books(env.client))
        assert_.equal(33, books[BOOK_ONE].position)
        local episodes = { { feed_url = "abs:" .. BOOK_ONE, guid = BOOK_ONE, duration = 190 } }
        assert_.equal(1, env.sync:apply_pulled(episodes, books))
        assert_.equal(33, env.library:position(env.book))
    end)
end)

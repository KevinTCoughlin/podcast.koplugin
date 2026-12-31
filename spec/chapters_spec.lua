local Builder = require("id3_builder")
local Chapters = require("feed.chapters")
local Id3 = require("feed.id3")
local Library = require("library")
local Parser = require("feed.parser")

local TEMP_ROOT = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-chapters-spec-" .. tostring(os.time())
local counter = 0

local function fresh_dir()
    counter = counter + 1
    local dir = TEMP_ROOT .. "/" .. counter
    os.execute("mkdir -p '" .. dir .. "'")
    return dir
end

local function read(path)
    local handle = io.open(path, "rb")
    if not handle then return nil end
    local text = handle:read("*a")
    handle:close()
    return text
end

local function write(path, body)
    local handle = assert(io.open(path, "wb"))
    handle:write(body)
    handle:close()
end

--- A fetch whose download writes `body` (or fails with `err`).
local function fake_fetch(body, err)
    local fetch = { calls = {} }
    function fetch.download(_self, url, path, opts)
        fetch.calls[#fetch.calls + 1] = { url = url, path = path, opts = opts }
        if err then return 0, err end
        write(path, body)
        return #body
    end
    return fetch
end

local JSON = [[{
  "version": "1.2.0",
  "chapters": [
    { "startTime": 0, "title": "Intro" },
    { "startTime": 62.5, "title": "The \"news\"", "img": "https://x.example/1.jpg" },
    { "startTime": 30, "title": "Sponsor", "toc": false },
    { "startTime": 600, "title": "Interview\nwith Ada" },
    { "startTime": 1200 }
  ]
}]]

describe("Chapters JSON", function()
    it("parses chapters, drops the hidden ones, and sorts", function()
        local list = assert(Chapters.parse_json(JSON))
        assert_.len(4, list)
        assert_.equal(0, list[1].start)
        assert_.equal("Intro", list[1].title)
        assert_.equal('The "news"', list[2].title)
        assert_.equal("Interview with Ada", list[3].title)
        assert_.equal(1200, list[4].start)
        assert_.nil_(list[4].title)
    end)

    it("sorts out-of-order chapters and keeps one per start", function()
        local list = Chapters.parse_json([[{"chapters":[
            {"startTime":300,"title":"C"},{"startTime":"10","title":"B"},
            {"startTime":10,"title":"B again"},{"startTime":-5},{"startTime":"x"},
            {"startTime":1e300},{"title":"no start"},[],7]}]])
        assert_.len(2, list)
        assert_.equal(10, list[1].start)
        assert_.equal("B", list[1].title)
        assert_.equal("C", list[2].title)
    end)

    it("refuses what is not a chapters document", function()
        for _, text in ipairs({ "", "[]", "{}", '{"chapters":{}}', '{"chapters":[]}', "{not json",
                '{"chapters":[{"startTime":5,"toc":false}]}', ("x"):rep(Chapters.MAX_BYTES + 1) }) do
            local list, err = Chapters.parse_json(text)
            assert_.nil_(list)
            assert_.truthy(err)
        end
        assert_.nil_(Chapters.parse_json(nil))
    end)

    it("bounds the count and the titles", function()
        local parts = {}
        for index = 1, Chapters.MAX_CHAPTERS + 50 do
            parts[index] = string.format('{"startTime":%d,"title":"%s"}', index, ("\195\169"):rep(150))
        end
        local list = Chapters.parse_json('{"chapters":[' .. table.concat(parts, ",") .. "]}")
        assert_.len(Chapters.MAX_CHAPTERS, list)
        assert_.truthy(#list[1].title <= Chapters.MAX_TITLE_BYTES)
        -- Not cut in the middle of a character.
        assert_.equal("\195\169", list[1].title:sub(-2))
        assert_.equal("x?y", Chapters.clean_title("x\255y"))
        assert_.nil_(Chapters.clean_title(" \n\t "))
    end)

    it("round-trips through the kept file", function()
        local list = assert(Chapters.parse_json(JSON))
        list[2].title = 'back\\slash "quoted" \1 control'
        list[2].title = Chapters.clean_title(list[2].title)
        local again = assert(Chapters.parse_json(Chapters.serialize(list)))
        assert_.len(#list, again)
        for index, chapter in ipairs(list) do
            assert_.equal(chapter.title, again[index].title)
            assert_.equal(chapter.start, again[index].start)
        end
    end)

    it("chooses only JSON over http(s)", function()
        assert_.equal("https://x.example/c.json",
            Chapters.choose({ url = "https://x.example/c.json", type = "application/json+chapters" }).url)
        assert_.truthy(Chapters.choose({ url = "http://x.example/c" }))
        assert_.nil_(Chapters.choose({ url = "https://x.example/c.psc", type = "application/psc+xml" }))
        assert_.nil_(Chapters.choose({ url = "file:///etc/passwd", type = "application/json" }))
        assert_.nil_(Chapters.choose({ type = "application/json" }))
        assert_.nil_(Chapters.choose(nil))
    end)
end)

describe("Chapter navigation", function()
    local list = { { start = 0, title = "A" }, { start = 60, title = "B" }, { start = 300, title = "C" } }

    it("finds the chapter playing", function()
        assert_.equal(1, Chapters.at(list, 0))
        assert_.equal(1, Chapters.at(list, 59.9))
        assert_.equal(2, Chapters.at(list, 60))
        assert_.equal(3, Chapters.at(list, 1e9))
        assert_.nil_(Chapters.at({ { start = 10 } }, 5))
        assert_.nil_(Chapters.at(list, 0 / 0))
        assert_.nil_(Chapters.at({}, 5))
    end)

    it("goes back to this chapter's start, or the one before near it", function()
        assert_.equal(60, Chapters.previous_start(list, 100))
        assert_.equal(0, Chapters.previous_start(list, 61))
        assert_.equal(0, Chapters.previous_start(list, 1))
        assert_.equal(60, Chapters.next_start(list, 0))
        assert_.equal(300, Chapters.next_start(list, 60))
        assert_.nil_(Chapters.next_start(list, 300))
        assert_.equal(10, Chapters.next_start({ { start = 10 } }, 5))
    end)
end)

describe("ID3 chapters", function()
    local three = {
        { id = "c1", start = 0, title = "Cold open" },
        { id = "c2", start = 95250, title = "Part two", encoding = 1 },
        { id = "c3", start = 1800000, title = "Ending", encoding = 0 },
    }

    it("reads CHAP frames from v2.3 and v2.4 tags", function()
        for _, version in ipairs({ 3, 4 }) do
            local list = assert(Id3.chapters_from_string(Builder.tag{ version = version, chapters = three }))
            assert_.len(3, list)
            assert_.equal("Cold open", list[1].title)
            assert_.equal(95.25, list[2].start)
            assert_.equal("Part two", list[2].title)
            assert_.equal(1800, list[3].start)
        end
    end)

    it("decodes the four text encodings", function()
        for encoding = 0, 3 do
            -- Latin-1 can carry the é as one byte; the builder's UTF-16 only ASCII.
            local title = encoding == 0 and "Caf\233" or "Cafe"
            local list = Id3.chapters_from_string(Builder.tag{ chapters = { { start = 0, title = title,
                encoding = encoding } } })
            assert_.equal(encoding == 0 and "Caf\195\169" or "Cafe", list[1].title)
        end
        assert_.equal("\195\169t\195\169", Id3.decode_text("\1\255\254\233\0t\0\233\0\0\0junk"))
        assert_.equal("ab", Id3.decode_text("\2\0a\0b"))
        assert_.nil_(Id3.decode_text("\9abc"))
    end)

    it("keeps only what the CTOC lists, when there is one", function()
        local list = Id3.chapters_from_string(Builder.tag{ chapters = three, toc = { "c1", "c3" } })
        assert_.len(2, list)
        assert_.equal("Ending", list[2].title)
        assert_.len(3, Id3.chapters_from_string(Builder.tag{ chapters = three, toc = true }))
    end)

    it("handles unsynchronisation, extended headers and padding", function()
        local picture = ("\255\224"):rep(100)
        for _, version in ipairs({ 3, 4 }) do
            local tag = Builder.tag{ version = version, chapters = three, unsync = true, extended = true,
                picture = picture, padding = 300 }
            local list = assert(Id3.chapters_from_string(tag), "v2." .. version)
            assert_.len(3, list)
            assert_.equal("Ending", list[3].title)
        end
    end)

    it("undoes ID3v2.4 unsynchronisation before stripping grouping and data length indicator", function()
        local function be32(n)
            return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256,
                math.floor(n / 256) % 256, n % 256)
        end
        local function ss32(n)
            return string.char(math.floor(n / 2097152) % 128, math.floor(n / 16384) % 128,
                math.floor(n / 128) % 128, n % 128)
        end
        -- Grouping byte 0xFF before DLI starting with 0x00 becomes FF 00 00 when unsynchronised.
        local tit2_payload = "\255\0\0\0\6\3Intro"
        local tit2_enc = (tit2_payload:gsub("\255", "\255\0"))
        local tit2 = "TIT2" .. ss32(#tit2_enc) .. "\0\67" .. tit2_enc -- 0x43 = group|unsync|dli
        local chap_payload = "\255\0\0\0\20c1\0" .. be32(5000) .. be32(10000)
            .. be32(0xffffffff) .. be32(0xffffffff) .. tit2
        local chap_enc = (chap_payload:gsub("\255", "\255\0"))
        local ctoc_body = "toc\0\3\1c1\0"
        local ctoc = "CTOC" .. ss32(#ctoc_body) .. "\0\0" .. ctoc_body

        -- Frame-level unsynchronisation (0x43 = grouping | unsync | DLI).
        local chap_frame = "CHAP" .. ss32(#chap_enc) .. "\0\67" .. chap_enc
        local tag_frame_unsync = "ID3\4\0\0" .. ss32(#chap_frame + #ctoc) .. chap_frame .. ctoc
        local list1 = assert(Id3.chapters_from_string(tag_frame_unsync), "frame-level unsync")
        assert_.len(1, list1)
        assert_.equal(5, list1[1].start)
        assert_.equal("Intro", list1[1].title)

        -- Tag-level unsynchronisation (tag flag 0x80, frame flag 0x41 = grouping | DLI).
        local chap_tag_unsync = "CHAP" .. ss32(#chap_enc) .. "\0\65" .. chap_enc
        local tag_level_unsync = "ID3\4\0\128" .. ss32(#chap_tag_unsync + #ctoc) .. chap_tag_unsync .. ctoc
        local list2 = assert(Id3.chapters_from_string(tag_level_unsync), "tag-level unsync")
        assert_.len(1, list2)
        assert_.equal(5, list2[1].start)
        assert_.equal("Intro", list2[1].title)
    end)

    it("skips large frames without reading them", function()
        local picture = ("p"):rep(3 * 1024 * 1024)
        local tag = Builder.tag{ chapters = { { start = 0, title = "A", picture = ("q"):rep(200000) },
            { start = 5000, title = "B" } }, picture = picture }
        local read = 0
        local list = Id3.chapters(function(offset, length)
            read = read + length
            return tag:sub(offset + 1, offset + length)
        end)
        assert_.len(2, list)
        assert_.equal("A", list[1].title)
        assert_.truthy(read < 200 * 1024, "read " .. read .. " bytes")
    end)

    it("gives nil for files without a usable tag", function()
        for _, bytes in ipairs({ "", "ID3", "\255\251\144\0", "ID3\2\0\0\0\0\0\10abcdefghij",
                Builder.tag{ chapters = {} }, "ID3\3\0\0\128\128\128\128" }) do
            assert_.nil_(Id3.chapters_from_string(bytes))
        end
        assert_.nil_(Id3.chapters_from_file("/nonexistent/x.mp3"))
    end)

    it("keeps what it read before a broken frame", function()
        local tag = Builder.tag{ chapters = three }
        local list = Id3.chapters_from_string(tag:sub(1, #tag - 20))
        assert_.len(2, list)
    end)
end)

describe("Chapters with downloads", function()
    it("parses <podcast:chapters> into the episode", function()
        local feed = Parser.parse([[<rss xmlns:podcast="https://podcastindex.org/namespace/1.0"><channel>
            <title>Show</title>
            <item><title>One</title><guid>1</guid>
              <podcast:chapters url="c/1.json" type="application/json+chapters"/>
              <enclosure url="https://x.example/1.mp3" type="audio/mpeg"/>
            </item>
            <item><title>Two</title><guid>2</guid>
              <podcast:chapters url="https://x.example/2.psc" type="application/psc+xml"/>
              <enclosure url="https://x.example/2.mp3" type="audio/mpeg"/>
            </item>
        </channel></rss>]], { base_url = "https://x.example/feed.xml" })
        assert_.equal("https://x.example/c/1.json", feed.episodes[1].chapters.url)
        assert_.nil_(feed.episodes[2].chapters)
        local slim = Library.slim_episode(feed.episodes[1], "https://x.example/feed.xml")
        assert_.equal("https://x.example/c/1.json", slim.chapters.url)
    end)

    it("keeps the feed's chapters beside the audio", function()
        local dir = fresh_dir()
        local fetch = fake_fetch(JSON)
        local path = Chapters.fetch(fetch, { url = "https://x.example/c.json" }, dir .. "/ep")
        assert_.equal(dir .. "/ep.chapters.json", path)
        assert_.equal(Chapters.MAX_BYTES, fetch.calls[1].opts.max_bytes)
        assert_.nil_(read(dir .. "/ep.chapters.part"))
        assert_.len(4, Chapters.load(path))
        local failed, err = Chapters.fetch(fake_fetch(nil, "HTTP 404"), { url = "https://x.example/c.json" },
            dir .. "/other")
        assert_.nil_(failed)
        assert_.equal("HTTP 404", err)
        assert_.nil_(Chapters.fetch(fake_fetch("<psc/>"), { url = "https://x.example/c.json" }, dir .. "/x"))
    end)

    it("falls back to the MP3's own chapters", function()
        local dir = fresh_dir()
        write(dir .. "/ep.mp3", Builder.tag{ chapters = { { start = 0, title = "Only" } } } .. ("\0"):rep(100))
        local path = Chapters.for_download(fake_fetch(nil, "HTTP 500"), { url = "https://x.example/c.json" },
            dir .. "/ep.mp3", dir .. "/ep")
        assert_.equal("Only", Chapters.load(path)[1].title)
        write(dir .. "/plain.mp3", ("\0"):rep(100))
        assert_.nil_(Chapters.for_download(fake_fetch(""), nil, dir .. "/plain.mp3", dir .. "/plain"))
    end)

    it("come with a queued download", function()
        local dir = fresh_dir()
        local fetch = { calls = {} }
        function fetch.download(_self, url, path)
            fetch.calls[#fetch.calls + 1] = url
            write(path, url:find("%.json$") and JSON or "audio")
            return 5
        end
        local result = require("queue").download({
            url = "https://x.example/1.mp3", path = dir .. "/ep.mp3", download_dir = dir,
            chapters = { url = "https://x.example/c.json" }, transcript_stem = dir .. "/ep",
        }, fetch)
        assert_.equal(dir .. "/ep.chapters.json", result.chapters_path)
        assert_.equal("https://x.example/c.json", fetch.calls[2])
        assert_.len(4, Chapters.load(result.chapters_path))
    end)

    it("refuses a kept file grown too large", function()
        local dir = fresh_dir()
        write(dir .. "/big.json", ("x"):rep(Chapters.MAX_BYTES + 1))
        local list, err = Chapters.load(dir .. "/big.json")
        assert_.nil_(list)
        assert_.equal("chapters too large", err)
    end)

    it("deletes the chapters along with the download", function()
        local dir = fresh_dir()
        local library = Library.new{ path = dir .. "/library.lua", download_dir = dir .. "/episodes" }
        os.execute("mkdir -p '" .. dir .. "/episodes'")
        local episode = { guid = "g", feed_url = "https://x.example/feed", url = "https://x.example/1.mp3" }
        local audio = library:episode_path(episode)
        write(audio, "")
        library:mark_downloaded(episode, audio, 0)
        assert_.equal(audio, library:download_path(episode))
        local path = Chapters.fetch(fake_fetch(JSON), { url = "https://x.example/c.json" },
            library:transcript_stem(episode))
        library:mark_chapters(episode, path)
        assert_.equal(path, library:chapters_path(episode))
        library:forget_download(episode)
        assert_.nil_(read(path))
        assert_.nil_(library:chapters_path(episode))
        assert_.nil_(library:download_path(episode))
    end)

    it("never deletes a chapters file the library says lives elsewhere", function()
        local dir = fresh_dir()
        local library = Library.new{ path = dir .. "/library.lua", download_dir = dir .. "/episodes" }
        local outside = dir .. "/precious.json"
        write(outside, "{}")
        local episode = { guid = "g", feed_url = "https://x.example/feed", url = "https://x.example/1.mp3" }
        library:mark_downloaded(episode, dir .. "/episodes/x.mp3", 0)
        library:mark_chapters(episode, outside)
        library:forget_download(episode)
        assert_.equal("{}", read(outside))
    end)
end)

local Library = require("library")
local Parser = require("feed.parser")
local Transcript = require("feed.transcript")

local TEMP_ROOT = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-transcript-spec-" .. tostring(os.time())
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

--- A fetch whose download writes `body` (or fails with `err`).
local function fake_fetch(body, err)
    local fetch = { calls = {} }
    function fetch.download(_self, url, path, opts)
        fetch.calls[#fetch.calls + 1] = { url = url, path = path, opts = opts }
        if err then return 0, err end
        local handle = assert(io.open(path, "wb"))
        handle:write(body)
        handle:close()
        return #body
    end
    return fetch
end

local SRT = "1\r\n00:00:01,000 --> 00:00:04,500\r\nHello <i>there</i>\r\nsecond line\r\n\r\n" ..
    "2\r\n00:00:05,000 --> 00:00:07,000\r\nTom &amp; Jerry\r\n\r\n"

local VTT = [[WEBVTT Kind: captions

NOTE this is a comment
with two lines

STYLE
::cue { color: red }

intro
00:01.000 --> 00:04.000 align:start position:10%
<v Alice>Hi, I'm Alice.</v>

00:00:05.000 --> 00:00:08.000
<v.loud Bob Smith>And I'm Bob.
]]

describe("Transcript.kind and choose", function()
    it("reads the MIME type, then the extension", function()
        assert_.equal("srt", Transcript.kind("application/x-subrip"))
        assert_.equal("srt", Transcript.kind("application/srt; charset=utf-8"))
        assert_.equal("vtt", Transcript.kind("TEXT/VTT"))
        assert_.equal("html", Transcript.kind("text/html"))
        assert_.equal("json", Transcript.kind("application/json"))
        assert_.equal("vtt", Transcript.kind(nil, "https://x.example/t.VTT?sig=1"))
        assert_.equal("srt", Transcript.kind("application/octet-stream", "https://x.example/a.srt"))
        assert_.nil_(Transcript.kind("application/pdf", "https://x.example/a.pdf"))
    end)

    it("prefers SRT/VTT, then HTML, then JSON", function()
        local chosen = Transcript.choose({
            { url = "https://x.example/t.json", type = "application/json" },
            { url = "https://x.example/t.html", type = "text/html" },
            { url = "https://x.example/t.vtt", type = "text/vtt", language = "en" },
            { url = "https://x.example/t.srt", type = "application/srt" },
        })
        assert_.equal("https://x.example/t.vtt", chosen.url)
        assert_.equal("vtt", chosen.kind)
        assert_.equal("en", chosen.language)
        assert_.equal("html", Transcript.choose({
            { url = "https://x.example/t.json", type = "application/json" },
            { url = "https://x.example/t.html", type = "text/html" },
        }).kind)
    end)

    it("ignores candidates it cannot use", function()
        assert_.nil_(Transcript.choose({
            { url = "ftp://x.example/t.srt", type = "application/srt" },
            { url = "https://x.example/t.pdf", type = "application/pdf" },
            { type = "text/vtt" },
        }))
        assert_.nil_(Transcript.choose(nil))
    end)
end)

describe("Transcript.parse captions", function()
    it("reads SRT, with CRLF, tags and entities", function()
        local parsed = Transcript.parse(SRT, "srt")
        assert_.len(2, parsed.cues)
        assert_.equal(1, parsed.cues[1].start)
        assert_.equal(4.5, parsed.cues[1].stop)
        assert_.equal("Hello there second line", parsed.cues[1].text)
        assert_.equal("Tom & Jerry", parsed.cues[2].text)
    end)

    it("reads WebVTT, skipping header, notes, styles and identifiers", function()
        local parsed = Transcript.parse(VTT, "vtt")
        assert_.len(2, parsed.cues)
        assert_.equal("Alice: Hi, I'm Alice.", parsed.cues[1].text)
        assert_.equal("Bob Smith: And I'm Bob.", parsed.cues[2].text)
        assert_.equal(5, parsed.cues[2].start)
    end)

    it("strips a byte order mark", function()
        assert_.len(2, Transcript.parse("\239\187\191" .. SRT, "srt").cues)
    end)

    it("drops cues with impossible times and keeps the rest", function()
        local parsed = Transcript.parse(table.concat({
            "00:00:01,000 --> 00:00:02,000", "ok", "",
            "00:99:01,000 --> 00:00:02,000", "bad seconds field is fine, minutes too", "",
            "00:00:61,000 --> 00:01:02,000", "bad", "",
            "nan --> inf", "bad", "",
            "999:00:00,000 --> 999:00:01,000", "past a hundred hours", "",
        }, "\n"), "srt")
        assert_.len(2, parsed.cues)
        assert_.equal("ok", parsed.cues[1].text)
    end)

    it("sorts cues that arrive out of order", function()
        local parsed = Transcript.parse("00:00:09.000 --> 00:00:10.000\nlate\n\n" ..
            "00:00:01.000 --> 00:00:02.000\nearly\n", "vtt")
        assert_.equal("early", parsed.cues[1].text)
    end)

    it("removes a cue number that lost its blank line", function()
        local parsed = Transcript.parse("1\n00:00:01,000 --> 00:00:02,000\nOne\n2\n" ..
            "00:00:03,000 --> 00:00:04,000\nTwo\n", "srt")
        assert_.equal("One", parsed.cues[1].text)
    end)

    it("caps the number of cues and the length of each", function()
        local saved = Transcript.MAX_CUES
        Transcript.MAX_CUES = 10
        local parts = {}
        for index = 1, 50 do
            parts[#parts + 1] = string.format("00:00:%02d.000 --> 00:00:%02d.500\n%s\n", index, index,
                index == 1 and string.rep("\195\169", 2000) or "x")
        end
        local parsed = Transcript.parse(table.concat(parts, "\n"), "vtt")
        Transcript.MAX_CUES = saved
        assert_.len(10, parsed.cues)
        assert_.truthy(#parsed.cues[1].text <= Transcript.MAX_CUE_BYTES + 3)
        assert_.equal(parsed.cues[1].text, require("feed.xml").valid_utf8(parsed.cues[1].text))
    end)

    it("refuses a transcript over the size cap", function()
        local saved = Transcript.MAX_BYTES
        Transcript.MAX_BYTES = 10
        local parsed, err = Transcript.parse(SRT, "srt")
        Transcript.MAX_BYTES = saved
        assert_.nil_(parsed)
        assert_.contains(err, "too large")
    end)
end)

describe("Transcript.parse HTML, JSON and text", function()
    it("keeps the timings of a Podcasting 2.0 HTML transcript", function()
        local parsed = Transcript.parse([[<html><body>
            <cite>Alice:</cite><time>0:00</time><p>Welcome <b>back</b>.</p>
            <cite>Bob:</cite><time>01:02:03</time><p>Thanks &amp; hi.</p>
        </body></html>]], "html")
        assert_.len(2, parsed.cues)
        assert_.equal("Alice: Welcome back.", parsed.cues[1].text)
        assert_.equal(3723, parsed.cues[2].start)
    end)

    it("reads other HTML as text", function()
        local parsed = Transcript.parse("<div><p>First &mdash; para.</p><p>Second<br>line</p></div>", "html")
        assert_.nil_(parsed.cues)
        assert_.equal("First \226\128\148 para.\n\nSecond\nline", parsed.text)
    end)

    it("merges word-level JSON segments into cues", function()
        local parsed = Transcript.parse([[{"version":"1.0.0","segments":[
            {"speaker":"Alice","startTime":0.5,"endTime":0.9,"body":"Hello"},
            {"speaker":"Alice","startTime":0.9,"endTime":1.2,"body":"world."},
            {"speaker":"Alice","startTime":1.3,"endTime":1.5,"body":"Next"},
            {"speaker":"Bob","startTime":1.6,"endTime":2.0,"body":"Hié 😀"},
            {"startTime":"x","body":"no time"},
            {"speaker":"Bob","startTime":9.0,"endTime":9.5,"body":"Later"}
        ]}]], "json")
        assert_.len(4, parsed.cues)
        assert_.equal("Alice: Hello world.", parsed.cues[1].text)
        assert_.equal(0.5, parsed.cues[1].start)
        assert_.equal(1.2, parsed.cues[1].stop)
        assert_.equal("Alice: Next", parsed.cues[2].text)
        assert_.equal("Bob: Hi\195\169 \240\159\152\128", parsed.cues[3].text)
        assert_.equal("Bob: Later", parsed.cues[4].text)
    end)

    it("rejects JSON that is not a transcript", function()
        assert_.nil_((Transcript.parse('{"segments": 5}', "json")))
        assert_.nil_((Transcript.parse("{", "json")))
        assert_.nil_((Transcript.parse(string.rep("[", 100) .. string.rep("]", 100), "json")))
    end)

    it("reads plain text, collapsing runs of blank lines", function()
        local parsed = Transcript.parse("Line one\r\n\r\n\r\n\r\nLine\0two  \n", "text")
        assert_.equal("Line one\n\nLine two", parsed.text)
    end)

    it("goes by the content when the declared kind is wrong", function()
        assert_.len(2, Transcript.parse(SRT, "text").cues)
        assert_.len(2, Transcript.parse(VTT, "json").cues)
        assert_.len(2, Transcript.parse(VTT, nil).cues)
    end)
end)

describe("Transcript.decode_json", function()
    it("decodes the usual values and escapes", function()
        local value = Transcript.decode_json(' {"a": [1, -2.5e1, true, false, null, "x\\n\\"\\u0041"]} ')
        assert_.equal(1, value.a[1])
        assert_.equal(-25, value.a[2])
        assert_.equal(true, value.a[3])
        assert_.equal("x\n\"A", value.a[5])
    end)

    it("fails cleanly on malformed input", function()
        for _, bad in ipairs({ "", "{", '{"a"}', '{"a":1,}', "[1 2]", '"\\x"', '"a\1"', "nan",
            "1e999", '{"a":1} x', '"\\ud800"' }) do
            local ok, value = pcall(Transcript.decode_json, bad)
            assert_.truthy(ok, "raised on " .. bad)
            if bad == '"\\ud800"' then
                assert_.equal("\239\191\189", value)
            else
                assert_.nil_(value, "accepted " .. bad)
            end
        end
    end)
end)

describe("Transcript display", function()
    it("finds the cue at a position, holding through gaps", function()
        local cues = Transcript.parse(SRT, "srt").cues
        assert_.nil_(Transcript.cue_at(cues, 0.5))
        assert_.equal(1, Transcript.cue_at(cues, 1))
        assert_.equal(1, Transcript.cue_at(cues, 4.8))
        assert_.equal(2, Transcript.cue_at(cues, 600))
        assert_.nil_(Transcript.cue_at(cues, 0 / 0))
        assert_.nil_(Transcript.cue_at({}, 3))
    end)

    it("joins cues into timed paragraphs", function()
        local text = Transcript.display_text(Transcript.parse(VTT, "vtt"))
        assert_.equal("[0:01] Alice: Hi, I'm Alice.\n\n[0:05] Bob Smith: And I'm Bob.", text)
    end)

    it("cuts a transcript too long to show whole", function()
        local saved = Transcript.MAX_DISPLAY_BYTES
        Transcript.MAX_DISPLAY_BYTES = 20
        local text = Transcript.display_text({ text = string.rep("word ", 100) })
        Transcript.MAX_DISPLAY_BYTES = saved
        assert_.contains(text, "cut short")
    end)

    it("round-trips through the WebVTT it keeps", function()
        local parsed = Transcript.parse(VTT, "vtt")
        local body, extension = Transcript.serialize(parsed)
        assert_.equal("vtt", extension)
        local again = Transcript.parse(body, "vtt")
        assert_.len(#parsed.cues, again.cues)
        for index, cue in ipairs(parsed.cues) do
            assert_.equal(cue.text, again.cues[index].text)
            assert_.equal(cue.start, again.cues[index].start)
        end
        local _, plain = Transcript.serialize({ text = "x" })
        assert_.equal("txt", plain)
    end)
end)

describe("Transcript.fetch", function()
    it("keeps a timed transcript as WebVTT beside the audio", function()
        local dir = fresh_dir()
        local fetch = fake_fetch(SRT)
        local path = Transcript.fetch(fetch, { url = "https://x.example/t.srt", kind = "srt" }, dir .. "/ep")
        assert_.equal(dir .. "/ep.vtt", path)
        assert_.contains(read(path), "WEBVTT")
        assert_.equal(Transcript.MAX_BYTES, fetch.calls[1].opts.max_bytes)
        assert_.nil_(read(dir .. "/ep.transcript.part"))
        assert_.len(2, Transcript.load(path).cues)
    end)

    it("keeps an untimed one as text, and replaces a stale timed copy", function()
        local dir = fresh_dir()
        Transcript.fetch(fake_fetch(SRT), { url = "https://x.example/t.srt", kind = "srt" }, dir .. "/ep")
        local path = Transcript.fetch(fake_fetch("<p>Just text</p>"),
            { url = "https://x.example/t.html", kind = "html" }, dir .. "/ep")
        assert_.equal(dir .. "/ep.txt", path)
        assert_.equal("Just text", Transcript.load(path).text)
        assert_.nil_(read(dir .. "/ep.vtt"))
    end)

    it("reports a failed download or an unreadable transcript", function()
        local dir = fresh_dir()
        local path, err = Transcript.fetch(fake_fetch(nil, "file too large"),
            { url = "https://x.example/t.srt", kind = "srt" }, dir .. "/ep")
        assert_.nil_(path)
        assert_.equal("file too large", err)
        path = Transcript.fetch(fake_fetch("{not json"), { url = "https://x.example/t.json", kind = "json" },
            dir .. "/ep")
        assert_.nil_(path)
    end)
end)

describe("Transcripts in feeds and the library", function()
    it("parses <podcast:transcript> and picks the best", function()
        local feed = Parser.parse([[<rss xmlns:podcast="https://podcastindex.org/namespace/1.0"><channel>
            <title>Show</title>
            <item><title>One</title><guid>1</guid>
              <podcast:transcript url="t/1.json" type="application/json"/>
              <podcast:transcript url="https://x.example/t/1.srt" type="application/srt" language="en"/>
              <enclosure url="https://x.example/1.mp3" type="audio/mpeg"/>
            </item>
            <item><title>Two</title><guid>2</guid>
              <enclosure url="https://x.example/2.mp3" type="audio/mpeg"/>
            </item>
        </channel></rss>]], { base_url = "https://x.example/feed.xml" })
        assert_.equal("https://x.example/t/1.srt", feed.episodes[1].transcript.url)
        assert_.equal("srt", feed.episodes[1].transcript.kind)
        assert_.nil_(feed.episodes[2].transcript)
    end)

    it("is not swallowed by a description a broken feed leaves open", function()
        local feed = Parser.parse([[<rss><channel><title>S</title><item><guid>1</guid>
            <description>notes <b>bold
            <podcast:transcript url="https://x.example/t.vtt" type="text/vtt"/>
            <enclosure url="https://x.example/1.mp3" type="audio/mpeg"/>
        </item></channel></rss>]])
        assert_.equal("https://x.example/t.vtt", feed.episodes[1].transcript.url)
    end)

    it("deletes the transcript along with the download", function()
        local dir = fresh_dir()
        local library = Library.new{ path = dir .. "/library.lua", download_dir = dir .. "/episodes" }
        os.execute("mkdir -p '" .. dir .. "/episodes'")
        local episode = { guid = "g", feed_url = "https://x.example/feed", url = "https://x.example/1.mp3" }
        local audio = library:episode_path(episode)
        io.open(audio, "wb"):close()
        library:mark_downloaded(episode, audio, 0)
        assert_.equal(audio:gsub("%.mp3$", ""), library:transcript_stem(episode))
        local path = Transcript.fetch(fake_fetch(SRT), { url = "https://x.example/t.srt", kind = "srt" },
            library:transcript_stem(episode))
        library:mark_transcript(episode, path)
        assert_.equal(path, library:transcript_path(episode))
        library:forget_download(episode)
        assert_.nil_(read(path))
        assert_.nil_(library:transcript_path(episode))
    end)

    it("never deletes a transcript the library says lives elsewhere", function()
        local dir = fresh_dir()
        local library = Library.new{ path = dir .. "/library.lua", download_dir = dir .. "/episodes" }
        local outside = dir .. "/keep.txt"
        io.open(outside, "wb"):close()
        local episode = { guid = "g", feed_url = "https://x.example/feed" }
        library:mark_transcript(episode, outside)
        library:forget_download(episode)
        assert_.truthy(read(outside))
    end)
end)

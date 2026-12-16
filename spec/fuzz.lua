--[[--
Seeded property fuzzing for everything that reads data a publisher, another
app or a hand-edited file wrote.

  xml        the pull parser: never raises, always terminates
  feed       RSS/Atom through the parser: episodes always carry what the UI and
             the downloader rely on, and numbers are finite
  opml       OPML import: only http(s) feed URLs, clean titles, no duplicates,
             and export then import gives the same list back
  transcript SRT, WebVTT, HTML, JSON and text transcripts, declared as the
             right kind or the wrong one: cues are sorted, timed sanely,
             bounded and clean, and survive the WebVTT this plugin keeps
  chapters   the JSON chapters format, and ID3v2 CHAP/CTOC tags built at
             random (v2.3 and v2.4, every text encoding, unsynchronisation,
             extended headers, big frames to skip) then mutated as bytes:
             chapters are sorted, unique, bounded and clean, survive the JSON
             this plugin keeps, and an ID3 read stays within its byte budget
  retention  random libraries (corrupt values, paths outside the download
             folder, shared files, a playing episode) through a sweep: nothing
             outside the folder is removed, the playing episode survives, a
             partly played one goes only as the oldest past the cap, and a
             second sweep deletes nothing more
  queue      corrupt saved queues, as Lua values and as mutated library text,
             through loading and random operations (add, move, cancel, fail,
             retry): entries stay well formed, unique, within the caps, with
             "failed" exactly when the count reached the cap, and the queue
             reads back from the library file unchanged
  scrub      the now-playing scrubber: typed times (mutated clock times,
             minutes and percentages) and taps at any fraction, against odd
             durations and chapter lists: positions are finite, inside the
             episode and never its very end, a snap lands on a chapter start
             near the tap, and chapter marks are sorted, inside and capped
  speed      playback speed: typed rates (mutated "1.5x", "150%"...), saved
             speeds of any Lua value per show and as the default, through
             random changes, redirects and a save and reload (some mutated as
             text), and the media/wall-time arithmetic, including a poll loop
             at random rates with pauses, seeks and junk positions: a rate is
             always a 0.05 step in [0.8, 2], a label reads back as its rate,
             nothing ever raises, and the saved position is never a zero, a
             junk value, or more than 15 s of the episode behind
  sleep      the sleep timer's state over random sequences on a fake clock
             and player: N minutes (and junk durations), end of chapter
             (random and junk chapter lists, lengths) and end of episode;
             pauses, resumes, speed changes, seeks anywhere, hand-set
             volumes, junk positions, ticks a second or a background
             interval apart. Never raises; time left is finite, never
             negative, and nil exactly when off; minutes count wall time
             played and never paused time, and fire exactly when that runs
             out; a chapter or episode timer fires only at or past its stop,
             which is always a chapter start or the episode's end; the fade
             never raises the volume, and cancelling puts it back
  search     podcast-directory answers (iTunes Search API JSON) mutated and
             built at random with odd field types, and search terms of any
             bytes: never raises, only clean http(s) feed URLs a subscription
             accepts, one result per feed, clean bounded titles, whole
             episode counts, and a search URL that carries the term intact
  abs        Audiobookshelf API replies (sign-in, libraries, shows, a show's
             episodes) mutated and built at random with odd field types,
             typed server addresses, and corrupt account files: never
             raises; ids are plain, titles clean and bounded, numbers whole
             and finite, every episode URL is on the server's API (so the
             token may go with it) and its download URL beside it, episodes
             are newest first and listed once, tokens are well formed or
             absent, an address normalizes to itself and is http only on
             the local network
  abs_books  Audiobookshelf book items and book lists, mutated and built at
             random (files of any length or none, odd inos and extensions,
             chapters anywhere): every file is on the server's API with its
             download beside it, the files add up to the book's length and a
             place maps to a file and back, chapters are in order and inside
             the book, the queue keeps every file, names are clean
  abs_progress Audiobookshelf progress lists, and a corrupt saved queue of
             places to send, put through notes, pulls and flush results in
             any order: places are well formed and this show's, never past
             the end, the queue is within its cap, oldest first, one entry
             per episode, and the same after a save and reload
  guids      feeds whose guids repeat, mutated now and then: every episode's
             guid is unique, and a capped parse names its episodes as the
             full one does
  dates      mutated dates and durations: whole, finite and in range or nil,
             and a duration reads back from how it is shown
  redirects  random queues, up next lists and episode state through random
             permanent redirects: nothing is left under a moved URL, nothing
             is listed twice, and episode tables from before still work
  autorefresh mutated feeds and corrupt saved state (seen markers, new-episode
             lists) through a refresh: lists stay within the per-show cap,
             hold only well-formed episodes of subscribed shows, never repeat
             one, survive a save and reload, and a second identical refresh
             finds nothing new

Inputs are seed documents put through random mutations (splices of XML
fragments, entities, quotes, stray brackets, byte order marks, invalid UTF-8,
truncation), and now and then one token repeated thousands of times, which is
what finds quadratic scans. Every case must also finish in under half a second.

Every case is a pure function of (target, seed, index), so a failure prints the
exact command that replays it. A short fixed slice runs in `just test`
(spec/fuzz_spec.lua); `just fuzz` runs as long as you like:

    luajit tools/fuzz.lua [iterations] [seed] [target]
]]

local AbsAccount = require("abs.account")
local AbsClient = require("abs.client")
local AbsJson = require("abs.json")
local AbsProgress = require("abs.progress")
local AutoRefresh = require("autorefresh")
local Builder = require("id3_builder")
local Chapters = require("feed.chapters")
local Directory = require("net.directory")
local Id3 = require("feed.id3")
local Library = require("library")
local Queue = require("queue")
local Opml = require("feed.opml")
local Parser = require("feed.parser")
local Retention = require("retention")
local Scrub = require("scrub")
local SleepTimer = require("sleeptimer")
local Speed = require("speed")
local Player = require("koaudio.player")
local Transcript = require("feed.transcript")
local UpNext = require("upnext")
local Xml = require("feed.xml")

local bit = require("bit")

local Fuzz = {}

--- xorshift32 over doubles: a seed replays the same case on every LuaJIT
-- build, whatever math.random is underneath.
local function rng(seed)
    local state = bit.tobit(seed)
    if state == 0 then state = 0x2545F491 end
    local r = {}
    function r.next()
        state = bit.bxor(state, bit.lshift(state, 13))
        state = bit.bxor(state, bit.rshift(state, 17))
        state = bit.bxor(state, bit.lshift(state, 5))
        return (state % 4294967296) / 4294967296
    end
    function r.int(low, high) return low + math.floor(r.next() * (high - low + 1)) end
    function r.pick(list) return list[r.int(1, #list)] end
    function r.chance(p) return r.next() < p end
    return r
end

Fuzz.rng = rng

local function case_seed(target, seed, index)
    local hash = 5381
    local key = target .. ":" .. seed .. ":" .. index
    for position = 1, #key do
        hash = bit.tobit(hash * 33 + key:byte(position))
    end
    return hash
end

--- Fragments spliced into documents: the shapes that broke parsers before.
local TOKENS = {
    "<", ">", "/>", "</", "<!--", "-->", "<![CDATA[", "]]>", "<?xml?>", "<!DOCTYPE x>",
    '"', "'", "=", '="', "='", " ", "\n", "\r\n", "\t", "&", ";", "&amp;", "&lt;", "&#",
    "&#x", "&#1e5;", "&#0x41;", "&#xD800;", "&#1114112;", "&#65;", "&nbsp;", "&bogus;",
    "\239\187\191", "\255\254", "\254\255", "\0", "\128", "\192\128", "\237\160\128",
    "\244\144\128\128", "\195\169", "\226\128\148", "nan", "inf", "-1", "1e999", "0x10",
    "99999999999999999999", ":", "../", "/", "?", "#", "%", "\\", "http://", "https://",
    "feed://", "javascript:", "file:///", "<br>", "<p>", "</p>", "<div>", "</div>",
    "<item>", "</item>", "<entry>", "</entry>", "<outline>", "</outline>", "<outline ",
    "<opml>", "<body>", "<head>", "<title>", "</title>", "xml:base=",
    'xmlUrl="', 'url="', 'type="rss"', 'type="link"', 'text="', "xmlurl", "XMLURL",
    "-->", " --> ", "WEBVTT", "NOTE ", "STYLE", "<v ", "<v.a b>", "</v>", "00:00:01,000",
    "00:00:01.000", "99:59:59.999", "1:2", "61", "\\n", "\\u", "\\ud83d", "\\u0000", "{", "}",
    "[", "]", ",", '"startTime":', '"endTime":', '"body":', '"speaker":', '"segments":',
    "<cite>", "</cite>", "<time>", "</time>", "<p>", "1e308", "-0", "0.0001",
}

--- `light` leaves out the rare huge repeat: for targets whose parsers the
-- other targets already time, and which would otherwise spend their budget
-- re-parsing.
local function mutate(r, document, light)
    local operations = r.int(1, 6)
    for _ = 1, operations do
        local length = #document
        local at = r.int(1, length + 1)
        local choice = r.int(1, 10)
        if choice <= 4 then
            document = document:sub(1, at - 1) .. r.pick(TOKENS) .. document:sub(at)
        elseif choice == 5 and length > 0 then
            local stop = math.min(length, at + r.int(0, 40))
            document = document:sub(1, at - 1) .. document:sub(stop + 1)
        elseif choice == 6 and length > 0 then
            local stop = math.min(length, at + r.int(0, 80))
            document = document:sub(1, stop) .. document:sub(at, stop) .. document:sub(stop + 1)
        elseif choice == 7 and length > 0 then
            document = document:sub(1, r.int(0, length))
        elseif choice == 8 and length > 0 then
            local byte = string.char(r.int(0, 255))
            document = document:sub(1, at - 1) .. byte .. document:sub(at + 1)
        elseif choice == 9 then
            -- Rare and large: one token many times over, for quadratic scans.
            if r.chance(0.15) and not light then
                local token = r.pick(TOKENS)
                document = document:sub(1, at - 1) .. token:rep(r.int(2000, 20000)) ..
                    document:sub(at)
            end
        else
            document = document:sub(1, at - 1) .. r.pick(TOKENS) .. r.pick(TOKENS) ..
                document:sub(at)
        end
    end
    return document
end

Fuzz.mutate = mutate

local FEED_SEEDS = {
    [==[<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
<channel><title>Show &amp; Tell</title><link>https://x.example/</link>
<description><![CDATA[<p>About <b>things</b></p>]]></description>
<itunes:image href="art.png"/><image><url>/old.png</url></image>
<item><title>Ep <em>one</em></title><guid isPermaLink="false">g-1</guid>
<pubDate>Tue, 15 Jan 2026 04:47:54 +0000</pubDate>
<itunes:duration>1:02:03</itunes:duration><itunes:episode>7</itunes:episode>
<description>Notes &mdash; <a href="x">link</a><br>more</description>
<enclosure url="ep1.mp3" type="audio/mpeg" length="29360128"/>
<podcast:chapters url="ch/1.json" type="application/json+chapters"/></item>
<item><title>Two</title><guid>g-2</guid><media:content url="http://x.example/2.m4a" fileSize="9"/>
<content:encoded><![CDATA[<p>Rich</p>]]></content:encoded></item>
</channel></rss>]==],
    [==[<feed xmlns="http://www.w3.org/2005/Atom" xml:base="https://x.example/a/">
<title type="xhtml"><div>Atom <b>show</b></div></title>
<entry><id>urn:1</id><title>Entry</title><updated>2026-01-15T04:47:54Z</updated>
<link rel="enclosure" type="audio/mpeg" href="../e1.mp3" length="10"/>
<content type="xhtml"><div><p>Para</p><p>Two</p></div></content></entry>
</feed>]==],
}

local OPML_SEEDS = {
    [==[<?xml version="1.0" encoding="UTF-8"?>
<opml version="2.0"><head><title>Subs</title></head><body>
<outline text="feeds"><outline type="rss" text="A &amp; B" xmlUrl="https://a.example/feed?x=1&amp;y=2"/>
<outline text="News"><outline type="rss" text="Two" title="Second" xmlUrl="feed://b.example/rss"/></outline>
<outline type="link" text="page" url="http://c.example/"/>
<outline text="dup" xmlUrl="http://A.example/feed?x=1&amp;y=2"/></outline>
<outline text="by url" url="itpc://d.example/f"/>
</body></opml>]==],
    '\239\187\191<opml><body><outline text="Caf\195\169 &#8217;" XMLURL="https://e.example/f"/></body></opml>',
    '<?xml version="1.0" encoding="ISO-8859-1"?><opml><body>' ..
        '<outline text="Caf\233" xmlUrl="http://f.example/f"></outline></body></opml>',
}

local TRANSCRIPT_SEEDS = {
    { "srt", "1\r\n00:00:01,000 --> 00:00:04,500\r\nHello <i>there</i>\r\n\r\n" ..
        "2\n00:00:05,000 --> 00:00:07,000\nTom &amp; Jerry\n\n" },
    { "vtt", "WEBVTT\n\nNOTE hi\n\nid\n00:01.000 --> 00:04.000 align:start\n<v Alice>Hi.</v>\n\n" ..
        "00:00:05.000 --> 00:00:08.000\n<v.loud Bob>Yes &lt;3\n" },
    { "html", "<html><body><cite>Alice:</cite><time>0:00</time><p>Welcome <b>back</b>.</p>" ..
        "<cite>Bob:</cite><time>01:02:03</time><p>Thanks</p></body></html>" },
    { "html", "<div><p>Para &mdash; one.</p><p>Two<br>lines</p></div>" },
    { "json", '{"version":"1.0.0","segments":[{"speaker":"A","startTime":0.5,"endTime":0.9,' ..
        '"body":"Hello"},{"speaker":"A","startTime":0.9,"endTime":1.2,"body":"world."},' ..
        '{"speaker":"B","startTime":1.6,"endTime":2.0,"body":"Hi\\u00e9 \\ud83d\\ude00"}]}' },
    { "text", "Plain transcript.\r\n\r\nSecond paragraph." },
}

local function finite(value)
    return value == nil or (type(value) == "number" and value == value
        and value ~= math.huge and value ~= -math.huge)
end

local function check(condition, message)
    if not condition then error(message, 0) end
end

local targets = {}

function targets.xml(r)
    local seeds = r.chance(0.5) and FEED_SEEDS or OPML_SEEDS
    local document = mutate(r, r.pick(seeds))
    local count = 0
    for event in Xml.events(document) do
        count = count + 1
        check(event.type == "open" or event.type == "close" or event.type == "text",
            "unknown event type " .. tostring(event.type))
        if event.type == "text" then check(type(event.text) == "string", "text without text") end
        check(count <= #document * 2 + 2, "more events than the document has bytes")
    end
end

function targets.feed(r)
    local document = mutate(r, r.pick(FEED_SEEDS))
    local feed = Parser.parse(document, {
        base_url = "https://x.example/feed.xml",
        max_episodes = r.chance(0.3) and r.int(1, 3) or nil,
        now = 1800000000,
    })
    if not feed then return end
    check(type(feed.channel.title) == "string", "channel without a title")
    for _, episode in ipairs(feed.episodes) do
        check(type(episode.url) == "string" and episode.url ~= "", "episode without audio")
        check(type(episode.title) == "string", "episode without a title")
        check(type(episode.guid) == "string", "episode without a guid")
        for _, field in ipairs({ "size", "duration", "published", "episode_number", "season" }) do
            check(finite(episode[field]), field .. " is not finite: " .. tostring(episode[field]))
        end
        check(not episode.published or episode.published <= 1800000000, "a future date survived")
        if episode.chapters then
            check(episode.chapters.url:match("^https?://[^/%s]"), "chapters at " .. episode.chapters.url)
            local slim = Library.slim_episode(episode, "https://x.example/feed.xml")
            check(not slim or slim.chapters, "slimming lost chapters")
        end
    end
end

function targets.opml(r)
    local document
    if r.chance(0.3) then
        -- Generated rather than mutated: many outlines with random attributes.
        local parts = { "<opml><body>" }
        for _ = 1, r.int(0, 30) do
            local attrs = {}
            for _ = 1, r.int(0, 4) do
                attrs[#attrs + 1] = string.format('%s="%s%s%s"',
                    r.pick({ "text", "title", "xmlUrl", "url", "type", "XMLURL" }),
                    r.pick({ "", "http://", "https://", "feed://", "feed:https://", "itpc://" }),
                    r.pick({ "a.example", "A.EXAMPLE", "a.example:443", "b.example", "x y" }),
                    r.pick({ "/f", "/f#x", "/g?a=1&amp;b=2", "", "/\195\169", " > " }))
            end
            parts[#parts + 1] = "<outline " .. table.concat(attrs, " ") ..
                (r.chance(0.5) and "/>" or ">")
        end
        parts[#parts + 1] = "</body></opml>"
        document = mutate(r, table.concat(parts))
    else
        document = mutate(r, r.pick(OPML_SEEDS))
    end
    local result = Opml.parse(document)
    if not result then return end

    local keys = {}
    for _, feed in ipairs(result.feeds) do
        check(feed.url:match("^https?://[^/?#]+") ~= nil, "not an http URL: " .. feed.url)
        check(not feed.url:find("[%c%s]"), "whitespace or control in URL: " .. feed.url)
        local key = Opml.feed_key(feed.url)
        check(not keys[key], "duplicate feed: " .. feed.url)
        keys[key] = true
        if feed.title then
            check(#feed.title <= 300, "title too long")
            check(not feed.title:find("%c"), "control character in title")
            check(Opml.valid_utf8(feed.title) == feed.title, "invalid UTF-8 in title")
        end
    end

    -- Export then import gives the same list back.
    local subscriptions = {}
    for index, feed in ipairs(result.feeds) do
        subscriptions[index] = { url = feed.url, title = feed.title or feed.url }
    end
    local again = Opml.parse(Opml.serialize(subscriptions, { now = 0 }))
    check(again and #again.feeds == #result.feeds, "export lost feeds")
    for index, feed in ipairs(again.feeds) do
        check(feed.url == subscriptions[index].url, "export changed a URL: " .. feed.url)
        -- Import caps a title at 300 bytes; a subscription named after a
        -- long URL comes back shortened, and otherwise unchanged.
        local title = subscriptions[index].title
        check(feed.title == title or (#title > 300 and title:sub(1, #feed.title) == feed.title),
            "export changed a title")
    end

    -- Importing twice adds nothing the second time.
    local library = setmetatable({ data = { subscriptions = {}, episode_state = {},
        episodes_by_feed = {} } }, Library)
    local added = Opml.import(library, result.feeds)
    check(added == #result.feeds, "import skipped a new feed")
    check(Opml.import(library, result.feeds) == 0, "second import added feeds")
end

function targets.transcript(r)
    local seed = r.pick(TRANSCRIPT_SEEDS)
    local document = mutate(r, seed[2])
    local kind = r.chance(0.7) and seed[1] or r.pick({ "srt", "vtt", "html", "json", "text", nil })
    if r.chance(0.2) then Transcript.decode_json(document) end
    local parsed = Transcript.parse(document, kind)
    if not parsed then return end
    local function clean_text(text, limit)
        check(type(text) == "string" and text ~= "", "empty text")
        check(#text <= limit, "text over its cap: " .. #text)
        check(Xml.valid_utf8(text) == text, "invalid UTF-8")
    end
    if parsed.cues then
        check(#parsed.cues > 0 and #parsed.cues <= Transcript.MAX_CUES, "cue count out of bounds")
        local previous = -1
        for _, cue in ipairs(parsed.cues) do
            check(finite(cue.start) and cue.start >= 0 and cue.start < 360000, "bad start " .. tostring(cue.start))
            check(finite(cue.stop) and cue.stop >= cue.start, "bad stop " .. tostring(cue.stop))
            check(cue.start >= previous, "cues out of order")
            previous = cue.start
            clean_text(cue.text, Transcript.MAX_CUE_BYTES + 3)
            check(not cue.text:find("%c"), "control character in a cue")
        end
        -- What is kept on the device reads back the same.
        local body = Transcript.serialize(parsed)
        local again = Transcript.parse(body, "vtt")
        check(again and again.cues and #again.cues == #parsed.cues, "kept WebVTT lost cues")
        for index, cue in ipairs(again.cues) do
            check(cue.text == parsed.cues[index].text, "kept WebVTT changed a cue's text")
            check(math.abs(cue.start - parsed.cues[index].start) < 0.002, "kept WebVTT moved a cue")
        end
        local probe = r.next() * (previous + 10)
        local index = Transcript.cue_at(parsed.cues, probe)
        check(index == nil or parsed.cues[index].start <= probe, "cue_at went past the position")
        check(index == nil or index == #parsed.cues or parsed.cues[index + 1].start > probe,
            "cue_at stopped short")
    else
        check(type(parsed.text) == "string" and parsed.text ~= "", "untimed without text")
        check(Xml.valid_utf8(parsed.text) == parsed.text, "invalid UTF-8 in text")
    end
    local display = Transcript.display_text(parsed)
    check(#display <= Transcript.MAX_DISPLAY_BYTES + 100, "display text over its cap")
    check(Xml.valid_utf8(display) == display, "invalid UTF-8 in display text")
end

local CHAPTER_SEEDS = {
    [=[{"version":"1.2.0","chapters":[{"startTime":0,"title":"Intro"},
{"startTime":62.5,"title":"The \"news\" \u00e9\ud83d\ude00","img":"https://x.example/1.jpg"},
{"startTime":30,"title":"Hidden","toc":false},{"startTime":600,"title":"Interview\nwith Ada","endTime":900},
{"startTime":1200,"location":{"name":"x","geo":"geo:0,0"}}]}]=],
    [=[{"chapters":[{"startTime":"10","title":"B"},{"startTime":10,"title":"dup"},{"startTime":-1},
{"startTime":1e400},{"title":null},[]],"waypoints":true}]=],
}

--- Checks a chapter list against what now playing relies on.
local function check_chapters(list)
    if not list then return end
    check(#list > 0 and #list <= Chapters.MAX_CHAPTERS, "chapter count out of bounds: " .. #list)
    local previous = -1
    for _, chapter in ipairs(list) do
        check(finite(chapter.start) and chapter.start >= 0 and chapter.start < 360000,
            "bad start " .. tostring(chapter.start))
        check(math.floor(chapter.start * 1000 + 0.5) > math.floor(previous * 1000 + 0.5),
            "chapters out of order or repeated")
        previous = chapter.start
        if chapter.title ~= nil then
            check(type(chapter.title) == "string" and chapter.title ~= "", "empty title")
            check(#chapter.title <= Chapters.MAX_TITLE_BYTES, "title over its cap")
            check(not chapter.title:find("%c"), "control character in a title")
            check(Xml.valid_utf8(chapter.title) == chapter.title, "invalid UTF-8 in a title")
        end
    end
    -- What is kept on the device reads back the same.
    local again = Chapters.parse_json(Chapters.serialize(list))
    check(again and #again == #list, "kept chapters lost some")
    for index, chapter in ipairs(again) do
        check(chapter.title == list[index].title, "kept chapters changed a title")
        check(math.abs(chapter.start - list[index].start) < 0.002, "kept chapters moved one")
    end
    local probe = previous / 2
    local index = Chapters.at(list, probe)
    check(index == nil or list[index].start <= probe, "at() went past the position")
    local following = Chapters.next_start(list, probe)
    check(following == nil or following > probe, "next chapter is not ahead")
    local before = Chapters.previous_start(list, probe)
    check(before == nil or before <= probe, "previous chapter is ahead")
end

function targets.chapters(r)
    if r.chance(0.4) then
        local document = mutate(r, r.pick(CHAPTER_SEEDS))
        check_chapters((Chapters.parse_json(document)))
        return
    end
    -- An ID3 tag built at random, then damaged.
    local version = r.pick({ 3, 4 })
    local list, ids = {}, {}
    for index = 1, r.int(0, 12) do
        local id = r.chance(0.9) and ("c" .. index) or r.pick({ "", ("x"):rep(300), "c1" })
        ids[#ids + 1] = id
        list[index] = {
            id = id,
            start = r.chance(0.9) and r.int(0, 7200000) or r.pick({ 0, 4294967295, 360000000 }),
            title = r.chance(0.9) and r.pick({ "Intro", "Caf\233", ("long "):rep(80), "a\0b", "" }) or nil,
            encoding = r.int(0, 3),
            picture = r.chance(0.1) and ("\255\0"):rep(r.int(1, 2000)) or nil,
        }
        if list[index].encoding ~= 0 and list[index].title then
            list[index].title = list[index].title:gsub("[\128-\255]", "e")
        end
    end
    local toc
    if r.chance(0.3) then
        toc = {}
        for _, id in ipairs(ids) do if r.chance(0.6) then toc[#toc + 1] = id end end
    elseif r.chance(0.3) then
        toc = true
    end
    local tag = Builder.tag{
        version = version, chapters = list, toc = toc,
        unsync = r.chance(0.2), extended = r.chance(0.2),
        picture = r.chance(0.2) and ("\255"):rep(r.int(1, 300000)) or nil,
        padding = r.chance(0.3) and r.int(0, 2000) or 0,
    }
    local damaged = r.chance(0.6)
    if damaged then
        -- Byte-level damage: overwrite, cut, or splice.
        for _ = 1, r.int(1, 4) do
            local at = r.int(1, math.max(1, #tag))
            local choice = r.int(1, 4)
            if choice == 1 then
                tag = tag:sub(1, at - 1) .. string.char(r.int(0, 255)) .. tag:sub(at + 1)
            elseif choice == 2 then
                tag = tag:sub(1, at)
            elseif choice == 3 then
                tag = tag:sub(1, at - 1) .. r.pick({ "\255\255\255\255", "\0\0\0\0", "CHAP", "\127\127\127\127",
                    "CTOC\0\0\0\20\0\0", "TIT2" }) .. tag:sub(at + 4)
            else
                tag = tag:sub(1, at - 1) .. tag:sub(at + r.int(1, 64))
            end
        end
    end
    local read = 0
    local result = Id3.chapters(function(offset, length)
        check(offset >= 0 and length >= 0, "read at a negative offset or length")
        read = read + length
        return tag:sub(offset + 1, offset + length)
    end)
    check(read <= Id3.MAX_TOTAL_READ + 64 * 1024, "read " .. read .. " bytes of the tag")
    check_chapters(result)
    if damaged then return end
    -- Undamaged, the tag gives exactly the chapters it was built from: those
    -- with a usable element ID that the CTOC (if any) lists.
    local listed
    if type(toc) == "table" then
        listed = {}
        for _, id in ipairs(toc) do listed[id] = true end
    end
    local raw = {}
    for _, chapter in ipairs(list) do
        if #chapter.id >= 1 and #chapter.id <= 255 and (not listed or listed[chapter.id]) then
            local title = chapter.title and chapter.title:match("^[^%z]*")
            if title and chapter.encoding == 0 then title = title:gsub("\233", "\195\169") end
            raw[#raw + 1] = { start = chapter.start / 1000, title = title }
        end
    end
    local expected = Chapters.normalize(raw)
    check((expected == nil) == (result == nil), "an intact tag gave " .. (result and #result or "no")
        .. " chapters, not " .. (expected and #expected or "none"))
    for index, chapter in ipairs(expected or {}) do
        check(result[index].start == chapter.start, "an intact tag moved a chapter")
        check(result[index].title == chapter.title, "an intact tag changed a title: "
            .. tostring(result[index].title) .. " vs " .. tostring(chapter.title))
    end
end

local DOWNLOADS = "/fuzz/podcasts"
local NASTY_PATHS = {
    "/fuzz/podcasts/../library.lua", "/fuzz/podcasts", "/fuzz/podcasts/", "/fuzz/podcastsX/a.mp3",
    "/fuzz/podcasts/./a.mp3", "/fuzz/podcasts//a.mp3", "/etc/passwd", "relative.mp3", "",
    "/fuzz/podcasts/sub/../../x", "/fuzz/podcasts/a\0b.mp3",
}
local ODD_VALUES = { 0 / 0, math.huge, -math.huge, -5, "12", "x", true, {}, 1e300 }

--- A download's time as retention ranks it: finite, else 0.
local function download_time(state)
    local time = tonumber(state.downloaded_at)
    if not time or time ~= time or time == math.huge or time == -math.huge then return 0 end
    return time
end

--- Fresh, by retention's own definition, worked out independently: never
-- started, downloaded less than FRESH_DAYS either side of now.
local function fresh(state, now)
    if state.played then return false end
    local position = tonumber(state.position)
    if position and position == position and position > 0 then return false end
    local window = Retention.FRESH_DAYS * 86400
    local time = download_time(state)
    return math.abs(time - now) < window
end

function targets.retention(r)
    local library = setmetatable({
        download_dir = DOWNLOADS .. (r.chance(0.2) and "/" or ""),
        data = { subscriptions = {}, episode_state = {}, episodes_by_feed = {} },
    }, Library)
    local now = 1800000000
    local function odd_or(value) return r.chance(0.05) and r.pick(ODD_VALUES) or value end

    local feeds = {}
    local playing, playing_path
    local shared_paths = {}
    for feed_index = 1, r.int(1, 3) do
        local url = "http://f" .. feed_index .. ".example/feed"
        feeds[feed_index] = url
        if r.chance(0.85) then library.data.subscriptions[#library.data.subscriptions + 1] = { url = url } end
        local states = {}
        library.data.episodes_by_feed[url] = states
        for episode_index = 1, r.int(0, 12) do
            local guid = "g" .. episode_index
            local path
            if r.chance(0.08) then
                path = r.pick(NASTY_PATHS)
            elseif r.chance(0.08) and #shared_paths > 0 then
                path = r.pick(shared_paths)
            elseif r.chance(0.9) then
                path = DOWNLOADS .. "/" .. feed_index .. "-" .. episode_index .. ".mp3"
                shared_paths[#shared_paths + 1] = path
            end
            local state = {
                path = path,
                size = odd_or(r.int(0, 100) * 1048576),
                -- A third within the fresh window, either side of now.
                downloaded_at = odd_or(r.chance(0.3) and (now + r.int(-9, 9) * 86400 + r.int(-3, 3))
                    or (now - r.int(0, 60) * 86400 - r.int(0, 3))),
                played = r.chance(0.4) or (r.chance(0.05) and "yes" or nil),
                played_at = r.chance(0.8) and odd_or(now - r.int(0, 30) * 86400) or nil,
                position = r.chance(0.3) and odd_or(r.int(0, 4000)) or nil,
            }
            -- Transcripts are deleted with their download, and must stay
            -- inside the folder just the same.
            if r.chance(0.3) then
                state.transcript = r.chance(0.3) and r.pick(NASTY_PATHS)
                    or (DOWNLOADS .. "/" .. feed_index .. "-" .. episode_index .. ".vtt")
            end
            if r.chance(0.3) then
                state.chapters = r.chance(0.3) and r.pick(NASTY_PATHS)
                    or (DOWNLOADS .. "/" .. feed_index .. "-" .. episode_index .. ".chapters.json")
            end
            states[guid] = state
            if path and not playing and r.chance(0.08) then
                playing = { feed_url = url, guid = guid }
                if r.chance(0.5) then playing_path = path end
            end
        end
    end
    -- Some downloads are queued again; retention must leave them alone.
    local queued = {}
    if r.chance(0.3) then
        library.data.queue = {}
        for url, states in pairs(library.data.episodes_by_feed) do
            for guid in pairs(states) do
                if r.chance(0.2) then
                    queued[url .. "\0" .. guid] = true
                    library.data.queue[#library.data.queue + 1] = {
                        feed_url = url, guid = guid, url = "https://x.example/" .. guid .. ".mp3",
                    }
                end
            end
        end
    end
    local settings = {
        enabled = r.chance(0.9),
        keep_latest = r.chance(0.1) and r.pick(ODD_VALUES) or r.int(0, 6),
        played_days = r.chance(0.2) and false or r.int(0, 14),
    }
    library:set_retention(settings)

    local before = {}
    for url, states in pairs(library.data.episodes_by_feed) do
        before[url] = {}
        for guid, state in pairs(states) do
            before[url][guid] = { path = state.path, played = state.played, position = state.position,
                downloaded_at = state.downloaded_at }
        end
    end

    local removed = {}
    local real_remove = os.remove
    os.remove = function(path) removed[#removed + 1] = path return true end
    local ok, err = pcall(function()
        local opts = { now = now, playing = playing, playing_path = playing_path }
        local result = Retention.sweep(library, opts)
        local second = Retention.sweep(library, opts)
        check(#second.deleted == 0, "a second sweep deleted more")
        return result
    end)
    os.remove = real_remove
    if not ok then error(err, 0) end

    local dir = DOWNLOADS .. "/"
    for _, path in ipairs(removed) do
        check(type(path) == "string" and path:sub(1, #dir) == dir and not path:find("/%.%.?/")
            and not path:find("//", #dir, true) and not path:find("%z"),
            "removed a file outside the download folder: " .. tostring(path))
    end

    local subscribed = {}
    for _, subscription in ipairs(library.data.subscriptions) do subscribed[subscription.url] = true end
    local keep = library:retention().keep_latest
    local grace = library:retention().played_days
    for url, states in pairs(library.data.episodes_by_feed) do
        local survivors, by_cap = {}, {}
        for guid, state in pairs(states) do
            local was = before[url][guid].path
            if state.path then survivors[#survivors + 1] = { guid = guid, state = state } end
            if was and not state.path then
                check(settings.enabled, "deleted while retention was off")
                check(not fresh(before[url][guid], now), "deleted a fresh download nobody has started")
                check(subscribed[url], "deleted from an unsubscribed show")
                check(not (playing and playing.feed_url == url and playing.guid == guid),
                    "deleted the playing episode")
                check(not (playing_path and was == playing_path), "deleted the file the player has open")
                check(not queued[url .. "\0" .. guid], "deleted a queued episode")
                check(library:in_download_dir(was), "forgot a download outside the folder")
                local played_at = tonumber(state.played_at)
                if played_at and (played_at ~= played_at or played_at == math.huge
                    or played_at == -math.huge) then played_at = nil end
                local played_out = state.played == true and grace
                    and ((not played_at and grace == 0)
                        or (played_at and now - played_at >= grace * 86400))
                if not played_out then
                    check(keep > 0, "deleted with no rule that applies")
                    by_cap[#by_cap + 1] = { guid = guid, time = download_time(before[url][guid]) }
                end
            end
        end
        -- The cap deleted nothing it did not have to: at least `keep`
        -- counted downloads newer than each one it took are still there.
        for _, deleted in ipairs(by_cap) do
            local newer_kept = 0
            for _, survivor in ipairs(survivors) do
                local time = download_time(survivor.state)
                if library:in_download_dir(survivor.state.path) and not fresh(survivor.state, now)
                    and (time > deleted.time or (time == deleted.time and survivor.guid < deleted.guid)) then
                    newer_kept = newer_kept + 1
                end
            end
            check(newer_kept >= keep, "the cap deleted a download it did not need to")
        end
        if subscribed[url] and settings.enabled and keep > 0 then
            -- Past the cap, only the playing episode, fresh downloads and
            -- partly played ones with something older surviving may remain;
            -- fresh downloads are not counted.
            local inside = {}
            for _, survivor in ipairs(survivors) do
                if library:in_download_dir(survivor.state.path) then
                    survivor.time = download_time(survivor.state)
                    survivor.fresh = fresh(survivor.state, now)
                    inside[#inside + 1] = survivor
                end
            end
            for _, survivor in ipairs(inside) do
                local state = survivor.state
                local protected = (playing and playing.feed_url == url and playing.guid == survivor.guid)
                    or (playing_path and state.path == playing_path)
                    or queued[url .. "\0" .. survivor.guid]
                    or (not state.played and (tonumber(state.position) or 0) > 0)
                    or survivor.fresh
                if not protected then
                    -- An unprotected survivor must be among the newest `keep`
                    -- that the cap counts.
                    local newer_count = 0
                    for _, other in ipairs(inside) do
                        if not other.fresh and (other.time > survivor.time
                            or (other.time == survivor.time and other.guid < survivor.guid)) then
                            newer_count = newer_count + 1
                        end
                    end
                    check(newer_count < keep, "an unprotected download survived past the cap")
                end
            end
        end
    end
end

local AUTO_FEEDS = { "https://a.example/feed", "https://b.example/feed", "http://c.example/rss" }

--- A random saved value where a list of new episodes belongs.
local function odd_inbox(r, url)
    if r.chance(0.1) then return r.pick(ODD_VALUES) end
    local list = {}
    for index = 1, r.int(0, 8) do
        if r.chance(0.1) then
            list[index] = r.pick(ODD_VALUES)
        else
            list[index] = {
                guid = r.chance(0.9) and ("g" .. r.int(1, 12)) or r.pick(ODD_VALUES),
                url = r.chance(0.85) and ("https://x.example/" .. index .. ".mp3")
                    or r.pick({ "javascript:x", "", "ftp://x/a.mp3", "https://", "https://a b/c" }),
                title = r.chance(0.8) and r.pick({ "T", "\255\254", ("x"):rep(500), "a\0b" })
                    or r.pick(ODD_VALUES),
                published = r.chance(0.7) and r.int(0, 1800000000) or r.pick(ODD_VALUES),
                feed_url = r.chance(0.8) and url or r.pick(AUTO_FEEDS),
                transcript = r.chance(0.2) and { url = "https://x.example/t.vtt",
                    kind = r.pick({ "vtt", "srt", "pdf", 1 }) } or nil,
            }
        end
    end
    return list
end

function targets.autorefresh(r)
    local library = setmetatable({
        download_dir = "/fuzz/podcasts",
        data = { subscriptions = {}, episode_state = {}, episodes_by_feed = {}, new_episodes = {} },
    }, Library)
    local per_show = r.chance(0.1) and r.pick(ODD_VALUES) or r.int(1, 6)
    library.data.settings = { auto_refresh = { enabled = true, per_show = per_show } }
    local results = {}
    for _, url in ipairs(AUTO_FEEDS) do
        if r.chance(0.8) then
            library.data.subscriptions[#library.data.subscriptions + 1] = {
                url = url,
                seen_until = r.chance(0.6) and (r.chance(0.8) and r.int(0, 1800000000) or r.pick(ODD_VALUES)) or nil,
                seen_guids = r.chance(0.6) and (r.chance(0.8) and { "g1", "g2", r.pick(ODD_VALUES) }
                    or r.pick(ODD_VALUES)) or nil,
            }
        end
        if r.chance(0.6) then library.data.new_episodes[url] = odd_inbox(r, url) end
        if r.chance(0.3) then
            library.data.episodes_by_feed[url] = { g1 = { played = true }, g3 = { played = r.chance(0.5) } }
        end
    end
    if r.chance(0.1) then library.data.new_episodes = r.pick(ODD_VALUES) end

    -- One feed mutated, the others as written: three mutated feeds a case
    -- would spend the half-second budget on parsing alone.
    local bodies = {}
    local mutated = r.int(1, #AUTO_FEEDS)
    for index, url in ipairs(AUTO_FEEDS) do
        if r.chance(0.85) then
            bodies[url] = index == mutated and mutate(r, r.pick(FEED_SEEDS), true) or r.pick(FEED_SEEDS)
        end
    end
    local cache = {
        get = function(_self, _fetch, url)
            if not bodies[url] then return nil, "connection refused", nil, {} end
            local info = { url = url }
            local body = bodies[url]
            -- A permanent redirect lands on the other feed's document, as it
            -- would: two URLs, one feed.
            -- Only towards the first feed, which never moves itself: a real
            -- chain of permanent redirects has an end.
            local target = r.chance(0.1) and AUTO_FEEDS[1]
            if target and target ~= url and bodies[target] then
                info.moved_to, info.url, body = target, target, bodies[target]
            end
            if r.chance(0.2) then info.from_cache = r.pick({ "fresh", "revalidated" }) end
            return body, nil, 200, info
        end,
        prune = function() end,
    }
    local request = AutoRefresh.request(library)
    results = AutoRefresh.fetch_all(request, {}, cache)
    local now = 1800000000
    -- Only what a refresh reached is rewritten; the rest keeps whatever the
    -- file said, which readers check for themselves.
    local touched = {}
    for _, subscription in ipairs(library:subscriptions()) do
        local result = results[subscription.url]
        if type(result) == "table" and result.episodes then touched[subscription] = true end
    end
    local summary = AutoRefresh.apply(library, results, now)
    check(type(summary.new) == "table", "no summary")
    check((library:auto_refresh().last_run == now) == (summary.refreshed > 0),
        "last_run does not match whether anything was refreshed")

    local cap = library:auto_refresh().per_show
    local function check_lists(lib)
        local subscribed = {}
        for _, subscription in ipairs(lib:subscriptions()) do
            subscribed[subscription.url] = true
            if touched[subscription] then
                check(subscription.seen_until == nil or finite(subscription.seen_until), "seen_until not finite")
                check(type(subscription.seen_guids) == "table", "no seen guids after a refresh")
                check(#subscription.seen_guids <= AutoRefresh.SEEN_GUIDS, "too many seen guids")
                for _, guid in ipairs(subscription.seen_guids) do
                    check(type(guid) == "string", "a seen guid that is not a string")
                end
            end
            local list = lib:new_episodes(subscription.url)
            check(#list <= cap, "more than per_show listed: " .. #list)
            local guids = {}
            for _, entry in ipairs(list) do
                check(not guids[entry.guid], "listed twice: " .. entry.guid)
                guids[entry.guid] = true
                check(entry.feed_url == subscription.url, "listed under the wrong show")
                check(entry.url:match("^https?://[^/%s]") and not entry.url:find("[%c ]"), "bad URL " .. entry.url)
                check(#entry.title <= 300 and not entry.title:find("%c"), "bad title")
                check(Xml.valid_utf8(entry.title) == entry.title, "invalid UTF-8 in a title")
                check(not lib:is_played(entry), "a played episode is listed")
            end
        end
        if type(lib.data.new_episodes) == "table" and summary.refreshed > 0 then
            for url in pairs(lib.data.new_episodes) do
                check(subscribed[url], "a list for a show not subscribed: " .. tostring(url))
            end
        end
        return subscribed
    end
    check_lists(library)
    for _, entry in ipairs(summary.new) do
        local found = false
        for _, listed in ipairs(library:new_episodes(entry.feed_url)) do
            if listed.guid == entry.guid then found = true end
        end
        check(found, "reported new but not listed: " .. entry.guid)
    end

    -- Saved and read back, the lists are the same.
    local chunk = loadstring("return " .. Library.serialize(library.data))
    setfenv(chunk, {})
    local reloaded = setmetatable({ download_dir = library.download_dir, data = chunk() }, Library)
    reloaded.data.episode_state = reloaded.data.episode_state or {}
    reloaded.data.episodes_by_feed = reloaded.data.episodes_by_feed or {}
    local before, after = library:new_episodes(), reloaded:new_episodes()
    check(#before == #after, "a reload changed the lists")
    for index, entry in ipairs(before) do
        check(after[index].guid == entry.guid and after[index].title == entry.title,
            "a reload changed an entry")
    end

    -- The same results again: nothing is new.
    local again = AutoRefresh.apply(library, results, now)
    check(#again.new == 0, "a second identical refresh found new episodes")
    check_lists(library)
end

local QUEUE_FEEDS = { "https://a.example/feed", "http://b.example/rss" }

--- A random saved value where a queue entry belongs.
local function odd_entry(r)
    if r.chance(0.08) then return r.pick(ODD_VALUES) end
    local function maybe(value) return r.chance(0.08) and r.pick(ODD_VALUES) or value end
    return {
        feed_url = maybe(r.pick(QUEUE_FEEDS)),
        guid = maybe("g" .. r.int(1, 15)),
        url = maybe(r.chance(0.9) and ("https://x.example/" .. r.int(1, 15) .. ".mp3")
            or r.pick({ "javascript:x", "", "file:///etc/passwd", "https://", "http://a b/c" })),
        title = maybe(r.pick({ "Title", "\255\0x", ("t"):rep(700), "" })),
        attempts = maybe(r.int(-3, 9)),
        added_at = maybe(r.int(0, 1800000000)),
        last_error = maybe(r.pick({ "HTTP 404", "x\ny", ("e"):rep(500), "\192" })),
        failed = maybe(r.chance(0.5)),
        size = maybe(r.int(0, 1e9)),
        transcript = r.chance(0.2) and { url = maybe("https://x.example/t.vtt"),
            kind = r.pick({ "vtt", "pdf", 3 }) } or nil,
        chapters = r.chance(0.2) and { url = maybe(r.pick({ "https://x.example/c.json", "ftp://x/c" })),
            type = maybe("application/json+chapters") } or nil,
    }
end

local function check_queue(entries)
    check(#entries <= Queue.MAX_ENTRIES, "queue over its cap")
    local keys = {}
    for _, entry in ipairs(entries) do
        local key = entry.feed_url .. "\0" .. entry.guid
        check(not keys[key], "queued twice: " .. entry.guid)
        keys[key] = true
        check(entry.url:match("^https?://[^/%s]") and not entry.url:find("[%c ]"), "bad URL " .. entry.url)
        check(type(entry.title) == "string" and #entry.title <= 300 and not entry.title:find("%c"), "bad title")
        check(Xml.valid_utf8(entry.title) == entry.title, "invalid UTF-8 in a title")
        check(entry.attempts % 1 == 0 and entry.attempts >= 0 and entry.attempts <= Queue.MAX_ATTEMPTS,
            "attempts out of range: " .. tostring(entry.attempts))
        check((entry.failed == true) == (entry.attempts >= Queue.MAX_ATTEMPTS), "failed does not match the count")
        check(finite(entry.added_at), "added_at not finite")
        if entry.last_error then
            check(#entry.last_error <= Queue.MAX_ERROR_BYTES and not entry.last_error:find("%c"), "bad error text")
            check(Xml.valid_utf8(entry.last_error) == entry.last_error, "invalid UTF-8 in an error")
        end
        if entry.transcript then check(entry.transcript.kind ~= "pdf", "kept a transcript it cannot read") end
        if entry.chapters then
            check(entry.chapters.url:match("^https?://[^/%s]"), "kept chapters at " .. entry.chapters.url)
            check(entry.chapters.type == nil or type(entry.chapters.type) == "string", "odd chapters type")
        end
    end
end

--- Loads a library file's text as the plugin does, but with nothing to call
-- and a bounded number of instructions: mutated text is still code.
local function load_text(text)
    local chunk = loadstring(text)
    if not chunk then return nil end
    setfenv(chunk, {})
    debug.sethook(function() error("runaway library file", 0) end, "", 1e6)
    local ok, data = pcall(chunk)
    debug.sethook()
    if not ok or type(data) ~= "table" then return nil end
    return data
end

function targets.queue(r)
    local library = setmetatable({
        download_dir = "/fuzz/podcasts",
        data = { subscriptions = {}, episode_state = {}, episodes_by_feed = {} },
    }, Library)
    local raw = {}
    for index = 1, r.int(0, 30) do raw[index] = odd_entry(r) end
    if r.chance(0.05) then raw = r.pick(ODD_VALUES) end
    if r.chance(0.3) then
        -- Through the file: serialized, mutated as text, loaded back.
        local text = "return " .. Library.serialize({ queue = raw })
        local data = load_text(mutate(r, text, true))
        raw = data and data.queue
    end
    library.data.queue = raw
    check_queue(Queue.entries(library))

    for _ = 1, r.int(0, 25) do
        local entries = Queue.entries(library)
        local count = #entries
        local choice = r.int(1, 7)
        if choice == 1 then
            local entry = odd_entry(r)
            local before = count
            local added = Queue.add(library, entry, 1800000000)
            check(not added or #Queue.entries(library) == before + 1, "add did not add one")
        elseif choice == 2 and count > 0 then
            local from, to = r.int(1, count), r.int(-2, count + 3)
            local moving = entries[from].guid .. entries[from].feed_url
            local landed = Queue.move(library, from, to)
            local after = Queue.entries(library)
            check(#after == count, "move changed the length")
            check(after[landed].guid .. after[landed].feed_url == moving, "move lost the entry")
        elseif choice == 3 and count > 0 then
            Queue.cancel(library, r.int(1, count))
            check(#Queue.entries(library) == count - 1, "cancel did not remove one")
        elseif choice == 4 and count > 0 then
            local entry = entries[r.int(1, count)]
            local before = entry.attempts
            local progressed = r.chance(0.3)
            local after = Queue.record_failure(library, entry, r.pick({ "HTTP 500", ("x"):rep(400), "\0" }), progressed)
            check(after.attempts == (progressed and before or math.min(Queue.MAX_ATTEMPTS, before + 1)),
                "a failure was miscounted")
        elseif choice == 5 and count > 0 then
            local index = r.int(1, count)
            Queue.retry(library, index)
            check(Queue.entries(library)[index].attempts == 0, "retry kept the count")
        elseif choice == 6 then
            local skip = {}
            for _, entry in ipairs(entries) do
                if r.chance(0.5) then skip[entry.feed_url .. "\0" .. entry.guid] = true end
            end
            local nxt = Queue.next(library, skip)
            check(not nxt or (not nxt.failed and not skip[nxt.feed_url .. "\0" .. nxt.guid]),
                "next gave a failed or skipped entry")
        else
            local protected = Queue.protected(library)
            for _, entry in ipairs(entries) do
                check(protected[entry.feed_url .. "\0" .. entry.guid], "a queued entry is not protected")
            end
        end
        check_queue(Queue.entries(library))
    end

    -- Saved and read back, the queue is the same.
    local entries = Queue.entries(library)
    local data = load_text("return " .. Library.serialize(library.data))
    check(data ~= nil, "the library file does not load")
    local again = Queue.normalize(data.queue)
    check(#again == #entries, "a reload changed the queue")
    for index, entry in ipairs(entries) do
        local other = again[index]
        for _, field in ipairs({ "guid", "feed_url", "url", "title", "attempts", "last_error", "failed" }) do
            check(other[field] == entry[field], "a reload changed " .. field)
        end
        check((other.chapters and other.chapters.url) == (entry.chapters and entry.chapters.url),
            "a reload changed the chapters")
    end
end

local function check_up_next(entries)
    check(#entries <= UpNext.MAX_ENTRIES, "up next over its cap")
    local keys = {}
    for _, entry in ipairs(entries) do
        check(type(entry.guid) == "string" and type(entry.feed_url) == "string", "an entry without its key")
        local key = entry.feed_url .. "\0" .. entry.guid
        check(not keys[key], "up next twice: " .. entry.guid)
        keys[key] = true
        check(entry.url:match("^https?://[^/%s]") and not entry.url:find("[%c ]"), "bad URL " .. entry.url)
        check(type(entry.title) == "string" and #entry.title <= 300 and not entry.title:find("%c"), "bad title")
        check(Xml.valid_utf8(entry.title) == entry.title, "invalid UTF-8 in a title")
        check(finite(entry.added_at) and entry.added_at ~= nil, "added_at not finite")
        check(finite(entry.duration) and finite(entry.size), "a length or size not finite")
    end
end

local function up_next_keys(entries)
    local out = {}
    for index, entry in ipairs(entries) do out[index] = entry.feed_url .. "\0" .. entry.guid end
    return table.concat(out, "\1")
end

function targets.upnext(r)
    local library = setmetatable({
        download_dir = "/fuzz/podcasts",
        data = { subscriptions = {}, episode_state = {}, episodes_by_feed = {} },
    }, Library)
    local raw = {}
    for index = 1, r.int(0, 60) do raw[index] = odd_entry(r) end
    if r.chance(0.05) then raw = r.pick(ODD_VALUES) end
    if r.chance(0.3) then
        -- Through the file: serialized, mutated as text, loaded back.
        local text = "return " .. Library.serialize({ up_next = raw })
        local data = load_text(mutate(r, text, true))
        raw = data and data.up_next
    end
    library.data.up_next = raw
    local entries = UpNext.entries(library)
    check_up_next(entries)
    -- Checking what is already checked changes nothing.
    check(up_next_keys(UpNext.normalize(entries)) == up_next_keys(entries), "normalize is not idempotent")

    for _ = 1, r.int(0, 30) do
        entries = UpNext.entries(library)
        local count = #entries
        local choice = r.int(1, 7)
        if choice == 1 then
            local added = UpNext.add(library, odd_entry(r), r.int(0, 1800000000))
            check(not added or UpNext.count(library) == count + 1, "add did not add one")
        elseif choice == 2 then
            local item = odd_entry(r)
            local ok = UpNext.play_next(library, item)
            if ok then
                local first = UpNext.entries(library)[1]
                check(first.feed_url == item.feed_url and first.guid == item.guid, "play next is not first")
            end
        elseif choice == 3 and count > 0 then
            local from, to = r.int(1, count), r.int(-2, count + 3)
            local moving = entries[from].feed_url .. "\0" .. entries[from].guid
            local landed = UpNext.move(library, from, to)
            local after = UpNext.entries(library)
            check(#after == count, "move changed the length")
            check(after[landed].feed_url .. "\0" .. after[landed].guid == moving, "move lost the entry")
        elseif choice == 4 and count > 0 then
            local index = r.int(1, count)
            local gone = entries[index]
            UpNext.remove(library, index)
            check(UpNext.count(library) == count - 1, "remove did not remove one")
            check(not UpNext.contains(library, gone), "removed but still there")
        elseif choice == 5 and count > 0 then
            UpNext.remove_episode(library, entries[r.int(1, count)])
            check(UpNext.count(library) == count - 1, "remove_episode did not remove one")
        elseif choice == 6 then
            local wanted = {}
            for _, entry in ipairs(entries) do wanted[entry] = r.chance(0.3) end
            local found, index = UpNext.first_playable(library, function(entry) return wanted[entry] end)
            check(found == nil or (wanted[found] and entries[index] == found), "first_playable gave one it refused")
            for before = 1, (index or count + 1) - 1 do
                check(not wanted[entries[before]], "first_playable skipped a playable entry")
            end
            check(UpNext.count(library) == count, "first_playable changed the list")
        elseif r.chance(0.2) then
            UpNext.clear(library)
            check(library.data.up_next == nil, "clear left a list")
        end
        check_up_next(UpNext.entries(library))
    end

    -- Saved and read back, the list is the same.
    entries = UpNext.entries(library)
    local data = load_text("return " .. Library.serialize(library.data))
    check(data ~= nil, "the library file does not load")
    local again = UpNext.normalize(data.up_next)
    check(up_next_keys(again) == up_next_keys(entries), "a reload changed up next")
    for index, entry in ipairs(entries) do
        check(again[index].url == entry.url and again[index].title == entry.title, "a reload changed an entry")
    end

    -- Whether playback ran to its end: never for a stop by hand, an error
    -- with a message or an unknown length, and only near the end.
    local numbers = { 0, -1, 0 / 0, math.huge, -math.huge, "12", "x", nil, true, 1e12 }
    local function odd_number(low, high)
        if r.chance(0.2) then return numbers[r.int(1, #numbers)] end
        return low + r.next() * (high - low)
    end
    for _ = 1, 20 do
        local state = r.pick({ "stopped", "error", "playing", "paused", "opening", "buffering", "?" })
        local status = r.chance(0.1) and r.pick(ODD_VALUES) or {
            error = r.chance(0.5) and r.pick({ "", "HTTP 404", "the audio ended early", 3 }) or nil,
            elapsed = r.chance(0.5) and odd_number(0, 4000) or nil,
        }
        local item = r.chance(0.8) and { url = "https://x.example/1.mp3" } or nil
        local duration, last = odd_number(0, 3600), odd_number(0, 4000)
        local ended = UpNext.ran_to_end(state, status, item, last, duration)
        check(type(ended) == "boolean", "ran_to_end gave a " .. type(ended))
        if ended then
            check(item ~= nil, "a stop by hand counted as the end")
            check(state == "stopped" or state == "error", "a state that plays counted as the end")
            local message = type(status) == "table" and status.error or nil
            check(state ~= "error" or message == nil or message == "", "an error counted as the end")
            local length = tonumber(duration)
            check(length and length == length and length > 0 and length < math.huge, "no length, yet ended")
            local function seen_value(value)
                value = tonumber(value)
                if not value or value ~= value then return -1 end
                return value
            end
            local seen = math.max(seen_value(type(status) == "table" and status.elapsed or nil), seen_value(last))
            check(seen >= length - UpNext.END_TOLERANCE, "ended more than a minute before the end")
        end
    end
end

local TIME_SEEDS = { "1:02:03", "62:03", "45", "4.5", "50%", " 2:03 ", "0", "100 %", "0:00:00.5", "12" }

function targets.scrub(r)
    local durations = { 3600, 1, 0.5, 0, -1, 0 / 0, math.huge, 1e12, "3600", nil, 59.9 }
    local duration = r.chance(0.8) and r.int(1, 20000) + r.next() or durations[r.int(1, #durations)]
    local usable = Scrub.usable_duration(duration)

    -- A chapter list as the plugin keeps it, or something odd.
    local chapters
    if r.chance(0.7) then
        local raw = {}
        for index = 1, r.int(0, 300) do
            raw[index] = { start = r.chance(0.9) and r.next() * (usable or 3600) * 1.2
                or r.pick({ 0, -5, 0 / 0, math.huge, 1e9 }), title = "c" .. index }
        end
        chapters = Chapters.normalize(raw)
    elseif r.chance(0.3) then
        chapters = { { start = 0 / 0 }, { start = "x" }, {}, { start = -1 }, { start = math.huge } }
    end

    local function inside(seconds)
        check(finite(seconds), "not finite: " .. tostring(seconds))
        check(seconds >= 0, "before the start: " .. seconds)
        if usable then check(seconds <= math.max(0, usable - 1), "past the last second: " .. seconds) end
    end

    for _ = 1, 8 do
        local fraction = r.chance(0.9) and r.next() * 1.4 - 0.2 or r.pick({ 0 / 0, math.huge, -math.huge, "0.5" })
        local target = Scrub.target(fraction, duration, chapters)
        if not usable or type(fraction) ~= "number" or fraction ~= fraction
            or fraction == math.huge or fraction == -math.huge then
            check(target == nil, "a target with no usable duration or fraction")
        else
            check(target ~= nil, "no target for a usable tap")
            inside(target)
            local raw = math.max(0, math.min(1, fraction)) * usable
            if math.abs(target - math.min(raw, math.max(0, usable - 1))) > 1e-9 then
                -- Snapped: onto a chapter start, within the snap distance.
                -- (A start in the last second is kept off the very end.)
                local snapped_to
                for _, chapter in ipairs(type(chapters) == "table" and chapters or {}) do
                    local start = chapter.start
                    if type(start) == "number" and start <= usable
                        and math.min(start, math.max(0, usable - 1)) == target
                        and (not snapped_to or math.abs(start - raw) < math.abs(snapped_to - raw)) then
                        snapped_to = start
                    end
                end
                check(snapped_to, "moved the tap somewhere that is not a chapter start")
                check(math.abs(snapped_to - raw) <= Scrub.SNAP_FRACTION * usable + 1e-9, "snapped too far")
            end
        end
        local fill = Scrub.fraction(target or fraction, duration)
        check(finite(fill) and fill >= 0 and fill <= 1, "fill out of [0, 1]")
    end

    local ticks = Scrub.ticks(chapters, duration)
    check(#ticks <= Scrub.MAX_TICKS, "too many chapter marks")
    for index, tick in ipairs(ticks) do
        check(finite(tick) and tick > 0 and usable and tick < usable, "a mark outside the episode")
        check(index == 1 or tick >= ticks[index - 1], "marks out of order")
    end

    local text = mutate(r, r.pick(TIME_SEEDS), true)
    if r.chance(0.05) then text = r.pick(TIME_SEEDS):rep(r.int(2, 5000)) end
    local seconds, err = Scrub.parse_time(text, duration)
    if seconds then
        inside(seconds)
        check(err == nil, "a time and an error")
    else
        check(type(err) == "string", "no reason for refusing " .. text)
    end
end

local SPEED_SEEDS = { "1.5", "1.5x", "1.5\195\151", "x2", "150%", " 0.8 ", ".9", "2", "1.25", "100 %", "1" }
local SPEED_VALUES = { 1.5, 0.8, 2, 1.25, 0.79, 2.01, 0, -1, 0 / 0, math.huge, -math.huge, 1e300,
    "1.5", "", true, false, {}, { 1.5 }, 1.1000000000000001, 1.9999999, 0.80000001 }

--- A rate as this plugin keeps it: a 0.05 step in [MIN, MAX].
local function check_rate(rate, what)
    check(type(rate) == "number" and finite(rate), what .. ": not a number: " .. tostring(rate))
    check(rate >= Speed.MIN - 1e-9 and rate <= Speed.MAX + 1e-9, what .. ": out of range: " .. rate)
    check(math.abs(rate * 20 - math.floor(rate * 20 + 0.5)) < 1e-6, what .. ": not a 0.05 step: " .. rate)
end

local function odd_speed(r)
    if r.chance(0.5) then return r.pick(SPEED_VALUES) end
    if r.chance(0.5) then return r.next() * 3 end
    return r.pick(Speed.STEPS)
end

function targets.speed(r)
    -- Typed rates.
    local text = mutate(r, r.pick(SPEED_SEEDS), true)
    if r.chance(0.05) then text = r.pick(SPEED_SEEDS):rep(r.int(2, 5000)) end
    local rate, err = Speed.parse(text)
    if rate then
        check_rate(rate, "parse(" .. text .. ")")
        check(err == nil, "a rate and an error")
        check(Speed.parse(Speed.label(rate)) == rate, "label " .. Speed.label(rate) .. " does not read back")
    else
        check(type(err) == "string", "no reason for refusing " .. text)
    end
    local value = odd_speed(r)
    local normalized = Speed.normalize(value)
    if normalized then check_rate(normalized, "normalize") end
    local clamped = Player.normalize_speed(value)
    check(clamped == nil or (clamped >= Player.SPEED_MIN and clamped <= Player.SPEED_MAX),
        "the Player kept a rate out of its range")

    -- Saved speeds: corrupt values, random changes, a redirect, a reload.
    local library = setmetatable({
        path = "/nonexistent", download_dir = "/fuzz/podcasts",
        data = { subscriptions = {}, episode_state = {}, episodes_by_feed = {} },
    }, Library)
    local feeds = {}
    for index = 1, r.int(0, 6) do
        feeds[index] = "http://f" .. index .. ".example/rss"
        library:subscribe(feeds[index], { title = "Show " .. index })
        if r.chance(0.6) then library:find(feeds[index]).speed = odd_speed(r) end
    end
    if r.chance(0.5) then
        library.data.settings = r.chance(0.2) and odd_speed(r) or { playback = r.chance(0.2) and odd_speed(r)
            or { speed = odd_speed(r) } }
    end
    local function check_library(lib)
        check_rate(lib:default_speed(), "default")
        for _, url in ipairs(feeds) do
            check_rate(lib:speed_for(url), "speed_for")
            local own = lib:show_speed(url)
            if own then check_rate(own, "show_speed") end
        end
        check_rate(lib:speed_for("http://not-subscribed.example/"), "speed_for an unknown feed")
    end
    check_library(library)
    for _ = 1, r.int(0, 12) do
        local choice = r.int(1, 4)
        local url = #feeds > 0 and r.pick(feeds) or "http://none.example/"
        if choice == 1 then
            local wanted = r.chance(0.2) and nil or odd_speed(r)
            local ok = library:set_show_speed(url, wanted)
            if ok and wanted ~= nil then
                check(library:show_speed(url) == Speed.normalize(wanted), "set_show_speed kept something else")
            elseif ok then
                check(library:show_speed(url) == nil, "forgetting a show's speed kept it")
            end
        elseif choice == 2 then
            local wanted = odd_speed(r)
            local before = library:default_speed()
            local set = library:set_default_speed(wanted)
            check(library:default_speed() == (set or before), "set_default_speed kept something else")
        elseif choice == 3 and #feeds > 0 then
            local before = library:show_speed(url)
            local to = url .. "?moved"
            library:rename_feed(url, to)
            for index, feed in ipairs(feeds) do if feed == url then feeds[index] = to end end
            check(library:show_speed(to) == before, "a redirect lost the show's speed")
        else
            library:unsubscribe(url)
            check(library:show_speed(url) == nil, "an unsubscribed show kept a speed")
        end
        check_library(library)
    end
    local text = "return " .. Library.serialize(library.data)
    local reread = setmetatable({ path = "/nonexistent", download_dir = "/fuzz/podcasts",
        data = { subscriptions = {}, episode_state = {}, episodes_by_feed = {} } }, Library)
    if r.chance(0.3) then
        local data = load_text(mutate(r, text, true))
        if data and type(data.subscriptions) == "table" then
            local clean = true
            for _, subscription in pairs(data.subscriptions) do
                if type(subscription) ~= "table" then clean = false end
            end
            if clean then
                reread.data.subscriptions = data.subscriptions
                reread.data.settings = data.settings
                check_library(reread)
            end
        end
    else
        local data = assert(load_text(text), "the library did not read back")
        reread.data.subscriptions, reread.data.settings = data.subscriptions, data.settings
        check(reread:default_speed() == library:default_speed(), "the default changed in a reload")
        for _, url in ipairs(feeds) do
            check(reread:speed_for(url) == library:speed_for(url), "a show's speed changed in a reload")
        end
    end

    -- Media and wall time.
    local media = r.chance(0.9) and r.next() * 20000 or r.pick({ 0 / 0, math.huge, -5, 0 })
    local any_rate = odd_speed(r)
    local wall = Speed.wall_seconds(media, any_rate)
    if finite(media) and media == media then
        check(finite(wall), "wall time not finite")
        check(math.abs(Speed.media_seconds(wall, any_rate) - media) < 1e-6 * math.max(1, math.abs(media)),
            "media -> wall -> media drifted")
    else
        check(wall == nil, "wall time for a junk position")
    end
    local duration = r.chance(0.8) and r.int(1, 20000) or r.pick({ 0, -1, 0 / 0, math.huge, "3600", "x" })
    local left = Speed.remaining(media, duration, any_rate)
    if left ~= nil then
        check(finite(left) and left >= 0, "time left not a finite, positive number")
        check(left <= tonumber(duration) / Speed.MIN + 1e-6, "more time left than the episode at the slowest")
    end
    local step_from = odd_speed(r)
    local up, down = Speed.step(step_from, 1), Speed.step(step_from, -1)
    check_rate(up, "step up")
    check_rate(down, "step down")
    local base = Speed.normalize(step_from) or Speed.DEFAULT
    check(up >= base - 1e-9 and down <= base + 1e-9, "a step went the wrong way")

    -- A poll loop: one tick a wall second, at random rates, with pauses,
    -- seeks and a backend that sometimes reports junk.
    local position, saved = 0, 0
    local rate_now = r.pick(Speed.STEPS)
    local paused, saved_while_paused = false, 0
    for _ = 1, r.int(1, 400) do
        local event = r.int(1, 20)
        if event == 1 then
            paused = not paused
            saved_while_paused = 0
        elseif event == 2 then
            rate_now = r.pick(Speed.STEPS)
        elseif event == 3 then
            position = r.next() * 7200
            saved_while_paused = 0
        end
        if not paused then position = position + rate_now end
        local reported, good
        if r.chance(0.05) then
            reported = r.pick({ "0", 0, "", "x", 0 / 0, -3, nil, math.huge, "nan" })
        else
            reported, good = tostring(math.floor(position)), true
        end
        if Speed.save_due(saved, reported) then
            local value = tonumber(reported)
            check(finite(value) and value > 0, "saved a junk position: " .. tostring(reported))
            saved = value
            if paused then saved_while_paused = saved_while_paused + 1 end
        end
        check(saved_while_paused <= 1, "a paused episode saved more than once")
        -- After a true report, what is unsaved is under the interval, plus
        -- the second the report floors away: in media time, at any rate.
        if good and position >= 1 then
            check(math.abs(position - saved) < Speed.SAVE_EVERY + 1,
                string.format("%.1f s of the episode unsaved", position - saved))
        end
    end
end

local SEARCH_SEEDS = {
    [==[{"resultCount":3,"results":[{"wrapperType":"track","kind":"podcast","collectionId":290783428,
"artistName":"NPR","collectionName":"Planet Money","trackName":"Planet Money",
"feedUrl":"https://feeds.npr.org/510289/podcast.xml","artworkUrl100":"https://is1-ssl.mzstatic.com/a.jpg",
"trackCount":300,"primaryGenreName":"Business","genres":["Business","Podcasts"]},
{"wrapperType":"track","kind":"podcast","artistName":"Café 🎙","collectionName":"Two
Show",
"feedUrl":"http://example.org/two.rss","trackCount":12.5,"primaryGenreName":"News"},
{"kind":"podcast","collectionName":"No feed"}]}]==],
    '{"resultCount":0,"results":[]}',
    '{"errorMessage":"Invalid value(s) for key(s): [mediaType]","queryParameters":{"media":"x"}}',
}

local SEARCH_VALUES = { 0 / 0, 1e300, -1, "x", true, false, {}, { "a" }, "", ("t"):rep(600), "­¬", "a b" }

--- A JSON literal for a random value: what a buggy or hostile directory
-- might put in any field.
local function json_value(r, depth)
    local choice = r.int(1, depth > 2 and 5 or 7)
    if choice == 1 then return tostring(r.int(-5, 400)) end
    -- "1e400" is out of range, which garbles the whole answer: kept rare, so
    -- most generated answers are read and their results checked.
    if choice == 2 then return r.chance(0.02) and "1e400" or r.pick({ "-0", "0.5", "1e300", "3.0" }) end
    if choice == 3 then return r.pick({ "true", "false", "null" }) end
    if choice <= 5 then
        return '"' .. r.pick({ "https://a.example/f", "http://B.example/f#x", "feed://c.example/f",
            "javascript:x", "https://a.example/a b", "https://u@h.example/f", "Show \\u00e9",
            "\\ud800", "\\n\\t", "x", "", ("w "):rep(150), "https://a.example/f?x=1&y=2" }) .. '"'
    end
    if choice == 6 then return "[" .. json_value(r, depth + 1) .. "," .. json_value(r, depth + 1) .. "]" end
    return '{"feedUrl":' .. json_value(r, depth + 1) .. "}"
end

function targets.search(r)
    local body
    if r.chance(0.5) then
        body = mutate(r, r.pick(SEARCH_SEEDS), true)
    else
        local items = {}
        for index = 1, r.int(0, 70) do
            local fields = {}
            for _, name in ipairs({ "collectionName", "trackName", "artistName", "feedUrl", "trackCount",
                "primaryGenreName", "kind" }) do
                if r.chance(0.7) then
                    local value
                    if name == "feedUrl" and r.chance(0.6) then
                        value = '"https://h' .. r.int(1, 8) .. '.example/f' .. r.int(1, 3) .. '"'
                    elseif (name == "collectionName" or name == "trackName") and r.chance(0.6) then
                        value = '"Show ' .. index .. '"'
                    else
                        value = json_value(r, 1)
                    end
                    fields[#fields + 1] = '"' .. name .. '":' .. value
                end
            end
            items[index] = r.chance(0.95) and ("{" .. table.concat(fields, ",") .. "}") or json_value(r, 1)
        end
        body = '{"resultCount":' .. #items .. ',"results":[' .. table.concat(items, ",") .. "]}"
        if r.chance(0.3) then body = mutate(r, body, true) end
    end

    local fetch = { get = function() return body, nil, 200, {} end }
    local results, err, kind = Directory.search(fetch, r.pick({ "planet money", "x" }))
    if not results then
        check(kind == "garbled" and type(err) == "string", "an odd failure: " .. tostring(kind))
    else
        check(#results <= Directory.MAX_RESULTS, "too many results")
        local keys = {}
        for _, found in ipairs(results) do
            check(type(found.url) == "string" and found.url:match("^https?://[^/?#@%s]+") ~= nil,
                "not a clean http(s) feed: " .. tostring(found.url))
            check(not found.url:find("[%c%s]"), "whitespace or control in a feed URL")
            check(Opml.normalize_url(found.url) == found.url, "a URL subscribing would change")
            local key = Opml.feed_key(found.url)
            check(not keys[key], "one feed listed twice: " .. found.url)
            keys[key] = true
            for field, limit in pairs({ title = Directory.MAX_TITLE_BYTES, author = Directory.MAX_AUTHOR_BYTES,
                genre = Directory.MAX_GENRE_BYTES }) do
                local text = found[field]
                check(field ~= "title" or text ~= nil, "a result without a title")
                if text ~= nil then
                    check(type(text) == "string" and text ~= "" and #text <= limit, "bad " .. field)
                    check(not text:find("%c") and not text:find("  ", 1, true), field .. " not cleaned")
                    check(Xml.valid_utf8(text) == text, "invalid UTF-8 in " .. field)
                end
            end
            check(found.episodes == nil or (finite(found.episodes) and found.episodes >= 0
                and found.episodes % 1 == 0), "episodes: " .. tostring(found.episodes))
        end
    end

    -- Any term makes a URL with nothing a shell or a request line would
    -- choke on, and the term survives the encoding.
    local raw = mutate(r, r.pick({ "planet money", "Caf959 & co", "a+b/c?d=e#f", "  	" }), true)
    if r.chance(0.1) then raw = r.pick(SEARCH_VALUES) end
    local url = Directory.url(raw)
    local term = Directory.term(raw)
    check((url == nil) == (term == nil), "a URL without a term, or a term without a URL")
    if url then
        check(url:sub(1, #Directory.ENDPOINT) == Directory.ENDPOINT, "not the directory")
        check(not url:find("[^%w%-%._~%%&=+?:/]"), "an unencoded character in " .. url)
        local encoded = url:match("&term=([^&]*)")
        local decoded = encoded:gsub("+", " "):gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
        check(decoded == term, "the term did not survive encoding")
        check(#term <= Directory.MAX_TERM_BYTES and Xml.valid_utf8(term) == term, "a term out of bounds")
    end
end

local ABS_SERVER = "https://abs.example.com/abs"
local ABS_SEEDS = {
    [==[{"user":{"id":"u1","username":"kevin","accessToken":"eyJhbGciOiJIUzI1NiJ9.eyJleHAiOjIwMDAwMDAwMDB9.c2ln",
"refreshToken":"eyJhbGciOiJIUzI1NiJ9.eyJ0eXBlIjoicmVmcmVzaCJ9.c2ln","token":"old.token.here","mediaProgress":[]},
"serverSettings":{"version":"2.39.0"}}]==],
    [==[{"libraries":[{"id":"lib-1","name":"Podcasts","mediaType":"podcast","folders":[{"id":"f1","fullPath":"/podcasts"}]},
{"id":"lib-2","name":"Books","mediaType":"book"}]}]==],
    [==[{"results":[{"id":"li-1","mediaType":"podcast","media":{"numEpisodes":3,"metadata":{"title":"Kopod Test Tones",
"author":"podcast.koplugin","feedUrl":"http://feedhost.test/feed.xml"}}}],"total":1,"limit":100,"page":0}]==],
    [==[{"id":"li-1","mediaType":"podcast","media":{"metadata":{"title":"Tones","author":"A"},"episodes":[
{"id":"ep-1","title":"Tone one","pubDate":"Mon, 07 Dec 2026 10:00:00 GMT","publishedAt":1796637600000,
"description":"<p>First <b>tone</b>.</p>","duration":50.07,"size":200882,
"audioFile":{"ino":"91478628","duration":50.074603,"metadata":{"size":200882},"mimeType":"audio/mpeg"},
"audioTrack":{"contentUrl":"/api/items/li-1/file/91478628"}},
{"id":"ep-2","title":"Tone two","publishedAt":1796724000000,"audioFile":{"ino":91478632,"duration":60}}]}}]==],
}

local ABS_ADDRESSES = { "https://abs.example.com", "abs.example.com/abs/", "http://192.168.1.10:13378",
    "nas:13378", "http://[::1]:80", "http://100.64.0.1", "HTTPS://ABS.Example.COM:443/x", "http://abs.example.com" }

--- A JSON literal for any field of an Audiobookshelf reply.
local function abs_value(r, depth)
    local choice = r.int(1, depth > 2 and 6 or 8)
    if choice == 1 then return tostring(r.int(-5, 400)) end
    if choice == 2 then return r.pick({ "-0", "0.5", "1e300", "3.0", "1796637600000", "-1796637600000", "1e15" }) end
    if choice == 3 then return r.pick({ "true", "false", "null" }) end
    if choice <= 6 then
        return '"' .. r.pick({ "li-1", "ep-1", "../x", "a/b", "x y", "", ("i"):rep(120), "podcast", "book",
            "91478628", "Show \\u00e9", "\\ud800", "\\n\\t", "<b>x</b>", ("w "):rep(200),
            "eyJhbGciOiJIUzI1NiJ9.eyJleHAiOjF9.c2ln", "Mon, 07 Dec 2026 10:00:00 GMT", "a\\u0000b" }) .. '"'
    end
    if choice == 7 then return "[" .. abs_value(r, depth + 1) .. "," .. abs_value(r, depth + 1) .. "]" end
    return '{"id":' .. abs_value(r, depth + 1) .. ',"ino":' .. abs_value(r, depth + 1) .. "}"
end

local function abs_object(r, fields, special)
    local parts = {}
    for _, name in ipairs(fields) do
        if r.chance(0.8) then
            local value = special and special(name) or nil
            if not value or r.chance(0.2) then value = abs_value(r, 1) end
            parts[#parts + 1] = '"' .. name .. '":' .. value
        end
    end
    return "{" .. table.concat(parts, ",") .. "}"
end

local function abs_reply(r)
    local kind = r.int(1, 4)
    if r.chance(0.4) then return kind, mutate(r, ABS_SEEDS[kind], true) end
    if kind == 1 then
        local user = abs_object(r, { "id", "username", "accessToken", "refreshToken", "token" }, function(name)
            if name:find("[Tt]oken") then return '"eyJhbGciOiJIUzI1NiJ9.eyJleHAiOjIwMDAwMDAwMDB9.s' .. r.int(1, 9) .. '"' end
        end)
        return kind, '{"user":' .. user .. ',"serverSettings":{"version":' .. abs_value(r, 1) .. "}}"
    elseif kind == 2 then
        local list = {}
        for index = 1, r.int(0, 8) do
            list[index] = abs_object(r, { "id", "name", "mediaType" }, function(name)
                if name == "id" then return '"lib-' .. r.int(1, 4) .. '"' end
                if name == "mediaType" then return r.pick({ '"podcast"', '"book"' }) end
            end)
        end
        return kind, '{"libraries":[' .. table.concat(list, ",") .. "]}"
    elseif kind == 3 then
        local list = {}
        for index = 1, r.int(0, 30) do
            local media = '{"numEpisodes":' .. abs_value(r, 1) .. ',"metadata":' ..
                abs_object(r, { "title", "author" }) .. "}"
            list[index] = '{"id":"li-' .. r.int(1, 40) .. '","mediaType":' ..
                (r.chance(0.8) and '"podcast"' or abs_value(r, 1)) .. ',"media":' .. media .. "}"
        end
        return kind, '{"results":[' .. table.concat(list, ",") .. '],"total":' .. abs_value(r, 1) .. "}"
    end
    local episodes = {}
    for index = 1, r.int(0, 40) do
        local audio = abs_object(r, { "ino", "duration", "metadata" }, function(name)
            if name == "ino" then return r.chance(0.5) and ('"' .. r.int(1, 99) .. '"') or tostring(r.int(1, 99)) end
            if name == "duration" then return tostring(r.int(1, 9000)) end
            if name == "metadata" then return '{"size":' .. abs_value(r, 1) .. "}" end
        end)
        episodes[index] = abs_object(r, { "id", "title", "publishedAt", "pubDate", "description", "duration",
            "size", "audioFile" }, function(name)
            if name == "id" then return '"ep-' .. r.int(1, 30) .. '"' end
            if name == "publishedAt" then return tostring(r.int(0, 2000000000) * 1000) end
            if name == "audioFile" then return audio end
        end)
    end
    return kind, '{"id":' .. (r.chance(0.9) and '"li-1"' or abs_value(r, 1)) .. ',"mediaType":"podcast","media":' ..
        '{"metadata":' .. abs_object(r, { "title", "author" }) .. ',"episodes":[' .. table.concat(episodes, ",") .. "]}}"
end

local function clean_text(text, limit, what)
    check(type(text) == "string" and text ~= "" and #text <= limit, "bad " .. what .. ": " .. tostring(text))
    check(not text:find("%c"), what .. " has a control character")
    check(Xml.valid_utf8(text) == text, "invalid UTF-8 in " .. what)
end

function targets.abs(r)
    local kind, body = abs_reply(r)
    local data = AbsJson.decode(body)
    if kind == 1 then
        local tokens = AbsClient.parse_login(data)
        if tokens then
            check(AbsAccount.valid_token(tokens.access_token), "a sign-in without a usable token")
            check(tokens.refresh_token == nil or AbsAccount.valid_token(tokens.refresh_token), "a bad refresh token")
            check(not (tokens.legacy and tokens.refresh_token), "a legacy token with a refresh token")
            check(tokens.user_id == nil or AbsClient.valid_id(tokens.user_id), "a bad user id")
            local expiry = AbsAccount.token_expiry(tokens.access_token)
            check(expiry == nil or finite(expiry), "expiry " .. tostring(expiry))
        end
    elseif kind == 2 then
        local libraries = AbsClient.parse_libraries(data)
        if libraries then
            local seen = {}
            for _, library in ipairs(libraries.podcasts) do
                check(AbsClient.valid_id(library.id) and not seen[library.id], "a bad or repeated library id")
                seen[library.id] = true
                clean_text(library.name, AbsClient.MAX_TITLE_BYTES, "library name")
            end
            check(libraries.other >= 0 and libraries.other % 1 == 0, "other " .. tostring(libraries.other))
        end
    elseif kind == 3 then
        local parsed = AbsClient.parse_shows(data)
        if parsed then
            check(finite(parsed.total) and parsed.total >= 0 and parsed.total % 1 == 0, "total " .. tostring(parsed.total))
            for _, show in ipairs(parsed.shows) do
                check(AbsClient.valid_id(show.id), "a bad show id")
                clean_text(show.title, AbsClient.MAX_TITLE_BYTES, "show title")
                if show.author then clean_text(show.author, 200, "author") end
                check(show.episodes == nil or (finite(show.episodes) and show.episodes >= 0
                    and show.episodes % 1 == 0), "episodes " .. tostring(show.episodes))
            end
        end
    else
        local show = AbsClient.parse_item(data, ABS_SERVER)
        if show then
            local account = AbsAccount.new{ path = "/nonexistent/abs-fuzz" }
            account:set_server(ABS_SERVER)
            account:set_tokens{ access_token = "eyJhbGciOiJIUzI1NiJ9.e30.c2ln", legacy = true }
            local client = AbsClient.new{ account = account, http_instance = {} }
            check(AbsClient.valid_id(show.id), "a bad show id")
            check(#show.episodes <= AbsClient.MAX_EPISODES, "too many episodes")
            local guids, previous = {}, math.huge
            for _, episode in ipairs(show.episodes) do
                check(AbsClient.valid_id(episode.guid) and not guids[episode.guid], "a bad or repeated episode id")
                guids[episode.guid] = true
                check(episode.feed_url == "abs:" .. show.id, "feed_url " .. tostring(episode.feed_url))
                check(AbsClient.item_of(episode.feed_url) == show.id, "the show does not read back")
                local prefix = ABS_SERVER .. "/api/items/" .. show.id .. "/file/"
                check(episode.url:sub(1, #prefix) == prefix and episode.url:sub(#prefix + 1):match("^[%w%-_]+$"),
                    "a stream URL off the API: " .. episode.url)
                check(episode.download_url == episode.url .. "/download", "the download URL")
                check(client:owns(episode.url) and client:owns(episode.download_url), "the token could not go with it")
                check(Library.slim_episode(episode) ~= nil, "the queue would refuse it")
                clean_text(episode.title, AbsClient.MAX_TITLE_BYTES, "episode title")
                for _, field in ipairs({ "duration", "size", "published" }) do
                    local value = episode[field]
                    check(value == nil or (finite(value) and value >= 0 and value % 1 == 0), field .. " " .. tostring(value))
                end
                if episode.description then
                    check(#episode.description <= AbsClient.MAX_NOTES_BYTES * 2, "notes too long")
                    check(Xml.valid_utf8(episode.description) == episode.description, "notes not UTF-8")
                end
                local published = episode.published or 0
                check(published <= previous, "not newest first")
                previous = published
            end
        end
    end

    -- A typed address: nil, or a URL that normalizes to itself, http only on
    -- the local network, and nothing a header or a shell could trip on.
    local typed = mutate(r, r.pick(ABS_ADDRESSES), true)
    local url, why, insecure = AbsAccount.normalize_server(typed)
    if url then
        check(not url:find("[%c%s'\"\\]"), "a character that should not be in " .. url)
        check(AbsAccount.normalize_server(url) == url, "not idempotent: " .. url)
        local scheme, host = url:match("^(https?)://([^/:]+)")
        if not host then scheme, host = url:match("^(https?)://(%[[^%]]+%])") end
        check(scheme ~= nil, "no scheme: " .. url)
        check((scheme == "http") == (insecure == true), "insecure flag wrong for " .. url)
        check(scheme == "https" or AbsAccount.is_lan_host(host), "plain http off the local network: " .. url)
    else
        check(why == "empty" or why == "invalid" or why == "insecure", "an odd refusal: " .. tostring(why))
    end

    -- A corrupt account file reads as an account, or as none.
    local text = "return " .. mutate(r, '{ server = "https://abs.example.com", access_token = ' ..
        '"eyJhbGciOiJIUzI1NiJ9.e30.c2ln", refresh_token = "r123456789", username = "kevin", legacy = false }', true)
    local path = os.getenv("TMPDIR") or "/tmp"
    path = path .. "/kopod-abs-fuzz-" .. tostring(os.time()) .. ".lua"
    local handle = io.open(path, "wb")
    if handle then
        handle:write(text)
        handle:close()
        local account = AbsAccount.new{ path = path }
        os.remove(path)
        for key, value in pairs(account.data) do
            check(type(key) == "string" and type(value) ~= "table" and type(value) ~= "function", "a bad field " .. tostring(key))
        end
        check(account.data.access_token == nil or AbsAccount.valid_token(account.data.access_token), "a bad token kept")
        check(account.data.server == nil or AbsAccount.normalize_server(account.data.server) == account.data.server,
            "a bad server kept")
    end
end

local ABS_PROGRESS_SEED = [==[{"mediaProgress":[{"id":"mp-1","userId":"u1","libraryItemId":"li-1",
"episodeId":"ep-1","mediaItemId":"ep-1","mediaItemType":"podcastEpisode","duration":3600.5,"progress":0.25,
"currentTime":900.25,"isFinished":false,"hideFromContinueListening":false,"ebookLocation":null,
"lastUpdate":1797321970236,"startedAt":1797321900000,"finishedAt":null},
{"id":"mp-2","libraryItemId":"li-1","episodeId":"ep-2","duration":60,"progress":1,"currentTime":0,
"isFinished":true,"lastUpdate":1797321989265,"finishedAt":1797321989265},
{"id":"mp-3","libraryItemId":"li-9","episodeId":null,"duration":0,"currentTime":12,"lastUpdate":5}]}]==]

local ABS_QUEUE_SEED = [==[{ ["li-1/ep-1"] = { item = "li-1", episode = "ep-1", position = 900, duration = 3600,
at = 1797321970 }, ["li-1/ep-2"] = { item = "li-1", episode = "ep-2", position = 0, duration = 60, finished = true,
at = 1797321989 }, ["li-2/ep-9"] = { item = "li-2", episode = "ep-9", position = 5, at = 17 } }]==]

local function abs_progress_reply(r)
    if r.chance(0.5) then return mutate(r, ABS_PROGRESS_SEED, true) end
    local list = {}
    for index = 1, r.int(0, 20) do
        list[index] = abs_object(r, { "libraryItemId", "episodeId", "currentTime", "duration", "isFinished",
            "lastUpdate", "progress" }, function(name)
            if name == "libraryItemId" then return r.pick({ '"li-1"', '"li-1"', '"li-2"' }) end
            if name == "episodeId" then return '"ep-' .. r.int(1, 6) .. '"' end
            if name == "currentTime" or name == "duration" then
                return r.pick({ tostring(r.int(0, 9000)), tostring(r.next() * 9000), "1e400", "-3" })
            end
            if name == "isFinished" then return r.pick({ "true", "false", "1", '"yes"' }) end
            if name == "lastUpdate" then return tostring(r.int(0, 2000000000) * 1000 + r.int(0, 999)) end
        end)
    end
    return '{"mediaProgress":[' .. table.concat(list, ",") .. "]}"
end

local function check_progress(value, what)
    check(type(value) == "table", what .. " not a table")
    check(AbsClient.valid_id(value.item) and AbsClient.valid_id(value.episode), what .. ": a bad id")
    check(finite(value.position) and value.position >= 0 and value.position % 1 == 0,
        what .. ": position " .. tostring(value.position))
    check(value.duration == nil or (finite(value.duration) and value.duration >= 0),
        what .. ": duration " .. tostring(value.duration))
    check(finite(value.at) and value.at >= 0, what .. ": at " .. tostring(value.at))
    check(value.finished == nil or value.finished == true, what .. ": finished " .. tostring(value.finished))
end

local function check_progress_queue(library)
    local entries = AbsProgress.entries(library)
    check(#entries <= AbsProgress.MAX_PENDING, "the queue is over its cap")
    local keys, previous = {}, -math.huge
    for _, entry in ipairs(entries) do
        check_progress(entry, "queued")
        local key = AbsProgress.key(entry.item, entry.episode)
        check(not keys[key], "queued twice: " .. key)
        keys[key] = true
        check(entry.at >= previous, "not oldest first")
        previous = entry.at
    end
    return entries
end

function targets.abs_progress(r)
    -- The server's progress list: every place it gives is well formed and
    -- this show's.
    local data = AbsJson.decode(abs_progress_reply(r))
    local by_episode = AbsProgress.parse_list(data, "li-1")
    for episode_id, value in pairs(by_episode) do
        check_progress(value, "pulled")
        check(value.item == "li-1" and value.episode == episode_id, "another show's place")
        check(value.duration == nil or value.duration == 0 or value.position <= value.duration, "past the end")
    end

    -- A corrupt saved queue reads as a well-formed one, and survives a save.
    local dir = (os.getenv("TMPDIR") or "/tmp")
    local path = dir .. "/kopod-abs-progress-fuzz-" .. tostring(os.time()) .. ".lua"
    local handle = io.open(path, "wb")
    if not handle then return end
    handle:write("return { abs_progress = " .. mutate(r, ABS_QUEUE_SEED, true) .. " }")
    handle:close()
    local library = Library.new{ path = path, download_dir = dir }
    local before = check_progress_queue(library)

    -- Then a run of notes, pulls and flush results in any order.
    local episodes = {}
    for index = 1, 6 do
        episodes[index] = { feed_url = "abs:li-1", guid = "ep-" .. index, duration = r.pick({ 3600, 60, nil, 0 }) }
    end
    local now = r.int(0, 2e9)
    for _ = 1, r.int(1, 12) do
        local action = r.int(1, 4)
        local episode = r.pick(episodes)
        now = now + r.int(-100, 1000)
        if action == 1 then
            library:episode(episode).position = r.pick({ r.int(0, 4000), 0 / 0, -5, "x" })
            AbsProgress.note(library, episode, now)
        elseif action == 2 then
            AbsProgress.apply_pulled(library, episodes, by_episode, function() return r.chance(0.2) end)
        elseif action == 3 then
            local results = {}
            for index, entry in ipairs(AbsProgress.entries(library)) do
                results[index] = { key = r.chance(0.9) and AbsProgress.key(entry.item, entry.episode) or "junk",
                    at = r.chance(0.8) and entry.at or entry.at + 1,
                    action = r.pick({ "sent", "server", "drop", "keep", "odd" }),
                    seen = r.pick({ now, 0 / 0, nil }),
                    server = r.chance(0.5) and { item = entry.item, episode = entry.episode, position = r.int(0, 99),
                        at = now } or r.pick({ "x", { item = "../x" } }) }
            end
            local summary = AbsProgress.apply_results(library, results)
            check(summary.sent + summary.dropped + summary.kept + summary.adopted <= #results, "a result counted twice")
        else
            local verdict = AbsProgress.resolve({ at = r.pick({ now, nil, "x" }), pending = r.chance(0.5) },
                r.pick({ nil, now, now - 5 }), r.chance(0.7) and { at = now + r.int(-5, 5) } or nil)
            check(verdict == "server" or verdict == "local" or verdict == "same", "verdict " .. tostring(verdict))
        end
        check_progress_queue(library)
        for _, ep in ipairs(episodes) do
            local state = library.data.episodes_by_feed["abs:li-1"] and library.data.episodes_by_feed["abs:li-1"][ep.guid]
            if state then
                check(state.abs_seen == nil or finite(state.abs_seen), "abs_seen " .. tostring(state.abs_seen))
            end
        end
    end
    library:save()
    local reloaded = Library.new{ path = path, download_dir = dir }
    os.remove(path)
    local after = check_progress_queue(library)
    local again = check_progress_queue(reloaded)
    check(#after == #again, "the queue changed on a save and reload")
    for index, entry in ipairs(after) do
        check(AbsProgress.key(entry.item, entry.episode) == AbsProgress.key(again[index].item, again[index].episode)
            and entry.position == again[index].position and entry.at == again[index].at, "a queued place changed")
    end
    check(#before <= AbsProgress.MAX_PENDING, "the cap")
end

local SLEEP_DURATIONS = { 0, -1, 0 / 0, math.huge, "30", {}, true, 1e9, 0.01, 1 }
local SLEEP_POSITIONS = { "x", "", "nan", "-5", "inf", "1e400", false }

function targets.sleep(r)
    local now = r.int(0, 1e6)
    local timer = SleepTimer.new{ clock = function() return now end, fade_seconds = r.pick({ 60, 60, 10, 0 }) }
    local player = {
        state = r.chance(0.8) and "playing" or "paused",
        position = r.next() * 4000, speed = r.pick(Speed.STEPS), volume = r.int(0, 100),
        caps = { volume = r.chance(0.7) }, variable = r.chance(0.8), junk = false,
    }
    function player:capabilities() return self.caps end
    function player:can_change_speed() return self.variable end
    function player:set_volume(level)
        check(type(level) == "number" and level == level, "set a junk volume")
        self.volume = level
    end
    local function report()
        player.status = { elapsed = player.junk and r.pick(SLEEP_POSITIONS) or tostring(math.floor(player.position)) }
    end
    report()
    local function rate() return player.variable and player.speed or 1 end

    local duration = r.chance(0.8) and r.int(60, 7200) or r.pick(SLEEP_DURATIONS)
    local raw = {}
    for index = 1, r.int(0, 8) do
        raw[index] = r.chance(0.9) and { start = r.next() * 7200 } or { start = r.pick(SLEEP_DURATIONS) }
    end
    local chapters = r.chance(0.8) and Chapters.normalize(raw) or r.pick({ {}, false, raw })
    if chapters == false then chapters = nil end

    -- The model: wall seconds a minutes timer has left, and the volume to
    -- come back to.
    local model_left, volume_before, manual = nil, nil, false

    for _ = 1, r.int(1, 200) do
        local action = r.int(1, 24)
        if action == 1 then
            local minutes = r.chance(0.8) and r.pick(SleepTimer.CHOICES) / r.pick({ 1, 15, 60 }) or r.pick(SLEEP_DURATIONS)
            local was_active = timer:is_active()
            if timer:start_minutes(minutes, player) then
                model_left, volume_before, manual = minutes * 60, player.volume, false
            else
                check(timer:is_active() == was_active, "a refused start changed the timer")
            end
        elseif action == 2 or action == 3 then
            local ok
            if action == 2 then
                ok = timer:start_chapter(chapters, duration, player)
            else
                ok = timer:start_episode(duration, player)
            end
            if ok then
                model_left, volume_before, manual = nil, player.volume, false
                check(timer.target > (tonumber(player.status.elapsed) or -1), "a stop behind the position")
            end
        elseif action == 4 then
            local was_fading, base = timer:is_fading(), timer.fade_base
            timer:cancel(player)
            if was_fading and not manual then check(player.volume == base, "cancel did not restore the volume") end
            model_left = nil
        elseif action == 5 then
            player.state = player.state == "paused" and "playing" or "paused"
            timer:observe(player.state)
        elseif action == 6 then
            player.speed = r.pick(Speed.STEPS)
        elseif action == 7 then
            player.position = r.chance(0.9) and r.next() * 8000 or 0
            report()
        elseif action == 8 then
            player.volume = r.int(0, 100)
            manual = true
        elseif action == 9 then
            player.junk = r.chance(0.3)
            report()
        else
            -- Time passes: a second at a time near the end, or a background
            -- interval, or a long gap with no tick in between.
            local dt = r.chance(0.6) and 1 or r.chance(0.7) and r.int(2, 5) or r.int(6, 900)
            now = now + dt
            if player.state == "playing" then player.position = player.position + dt * rate() end
            report()
            if model_left and player.state ~= "paused" then model_left = model_left - dt end
            local mode, target = timer.mode, timer.target
            local result = timer:tick(player)
            local at = tonumber(player.status.elapsed)
            if result == "expired" then
                if mode == "minutes" then
                    check(model_left <= 0, "a minutes timer fired with " .. tostring(model_left) .. " s left")
                else
                    check(at and at >= timer.target, "fired before its stop: at " .. tostring(at) ..
                        ", stop " .. tostring(timer.target))
                end
                -- What the owner does: stop, then cancel.
                local base = timer.fade_base
                player.state = "stopped"
                timer:cancel(player)
                if base and not manual then check(player.volume == base, "the fade was not put back") end
                if not manual and volume_before then
                    check(player.volume == volume_before, "the volume changed across the timer")
                end
                model_left = nil
                player.state = "playing"
                timer:observe("playing")
            elseif mode == "minutes" then
                check(model_left > 0, "a minutes timer outlived its time: " .. tostring(model_left))
                check(math.abs(timer:remaining(player) - model_left) < 1e-6,
                    string.format("time left %s, should be %s", tostring(timer:remaining(player)), tostring(model_left)))
            elseif mode and at and not player.junk then
                check(at < timer.target or target ~= timer.target or timer.mode == "chapter",
                    "past the stop and did not fire")
            end
            if result == "fading" and not manual then
                -- The level follows the time left (a slower speed or a step
                -- back raises it again), and never passes where it began.
                local base = timer.fade_base
                local expected = math.min(base, math.floor(base * timer:remaining(player)
                    / math.max(1, timer.fade_length)))
                check(player.volume == expected, string.format("faded to %s, not %s", player.volume, expected))
                check(player.volume <= base and base == volume_before, "faded above the start")
            end
        end

        -- Always.
        local remaining = timer:remaining(player)
        check((remaining == nil) == not timer:is_active(), "time left and being on disagree")
        if remaining then
            check(finite(remaining) and remaining >= 0, "time left " .. tostring(remaining))
            local minutes = timer:remaining_minutes(player)
            check(minutes == math.floor(minutes) and minutes >= 0, "minutes " .. tostring(minutes))
            check(type(timer:describe(player)) == "string", "no description")
        end
        local wake = timer:next_wake(player)
        check(wake == nil or (finite(wake) and wake >= 0), "wake " .. tostring(wake))
        if timer.mode == "chapter" or timer.mode == "episode" then
            local known = timer.target == timer.duration
            for _, chapter in ipairs(timer.chapters or {}) do
                if chapter.start == timer.target then known = true end
            end
            check(known, "a stop that is neither a chapter start nor the end: " .. tostring(timer.target))
        end
        check(player.volume >= 0 and player.volume <= 100, "volume out of range: " .. tostring(player.volume))
    end
end


-- Audiobookshelf books ---------------------------------------------------------------

local BOOK_SEED = '{"id":"5fa265c2-211e-4b7e-b50f-4fc8a73ad7c2","mediaType":"book","media":{"metadata":' ..
    '{"title":"Book One","authors":[{"id":"a1","name":"Ada Tone"}],"narrators":["Nat Reader"],' ..
    '"series":[{"id":"s1","name":"Sine Series","sequence":"1"}],"description":"<p>A <b>test</b> book.</p>",' ..
    '"authorName":"Ada Tone","seriesName":"Sine Series #1","publishedYear":"2026"},"duration":190,' ..
    '"chapters":[{"id":0,"start":0,"end":90,"title":"Part 1"},{"id":1,"start":90,"end":190,"title":"Part 2"}],' ..
    '"tracks":[{"index":1,"ino":"162638554","startOffset":0,"duration":90,"metadata":{"ext":".mp3","size":360461}},' ..
    '{"index":2,"ino":"162638555","startOffset":90,"duration":100,"metadata":{"ext":".mp3","size":400481}}]}}'

local BOOKS_SEED = '{"results":[{"id":"b1","mediaType":"book","media":{"metadata":{"title":"Book One",' ..
    '"authorName":"Ada Tone, Bea Hum","seriesName":"Sine Series #1, Other #2.5"},"numTracks":2,"duration":190}},' ..
    '{"id":"b2","mediaType":"book","media":{"metadata":{"title":"Book Two","authorName":"","seriesName":""},' ..
    '"numAudioFiles":1,"duration":30}}],"total":2}'

--- A book item built at random: files of any length (or none), odd inos and
-- extensions, chapters anywhere, metadata of any type.
local function book_reply(r)
    if r.chance(0.3) then return mutate(r, BOOK_SEED, true) end
    local tracks = {}
    for index = 1, r.int(0, 30) do
        tracks[index] = abs_object(r, { "index", "ino", "duration", "metadata", "exclude" }, function(name)
            if name == "ino" then return r.chance(0.5) and ('"' .. r.int(1, 99) .. '"') or tostring(r.int(1, 99)) end
            if name == "duration" then
                return r.chance(0.8) and string.format("%.3f", r.int(1, 40000) / r.int(1, 7)) or abs_value(r, 1)
            end
            if name == "metadata" then
                return '{"ext":' .. r.pick({ '".mp3"', '".m4b"', '"mp3"', '".toolongext"', '"../x"', '"."' }) ..
                    ',"size":' .. abs_value(r, 1) .. "}"
            end
            if name == "exclude" then return r.chance(0.9) and "false" or "true" end
        end)
    end
    local chapters = {}
    for index = 1, r.int(0, 20) do
        chapters[index] = abs_object(r, { "id", "start", "end", "title" }, function(name)
            if name == "start" then return tostring(r.int(0, 100000)) end
        end)
    end
    local metadata = abs_object(r, { "title", "authors", "narrators", "series", "description", "authorName",
        "seriesName", "publishedYear" }, function(name)
        if name == "authors" then return '[{"id":"a1","name":' .. abs_value(r, 1) .. "}]" end
        if name == "series" then
            return '[{"id":"s1","name":' .. abs_value(r, 1) .. ',"sequence":' .. abs_value(r, 1) .. "}]"
        end
        if name == "narrators" then return "[" .. abs_value(r, 1) .. "]" end
    end)
    return '{"id":' .. (r.chance(0.9) and '"li-1"' or abs_value(r, 1)) .. ',"mediaType":' ..
        (r.chance(0.9) and '"book"' or abs_value(r, 1)) .. ',"media":{"metadata":' .. metadata ..
        ',"chapters":[' .. table.concat(chapters, ",") .. '],"' .. (r.chance(0.8) and "tracks" or "audioFiles") ..
        '":[' .. table.concat(tracks, ",") .. "]}}"
end

function targets.abs_books(r)
    local Timeline = require("timeline")
    local book = AbsClient.parse_book(AbsJson.decode(book_reply(r)), ABS_SERVER)
    if book then
        check(AbsClient.valid_id(book.guid) and book.feed_url == "abs:" .. book.guid, "bad ids")
        check(AbsClient.is_book(book), "a book that does not read as one")
        clean_text(book.title, AbsClient.MAX_TITLE_BYTES, "book title")
        local prefix = ABS_SERVER .. "/api/items/" .. book.guid .. "/file/"
        local files = book.tracks or { { url = book.url, download_url = book.download_url, duration = book.duration } }
        check(book.tracks == nil or #book.tracks >= 2, "a book of one file with tracks")
        for _, track in ipairs(files) do
            check(track.url:sub(1, #prefix) == prefix and track.url:sub(#prefix + 1):match("^[%w%-_]+$"),
                "a file URL off the API: " .. track.url)
            check(track.download_url == track.url .. "/download", "the download URL")
            check(finite(track.duration) and track.duration > 0, "duration " .. tostring(track.duration))
            check(track.ext == nil or track.ext:match("^%w+$") and #track.ext <= 5, "ext " .. tostring(track.ext))
        end
        if book.tracks then
            local laid = Timeline.normalize(book.tracks)
            check(laid ~= nil, "the files do not lay out")
            check(math.abs(Timeline.total(laid) - book.duration) <= 0.5 + 1e-9, "the length does not add up")
            local place = r.int(0, math.floor(book.duration))
            local index, offset = Timeline.locate(laid, place)
            check(math.abs(Timeline.position(laid, index, offset) - math.min(place, Timeline.total(laid))) < 1e-6,
                "a place did not come back")
        end
        local previous = -1
        for _, chapter in ipairs(book.chapter_list or {}) do
            check(chapter.start > previous and chapter.start < book.duration + 1, "chapter at " .. chapter.start)
            previous = chapter.start
        end
        local queued = require("abs.source").queue_episode(book)
        local slim = Library.slim_episode(queued)
        check(slim ~= nil, "the queue would refuse it")
        check((slim.tracks and #slim.tracks or 0) == (book.tracks and #book.tracks or 0), "files lost in the queue")
        check(type(book.description) == "string" and Xml.valid_utf8(book.description) == book.description,
            "the detail is not UTF-8")
    end

    local listed = AbsClient.parse_books(AbsJson.decode(r.chance(0.9) and mutate(r, BOOKS_SEED, true) or BOOKS_SEED))
    if listed then
        for _, entry in ipairs(listed.books) do
            check(AbsClient.valid_id(entry.id), "a bad book id")
            clean_text(entry.title, AbsClient.MAX_TITLE_BYTES, "book title")
            for _, name in ipairs(entry.authors) do clean_text(name, 200, "author") end
            for _, series in ipairs(entry.series) do
                clean_text(series.name, 200, "series")
                check(series.sequence == nil or series.sequence:match("^[%w%.%-]+$"), "sequence")
            end
        end
        local groups = require("abs.books").by_series(listed.books)
        for _, group in ipairs(groups) do require("abs.books").series_order(group.books, group.name) end
    end
end

--- An RSS item for the guid and redirect targets: a guid from a small pool,
-- so repeats are common, and an audio URL from another.
local function pooled_item(r, index)
    local guid = r.chance(0.15) and "" or ("<guid>" .. r.pick({ "a", "b", "a#x", "c", " a ", "<![CDATA[b]]>" })
        .. "</guid>")
    return string.format('<item><title>T%d</title>%s<pubDate>%s</pubDate><enclosure url="%s"/></item>',
        index, guid, r.pick({ "15 Jan 2026", "", "junk" }),
        r.pick({ "http://x.example/1.mp3", "2.mp3", "http://x.example/3.mp3?x=1" }))
end

function targets.guids(r)
    local items = {}
    for index = 1, r.int(1, 25) do items[index] = pooled_item(r, index) end
    local document = "<rss><channel><title>x</title>" .. table.concat(items) .. "</channel></rss>"
    if r.chance(0.3) then document = mutate(r, document, true) end
    local function keys(cap)
        local feed = Parser.parse(document, { base_url = "https://x.example/f", max_episodes = cap })
        local out = {}
        for index, episode in ipairs(feed and feed.episodes or {}) do out[index] = episode.guid end
        return out
    end
    local full = keys()
    local seen = {}
    for _, guid in ipairs(full) do
        check(not seen[guid], "a guid repeated: " .. guid)
        seen[guid] = true
    end
    -- A capped parse is a prefix of the full one, keys and all.
    local cap = r.int(1, math.max(1, #full))
    for index, guid in ipairs(keys(cap)) do check(full[index] == guid, "a capped parse renamed " .. guid) end
end

function targets.dates(r)
    local DateTime = require("feed.datetime")
    local seeds = { "Tue, 15 Jan 2026 04:47:54 +0000", "Tuesday, 15 Jan 26 04:47 GMT", "2026-01-15T04:47:54.5+05:30",
        "15 January 2026", "2026-01-15", "1:02:03", "62:03.5", "3723" }
    local text = mutate(r, r.pick(seeds), true)
    local epoch = DateTime.parse(text)
    check(epoch == nil or (finite(epoch) and epoch % 1 == 0), "a date that is not a whole number: " .. tostring(epoch))
    -- Four-digit years and offsets within a day: inside years 0-9999 give or take one.
    check(epoch == nil or (epoch > -62200000000 and epoch < 253500000000), "a date out of range: " .. tostring(epoch))
    local duration = DateTime.parse_duration(text)
    check(duration == nil or (finite(duration) and duration >= 0 and duration % 1 == 0),
        "a bad duration: " .. tostring(duration))
    check(duration == nil or DateTime.format_duration(duration) == nil or duration == 0
        or DateTime.parse_duration(DateTime.format_duration(duration)) == duration, "a duration did not round-trip")
end

--- Random queues, up next lists, states and permanent redirects: once a URL
-- has moved, nothing is left under it, every entry is listed once, and an
-- episode table from before the moves still finds its state.
function targets.redirects(r)
    local library = setmetatable({
        download_dir = "/fuzz/podcasts",
        data = { subscriptions = {}, episode_state = {}, episodes_by_feed = {} },
    }, Library)
    local urls = { "http://a.example/f", "https://a.example/f", "https://b.example/f", "https://c.example/f" }
    for _, url in ipairs(urls) do
        if r.chance(0.7) then library:subscribe(url, { title = url }) end
    end
    local stale = {}
    for index = 1, r.int(0, 20) do
        local episode = { feed_url = r.pick(urls), guid = r.pick({ "a", "b", "c", "d" }), title = "t" .. index,
            url = "http://x.example/" .. index .. ".mp3", duration = 600 }
        local choice = r.int(1, 4)
        if choice == 1 then Queue.add(library, episode, index)
        elseif choice == 2 then UpNext.add(library, episode, index)
        elseif choice == 3 then library:set_position(episode, r.int(1, 500))
        else library:set_played(episode, r.chance(0.5)) end
        stale[#stale + 1] = episode
    end
    local moved = {}
    for _ = 1, r.int(1, 4) do
        local from, to = r.pick(urls), r.pick(urls)
        if library:find(from) and from ~= to then
            library:rename_feed(from, to)
            moved[from] = true
            moved[to] = nil
        end
    end
    for _, list in ipairs({ Queue.entries(library), UpNext.entries(library) }) do
        local keys = {}
        for _, entry in ipairs(list) do
            check(not moved[entry.feed_url], "an entry left under a moved URL")
            local key = entry.feed_url .. "\0" .. entry.guid
            check(not keys[key], "an entry listed twice")
            keys[key] = true
        end
    end
    for url in pairs(moved) do
        check(library.data.episodes_by_feed[url] == nil, "state left under a moved URL")
        check(library:current_feed_url(url) ~= url, "a moved URL does not follow its move")
    end
    for _, episode in ipairs(stale) do
        -- Reading through a stale table neither raises nor makes state under
        -- a moved URL.
        library:position(episode)
        library:is_played(episode)
        local current = library:current_feed_url(episode.feed_url)
        check(not moved[current], "current_feed_url ends at a moved URL")
    end
    for url in pairs(moved) do
        check(library.data.episodes_by_feed[url] == nil, "reading made state under a moved URL")
    end
end

Fuzz.targets = targets

local TARGET_ORDER = { "xml", "feed", "opml", "transcript", "chapters", "retention", "autorefresh", "queue",
    "upnext", "scrub", "speed", "sleep", "search", "abs", "abs_progress", "abs_books", "guids", "dates",
    "redirects" }

--- Runs one case. Raises on a failed property or on a slow case.
function Fuzz.replay(target, seed, index)
    local body = targets[target]
    if not body then error("no fuzz target " .. tostring(target), 0) end
    local started = os.clock()
    body(rng(case_seed(target, seed, index)))
    local elapsed = os.clock() - started
    if elapsed >= 0.5 then
        error(string.format("case took %.2f s (quadratic?)", elapsed), 0)
    end
end

--- Runs `iterations` cases of each target (or only `only`) for one seed.
-- Returns the failures, at most one per target.
function Fuzz.run(iterations, seed, only)
    local failures = {}
    for _, target in ipairs(TARGET_ORDER) do
        if not only or only == "all" or only == target then
            for index = 1, iterations do
                local ok, err = pcall(Fuzz.replay, target, seed, index)
                if not ok then
                    failures[#failures + 1] = {
                        target = target, seed = seed, index = index, err = tostring(err),
                    }
                    break
                end
            end
        end
    end
    return failures
end

Fuzz.TARGET_ORDER = TARGET_ORDER

return Fuzz

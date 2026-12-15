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
  retention  random libraries (corrupt values, paths outside the download
             folder, shared files, a playing episode) through a sweep: nothing
             outside the folder is removed, the playing episode survives, a
             partly played one goes only as the oldest past the cap, and a
             second sweep deletes nothing more

Inputs are seed documents put through random mutations (splices of XML
fragments, entities, quotes, stray brackets, byte order marks, invalid UTF-8,
truncation), and now and then one token repeated thousands of times, which is
what finds quadratic scans. Every case must also finish in under half a second.

Every case is a pure function of (target, seed, index), so a failure prints the
exact command that replays it. A short fixed slice runs in `just test`
(spec/fuzz_spec.lua); `just fuzz` runs as long as you like:

    luajit tools/fuzz.lua [iterations] [seed] [target]
]]

local Library = require("library")
local Opml = require("feed.opml")
local Parser = require("feed.parser")
local Retention = require("retention")
local Transcript = require("feed.transcript")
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

local function mutate(r, document)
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
            if r.chance(0.15) then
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
<enclosure url="ep1.mp3" type="audio/mpeg" length="29360128"/></item>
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

local DOWNLOADS = "/fuzz/podcasts"
local NASTY_PATHS = {
    "/fuzz/podcasts/../library.lua", "/fuzz/podcasts", "/fuzz/podcasts/", "/fuzz/podcastsX/a.mp3",
    "/fuzz/podcasts/./a.mp3", "/fuzz/podcasts//a.mp3", "/etc/passwd", "relative.mp3", "",
    "/fuzz/podcasts/sub/../../x", "/fuzz/podcasts/a\0b.mp3",
}
local ODD_VALUES = { 0 / 0, math.huge, -math.huge, -5, "12", "x", true, {}, 1e300 }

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
                downloaded_at = odd_or(now - r.int(0, 60) * 86400 - r.int(0, 3)),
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
            states[guid] = state
            if path and not playing and r.chance(0.08) then
                playing = { feed_url = url, guid = guid }
                if r.chance(0.5) then playing_path = path end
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
        for guid, state in pairs(states) do before[url][guid] = { path = state.path } end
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
        local survivors = {}
        for guid, state in pairs(states) do
            local was = before[url][guid].path
            if state.path then survivors[#survivors + 1] = { guid = guid, state = state } end
            if was and not state.path then
                check(settings.enabled, "deleted while retention was off")
                check(subscribed[url], "deleted from an unsubscribed show")
                check(not (playing and playing.feed_url == url and playing.guid == guid),
                    "deleted the playing episode")
                check(not (playing_path and was == playing_path), "deleted the file the player has open")
                check(library:in_download_dir(was), "forgot a download outside the folder")
                local played_at = tonumber(state.played_at)
                if played_at and (played_at ~= played_at or played_at == math.huge
                    or played_at == -math.huge) then played_at = nil end
                local played_out = state.played == true and grace
                    and ((not played_at and grace == 0)
                        or (played_at and now - played_at >= grace * 86400))
                if not played_out then
                    check(keep > 0, "deleted with no rule that applies")
                end
            end
        end
        if subscribed[url] and settings.enabled and keep > 0 then
            -- Past the cap, only the playing episode and partly played ones
            -- with something older surviving may remain.
            local inside = {}
            for _, survivor in ipairs(survivors) do
                if library:in_download_dir(survivor.state.path) then inside[#inside + 1] = survivor end
            end
            if #inside > keep then
                for _, survivor in ipairs(inside) do
                    local state = survivor.state
                    local protected = (playing and playing.feed_url == url and playing.guid == survivor.guid)
                        or (playing_path and state.path == playing_path)
                        or (state.played ~= true and (tonumber(state.position) or 0) > 0)
                    if not protected then
                        -- An unprotected survivor must be among the newest `keep`.
                        local newer_count = 0
                        local time = tonumber(state.downloaded_at)
                        if not time or time ~= time or time == math.huge or time == -math.huge then time = 0 end
                        for _, other in ipairs(inside) do
                            local other_time = tonumber(other.state.downloaded_at)
                            if not other_time or other_time ~= other_time or other_time == math.huge
                                or other_time == -math.huge then other_time = 0 end
                            if other_time > time or (other_time == time and other.guid < survivor.guid) then
                                newer_count = newer_count + 1
                            end
                        end
                        check(newer_count < keep, "an unprotected download survived past the cap")
                    end
                end
            end
        end
    end
end

Fuzz.targets = targets

local TARGET_ORDER = { "xml", "feed", "opml", "transcript", "retention" }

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

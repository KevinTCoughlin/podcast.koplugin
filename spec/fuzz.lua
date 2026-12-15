--[[--
Seeded property fuzzing for everything that reads data a publisher, another
app or a hand-edited file wrote.

  xml        the pull parser: never raises, always terminates
  feed       RSS/Atom through the parser: episodes always carry what the UI and
             the downloader rely on, and numbers are finite
  opml       OPML import: only http(s) feed URLs, clean titles, no duplicates,
             and export then import gives the same list back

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

Fuzz.targets = targets

local TARGET_ORDER = { "xml", "feed", "opml" }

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

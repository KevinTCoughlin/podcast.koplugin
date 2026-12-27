local Library = require("library")
local Opml = require("feed.opml")
local Xml = require("feed.xml")

local TEMP_ROOT = (os.getenv("TMPDIR") or "/tmp") .. "/kopod-opml-spec-" .. tostring(os.time())
local counter = 0

local function fresh_library()
    counter = counter + 1
    local dir = TEMP_ROOT .. "/" .. counter
    os.execute("mkdir -p '" .. dir .. "'")
    return Library.new{ path = dir .. "/library.lua", download_dir = dir .. "/episodes" }, dir
end

local function urls(result)
    local out = {}
    for index, feed in ipairs(result.feeds) do out[index] = feed.url end
    return table.concat(out, " ")
end

-- Shaped like what Apple Podcasts, Overcast and Pocket Casts write.
local EXPORT = [==[<?xml version="1.0" encoding="UTF-8"?>
<opml version="1.1">
  <head><title>Podcast Subscriptions</title></head>
  <body>
    <outline text="feeds">
      <outline type="rss" text="Planet Money" title="Planet Money"
               xmlUrl="https://feeds.npr.org/510289/podcast.xml" htmlUrl="https://npr.org"/>
      <outline text="News">
        <outline type="rss" text="The Daily" xmlUrl="https://feeds.simplecast.com/54nAGcIl"/>
      </outline>
    </outline>
  </body>
</opml>]==]

describe("Opml.parse", function()
    it("finds feeds at any depth of nesting", function()
        local result = Opml.parse(EXPORT)
        assert_.len(2, result.feeds)
        assert_.equal("https://feeds.npr.org/510289/podcast.xml", result.feeds[1].url)
        assert_.equal("Planet Money", result.feeds[1].title)
        assert_.equal("The Daily", result.feeds[2].title)
        assert_.equal("Podcast Subscriptions", result.title)
    end)

    it("matches xmlUrl whatever its letter case", function()
        local result = Opml.parse([[<opml><body>
            <outline text="a" XMLURL="http://a.example/feed"/>
            <outline text="b" xmlurl="http://b.example/feed"/>
        </body></opml>]])
        assert_.equal("http://a.example/feed http://b.example/feed", urls(result))
    end)

    it("takes url on a feed outline, but not on a link or an include", function()
        local result = Opml.parse([[<opml><body>
            <outline type="rss" text="rss" url="http://a.example/feed"/>
            <outline text="untyped" url="http://b.example/feed"/>
            <outline type="link" text="a web page" url="http://c.example/"/>
            <outline type="include" text="another opml" url="http://d.example/list.opml"/>
        </body></opml>]])
        assert_.equal("http://a.example/feed http://b.example/feed", urls(result))
    end)

    it("decodes entities in titles and URLs", function()
        local result = Opml.parse([[<opml><body>
            <outline text="Tom &amp; Jerry&#8217;s &quot;Show&quot;"
                     xmlUrl="https://x.example/feed?a=1&amp;b=2"/>
        </body></opml>]])
        assert_.equal("Tom & Jerry\226\128\153s \"Show\"", result.feeds[1].title)
        assert_.equal("https://x.example/feed?a=1&b=2", result.feeds[1].url)
    end)

    it("keeps an outline whose title has a literal > in it", function()
        -- Legal XML; an attribute value may contain ">".
        local result = Opml.parse([[<opml><body>
            <outline text="Before > After" xmlUrl="https://x.example/feed"/>
        </body></opml>]])
        assert_.len(1, result.feeds)
        assert_.equal("Before > After", result.feeds[1].title)
    end)

    it("strips a UTF-8 byte order mark", function()
        local result = Opml.parse("\239\187\191" .. EXPORT)
        assert_.len(2, result.feeds)
    end)

    it("reads a UTF-16 file with either byte order", function()
        local function utf16(text, little)
            local out = { little and "\255\254" or "\254\255" }
            for char in text:gmatch(".") do
                out[#out + 1] = little and (char .. "\0") or ("\0" .. char)
            end
            return table.concat(out)
        end
        local doc = '<opml><body><outline text="A" xmlUrl="http://a.example/f"/></body></opml>'
        assert_.equal("http://a.example/f", Opml.parse(utf16(doc, true)).feeds[1].url)
        assert_.equal("http://a.example/f", Opml.parse(utf16(doc, false)).feeds[1].url)
    end)

    it("decodes a file that declares Latin-1", function()
        local result = Opml.parse('<?xml version="1.0" encoding="ISO-8859-1"?>' ..
            '<opml><body><outline text="Caf\233" xmlUrl="http://a.example/f"/></body></opml>')
        assert_.equal("Caf\195\169", result.feeds[1].title)
    end)

    it("keeps valid UTF-8 intact even when the XML declaration claims ISO-8859-1", function()
        local result = Opml.parse('<?xml version="1.0" encoding="ISO-8859-1"?>' ..
            '<opml><body><outline text="Caf\195\169" xmlUrl="http://a.example/f"/></body></opml>')
        assert_.equal("Caf\195\169", result.feeds[1].title)
    end)

    it("decodes Windows-1252 punctuation bytes instead of emitting C1 control characters", function()
        local result = Opml.parse('<?xml version="1.0" encoding="windows-1252"?>' ..
            '<opml><body><outline text="\147Show\148 \151 \128" xmlUrl="http://a.example/f"/></body></opml>')
        assert_.equal("\226\128\156Show\226\128\157 \226\128\148 \226\130\172", result.feeds[1].title)
    end)

    it("replaces broken UTF-8 in a title rather than passing it on", function()
        local result = Opml.parse('<opml><body><outline text="A\255B\195" ' ..
            'xmlUrl="http://a.example/f"/></body></opml>')
        assert_.equal("A?B?", result.feeds[1].title)
    end)

    it("drops the second copy of a feed, however it is spelled", function()
        local result = Opml.parse([[<opml><body>
            <outline text="one" xmlUrl="https://X.example/feed"/>
            <outline text="two" xmlUrl="http://x.example/feed"/>
            <outline text="three" xmlUrl="https://x.example:443/feed#top"/>
            <outline text="four" xmlUrl="feed://x.example/feed"/>
            <outline text="other" xmlUrl="https://x.example/other"/>
        </body></opml>]])
        assert_.equal("https://x.example/feed https://x.example/other", urls(result))
        assert_.equal(3, result.duplicates)
    end)

    it("undoes the subscribe-scheme spellings", function()
        assert_.equal("http://a.example/f", Opml.normalize_url("feed://a.example/f"))
        assert_.equal("https://a.example/f", Opml.normalize_url("feed:https://a.example/f"))
        assert_.equal("http://a.example/f", Opml.normalize_url("itpc://a.example/f"))
        assert_.equal("http://a.example/f", Opml.normalize_url("PCAST://a.example/f"))
        assert_.equal("https://a.example/F", Opml.normalize_url("  HTTPS://A.EXAMPLE/F \n"))
    end)

    it("percent-encodes non-ASCII in the path, and refuses it in the host", function()
        -- Found by fuzzing: raw bytes survived import, and export then turned
        -- the invalid ones into "?", so a round trip changed the URL.
        assert_.equal("https://a.example/caf%C3%A9?q=%FF",
            Opml.normalize_url("https://a.example/caf\195\169?q=\255"))
        assert_.nil_(Opml.normalize_url("https://caf\195\169.example/f"))
        -- And the length limit holds after encoding, or an exported URL
        -- would not import again.
        assert_.nil_(Opml.normalize_url("https://a.example/" .. string.rep("\194\160", 400)))
    end)

    it("skips what is not an http feed URL", function()
        local result = Opml.parse([[<opml><body>
            <outline text="a" xmlUrl="javascript:alert(1)"/>
            <outline text="b" xmlUrl="file:///etc/passwd"/>
            <outline text="c" xmlUrl="/relative/feed.xml"/>
            <outline text="d" xmlUrl="http://a.example/with space"/>
            <outline text="e" xmlUrl="http://user:pw@a.example/f"/>
            <outline text="f" xmlUrl=""/>
            <outline text="ok" xmlUrl="http://a.example/f"/>
        </body></opml>]])
        assert_.equal("http://a.example/f", urls(result))
        assert_.equal(6, result.skipped)
    end)

    it("falls back to the title attribute, then to nothing", function()
        local result = Opml.parse([[<opml><body>
            <outline title="By title" xmlUrl="http://a.example/1"/>
            <outline text="   " xmlUrl="http://a.example/2"/>
        </body></opml>]])
        assert_.equal("By title", result.feeds[1].title)
        assert_.nil_(result.feeds[2].title)
    end)

    it("caps a title's length on a character boundary", function()
        local long = string.rep("\195\169", 400)
        local result = Opml.parse('<opml><body><outline text="' .. long ..
            '" xmlUrl="http://a.example/1"/></body></opml>')
        local title = result.feeds[1].title
        assert_.truthy(#title <= 300)
        assert_.equal(title, Opml.valid_utf8(title))
    end)

    it("accepts outlines that are not self-closed", function()
        local result = Opml.parse([[<opml><body>
            <outline text="a" xmlUrl="http://a.example/1"></outline>
            <outline text="b" xmlUrl="http://a.example/2">
        </body></opml>]])
        assert_.len(2, result.feeds)
    end)

    it("rejects a document that is not OPML", function()
        assert_.nil_((Opml.parse("<rss><channel/></rss>")))
        assert_.nil_((Opml.parse("")))
        assert_.nil_((Opml.parse(nil)))
    end)

    it("refuses a file too large to be a subscription list", function()
        local saved = Opml.MAX_BYTES
        Opml.MAX_BYTES = 100
        local result, err = Opml.parse(EXPORT)
        Opml.MAX_BYTES = saved
        assert_.nil_(result)
        assert_.contains(err, "too large")
    end)

    it("stays linear on hostile input", function()
        local outlines = string.rep('<outline text="x>y" a="', 5000)
        assert_.quick("unclosed quoted values", function()
            Opml.parse("<opml><body>" .. outlines .. "</body></opml>")
        end)
        assert_.quick("many > inside values", function()
            Opml.parse('<opml><body><outline ' .. string.rep('a=">" ', 8000) ..
                'xmlUrl="http://a.example/f"/></body></opml>')
        end)
        assert_.quick("a long run of feeds", function()
            local parts = {}
            for index = 1, 20000 do
                parts[index] = '<outline text="t" xmlUrl="http://a.example/' .. index .. '"/>'
            end
            local result = Opml.parse("<opml><body>" .. table.concat(parts) .. "</body></opml>")
            assert_.len(Opml.MAX_FEEDS, result.feeds)
        end)
    end)
end)

describe("Opml.serialize", function()
    it("round-trips through parse", function()
        local subscriptions = {
            { url = "https://a.example/feed?x=1&y=2", title = 'A & B <"quoted"> \'s' },
            { url = "http://b.example/feed", title = "Line\nbreak" },
            { url = "http://c.example/feed" },
        }
        local result = Opml.parse(Opml.serialize(subscriptions, { now = 0 }))
        assert_.len(3, result.feeds)
        assert_.equal("https://a.example/feed?x=1&y=2", result.feeds[1].url)
        assert_.equal('A & B <"quoted"> \'s', result.feeds[1].title)
        assert_.equal("Line break", result.feeds[2].title)
        assert_.equal("http://c.example/feed", result.feeds[3].title)
    end)

    it("is well-formed enough that every tag closes", function()
        local text = Opml.serialize({ { url = "http://a.example/f", title = "<b>" } }, { now = 0 })
        local depth = 0
        for event in Xml.events(text) do
            if event.type == "open" then depth = depth + 1 end
            if event.type == "close" then depth = depth - 1 end
        end
        assert_.equal(0, depth)
        assert_.contains(text, "Thu, 01 Jan 1970 00:00:00 GMT")
    end)
end)

describe("Opml.import", function()
    it("subscribes without fetching and skips what is already there", function()
        local library = fresh_library()
        library:subscribe("https://feeds.npr.org/510289/podcast.xml", { title = "Planet Money" })
        local added, existing = Opml.import(library, Opml.parse(EXPORT).feeds)
        assert_.equal(1, added)
        assert_.equal(1, existing)
        local subscription = library:find("https://feeds.simplecast.com/54nAGcIl")
        assert_.equal("The Daily", subscription.title)
        assert_.nil_(subscription.last_refreshed)
        assert_.equal(0, subscription.episode_count)
    end)

    it("treats an http subscription as the same feed as its https twin", function()
        local library = fresh_library()
        library:subscribe("http://feeds.npr.org/510289/podcast.xml", { title = "Planet Money" })
        local added = Opml.import(library, Opml.parse(EXPORT).feeds)
        assert_.equal(1, added)
        assert_.len(2, library:subscriptions())
    end)

    it("names an untitled feed by its URL", function()
        local library = fresh_library()
        Opml.import(library, { { url = "http://a.example/f" } })
        assert_.equal("http://a.example/f", library:subscriptions()[1].title)
    end)

    it("imports again as a no-op after an export", function()
        local library, dir = fresh_library()
        Opml.import(library, Opml.parse(EXPORT).feeds)
        local path = dir .. "/podcasts.opml"
        assert_.truthy(Library.write_atomically(path, Opml.serialize(library:subscriptions())))
        local result = assert(Opml.read_file(path))
        local added, existing = Opml.import(library, result.feeds)
        assert_.equal(0, added)
        assert_.equal(2, existing)
    end)

    it("reports a missing file rather than raising", function()
        local result, err = Opml.read_file(TEMP_ROOT .. "/nope.opml")
        assert_.nil_(result)
        assert_.truthy(err)
    end)
end)

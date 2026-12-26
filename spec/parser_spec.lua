local Parser = require("feed.parser")

local function rss(channel_extra, items)
    return table.concat({
        '<?xml version="1.0" encoding="UTF-8"?>',
        '<rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">',
        "<channel>",
        "<title>Test Show</title>",
        "<description>A show about testing.</description>",
        "<language>en-US</language>",
        "<itunes:author>Test Author</itunes:author>",
        channel_extra or "",
        items or "",
        "</channel></rss>",
    }, "\n")
end

local FULL_ITEM = [==[
<item>
  <title>Episode One</title>
  <guid isPermaLink="false">guid-1</guid>
  <pubDate>Tue, 15 Jan 2026 04:47:54 +0000</pubDate>
  <description><![CDATA[<p>Show <b>notes</b> &amp; links.</p>]]></description>
  <itunes:duration>1:02:03</itunes:duration>
  <itunes:episode>7</itunes:episode>
  <itunes:season>2</itunes:season>
  <itunes:explicit>no</itunes:explicit>
  <link>https://example.org/ep1</link>
  <enclosure url="https://example.org/ep1.mp3" type="audio/mpeg" length="29360128"/>
</item>
]==]

describe("Parser.parse channel metadata", function()
    it("reads the channel fields", function()
        local feed = Parser.parse(rss(nil, FULL_ITEM))
        assert_.equal("Test Show", feed.channel.title)
        assert_.equal("A show about testing.", feed.channel.description)
        assert_.equal("en-US", feed.channel.language)
        assert_.equal("Test Author", feed.channel.author)
    end)

    it("does not let an episode title overwrite the channel title", function()
        -- The bug this pins: both elements are <title>, and a naive parser
        -- ends up naming the show after its most recent episode.
        assert_.equal("Test Show", Parser.parse(rss(nil, FULL_ITEM)).channel.title)
    end)

    it("takes the artwork from itunes:image", function()
        local feed = Parser.parse(rss('<itunes:image href="http://x/art.png"/>', FULL_ITEM))
        assert_.equal("http://x/art.png", feed.channel.image)
    end)

    it("falls back to the plain image element", function()
        local feed = Parser.parse(rss("<image><url>http://x/old.png</url></image>", FULL_ITEM))
        assert_.equal("http://x/old.png", feed.channel.image)
    end)

    it("rejects a document that is not a feed", function()
        assert_.nil_((Parser.parse("<html><body>hi</body></html>")))
        assert_.nil_((Parser.parse("not xml at all")))
        assert_.nil_((Parser.parse(nil)))
        assert_.truthy(select(2, Parser.parse("<html></html>")))
    end)
end)

describe("Parser.parse episodes", function()
    it("extracts everything an episode list and a player need", function()
        local episode = Parser.parse(rss(nil, FULL_ITEM)).episodes[1]
        assert_.equal("Episode One", episode.title)
        assert_.equal("guid-1", episode.guid)
        assert_.equal("https://example.org/ep1.mp3", episode.url)
        assert_.equal("audio/mpeg", episode.mime)
        assert_.equal(29360128, episode.size)
        assert_.equal(3723, episode.duration)
        assert_.equal(1768452474, episode.published)
        assert_.equal(7, episode.episode_number)
        assert_.equal(2, episode.season)
        assert_.equal(false, episode.explicit)
        assert_.equal("https://example.org/ep1", episode.page_url)
    end)

    it("flattens show-notes HTML for display", function()
        local episode = Parser.parse(rss(nil, FULL_ITEM)).episodes[1]
        assert_.equal("Show notes & links.", episode.description)
    end)

    it("drops items with no audio enclosure", function()
        -- This is what separates a podcast feed from an ordinary RSS feed, and
        -- what KOReader's existing RSS plugins ignore.
        local feed = Parser.parse(rss(nil, [[
            <item><title>Text only</title><guid>g1</guid></item>
            <item><title>A PDF</title><guid>g2</guid>
              <enclosure url="http://x/a.pdf" type="application/pdf" length="1"/></item>
        ]] .. FULL_ITEM))
        assert_.len(1, feed.episodes)
        assert_.equal("Episode One", feed.episodes[1].title)
    end)

    it("accepts audio identified only by its extension", function()
        -- Publishers mislabel or omit the MIME type often enough to matter.
        local feed = Parser.parse(rss(nil, [[
            <item><title>E</title><guid>g</guid>
              <enclosure url="http://x/a.m4a" length="1"/></item>
        ]]))
        assert_.len(1, feed.episodes)
    end)

    it("excludes video enclosures", function()
        local feed = Parser.parse(rss(nil, [[
            <item><title>V</title><guid>g</guid>
              <enclosure url="http://x/a.mp4" type="video/mp4" length="1"/></item>
        ]]))
        assert_.len(0, feed.episodes)
    end)

    it("falls back to media:content when there is no enclosure", function()
        local feed = Parser.parse(rss(nil, [[
            <item><title>M</title><guid>g</guid>
              <media:content url="http://x/a.mp3" type="audio/mpeg" filesize="99"/></item>
        ]]))
        assert_.len(1, feed.episodes)
        assert_.equal(99, feed.episodes[1].size)
    end)

    it("ignores empty or whitespace audio enclosure URLs instead of resolving to base_url or blocking fallbacks", function()
        local base = "https://example.org/shows/feed.xml"
        local feed = Parser.parse(rss(nil, [[
            <item><title>Empty only</title><guid>g1</guid>
              <enclosure url="" type="audio/mpeg"/></item>
            <item><title>Whitespace only</title><guid>g2</guid>
              <enclosure url="   " type="audio/mpeg"/></item>
            <item><title>Missing url attr</title><guid>g3</guid>
              <enclosure type="audio/mpeg"/></item>
            <item><title>Fallback after empty</title><guid>g4</guid>
              <enclosure url="" type="audio/mpeg"/>
              <media:content url="audio/ep4.mp3" type="audio/mpeg" filesize="42"/></item>
            <item><title>Empty after valid</title><guid>g5</guid>
              <enclosure url="audio/ep5.mp3" type="audio/mpeg"/>
              <enclosure url="" type="audio/mpeg"/></item>
        ]]), { base_url = base })
        assert_.len(2, feed.episodes)
        assert_.equal("https://example.org/shows/audio/ep4.mp3", feed.episodes[1].url)
        assert_.equal(42, feed.episodes[1].size)
        assert_.equal("https://example.org/shows/audio/ep5.mp3", feed.episodes[2].url)

        local no_base = Parser.parse(rss(nil, [[
            <item><title>Empty without base</title>
              <enclosure url="" type="audio/mpeg"/></item>
        ]]))
        assert_.len(0, no_base.episodes)

        local atom = Parser.parse([[
            <feed xmlns="http://www.w3.org/2005/Atom"><title>A</title>
              <entry><id>1</id><title>Empty Atom</title>
                <link rel="enclosure" type="audio/mpeg" href="  "/></entry>
            </feed>
        ]], { base_url = base })
        assert_.len(0, atom.episodes)
    end)

    it("uses the enclosure URL as identity when there is no guid", function()
        local feed = Parser.parse(rss(nil, [[
            <item><title>E</title>
              <enclosure url="http://x/a.mp3" type="audio/mpeg" length="1"/></item>
        ]]))
        assert_.equal("http://x/a.mp3", feed.episodes[1].guid)
    end)

    it("survives an episode missing date and duration", function()
        local feed = Parser.parse(rss(nil, [[
            <item><title>E</title><guid>g</guid>
              <enclosure url="http://x/a.mp3" type="audio/mpeg"/></item>
        ]]))
        local episode = feed.episodes[1]
        assert_.nil_(episode.published)
        assert_.nil_(episode.duration)
        assert_.nil_(episode.size)
        assert_.equal("E", episode.title)
    end)

    it("names an untitled episode rather than leaving it blank", function()
        local feed = Parser.parse(rss(nil, [[
            <item><guid>g</guid><enclosure url="http://x/a.mp3" type="audio/mpeg"/></item>
        ]]))
        assert_.equal("(untitled episode)", feed.episodes[1].title)
    end)

    it("keeps feed order, which is newest-first by convention", function()
        local feed = Parser.parse(rss(nil, [[
            <item><title>New</title><guid>g1</guid>
              <pubDate>Tue, 15 Jan 2026 00:00:00 +0000</pubDate>
              <enclosure url="http://x/1.mp3" type="audio/mpeg"/></item>
            <item><title>Old</title><guid>g2</guid>
              <pubDate>Mon, 14 Jan 2026 00:00:00 +0000</pubDate>
              <enclosure url="http://x/2.mp3" type="audio/mpeg"/></item>
        ]]))
        assert_.equal("New", feed.episodes[1].title)
        assert_.truthy(feed.episodes[1].published > feed.episodes[2].published)
    end)

    it("stops at max_episodes so a huge feed need not be fully parsed", function()
        local items = {}
        for index = 1, 50 do
            items[#items + 1] = string.format([[
                <item><title>E%d</title><guid>g%d</guid>
                  <enclosure url="http://x/%d.mp3" type="audio/mpeg"/></item>]],
                index, index, index)
        end
        local feed = Parser.parse(rss(nil, table.concat(items)), { max_episodes = 5 })
        assert_.len(5, feed.episodes)
        assert_.equal("E5", feed.episodes[5].title)
    end)

    it("prefers description over itunes:summary when both are present", function()
        local feed = Parser.parse(rss(nil, [[
            <item><title>E</title><guid>g</guid>
              <description>Real notes</description>
              <itunes:summary>Duplicate notes</itunes:summary>
              <enclosure url="http://x/a.mp3" type="audio/mpeg"/></item>
        ]]))
        assert_.equal("Real notes", feed.episodes[1].description)
    end)
end)

describe("Parser.parse Atom feeds", function()
    local ATOM = [[
    <?xml version="1.0"?>
    <feed xmlns="http://www.w3.org/2005/Atom">
      <title>Atom Show</title>
      <subtitle>Described here</subtitle>
      <entry>
        <title>Atom Episode</title>
        <id>tag:example.org,2026:1</id>
        <published>2026-01-15T04:47:54Z</published>
        <link rel="alternate" href="https://example.org/page"/>
        <link rel="enclosure" type="audio/mpeg" length="123" href="https://example.org/a.mp3"/>
      </entry>
    </feed>
    ]]

    it("reads the channel and the enclosure link", function()
        local feed = Parser.parse(ATOM)
        assert_.equal("Atom Show", feed.channel.title)
        assert_.len(1, feed.episodes)
        local episode = feed.episodes[1]
        assert_.equal("Atom Episode", episode.title)
        assert_.equal("https://example.org/a.mp3", episode.url)
        assert_.equal("tag:example.org,2026:1", episode.guid)
        assert_.equal(1768452474, episode.published)
    end)

    it("does not mistake the alternate link for the audio", function()
        assert_.equal("https://example.org/page", Parser.parse(ATOM).episodes[1].page_url)
    end)
end)

describe("Parser.strip_html", function()
    it("turns block tags into line breaks and drops the rest", function()
        assert_.equal("One\n\nTwo", Parser.strip_html("<p>One</p><p>Two</p>"))
        assert_.equal("One\nTwo", Parser.strip_html("One<br/>Two"))
    end)

    it("decodes entities exposed by removing tags", function()
        assert_.equal("a & b", Parser.strip_html("<i>a &amp; b</i>"))
    end)

    it("squeezes runs of whitespace", function()
        assert_.equal("a b", Parser.strip_html("a    \t b"))
    end)

    it("returns nil for nothing", function()
        assert_.nil_(Parser.strip_html(nil))
        assert_.nil_(Parser.strip_html("<p></p>"))
    end)
end)

describe("Parser.parse relative URLs", function()
    local FEED = "https://example.org/shows/feed.xml"

    it("resolves enclosure, link and artwork against the feed URL", function()
        local feed = Parser.parse(rss([[
            <link>/shows/</link>
            <itunes:image href="art/cover.png"/>
        ]], [[
            <item><guid>a</guid><link>ep1.html</link>
              <itunes:image href="/img/ep1.png"/>
              <enclosure url="audio/ep1.mp3" type="audio/mpeg"/></item>
        ]]), { base_url = FEED })
        assert_.equal("https://example.org/shows/", feed.channel.page_url)
        assert_.equal("https://example.org/shows/art/cover.png", feed.channel.image)
        local episode = feed.episodes[1]
        assert_.equal("https://example.org/shows/audio/ep1.mp3", episode.url)
        assert_.equal("https://example.org/shows/ep1.html", episode.page_url)
        assert_.equal("https://example.org/img/ep1.png", episode.image)
    end)

    it("resolves the channel <image><url>", function()
        local feed = Parser.parse(rss("<image><url>logo.png</url></image>", FULL_ITEM),
            { base_url = FEED })
        assert_.equal("https://example.org/shows/logo.png", feed.channel.image)
    end)

    it("resolves media:content too", function()
        local feed = Parser.parse(rss(nil, [[
            <item><guid>a</guid><media:content url="m.mp3" type="audio/mpeg"/></item>
        ]]), { base_url = FEED })
        assert_.equal("https://example.org/shows/m.mp3", feed.episodes[1].url)
    end)

    it("leaves absolute URLs untouched", function()
        local feed = Parser.parse(rss(nil, FULL_ITEM), { base_url = FEED })
        assert_.equal("https://example.org/ep1.mp3", feed.episodes[1].url)
    end)

    it("honours a nested Atom xml:base, and only inside its element", function()
        local feed = Parser.parse([[
            <feed xmlns="http://www.w3.org/2005/Atom" xml:base="https://cdn.example.org/podcast/">
              <title>Based</title>
              <link href="home"/>
              <entry xml:base="2026/">
                <id>one</id>
                <link rel="enclosure" type="audio/mpeg" href="one.mp3"/>
                <link rel="alternate" href="/pages/one"/>
              </entry>
              <entry>
                <id>two</id>
                <link rel="enclosure" type="audio/mpeg" href="two.mp3"/>
              </entry>
            </feed>
        ]], { base_url = FEED })
        assert_.equal("https://cdn.example.org/podcast/home", feed.channel.page_url)
        assert_.equal("https://cdn.example.org/podcast/2026/one.mp3", feed.episodes[1].url)
        assert_.equal("https://cdn.example.org/pages/one", feed.episodes[1].page_url)
        assert_.equal("https://cdn.example.org/podcast/two.mp3", feed.episodes[2].url)
    end)

    it("stamps each episode with its feed, defaulting to the base URL", function()
        assert_.equal(FEED, Parser.parse(rss(nil, FULL_ITEM), { base_url = FEED })
            .episodes[1].feed_url)
        assert_.equal("https://old.example.org/feed", Parser.parse(rss(nil, FULL_ITEM),
            { base_url = FEED, feed_url = "https://old.example.org/feed" }).episodes[1].feed_url)
    end)
end)

describe("Parser.parse show notes and dates", function()
    it("prefers content:encoded when it is richer than description", function()
        local feed = Parser.parse(rss(nil, [==[
            <item><guid>a</guid><description>Short teaser.</description>
              <content:encoded><![CDATA[<p>Full notes, with <a href="x">links</a> and more.</p>]]></content:encoded>
              <enclosure url="http://x/a.mp3" type="audio/mpeg"/></item>
        ]==]))
        assert_.equal("Full notes, with links and more.", feed.episodes[1].description)
    end)

    it("keeps description when content:encoded is no richer", function()
        local feed = Parser.parse(rss(nil, [[
            <item><guid>a</guid><description>The full description here.</description>
              <content:encoded>Short</content:encoded>
              <enclosure url="http://x/a.mp3" type="audio/mpeg"/></item>
        ]]))
        assert_.equal("The full description here.", feed.episodes[1].description)
    end)

    it("uses Atom content over a shorter summary", function()
        local feed = Parser.parse([[
            <feed xmlns="http://www.w3.org/2005/Atom"><title>A</title>
              <entry><id>1</id><summary>Brief</summary>
                <content type="html">&lt;p&gt;The long-form &amp;amp; complete notes&lt;/p&gt;</content>
                <link rel="enclosure" type="audio/mpeg" href="https://x/a.mp3"/></entry>
            </feed>
        ]])
        assert_.equal("The long-form & complete notes", feed.episodes[1].description)
    end)

    it("clamps a future publication date to now", function()
        local now = 1768452474   -- 2026-01-15T04:47:54Z
        local feed = Parser.parse(rss(nil, [[
            <item><guid>future</guid><pubDate>Fri, 01 Jan 2100 00:00:00 +0000</pubDate>
              <enclosure url="http://x/f.mp3" type="audio/mpeg"/></item>
            <item><guid>past</guid><pubDate>Mon, 12 Jan 2026 00:00:00 +0000</pubDate>
              <enclosure url="http://x/p.mp3" type="audio/mpeg"/></item>
        ]]), { now = now })
        assert_.equal(now, feed.episodes[1].published)
        assert_.equal("Fri, 01 Jan 2100 00:00:00 +0000", feed.episodes[1].published_raw)
        assert_.truthy(feed.episodes[2].published < now)
    end)
end)

describe("Parser.discover", function()
    local PAGE = "https://example.org/show/"

    it("finds the first advertised feed and resolves it", function()
        local html = [[
            <html><head>
              <link rel="stylesheet" href="/s.css">
              <link rel="alternate" type="text/html" href="/other">
              <LINK REL="alternate" TYPE="application/rss+xml" title="Podcast" HREF="feed.xml?a=1&amp;b=2">
              <link rel="alternate" type="application/atom+xml" href="/atom.xml">
            </head></html>
        ]]
        assert_.equal("https://example.org/show/feed.xml?a=1&b=2", Parser.discover(html, PAGE))
    end)

    it("accepts Atom, unquoted attributes and multi-token rel", function()
        local html = [[<head><link type=application/atom+xml rel="feed alternate" href=/a.xml /></head>]]
        assert_.equal("https://example.org/a.xml", Parser.discover(html, PAGE))
    end)

    it("honours <base href>", function()
        local html = [[<head><base href="https://cdn.example.org/x/">
            <link rel="alternate" type="application/rss+xml" href="rss"></head>]]
        assert_.equal("https://cdn.example.org/x/rss", Parser.discover(html, PAGE))
    end)

    it("returns nil when the page advertises no feed", function()
        assert_.nil_(Parser.discover("<html><head><title>x</title></head></html>", PAGE))
        assert_.nil_(Parser.discover(nil, PAGE))
    end)
end)

describe("Parser fuzz findings", function()
    local function atom_entry(body)
        return Parser.parse([[<feed xmlns="http://www.w3.org/2005/Atom"><title>S</title><entry>
            <title>E1</title><link rel="enclosure" href="http://h/1.mp3" type="audio/mpeg"/>]]
            .. body .. "</entry></feed>")
    end

    it("keeps Atom type=xhtml content", function()
        local feed = atom_entry([[<content type="xhtml"><div xmlns="http://www.w3.org/1999/xhtml"><p>Full show <b>notes</b></p> here</div></content>]])
        assert_.equal("Full show notes\n\n here", feed.episodes[1].description)
    end)

    it("keeps Atom type=xhtml summary and title", function()
        local feed = atom_entry([[<summary type="xhtml"><div>Short <a href="http://x/">summary</a></div></summary>]])
        assert_.equal("Short summary", feed.episodes[1].description)
        feed = Parser.parse([[<feed><entry><title type="xhtml"><div>Big <i>news</i></div></title>
            <link rel="enclosure" href="http://h/1.mp3"/></entry></feed>]])
        assert_.equal("Big news", Parser.strip_html(feed.episodes[1].title))
    end)

    it("keeps inline HTML outside CDATA, including a bare <br>", function()
        local feed = Parser.parse([[<rss><channel><title>S</title><description>The <b>best</b> show</description>
            <item><title>Ep <em>one</em></title><description>Hello<br>world <i>again</i></description>
            <enclosure url="http://h/1.mp3" type="audio/mpeg"/></item></channel></rss>]])
        assert_.equal("The best show", feed.channel.description)
        assert_.equal("Hello\nworld again", feed.episodes[1].description)
        assert_.equal("Ep one", feed.episodes[1].title)
    end)

    it("does not let markup nested in a field swallow the rest of the item", function()
        local feed = Parser.parse(rss(nil, [[<item><title>T</title>
            <description>a<p>b</p></description><guid>g-1</guid>
            <enclosure url="http://h/1.mp3" type="audio/mpeg"/></item>]]))
        assert_.equal("g-1", feed.episodes[1].guid)
        assert_.equal("http://h/1.mp3", feed.episodes[1].url)
    end)

    it("ends a prose field left unclosed at the next item", function()
        local feed = Parser.parse([[<rss><channel><title>S</title><description>Broken <b>notes
            <item><title>Ep</title><enclosure url="http://h/1.mp3" type="audio/mpeg"/></item>
            </channel></rss>]])
        assert_.len(1, feed.episodes)
        assert_.equal("Ep", feed.episodes[1].title)
        assert_.equal("http://h/1.mp3", feed.episodes[1].url)

        feed = Parser.parse(rss(nil, [[<item><title>Ep</title><description>Unclosed <b>notes
            <enclosure url="http://h/2.mp3" type="audio/mpeg"/></item>]]))
        assert_.equal("http://h/2.mp3", feed.episodes[1].url)
    end)

    it("ignores a non-finite or non-numeric duration, length, episode and season", function()
        local feed = Parser.parse(rss(nil, [[<item><title>T</title>
            <itunes:duration>nan</itunes:duration><itunes:episode>1e2</itunes:episode>
            <itunes:season>inf</itunes:season>
            <enclosure url="http://h/1.mp3" type="audio/mpeg" length="inf"/></item>]]))
        local episode = feed.episodes[1]
        assert_.nil_(episode.duration)
        assert_.nil_(episode.size)
        assert_.nil_(episode.episode_number)
        assert_.nil_(episode.season)
        assert_.equal(29360128, Parser.parse(rss(nil, FULL_ITEM)).episodes[1].size)
    end)

    local ws = string.rep(" ", 40000)

    it("trims a title with a long whitespace run in linear time", function()
        assert_.quick("trim", function()
            local feed = Parser.parse("<rss><channel><title> a" .. ws .. "b </title></channel></rss>")
            assert_.equal("a" .. ws .. "b", feed.channel.title)
        end)
    end)

    it("strips many unclosed < in linear time", function()
        assert_.quick("strip_html", function()
            Parser.strip_html(string.rep("<", 40000))
        end)
        assert_.equal("a b", Parser.strip_html("a <i>b</i>"))
    end)

    it("reads HTML attributes after a long =-less word in linear time", function()
        assert_.quick("html_attributes", function()
            assert_.equal("http://h/f.xml", Parser.discover('<link ' .. string.rep("a", 40000)
                .. ' rel=alternate type="application/rss+xml" href="f.xml">', "http://h/"))
        end)
    end)

    it("scans many unclosed <link in linear time", function()
        assert_.quick("discover", function()
            assert_.nil_(Parser.discover(string.rep("<link ", 8000), "http://h/"))
        end)
    end)

    it("still reads a feed type with parameters and padding", function()
        assert_.equal("http://h/f.xml", Parser.discover(
            '<link rel="alternate" type=" application/RSS+xml ; charset=utf-8 " href="f.xml">', "http://h/"))
    end)
end)

describe("Parser fuzz findings (OPML loop)", function()
    it("rejects a length too long to be a number", function()
        -- A long enough digit string is infinite to tonumber: "inf MB".
        local item = '<item><guid>a</guid><itunes:episode>' .. string.rep("9", 400) ..
            '</itunes:episode><enclosure url="http://x/a.mp3" type="audio/mpeg" length="' ..
            string.rep("9", 400) .. '"/></item>'
        local episode = Parser.parse(rss(nil, item)).episodes[1]
        assert_.nil_(episode.size)
        assert_.nil_(episode.episode_number)
    end)

    it("still reads a length with leading zeros", function()
        local item = '<item><guid>a</guid><enclosure url="http://x/a.mp3" type="audio/mpeg" length="' ..
            string.rep("0", 40) .. '42"/></item>'
        assert_.equal(42, Parser.parse(rss(nil, item)).episodes[1].size)
    end)

    it("handles a long element name inside show notes in linear time", function()
        -- local_name's unanchored pattern retried from every character.
        local name = string.rep("x", 60000) .. ":"
        assert_.quick("local_name", function()
            Parser.parse(rss(nil, "<item><description>a<" .. name .. ">b</" .. name ..
                "></description><enclosure url=\"http://x/a.mp3\"/></item>"))
        end)
    end)
end)

describe("Parser.parse repeated guids", function()
    local sha256 = require("feed.sha256")

    local function item(guid, url, extra)
        return string.format('<item><title>%s</title>%s%s<enclosure url="%s" type="audio/mpeg"/></item>',
            url, guid and ("<guid>" .. guid .. "</guid>") or "", extra or "", url)
    end

    it("gives a repeat its own guid, from its audio URL, as podr-service does", function()
        local feed = Parser.parse(rss(nil, item("dup", "http://x/a.mp3") .. item("dup", "http://x/b.mp3")))
        assert_.equal("dup", feed.episodes[1].guid)
        assert_.equal("dup#" .. sha256("http://x/b.mp3"):sub(1, 12), feed.episodes[2].guid)
        assert_.equal("dup#e504c824dfa1", feed.episodes[2].guid)
    end)

    it("numbers identical copies in feed order", function()
        local copy = item("dup", "http://x/a.mp3")
        local feed = Parser.parse(rss(nil, copy .. copy .. copy))
        local stem = "dup#" .. sha256("http://x/a.mp3"):sub(1, 12)
        assert_.equal("dup", feed.episodes[1].guid)
        assert_.equal(stem, feed.episodes[2].guid)
        assert_.equal(stem .. "-2", feed.episodes[3].guid)
    end)

    it("never collides with a guid the feed already used", function()
        local stem = "dup#" .. sha256("http://x/b.mp3"):sub(1, 12)
        local feed = Parser.parse(rss(nil, item("dup", "http://x/a.mp3") .. item(stem, "http://x/c.mp3")
            .. item("dup", "http://x/b.mp3")))
        assert_.equal(stem, feed.episodes[2].guid)
        assert_.equal(stem .. "-2", feed.episodes[3].guid)
    end)

    it("names a guid-less repeat (two items, one audio URL) the same way", function()
        local feed = Parser.parse(rss(nil, item(nil, "http://x/a.mp3") .. item(nil, "http://x/a.mp3")))
        assert_.equal("http://x/a.mp3", feed.episodes[1].guid)
        assert_.equal("http://x/a.mp3#" .. sha256("http://x/a.mp3"):sub(1, 12), feed.episodes[2].guid)
    end)

    it("keeps repeats apart in the library: state and download file", function()
        local Library = require("library")
        local feed = Parser.parse(rss(nil, item("dup", "http://x/a.mp3") .. item("dup", "http://x/b.mp3")),
            { feed_url = "http://x/feed" })
        local library = Library.new{ path = os.tmpname() .. ".lua", download_dir = "/nonexistent" }
        library:set_played(feed.episodes[1], true)
        assert_.falsy(library:is_played(feed.episodes[2]), "playing one marked the other")
        assert_.truthy(library:episode_path(feed.episodes[1]) ~= library:episode_path(feed.episodes[2]),
            "the second would play the first's download")
    end)

    -- Seeded property: guids are unique, a new episode at the top (with a
    -- fresh guid) or older ones revealed at the bottom leave every key alone,
    -- and a capped parse names its items as the full one does.
    it("keeps every key stable across refreshes (300 seeded feeds)", function()
        local Fuzz = require("fuzz")
        for seed = 1, 300 do
            local r = Fuzz.rng(seed)
            local items = {}
            for index = 1, r.int(1, 12) do
                local guid = r.chance(0.15) and nil or ("g" .. r.int(1, 4))
                local url = "http://x/" .. r.int(1, 5) .. ".mp3"
                items[index] = item(guid, url, r.chance(0.5) and "<pubDate>15 Jan 2026</pubDate>" or "")
            end
            local function keys(list, cap)
                local feed = Parser.parse(rss(nil, table.concat(list)), { max_episodes = cap })
                local out = {}
                for index, episode in ipairs(feed.episodes) do out[index] = episode.guid end
                return out
            end
            local before = keys(items)
            local seen = {}
            for _, guid in ipairs(before) do
                assert_.falsy(seen[guid], "seed " .. seed .. ": guid repeated: " .. guid)
                seen[guid] = true
            end
            local newer = { item("fresh-" .. seed, "http://x/new.mp3") }
            for index, text in ipairs(items) do newer[index + 1] = text end
            local after = keys(newer)
            for index, guid in ipairs(before) do
                assert_.equal(guid, after[index + 1], "seed " .. seed .. ": a new episode moved a key")
            end
            local older = {}
            for index, text in ipairs(items) do older[index] = text end
            older[#older + 1] = item("g1", "http://x/old.mp3")
            local revealed = keys(older)
            for index, guid in ipairs(before) do
                assert_.equal(guid, revealed[index], "seed " .. seed .. ": an older episode moved a key")
            end
            local cap = r.int(1, #items)
            local capped = keys(items, cap)
            for index, guid in ipairs(capped) do
                assert_.equal(before[index], guid, "seed " .. seed .. ": a capped parse named it differently")
            end
        end
    end)
end)

describe("Parser.parse bounds", function()
    it("stops at MAX_EPISODES however many items a feed has", function()
        local saved = Parser.MAX_EPISODES
        Parser.MAX_EPISODES = 50
        local ok, feed = pcall(Parser.parse, rss(nil, string.rep('<item><enclosure url="http://x/a.mp3"/></item>', 200)))
        Parser.MAX_EPISODES = saved
        assert_.truthy(ok, feed)
        assert_.len(50, feed.episodes)
    end)

    it("caps a larger max_episodes at MAX_EPISODES", function()
        local saved = Parser.MAX_EPISODES
        Parser.MAX_EPISODES = 5
        local ok, feed = pcall(Parser.parse, rss(nil, string.rep('<item><enclosure url="http://x/a.mp3"/></item>', 20)),
            { max_episodes = 10 })
        Parser.MAX_EPISODES = saved
        assert_.truthy(ok, feed)
        assert_.len(5, feed.episodes)
    end)
end)

describe("Parser.parse encodings", function()
    local Xml = require("feed.xml")
    local function latin1_feed(declared, title)
        return '<?xml version="1.0" encoding="' .. declared .. '"?><rss><channel><title>' .. title ..
            '</title><item><title>' .. title .. '</title><enclosure url="http://x/a.mp3"/></item></channel></rss>'
    end

    it("reads a feed declared ISO-8859-1 as Latin-1", function()
        local feed = Parser.parse(latin1_feed("ISO-8859-1", "Caf\233 cr\232me"))
        assert_.equal("Caf\195\169 cr\195\168me", feed.channel.title)
        assert_.equal("Caf\195\169 cr\195\168me", feed.episodes[1].title)
    end)

    it("reads Windows-1252 punctuation as what it means", function()
        local feed = Parser.parse(latin1_feed("windows-1252", "It\146s \147new\148 \150 \128 5"))
        assert_.equal("It\226\128\153s \226\128\156new\226\128\157 \226\128\147 \226\130\172 5", feed.channel.title)
    end)

    it("leaves a feed that declares Latin-1 but is UTF-8 alone", function()
        local feed = Parser.parse(latin1_feed("iso-8859-1", "Caf\195\169"))
        assert_.equal("Caf\195\169", feed.channel.title)
    end)

    it("reads UTF-16, either byte order, from its byte order mark", function()
        local text = '<?xml version="1.0" encoding="UTF-16"?><rss><channel><title>Caf\195\169</title>' ..
            '<item><title>x</title><enclosure url="http://x/a.mp3"/></item></channel></rss>'
        -- UTF-8 to UTF-16 for this BMP-only text.
        local function utf16(s, little)
            local out = {}
            for char in s:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
                local code = char:byte(1)
                if #char == 2 then code = (code % 32) * 64 + char:byte(2) % 64 end
                local high, low = math.floor(code / 256), code % 256
                out[#out + 1] = little and string.char(low, high) or string.char(high, low)
            end
            return (little and "\255\254" or "\254\255") .. table.concat(out)
        end
        for _, little in ipairs({ true, false }) do
            local feed = Parser.parse(utf16(text, little))
            assert_.truthy(feed, "not parsed")
            assert_.equal("Caf\195\169", feed.channel.title)
            assert_.len(1, feed.episodes)
        end
    end)

    it("decodes a surrogate character reference to U+FFFD, never broken UTF-8", function()
        local text = Xml.decode_entities("a&#xD800;b&#57343;c")
        assert_.equal("a\239\191\189b\239\191\189c", text)
        assert_.equal(text, Xml.valid_utf8(text))
    end)

    it("checks a whole document's UTF-8 without a copy, and agrees with valid_utf8", function()
        local Fuzz = require("fuzz")
        local r = Fuzz.rng(7)
        local pieces = { "a", "\195\169", "\226\128\148", "\240\159\152\128", "\128", "\192\128", "\237\160\128",
            "\244\144\128\128", "\224\128\128", "\255", "\194" }
        for _ = 1, 2000 do
            local parts = {}
            for index = 1, r.int(0, 8) do parts[index] = r.pick(pieces) end
            local text = table.concat(parts)
            assert_.equal(Xml.valid_utf8(text) == text, Xml.is_utf8(text), "disagree on " .. text:gsub(".", function(c)
                return string.format("\\%d", c:byte()) end))
        end
    end)
end)

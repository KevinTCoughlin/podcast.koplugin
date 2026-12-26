--[[--
Turns a podcast feed into a channel and a list of episodes.

The thing that makes a podcast feed a *podcast* feed, rather than an ordinary
RSS feed, is the audio enclosure on each item -- and that is precisely what
KOReader's existing RSS plugins do not look at. `newsdownloader.koplugin`
renders items to HTML/EPUB and drops enclosures entirely (koreader#3065 has
asked for them since 2017); `rssreader.koplugin` and `miniflux.koplugin` are
text readers. So this parser's job is narrow: find the audio, and the metadata
needed to list, sort, resume and expire it.

Handles RSS 2.0 (what Apple requires, and therefore what essentially every
podcast publishes) and Atom, which turns up occasionally. Items with no audio
enclosure are dropped rather than carried as unplayable rows.

Built on the pull parser in feed/xml.lua, so a multi-megabyte feed with a
thousand episodes is processed one event at a time and never held as a tree.
]]

local Chapters = require("feed.chapters")
local DateTime = require("feed.datetime")
local Transcript = require("feed.transcript")
local Url = require("feed.url")
local Xml = require("feed.xml")
local sha256 = require("feed.sha256")

local Parser = {}

--- The most episodes one parse returns, whatever `opts.max_episodes` says.
-- Each costs about a kilobyte of Lua tables before its show notes, so a
-- hostile feed of 32 MB of bare `<item>`s was a million of them and a
-- gigabyte of memory. The longest real feeds run to a few thousand.
Parser.MAX_EPISODES = 10000

--- Enclosure MIME types we will play. Checked as a prefix so `audio/mpeg` and
-- `audio/mpeg3` both pass; video podcasts are excluded on purpose, since no
-- e-reader is going to play them.
local function is_audio_type(mime)
    if not mime or mime == "" then return nil end
    return mime:lower():match("^audio/") ~= nil
end

--- Falls back to the extension when a publisher omits or mislabels the type,
-- which is common enough to matter.
local AUDIO_EXTENSIONS = {
    mp3 = true, m4a = true, mp4a = true, aac = true, ogg = true, oga = true,
    opus = true, flac = true, wav = true, m4b = true, mp2 = true,
}

local function looks_like_audio(url, mime)
    if type(url) ~= "string" or not url:find("%S") then return false end
    if is_audio_type(mime) then return true end
    local path = url:gsub("#.*$", ""):gsub("%?.*$", "")
    local extension = (path:match("%.([%w]+)$") or ""):lower()
    return AUDIO_EXTENSIONS[extension] == true
end

--- Tags whose text we collect, mapped to the field they populate. Namespaced
-- names are matched verbatim -- see the note in feed/xml.lua.
local ITEM_TEXT_FIELDS = {
    ["title"] = "title",
    ["guid"] = "guid",
    ["id"] = "guid",                        -- Atom
    ["pubdate"] = "published_raw",
    ["published"] = "published_raw",        -- Atom
    ["updated"] = "updated_raw",            -- Atom
    ["description"] = "description",
    ["summary"] = "description",
    -- Full show notes. Often far richer than <description>, which some
    -- publishers fill with a one-line teaser.
    ["content:encoded"] = "content",
    ["content"] = "content",               -- Atom
    ["itunes:summary"] = "itunes_summary",
    ["itunes:subtitle"] = "subtitle",
    ["itunes:duration"] = "duration_raw",
    ["itunes:episode"] = "episode_number",
    ["itunes:season"] = "season",
    ["itunes:explicit"] = "explicit",
    ["itunes:author"] = "author",
    ["link"] = "page_url",
}

local CHANNEL_TEXT_FIELDS = {
    ["title"] = "title",
    ["description"] = "description",
    ["subtitle"] = "description",
    ["itunes:summary"] = "summary",
    ["itunes:author"] = "author",
    ["language"] = "language",
    ["copyright"] = "copyright",
    ["link"] = "page_url",
}

--- Strips surrounding whitespace; nil for nil or all-whitespace text.
-- Written as two finds rather than gsub("%s+$", ""), which restarts its scan at
-- every character of an interior whitespace run and so goes quadratic on one.
local function trim(text)
    if not text then return nil end
    local first = text:find("%S")
    if not first then return nil end
    return text:sub(first, text:match(".*()%S"))
end

--- A field that must be a plain non-negative whole number. tonumber alone
-- accepts "nan", "inf", "1e999" and "0x10", none of which a publisher means.
local function whole_number(text)
    local digits = text and text:match("^%s*(%d+)%s*$")
    if not digits then return nil end
    local first = digits:find("[1-9]")
    digits = first and digits:sub(first) or "0"
    -- Past 15 digits a number is no longer exact, and past about 300 it is
    -- infinite: length="9999…" showed as "inf MB".
    if #digits > 15 then return nil end
    return tonumber(digits)
end

--- "p" for both "p" and "xhtml:p". Anchored, so the scan is linear: the
-- unanchored "[^:]*$" retried from every character of a long name.
local function local_name(name)
    return name:match("^.*:(.*)$") or name
end

--- Elements whose text is prose, and may therefore carry markup: Atom's
-- type="xhtml" (a <div> child, by definition), or inline HTML that was not
-- wrapped in CDATA. Inside one of these, a child element contributes its text
-- to the field being read rather than replacing it.
local PROSE_FIELDS = {
    ["title"] = true,
    ["description"] = true,
    ["summary"] = true,
    ["subtitle"] = true,
    ["content"] = true,
    ["content:encoded"] = true,
    ["itunes:summary"] = true,
    ["itunes:subtitle"] = true,
}

--- Elements that are never markup inside prose, so that a field a broken feed
-- leaves unclosed cannot swallow the episode or its audio.
local STRUCTURAL = {
    ["item"] = true,
    ["entry"] = true,
    ["enclosure"] = true,
    ["media:content"] = true,
    ["podcast:transcript"] = true,
    ["podcast:chapters"] = true,
}

--- Collapses show-notes HTML to something displayable in a list.
-- Not a sanitiser and not trying to be: it strips tags, decodes what the tag
-- removal exposes, and squeezes whitespace.
function Parser.strip_html(text)
    if not text then return nil end
    local stripped = text
        :gsub("<br%s*/?>", "\n")
        :gsub("</p>", "\n\n")
        -- [^<>] rather than [^>]: with only the latter, every "<" that has no
        -- ">" after it rescans to the end of the text, which is quadratic.
        :gsub("<[^<>]*>", "")
    stripped = Xml.decode_entities(stripped)
    return trim((stripped:gsub("[ \t]+", " "):gsub("\n%s*\n%s*\n+", "\n\n")))
end

--- Gives a repeated guid a name of its own, the way podr-service's
-- `_distinct_guids` and podr's `toFeedItem` do, so all three agree.
--
-- Feeds do repeat a guid, for a rerun or a copied item. Episode state, the
-- download's file name, the queue and up next are all keyed by feed and guid,
-- so two items with one guid shared a played mark, a resume point and a
-- download: the second played the first's audio. The first item keeps its
-- guid; a repeat gets `guid#` and the first 12 hex digits of the SHA-256 of
-- its audio URL (else its date, else its title), plus `-2`, `-3` for
-- identical copies in feed order. That depends only on items before it, so
-- it stays the same however many episodes come out after it, and a capped
-- parse names its items as a full one does.
local function distinct_guid(episode, raw, used)
    local guid = episode.guid
    if used[guid] then
        local what = raw.url or raw.published_raw or raw.title or ""
        local stem = guid .. "#" .. sha256(what):sub(1, 12)
        guid = stem
        local copy = 1
        while used[guid] do
            copy = copy + 1
            guid = stem .. "-" .. copy
        end
        episode.guid = guid
    end
    used[guid] = true
end

Parser.distinct_guid = distinct_guid

local function finish_episode(raw, opts)
    if not raw.url or raw.url == "" then return nil end

    local duration = DateTime.parse_duration(raw.duration_raw)
    local published = DateTime.parse(raw.published_raw)
        or DateTime.parse(raw.updated_raw)
    -- A date in the future is a publisher's mistake (or a scheduled post
    -- leaking early), and taken literally it pins that episode to the top of
    -- any newest-first list until the date passes. Treat it as "now".
    local now = opts.now or os.time()
    if published and published > now then published = now end

    local description = Parser.strip_html(raw.description or raw.itunes_summary)
    local content = Parser.strip_html(raw.content)
    if content and #content > #(description or "") then description = content end

    return {
        -- A feed without guids is not unheard of; the enclosure URL is the
        -- next-best stable identity, and is what dedupes a refresh.
        guid = raw.guid or raw.url,
        -- Which feed this came from. Library keys episode state by feed and
        -- guid together, because a guid is only unique within its feed.
        feed_url = opts.feed_url,
        title = raw.title or "(untitled episode)",
        url = raw.url,
        mime = raw.mime,
        -- Content-Length as advertised. Trusted for display only: publishers
        -- get it wrong, and the downloader uses the real response.
        size = whole_number(raw.length),
        duration = duration,
        published = published,
        published_raw = raw.published_raw,
        subtitle = trim(raw.subtitle),
        description = description,
        episode_number = whole_number(raw.episode_number),
        season = whole_number(raw.season),
        explicit = (raw.explicit or ""):lower() == "yes" or raw.explicit == "true",
        page_url = raw.page_url,
        author = trim(raw.author),
        image = raw.image,
        -- The best of the item's <podcast:transcript> links (feed/transcript.lua).
        transcript = Transcript.choose(raw.transcripts),
        -- The item's <podcast:chapters>, when it is JSON (feed/chapters.lua).
        chapters = raw.chapters,
    }
end

--- Parses a feed document. Returns { channel =, episodes = }, or nil plus an
--- error. Never raises: a truncated download is an expected condition.
--
-- `opts.max_episodes` stops after that many episodes. Feeds are ordered
-- newest-first by convention, so this is a cheap way to avoid parsing ten
-- years of back catalogue on a slow device.
--
-- `opts.base_url` is the URL the document was actually fetched from (after
-- redirects); relative URLs in the feed are resolved against it, or against an
-- `xml:base` in scope. `opts.feed_url` is the subscription's URL, stamped onto
-- each episode as its identity; it defaults to `base_url`.
function Parser.parse(document, opts)
    opts = opts or {}
    if type(document) ~= "string" then return nil, "not an XML document" end
    document = Xml.to_utf8(document)
    if not document:find("<", 1, true) then
        return nil, "not an XML document"
    end

    local channel = {}
    local episodes = {}

    -- Where we are: nil outside items, a raw table inside one. Channel-level
    -- tags are only collected while `item` is nil, which is what keeps a
    -- channel <title> from being overwritten by every episode <title>.
    local item = nil
    local current_tag = nil
    local text_chunks = nil
    -- Elements open inside the prose field being collected (see PROSE_FIELDS).
    local markup_depth = 0
    local depth_in_item = 0
    local saw_feed_root = false
    local episode_opts = { feed_url = opts.feed_url or opts.base_url, now = opts.now }

    -- xml:base scoping. One entry per open element, carrying the base in
    -- force inside it. Feeds are not always well-formed (show notes with a bare
    -- <br>), so a close pops back to its matching open rather than trusting
    -- that the nesting is balanced.
    local bases = { { base = opts.base_url } }
    -- Guids handed out so far (see distinct_guid).
    local used_guids = {}
    local max_episodes = math.min(tonumber(opts.max_episodes) or Parser.MAX_EPISODES, Parser.MAX_EPISODES)
    local function base() return bases[#bases].base end
    local function absolute(reference) return Url.resolve(base(), reference) end

    for event in Xml.events(document) do
        local name = event.name

        if event.type == "open" then
            local declared = event.attrs["xml:base"]
            bases[#bases + 1] = {
                name = name,
                base = declared and Url.resolve(base(), declared) or base(),
            }
        end

        if event.type == "open" and text_chunks and not STRUCTURAL[name]
            and (markup_depth > 0 or PROSE_FIELDS[current_tag]) then
            -- Markup inside show notes or a title: keep collecting its text,
            -- with the line breaks the markup implied, as strip_html makes them.
            markup_depth = markup_depth + 1
            if local_name(name) == "br" then text_chunks[#text_chunks + 1] = "\n" end
        elseif event.type == "open" then
            markup_depth = 0
            if name == "rss" or name == "feed" or name == "rdf:rdf" then
                saw_feed_root = true

            elseif name == "item" or name == "entry" then
                item = {}
                -- An item boundary ends any field left unclosed by a broken feed.
                current_tag, text_chunks = nil, nil
                depth_in_item = 0

            elseif name == "enclosure" then
                -- RSS: <enclosure url type length/>
                local attrs = event.attrs
                if item and looks_like_audio(attrs.url, attrs.type) then
                    item.url = absolute(attrs.url)
                    item.mime = attrs.type
                    item.length = attrs.length
                end

            elseif name == "media:content" then
                -- Some feeds carry the audio only as Media RSS.
                local attrs = event.attrs
                if item and not item.url and looks_like_audio(attrs.url, attrs.type) then
                    item.url = absolute(attrs.url)
                    item.mime = attrs.type
                    item.length = attrs.filesize
                end

            elseif name == "link" then
                -- Atom: the enclosure is a <link rel="enclosure">, and the
                -- page URL is rel="alternate" or absent.
                local attrs = event.attrs
                if attrs.href then
                    if attrs.rel == "enclosure" then
                        if item and looks_like_audio(attrs.href, attrs.type) then
                            item.url = absolute(attrs.href)
                            item.mime = attrs.type
                            item.length = attrs.length
                        end
                    elseif not attrs.rel or attrs.rel == "alternate" then
                        if item then
                            item.page_url = item.page_url or absolute(attrs.href)
                        else
                            channel.page_url = channel.page_url or absolute(attrs.href)
                        end
                    end
                end
                current_tag, text_chunks = name, {}

            elseif name == "podcast:transcript" then
                -- <podcast:transcript url type language rel/>, any number per
                -- item; finish_episode picks one.
                local attrs = event.attrs
                if item and attrs.url then
                    item.transcripts = item.transcripts or {}
                    if #item.transcripts < 16 then
                        item.transcripts[#item.transcripts + 1] = {
                            url = absolute(attrs.url), type = attrs.type,
                            language = attrs.language, rel = attrs.rel,
                        }
                    end
                end

            elseif name == "podcast:chapters" then
                -- <podcast:chapters url type/>: one per item; the first usable.
                if item and not item.chapters then
                    local attrs = event.attrs
                    item.chapters = Chapters.choose({ url = absolute(attrs.url), type = attrs.type })
                end

            elseif name == "itunes:image" then
                local href = absolute(event.attrs.href)
                if href then
                    if item then item.image = item.image or href
                    else channel.image = channel.image or href end
                end

            elseif name == "url" then
                -- <image><url> at channel level.
                current_tag, text_chunks = "image_url", {}

            else
                current_tag, text_chunks = name, {}
            end
        end

        if event.type == "open" then
            if item then depth_in_item = depth_in_item + 1 end

        elseif event.type == "text" then
            if text_chunks then text_chunks[#text_chunks + 1] = event.text end

        elseif event.type == "close" then
            if name == "item" or name == "entry" then
                local episode = finish_episode(item or {}, episode_opts)
                if episode then
                    distinct_guid(episode, item, used_guids)
                    episodes[#episodes + 1] = episode
                end
                item = nil
                current_tag, text_chunks, markup_depth = nil, nil, 0
                if #episodes >= max_episodes then
                    break
                end

            elseif markup_depth > 0 and name ~= current_tag then
                -- The close of an element nested in prose. A stray one, like
                -- HTML's bare <br>, never closes; the field's own close below
                -- ends the collection whatever the depth.
                markup_depth = markup_depth - 1
                if local_name(name) == "p" then text_chunks[#text_chunks + 1] = "\n\n" end

            elseif current_tag == name
                or (current_tag == "image_url" and name == "url") then
                local text = trim(table.concat(text_chunks or {}))
                if text then
                    if item then
                        local field = ITEM_TEXT_FIELDS[name]
                        if field == "page_url" then text = absolute(text) end
                        -- Never overwrite: the first occurrence wins, which
                        -- matters for feeds that repeat <link>.
                        if field and not item[field] then item[field] = text end
                    else
                        if current_tag == "image_url" then
                            channel.image = channel.image or absolute(text)
                        else
                            local field = CHANNEL_TEXT_FIELDS[name]
                            if field == "page_url" then text = absolute(text) end
                            if field and not channel[field] then channel[field] = text end
                        end
                    end
                end
                current_tag, text_chunks, markup_depth = nil, nil, 0
            end

            if item then depth_in_item = depth_in_item - 1 end

            for index = #bases, 2, -1 do
                if bases[index].name == name then
                    for drop = #bases, index, -1 do bases[drop] = nil end
                    break
                end
            end
        end
    end

    if not saw_feed_root then
        return nil, "not a recognised RSS or Atom feed"
    end

    channel.title = channel.title or "(untitled feed)"
    channel.description = Parser.strip_html(channel.description or channel.summary)

    return { channel = channel, episodes = episodes }
end

local FEED_TYPES = {
    ["application/rss+xml"] = true,
    ["application/atom+xml"] = true,
}

--- HTML attributes, which unlike XML may be unquoted.
local function html_attributes(source)
    local attrs = {}
    local position = 1
    while true do
        -- The name and the "=" are found in two steps: one pattern for both
        -- rescans a long "="-less word from each of its characters in turn.
        local name_start, word_end = source:find("[%w:_%-]+", position)
        if not name_start then break end
        local name = source:sub(name_start, word_end)
        local _, name_end = source:find("^%s*=%s*", word_end + 1)
        if not name_end then
            position = word_end + 1
        else
            local value
            local quote = source:sub(name_end + 1, name_end + 1)
            if quote == '"' or quote == "'" then
                local close = source:find(quote, name_end + 2, true)
                value = source:sub(name_end + 2, (close or #source + 1) - 1)
                position = (close or #source) + 1
            else
                value = source:match("^[^%s>]+", name_end + 1) or ""
                position = name_end + 1 + #value
            end
            attrs[name:lower()] = Xml.decode_entities(value)
        end
    end
    return attrs
end

--- Iterates over the attribute text of each `<tag ...>` in an HTML page,
-- `tag_pattern` being the case-insensitive name. Stops at the first tag with no
-- closing ">", where a gmatch over "<tag%s([^>]*)>" would instead rescan to the
-- end of the page from every remaining "<tag".
local function html_tags(html, tag_pattern)
    local position = 1
    return function()
        local _, open_end = html:find("<" .. tag_pattern .. "%s", position)
        if not open_end then return nil end
        local close = html:find(">", open_end + 1, true)
        if not close then return nil end
        position = close + 1
        return html:sub(open_end + 1, close - 1)
    end
end

--- Finds the feed a web page advertises, for when someone pastes a show's
-- home page rather than its feed. Returns the first
-- `<link rel="alternate" type="application/rss+xml|atom+xml" href>`, resolved
-- against `base_url` (or the page's own `<base href>`), or nil.
function Parser.discover(html, base_url)
    if type(html) ~= "string" then return nil end
    local base = base_url
    local base_tag = html_tags(html, "[Bb][Aa][Ss][Ee]")()
    if base_tag then
        local href = html_attributes(base_tag).href
        if href then base = Url.resolve(base_url, href) end
    end
    for tag in html_tags(html, "[Ll][Ii][Nn][Kk]") do
        local attrs = html_attributes(tag)
        local rel = " " .. (attrs.rel or ""):lower():gsub("%s+", " ") .. " "
        local mime = trim((attrs.type or ""):lower():match("^[^;]*")) or ""
        if rel:find(" alternate ", 1, true) and FEED_TYPES[mime] and attrs.href
            and attrs.href:find("%S") then
            return Url.resolve(base, attrs.href)
        end
    end
    return nil
end

return Parser

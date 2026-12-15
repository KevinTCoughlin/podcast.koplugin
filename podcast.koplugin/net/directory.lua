--[[--
Finding a podcast by name, through Apple's iTunes Search API.

    https://itunes.apple.com/search?media=podcast&entity=podcast&term=planet+money

Why this directory: it needs no API key and no account, so nothing secret
ships in a plugin anyone can unzip, and it returns each show's RSS feed URL
(`feedUrl`), which is all subscribing needs. Podcast Index is the open
alternative, but every request there must be signed with a key and secret.

What Apple's documentation (performance-partners.apple.com/search-api) asks:

  * **About 20 calls a minute** ("subject to change"). Past that it answers
    403 or 429, which comes back here as "rate_limited". One search is one
    call, and nothing searches without being asked to.
  * The results are store "promo content", and the terms are written for
    promoting store content. Only the name, author, genre, episode count and
    feed URL are used, nothing is cached, and artwork and previews are not
    shown -- an e-reader has no use for them.

The response is someone else's JSON, so it is read with the transcript
module's bounded decoder, capped in size before that, and checked field by
field: a result without an http(s) feed URL is dropped, titles are cleaned
the way OPML titles are, and the same feed twice is listed once.

`search` takes a fetch (net/fetch.lua, or a fake in the specs) and runs
wherever it is called; the UI calls it in a subprocess.
]]

local Opml = require("feed.opml")
local Transcript = require("feed.transcript")
local Url = require("feed.url")
local Xml = require("feed.xml")

local Directory = {}

Directory.ENDPOINT = "https://itunes.apple.com/search"
--- Results asked for; the API allows 1 to 200 and defaults to 50.
Directory.LIMIT = 25
--- Results kept, whatever the response holds.
Directory.MAX_RESULTS = 50
--- A response bigger than this is not a search result.
Directory.MAX_BODY_BYTES = 1024 * 1024
Directory.MAX_TERM_BYTES = 200
Directory.MAX_TITLE_BYTES = 200
Directory.MAX_AUTHOR_BYTES = 200
Directory.MAX_GENRE_BYTES = 100

--- `text` cut to at most `limit` bytes without splitting a UTF-8 character.
local function cap_bytes(text, limit)
    if #text <= limit then return text end
    local cut = limit
    while cut > 1 and (text:byte(cut + 1) or 0) >= 0x80 and text:byte(cut + 1) < 0xC0 do
        cut = cut - 1
    end
    return text:sub(1, cut)
end

--- Valid UTF-8, no control characters, single spaces, at most `limit` bytes;
-- nil when nothing is left.
local function clean(text, limit)
    if type(text) ~= "string" then return nil end
    text = Xml.valid_utf8(text:sub(1, 4 * limit)):gsub("%c", " ")
    local words = {}
    for word in text:gmatch("%S+") do words[#words + 1] = word end
    text = table.concat(words, " ")
    if text == "" then return nil end
    text = Url.trim(cap_bytes(text, limit))
    return text ~= "" and text or nil
end

Directory.clean = clean

--- The term as it is sent: cleaned, and at most MAX_TERM_BYTES.
function Directory.term(text)
    return clean(text, Directory.MAX_TERM_BYTES)
end

--- Percent-encodes for a query string, spaces as "+" as Apple's docs ask.
local function encode(text)
    return (text:gsub("[^%w%-%._~ ]", function(char)
        return string.format("%%%02X", char:byte())
    end):gsub(" ", "+"))
end

Directory.encode = encode

--- The search URL for `text`, or nil and "empty". `opts.limit` and
-- `opts.country` (two letters) are optional.
function Directory.url(text, opts)
    opts = opts or {}
    local term = Directory.term(text)
    if not term then return nil, "empty" end
    local limit = math.floor(tonumber(opts.limit) or Directory.LIMIT)
    if limit ~= limit then limit = Directory.LIMIT end
    limit = math.max(1, math.min(200, limit))
    local url = Directory.ENDPOINT .. "?media=podcast&entity=podcast&limit=" .. limit ..
        "&term=" .. encode(term)
    if type(opts.country) == "string" and opts.country:match("^%a%a$") then
        url = url .. "&country=" .. opts.country:lower()
    end
    return url
end

--- A whole, non-negative count, or nil.
local function count(value)
    if type(value) ~= "number" or value ~= value or value < 0 or value >= 1e9 then return nil end
    return math.floor(value)
end

--- Reads a response body. Returns a list of { title, author, genre,
-- episodes, url }, possibly empty; or nil and "garbled".
function Directory.parse(body)
    if type(body) ~= "string" or #body > Directory.MAX_BODY_BYTES then return nil, "garbled" end
    local data = Transcript.decode_json(body)
    if type(data) ~= "table" or type(data.results) ~= "table" then return nil, "garbled" end
    local results, seen = {}, {}
    for _, item in ipairs(data.results) do
        if #results >= Directory.MAX_RESULTS then break end
        local url = type(item) == "table" and Opml.normalize_url(item.feedUrl)
        local title = url and (clean(item.collectionName, Directory.MAX_TITLE_BYTES)
            or clean(item.trackName, Directory.MAX_TITLE_BYTES))
        local key = title and Opml.feed_key(url)
        if key and not seen[key] then
            seen[key] = true
            results[#results + 1] = {
                title = title,
                url = url,
                author = clean(item.artistName, Directory.MAX_AUTHOR_BYTES),
                genre = clean(item.primaryGenreName, Directory.MAX_GENRE_BYTES),
                episodes = count(item.trackCount),
            }
        end
    end
    return results
end

--- Searches for `text`. Returns the results (possibly none), or nil, a
-- message and a kind: "empty" (nothing to search for), "rate_limited",
-- "network" or "garbled".
function Directory.search(fetch, text, opts)
    local url, why = Directory.url(text, opts)
    if not url then return nil, "nothing to search for", why end
    local body, err, code = fetch:get(url, { timeout = 20 })
    if not body then
        code = tonumber(code)
        if code == 429 or code == 403 then
            return nil, "the directory is rate limiting searches", "rate_limited"
        end
        return nil, tostring(err or "request failed"), "network"
    end
    local results = Directory.parse(body)
    if not results then return nil, "the directory's answer could not be read", "garbled" end
    return results
end

return Directory

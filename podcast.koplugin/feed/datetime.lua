--[[--
Feed date parsing.

RSS mandates RFC 822 dates and Atom mandates RFC 3339, and podcast feeds in the
wild contain both plus a long tail of near-misses. Episodes have to sort
correctly and retention policies have to compare against "now", so this returns
a real epoch rather than a string.

`os.time` is not used for the conversion: it interprets its argument as *local*
time, which would shift every episode by the device's timezone -- and an
e-reader's clock is frequently set to something wrong. The civil-date
arithmetic here is exact and timezone-free.
]]

local DateTime = {}

local MONTHS = {
    jan = 1, feb = 2, mar = 3, apr = 4, may = 5, jun = 6,
    jul = 7, aug = 8, sep = 9, oct = 10, nov = 11, dec = 12,
}

--- Named zones still seen in RSS. Anything unrecognised is treated as UTC,
-- which is the least-wrong default for sorting.
local ZONES = {
    ut = 0, utc = 0, gmt = 0, z = 0,
    est = -5, edt = -4, cst = -6, cdt = -5,
    mst = -7, mdt = -6, pst = -8, pdt = -7,
}

--- Days since 1970-01-01 for a proleptic Gregorian y/m/d (Hinnant's algorithm).
local function days_from_civil(year, month, day)
    year = year - (month <= 2 and 1 or 0)
    local era = math.floor(year / 400)
    local year_of_era = year - era * 400
    local day_of_year = math.floor((153 * (month + (month > 2 and -3 or 9)) + 2) / 5) + day - 1
    local day_of_era = year_of_era * 365
        + math.floor(year_of_era / 4)
        - math.floor(year_of_era / 100)
        + day_of_year
    return era * 146097 + day_of_era - 719468
end

local DAYS_IN_MONTH = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }

local function days_in_month(year, month)
    if month == 2 and year % 4 == 0 and (year % 100 ~= 0 or year % 400 == 0) then return 29 end
    return DAYS_IN_MONTH[month]
end

local function to_epoch(year, month, day, hour, minute, second, offset_seconds)
    if not (year and month and day) then return nil end
    -- A real day: "30 Feb" rolled on into March.
    if month < 1 or month > 12 or day < 1 or day > days_in_month(year, month) then return nil end
    -- "25:99:99" is not a time; taken as one it moved the episode a day on.
    -- 24:00:00 is the end of the day, and 60 a leap second.
    hour, minute, second = hour or 0, minute or 0, second or 0
    if hour > 24 or minute > 59 or second > 60 or (hour == 24 and (minute > 0 or second > 0)) then
        return nil
    end
    return days_from_civil(year, month, day) * 86400
        + (hour or 0) * 3600 + (minute or 0) * 60 + (second or 0)
        - (offset_seconds or 0)
end

--- Parses "+0100", "-05:00", "GMT", "Z" into seconds east of UTC.
local function parse_offset(text)
    if not text or text == "" then return 0 end
    text = text:gsub("%s", "")
    local sign, hours, minutes = text:match("^([+%-])(%d%d):?(%d%d)$")
    -- Real offsets run from -12:00 to +14:00; "+9999" is noise, read as UTC.
    if sign then
        if tonumber(minutes) > 59 then return 0 end
        local seconds = tonumber(hours) * 3600 + tonumber(minutes) * 60
        local limit = (sign == "-") and 12 * 3600 or 14 * 3600
        if seconds > limit then return 0 end
        return (sign == "-") and -seconds or seconds
    end
    local zone = ZONES[text:lower()]
    if zone then return zone * 3600 end
    return 0
end

--- RFC 822 / 2822: "Tue, 15 Jan 2026 04:47:54 +0000". The weekday is
-- optional, and is also read spelt out ("Tuesday,") or without its comma,
-- as feeds write it; a two-digit year is RFC 822's own, 00-49 being 20xx.
function DateTime.parse_rfc822(text)
    if type(text) ~= "string" then return nil end
    local body = text:gsub("^%s*%a+%s*,?%s*(%d)", "%1"):gsub("^%s+", "")
    local day, month_name, year, hour, minute, second, zone =
        body:match("^(%d%d?)%s+(%a%a%a)%a*%s+(%d%d%d?%d?)%s+(%d%d?):(%d%d):?(%d?%d?)%s*(.*)$")
    if not day then
        -- No time component at all, which some feeds do.
        day, month_name, year = body:match("^(%d%d?)%s+(%a%a%a)%a*%s+(%d%d%d?%d?)%f[%D]")
        if not day then return nil end
        hour, minute, second, zone = 0, 0, 0, ""
    end
    local month = MONTHS[month_name:lower()]
    if not month then return nil end
    -- Three digits is RFC 2822's obsolete form: 1900 plus it.
    if #year == 3 then return nil end
    local short_year = #year == 2
    year = tonumber(year)
    if short_year then year = year + (year < 50 and 2000 or 1900) end
    -- An RFC 2822 comment after the zone is not part of the offset.
    zone = zone:match("^([^%(]+)%b()%s*$") or zone
    return to_epoch(year, month, tonumber(day),
        tonumber(hour) or 0, tonumber(minute) or 0, tonumber(second) or 0,
        parse_offset(zone))
end

--- RFC 3339 / ISO 8601: "2026-01-15T04:47:54Z", with optional fractional seconds.
function DateTime.parse_iso8601(text)
    if type(text) ~= "string" then return nil end
    local year, month, day, hour, minute, second, zone =
        text:match("^%s*(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt ](%d%d):(%d%d):?(%d?%d?)[.,]?%d*%s*(.*)$")
    if not year then
        year, month, day = text:match("^%s*(%d%d%d%d)%-(%d%d)%-(%d%d)%s*$")
        if not year then return nil end
        hour, minute, second, zone = 0, 0, 0, ""
    end
    return to_epoch(tonumber(year), tonumber(month), tonumber(day),
        tonumber(hour) or 0, tonumber(minute) or 0, tonumber(second) or 0,
        parse_offset(zone))
end

--- Tries both formats. Returns epoch seconds, or nil.
function DateTime.parse(text)
    return DateTime.parse_rfc822(text) or DateTime.parse_iso8601(text)
end

--- Longer than any episode; beyond it a duration is garbage, not a long show.
local MAX_DURATION = 100 * 365 * 86400

--- Parses an iTunes duration: "3723", "62:03" or "1:02:03" -- all three are
-- legal per Apple's spec and all three occur. Strictly, as podr reads them:
-- plain seconds or an [HH:]MM:SS clock whose leading part may run past 59
-- ("75:00") and whose others are a clock's one or two digits, under 60, with
-- a fraction only on the last. "1:75:00", "1::2" and ":30" are not lengths.
function DateTime.parse_duration(text)
    if type(text) ~= "string" then return nil end
    text = text:gsub("%s", "")
    if text == "" then return nil end

    -- Split by hand, keeping empty parts: gmatch("[^:]+") read "1::2" as
    -- "1:2" and ":30" as "30".
    local raw, start = {}, 1
    while true do
        local colon = text:find(":", start, true)
        raw[#raw + 1] = text:sub(start, (colon or #text + 1) - 1)
        if not colon then break end
        if #raw >= 3 then return nil end
        start = colon + 1
    end

    local parts = {}
    for index, part in ipairs(raw) do
        -- Digits with an optional fraction, and nothing else: tonumber would
        -- also take "nan", "inf", "1e999" and "0x1F", and a NaN or infinite
        -- duration formats as "-9223372036854775808:...".
        -- Checked without backtracking: "^%d+%.?%d*$" retried every split of
        -- a long digit run that ends in junk, which took seconds (fuzzing).
        if part:find("[^%d.]") or not part:find("%d") then return nil end
        local dot = part:find(".", 1, true)
        if dot and part:find(".", dot + 1, true) then return nil end
        if #raw > 1 and dot and (dot == 1 or index < #raw) then return nil end
        -- Drop the fraction before conversion so 59.999... cannot round up to 60.
        local whole = dot and part:sub(1, dot - 1) or part
        local value = whole == "" and 0 or tonumber(whole)
        -- Bound the leading field before scaling it to avoid integer overflow.
        if index == 1 and value >= MAX_DURATION then return nil end
        if index > 1 and (#whole > 2 or value >= 60) then return nil end
        parts[#parts + 1] = value
    end

    local seconds
    if #parts == 1 then seconds = parts[1]
    elseif #parts == 2 then seconds = parts[1] * 60 + parts[2]
    elseif #parts == 3 then seconds = parts[1] * 3600 + parts[2] * 60 + parts[3]
    else return nil end
    -- A long enough digit string is still out of range for "%d"; no episode
    -- runs for a century.
    if seconds >= MAX_DURATION then return nil end
    return seconds
end

--- "1:02:03" / "12:03" for display.
function DateTime.format_duration(seconds)
    seconds = tonumber(seconds)
    -- The comparisons are false for NaN, so it is rejected along with the rest.
    if not (seconds and seconds > 0 and seconds < MAX_DURATION) then return nil end
    local hours = math.floor(seconds / 3600)
    local minutes = math.floor((seconds % 3600) / 60)
    local remainder = math.floor(seconds % 60)
    if hours > 0 then
        return string.format("%d:%02d:%02d", hours, minutes, remainder)
    end
    return string.format("%d:%02d", minutes, remainder)
end

return DateTime

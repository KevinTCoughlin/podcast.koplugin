local DateTime = require("feed.datetime")

-- 2026-01-15T04:47:54Z, cross-checked against a reference implementation.
local REFERENCE = 1768452474

describe("DateTime.parse_rfc822", function()
    it("parses the canonical RSS form", function()
        assert_.equal(REFERENCE, DateTime.parse("Tue, 15 Jan 2026 04:47:54 +0000"))
    end)

    it("applies a numeric zone offset", function()
        assert_.equal(REFERENCE, DateTime.parse("Tue, 15 Jan 2026 05:47:54 +0100"))
        assert_.equal(REFERENCE, DateTime.parse("Tue, 15 Jan 2026 03:47:54 -0100"))
    end)

    it("keeps the numeric offset before a trailing RSS comment", function()
        assert_.equal(0, DateTime.parse("01 Jan 1970 01:00:00 +0100 (CET)"))
    end)

    it("applies the named zones still found in feeds", function()
        assert_.equal(REFERENCE, DateTime.parse("15 Jan 2026 04:47:54 GMT"))
        assert_.equal(REFERENCE + 86400, DateTime.parse("15 Jan 2026 23:47:54 EST"))
    end)

    it("tolerates a missing weekday and missing seconds", function()
        assert_.equal(REFERENCE - 54, DateTime.parse("15 Jan 2026 04:47 +0000"))
    end)

    it("handles a date with no time at all", function()
        assert_.equal(REFERENCE - (4 * 3600 + 47 * 60 + 54), DateTime.parse("15 Jan 2026"))
    end)
end)

describe("DateTime.parse_iso8601", function()
    it("parses the canonical Atom form", function()
        assert_.equal(REFERENCE, DateTime.parse("2026-01-15T04:47:54Z"))
    end)

    it("ignores fractional seconds and applies the offset", function()
        assert_.equal(REFERENCE, DateTime.parse("2026-01-15T04:47:54.123Z"))
        assert_.equal(REFERENCE, DateTime.parse("2026-01-15T05:47:54+01:00"))
    end)

    it("handles a bare date", function()
        assert_.equal(REFERENCE - (4 * 3600 + 47 * 60 + 54), DateTime.parse("2026-01-15"))
    end)
end)

describe("DateTime.parse", function()
    it("returns nil for anything unparseable instead of guessing", function()
        assert_.nil_(DateTime.parse("not a date"))
        assert_.nil_(DateTime.parse(""))
        assert_.nil_(DateTime.parse(nil))
        assert_.nil_(DateTime.parse("32 Foo 2026 00:00:00 +0000"))
    end)

    it("is timezone-independent, unlike os.time", function()
        -- The whole reason for the civil-date arithmetic: an e-reader's clock
        -- and zone are frequently wrong, and episode order must not depend on them.
        assert_.equal(0, DateTime.parse("Thu, 01 Jan 1970 00:00:00 +0000"))
        assert_.equal(946684800, DateTime.parse("Sat, 01 Jan 2000 00:00:00 +0000"))
    end)

    it("handles dates before the epoch", function()
        assert_.equal(-86400, DateTime.parse("Wed, 31 Dec 1969 00:00:00 +0000"))
    end)
end)

describe("DateTime.parse_duration", function()
    it("accepts all three forms Apple's spec allows", function()
        assert_.equal(3723, DateTime.parse_duration("3723"))
        assert_.equal(3723, DateTime.parse_duration("62:03"))
        assert_.equal(3723, DateTime.parse_duration("1:02:03"))
    end)

    it("returns nil rather than a wrong number", function()
        assert_.nil_(DateTime.parse_duration("about an hour"))
        assert_.nil_(DateTime.parse_duration(""))
        assert_.nil_(DateTime.parse_duration(nil))
    end)
end)

describe("DateTime.format_duration", function()
    it("drops the hour component when there is none", function()
        assert_.equal("1:02:03", DateTime.format_duration(3723))
        assert_.equal("12:03", DateTime.format_duration(723))
        assert_.equal("0:07", DateTime.format_duration(7))
    end)

    it("returns nil for a duration there is no point displaying", function()
        assert_.nil_(DateTime.format_duration(0))
        assert_.nil_(DateTime.format_duration(nil))
    end)
end)

describe("DateTime fuzz findings", function()
    it("rejects durations tonumber reads but no publisher means", function()
        for _, text in ipairs{ "nan", "inf", "-inf", "1e999", "0x10", "1e3", "-5", "1:nan", "99999999999999999999" } do
            assert_.nil_(DateTime.parse_duration(text), text)
        end
    end)

    it("rejects clock durations before integer multiplication can wrap", function()
        assert_.nil_(DateTime.parse_duration("4611686018427387904:01"))
        assert_.nil_(DateTime.parse_duration("4611686018427387904:00:01"))
    end)

    it("still reads plain and fractional durations", function()
        assert_.equal(3723, DateTime.parse_duration(" 1:02:03 "))
        assert_.equal(62, DateTime.parse_duration("62.5"))
        assert_.equal(723, DateTime.parse_duration("12:03.25"))
        assert_.equal(119, DateTime.parse_duration("1:59.9999999999999999"))
    end)

    it("formats nothing for a non-finite duration", function()
        assert_.nil_(DateTime.format_duration(0 / 0))
        assert_.nil_(DateTime.format_duration(math.huge))
        assert_.nil_(DateTime.format_duration("nan"))
    end)
end)

describe("DateTime fuzz findings (transcripts loop)", function()
    it("rejects a long digit run ending in junk in linear time", function()
        assert_.quick("parse_duration", function()
            assert_.nil_(DateTime.parse_duration("1:" .. string.rep("61", 20000) .. "x"))
        end)
    end)

    it("still reads fractions and rejects what is not a number", function()
        assert_.equal(90, DateTime.parse_duration("1:30.5"))
        assert_.equal(0, DateTime.parse_duration(".5"))
        assert_.nil_(DateTime.parse_duration("."))
        assert_.nil_(DateTime.parse_duration("1.2.3"))
        assert_.nil_(DateTime.parse_duration("1e5"))
    end)
end)

describe("DateTime.parse, forms feeds use that the RFCs do not", function()
    it("reads a weekday spelt out, or without its comma", function()
        assert_.equal(REFERENCE, DateTime.parse("Tuesday, 15 Jan 2026 04:47:54 +0000"))
        assert_.equal(REFERENCE, DateTime.parse("Tue 15 Jan 2026 04:47:54 +0000"))
        assert_.equal(REFERENCE, DateTime.parse("  tue,15 Jan 2026 04:47:54 +0000"))
    end)

    it("preserves leading zeros when distinguishing four-digit years from short years", function()
        assert_.equal(DateTime.parse("0099-01-01"), DateTime.parse("01 Jan 0099 00:00 GMT"))
    end)

    it("reads RFC 822's two-digit year", function()
        assert_.equal(REFERENCE, DateTime.parse("Tue, 15 Jan 26 04:47:54 +0000"))
        assert_.equal(14 * 86400 + 4 * 3600 + 47 * 60 + 54, DateTime.parse("Thu, 15 Jan 70 04:47:54 +0000"))
        assert_.equal(0, DateTime.parse("01 Jan 70 00:00:00 GMT"))
        assert_.equal(946684800, DateTime.parse("01 Jan 00 00:00:00 GMT"))
        assert_.nil_(DateTime.parse("01 Jan 970 00:00:00 GMT"))
    end)

    it("refuses a time of day that cannot be one", function()
        assert_.nil_(DateTime.parse("Tue, 15 Jan 2026 25:99:99 +0000"))
        assert_.nil_(DateTime.parse("Tue, 15 Jan 2026 04:60:00 +0000"))
        assert_.nil_(DateTime.parse("2026-01-15T24:30:00Z"))
        assert_.equal(REFERENCE - 4 * 3600 - 47 * 60 - 54 + 86400, DateTime.parse("2026-01-15T24:00:00Z"))
        -- A leap second.
        assert_.equal(REFERENCE + 6, DateTime.parse("Tue, 15 Jan 2026 04:47:60 +0000"))
    end)

    it("reads an offset outside -12:00..+14:00 as UTC rather than moving the episode days", function()
        assert_.equal(REFERENCE, DateTime.parse("Tue, 15 Jan 2026 04:47:54 +9999"))
        assert_.equal(REFERENCE, DateTime.parse("2026-01-15T04:47:54+15:00"))
        assert_.equal(REFERENCE, DateTime.parse("2026-01-15T04:47:54+14:01"))
        assert_.equal(REFERENCE, DateTime.parse("2026-01-15T18:47:54+14:00"))
        assert_.equal(REFERENCE, DateTime.parse("2026-01-15T04:47:54-12:01"))
        assert_.equal(REFERENCE, DateTime.parse("2026-01-15T04:47:54-13:00"))
        assert_.equal(REFERENCE, DateTime.parse("2026-01-15T04:47:54-14:00"))
        assert_.equal(REFERENCE, DateTime.parse("Tue, 15 Jan 2026 04:47:54 -1300"))
        assert_.equal(REFERENCE, DateTime.parse("2026-01-14T16:47:54-12:00"))
    end)

    it("keeps the offset after a fraction written with a comma (ISO 8601 allows it)", function()
        assert_.equal(REFERENCE, DateTime.parse("2026-01-15T05:47:54,5+01:00"))
    end)
end)

-- Seeded round trip: an instant written out every way feeds write it reads
-- back as that instant.
describe("DateTime.parse round trip (seeded)", function()
    local Fuzz = require("fuzz")
    local WEEKDAYS = { "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" }
    local LONG_WEEKDAYS = { "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" }
    local MONTHS = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }
    local LONG_MONTHS = { "January", "February", "March", "April", "May", "June", "July", "August",
        "September", "October", "November", "December" }

    it("holds for 3000 instants, zones and spellings", function()
        local r = Fuzz.rng(2026)
        for case = 1, 3000 do
            local epoch = r.int(-100000000, 2400000000)
            local minutes = r.pick({ 0, 0, 60, -300, -240, 330, 345, -570, 840, -720, 525 })
            local shifted = epoch + minutes * 60
            local t = os.date("!*t", shifted)
            local sign = minutes < 0 and "-" or "+"
            local zone_hours, zone_minutes = math.floor(math.abs(minutes) / 60), math.abs(minutes) % 60
            local text
            if r.chance(0.5) then
                local weekday = r.pick({ "", WEEKDAYS[t.wday] .. ", ", LONG_WEEKDAYS[t.wday] .. ", ",
                    WEEKDAYS[t.wday] .. " " })
                local month = r.chance(0.8) and MONTHS[t.month] or LONG_MONTHS[t.month]
                local year = (t.year >= 1950 and t.year <= 2049 and r.chance(0.2))
                    and string.format("%02d", t.year % 100) or tostring(t.year)
                local zone = string.format("%s%02d%s%02d", sign, zone_hours, r.chance(0.3) and ":" or "", zone_minutes)
                if minutes == 0 and r.chance(0.5) then zone = r.pick({ "GMT", "UT", "Z", "UTC" }) end
                text = string.format("%s%s %s %s %02d:%02d:%02d %s", weekday,
                    r.chance(0.5) and tostring(t.day) or string.format("%02d", t.day), month, year,
                    t.hour, t.min, t.sec, zone)
            else
                local zone = string.format("%s%02d:%02d", sign, zone_hours, zone_minutes)
                if minutes == 0 and r.chance(0.5) then zone = "Z" end
                text = string.format("%04d-%02d-%02d%s%02d:%02d:%02d%s%s", t.year, t.month, t.day,
                    r.pick({ "T", "t", " " }), t.hour, t.min, t.sec,
                    r.pick({ "", ".5", ".123456", ",25" }), zone)
            end
            if t.year >= 1000 then
                assert_.equal(epoch, DateTime.parse(text), "case " .. case .. ": " .. text)
            end
        end
    end)

    it("reads every duration Apple's three forms can write", function()
        local r = Fuzz.rng(99)
        for case = 1, 2000 do
            local seconds = r.int(0, 200 * 3600)
            local h, m, s = math.floor(seconds / 3600), math.floor(seconds % 3600 / 60), seconds % 60
            local text = r.pick({
                tostring(seconds),
                string.format("%d:%02d:%02d", h, m, s),
                string.format("%02d:%02d:%02d", h, m, s),
                string.format("%d:%02d", h * 60 + m, s),
            }) .. r.pick({ "", ".0", ".999" })
            assert_.equal(seconds, DateTime.parse_duration(" " .. text .. " "), "case " .. case .. ": " .. text)
        end
    end)
end)

local Player = require("koaudio.player")

local function make_backend(overrides)
    local backend = {
        name = "fake",
        capabilities = { pause = true, seek = true, volume = true, speed = true },
        plays = {},
        stops = 0,
        volumes = {},
    }
    function backend:play(item, opts)
        self.plays[#self.plays + 1] = { item = item, opts = opts }
        if self.on_play then return self.on_play(item, opts) end
        return true
    end
    function backend:stop()
        self.stops = self.stops + 1
        return true
    end
    function backend:set_volume(level)
        self.volumes[#self.volumes + 1] = level
        return true
    end
    function backend:poll()
        return nil
    end
    for k, v in pairs(overrides or {}) do backend[k] = v end
    return backend
end

describe("Player:subscribe", function()
    it("does not reuse listener IDs after an earlier unsubscribe", function()
        local player = Player.new{ backend_instance = make_backend() }
        local seen = {}
        player:subscribe(function(state) seen[#seen + 1] = "a:" .. state end)
        local unsub_b = player:subscribe(function(state) seen[#seen + 1] = "b:" .. state end)
        player:subscribe(function(state) seen[#seen + 1] = "c:" .. state end)

        -- Remove the middle listener; with #self.listeners + 1, LuaJIT returns
        -- index 2 again for d, so calling unsub_b() a second time removes d.
        unsub_b()
        player:subscribe(function(state) seen[#seen + 1] = "d:" .. state end)
        unsub_b()

        player:_set_state("playing", { elapsed = 1 })
        local got = {}
        for _, entry in ipairs(seen) do got[entry] = true end
        assert_.truthy(got["a:playing"], "listener a must stay registered")
        assert_.falsy(got["b:playing"], "unsubscribed listener b must not fire")
        assert_.truthy(got["c:playing"], "listener c must stay registered")
        assert_.truthy(got["d:playing"], "calling unsub_b() again must not remove listener d")
    end)
end)

describe("Player:play reentrancy", function()
    it("cancels backend start when a listener calls stop during opening", function()
        local backend = make_backend()
        local player = Player.new{ backend_instance = backend }
        player:subscribe(function(state)
            if state == "opening" then player:stop() end
        end)

        local ok, err = player:play{ url = "http://example.com/a.mp3", kind = "file" }
        assert_.falsy(ok)
        assert_.equal("playback cancelled", err)
        assert_.equal("stopped", player.state)
        assert_.equal(0, #backend.plays)
    end)

    it("does not clobber a newer item when a superseded backend:play fails", function()
        local player
        local first = { url = "http://example.com/1.mp3", kind = "file" }
        local second = { url = "http://example.com/2.mp3", kind = "file" }
        local backend = make_backend{
            on_play = function(item)
                if item == first then
                    player:play(second)
                    return false, "stale failure"
                end
                return true
            end,
        }
        player = Player.new{ backend_instance = backend }

        local ok, err = player:play(first)
        assert_.falsy(ok)
        assert_.equal("playback cancelled", err)
        assert_.equal(second, player.item)
        assert_.equal("opening", player.state)
    end)
end)

describe("Player volume normalization", function()
    it("normalizes invalid and out-of-range volumes in new() and set_volume()", function()
        local backend = make_backend()
        assert_.equal(70, Player.new{ backend_instance = backend, volume = 0 / 0 }.volume)
        assert_.equal(70, Player.new{ backend_instance = backend, volume = "loud" }.volume)
        assert_.equal(0, Player.new{ backend_instance = backend, volume = -10 }.volume)
        assert_.equal(100, Player.new{ backend_instance = backend, volume = 250 }.volume)

        local player = Player.new{ backend_instance = backend, volume = 40 }
        assert_.equal(40, player:set_volume(0 / 0))
        assert_.equal(40, player:set_volume(math.huge))
        assert_.equal(40, player:set_volume(-math.huge))
        assert_.equal(40, player.volume)
        assert_.equal(0, #backend.volumes)
    end)
end)

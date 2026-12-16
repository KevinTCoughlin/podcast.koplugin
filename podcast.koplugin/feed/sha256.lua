--[[--
SHA-256, in LuaJIT's `bit` operations.

Only for naming a repeated guid (feed/parser.lua), which has to come out the
same as podr's and podr-service's, which use SHA-256. It runs once per repeat,
on a URL, so speed does not matter; matching `sha256sum` does.
]]

local bit = require("bit")

local band, bnot, bxor = bit.band, bit.bnot, bit.bxor
local rshift, lshift, ror = bit.rshift, bit.lshift, bit.ror
local tobit = bit.tobit

local K = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}
for index = 1, 64 do K[index] = tobit(K[index]) end

--- The hex digest of `text`, in lowercase.
local function sha256(text)
    local h0, h1, h2, h3 = tobit(0x6a09e667), tobit(0xbb67ae85), tobit(0x3c6ef372), tobit(0xa54ff53a)
    local h4, h5, h6, h7 = tobit(0x510e527f), tobit(0x9b05688c), tobit(0x1f83d9ab), tobit(0x5be0cd19)

    -- Padding: 0x80, zeros, then the length in bits as 64-bit big-endian.
    local length = #text
    local bits = length * 8
    local padding = (55 - length) % 64
    local tail = { "\128", string.rep("\0", padding) }
    local high = math.floor(bits / 4294967296)
    local low = bits % 4294967296
    for shift = 24, 0, -8 do tail[#tail + 1] = string.char(math.floor(high / 2 ^ shift) % 256) end
    for shift = 24, 0, -8 do tail[#tail + 1] = string.char(math.floor(low / 2 ^ shift) % 256) end
    local message = text .. table.concat(tail)

    local w = {}
    for chunk = 1, #message, 64 do
        for index = 0, 15 do
            local a, b, c, d = message:byte(chunk + index * 4, chunk + index * 4 + 3)
            w[index] = tobit(lshift(a, 24) + lshift(b, 16) + lshift(c, 8) + d)
        end
        for index = 16, 63 do
            local x, y = w[index - 15], w[index - 2]
            local s0 = bxor(ror(x, 7), ror(x, 18), rshift(x, 3))
            local s1 = bxor(ror(y, 17), ror(y, 19), rshift(y, 10))
            w[index] = tobit(w[index - 16] + s0 + w[index - 7] + s1)
        end

        local a, b, c, d, e, f, g, h = h0, h1, h2, h3, h4, h5, h6, h7
        for index = 0, 63 do
            local s1 = bxor(ror(e, 6), ror(e, 11), ror(e, 25))
            local choice = bxor(band(e, f), band(bnot(e), g))
            local t1 = tobit(h + s1 + choice + K[index + 1] + w[index])
            local s0 = bxor(ror(a, 2), ror(a, 13), ror(a, 22))
            local majority = bxor(band(a, b), band(a, c), band(b, c))
            local t2 = tobit(s0 + majority)
            h, g, f, e = g, f, e, tobit(d + t1)
            d, c, b, a = c, b, a, tobit(t1 + t2)
        end
        h0, h1, h2, h3 = tobit(h0 + a), tobit(h1 + b), tobit(h2 + c), tobit(h3 + d)
        h4, h5, h6, h7 = tobit(h4 + e), tobit(h5 + f), tobit(h6 + g), tobit(h7 + h)
    end

    return bit.tohex(h0) .. bit.tohex(h1) .. bit.tohex(h2) .. bit.tohex(h3)
        .. bit.tohex(h4) .. bit.tohex(h5) .. bit.tohex(h6) .. bit.tohex(h7)
end

return sha256

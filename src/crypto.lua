local Crypto = {}

Crypto.ALG = "chacha20-hmac-sha256-v1"

local M32 = 4294967296
local byte = string.byte
local char = string.char
local sub = string.sub
local format = string.format
local concat = table.concat
local floor = math.floor

local b32 = type(bit32) == "table" and bit32 or nil
local band, bor, bxor, bnot, lshift, rshift, lrotate, rrotate

if b32 then
    band = b32.band
    bor = b32.bor
    bxor = b32.bxor
    bnot = b32.bnot
    lshift = b32.lshift
    rshift = b32.rshift
    lrotate = b32.lrotate
    rrotate = b32.rrotate
else
    -- Pure Lua 5.1 fallback (unsigned 32-bit arithmetic)
    band = function(a, b)
        a = a % M32
        b = b % M32
        local res, bit = 0, 1
        while a > 0 and b > 0 do
            local ra, rb = a % 2, b % 2
            if ra == 1 and rb == 1 then res = res + bit end
            a = (a - ra) / 2
            b = (b - rb) / 2
            bit = bit * 2
        end
        return res
    end
    bor = function(a, b)
        a = a % M32
        b = b % M32
        local res, bit = 0, 1
        while a > 0 or b > 0 do
            local ra, rb = a % 2, b % 2
            if ra == 1 or rb == 1 then res = res + bit end
            a = (a - ra) / 2
            b = (b - rb) / 2
            bit = bit * 2
        end
        return res
    end
    bxor = function(a, b)
        a = a % M32
        b = b % M32
        local res, bit = 0, 1
        while a > 0 or b > 0 do
            local ra, rb = a % 2, b % 2
            if ra ~= rb then res = res + bit end
            a = (a - ra) / 2
            b = (b - rb) / 2
            bit = bit * 2
        end
        return res
    end
    bnot = function(a)
        return (M32 - 1) - (a % M32)
    end
    lshift = function(a, n)
        if n >= 32 then return 0 end
        return ((a % M32) * (2 ^ n)) % M32
    end
    rshift = function(a, n)
        if n >= 32 then return 0 end
        return floor((a % M32) / (2 ^ n))
    end
    lrotate = function(a, n)
        n = n % 32
        if n == 0 then return a % M32 end
        a = a % M32
        return (lshift(a, n) + rshift(a, 32 - n)) % M32
    end
    rrotate = function(a, n)
        n = n % 32
        if n == 0 then return a % M32 end
        a = a % M32
        return (rshift(a, n) + lshift(a, 32 - n)) % M32
    end
end

local SHA256_K = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
}

local function u32be(w)
    return char(
        rshift(w, 24) % 256,
        rshift(w, 16) % 256,
        rshift(w, 8) % 256,
        w % 256
    )
end

function Crypto.bytesToHex(raw)
    local out = {}
    for i = 1, #raw do
        out[i] = format("%02x", byte(raw, i))
    end
    return concat(out)
end

function Crypto.hexToBytes(hex)
    if type(hex) ~= "string" or (#hex % 2) ~= 0 then return nil end
    local out = {}
    local idx = 0
    for i = 1, #hex, 2 do
        local v = tonumber(sub(hex, i, i + 1), 16)
        if not v then return nil end
        idx = idx + 1
        out[idx] = char(v)
    end
    return concat(out)
end

function Crypto.constantTimeEqual(a, b)
    if type(a) ~= "string" or type(b) ~= "string" then return false end
    local len = #a
    if len ~= #b then return false end
    local diff = 0
    for i = 1, len do
        diff = bor(diff, bxor(byte(a, i), byte(b, i)))
    end
    return diff == 0
end

function Crypto.sha256Raw(msg)
    local len = #msg
    local bitLen = len * 8
    local padLen = (55 - (len % 64)) % 64
    local hi = floor(bitLen / M32)
    local lo = bitLen % M32
    local padded = msg .. "\128" .. string.rep("\0", padLen) .. u32be(hi) .. u32be(lo)

    local h1 = 0x6a09e667
    local h2 = 0xbb67ae85
    local h3 = 0x3c6ef372
    local h4 = 0xa54ff53a
    local h5 = 0x510e527f
    local h6 = 0x9b05688c
    local h7 = 0x1f83d9ab
    local h8 = 0x5be0cd19

    local w = {}
    for offset = 1, #padded, 64 do
        for i = 1, 16 do
            local j = offset + (i - 1) * 4
            local b1, b2, b3, b4 = byte(padded, j, j + 3)
            w[i] = b1 * 16777216 + b2 * 65536 + b3 * 256 + b4
        end
        for i = 17, 64 do
            local v15 = w[i - 15]
            local s0 = bxor(bxor(rrotate(v15, 7), rrotate(v15, 18)), rshift(v15, 3))
            local v2 = w[i - 2]
            local s1 = bxor(bxor(rrotate(v2, 17), rrotate(v2, 19)), rshift(v2, 10))
            w[i] = (w[i - 16] + s0 + w[i - 7] + s1) % M32
        end

        local a, b, c, d, e, f, g, h = h1, h2, h3, h4, h5, h6, h7, h8
        for i = 1, 64 do
            local S1 = bxor(bxor(rrotate(e, 6), rrotate(e, 11)), rrotate(e, 25))
            local ch = bxor(band(e, f), band(bnot(e), g))
            local t1 = (h + S1 + ch + SHA256_K[i] + w[i]) % M32
            local S0 = bxor(bxor(rrotate(a, 2), rrotate(a, 13)), rrotate(a, 22))
            local maj = bxor(bxor(band(a, b), band(a, c)), band(b, c))
            local t2 = (S0 + maj) % M32

            h = g
            g = f
            f = e
            e = (d + t1) % M32
            d = c
            c = b
            b = a
            a = (t1 + t2) % M32
        end

        h1 = (h1 + a) % M32
        h2 = (h2 + b) % M32
        h3 = (h3 + c) % M32
        h4 = (h4 + d) % M32
        h5 = (h5 + e) % M32
        h6 = (h6 + f) % M32
        h7 = (h7 + g) % M32
        h8 = (h8 + h) % M32
    end

    return u32be(h1) .. u32be(h2) .. u32be(h3) .. u32be(h4)
        .. u32be(h5) .. u32be(h6) .. u32be(h7) .. u32be(h8)
end

function Crypto.sha256Hex(msg)
    return Crypto.bytesToHex(Crypto.sha256Raw(msg))
end

function Crypto.hmacSha256Raw(key, msg)
    if #key > 64 then
        key = Crypto.sha256Raw(key)
    end
    if #key < 64 then
        key = key .. string.rep("\0", 64 - #key)
    end
    local ipad, opad = {}, {}
    for i = 1, 64 do
        local kb = byte(key, i)
        ipad[i] = char(bxor(kb, 0x36))
        opad[i] = char(bxor(kb, 0x5c))
    end
    return Crypto.sha256Raw(concat(opad) .. Crypto.sha256Raw(concat(ipad) .. msg))
end

function Crypto.hmacSha256Hex(key, msg)
    return Crypto.bytesToHex(Crypto.hmacSha256Raw(key, msg))
end

local B64_ALPHA = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_ENC = {}
local B64_DEC = {}
for i = 1, 64 do
    local ch = sub(B64_ALPHA, i, i)
    B64_ENC[i - 1] = ch
    B64_DEC[byte(ch)] = i - 1
end

function Crypto.base64Encode(raw)
    local len = #raw
    if len == 0 then return "" end
    local out = {}
    local idx = 0
    local i = 1
    while i <= len do
        local b1 = byte(raw, i)
        local b2 = byte(raw, i + 1)
        local b3 = byte(raw, i + 2)
        local c1 = rshift(b1, 2)
        local c2 = bor(lshift(band(b1, 3), 4), b2 and rshift(b2, 4) or 0)
        idx = idx + 1
        if b2 and b3 then
            local c3 = bor(lshift(band(b2, 15), 2), rshift(b3, 6))
            local c4 = band(b3, 63)
            out[idx] = B64_ENC[c1] .. B64_ENC[c2] .. B64_ENC[c3] .. B64_ENC[c4]
        elseif b2 then
            local c3 = lshift(band(b2, 15), 2)
            out[idx] = B64_ENC[c1] .. B64_ENC[c2] .. B64_ENC[c3] .. "="
        else
            out[idx] = B64_ENC[c1] .. B64_ENC[c2] .. "=="
        end
        i = i + 3
    end
    return concat(out)
end

function Crypto.base64Decode(encoded)
    if type(encoded) ~= "string" then return nil end
    local clean = encoded:gsub("%s+", "")
    local len = #clean
    if len == 0 then return "" end
    if (len % 4) ~= 0 then return nil end
    local out = {}
    local idx = 0
    for i = 1, len, 4 do
        local ch1, ch2, ch3, ch4 = byte(clean, i, i + 3)
        local v1, v2 = B64_DEC[ch1], B64_DEC[ch2]
        if not v1 or not v2 then return nil end
        local p3 = (ch3 == 61)
        local p4 = (ch4 == 61)
        if p3 and not p4 then return nil end
        if (p3 or p4) and (i + 3 ~= len) then return nil end
        local v3 = p3 and 0 or B64_DEC[ch3]
        local v4 = p4 and 0 or B64_DEC[ch4]
        if not v3 or not v4 then return nil end

        local n = v1 * 262144 + v2 * 4096 + v3 * 64 + v4
        local o1 = floor(n / 65536) % 256
        local o2 = floor(n / 256) % 256
        local o3 = n % 256
        idx = idx + 1
        if p3 then
            out[idx] = char(o1)
        elseif p4 then
            out[idx] = char(o1, o2)
        else
            out[idx] = char(o1, o2, o3)
        end
    end
    return concat(out)
end

local function readU32LE(s, offset)
    local b1, b2, b3, b4 = byte(s, offset, offset + 3)
    return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
end

function Crypto.chacha20(key, nonce, initialCounter, data)
    if type(key) ~= "string" or #key ~= 32 then error("ChaCha20 key must be 32 bytes") end
    if type(nonce) ~= "string" or #nonce ~= 12 then error("ChaCha20 nonce must be 12 bytes") end
    if type(data) ~= "string" then error("ChaCha20 data must be string") end
    local len = #data
    if len == 0 then return "" end

    local c0, c1, c2, c3 = 0x61707865, 0x3320646e, 0x79622d32, 0x6b206574
    local k0 = readU32LE(key, 1)
    local k1 = readU32LE(key, 5)
    local k2 = readU32LE(key, 9)
    local k3 = readU32LE(key, 13)
    local k4 = readU32LE(key, 17)
    local k5 = readU32LE(key, 21)
    local k6 = readU32LE(key, 25)
    local k7 = readU32LE(key, 29)
    local n0 = readU32LE(nonce, 1)
    local n1 = readU32LE(nonce, 5)
    local n2 = readU32LE(nonce, 9)

    local counter = (initialCounter or 1) % M32
    local out = {}
    local outIdx = 0
    local ks = {}

    for offset = 1, len, 64 do
        local x0, x1, x2, x3 = c0, c1, c2, c3
        local x4, x5, x6, x7 = k0, k1, k2, k3
        local x8, x9, x10, x11 = k4, k5, k6, k7
        local x12, x13, x14, x15 = counter, n0, n1, n2

        for _ = 1, 10 do
            -- Column rounds
            x0 = (x0 + x4) % M32; x12 = lrotate(bxor(x12, x0), 16)
            x8 = (x8 + x12) % M32; x4 = lrotate(bxor(x4, x8), 12)
            x0 = (x0 + x4) % M32; x12 = lrotate(bxor(x12, x0), 8)
            x8 = (x8 + x12) % M32; x4 = lrotate(bxor(x4, x8), 7)

            x1 = (x1 + x5) % M32; x13 = lrotate(bxor(x13, x1), 16)
            x9 = (x9 + x13) % M32; x5 = lrotate(bxor(x5, x9), 12)
            x1 = (x1 + x5) % M32; x13 = lrotate(bxor(x13, x1), 8)
            x9 = (x9 + x13) % M32; x5 = lrotate(bxor(x5, x9), 7)

            x2 = (x2 + x6) % M32; x14 = lrotate(bxor(x14, x2), 16)
            x10 = (x10 + x14) % M32; x6 = lrotate(bxor(x6, x10), 12)
            x2 = (x2 + x6) % M32; x14 = lrotate(bxor(x14, x2), 8)
            x10 = (x10 + x14) % M32; x6 = lrotate(bxor(x6, x10), 7)

            x3 = (x3 + x7) % M32; x15 = lrotate(bxor(x15, x3), 16)
            x11 = (x11 + x15) % M32; x7 = lrotate(bxor(x7, x11), 12)
            x3 = (x3 + x7) % M32; x15 = lrotate(bxor(x15, x3), 8)
            x11 = (x11 + x15) % M32; x7 = lrotate(bxor(x7, x11), 7)

            -- Diagonal rounds
            x0 = (x0 + x5) % M32; x15 = lrotate(bxor(x15, x0), 16)
            x10 = (x10 + x15) % M32; x5 = lrotate(bxor(x5, x10), 12)
            x0 = (x0 + x5) % M32; x15 = lrotate(bxor(x15, x0), 8)
            x10 = (x10 + x15) % M32; x5 = lrotate(bxor(x5, x10), 7)

            x1 = (x1 + x6) % M32; x12 = lrotate(bxor(x12, x1), 16)
            x11 = (x11 + x12) % M32; x6 = lrotate(bxor(x6, x11), 12)
            x1 = (x1 + x6) % M32; x12 = lrotate(bxor(x12, x1), 8)
            x11 = (x11 + x12) % M32; x6 = lrotate(bxor(x6, x11), 7)

            x2 = (x2 + x7) % M32; x13 = lrotate(bxor(x13, x2), 16)
            x8 = (x8 + x13) % M32; x7 = lrotate(bxor(x7, x8), 12)
            x2 = (x2 + x7) % M32; x13 = lrotate(bxor(x13, x2), 8)
            x8 = (x8 + x13) % M32; x7 = lrotate(bxor(x7, x8), 7)

            x3 = (x3 + x4) % M32; x14 = lrotate(bxor(x14, x3), 16)
            x9 = (x9 + x14) % M32; x4 = lrotate(bxor(x4, x9), 12)
            x3 = (x3 + x4) % M32; x14 = lrotate(bxor(x14, x3), 8)
            x9 = (x9 + x14) % M32; x4 = lrotate(bxor(x4, x9), 7)
        end

        ks[1] = (x0 + c0) % M32
        ks[2] = (x1 + c1) % M32
        ks[3] = (x2 + c2) % M32
        ks[4] = (x3 + c3) % M32
        ks[5] = (x4 + k0) % M32
        ks[6] = (x5 + k1) % M32
        ks[7] = (x6 + k2) % M32
        ks[8] = (x7 + k3) % M32
        ks[9] = (x8 + k4) % M32
        ks[10] = (x9 + k5) % M32
        ks[11] = (x10 + k6) % M32
        ks[12] = (x11 + k7) % M32
        ks[13] = (x12 + counter) % M32
        ks[14] = (x13 + n0) % M32
        ks[15] = (x14 + n1) % M32
        ks[16] = (x15 + n2) % M32

        local blockEnd = offset + 63
        if blockEnd > len then blockEnd = len end
        local chunk = {}
        local ci = 0
        for i = offset, blockEnd do
            local pos = i - offset
            local word = ks[floor(pos / 4) + 1]
            local shift = (pos % 4) * 8
            local kb = shift == 0 and (word % 256) or (rshift(word, shift) % 256)
            ci = ci + 1
            chunk[ci] = char(bxor(byte(data, i), kb))
        end
        outIdx = outIdx + 1
        out[outIdx] = concat(chunk)
        counter = (counter + 1) % M32
    end

    return concat(out)
end

function Crypto.signLogin(pepper, clientKeyId, key, hwid, requestId, universeId, placeId, clientNonce, ts)
    local msg = concat({
        "login",
        tostring(clientKeyId),
        tostring(key),
        tostring(hwid),
        tostring(requestId),
        tostring(universeId),
        tostring(placeId),
        tostring(clientNonce),
        tostring(ts),
    }, ":")
    return Crypto.hmacSha256Hex(pepper, msg)
end

function Crypto.deriveSessionKeys(pepper, sessionId, token, clientNonce, serverNonce)
    local master = Crypto.hmacSha256Raw(
        pepper,
        "session-v2:" .. tostring(sessionId) .. ":" .. tostring(token) .. ":" .. tostring(clientNonce) .. ":" .. tostring(serverNonce)
    )
    return Crypto.hmacSha256Raw(master, "enc"), Crypto.hmacSha256Raw(master, "mac")
end

function Crypto.signLoad(macKey, scriptId, sessionId, nonce, ts, alg)
    local msg = concat({
        "load",
        tostring(scriptId),
        tostring(sessionId),
        tostring(nonce),
        tostring(ts),
        tostring(alg or Crypto.ALG),
    }, ":")
    return Crypto.hmacSha256Hex(macKey, msg)
end

function Crypto.encryptLoadPayload(encKey, macKey, scriptId, sessionId, ivHex, plainJson)
    local ivBytes = Crypto.hexToBytes(ivHex)
    if not ivBytes or #ivBytes ~= 12 then error("ivHex must be 24 hex characters") end
    local ct = Crypto.base64Encode(Crypto.chacha20(encKey, ivBytes, 1, plainJson))
    local tag = Crypto.hmacSha256Hex(macKey, "resp:" .. tostring(scriptId) .. ":" .. tostring(sessionId) .. ":" .. ivHex .. ":" .. ct)
    return {
        alg = Crypto.ALG,
        iv = ivHex,
        ct = ct,
        tag = tag,
    }
end

function Crypto.decryptLoadPayload(encKey, macKey, scriptId, sessionId, envelope)
    if type(envelope) ~= "table"
        or envelope.alg ~= Crypto.ALG
        or type(envelope.iv) ~= "string"
        or #envelope.iv ~= 24
        or not envelope.iv:match("^[0-9a-f]+$")
        or type(envelope.ct) ~= "string"
        or type(envelope.tag) ~= "string"
        or #envelope.tag ~= 64
        or not envelope.tag:match("^[0-9a-f]+$") then
        return nil, "INVALID_RESPONSE"
    end
    local expectedTag = Crypto.hmacSha256Hex(
        macKey,
        "resp:" .. tostring(scriptId) .. ":" .. tostring(sessionId) .. ":" .. envelope.iv .. ":" .. envelope.ct
    )
    if not Crypto.constantTimeEqual(envelope.tag, expectedTag) then
        return nil, "INVALID_RESPONSE"
    end
    local ivBytes = Crypto.hexToBytes(envelope.iv)
    if not ivBytes or #ivBytes ~= 12 then
        return nil, "INVALID_RESPONSE"
    end
    local ctBytes = Crypto.base64Decode(envelope.ct)
    if not ctBytes then
        return nil, "INVALID_RESPONSE"
    end
    return Crypto.chacha20(encKey, ivBytes, 1, ctBytes), nil
end

return Crypto

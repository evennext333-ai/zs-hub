local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")

local cryptoSource = fs.readFile("src/crypto.lua")
local Crypto = luau.load(cryptoSource)()

-- Pure Lua 5.1 fallback (no bit32 global)
local noBitEnv = {
    bit32 = nil,
    type = type,
    string = string,
    table = table,
    math = math,
    tonumber = tonumber,
    tostring = tostring,
    error = error,
    pairs = pairs,
    ipairs = ipairs,
}
local CryptoFallback = luau.load(cryptoSource, { environment = noBitEnv })()

local passed = 0
local function check(name, fn)
    local ok, err = pcall(fn)
    if not ok then
        warn(name .. "：" .. tostring(err))
        process.exit(1)
    end
    passed += 1
end

local function verifyCryptoImpl(label, impl)
    check(label .. " SHA-256 FIPS 180-4 向量与边界长度", function()
        assert(impl.sha256Hex("") == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        assert(impl.sha256Hex("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        assert(impl.sha256Hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq")
            == "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        -- 55/56/63/64/65 字节填充边界
        for _, n in ipairs({ 55, 56, 63, 64, 65, 128 }) do
            local digest = impl.sha256Hex(string.rep("a", n))
            assert(#digest == 64 and digest == Crypto.sha256Hex(string.rep("a", n)))
        end
    end)

    check(label .. " HMAC-SHA256 RFC 4231 标准向量（含超长密钥）", function()
        local k1 = string.rep(string.char(0x0b), 20)
        assert(impl.hmacSha256Hex(k1, "Hi There")
            == "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7")
        assert(impl.hmacSha256Hex("Jefe", "what do ya want for nothing?")
            == "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
        local k6 = string.rep(string.char(0xaa), 131)
        assert(impl.hmacSha256Hex(k6, "Test Using Larger Than Block-Size Key - Hash Key First")
            == "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54")
        assert(impl.hmacSha256Hex(k6, "This is a test using a larger than block-size key and a larger than block-size data. The key needs to be hashed before being used by the HMAC algorithm.")
            == "9b09ffa71b942fcb27635fbcd5b0e944bfdc63644f0713938a7f51535c3a35e2")
    end)

    check(label .. " ChaCha20 RFC 8439 §2.4.2 精确向量与流对称性", function()
        local key = impl.hexToBytes("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f")
        local nonce = impl.hexToBytes("000000000000004a00000000")
        local plain = "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it."
        local expected = "6e2e359a2568f98041ba0728dd0d6981e97e7aec1d4360c20a27afccfd9fae0b"
            .. "f91b65c5524733ab8f593dabcd62b3571639d624e65152ab8f530c359f0861d8"
            .. "07ca0dbf500d6a6156a38e088a22b65e52bc514d16ccf806818ce91ab7793736"
            .. "5af90bbf74a35be6b40b8eedf2785e42874d"
        local ct = impl.chacha20(key, nonce, 1, plain)
        assert(impl.bytesToHex(ct) == expected, "ChaCha20 密文不匹配 RFC 8439 向量")
        assert(impl.chacha20(key, nonce, 1, ct) == plain, "ChaCha20 解密还原失败")
        assert(impl.chacha20(key, nonce, 1, "") == "", "空输入应返回空串")
    end)

    check(label .. " Base64 编解码与非法输入拒绝", function()
        local vectors = {
            { "", "" }, { "f", "Zg==" }, { "fo", "Zm8=" }, { "foo", "Zm9v" },
            { "foob", "Zm9vYg==" }, { "fooba", "Zm9vYmE=" }, { "foobar", "Zm9vYmFy" },
        }
        for _, v in ipairs(vectors) do
            assert(impl.base64Encode(v[1]) == v[2])
            assert(impl.base64Decode(v[2]) == v[1])
        end
        local allBytes = {}
        for i = 0, 255 do allBytes[i + 1] = string.char(i) end
        local raw = table.concat(allBytes)
        assert(impl.base64Decode(impl.base64Encode(raw)) == raw)
        assert(impl.base64Decode("Zm9v\nYmFy") == "foobar")
        for _, bad in ipairs({ "abc", "Zm9==", "=a==", "ab=c", "Zm==Zm==", "Zm9!" }) do
            assert(impl.base64Decode(bad) == nil, "应拒绝非法 Base64：" .. bad)
        end
    end)

    check(label .. " Protocol v2 签名、派生密钥、信封加解密与篡改拦截", function()
        local pepper = "test-hub-client-pepper-with-at-least-32-bytes"
        local cNonce = "0123456789abcdef0123456789abcdef"
        local sNonce = "fedcba9876543210fedcba9876543210"
        local loginSig = impl.signLogin(pepper, "hub-v2", "RSH_" .. string.rep("a", 43), "hwid-1", "req-1", 10, 20, cNonce, 1796191200)
        assert(#loginSig == 64 and loginSig == Crypto.signLogin(pepper, "hub-v2", "RSH_" .. string.rep("a", 43), "hwid-1", "req-1", 10, 20, cNonce, 1796191200))

        local encKey, macKey = impl.deriveSessionKeys(pepper, "sess-1", "HS1.sess-1.abc", cNonce, sNonce)
        assert(#encKey == 32 and #macKey == 32)
        local loadSig = impl.signLoad(macKey, "hall-7", "sess-1", cNonce, 1796191205)
        assert(#loadSig == 64)

        local plainJson = '{"id":"hall-7","version":"hall-7-r3","source":"-- 中文汉化脚本\\nprint(123)","loadCount":9,"nonce":"' .. cNonce .. '"}'
        local env = impl.encryptLoadPayload(encKey, macKey, "hall-7", "sess-1", "00112233445566778899aabb", plainJson)
        assert(env.alg == impl.ALG and not env.ct:find("中文汉化", 1, true))
        local decoded, err = impl.decryptLoadPayload(encKey, macKey, "hall-7", "sess-1", env)
        assert(err == nil and decoded == plainJson)

        -- 篡改 tag / ct / iv / scriptId / sessionId 必须全部拒绝
        local badTag = { alg = env.alg, iv = env.iv, ct = env.ct, tag = (env.tag:sub(1, 1) == "a" and "b" or "a") .. env.tag:sub(2) }
        assert(impl.decryptLoadPayload(encKey, macKey, "hall-7", "sess-1", badTag) == nil)
        local badCt = { alg = env.alg, iv = env.iv, ct = env.ct .. "AAAA", tag = env.tag }
        assert(impl.decryptLoadPayload(encKey, macKey, "hall-7", "sess-1", badCt) == nil)
        local badIv = { alg = env.alg, iv = "ff112233445566778899aabb", ct = env.ct, tag = env.tag }
        assert(impl.decryptLoadPayload(encKey, macKey, "hall-7", "sess-1", badIv) == nil)
        assert(impl.decryptLoadPayload(encKey, macKey, "hall-8", "sess-1", env) == nil)
        assert(impl.decryptLoadPayload(encKey, macKey, "hall-7", "sess-2", env) == nil)
        assert(impl.decryptLoadPayload(encKey, macKey, "hall-7", "sess-1", { alg = env.alg, iv = string.upper(env.iv), ct = env.ct, tag = env.tag }) == nil)
        assert(impl.decryptLoadPayload(encKey, macKey, "hall-7", "sess-1", { alg = env.alg, iv = env.iv, ct = env.ct, tag = string.upper(env.tag) }) == nil)
    end)
end

verifyCryptoImpl("bit32", Crypto)
verifyCryptoImpl("Lua5.1-fallback", CryptoFallback)

check("constantTimeEqual 与 hexToBytes 边界", function()
    assert(Crypto.constantTimeEqual("abc", "abc") == true)
    assert(Crypto.constantTimeEqual("abc", "abd") == false)
    assert(Crypto.constantTimeEqual("abc", "ab") == false)
    assert(Crypto.constantTimeEqual("abc", nil) == false)
    assert(Crypto.hexToBytes("00ff") == "\0\255")
    assert(Crypto.hexToBytes("0") == nil)
    assert(Crypto.hexToBytes("zz") == nil)
end)

print("通过：" .. passed .. " 项 Protocol v2 加密原语与纯 Lua 回退校验")
process.exit(0)

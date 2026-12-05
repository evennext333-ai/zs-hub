-- API、备用入口与 Runtime 由离线构建注入。
local env = (type(getgenv) == "function" and getgenv()) or _G
local pendingKey = type(env.HUB_KEY) == "string" and env.HUB_KEY:match("^%s*(.-)%s*$") or ""
env.HUB_KEY = nil
local existing = env.__RSZH_HUB
if type(existing) == "table" and existing.alive then
    assert(existing.policy == "background-v1", "Hub 会话策略已更新，请先重新进入游戏再加载")
    existing.focus()
    if pendingKey ~= "" then
        if type(existing.submitKey) == "function" then existing.submitKey(pendingKey)
        else warn("[ZS Hub] 当前实例为旧版，请重新进入游戏后加载新版并自动校验 Key") end
    end
    pendingKey = ""
    return
end
local Http = game:GetService("HttpService")
local Players = game:GetService("Players")
local player = Players.LocalPlayer
local kickPlayer = player.Kick
assert(type(kickPlayer) == "function", "运行环境需要支持结束当前游戏会话")
local requestFn = request or http_request or (syn and syn.request) or (http and http.request) or (fluxus and fluxus.request) or httprequest
assert(type(requestFn) == "function", "运行环境需要支持 HTTPS POST 和请求头")
assert(type(loadstring) == "function", "运行环境需要支持 loadstring")
local loadstringFn = loadstring
assert(type(Crypto) == "table" and type(Crypto.signLogin) == "function", "Hub 加密模块缺失")
assert(type(CLIENT_KEY_ID) == "string" and CLIENT_KEY_ID ~= "", "Hub 客户端标识缺失")
assert(type(CLIENT_PEPPER) == "string" and #CLIENT_PEPPER >= 32, "Hub 客户端密钥无效")
local owner = { alive = true, policy = "background-v1" }
local token, leaseUntil, sessionId = nil, 0, nil
local sessionEncKey, sessionMacKey = nil, nil
local serverTimeAnchor, serverClockAnchor = nil, nil
local loading, loginBusy, requestSequence = false, false, 0
local startedScripts = {}
local endSession, login, run, mountUI
local view, mountingUI = nil, false
local statusMessage = "正在获取正式目录…"
local catalog = {}
local recentPurchases = {}
local recentPurchasesLoaded, recentPurchasesLoading = false, false
local loadCounts = {}
local feedbackCounts = {}
local myFeedbacks = {}
local feedbackBusy = {}
local feedbackLoadedToken, feedbackLoadingToken = nil, nil
local selectedGroupKey = "current"
local currentMode = "detail" -- "detail" (游戏详情+脚本页) 或 "gallery" (全部游戏大画廊海报墙)
local entitlement, activeRun, loadingScriptId = nil, nil, nil
local errors = {
    HUB_KEY_INVALID = "Key 无效或已重置", HUB_LICENSE_REVOKED = "权益已吊销",
    HUB_LICENSE_EXPIRED = "单游戏权益已到期", HUB_VIP_REQUIRED = "会员已到期或未开通",
    HUB_SESSION_REPLACED = "此 Key 已在其他实例或设备登录", HUB_SESSION_EXPIRED = "会话已过期",
    HUB_GAME_NOT_MATCHED = "此 Key 与当前游戏或地图不匹配", HUB_GAME_NOT_GRANTED = "此 Key 未包含该游戏",
    HUB_SCRIPT_UNAVAILABLE = "脚本尚未上架", HUB_KEY_EXISTS = "已有 Key，遗失后请在领取页重置",
    HUB_FEEDBACK_INVALID = "评价参数无效", NOT_FOUND = "脚本不存在",
    HUB_CLIENT_UPGRADE_REQUIRED = "Hub 版本已过期，请重新复制最新入口脚本",
    HUB_SIGNATURE_INVALID = "客户端校验失败，请重新加载最新 Hub",
    HUB_CLOCK_SKEW = "设备时间偏差过大，请校准系统时间后重试",
    HUB_REQUEST_REPLAY = "请求已失效，请重新点击加载",
    HUB_SCRIPT_SOURCE_UNAVAILABLE = "脚本源暂时不可用，请稍后重试",
    VALIDATION_ERROR = "Key 格式不正确，请粘贴完整的 RSH_ 卡密",
    UPSTREAM_UNAVAILABLE = "服务线路暂时拥堵，请稍后重试",
    NETWORK_ERROR = "网络暂时异常", INVALID_RESPONSE = "服务响应异常",
    RATE_LIMIT_EXCEEDED = "请求过于频繁，请稍后重试",
}
local function errorText(code) return errors[code] or tostring(code or "未知错误") end
local authorizationErrors = {
    HUB_KEY_INVALID = true, HUB_LICENSE_REVOKED = true, HUB_LICENSE_INVALID = true,
    HUB_LICENSE_EXPIRED = true, HUB_VIP_REQUIRED = true, HUB_SESSION_REPLACED = true,
    HUB_SESSION_EXPIRED = true, HUB_SESSION_INVALID = true,
}

local function getScriptLoadCount(script)
    local tracked = loadCounts[script.id]
    if tracked ~= nil then return tracked end
    return math.max(0, math.floor(tonumber(script.loadCount) or 0))
end

local function getScriptFeedback(script)
    local tracked = feedbackCounts[script.id]
    if tracked ~= nil then return tracked.helpful, tracked.unhelpful end
    return math.max(0, math.floor(tonumber(script.helpfulCount) or 0)),
        math.max(0, math.floor(tonumber(script.unhelpfulCount) or 0))
end

local function refreshView()
    if view and view.context.alive then
        local currentView = view
        local ok = pcall(currentView.refresh)
        if not ok then
            currentView.destroy()
            warn("[ZS Hub] 界面更新失败，请重新加载入口；后台授权监控继续")
        end
    end
end

local function setStatus(value)
    statusMessage = value
    refreshView()
end

local function terminate(message)
    endSession(message)
end

local activeApi = API
local fallbackApi = (type(FALLBACK_API) == "string" and FALLBACK_API ~= "" and FALLBACK_API ~= API) and FALLBACK_API or nil
local catalogBusy, catalogRetry = false, false
local catalogFailed, catalogError, catalogAutoRetries, catalogRetryScheduled = false, nil, 0, false
local loadCatalog, loadRecentPurchases, loadFeedbacks, submitFeedback
local function openPurchaseUrl(targetGameId)
    local targetUrl = Runtime.purchaseUrl(targetGameId)
    local function try(callback)
        local ok, result = pcall(callback)
        return ok and result ~= false
    end
    local opened = false
    local browserFns = {
        [1] = openbrowser, [2] = open_browser, [3] = openurl, [4] = open_url,
        [5] = type(syn) == "table" and syn.open_browser or nil,
    }
    for i = 1, 5 do
        local fn = browserFns[i]
        if type(fn) == "function" and try(function() return fn(targetUrl) end) then
            opened = true
            break
        end
    end
    -- Service lookup, member access and invocation may each be restricted.
    if not opened then
        opened = try(function() return game:GetService("GuiService"):OpenBrowserWindow(targetUrl) end)
    end
    if not opened then
        opened = try(function() return game:GetService("LinkingService"):OpenUrl(targetUrl) end)
    end
    local copied = false
    local clipFns = {
        [1] = setclipboard, [2] = toclipboard, [3] = set_clipboard,
        [4] = type(Clipboard) == "table" and Clipboard.set or nil,
    }
    for i = 1, 4 do
        local fn = clipFns[i]
        if type(fn) == "function" and try(function() return fn(targetUrl) end) then
            copied = true
            break
        end
    end
    return opened, copied, targetUrl
end

local function parseResponse(response, started)
    if not response then return nil, "NETWORK_ERROR", started end
    local rawCode = response.StatusCode or response.Status or response.status_code
    local code = tonumber(rawCode)
    local rawBody = response.Body or response.body or ""
    if code == nil then
        code = (response.Success == true and type(rawBody) == "string" and rawBody ~= "") and 200 or 0
    end
    if code == 429 then return nil, "RATE_LIMIT_EXCEEDED", started end
    if code >= 500 or code == 0 then
        if code >= 500 and type(rawBody) == "string" and rawBody ~= "" then
            local ok5, decoded5 = pcall(Http.JSONDecode, Http, rawBody)
            local errCode5 = ok5 and type(decoded5) == "table" and type(decoded5.error) == "table" and decoded5.error.code or nil
            if errCode5 == "HUB_SCRIPT_SOURCE_UNAVAILABLE" or errCode5 == "HUB_CATALOG_LIMIT"
                or errCode5 == "HUB_PUBLIC_UNAVAILABLE" or errCode5 == "HUB_KEY_DECRYPT_FAILED" then
                return nil, errCode5, started
            end
        end
        return nil, "NETWORK_ERROR", started
    end
    local ok, decoded = pcall(Http.JSONDecode, Http, rawBody)
    if not ok or type(decoded) ~= "table" then return nil, "INVALID_RESPONSE", started end
    if code >= 200 and code < 300 and decoded.success == true then return decoded.data, nil, started end
    return nil, type(decoded.error) == "table" and decoded.error.code or "REQUEST_FAILED", started
end

local function sendRequest(baseUrl, method, path, body, bearer, allowClosed, timeoutSeconds)
    local finished, response = false, nil
    local started = os.clock()
    local thread = task.spawn(function()
        local headers = { ["Accept-Encoding"] = "identity" }
        if body then headers["Content-Type"] = "application/json" end
        if bearer then headers.Authorization = "Bearer " .. bearer end
        local args = { Url = baseUrl .. path, Method = method, Headers = headers }
        if body then args.Body = Http:JSONEncode(body) end
        local ok, result = pcall(requestFn, args)
        if ok and type(result) == "table" then response = result end
        finished = true
    end)
    while not finished and (owner.alive or allowClosed) and os.clock() - started < timeoutSeconds do task.wait(0.05) end
    if not finished then
        pcall(task.cancel, thread)
        return nil, "NETWORK_ERROR", started
    end
    return parseResponse(response, started)
end

local function tryHttpGetCatalog(timeoutSeconds)
    local httpGetFn = type(game.HttpGet) == "function" and game.HttpGet
        or (type(game.HttpGetAsync) == "function" and game.HttpGetAsync or nil)
    if not httpGetFn then return nil end
    local targets = { activeApi }
    if fallbackApi then
        local alternate = (activeApi == API) and fallbackApi or API
        if alternate ~= activeApi then table.insert(targets, alternate) end
    end
    for _, baseUrl in ipairs(targets) do
        if not owner.alive then return nil end
        local finished, body = false, nil
        local started = os.clock()
        local thread = task.spawn(function()
            local ok, result = pcall(httpGetFn, game, baseUrl .. "/api/hub/catalog")
            if ok and type(result) == "string" and result ~= "" then body = result end
            finished = true
        end)
        while not finished and owner.alive and os.clock() - started < timeoutSeconds do task.wait(0.05) end
        if not finished then pcall(task.cancel, thread) end
        if body then
            local ok, decoded = pcall(Http.JSONDecode, Http, body)
            if ok and type(decoded) == "table" and decoded.success == true
                and type(decoded.data) == "table" and type(decoded.data.scripts) == "table" then
                activeApi = baseUrl
                return decoded.data
            end
        end
    end
    return nil
end

local function api(method, path, body, bearer, allowClosed)
    local current, started = activeApi, os.clock()
    local firstBody = type(body) == "function" and body() or body
    local data, err, sent = sendRequest(current, method, path, firstBody, bearer, allowClosed, fallbackApi and 12 or 20)
    if (err == "NETWORK_ERROR" or err == "INVALID_RESPONSE") and fallbackApi and (owner.alive or allowClosed) then
        local remaining = 20 - (os.clock() - started)
        if remaining > 0 then
            local alternate = (current == API) and fallbackApi or API
            local altBody = type(body) == "function" and body() or body
            local altData, altErr, altSent = sendRequest(alternate, method, path, altBody, bearer, allowClosed, remaining)
            if altData then activeApi = alternate end
            if altErr ~= "NETWORK_ERROR" and altErr ~= "INVALID_RESPONSE" then
                return altData, altErr, altSent
            end
        end
    end
    return data, err, sent
end

local function logout(oldToken)
    if oldToken then
        task.spawn(function() api("DELETE", "/api/hub/sessions/current", nil, oldToken, true) end)
    end
end

local function syncServerTime(value)
    local ts = tonumber(value)
    if ts and ts > 0 and ts == ts and math.abs(ts) ~= math.huge then
        serverTimeAnchor = math.floor(ts)
        serverClockAnchor = os.clock()
        return true
    end
    return false
end

local function currentUnixSeconds()
    if serverTimeAnchor ~= nil and serverClockAnchor ~= nil then
        local elapsed = os.clock() - serverClockAnchor
        if elapsed < 0 then elapsed = 0 end
        return math.floor(serverTimeAnchor + elapsed)
    end
    if type(DateTime) == "table" and type(DateTime.now) == "function" then
        local ok, dt = pcall(DateTime.now)
        if ok and dt and type(dt.UnixTimestampMillis) == "number" and dt.UnixTimestampMillis >= 1000 then
            return math.floor(dt.UnixTimestampMillis / 1000)
        end
    end
    if type(os) == "table" and type(os.time) == "function" then
        local ok, now = pcall(os.time)
        if ok and type(now) == "number" and now >= 1 then return math.floor(now) end
    end
    -- 本地时钟不可用时返回 1（而非 0），确保服务端走 HUB_CLOCK_SKEW 自动经 /ping 校时而非 400 参数错误。
    return 1
end

local nonceCounter = 0
local function generateHexNonce()
    nonceCounter += 1
    local guid = Http:GenerateGUID(false)
    return Crypto.sha256Hex(tostring(guid) .. ":" .. tostring(nonceCounter) .. ":" .. tostring(os.clock()) .. ":" .. tostring(math.random())):sub(1, 32)
end

local function syncClockViaPing()
    local pingData = api("GET", "/api/hub/ping")
    if type(pingData) == "table" and syncServerTime(pingData.serverTime) then
        return true
    end
    return false
end

login = function(inputKey)
    if not owner.alive then return false end
    if token then
        if os.clock() < leaseUntil then return true end
        terminate("授权连接中断，租约已到期")
        return false
    end
    if loginBusy then return false end
    local key = type(inputKey) == "string" and inputKey ~= "" and inputKey or pendingKey
    inputKey = nil
    key = key:match("^%s*(.-)%s*$")
    local extractedKey = key:match("RSH_[A-Za-z0-9_%-]+")
    if extractedKey and #extractedKey == 47 then
        key = extractedKey
    end
    if key == "" then setStatus("请先填写 Key") return false end
    local hwidFn = gethwid or getexecutorhwid
    if type(hwidFn) ~= "function" then setStatus("此运行环境缺少 HWID 接口") return false end
    local ok, hwid = pcall(hwidFn)
    if not ok or type(hwid) ~= "string" or #hwid < 1 or #hwid > 512 then
        setStatus("设备标识无效，请检查运行环境")
        return false
    end
    loginBusy = true
    pendingKey = ""
    if view then
        view.keyBox.Text = ""
        view.keyBox.PlaceholderText = "请重新输入 Key"
    end
    setStatus("正在校验授权…")
    local function buildLoginBody()
        local reqId = Http:GenerateGUID(false)
        local cNonce = generateHexNonce()
        local ts = currentUnixSeconds()
        local sig = Crypto.signLogin(CLIENT_PEPPER, CLIENT_KEY_ID, key, hwid, reqId, game.GameId, game.PlaceId, cNonce, ts)
        return {
            key = key, hwid = hwid, requestId = reqId, universeId = game.GameId, placeId = game.PlaceId,
            clientKeyId = CLIENT_KEY_ID, clientNonce = cNonce, ts = ts, sig = sig,
        }, cNonce
    end
    local body, clientNonce = buildLoginBody()
    -- 手动结束本局后仍接收已发出的登录结果，再尽力注销晚到的会话。
    local data, err, sent = api("POST", "/api/hub/sessions", body, nil, true)
    if err == "NETWORK_ERROR" and owner.alive then
        data, err, sent = api("POST", "/api/hub/sessions", body, nil, true)
    end
    if err == "HUB_CLOCK_SKEW" and owner.alive and syncClockViaPing() and owner.alive then
        body.key, body.sig = nil, nil
        body, clientNonce = buildLoginBody()
        data, err, sent = api("POST", "/api/hub/sessions", body, nil, true)
    end
    body.key, body.sig, key = nil, nil, nil
    loginBusy = false
    if view then view.dismissAuthPrompt() end
    if not owner.alive then
        if data and type(data.token) == "string" then logout(data.token) end
        return false
    end
    if not data or type(data.token) ~= "string" or type(data.sessionId) ~= "string" then
        setStatus("校验未完成：" .. errorText(err or "INVALID_RESPONSE"))
        return false
    end
    if type(data.serverNonce) ~= "string" or #data.serverNonce ~= 32 or not data.serverNonce:match("^[0-9a-f]+$") then
        logout(data.token)
        setStatus("校验未完成：" .. errorText("INVALID_RESPONSE"))
        return false
    end
    syncServerTime(data.serverTime)
    local valid, deadline = pcall(Runtime.deadline, sent, data.remainingLeaseSeconds)
    if not valid or os.clock() >= deadline then
        logout(data.token)
        setStatus("登录响应已过期，请重新校验")
        return false
    end
    local derivedEnc, derivedMac = Crypto.deriveSessionKeys(CLIENT_PEPPER, data.sessionId, data.token, clientNonce, data.serverNonce)
    token, sessionId, leaseUntil = data.token, data.sessionId, deadline
    sessionEncKey, sessionMacKey = derivedEnc, derivedMac
    entitlement = { kind = data.kind, gameId = data.gameId, expiresAt = data.entitlementExpiresAt }
    requestSequence = 0
    setStatus("授权有效 · " .. (data.kind == "MEMBER" and "全游戏会员" or "单游戏 30 天"))
    if #catalog == 0 and loadCatalog then task.spawn(loadCatalog) end
    if loadFeedbacks then task.spawn(loadFeedbacks) end
    return true
end

run = function(script)
    if not owner.alive then return end
    if not token or not sessionEncKey or not sessionMacKey or not sessionId then setStatus("请先校验 Key 后再加载脚本") return end
    if os.clock() >= leaseUntil then terminate("运行租约已到期") return end
    if loading then return end
    if not script.enabled then setStatus("此脚本仍待接入验收") return end
    if not script.universal and Runtime.rank(script, game.GameId, game.PlaceId) > 0 then
        setStatus("此脚本与当前游戏或地图不匹配")
        return
    end
    loading = true
    loadingScriptId = script.id
    local invocation = { state = "running" }
    activeRun = invocation
    local activeToken, activeSessionId = token, sessionId
    local activeEncKey, activeMacKey = sessionEncKey, sessionMacKey
    setStatus("正在下载 " .. script.nameZh .. "…")
    local function requestEncryptedLoad()
        local lastNonce = nil
        local function buildLoadBody()
            local reqNonce = generateHexNonce()
            local ts = currentUnixSeconds()
            local sig = Crypto.signLoad(activeMacKey, script.id, activeSessionId, reqNonce, ts, Crypto.ALG)
            lastNonce = reqNonce
            return { nonce = reqNonce, ts = ts, sig = sig, alg = Crypto.ALG }
        end
        local resp, reqErr = api("POST", "/api/hub/scripts/" .. script.id .. "/load", buildLoadBody, activeToken)
        return resp, reqErr, lastNonce
    end
    local data, err, reqNonce = requestEncryptedLoad()
    if err == "HUB_CLOCK_SKEW" and owner.alive and token == activeToken and sessionId == activeSessionId and syncClockViaPing() then
        if owner.alive and token == activeToken and sessionId == activeSessionId and os.clock() < leaseUntil then
            data, err, reqNonce = requestEncryptedLoad()
        end
    end
    if not owner.alive or token ~= activeToken then loading = false loadingScriptId = nil return end
    if os.clock() >= leaseUntil then terminate("运行租约已到期") loading = false loadingScriptId = nil return end
    if not data then
        loading = false
        loadingScriptId = nil
        if authorizationErrors[err] then terminate("授权已失效：" .. errorText(err))
        else setStatus("加载失败：" .. errorText(err or "INVALID_RESPONSE")) end
        return
    end
    local plainJson, decryptErr = Crypto.decryptLoadPayload(activeEncKey, activeMacKey, script.id, activeSessionId, data)
    local decodedOk, payload = false, nil
    if plainJson and not decryptErr then
        decodedOk, payload = pcall(Http.JSONDecode, Http, plainJson)
    end
    plainJson = nil
    if not decodedOk or type(payload) ~= "table"
        or payload.id ~= script.id
        or payload.nonce ~= reqNonce
        or type(payload.source) ~= "string" then
        payload = nil
        loading = false
        loadingScriptId = nil
        setStatus("加载失败：" .. errorText(decryptErr or "INVALID_RESPONSE"))
        return
    end
    local nextCount = tonumber(payload.loadCount)
    if nextCount and nextCount >= 0 then
        loadCounts[script.id] = math.floor(nextCount)
    else
        loadCounts[script.id] = getScriptLoadCount(script) + 1
    end
    script.loadCount = loadCounts[script.id]
    refreshView()
    local compiled, fn = pcall(loadstringFn, payload.source, "=Hub/" .. script.id)
    payload = nil
    if not owner.alive then loading = false loadingScriptId = nil return end
    if os.clock() >= leaseUntil then terminate("运行租约已到期") loading = false loadingScriptId = nil return end
    if not compiled or type(fn) ~= "function" then loading = false loadingScriptId = nil setStatus("脚本编译失败") return end
    -- 下载/编译防连点锁不覆盖原脚本运行期；再次执行不清理已有实例。
    startedScripts[script.id] = invocation
    loading, loadingScriptId = false, nil
    setStatus("运行中：" .. script.nameZh .. "；再次加载将叠加执行")
    if not owner.alive or token ~= activeToken then return end
    if os.clock() >= leaseUntil then terminate("运行租约已到期") return end
    local ok = pcall(fn)
    if not owner.alive or startedScripts[script.id] ~= invocation then return end
    invocation.state = ok and "running" or "error"
    if activeRun == invocation then
        setStatus(ok and ("运行中：" .. script.nameZh .. "；再次加载会额外执行一份，不清理已有实例")
            or "脚本启动异常，授权监控继续；可再次点击重试")
    else
        refreshView()
    end
end

loadFeedbacks = function()
    if not owner.alive or not token then return end
    local activeToken = token
    if feedbackLoadedToken == activeToken or feedbackLoadingToken == activeToken then return end
    feedbackLoadingToken = activeToken
    local data, err = api("GET", "/api/hub/feedbacks", nil, activeToken)
    if feedbackLoadingToken == activeToken then feedbackLoadingToken = nil end
    if not owner.alive or token ~= activeToken then return end
    if data and type(data.votes) == "table" then
        local nextMap = {}
        for id, sel in pairs(data.votes) do
            if type(id) == "string" and (sel == "HELPFUL" or sel == "UNHELPFUL") then
                nextMap[id] = sel
            end
        end
        myFeedbacks = nextMap
        feedbackLoadedToken = activeToken
        refreshView()
    elseif authorizationErrors[err] then
        terminate("授权已失效：" .. errorText(err))
    else
        feedbackLoadedToken = nil
    end
end

submitFeedback = function(script, clicked)
    if not owner.alive then return end
    if not token then setStatus("请先校验 Key 后再评价脚本") return end
    if os.clock() >= leaseUntil then terminate("运行租约已到期") return end
    if feedbackBusy[script.id] then return end
    if not script.enabled then setStatus("待上架脚本暂不支持评价") return end
    if entitlement and entitlement.kind == "GAME" and entitlement.gameId ~= script.gameId then
        setStatus("此 Key 未包含该游戏，仅支持评价已授权脚本")
        return
    end
    -- Wait for the initial selection before deciding between voting and CLEAR.
    local expectedToken = token
    if feedbackLoadedToken ~= expectedToken then
        loadFeedbacks()
        if not owner.alive or token ~= expectedToken then return end
        if feedbackLoadedToken ~= expectedToken then
            setStatus("评价状态尚未就绪，请稍后点击重试")
            return
        end
    end
    if os.clock() >= leaseUntil then terminate("运行租约已到期") return end
    local current = myFeedbacks[script.id]
    local vote = (current == clicked) and "CLEAR" or clicked
    feedbackBusy[script.id] = true
    local activeToken = token
    refreshView()
    local data, err = api("POST", "/api/hub/scripts/" .. script.id .. "/feedback", { vote = vote }, activeToken)
    feedbackBusy[script.id] = nil
    if not owner.alive or token ~= activeToken then return end
    if os.clock() >= leaseUntil then terminate("运行租约已到期") return end
    if not data or type(data.helpfulCount) ~= "number" or type(data.unhelpfulCount) ~= "number" then
        if authorizationErrors[err] then
            terminate("授权已失效：" .. errorText(err))
        else
            setStatus("评价失败：" .. errorText(err or "INVALID_RESPONSE"))
        end
        return
    end
    local helpful = math.max(0, math.floor(data.helpfulCount))
    local unhelpful = math.max(0, math.floor(data.unhelpfulCount))
    feedbackCounts[script.id] = { helpful = helpful, unhelpful = unhelpful }
    script.helpfulCount = helpful
    script.unhelpfulCount = unhelpful
    if data.selection == "HELPFUL" or data.selection == "UNHELPFUL" then
        myFeedbacks[script.id] = data.selection
    else
        myFeedbacks[script.id] = nil
    end
    local summary = Runtime.feedbackSummary(helpful, unhelpful)
    local suffix = summary.rate and ("（好评率 " .. tostring(summary.rate) .. "%）") or ""
    if myFeedbacks[script.id] == "HELPFUL" then
        setStatus("已标记好用：" .. script.nameZh .. suffix)
    elseif myFeedbacks[script.id] == "UNHELPFUL" then
        setStatus("已标记不好用：" .. script.nameZh .. suffix)
    else
        setStatus("已取消评价：" .. script.nameZh)
    end
end

-- UI 的资源作用域仅属于这一轮视图；销毁它不会改变授权控制器。
-- 优先使用独立 UI 容器减少与游戏界面的干扰；容器隔离不替代后台授权。
local function buildView(uiContext)
    local function object(className, properties, parent)
        local item = Instance.new(className)
        if className == "TextButton" then
            item.Style = Enum.ButtonStyle.Custom
            item.AutoButtonColor = false
        end
        if className == "Frame" or className == "ScrollingFrame" or className == "TextLabel" or className == "TextButton" or className == "TextBox" or className == "ImageLabel" then
            item.AnchorPoint = Vector2.new(0, 0)
            item.AutomaticSize = Enum.AutomaticSize.None
            item.SizeConstraint = Enum.SizeConstraint.RelativeXY
            item.Rotation = 0
            item.ZIndex = 2
        end
        if className == "TextLabel" or className == "ImageLabel" then
            item.Active = false
            item.Selectable = false
        end
        for key, value in pairs(properties) do item[key] = value end
        item.Parent = parent
        return item
    end
    local colors = {
        canvas = Color3.fromRGB(15, 18, 25), surface = Color3.fromRGB(24, 29, 39),
        surfaceElevated = Color3.fromRGB(30, 36, 48), surfaceDisabled = Color3.fromRGB(18, 22, 30),
        input = Color3.fromRGB(20, 24, 33), border = Color3.fromRGB(46, 55, 72),
        text = Color3.fromRGB(240, 243, 250), muted = Color3.fromRGB(158, 170, 190),
        disabledText = Color3.fromRGB(98, 108, 126),
        accent = Color3.fromRGB(240, 100, 75), ink = Color3.fromRGB(39, 19, 15),
        accentBg = Color3.fromRGB(54, 30, 28), accentBorder = Color3.fromRGB(96, 54, 48),
        success = Color3.fromRGB(115, 205, 166), successBg = Color3.fromRGB(27, 56, 46),
        danger = Color3.fromRGB(244, 164, 164), dangerBg = Color3.fromRGB(72, 34, 38),
    }
    local function rounded(item, radius)
        object("UICorner", { CornerRadius = UDim.new(0, radius or 10) }, item)
        return item
    end
    local function outline(item, color)
        return object("UIStroke", { Color = color or colors.border, Thickness = 1, ApplyStrokeMode = Enum.ApplyStrokeMode.Border }, item)
    end
    local function text(parent, name, value, size, color)
        return object("TextLabel", {
            Name = name, BackgroundTransparency = 1, BorderSizePixel = 0, Text = value, RichText = false,
            TextColor3 = color or colors.text, Font = Enum.Font.Gotham, TextSize = size or 14,
            TextWrapped = true, TextTruncate = Enum.TextTruncate.AtEnd,
            TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Top,
        }, parent)
    end
    local function place(item, x, y, width, height)
        item.AnchorPoint = Vector2.new(0, 0)
        item.Position = UDim2.fromOffset(x, y)
        item.Size = UDim2.fromOffset(width, height)
    end
    local function button(parent, name, value, primary)
        local item = rounded(object("TextButton", {
            Name = name, BackgroundColor3 = primary and colors.accent or colors.surface,
            TextColor3 = primary and colors.ink or colors.text, Font = Enum.Font.GothamMedium,
            TextSize = 13, TextScaled = false, Text = value, Active = true, Selectable = true, AutoButtonColor = false, BorderSizePixel = 0,
        }, parent), 9)
        if not primary then outline(item) end
        return item
    end
    local function input(parent, name, placeholder)
        local field = rounded(object("TextBox", {
            Name = name, BackgroundColor3 = colors.input, TextColor3 = colors.text,
            PlaceholderColor3 = colors.muted, Font = Enum.Font.Gotham, TextSize = 12,
            TextXAlignment = Enum.TextXAlignment.Left, TextYAlignment = Enum.TextYAlignment.Center,
            PlaceholderText = placeholder, Text = "", ClearTextOnFocus = false, BorderSizePixel = 0,
            ClipsDescendants = true, TextWrapped = false, MultiLine = false,
            TextTruncate = Enum.TextTruncate.AtEnd, ZIndex = 6,
        }, parent), 9)
        object("UIPadding", { PaddingLeft = UDim.new(0, 10), PaddingRight = UDim.new(0, 10) }, field)
        outline(field)
        return field
    end
    local gui = object("ScreenGui", { Name = "RSZH_Hub", ResetOnSpawn = false, DisplayOrder = 10000, ZIndexBehavior = Enum.ZIndexBehavior.Sibling }, nil)
    uiContext.onCleanup(function() gui:Destroy() end)
    local protectFn = protectgui or (syn and syn.protect_gui)
    if type(protectFn) == "function" then pcall(protectFn, gui) end
    local function attach(provider)
        local ok, parent = pcall(provider)
        if not ok or parent == nil then return false end
        return pcall(function() gui.Parent = parent end)
    end
    local mounted = (type(gethui) == "function" and attach(gethui))
        or (type(get_hidden_gui) == "function" and attach(get_hidden_gui))
        or attach(function() return game:GetService("CoreGui") end)
        or attach(function() return player:WaitForChild("PlayerGui", 10) end)
    assert(mounted, "玩家界面尚未就绪，请重新加载入口恢复界面")
    local guiParent = gui.Parent
    local viewport = object("Frame", {
        Name = "HubViewport", AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.new(0.5, 0, 0.5, -20),
        Size = UDim2.new(0.94, 0, 0.9, -40), BackgroundTransparency = 1, BorderSizePixel = 0,
    }, gui)
    object("UISizeConstraint", { MaxSize = Vector2.new(1040, 720) }, viewport)
    -- The workspace stays horizontal; main stage switches between Current/Game Detail and All Games Gallery.
    local panel = rounded(object("Frame", {
        Name = "HubWindow", AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(0.5, 0.5),
        Size = UDim2.fromOffset(700, 408), BackgroundColor3 = colors.canvas, BorderSizePixel = 0,
        ClipsDescendants = true, Visible = true,
    }, viewport), 16)
    outline(panel)
    local uiScale = object("UIScale", { Name = "WorkspaceScale", Scale = 1 }, panel)
    local brand = rounded(object("TextLabel", { Name = "Brand", Text = "ZS", BackgroundColor3 = colors.accent,
        Font = Enum.Font.GothamBold, TextSize = 17, TextColor3 = colors.ink, BorderSizePixel = 0 }, panel), 10)
    local heading = text(panel, "Heading", "ZS HUB", 21)
    heading.Font = Enum.Font.GothamBold
    local subtitle = text(panel, "Subtitle", "拖动标题栏移动窗口 · 浏览全部支持游戏与脚本", 12, colors.muted)
    local dragHandle = object("Frame", { Name = "DragHandle", BackgroundTransparency = 1,
        Active = true, Selectable = false, BorderSizePixel = 0, ZIndex = 8 }, panel)
    local closeButton = button(panel, "CloseView", "关闭界面")
    local collapseButton = button(panel, "CollapseView", "收起")

    -- 左侧栏：清爽的访问授权卡片
    local authorization = rounded(object("Frame", { Name = "Authorization", BackgroundColor3 = colors.surface, BorderSizePixel = 0 }, panel), 12)
    outline(authorization)
    local authTitle = text(authorization, "AuthTitle", "访问授权", 13)
    authTitle.Font = Enum.Font.GothamMedium
    local authBadge = text(authorization, "AuthBadge", "未校验", 11, colors.muted)
    authBadge.TextXAlignment = Enum.TextXAlignment.Right
    local status = text(authorization, "SessionStatus", statusMessage, 11, colors.muted)
    local keyBox = input(authorization, "KeyInput", "请输入 Key")
    local loginButton = button(authorization, "ValidateKey", "校验 Key", true)
    loginButton.ZIndex = 6
    local kindLabel = text(authorization, "EntitlementKind", "", 15)
    kindLabel.Font = Enum.Font.GothamBold
    local expiryLabel = text(authorization, "ExpiryLabel", "剩余有效期", 11, colors.muted)
    local expiryValue = text(authorization, "ExpiryValue", "", 13)
    expiryValue.Font = Enum.Font.GothamMedium
    local expiryDateLabel = text(authorization, "ExpiryDateLabel", "到期时间", 11, colors.muted)
    local expiryDateValue = text(authorization, "ExpiryDateValue", "", 12, colors.text)
    expiryDateValue.Font = Enum.Font.GothamMedium
    local grantNote = text(authorization, "GrantNote", "", 11, colors.muted)
    local buyButton = rounded(object("TextButton", {
        Name = "BuyScripts", BackgroundColor3 = colors.surfaceElevated,
        TextColor3 = colors.accent, Font = Enum.Font.GothamBold,
        TextSize = 13, TextScaled = false, Text = "🛒 官网购买 VIP / Key",
        Active = true, Selectable = true, AutoButtonColor = false, BorderSizePixel = 0, ZIndex = 6,
    }, panel), 9)
    outline(buyButton, colors.accent)

    -- 右侧主舞台顶部导航栏：当前游戏 Tab | 全部支持游戏 (N款) Tab + 全局搜索框
    local tabCurrentBtn = rounded(object("TextButton", {
        Name = "TabCurrentGame", BackgroundColor3 = colors.accent, TextColor3 = colors.ink,
        Font = Enum.Font.GothamBold, TextSize = 13, TextScaled = false, Text = "当前游戏",
        Active = true, Selectable = true, AutoButtonColor = false, BorderSizePixel = 0, ZIndex = 6,
    }, panel), 9)
    local tabCurrentStroke = outline(tabCurrentBtn, colors.accent)
    local tabAllGamesBtn = rounded(object("TextButton", {
        Name = "TabAllGames", BackgroundColor3 = colors.surface, TextColor3 = colors.text,
        Font = Enum.Font.GothamBold, TextSize = 13, TextScaled = false, Text = "全部支持游戏",
        Active = true, Selectable = true, AutoButtonColor = false, BorderSizePixel = 0, ZIndex = 6,
    }, panel), 9)
    local tabAllGamesStroke = outline(tabAllGamesBtn, colors.border)
    local navCountLabel = text(panel, "GameNavCount", "1 款", 11, colors.muted)
    navCountLabel.Visible = false
    local gameSearchBox = input(panel, "GameSearchInput", "搜索游戏或脚本名称…")

    -- 右侧主舞台顶部：每日更新单行紧凑上下滚动条（点击直达脚本/游戏，右侧可展开全部更新）
    local dailyUpdateBar = rounded(object("Frame", {
        Name = "DailyUpdateBar", BackgroundColor3 = colors.surface, BorderSizePixel = 0,
        ClipsDescendants = true, Visible = false, ZIndex = 4,
    }, panel), 9)
    outline(dailyUpdateBar, colors.accentBorder)
    local dailyUpdateBadge = rounded(text(dailyUpdateBar, "DailyUpdateBadge", "🔥 每日更新", 10, colors.accent), 6)
    dailyUpdateBadge.Font = Enum.Font.GothamBold
    dailyUpdateBadge.BackgroundTransparency = 0
    dailyUpdateBadge.BackgroundColor3 = colors.accentBg
    dailyUpdateBadge.TextXAlignment = Enum.TextXAlignment.Center
    dailyUpdateBadge.TextYAlignment = Enum.TextYAlignment.Center
    dailyUpdateBadge.TextWrapped = false
    dailyUpdateBadge.ZIndex = 5
    local dailyUpdateViewport = object("TextButton", {
        Name = "DailyUpdateViewport", Text = "", BackgroundTransparency = 1, BorderSizePixel = 0,
        ClipsDescendants = true, Active = true, Selectable = true, AutoButtonColor = false, ZIndex = 5,
    }, dailyUpdateBar)
    local function createTickerSlot(slotName)
        local slot = object("Frame", {
            Name = slotName, BackgroundTransparency = 1, BorderSizePixel = 0,
            Size = UDim2.fromScale(1, 1), ZIndex = 5,
        }, dailyUpdateViewport)
        local tag = rounded(text(slot, slotName .. "_Tag", "更新", 10, colors.accent), 4)
        tag.Font = Enum.Font.GothamBold
        tag.BackgroundTransparency = 0
        tag.BackgroundColor3 = colors.accentBg
        tag.TextXAlignment = Enum.TextXAlignment.Center
        tag.TextYAlignment = Enum.TextYAlignment.Center
        tag.TextWrapped = false
        tag.ZIndex = 5
        local summary = text(slot, slotName .. "_Summary", "", 11, colors.text)
        summary.Font = Enum.Font.GothamMedium
        summary.TextWrapped = false
        summary.TextYAlignment = Enum.TextYAlignment.Center
        summary.ZIndex = 5
        local timeLabel = text(slot, slotName .. "_Time", "", 10, colors.muted)
        timeLabel.TextWrapped = false
        timeLabel.TextXAlignment = Enum.TextXAlignment.Right
        timeLabel.TextYAlignment = Enum.TextYAlignment.Center
        timeLabel.ZIndex = 5
        return { root = slot, tag = tag, summary = summary, timeLabel = timeLabel }
    end
    local tickerSlotA = createTickerSlot("DailyUpdateSlotA")
    local tickerSlotB = createTickerSlot("DailyUpdateSlotB")
    tickerSlotB.root.Visible = false
    local dailyUpdateCounter = text(dailyUpdateBar, "DailyUpdateCounter", "1/1", 10, colors.muted)
    dailyUpdateCounter.TextXAlignment = Enum.TextXAlignment.Right
    dailyUpdateCounter.TextYAlignment = Enum.TextYAlignment.Center
    dailyUpdateCounter.TextWrapped = false
    dailyUpdateCounter.ZIndex = 5
    local dailyUpdateAllBtn = rounded(object("TextButton", {
        Name = "DailyUpdateAllBtn", BackgroundColor3 = colors.surfaceElevated, TextColor3 = colors.accent,
        Font = Enum.Font.GothamMedium, TextSize = 10, TextScaled = false, Text = "全部 ›",
        Active = true, Selectable = true, AutoButtonColor = false, BorderSizePixel = 0, ZIndex = 6,
    }, dailyUpdateBar), 6)
    outline(dailyUpdateAllBtn, colors.border)

    -- 右侧视图 1：所选游戏的详情横幅卡片 + 脚本三列网格
    local gameDetailCard = rounded(object("Frame", { Name = "GameDetailCard", BackgroundColor3 = colors.surface, BorderSizePixel = 0 }, panel), 12)
    outline(gameDetailCard)
    local libraryTitle = text(panel, "LibraryTitle", "当前游戏", 16)
    libraryTitle.Font = Enum.Font.GothamBold
    libraryTitle.TextWrapped = false
    local gameNameEn = text(panel, "CurrentGameNameEn", "游戏资料待同步", 12, colors.muted)
    gameNameEn.TextWrapped = false
    local gameMatchBadge = rounded(text(panel, "GameMatchBadge", "当前游戏", 11, colors.accent), 6)
    gameMatchBadge.BackgroundTransparency = 0
    gameMatchBadge.BackgroundColor3 = colors.surfaceElevated
    gameMatchBadge.TextXAlignment = Enum.TextXAlignment.Center
    gameMatchBadge.TextYAlignment = Enum.TextYAlignment.Center
    local backToGalleryBtn = rounded(object("TextButton", {
        Name = "BackToGallery", BackgroundColor3 = colors.surfaceElevated, TextColor3 = colors.accent,
        Font = Enum.Font.GothamMedium, TextSize = 11, TextScaled = false, Text = "← 全部游戏",
        Active = true, Selectable = true, AutoButtonColor = false, BorderSizePixel = 0, Visible = false, ZIndex = 6,
    }, panel), 6)
    outline(backToGalleryBtn, colors.accent)
    local gamePlaceholder = rounded(text(panel, "CurrentGamePlaceholder", "游戏", 12, colors.muted), 9)
    gamePlaceholder.BackgroundTransparency, gamePlaceholder.BackgroundColor3 = 0, colors.surfaceElevated
    gamePlaceholder.TextXAlignment, gamePlaceholder.TextYAlignment = Enum.TextXAlignment.Center, Enum.TextYAlignment.Center
    local gameImage = rounded(object("ImageLabel", { Name = "CurrentGameImage", BackgroundTransparency = 1, BorderSizePixel = 0,
        ScaleType = Enum.ScaleType.Fit, Image = "", ZIndex = 3 }, panel), 9)
    local operationStatus = text(panel, "OperationStatus", "选择脚本后手动加载", 12, colors.muted)
    operationStatus.TextWrapped = false
    local countLabel = text(panel, "ScriptCount", "正在同步目录", 12, colors.muted)
    countLabel.TextXAlignment = Enum.TextXAlignment.Right

    local list = object("ScrollingFrame", {
        Name = "ScriptGrid", BackgroundTransparency = 1, BorderSizePixel = 0,
        ScrollBarThickness = 3, ScrollBarImageColor3 = colors.border,
        ScrollingDirection = Enum.ScrollingDirection.Y, AutomaticCanvasSize = Enum.AutomaticSize.None,
        CanvasSize = UDim2.new(), ClipsDescendants = true,
    }, panel)
    object("UIPadding", { PaddingLeft = UDim.new(0, 2), PaddingRight = UDim.new(0, 2), PaddingTop = UDim.new(0, 2), PaddingBottom = UDim.new(0, 12) }, list)
    local function section(name, title, emptyText)
        local root = object("Frame", { Name = name .. "Section", BackgroundTransparency = 1, BorderSizePixel = 0 }, list)
        local label = text(root, name .. "Title", title, 14)
        label.Font = Enum.Font.GothamMedium
        local count = text(root, name .. "Count", "0 个", 12, colors.muted)
        count.TextXAlignment = Enum.TextXAlignment.Right
        local content = object("Frame", { Name = name .. "Cards", BackgroundTransparency = 1, BorderSizePixel = 0 }, root)
        local grid = object("UIGridLayout", { Name = name .. "CardLayout", CellPadding = UDim2.fromOffset(12, 12),
            FillDirection = Enum.FillDirection.Horizontal, HorizontalAlignment = Enum.HorizontalAlignment.Left,
            SortOrder = Enum.SortOrder.LayoutOrder }, content)
        local empty = text(root, name .. "Empty", emptyText, 12, colors.muted)
        return { root = root, title = label, count = count, content = content, grid = grid, empty = empty, size = 0 }
    end
    local currentSection = section("Current", "当前游戏", "当前游戏暂无适配脚本")
    local universalSection = section("Universal", "通用脚本", "暂无通用脚本")
    local retryCatalogButton = button(list, "RetryCatalog", "↻ 重新加载目录", true)
    retryCatalogButton.Visible = false

    -- 右侧视图 2：全部支持游戏大画廊（3列大图标海报卡片墙）
    local gameNavList = object("ScrollingFrame", {
        Name = "GameNavList", BackgroundTransparency = 1, BorderSizePixel = 0,
        ScrollBarThickness = 3, ScrollBarImageColor3 = colors.border,
        ScrollingDirection = Enum.ScrollingDirection.Y, AutomaticCanvasSize = Enum.AutomaticSize.None,
        CanvasSize = UDim2.new(), ClipsDescendants = true, Visible = false,
    }, panel)
    object("UIPadding", { PaddingLeft = UDim.new(0, 2), PaddingRight = UDim.new(0, 2), PaddingTop = UDim.new(0, 2), PaddingBottom = UDim.new(0, 12) }, gameNavList)
    local gameCardsContainer = object("Frame", {
        Name = "GameCardsContainer", BackgroundTransparency = 1, BorderSizePixel = 0,
    }, gameNavList)
    local gameGalleryGrid = object("UIGridLayout", {
        Name = "GameGalleryLayout", CellPadding = UDim2.fromOffset(12, 12),
        FillDirection = Enum.FillDirection.Horizontal, HorizontalAlignment = Enum.HorizontalAlignment.Left,
        SortOrder = Enum.SortOrder.LayoutOrder,
    }, gameCardsContainer)
    local gameNavEmpty = text(gameNavList, "GameNavEmpty", "未找到匹配的游戏，请尝试其他搜索关键词", 13, colors.muted)
    gameNavEmpty.Visible = false

    local footerNote = text(panel, "FooterNote", "原脚本独立加载 · 授权在后台持续校验", 12, colors.muted)
    local stopButton = button(panel, "EndSession", "结束本局")
    stopButton.TextColor3 = colors.danger
    local toggle = button(gui, "ToggleHub", "打开 Hub")
    toggle.Visible = false
    toggle.Position = UDim2.new(1, -132, 0, 12)
    toggle.Size = UDim2.fromOffset(116, 44)
    local authPrompt = object("TextButton", { Name = "AuthPromptOverlay", Text = "", AutoButtonColor = false,
        BackgroundColor3 = Color3.fromRGB(0, 0, 0), BackgroundTransparency = 0.3, BorderSizePixel = 0,
        Size = UDim2.fromScale(1, 1), Visible = false, Active = true, Modal = true, ZIndex = 50 }, panel)
    local promptPanel = rounded(object("Frame", { Name = "AuthPrompt", AnchorPoint = Vector2.new(0.5, 0.5),
        Position = UDim2.fromScale(0.5, 0.5), Size = UDim2.fromOffset(360, 204),
        BackgroundColor3 = colors.surface, BorderSizePixel = 0, Active = true, ZIndex = 51 }, authPrompt), 12)
    outline(promptPanel)
    local promptTitle = text(promptPanel, "AuthPromptTitle", "请先校验 Key", 18)
    promptTitle.Font, promptTitle.ZIndex = Enum.Font.GothamBold, 52
    place(promptTitle, 20, 20, 320, 26)
    local promptBody = text(promptPanel, "AuthPromptBody", "在左侧输入 Key 并完成校验后，再点击脚本加载。", 14, colors.muted)
    promptBody.ZIndex = 52
    place(promptBody, 20, 56, 320, 62)
    local promptBuy = button(promptPanel, "AuthPromptBuy", "🛒 官网购买 Key", true)
    promptBuy.ZIndex = 52
    place(promptBuy, 20, 136, 156, 44)
    local promptValidate = button(promptPanel, "AuthPromptValidate", "已有 Key", false)
    promptValidate.ZIndex = 52
    place(promptValidate, 184, 136, 156, 44)
    local promptGameId = nil

    -- 每日更新完整记录弹窗（点击轮播条右侧“全部 ›”展开）
    local updateModal = object("TextButton", { Name = "UpdateListOverlay", Text = "", AutoButtonColor = false,
        BackgroundColor3 = Color3.fromRGB(0, 0, 0), BackgroundTransparency = 0.35, BorderSizePixel = 0,
        Size = UDim2.fromScale(1, 1), Visible = false, Active = true, Modal = true, ZIndex = 50 }, panel)
    local updatePanel = rounded(object("Frame", { Name = "UpdateListPanel", AnchorPoint = Vector2.new(0.5, 0.5),
        Position = UDim2.fromScale(0.5, 0.5), Size = UDim2.fromOffset(480, 360),
        BackgroundColor3 = colors.surface, BorderSizePixel = 0, Active = true, ZIndex = 51 }, updateModal), 12)
    outline(updatePanel)
    local updateModalTitle = text(updatePanel, "UpdateModalTitle", "🔥 每日更新", 16)
    updateModalTitle.Font, updateModalTitle.ZIndex = Enum.Font.GothamBold, 52
    local updateModalSub = text(updatePanel, "UpdateModalSub", "最近更新脚本 · 点击直达对应游戏", 11, colors.muted)
    updateModalSub.ZIndex = 52
    local updateModalClose = rounded(object("TextButton", {
        Name = "UpdateModalClose", BackgroundColor3 = colors.surfaceElevated, TextColor3 = colors.text,
        Font = Enum.Font.GothamMedium, TextSize = 12, TextScaled = false, Text = "关闭",
        Active = true, Selectable = true, AutoButtonColor = false, BorderSizePixel = 0, ZIndex = 53,
    }, updatePanel), 7)
    outline(updateModalClose, colors.border)
    local updateListScroll = object("ScrollingFrame", {
        Name = "UpdateListScroll", BackgroundTransparency = 1, BorderSizePixel = 0,
        ScrollBarThickness = 3, ScrollBarImageColor3 = colors.border,
        ScrollingDirection = Enum.ScrollingDirection.Y, AutomaticCanvasSize = Enum.AutomaticSize.None,
        CanvasSize = UDim2.new(), ClipsDescendants = true, ZIndex = 52,
    }, updatePanel)
    local updateRows = {}

    -- 窗口右下角浮层购买气泡（仅对未校验/单游戏 Key 用户间歇弹出，点击直达官网商店）
    local purchaseBubble = rounded(object("Frame", {
        Name = "PurchaseBubble", BackgroundColor3 = colors.surfaceElevated, BorderSizePixel = 0,
        ClipsDescendants = true, Visible = false, Active = true, ZIndex = 20,
    }, panel), 11)
    outline(purchaseBubble, colors.accentBorder)
    local purchaseBubbleBody = object("TextButton", {
        Name = "PurchaseBubbleBody", Text = "", BackgroundTransparency = 1, BorderSizePixel = 0,
        Active = true, Selectable = true, AutoButtonColor = false, ZIndex = 21,
    }, purchaseBubble)
    local purchaseBubbleIcon = rounded(text(purchaseBubbleBody, "PurchaseBubbleIcon", "🛒", 13, colors.accent), 8)
    purchaseBubbleIcon.BackgroundTransparency = 0
    purchaseBubbleIcon.BackgroundColor3 = colors.accentBg
    purchaseBubbleIcon.TextXAlignment = Enum.TextXAlignment.Center
    purchaseBubbleIcon.TextYAlignment = Enum.TextYAlignment.Center
    purchaseBubbleIcon.TextWrapped = false
    purchaseBubbleIcon.ZIndex = 21
    local purchaseBubbleTitle = text(purchaseBubbleBody, "PurchaseBubbleTitle", "", 11, colors.text)
    purchaseBubbleTitle.Font = Enum.Font.GothamMedium
    purchaseBubbleTitle.TextWrapped = false
    purchaseBubbleTitle.TextYAlignment = Enum.TextYAlignment.Center
    purchaseBubbleTitle.ZIndex = 21
    local purchaseBubbleSub = text(purchaseBubbleBody, "PurchaseBubbleSub", "", 10, colors.accent)
    purchaseBubbleSub.TextWrapped = false
    purchaseBubbleSub.TextYAlignment = Enum.TextYAlignment.Center
    purchaseBubbleSub.ZIndex = 21
    local purchaseBubbleClose = rounded(object("TextButton", {
        Name = "PurchaseBubbleClose", Text = "×", BackgroundColor3 = colors.surface, TextColor3 = colors.muted,
        Font = Enum.Font.GothamBold, TextSize = 12, TextScaled = false,
        Active = true, Selectable = true, AutoButtonColor = false, BorderSizePixel = 0, ZIndex = 22,
    }, purchaseBubble), 6)
    outline(purchaseBubbleClose, colors.border)

    local cards, cardParts = {}, {}
    local navButtons, navParts = {}, {}
    local groups, activeGroup = {}, nil
    local recentUpdates, todayUpdateCount = {}, 0
    local tickerIndex, tickerActiveSlot, tickerHovering, tickerTransitioning = 1, tickerSlotA, false, false
    local purchaseBubbleIndex, purchaseBubbleShowing, purchaseBubbleDismissed, purchaseBubbleHovering = 1, false, false, false
    local purchaseBubbleTargetPos, purchaseBubbleHiddenPos = UDim2.fromOffset(0, 0), UDim2.fromOffset(0, 0)
    local currentBubbleItem = nil
    local highlightedScriptId, highlightToken = nil, 0
    local suppressSearchRender = false
    local lastViewportW, lastViewportH = 1040, 720
    local currentView = { context = uiContext, status = status, keyBox = keyBox }
    local function closeUI()
        if view == currentView then view = nil end
        uiContext.stop()
    end
    currentView.dismissAuthPrompt = function() authPrompt.Visible = false end
    currentView.destroy = closeUI
    currentView.focus = function() gui.Enabled = true panel.Visible = true toggle.Visible = false end
    local function connect(signal, callback)
        local connection = signal:Connect(function(...)
            if uiContext.alive then callback(...) end
        end)
        uiContext.onCleanup(function() connection:Disconnect() end)
    end
    local inputEpoch = 0
    local lastChildActionAt = -1
    local lastChildTouchInput = nil
    local function bindClick(btn, callback, clickOpts)
        local lastKind, lastAt = nil, -1
        local touch, touchStart, touchEpoch, scrollPositions
        local function available()
            if not uiContext.alive or btn.Parent == nil or btn.Active == false then return false end
            local node = btn
            while node do
                local class = node.ClassName
                if (class == "ScreenGui" and node.Enabled == false)
                    or ((class == "Frame" or class == "ScrollingFrame" or class == "TextButton") and node.Visible == false) then return false end
                node = node.Parent
            end
            return true
        end
        local function makeTrigger(kind)
            return function()
                if not available() then return end
                local now = os.clock()
                if clickOpts and clickOpts.ignoreChildClick and now - lastChildActionAt < 0.15 then return end
                if lastKind ~= nil and lastKind ~= kind and now - lastAt < 0.15 then return end
                lastKind, lastAt = kind, now
                if clickOpts and clickOpts.isChildAction then lastChildActionAt = now end
                callback()
            end
        end
        -- Native signals disconnect on Destroy; replaced cards are not retained by UI cleanup.
        btn.Activated:Connect(makeTrigger("activated"))
        btn.MouseButton1Click:Connect(makeTrigger("mouse"))
        btn.ChildAdded:Connect(function(child)
            if uiContext.alive and btn.Parent and child.ClassName == "UIScale" then pcall(function() child:Destroy() end) end
        end)
        local fireTouch = makeTrigger("touch")
        local function point(input) return input and input.Position and Vector2.new(input.Position.X, input.Position.Y) end
        local function contains(item, p)
            local pos, size = item.AbsolutePosition, item.AbsoluteSize
            return pos and size and size.X > 0 and size.Y > 0 and p.X >= pos.X and p.Y >= pos.Y
                and p.X < pos.X + size.X and p.Y < pos.Y + size.Y
        end
        local function hitsExcluded(p)
            if not clickOpts or not clickOpts.exclude or not p then return false end
            local parentSize = btn.AbsoluteSize
            for _, child in ipairs(clickOpts.exclude) do
                if child and child.Parent and child.Visible ~= false then
                    local cSize = child.AbsoluteSize
                    if parentSize and cSize and cSize.X > 0 and cSize.Y > 0
                        and cSize.X < parentSize.X and cSize.Y < parentSize.Y
                        and contains(child, p) then
                        return true
                    end
                end
            end
            return false
        end
        btn.InputBegan:Connect(function(input)
            local p = point(input)
            if touch or not input or input.UserInputType ~= Enum.UserInputType.Touch or not available() or not p or not contains(btn, p) or hitsExcluded(p) then return end
            if clickOpts and clickOpts.isChildAction then lastChildTouchInput = input end
            touch, touchStart, touchEpoch, scrollPositions = input, p, inputEpoch, {}
            local node = btn.Parent
            while node do
                if node.ClassName == "ScrollingFrame" then scrollPositions[node] = node.CanvasPosition end
                node = node.Parent
            end
        end)
        btn.InputChanged:Connect(function(input)
            if touch and input == touch and point(input) and (point(input) - touchStart).Magnitude > 8 then touch = nil end
        end)
        btn.InputEnded:Connect(function(input)
            if not input or input ~= touch then return end
            touch = nil
            local p = point(input)
            if clickOpts and clickOpts.ignoreChildClick and input == lastChildTouchInput then return end
            if not available() or touchEpoch ~= inputEpoch or not p or (p - touchStart).Magnitude > 8 or not contains(btn, p) or hitsExcluded(p) then return end
            local node = btn.Parent
            while node do
                if (node.ClassName == "Frame" or node.ClassName == "ScrollingFrame") and node.ClipsDescendants and not contains(node, p) then return end
                if node.ClassName == "ScrollingFrame" and node.CanvasPosition ~= scrollPositions[node] then return end
                node = node.Parent
            end
            fireTouch()
        end)
    end
    local buyFeedbackToken = 0
    local function triggerPurchase(targetGameId)
        local opened, copied, targetUrl = openPurchaseUrl(targetGameId)
        if not uiContext.alive then return end
        buyFeedbackToken += 1
        local currentToken = buyFeedbackToken
        if opened then
            buyButton.Text = "✓ 已打开官网"
            setStatus(copied and "已打开官网商店（同时已复制链接）" or "已在浏览器打开官网商店")
        elseif copied then
            buyButton.Text = "✓ 已复制官网链接"
            setStatus("当前环境未开放自动弹浏览器，已复制链接：" .. targetUrl)
        else
            buyButton.Text = "请访问 zldelf.cloud"
            setStatus("请在浏览器打开：" .. targetUrl)
        end
        task.spawn(function()
            task.wait(3)
            if uiContext.alive and buyFeedbackToken == currentToken then
                buyButton.Text = "🛒 官网购买 VIP / Key"
            end
        end)
    end
    bindClick(promptBuy, function()
        local gid = promptGameId
        currentView.dismissAuthPrompt()
        triggerPurchase(gid)
    end)
    bindClick(promptValidate, function()
        currentView.dismissAuthPrompt()
        if not token and not loginBusy then pcall(function() keyBox:CaptureFocus() end) end
    end)
    local function notGranted(script)
        return entitlement and entitlement.kind == "GAME" and entitlement.gameId ~= script.gameId
    end
    local function promptPurchase(script)
        promptGameId = (not script.universal) and script.gameId or nil
        promptTitle.Text = "此 Key 未包含该游戏"
        promptBody.Text = script.universal
            and "当前单游戏 Key 不含此通用脚本，请前往官网购买全游戏 VIP。"
            or "请购买此脚本所属游戏的 Key，或升级全游戏 VIP。"
        promptBuy.Text = script.universal and "官网购买 VIP" or "官网购买此游戏 / VIP"
        promptValidate.Text = "返回"
        authPrompt.Visible = true
        setStatus("此 Key 未包含该游戏，请选择匹配的游戏 Key 或全游戏 VIP")
    end
    local function isScriptPlayableInHere(script)
        return script.universal or Runtime.rank(script, game.GameId, game.PlaceId) == 0
    end
    local function requestScript(script)
        if not uiContext.alive or not owner.alive then return end
        if not isScriptPlayableInHere(script) then
            setStatus("非当前游戏脚本已置灰，请进入对应游戏后加载")
            return
        end
        if not token then
            promptGameId = (not script.universal) and script.gameId or nil
            promptTitle.Text = loginBusy and "正在校验 Key" or "请先校验 Key"
            promptBody.Text = loginBusy and "授权正在校验，请稍候。成功后再次点击脚本加载。" or "在左侧输入 Key 完成校验，或直接去官网微信/支付宝购买单游 Key / VIP。"
            promptBuy.Text = script.universal and "官网购买 VIP" or "官网购买 Key / VIP"
            promptValidate.Text = "已有 Key"
            authPrompt.Visible = true
            return
        end
        if notGranted(script) then promptPurchase(script) return end
        task.spawn(run, script)
    end
    local function requestFeedback(script, clicked)
        if not uiContext.alive or not owner.alive then return end
        if not script.enabled then
            setStatus("待上架脚本暂不支持评价")
            return
        end
        if not token then
            promptGameId = (not script.universal) and script.gameId or nil
            promptTitle.Text = loginBusy and "正在校验 Key" or "请先校验 Key"
            promptBody.Text = loginBusy and "授权正在校验，请稍候。成功后即可评价脚本。" or "完成 Key 校验后即可评价；还没有 Key 可直接前往官网购买。"
            promptBuy.Text = script.universal and "官网购买 VIP" or "官网购买 Key / VIP"
            promptValidate.Text = "已有 Key"
            authPrompt.Visible = true
            return
        end
        if notGranted(script) then
            promptPurchase(script)
            setStatus("此 Key 未包含该游戏，仅支持评价已授权脚本")
            return
        end
        task.spawn(submitFeedback, script, clicked)
    end
    local function updateRemaining()
        if not entitlement then return end
        local seconds, millis = nil, nil
        if entitlement.expiresAt ~= nil then
            local ok, value = pcall(function()
                local expMillis = DateTime.fromIsoDate(entitlement.expiresAt).UnixTimestampMillis
                millis = expMillis
                return (expMillis - DateTime.now().UnixTimestampMillis) / 1000
            end)
            seconds = ok and value or "invalid"
            if not ok then millis = "invalid" end
        end
        expiryValue.Text = Runtime.remaining(seconds)
        expiryDateValue.Text = Runtime.expiryDateText(entitlement.expiresAt, millis)
    end
    local fit
    connect(gameImage:GetPropertyChangedSignal("IsLoaded"), function() gamePlaceholder.Visible = not gameImage.IsLoaded end)
    currentView.refresh = function()
        status.Text = statusMessage
        local verified = token ~= nil and entitlement ~= nil
        local editable = not verified and owner.alive
        keyBox.Visible, loginButton.Visible, status.Visible = editable, editable, not verified
        loginButton.Active, keyBox.TextEditable = editable and not loginBusy, editable and not loginBusy
        loginButton.Text = loginBusy and "正在校验…" or "校验 Key"
        authBadge.Text = not owner.alive and "已结束" or (verified and "已校验" or (loginBusy and "校验中" or "未校验"))
        authBadge.TextColor3 = verified and colors.success or colors.muted
        kindLabel.Visible, expiryLabel.Visible, expiryValue.Visible = verified, verified, verified
        expiryDateLabel.Visible, expiryDateValue.Visible, grantNote.Visible = verified, verified, verified
        if verified then
            local isMember = entitlement.kind == "MEMBER"
            kindLabel.Text = isMember and "👑 全游戏会员 VIP" or "🎮 单游戏 · 30 天"
            kindLabel.TextColor3 = isMember and colors.accent or colors.text
            updateRemaining()
            grantNote.Text = isMember and "当前游戏及通用脚本\n关闭界面仍持续校验" or "仅限绑定游戏\n关闭界面仍持续校验"
        end
        local inGallery = currentMode == "gallery"
        local isCurrentActive = not inGallery and activeGroup and activeGroup.isCurrent
        tabCurrentBtn.BackgroundColor3 = isCurrentActive and colors.accent or colors.surface
        tabCurrentBtn.TextColor3 = isCurrentActive and colors.ink or colors.text
        tabCurrentStroke.Color = isCurrentActive and colors.accent or colors.border
        local allTabActive = inGallery or (activeGroup and not activeGroup.isCurrent)
        tabAllGamesBtn.BackgroundColor3 = allTabActive and colors.accent or colors.surface
        tabAllGamesBtn.TextColor3 = allTabActive and colors.ink or colors.text
        tabAllGamesStroke.Color = allTabActive and colors.accent or colors.border

        gameDetailCard.Visible = not inGallery
        libraryTitle.Visible = not inGallery
        gameNameEn.Visible = not inGallery
        gameMatchBadge.Visible = not inGallery
        gameImage.Visible = not inGallery
        gamePlaceholder.Visible = not inGallery and not gameImage.IsLoaded
        operationStatus.Visible = not inGallery
        countLabel.Visible = not inGallery
        list.Visible = not inGallery
        backToGalleryBtn.Visible = not inGallery and (activeGroup ~= nil and not activeGroup.isCurrent)
        gameNavList.Visible = inGallery
        dailyUpdateBar.Visible = #recentUpdates > 0
        local isVipMember = verified and entitlement.kind == "MEMBER"
        if purchaseBubbleShowing and (isVipMember or purchaseBubbleDismissed or not panel.Visible or authPrompt.Visible or updateModal.Visible or #recentPurchases == 0) then
            purchaseBubbleShowing = false
            purchaseBubble.Visible = false
        end

        local viewingOther = activeGroup and not activeGroup.isCurrent
        local showRetryCatalog = #catalog == 0 and catalogFailed and owner.alive
        retryCatalogButton.Visible = not inGallery and showRetryCatalog
        retryCatalogButton.Active = not inGallery and showRetryCatalog and not catalogBusy
        retryCatalogButton.Text = catalogBusy and "正在重新加载…" or "↻ 重新加载目录"
        if viewingOther then
            operationStatus.Text = "非当前游戏脚本已置灰，请进入对应游戏后加载"
        elseif showRetryCatalog then
            operationStatus.Text = "目录加载失败：" .. errorText(catalogError) .. (catalogBusy and "（正在重试…）" or "（点击下方按钮重试）")
        else
            operationStatus.Text = verified and statusMessage or "先完成 Key 校验，再选择脚本"
        end
        for _, navBtn in ipairs(navButtons) do
            local np = navParts[navBtn]
            local selected = activeGroup and np.group.key == activeGroup.key
            local isTopHot = not np.group.isCurrent and type(np.group.hotRank) == "number" and np.group.hotRank <= 3
            navBtn.BackgroundColor3 = selected and colors.surfaceElevated or colors.surface
            np.stroke.Color = np.group.isCurrent and colors.accent or (selected and colors.accent or colors.border)
            np.bar.Visible = np.group.isCurrent or selected
            np.title.TextColor3 = colors.text
            np.badge.TextColor3 = (np.group.isCurrent or isTopHot) and colors.accent or colors.muted
        end
        for _, card in ipairs(cards) do
            local parts = cardParts[card]
            local script = parts.script
            local playableHere = isScriptPlayableInHere(script)
            local canInteract = script.enabled and playableHere
            card.Active = canInteract
            card.Selectable = canInteract
            card.AutoButtonColor = false
            card.BackgroundColor3 = playableHere and colors.surface or colors.surfaceDisabled
            local isHighlighted = highlightedScriptId ~= nil and highlightedScriptId == script.id
            parts.cardStroke.Color = isHighlighted and colors.accent or colors.border
            parts.cardStroke.Thickness = isHighlighted and 2 or 1
            local needsKey = script.requiresKey == true
            parts.keyBadge.Text = Runtime.keyBadgeText(script)
            parts.keyBadge.TextColor3 = not playableHere and colors.disabledText or (needsKey and colors.accent or (script.requiresKey == false and colors.success or colors.muted))
            parts.title.TextColor3 = (script.enabled and playableHere) and colors.text or colors.disabledText
            parts.scenario.TextColor3 = playableHere and colors.muted or colors.disabledText
            parts.loadCount.Text = Runtime.loadCountText(getScriptLoadCount(script))
            parts.loadCount.TextColor3 = playableHere and colors.muted or colors.disabledText
            local hCount, uCount = getScriptFeedback(script)
            local summary = Runtime.feedbackSummary(hCount, uCount)
            local mySel = myFeedbacks[script.id]
            local voteBusy = feedbackBusy[script.id] == true
            local canVoteBtn = script.enabled and not voteBusy
            local helpfulActive = mySel == "HELPFUL"
            local unhelpfulActive = mySel == "UNHELPFUL"
            parts.voteHelpful.Active = canVoteBtn
            parts.voteHelpful.Selectable = canVoteBtn
            parts.voteHelpful.Text = "👍 " .. Runtime.compactCount(hCount)
            parts.voteHelpful.BackgroundColor3 = helpfulActive and colors.successBg or colors.surfaceElevated
            parts.voteHelpful.TextColor3 = helpfulActive and colors.success or (summary.tone == "good" and colors.success or (playableHere and colors.muted or colors.disabledText))
            parts.voteHelpfulStroke.Color = helpfulActive and colors.success or colors.border
            parts.voteUnhelpful.Active = canVoteBtn
            parts.voteUnhelpful.Selectable = canVoteBtn
            parts.voteUnhelpful.Text = "👎 " .. Runtime.compactCount(uCount)
            parts.voteUnhelpful.BackgroundColor3 = unhelpfulActive and colors.dangerBg or colors.surfaceElevated
            parts.voteUnhelpful.TextColor3 = unhelpfulActive and colors.danger or (summary.tone == "low" and colors.danger or (playableHere and colors.muted or colors.disabledText))
            parts.voteUnhelpfulStroke.Color = (unhelpfulActive or summary.tone == "low") and colors.danger or colors.border
            if not playableHere then
                parts.action.Text = "非当前游戏"
                parts.action.TextColor3 = colors.disabledText
                parts.action.BackgroundColor3 = colors.surfaceElevated
                parts.actionStroke.Color = colors.border
            else
                local latestRun = startedScripts[script.id]
                local runState = latestRun and latestRun.state
                local isLoadingThis = loading and loadingScriptId == script.id
                local isBlocked = not script.enabled or notGranted(script)
                local isRunning = not isBlocked and not isLoadingThis and verified and runState == "running"
                local isErrored = not isBlocked and not isLoadingThis and verified and runState == "error"
                parts.action.Text = not script.enabled and "待上架"
                    or (isLoadingThis and "正在加载…"
                        or (notGranted(script) and "需匹配权益"
                            or (not verified and "🔑 校验后加载"
                                or (isRunning and "运行中 · 再次加载"
                                    or (isErrored and "启动异常 · 重试" or "▶ 点击加载")))))
                parts.action.TextColor3 = isBlocked and colors.muted or (isRunning and colors.success or colors.accent)
                parts.action.BackgroundColor3 = colors.surfaceElevated
                parts.actionStroke.Color = isBlocked and colors.border or (isRunning and colors.success or colors.accent)
            end
        end
    end
    local inputService = game:GetService("UserInputService")
    local dragInput, dragStart, dragOrigin, dragOffset, currentLayout = nil, nil, nil, Vector2.new(0, 0), nil
    local toggleDragInput, toggleDragStart, toggleDragOrigin = nil, nil, nil
    local toggleOffset, toggleDragged, toggleLastDragEndAt = Vector2.new(0, 0), false, nil
    local function moveWindow(offset)
        local screen = gui.AbsoluteSize
        if not currentLayout or screen.X <= 0 or screen.Y <= 0 then return end
        local limitX = math.max(0, (screen.X - currentLayout.width * currentLayout.scale) / 2 - 8)
        local limitY = math.max(0, (screen.Y - 40 - currentLayout.height * currentLayout.scale) / 2 - 8)
        dragOffset = Vector2.new(math.clamp(offset.X, -limitX, limitX), math.clamp(offset.Y, -limitY, limitY))
        viewport.Position = UDim2.new(0.5, dragOffset.X, 0.5, dragOffset.Y - 20)
    end
    local function moveToggle(offset)
        local screen = gui.AbsoluteSize
        if screen.X <= 0 or screen.Y <= 0 then return end
        local tw, th = toggle.Size.X.Offset, toggle.Size.Y.Offset
        local baseX, baseY = screen.X - 132, 12
        local maxX = math.max(8, screen.X - tw - 8)
        local maxY = math.max(8, screen.Y - th - 8)
        local clampedX = math.clamp(baseX + offset.X, 8, maxX)
        local clampedY = math.clamp(baseY + offset.Y, 8, maxY)
        toggleOffset = Vector2.new(clampedX - baseX, clampedY - baseY)
        toggle.Position = UDim2.new(1, -132 + toggleOffset.X, 0, 12 + toggleOffset.Y)
    end
    connect(dragHandle.InputBegan, function(input)
        if dragInput or (input.UserInputType ~= Enum.UserInputType.MouseButton1 and input.UserInputType ~= Enum.UserInputType.Touch) then return end
        dragInput, dragStart, dragOrigin = input, Vector2.new(input.Position.X, input.Position.Y), dragOffset
    end)
    connect(toggle.InputBegan, function(input)
        if not toggle.Visible or toggleDragInput or (input.UserInputType ~= Enum.UserInputType.MouseButton1 and input.UserInputType ~= Enum.UserInputType.Touch) then return end
        toggleDragInput = input
        toggleDragStart = Vector2.new(input.Position.X, input.Position.Y)
        toggleDragOrigin = toggleOffset
        toggleDragged = false
    end)
    connect(inputService.InputChanged, function(input)
        if dragInput then
            if not panel.Visible then
                dragInput = nil
            else
                local mouse = dragInput.UserInputType == Enum.UserInputType.MouseButton1 and input.UserInputType == Enum.UserInputType.MouseMovement
                if mouse or input == dragInput then
                    moveWindow(dragOrigin + Vector2.new(input.Position.X, input.Position.Y) - dragStart)
                end
            end
        end
        if toggleDragInput then
            if not toggle.Visible then
                toggleDragInput, toggleDragged = nil, false
            else
                local mouse = toggleDragInput.UserInputType == Enum.UserInputType.MouseButton1 and input.UserInputType == Enum.UserInputType.MouseMovement
                if mouse or input == toggleDragInput then
                    local delta = Vector2.new(input.Position.X, input.Position.Y) - toggleDragStart
                    if not toggleDragged and delta.Magnitude > 8 then
                        toggleDragged = true
                    end
                    if toggleDragged then
                        moveToggle(toggleDragOrigin + delta)
                    end
                end
            end
        end
    end)
    connect(inputService.InputEnded, function(input)
        if input == dragInput or (dragInput and dragInput.UserInputType == Enum.UserInputType.MouseButton1 and input.UserInputType == Enum.UserInputType.MouseButton1) then
            dragInput = nil
        end
        if input == toggleDragInput or (toggleDragInput and toggleDragInput.UserInputType == Enum.UserInputType.MouseButton1 and input.UserInputType == Enum.UserInputType.MouseButton1) then
            if toggleDragged then
                toggleLastDragEndAt = os.clock()
            end
            toggleDragInput, toggleDragged = nil, false
        end
    end)
    connect(inputService.WindowFocusReleased, function()
        dragInput = nil
        toggleDragInput, toggleDragged = nil, false
        inputEpoch += 1
    end)
    local function syncGalleryCanvas()
        local layout = currentLayout
        if not layout then return end
        local contentH = layout.galleryContentHeight
        local okAbs, abs = pcall(function() return gameGalleryGrid.AbsoluteContentSize end)
        if okAbs and abs and abs.Y > 0 then
            local scaledH = math.ceil(abs.Y / math.max(0.1, layout.scale)) + 24
            if scaledH > contentH then contentH = scaledH end
        end
        place(gameCardsContainer, 0, 0, layout.mainWidth - 4, contentH)
        gameNavList.CanvasSize = UDim2.fromOffset(0, contentH)
    end
    connect(gameGalleryGrid:GetPropertyChangedSignal("AbsoluteContentSize"), syncGalleryCanvas)
    fit = function()
        local size = viewport.AbsoluteSize
        if size and size.X >= 100 and size.Y >= 100 then
            lastViewportW, lastViewportH = size.X, size.Y
        elseif gui.AbsoluteSize and gui.AbsoluteSize.X >= 100 and gui.AbsoluteSize.Y >= 100 then
            lastViewportW = math.min(1040, gui.AbsoluteSize.X * 0.94)
            lastViewportH = math.min(720, gui.AbsoluteSize.Y * 0.9 - 40)
        end
        local showUniversal = not activeGroup or activeGroup.isCurrent
        local hasDailyUpdates = #recentUpdates > 0
        local layout = Runtime.layout(lastViewportW, lastViewportH, currentSection.size, universalSection.size, #navButtons, showUniversal, hasDailyUpdates)
        currentLayout = layout
        panel.Size = UDim2.fromOffset(layout.width, layout.height)
        uiScale.Scale = layout.scale
        local w, pad = layout.width, layout.pad
        place(dragHandle, pad, 10, w - pad * 2 - 152, 52)
        place(brand, pad, 16, 38, 38)
        place(heading, pad + 50, 14, math.max(72, w - pad * 2 - 202), 24)
        place(subtitle, pad + 50, 40, math.max(72, w - pad * 2 - 202), 18)
        place(closeButton, w - pad - 88, 16, 88, 44)
        place(collapseButton, w - pad - 140, 16, 44, 44)

        -- 左侧授权卡片（干净充裕的独立侧栏）
        local sidebarWidth = layout.left - pad - 12
        local inner = sidebarWidth - 24
        local authTop = layout.mainTop
        local authHeight = layout.compact and 206 or 232
        place(authorization, pad, authTop, sidebarWidth, authHeight)
        place(authTitle, 12, 12, inner - 54, 20)
        place(authBadge, 12 + inner - 54, 12, 54, 20)
        place(status, 12, layout.compact and 36 or 44, inner, layout.compact and 44 or 48)
        place(keyBox, 12, layout.compact and 88 or 104, inner, 44)
        place(loginButton, 12, layout.compact and 140 or 160, inner, 44)
        place(kindLabel, 12, layout.compact and 38 or 44, inner, 22)
        place(expiryLabel, 12, layout.compact and 66 or 74, inner, 16)
        place(expiryValue, 12, layout.compact and 84 or 92, inner, 20)
        place(expiryDateLabel, 12, layout.compact and 108 or 118, inner, 16)
        place(expiryDateValue, 12, layout.compact and 126 or 136, inner, 20)
        place(grantNote, 12, layout.compact and 154 or 168, inner, 40)
        place(buyButton, pad, authTop + authHeight + 12, sidebarWidth, 44)

        -- 右侧主舞台顶部：当前游戏 Tab | 全部支持游戏 Tab | 全局搜索框
        local tab1W = layout.compact and 92 or 104
        local tab2W = layout.compact and 146 or 164
        place(tabCurrentBtn, layout.left, layout.mainTop, tab1W, layout.navBarHeight)
        place(tabAllGamesBtn, layout.left + tab1W + 8, layout.mainTop, tab2W, layout.navBarHeight)
        local searchLeft = layout.left + tab1W + tab2W + 16
        local searchW = math.max(120, layout.left + layout.mainWidth - searchLeft)
        place(gameSearchBox, searchLeft, layout.mainTop, searchW, layout.navBarHeight)

        -- 右侧顶部：每日更新紧凑滚动轮播条
        dailyUpdateBar.Visible = hasDailyUpdates
        if hasDailyUpdates then
            local barW, barH = layout.mainWidth, layout.tickerHeight
            place(dailyUpdateBar, layout.left, layout.tickerTop, barW, barH)
            local c = layout.compact
            local badgeW = c and 76 or 108
            local allBtnW = c and 44 or 52
            local counterW = c and 26 or 30
            local badgeH = c and 20 or 22
            local badgeY = math.floor((barH - badgeH) / 2)
            dailyUpdateBadge.TextSize = c and 10 or 11
            dailyUpdateBadge.Text = todayUpdateCount > 0
                and (c and ("🔥 今日+" .. tostring(todayUpdateCount)) or ("🔥 每日更新 +" .. tostring(todayUpdateCount)))
                or (c and "🔥 近期更新" or "🔥 每日更新")
            place(dailyUpdateBadge, 6, badgeY, badgeW, badgeH)
            place(dailyUpdateAllBtn, barW - allBtnW - 6, badgeY, allBtnW, badgeH)
            place(dailyUpdateCounter, barW - allBtnW - counterW - 10, 0, counterW, barH)
            local vpX = 6 + badgeW + 8
            local vpW = math.max(80, barW - allBtnW - counterW - 14 - vpX)
            place(dailyUpdateViewport, vpX, 0, vpW, barH)
            local tagW = 32
            local tagH = c and 17 or 18
            local tagY = math.floor((barH - tagH) / 2)
            local timeW = c and 56 or 66
            local sumW = math.max(40, vpW - tagW - timeW - 10)
            for _, slot in ipairs({ tickerSlotA, tickerSlotB }) do
                slot.summary.TextSize = c and 11 or 12
                slot.timeLabel.TextSize = c and 10 or 11
                place(slot.tag, 0, tagY, tagW, tagH)
                place(slot.summary, tagW + 6, 0, sumW, barH)
                place(slot.timeLabel, vpW - timeW, 0, timeW, barH)
            end
        end

        -- 右侧视图 1：游戏详情横幅卡片
        local dTop = layout.detailTop
        local dCompact = layout.compact
        place(gameDetailCard, layout.left, dTop, layout.mainWidth, layout.detailHeight)
        place(gamePlaceholder, layout.left + 12, dTop + (dCompact and 8 or 10), 44, 44)
        place(gameImage, layout.left + 12, dTop + (dCompact and 8 or 10), 44, 44)
        local rightActionsW = (activeGroup and not activeGroup.isCurrent) and 230 or 154
        place(libraryTitle, layout.left + 66, dTop + (dCompact and 5 or 6), math.max(80, layout.mainWidth - 66 - rightActionsW), dCompact and 19 or 20)
        if activeGroup and not activeGroup.isCurrent then
            place(backToGalleryBtn, layout.left + layout.mainWidth - 224, dTop + 7, 72, 22)
        end
        place(gameMatchBadge, layout.left + layout.mainWidth - 146, dTop + 7, 64, 20)
        place(countLabel, layout.left + layout.mainWidth - 78, dTop + 8, 66, 20)
        place(gameNameEn, layout.left + 66, dTop + (dCompact and 24 or 26), layout.mainWidth - 78, 16)
        place(operationStatus, layout.left + 66, dTop + (dCompact and 40 or 42), layout.mainWidth - 78, 16)

        -- 右侧视图 1：脚本三列网格区
        place(list, layout.left, layout.gridTop, layout.mainWidth, layout.gridHeight)
        universalSection.root.Visible = layout.showUniversalSection
        for index, sec in ipairs({currentSection, universalSection}) do
            local height = index == 1 and layout.currentHeight or layout.universalHeight
            local showHeader = index == 1 and layout.showCurrentHeader or true
            local contentTop = showHeader and 24 or 0
            place(sec.root, 0, index == 1 and 0 or layout.currentHeight + 12, layout.mainWidth - 4, height)
            place(sec.title, 0, 0, layout.mainWidth - 100, 18)
            place(sec.count, layout.mainWidth - 96, 0, 88, 18)
            sec.title.Visible = showHeader
            sec.count.Visible = showHeader
            place(sec.content, 0, contentTop, layout.mainWidth - 4, math.max(0, height - contentTop))
            place(sec.empty, 0, contentTop, layout.mainWidth - 8, 44)
            sec.grid.CellSize = UDim2.fromOffset(layout.cellWidth, layout.cardHeight)
            sec.grid.FillDirectionMaxCells = layout.columns
            sec.count.Text = tostring(sec.size) .. " 个"
            sec.empty.Visible = sec.size == 0
        end
        for _, card in ipairs(cards) do
            local parts = cardParts[card]
            local c = layout.compact
            local innerW = layout.cellWidth - 24
            parts.title.TextSize = c and 14 or 15
            parts.title.Position = UDim2.fromOffset(12, c and 28 or 32)
            parts.title.Size = UDim2.new(1, -24, 0, c and 28 or 32)
            parts.scenario.TextSize = c and 11 or 12
            parts.scenario.Position = UDim2.fromOffset(12, c and 58 or 66)
            parts.scenario.Size = UDim2.new(1, -24, 0, c and 16 or 18)
            -- 执行次数独占一行，窄卡三列模式下也可完整展示不截断
            local countY = c and 77 or 88
            local countH = c and 16 or 18
            parts.loadCount.TextSize = c and 11 or 12
            parts.loadCount.Position = UDim2.fromOffset(12, countY)
            parts.loadCount.Size = UDim2.fromOffset(innerW, countH)
            -- 好评/差评按钮独占第二行，等宽平分便于触控
            local voteGap = c and 6 or 8
            local voteBtnW = math.max(36, math.floor((innerW - voteGap) / 2))
            local voteY = c and 97 or 110
            local voteH = c and 20 or 22
            parts.voteHelpful.TextSize = c and 10 or 11
            parts.voteHelpful.Position = UDim2.fromOffset(12, voteY)
            parts.voteHelpful.Size = UDim2.fromOffset(voteBtnW, voteH)
            parts.voteUnhelpful.TextSize = c and 10 or 11
            parts.voteUnhelpful.Position = UDim2.fromOffset(12 + innerW - voteBtnW, voteY)
            parts.voteUnhelpful.Size = UDim2.fromOffset(voteBtnW, voteH)
            -- 评价行与加载主按钮之间保持 12px 呼吸间距及轻分割线
            local btnH = c and 28 or 32
            local btnY = layout.cardHeight - btnH - (c and 9 or 10)
            local dividerY = math.floor((voteY + voteH + btnY) / 2)
            parts.divider.Position = UDim2.fromOffset(12, dividerY)
            parts.divider.Size = UDim2.fromOffset(innerW, 1)
            parts.action.Position = UDim2.fromOffset(12, btnY)
            parts.action.Size = UDim2.new(1, -24, 0, btnH)
        end
        place(retryCatalogButton, 0, layout.gridContentHeight + 8, 168, 44)
        list.CanvasSize = UDim2.fromOffset(0, layout.gridContentHeight + (retryCatalogButton.Visible and 64 or 16))
        list.ScrollingEnabled = true

        -- 每日更新完整弹窗自适应尺寸
        local modalW = layout.compact and 440 or 540
        local modalH = layout.compact and 340 or 440
        updatePanel.Size = UDim2.fromOffset(modalW, modalH)
        place(updateModalTitle, 18, 14, modalW - 96, 22)
        place(updateModalSub, 18, 38, modalW - 96, 16)
        place(updateModalClose, modalW - 72, 14, 56, 30)
        place(updateListScroll, 14, 62, modalW - 28, modalH - 76)
        local rowW = modalW - 36
        for i, rowInfo in ipairs(updateRows) do
            place(rowInfo.btn, 0, (i - 1) * 50, rowW, 44)
            place(rowInfo.tag, 10, 13, 34, 18)
            place(rowInfo.title, 52, 6, math.max(80, rowW - 160), 17)
            place(rowInfo.game, 52, 24, math.max(80, rowW - 160), 14)
            place(rowInfo.time, rowW - 102, 7, 92, 15)
            place(rowInfo.go, rowW - 102, 24, 92, 14)
        end
        updateListScroll.CanvasSize = UDim2.fromOffset(0, math.max(0, #updateRows * 50 + 4))

        -- 右侧视图 2：全部支持游戏 3 列大画廊（海报墙）
        place(gameNavList, layout.left, layout.galleryTop, layout.mainWidth, layout.galleryHeight)
        gameGalleryGrid.CellSize = UDim2.fromOffset(layout.cellWidth, layout.gameCardHeight)
        gameGalleryGrid.FillDirectionMaxCells = layout.columns
        place(gameNavEmpty, 12, 16, layout.mainWidth - 24, 32)
        gameNavEmpty.Visible = #navButtons == 0
        local iconSize = layout.compact and 54 or 62
        local titleH = layout.compact and 30 or 32
        local enTop = 26 + titleH + 2
        local enterW = layout.compact and 42 or 68
        local subW = math.max(40, layout.cellWidth - 24 - enterW)
        for _, navBtn in ipairs(navButtons) do
            local np = navParts[navBtn]
            place(np.bar, 0, 12, 3, layout.gameCardHeight - 24)
            place(np.iconPlaceholder, 12, 12, iconSize, iconSize)
            place(np.icon, 12, 12, iconSize, iconSize)
            local textLeft = 12 + iconSize + 10
            local textW = math.max(50, layout.cellWidth - textLeft - 10)
            place(np.badge, textLeft, 10, textW, 14)
            place(np.title, textLeft, 26, textW, titleH)
            place(np.nameEn, textLeft, enTop, textW, 14)
            local heat = np.group.totalLoadCount or 0
            if layout.compact then
                np.sub.Text = heat > 0 and (tostring(np.scriptTotal) .. " 脚本 · 🔥" .. Runtime.compactCount(heat)) or (tostring(np.scriptTotal) .. " 个脚本")
                np.enterLabel.Text = np.group.isCurrent and "进入 →" or "查看 →"
            else
                np.sub.Text = heat > 0 and (tostring(np.scriptTotal) .. " 个脚本 · 🔥 " .. Runtime.compactCount(heat) .. " 次") or (tostring(np.scriptTotal) .. " 个支持脚本")
                np.enterLabel.Text = np.group.isCurrent and "进入脚本 →" or "查看详情 →"
            end
            place(np.sub, 12, layout.gameCardHeight - 26, subW, 18)
            place(np.enterLabel, 12 + subW, layout.gameCardHeight - 26, enterW, 18)
        end
        syncGalleryCanvas()
        gameNavList.ScrollingEnabled = true

        place(footerNote, layout.left, layout.footerY + 6, layout.mainWidth - 124, 36)
        place(stopButton, layout.compact and pad or w - pad - 112, layout.footerY, layout.compact and sidebarWidth or 112, 44)
        footerNote.Visible = not layout.compact
        local pbW = layout.compact and 258 or 296
        local pbH = layout.compact and 44 or 48
        local pbX = w - pad - pbW
        local pbY = layout.compact and (layout.height - pbH - 10) or (layout.footerY - pbH - 8)
        purchaseBubbleTargetPos = UDim2.fromOffset(pbX, pbY)
        purchaseBubbleHiddenPos = UDim2.fromOffset(pbX, pbY + 14)
        purchaseBubble.Size = UDim2.fromOffset(pbW, pbH)
        purchaseBubble.Position = purchaseBubbleShowing and purchaseBubbleTargetPos or purchaseBubbleHiddenPos
        place(purchaseBubbleBody, 0, 0, pbW - 26, pbH)
        place(purchaseBubbleIcon, 8, math.floor((pbH - 28) / 2), 28, 28)
        place(purchaseBubbleTitle, 42, layout.compact and 6 or 7, pbW - 72, 16)
        place(purchaseBubbleSub, 42, layout.compact and 23 or 25, pbW - 72, 15)
        place(purchaseBubbleClose, pbW - 24, math.floor((pbH - 22) / 2), 20, 22)
        moveWindow(dragOffset)
        moveToggle(toggleOffset)
    end
    connect(viewport:GetPropertyChangedSignal("AbsoluteSize"), fit)
    bindClick(collapseButton, function()
        dragInput = nil
        toggleDragInput, toggleDragged = nil, false
        purchaseBubbleShowing = false
        purchaseBubble.Visible = false
        panel.Visible = false
        toggle.Visible = true
        moveToggle(toggleOffset)
    end)
    bindClick(toggle, function()
        if toggleDragged or (toggleLastDragEndAt ~= nil and os.clock() - toggleLastDragEndAt < 0.25) then return end
        toggleDragInput, toggleDragged = nil, false
        panel.Visible = true
        toggle.Visible = false
    end)

    local renderGroup, renderNav, refreshRecentUpdates
    local function createCard(script, sec, playableHere)
        sec.size += 1
        local category = script.universal and "通用脚本" or (playableHere and "当前游戏" or "其他游戏")
        local available = script.enabled and playableHere
        local card = rounded(object("TextButton", {
            Name = "ScriptCard_" .. script.id, LayoutOrder = sec.size, Size = UDim2.fromOffset(260, 188),
            Text = script.nameZh, TextTransparency = 1, Active = available, Selectable = available, AutoButtonColor = false,
            BackgroundColor3 = playableHere and colors.surface or colors.surfaceDisabled, BorderSizePixel = 0,
        }, sec.content), 12)
        card.ClipsDescendants = true
        local cardStroke = outline(card)
        if not script.universal then
            object("Frame", {
                Name = "CurrentRail", Position = UDim2.fromOffset(0, 12), Size = UDim2.fromOffset(3, 20),
                BackgroundColor3 = playableHere and colors.accent or colors.border, BorderSizePixel = 0,
            }, card)
        end
        local categoryLabel = text(card, "Category", category, 11, playableHere and (not script.universal and colors.accent or colors.muted) or colors.disabledText)
        categoryLabel.Position, categoryLabel.Size = UDim2.fromOffset(14, 10), UDim2.new(1, -86, 0, 16)
        local needsKey = script.requiresKey == true
        local keyBadge = rounded(text(card, "KeyBadge", Runtime.keyBadgeText(script), 10, not playableHere and colors.disabledText or (needsKey and colors.accent or (script.requiresKey == false and colors.success or colors.muted))), 5)
        keyBadge.Font = Enum.Font.GothamMedium
        keyBadge.BackgroundTransparency = 0
        keyBadge.BackgroundColor3 = colors.surfaceElevated
        keyBadge.TextXAlignment = Enum.TextXAlignment.Center
        keyBadge.TextYAlignment = Enum.TextYAlignment.Center
        keyBadge.TextWrapped = false
        keyBadge.Position, keyBadge.Size = UDim2.new(1, -70, 0, 8), UDim2.fromOffset(58, 18)
        local title = text(card, "ScriptName", script.nameZh, 15, available and colors.text or colors.disabledText)
        title.Font = Enum.Font.GothamMedium
        local scenario = text(card, "Scenario", Runtime.scenario(script), 12, playableHere and colors.muted or colors.disabledText)
        local loadCount = text(card, "LoadCount", Runtime.loadCountText(getScriptLoadCount(script)), 11, playableHere and colors.muted or colors.disabledText)
        loadCount.TextYAlignment = Enum.TextYAlignment.Center
        loadCount.TextWrapped = false
        local hCount, uCount = getScriptFeedback(script)
        local function createVoteBtn(name, labelText)
            local vBtn = rounded(object("TextButton", {
                Name = name, BackgroundTransparency = 0, BackgroundColor3 = colors.surfaceElevated,
                TextColor3 = playableHere and colors.muted or colors.disabledText,
                Font = Enum.Font.GothamMedium, TextSize = 10, TextScaled = false, Text = labelText,
                TextXAlignment = Enum.TextXAlignment.Center, TextYAlignment = Enum.TextYAlignment.Center,
                TextWrapped = false, TextTruncate = Enum.TextTruncate.AtEnd,
                Active = script.enabled, Selectable = script.enabled, AutoButtonColor = false,
                BorderSizePixel = 0, ZIndex = 4,
            }, card), 5)
            local vStroke = outline(vBtn, colors.border)
            return vBtn, vStroke
        end
        local voteHelpful, voteHelpfulStroke = createVoteBtn("VoteHelpful", "👍 " .. Runtime.compactCount(hCount))
        local voteUnhelpful, voteUnhelpfulStroke = createVoteBtn("VoteUnhelpful", "👎 " .. Runtime.compactCount(uCount))
        bindClick(voteHelpful, function()
            requestFeedback(script, "HELPFUL")
        end, { isChildAction = true })
        bindClick(voteUnhelpful, function()
            requestFeedback(script, "UNHELPFUL")
        end, { isChildAction = true })
        local divider = object("Frame", {
            Name = "CardDivider", BackgroundColor3 = colors.border, BackgroundTransparency = 0.55,
            BorderSizePixel = 0, Active = false, Selectable = false,
        }, card)
        local action = rounded(text(card, "CardAction", available and "▶ 点击加载" or (not playableHere and "非当前游戏" or "待上架"), 12, available and colors.accent or colors.disabledText), 7)
        action.Font = Enum.Font.GothamBold
        action.BackgroundTransparency = 0
        action.BackgroundColor3 = colors.surfaceElevated
        action.TextYAlignment = Enum.TextYAlignment.Center
        action.TextXAlignment = Enum.TextXAlignment.Center
        action.TextWrapped = false
        local actionStroke = outline(action, available and colors.accent or colors.border)
        bindClick(card, function()
            requestScript(script)
        end, { ignoreChildClick = true, exclude = { voteHelpful, voteUnhelpful } })
        cardParts[card] = {
            title = title, scenario = scenario, loadCount = loadCount, divider = divider, cardStroke = cardStroke,
            voteHelpful = voteHelpful, voteHelpfulStroke = voteHelpfulStroke,
            voteUnhelpful = voteUnhelpful, voteUnhelpfulStroke = voteUnhelpfulStroke,
            action = action, actionStroke = actionStroke, keyBadge = keyBadge, script = script,
        }
        table.insert(cards, card)
    end

    renderGroup = function(group, stayInMode)
        activeGroup = group
        selectedGroupKey = group.key
        if not stayInMode then
            currentMode = "detail"
        end
        for _, card in ipairs(cards) do card:Destroy() end
        table.clear(cards)
        table.clear(cardParts)
        currentSection.size, universalSection.size = 0, 0
        local queryText = type(gameSearchBox.Text) == "string" and gameSearchBox.Text:match("^%s*(.-)%s*$") or ""
        local groupSelfMatches = queryText ~= "" and (
            string.find(string.lower(group.nameZh or ""), string.lower(queryText), 1, true) ~= nil
            or string.find(string.lower(group.nameEn or ""), string.lower(queryText), 1, true) ~= nil
            or string.find(string.lower(tostring(group.gameId or "")), string.lower(queryText), 1, true) ~= nil
        )
        if group.isCurrent then
            currentSection.title.Text = "当前游戏脚本"
            currentSection.empty.Text = (#catalog == 0 and catalogFailed)
                and ("目录加载失败：" .. errorText(catalogError) .. "，请稍候或点击下方按钮重试")
                or (queryText ~= "" and "没有匹配的当前游戏脚本" or "当前游戏暂无适配脚本")
            universalSection.empty.Text = queryText ~= "" and "没有匹配的通用脚本" or "暂无通用脚本"
            local curList = queryText ~= "" and Runtime.search(group.scripts, queryText, game.GameId, game.PlaceId) or group.scripts
            local displayCur = (queryText == "" or #curList > 0 or not groupSelfMatches) and curList or group.scripts
            for _, script in ipairs(displayCur) do
                createCard(script, currentSection, true)
            end
            local uniRaw = group.universalScripts or {}
            local uniList = queryText ~= "" and Runtime.search(uniRaw, queryText, game.GameId, game.PlaceId) or uniRaw
            for _, script in ipairs(uniList) do
                createCard(script, universalSection, true)
            end
            countLabel.Text = tostring(#cards) .. " 个脚本"
            gameMatchBadge.Text = "当前游戏"
            gameMatchBadge.TextColor3 = colors.accent
        else
            currentSection.title.Text = "支持脚本（非当前游戏 · 仅预览）"
            currentSection.empty.Text = queryText ~= "" and "没有匹配的脚本" or "该游戏暂无脚本"
            local matched = queryText ~= "" and Runtime.search(group.scripts, queryText, game.GameId, game.PlaceId) or group.scripts
            local displayList = (queryText == "" or #matched > 0 or not groupSelfMatches) and matched or group.scripts
            for _, script in ipairs(displayList) do
                createCard(script, currentSection, false)
            end
            countLabel.Text = tostring(#cards) .. " 个脚本"
            gameMatchBadge.Text = "非当前游戏"
            gameMatchBadge.TextColor3 = colors.muted
        end
        libraryTitle.Text = group.nameZh
        gameNameEn.Text = group.nameEn
        local iconUniverse = group.universeId or (group.isCurrent and game.GameId or 0)
        gameImage.Image = (type(iconUniverse) == "number" and iconUniverse > 0) and ("rbxthumb://type=GameIcon&id=" .. tostring(iconUniverse) .. "&w=150&h=150") or ""
        gamePlaceholder.Visible = not gameImage.IsLoaded
        currentView.refresh()
        fit()
    end

    renderNav = function()
        for _, btn in ipairs(navButtons) do btn:Destroy() end
        table.clear(navButtons)
        table.clear(navParts)
        local currentEntry, totalGames
        groups, currentEntry, totalGames = Runtime.gameGroups(catalog, game.GameId, game.PlaceId, gameSearchBox.Text)
        local totalCount = totalGames or #groups
        navCountLabel.Text = tostring(totalCount) .. " 款"
        tabAllGamesBtn.Text = "全部游戏 (" .. tostring(totalCount) .. ")"
        local targetGroup = nil
        for idx, grp in ipairs(groups) do
            if grp.key == selectedGroupKey then targetGroup = grp end
            local navName = grp.isCurrent and "GameNav_current" or ("GameNav_" .. tostring(grp.gameId))
            local btn = rounded(object("TextButton", {
                Name = navName, LayoutOrder = idx, Size = UDim2.fromOffset(220, 112),
                Text = grp.nameZh, TextTransparency = 1, ClipsDescendants = true,
                BackgroundColor3 = colors.surface, BorderSizePixel = 0, Active = true, Selectable = true, AutoButtonColor = false,
            }, gameCardsContainer), 12)
            local stroke = outline(btn)
            local bar = rounded(object("Frame", {
                Name = "ActiveBar", BackgroundColor3 = colors.accent, BorderSizePixel = 0, Visible = grp.isCurrent, Active = false, Selectable = false,
            }, btn), 2)
            local iconPh = rounded(text(btn, "NavIconPlaceholder", "游戏", 12, colors.muted), 9)
            iconPh.BackgroundTransparency, iconPh.BackgroundColor3 = 0, colors.surfaceElevated
            iconPh.TextXAlignment, iconPh.TextYAlignment = Enum.TextXAlignment.Center, Enum.TextYAlignment.Center
            local navUId = grp.universeId or (grp.isCurrent and game.GameId or 0)
            local navIconUri = (type(navUId) == "number" and navUId > 0) and ("rbxthumb://type=GameIcon&id=" .. tostring(navUId) .. "&w=150&h=150") or ""
            local navIcon = rounded(object("ImageLabel", {
                Name = "NavIcon", BackgroundTransparency = 1, BorderSizePixel = 0,
                ScaleType = Enum.ScaleType.Fit, Image = navIconUri, ZIndex = 3,
            }, btn), 9)
            navIcon:GetPropertyChangedSignal("IsLoaded"):Connect(function()
                iconPh.Visible = not navIcon.IsLoaded
            end)
            iconPh.Visible = not navIcon.IsLoaded
            local isTopHot = not grp.isCurrent and type(grp.hotRank) == "number" and grp.hotRank <= 3
            local badgeText = grp.isCurrent and "● 当前游戏" or (isTopHot and ("🔥 热门 #" .. tostring(grp.hotRank)) or "支持游戏")
            local bLabel = text(btn, "NavBadge", badgeText, 11, (grp.isCurrent or isTopHot) and colors.accent or colors.muted)
            bLabel.Font = Enum.Font.GothamMedium
            bLabel.TextWrapped = false
            local tLabel = text(btn, "NavTitle", grp.nameZh, 13, colors.text)
            tLabel.Font = Enum.Font.GothamBold
            tLabel.TextWrapped = true
            local enLabel = text(btn, "NavNameEn", grp.nameEn or "", 11, colors.muted)
            enLabel.TextWrapped = false
            local scriptTotal = #grp.scripts + (grp.universalScripts and #grp.universalScripts or 0)
            local heat = grp.totalLoadCount or 0
            local subText = heat > 0 and (tostring(scriptTotal) .. " 个脚本 · 🔥 " .. Runtime.compactCount(heat) .. " 次") or (tostring(scriptTotal) .. " 个支持脚本")
            local sLabel = text(btn, "NavSub", subText, 11, colors.muted)
            sLabel.TextWrapped = false
            local enterLabel = text(btn, "NavEnter", grp.isCurrent and "进入脚本 →" or "查看详情 →", 11, grp.isCurrent and colors.accent or colors.muted)
            enterLabel.TextXAlignment = Enum.TextXAlignment.Right
            enterLabel.TextWrapped = false
            bindClick(btn, function()
                renderGroup(grp, false)
            end)
            navParts[btn] = {
                group = grp, scriptTotal = scriptTotal, stroke = stroke, bar = bar, icon = navIcon, iconPlaceholder = iconPh,
                title = tLabel, nameEn = enLabel, sub = sLabel, badge = bLabel, enterLabel = enterLabel,
            }
            table.insert(navButtons, btn)
        end
        if not targetGroup then
            for _, grp in ipairs({currentEntry}) do
                if grp.key == selectedGroupKey then targetGroup = grp end
            end
            if not targetGroup and activeGroup and not activeGroup.isCurrent then
                local allGroups = Runtime.gameGroups(catalog, game.GameId, game.PlaceId, "")
                for _, grp in ipairs(allGroups) do
                    if grp.key == selectedGroupKey then targetGroup = grp end
                end
            end
            targetGroup = targetGroup or currentEntry
        end
        if refreshRecentUpdates then refreshRecentUpdates() end
        renderGroup(targetGroup, true)
    end

    local jumpToUpdateItem
    local function fillTickerSlot(slot, item)
        if not item then
            slot.tag.Text = ""
            slot.summary.Text = ""
            slot.timeLabel.Text = ""
            return
        end
        local isNew = item.kind == "new"
        slot.tag.Text = item.kindLabel
        slot.tag.BackgroundColor3 = isNew and colors.successBg or colors.accentBg
        slot.tag.TextColor3 = isNew and colors.success or colors.accent
        slot.summary.Text = item.gameName .. " · " .. item.scriptName
        slot.timeLabel.Text = item.timeText
    end
    local function slideTicker(item, targetPos, duration)
        local ok = pcall(function()
            local ts = game:GetService("TweenService")
            if ts and TweenInfo and TweenInfo.new then
                local tw = ts:Create(item, TweenInfo.new(duration, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), { Position = targetPos })
                tw:Play()
                return
            end
            error("no tween")
        end)
        if not ok then item.Position = targetPos end
    end
    local function advanceTicker()
        if not uiContext.alive or #recentUpdates <= 1 or tickerTransitioning then return end
        tickerTransitioning = true
        local nextIndex = (tickerIndex % #recentUpdates) + 1
        local barH = (currentLayout and currentLayout.tickerHeight > 0) and currentLayout.tickerHeight or 30
        local outgoing = tickerActiveSlot
        local incoming = (tickerActiveSlot == tickerSlotA) and tickerSlotB or tickerSlotA
        fillTickerSlot(incoming, recentUpdates[nextIndex])
        incoming.root.Position = UDim2.fromOffset(0, barH)
        incoming.root.Visible = true
        outgoing.root.Position = UDim2.fromOffset(0, 0)
        outgoing.root.Visible = true
        tickerIndex = nextIndex
        dailyUpdateCounter.Text = tostring(tickerIndex) .. "/" .. tostring(#recentUpdates)
        slideTicker(outgoing.root, UDim2.fromOffset(0, -barH), 0.32)
        slideTicker(incoming.root, UDim2.fromOffset(0, 0), 0.32)
        tickerActiveSlot = incoming
        task.spawn(function()
            task.wait(0.35)
            if uiContext.alive and tickerActiveSlot == incoming then
                outgoing.root.Visible = false
                outgoing.root.Position = UDim2.fromOffset(0, barH)
            end
            tickerTransitioning = false
        end)
    end
    jumpToUpdateItem = function(item)
        if not uiContext.alive or not item or type(item.script) ~= "table" then return end
        updateModal.Visible = false
        local targetScript = item.script
        if type(gameSearchBox.Text) == "string" and gameSearchBox.Text ~= "" then
            suppressSearchRender = true
            gameSearchBox.Text = ""
            suppressSearchRender = false
        end
        local allGroups, currentEntry = Runtime.gameGroups(catalog, game.GameId, game.PlaceId, "")
        local targetGroup = currentEntry
        if not targetScript.universal and Runtime.rank(targetScript, game.GameId, game.PlaceId) > 1 then
            for _, grp in ipairs(allGroups) do
                if not grp.isCurrent and grp.gameId == targetScript.gameId then
                    targetGroup = grp
                    break
                end
            end
        end
        highlightedScriptId = targetScript.id
        highlightToken += 1
        local currentHighlight = highlightToken
        renderGroup(targetGroup, false)
        -- 滚动到对应脚本所在位置，避免在通用分区或后排看不到高亮卡片
        local targetCard = nil
        for _, card in ipairs(cards) do
            if cardParts[card] and cardParts[card].script.id == targetScript.id then
                targetCard = card
                break
            end
        end
        if targetCard and currentLayout then
            local inUniversal = targetCard.Parent == universalSection.content
            local row = math.floor((math.max(1, targetCard.LayoutOrder) - 1) / math.max(1, currentLayout.columns))
            local headerH = inUniversal and 24 or (currentLayout.showCurrentHeader and 24 or 0)
            local secOffset = inUniversal and (currentLayout.currentHeight + 12) or 0
            local targetY = secOffset + headerH + row * (currentLayout.cardHeight + currentLayout.gap)
            local maxScroll = math.max(0, list.CanvasSize.Y.Offset - currentLayout.gridHeight)
            list.CanvasPosition = Vector2.new(0, math.clamp(targetY, 0, maxScroll))
        end
        setStatus("已定位近期更新：" .. item.scriptName)
        task.spawn(function()
            task.wait(2.5)
            if uiContext.alive and highlightToken == currentHighlight then
                highlightedScriptId = nil
                refreshView()
            end
        end)
    end
    refreshRecentUpdates = function()
        local hasTimestamp = false
        for _, s in ipairs(catalog) do
            if type(s) == "table" and type(s.updatedAt) == "string" and s.updatedAt ~= "" then
                hasTimestamp = true
                break
            end
        end
        if not hasTimestamp then
            recentUpdates, todayUpdateCount = {}, 0
        else
            local okNow, nowMs = pcall(function() return DateTime.now().UnixTimestampMillis end)
            recentUpdates, todayUpdateCount = Runtime.recentUpdates(catalog, okNow and nowMs or nil, 10)
        end
        for _, rowInfo in ipairs(updateRows) do rowInfo.btn:Destroy() end
        table.clear(updateRows)
        if #recentUpdates == 0 then
            tickerIndex = 1
            tickerSlotA.root.Visible = false
            tickerSlotB.root.Visible = false
            updateModal.Visible = false
            return
        end
        if tickerIndex > #recentUpdates or tickerIndex < 1 then tickerIndex = 1 end
        tickerActiveSlot = tickerSlotA
        tickerSlotA.root.Position = UDim2.fromOffset(0, 0)
        tickerSlotA.root.Visible = true
        tickerSlotB.root.Visible = false
        fillTickerSlot(tickerSlotA, recentUpdates[tickerIndex])
        dailyUpdateCounter.Text = tostring(tickerIndex) .. "/" .. tostring(#recentUpdates)
        updateModalSub.Text = todayUpdateCount > 0
            and ("今日新增/更新 " .. tostring(todayUpdateCount) .. " 个 · 展示最近 " .. tostring(#recentUpdates) .. " 条（点击直达）")
            or ("最近更新的 " .. tostring(#recentUpdates) .. " 个脚本 · 点击直达对应游戏")
        for idx, item in ipairs(recentUpdates) do
            local rowBtn = rounded(object("TextButton", {
                Name = "UpdateRow_" .. tostring(idx), Text = "", AutoButtonColor = false,
                BackgroundColor3 = colors.surfaceElevated, BorderSizePixel = 0,
                Active = true, Selectable = true, ZIndex = 53,
            }, updateListScroll), 8)
            outline(rowBtn, colors.border)
            local isNew = item.kind == "new"
            local rTag = rounded(text(rowBtn, "UpdateRowTag", item.kindLabel, 10, isNew and colors.success or colors.accent), 5)
            rTag.Font = Enum.Font.GothamBold
            rTag.BackgroundTransparency = 0
            rTag.BackgroundColor3 = isNew and colors.successBg or colors.accentBg
            rTag.TextXAlignment = Enum.TextXAlignment.Center
            rTag.TextYAlignment = Enum.TextYAlignment.Center
            rTag.TextWrapped = false
            rTag.ZIndex = 53
            local rTitle = text(rowBtn, "UpdateRowTitle", item.scriptName, 12, colors.text)
            rTitle.Font = Enum.Font.GothamBold
            rTitle.TextWrapped = false
            rTitle.ZIndex = 53
            local rGame = text(rowBtn, "UpdateRowGame", item.gameName, 11, colors.muted)
            rGame.TextWrapped = false
            rGame.ZIndex = 53
            local rTime = text(rowBtn, "UpdateRowTime", item.timeText, 11, colors.muted)
            rTime.TextXAlignment = Enum.TextXAlignment.Right
            rTime.TextWrapped = false
            rTime.ZIndex = 53
            local rGo = text(rowBtn, "UpdateRowGo", "查看 →", 11, colors.accent)
            rGo.Font = Enum.Font.GothamMedium
            rGo.TextXAlignment = Enum.TextXAlignment.Right
            rGo.TextWrapped = false
            rGo.ZIndex = 53
            bindClick(rowBtn, function()
                jumpToUpdateItem(item)
            end)
            table.insert(updateRows, { btn = rowBtn, tag = rTag, title = rTitle, game = rGame, time = rTime, go = rGo, item = item })
        end
    end

    bindClick(dailyUpdateViewport, function()
        if #recentUpdates > 0 then
            jumpToUpdateItem(recentUpdates[tickerIndex] or recentUpdates[1])
        end
    end)
    bindClick(dailyUpdateAllBtn, function()
        if #recentUpdates > 0 then
            refreshRecentUpdates()
            fit()
            updateModal.Visible = true
        end
    end)
    bindClick(updateModalClose, function() updateModal.Visible = false end)
    bindClick(updateModal, function() updateModal.Visible = false end, { ignoreChildClick = true, exclude = { updatePanel } })
    pcall(function()
        if dailyUpdateViewport.MouseEnter and type(dailyUpdateViewport.MouseEnter.Connect) == "function" then
            connect(dailyUpdateViewport.MouseEnter, function() tickerHovering = true end)
        end
        if dailyUpdateViewport.MouseLeave and type(dailyUpdateViewport.MouseLeave.Connect) == "function" then
            connect(dailyUpdateViewport.MouseLeave, function() tickerHovering = false end)
        end
    end)

    bindClick(tabCurrentBtn, function()
        local _, currentEntry = Runtime.gameGroups(catalog, game.GameId, game.PlaceId, "")
        renderGroup(currentEntry, false)
    end)
    bindClick(tabAllGamesBtn, function()
        currentMode = "gallery"
        renderNav()
    end)
    bindClick(backToGalleryBtn, function()
        currentMode = "gallery"
        renderNav()
    end)
    connect(gameSearchBox:GetPropertyChangedSignal("Text"), function()
        if suppressSearchRender then return end
        gameNavList.CanvasPosition = Vector2.new(0, 0)
        renderNav()
    end)
    bindClick(buyButton, function()
        triggerPurchase(activeGroup and activeGroup.gameId or nil)
    end)
    bindClick(retryCatalogButton, function()
        if not owner.alive or catalogBusy then return end
        catalogAutoRetries = 0
        setStatus("正在重新获取目录…")
        task.spawn(loadCatalog)
    end)
    if keyBox.FocusLost then
        connect(keyBox.FocusLost, function(enterPressed)
            if enterPressed and loginButton.Active then
                task.spawn(login, keyBox.Text)
            end
        end)
    end
    bindClick(loginButton, function()
        if not loginButton.Active then return end
        task.spawn(login, keyBox.Text)
    end)
    bindClick(stopButton, function() endSession("你已结束本局，请重新进入游戏后使用 Hub") end)
    bindClick(closeButton, closeUI)
    connect(gui.Destroying, closeUI)
    currentView.render = renderNav
    renderNav()
    local remainingTask = task.spawn(function()
        while uiContext.alive do
            local ok = pcall(updateRemaining)
            if not ok then closeUI() warn("[ZS Hub] 界面更新失败，请重新加载入口；后台授权监控继续") return end
            task.wait(1)
        end
    end)
    uiContext.onCleanup(function() pcall(task.cancel, remainingTask) end)
    local nextTickerAt = os.clock() + 3.8
    local tickerTask = task.spawn(function()
        while uiContext.alive do
            if os.clock() >= nextTickerAt then
                if panel.Visible and not updateModal.Visible and not tickerHovering and #recentUpdates > 1 then
                    pcall(advanceTicker)
                end
                nextTickerAt = os.clock() + 3.8
            end
            task.wait(0.2)
        end
    end)
    uiContext.onCleanup(function() pcall(task.cancel, tickerTask) end)
    local function canShowPurchaseBubble()
        if not uiContext.alive or purchaseBubbleDismissed or #recentPurchases == 0 then return false end
        if not panel.Visible or authPrompt.Visible or updateModal.Visible then return false end
        if token ~= nil and entitlement ~= nil and entitlement.kind == "MEMBER" then return false end
        return true
    end
    bindClick(purchaseBubbleBody, function()
        if currentBubbleItem then
            triggerPurchase(currentBubbleItem.gameId)
        end
    end)
    bindClick(purchaseBubbleClose, function()
        purchaseBubbleDismissed = true
        purchaseBubbleShowing = false
        purchaseBubble.Visible = false
    end)
    pcall(function()
        if purchaseBubble.MouseEnter and type(purchaseBubble.MouseEnter.Connect) == "function" then
            connect(purchaseBubble.MouseEnter, function() purchaseBubbleHovering = true end)
        end
        if purchaseBubble.MouseLeave and type(purchaseBubble.MouseLeave.Connect) == "function" then
            connect(purchaseBubble.MouseLeave, function() purchaseBubbleHovering = false end)
        end
    end)
    local nextBubbleAt = os.clock() + 3.0
    local purchaseBubbleTask = task.spawn(function()
        while uiContext.alive do
            local nowClock = os.clock()
            if purchaseBubbleShowing then
                if not canShowPurchaseBubble() then
                    purchaseBubbleShowing = false
                    purchaseBubble.Visible = false
                    nextBubbleAt = nowClock + 3.0
                elseif not purchaseBubbleHovering and nowClock >= nextBubbleAt then
                    purchaseBubbleShowing = false
                    purchaseBubble.Visible = false
                    if #recentPurchases > 0 then
                        purchaseBubbleIndex = (purchaseBubbleIndex % #recentPurchases) + 1
                    end
                    nextBubbleAt = nowClock + (8 + math.random() * 4)
                end
            else
                if canShowPurchaseBubble() and nowClock >= nextBubbleAt then
                    if purchaseBubbleIndex < 1 or purchaseBubbleIndex > #recentPurchases then
                        purchaseBubbleIndex = 1
                    end
                    local item = recentPurchases[purchaseBubbleIndex]
                    if item then
                        currentBubbleItem = item
                        local nowMs = nil
                        if serverTimeAnchor ~= nil and serverClockAnchor ~= nil then
                            nowMs = (serverTimeAnchor + (nowClock - serverClockAnchor)) * 1000
                        else
                            local okNow, value = pcall(function() return DateTime.now().UnixTimestampMillis end)
                            if okNow then nowMs = value end
                        end
                        local titleText, subText = Runtime.purchaseBubbleText(item, nowMs)
                        purchaseBubbleTitle.Text = titleText
                        purchaseBubbleSub.Text = subText
                        purchaseBubble.Position = purchaseBubbleHiddenPos
                        purchaseBubble.Visible = true
                        purchaseBubbleShowing = true
                        slideTicker(purchaseBubble, purchaseBubbleTargetPos, 0.26)
                        nextBubbleAt = nowClock + 4.5
                    end
                end
            end
            task.wait(0.2)
        end
    end)
    uiContext.onCleanup(function() pcall(task.cancel, purchaseBubbleTask) end)
    assert(gui.Parent == guiParent, "界面创建期间已被清理")
    return currentView
end

mountUI = function()
    if not owner.alive or mountingUI then return end
    if view then view.focus() return end
    mountingUI = true
    local context = Runtime.lifecycle()
    local ok, currentView = pcall(buildView, context)
    mountingUI = false
    if not ok then
        context.stop()
        if owner.alive then
            warn("[ZS Hub] 界面创建失败，请重新加载入口；后台授权监控继续")
        end
    elseif owner.alive and context.alive then
        view = currentView
        refreshView()
    else context.stop() end
end

endSession = function(message)
    if not owner.alive then return end
    local oldToken = token
    token, sessionId, leaseUntil = nil, nil, 0
    sessionEncKey, sessionMacKey = nil, nil
    feedbackLoadedToken, feedbackLoadingToken = nil, nil
    table.clear(myFeedbacks)
    table.clear(feedbackBusy)
    pendingKey = ""
    if view then view.keyBox.Text = "" end
    owner.alive = false
    local disconnected = pcall(kickPlayer, player, "ZS Hub：" .. message)
    if not disconnected then
        setStatus("结束游戏请求失败，请立即手动离开本局；Hub 已停止加载与续租")
        warn("[ZS Hub] 结束游戏请求失败，请立即手动离开本局")
    end
    logout(oldToken)
    if disconnected then
        if view then view.destroy() end
        if env.__RSZH_HUB == owner then env.__RSZH_HUB = nil end
    end
end
owner.focus = mountUI
owner.submitKey = function(key)
    if owner.alive and not token and not loginBusy then task.spawn(login, key) end
end
env.__RSZH_HUB = owner

-- 看门狗独立于 HTTP 心跳；请求挂起时也按原租约截止时间结束本局。
task.spawn(function()
    while owner.alive do
        if token and os.clock() >= leaseUntil then terminate("授权连接中断，租约已到期") end
        task.wait(0.2)
    end
end)
-- 心跳调度：避免 12s 超时即取消已发出的原生请求（Delta Android 无法靠 task.cancel 中止底层 HTTP），
-- 限制在途并发数、接纳晚到 200 续租并在连续失败时指数退避，防止弱网/外链脚本阻塞期间队列雪崩。
task.spawn(function()
    local INTERVAL_MIN = 28
    local INTERVAL_SPAN = 4
    local FAILOVER_DELAY = 12
    local HARD_TIMEOUT = 45
    local MAX_INFLIGHT = fallbackApi and 2 or 1
    local RETRY_DELAYS = { 3, 6, 12, 20 }

    local nextHeartbeat = 0
    local heartbeatFailures = 0
    local inFlightHeartbeats = 0
    local inFlightByApi = {}
    local lastRenewedSequence = 0

    local function scheduleSuccess()
        heartbeatFailures = 0
        local target = os.clock() + INTERVAL_MIN + math.random() * INTERVAL_SPAN
        if target > nextHeartbeat then nextHeartbeat = target end
    end

    local function nextRetryDelay()
        local idx = math.max(1, math.min(heartbeatFailures, #RETRY_DELAYS))
        local delay = RETRY_DELAYS[idx] or RETRY_DELAYS[#RETRY_DELAYS]
        local remaining = leaseUntil - os.clock()
        if remaining > 0 then
            delay = math.min(delay, math.max(3, remaining * 0.3))
        end
        return delay
    end

    local function applyHeartbeat(activeToken, activeId, sequence, baseUrl, data, err, sent)
        if not owner.alive or token ~= activeToken or sessionId ~= activeId then
            return false
        end
        if os.clock() >= leaseUntil then
            terminate("运行租约已到期")
            return false
        end
        if data and data.sessionId == activeId and data.sequence == sequence then
            local ok, deadline = pcall(Runtime.deadline, sent, data.remainingLeaseSeconds)
            if ok and os.clock() < deadline then
                if deadline > leaseUntil then
                    leaseUntil = deadline
                end
                if sequence > lastRenewedSequence then
                    lastRenewedSequence = sequence
                    activeApi = baseUrl
                    if data.kind then
                        entitlement = { kind = data.kind, gameId = data.gameId, expiresAt = data.entitlementExpiresAt }
                        refreshView()
                    end
                    scheduleSuccess()
                end
                return true
            end
        elseif authorizationErrors[err] then
            terminate("授权已失效：" .. errorText(err))
        end
        return false
    end

    local function launchHeartbeat(baseUrl, activeToken, activeId)
        requestSequence += 1
        local sequence = requestSequence
        inFlightHeartbeats += 1
        inFlightByApi[baseUrl] = (inFlightByApi[baseUrl] or 0) + 1
        local attempt = {
            settled = false,
            done = false,
            renewed = false,
            late = false,
            err = nil,
            started = os.clock(),
            released = false,
        }
        local function releaseSlot()
            if not attempt.released then
                attempt.released = true
                inFlightHeartbeats = math.max(0, inFlightHeartbeats - 1)
                inFlightByApi[baseUrl] = math.max(0, (inFlightByApi[baseUrl] or 1) - 1)
            end
        end
        attempt.thread = task.spawn(function()
            local args = {
                Url = baseUrl .. "/api/hub/sessions/heartbeat",
                Method = "POST",
                Headers = {
                    ["Accept-Encoding"] = "identity",
                    ["Content-Type"] = "application/json",
                    Authorization = "Bearer " .. activeToken,
                },
                Body = Http:JSONEncode({ sequence = sequence }),
            }
            local ok, result = pcall(requestFn, args)
            attempt.settled = true
            local response = (ok and type(result) == "table") and result or nil
            local data, err, sent = parseResponse(response, attempt.started)
            attempt.err = err
            attempt.renewed = applyHeartbeat(activeToken, activeId, sequence, baseUrl, data, err, sent)
            releaseSlot()
            attempt.done = true
            if not attempt.renewed and attempt.late and heartbeatFailures > 0
                and owner.alive and token == activeToken and sessionId == activeId then
                local target = os.clock() + nextRetryDelay()
                if target > nextHeartbeat then nextHeartbeat = target end
            end
        end)
        task.spawn(function()
            while not attempt.settled and owner.alive and token == activeToken and sessionId == activeId
                and os.clock() - attempt.started < HARD_TIMEOUT do
                task.wait(0.2)
            end
            if not attempt.settled then
                attempt.settled = true
                pcall(task.cancel, attempt.thread)
                attempt.err = "NETWORK_ERROR"
                releaseSlot()
                attempt.done = true
            end
        end)
        return attempt
    end

    while owner.alive do
        if token and os.clock() >= nextHeartbeat and inFlightHeartbeats < MAX_INFLIGHT then
            local activeToken, activeId = token, sessionId
            local current = activeApi
            if (inFlightByApi[current] or 0) > 0 and fallbackApi then
                local candidate = (current == API) and fallbackApi or API
                if (inFlightByApi[candidate] or 0) == 0 then
                    current = candidate
                end
            end
            if (inFlightByApi[current] or 0) == 0 then
                local primary = launchHeartbeat(current, activeToken, activeId)
                local primaryWait = fallbackApi and FAILOVER_DELAY or 20
                local waitStart = os.clock()
                while not primary.done and owner.alive and token == activeToken and sessionId == activeId
                    and os.clock() - waitStart < primaryWait do
                    task.wait(0.05)
                end
                local renewed = primary.renewed
                local alt = nil
                local alternate = fallbackApi and ((current == API) and fallbackApi or API) or nil
                local shouldFailover = not renewed
                    and alternate ~= nil
                    and owner.alive and token == activeToken and sessionId == activeId
                    and inFlightHeartbeats < MAX_INFLIGHT
                    and (inFlightByApi[alternate] or 0) == 0
                    and (not primary.done or primary.err == "NETWORK_ERROR" or primary.err == "INVALID_RESPONSE")
                if shouldFailover then
                    alt = launchHeartbeat(alternate, activeToken, activeId)
                    local altWait = math.max(8, 20 - (os.clock() - waitStart))
                    local altStart = os.clock()
                    while not alt.done and not primary.renewed and owner.alive and token == activeToken and sessionId == activeId
                        and os.clock() - altStart < altWait do
                        task.wait(0.05)
                    end
                    renewed = primary.renewed or alt.renewed
                end
                if owner.alive and token == activeToken and sessionId == activeId and not renewed then
                    if not primary.done then primary.late = true end
                    if alt and not alt.done then alt.late = true end
                    -- 网络及异常响应不续租，沿原截止时间指数退避重试，且每条线路最多保留 1 条在途请求。
                    heartbeatFailures += 1
                    nextHeartbeat = os.clock() + nextRetryDelay()
                end
            end
        end
        task.wait(0.2)
    end
end)
loadRecentPurchases = function()
    if not owner.alive or recentPurchasesLoaded or recentPurchasesLoading then return end
    if token ~= nil and entitlement ~= nil and entitlement.kind == "MEMBER" then return end
    recentPurchasesLoading = true
    local data = api("GET", "/api/hub/recent-purchases")
    recentPurchasesLoading = false
    if not owner.alive then return end
    if data and type(data.items) == "table" then
        syncServerTime(data.serverTime)
        recentPurchases = Runtime.normalizeRecentPurchases(data.items)
        recentPurchasesLoaded = true
    end
end
loadCatalog = function()
    if not owner.alive then return end
    if catalogBusy then catalogRetry = true return end
    catalogBusy, catalogRetry = true, false
    refreshView()
    local data, err = api("GET", "/api/hub/catalog")
    if (not data or type(data.scripts) ~= "table") and (err == "NETWORK_ERROR" or err == "INVALID_RESPONSE") and owner.alive then
        local httpGetData = tryHttpGetCatalog(8)
        if httpGetData then
            data, err = httpGetData, nil
        end
    end
    catalogBusy = false
    if not owner.alive then return end
    if data and type(data.scripts) == "table" then
        syncServerTime(data.serverTime)
        catalog = data.scripts
        catalogFailed, catalogError, catalogAutoRetries = false, nil, 0
        for _, script in ipairs(catalog) do
            if type(script.id) == "string" then
                if loadCounts[script.id] == nil then
                    loadCounts[script.id] = math.max(0, math.floor(tonumber(script.loadCount) or 0))
                end
                if feedbackCounts[script.id] == nil then
                    feedbackCounts[script.id] = {
                        helpful = math.max(0, math.floor(tonumber(script.helpfulCount) or 0)),
                        unhelpful = math.max(0, math.floor(tonumber(script.unhelpfulCount) or 0)),
                    }
                end
            end
        end
        if view then view.render() end
        if loadRecentPurchases and not recentPurchasesLoaded and not recentPurchasesLoading
            and not (token ~= nil and entitlement ~= nil and entitlement.kind == "MEMBER") then
            task.spawn(loadRecentPurchases)
        end
        if statusMessage == "正在获取正式目录…"
            or statusMessage == "正在重新获取目录…"
            or statusMessage:find("目录下载失败", 1, true) == 1 then
            if token and entitlement then
                setStatus("授权有效 · " .. (entitlement.kind == "MEMBER" and "全游戏会员" or "单游戏 30 天"))
            else
                setStatus("目录已就绪；请先校验 Key，再选择脚本加载")
            end
        else
            refreshView()
        end
    elseif #catalog == 0 then
        catalogFailed, catalogError = true, err or "NETWORK_ERROR"
        if not token then
            setStatus("目录下载失败：" .. errorText(catalogError))
        end
        if view then view.render() else refreshView() end
        if catalogRetry then
            task.spawn(loadCatalog)
        elseif catalogError ~= "RATE_LIMIT_EXCEEDED" and catalogAutoRetries < 3 and not catalogRetryScheduled then
            catalogAutoRetries += 1
            local delays = { 3, 6, 12 }
            local delaySeconds = delays[catalogAutoRetries] or 12
            catalogRetryScheduled = true
            task.spawn(function()
                local waitUntil = os.clock() + delaySeconds
                while owner.alive and #catalog == 0 and os.clock() < waitUntil do
                    task.wait(0.1)
                end
                catalogRetryScheduled = false
                if owner.alive and #catalog == 0 and not catalogBusy then
                    loadCatalog()
                end
            end)
        end
        return
    end
    if catalogRetry and #catalog == 0 then task.spawn(loadCatalog) end
end
mountUI()
if pendingKey ~= "" then owner.submitKey(pendingKey) end
loadCatalog()

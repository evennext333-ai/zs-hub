local Runtime = {}

-- 仅管理 Hub 自己的 UI 资源；游戏脚本原样执行，由断开本局处理授权失效。
function Runtime.lifecycle()
    local cleanups = {}
    local context = { alive = true }
    function context.onCleanup(callback)
        assert(type(callback) == "function", "清理回调应为函数")
        if context.alive then
            table.insert(cleanups, callback)
        else
            pcall(callback)
        end
    end
    function context.override(target, key, value)
        assert(context.alive, "运行已停止")
        local original = target[key]
        target[key] = value
        context.onCleanup(function()
            if target[key] == value then target[key] = original end
        end)
    end
    function context.stop()
        if not context.alive then return end
        context.alive = false
        for i = #cleanups, 1, -1 do
            local ok = pcall(cleanups[i])
            if not ok then warn("[Hub] 一项资源清理失败，请重新加入游戏后重试") end
        end
        table.clear(cleanups)
    end
    return context
end

local function contains(values, value)
    for _, item in ipairs(values or {}) do
        if tostring(item) == tostring(value) then return true end
    end
    return false
end

function Runtime.rank(script, universeId, placeId)
    if contains(script.placeIds, placeId) then return 0 end
    if contains(script.universeIds, universeId) then
        return #(script.placeIds or {}) == 0 and 0 or 1
    end
    return script.universal and 2 or 3
end

function Runtime.search(scripts, query, universeId, placeId)
    local result = {}
    query = string.lower(query or "")
    for _, script in ipairs(scripts) do
        local words = { script.nameZh, script.nameEn, script.id, script.gameId, type(script.scenario) == "string" and script.scenario or "" }
        for _, word in ipairs(script.aliases or {}) do table.insert(words, word) end
        for _, word in ipairs(script.tags or {}) do table.insert(words, word) end
        if string.find(string.lower(table.concat(words, " ")), query, 1, true) then
            table.insert(result, script)
        end
    end
    table.sort(result, function(a, b)
        local ar, br = Runtime.rank(a, universeId, placeId), Runtime.rank(b, universeId, placeId)
        if ar ~= br then return ar < br end
        local al = math.max(0, math.floor(tonumber(a.loadCount) or 0))
        local bl = math.max(0, math.floor(tonumber(b.loadCount) or 0))
        if al ~= bl then return al > bl end
        return a.id < b.id
    end)
    return result
end

-- 格式化脚本执行次数展示（万以上自动紧凑显示，避免窄卡片截断）
function Runtime.loadCountText(count)
    local n = math.max(0, math.floor(tonumber(count) or 0))
    return "已执行 " .. Runtime.compactCount(n) .. " 次"
end

-- 紧凑格式化执行次数，供全部游戏卡片热门趋势展示
function Runtime.compactCount(count)
    local n = math.max(0, math.floor(tonumber(count) or 0))
    if n >= 10000 then
        local text = string.format("%.1f", n / 10000):gsub("%.0$", "")
        return text .. "万"
    end
    return tostring(n)
end

-- 计算脚本好用/不好用评价汇总（与官网/后台阈值一致：样本 >= 3 才计算好评率与预警）
function Runtime.feedbackSummary(helpful, unhelpful)
    local h = math.max(0, math.floor(tonumber(helpful) or 0))
    local u = math.max(0, math.floor(tonumber(unhelpful) or 0))
    local total = h + u
    if total < 3 then
        return { helpful = h, unhelpful = u, total = total, rate = nil, tone = "neutral" }
    end
    local rate = math.floor((h / total) * 100 + 0.5)
    local tone = rate >= 80 and "good" or (rate >= 60 and "mid" or "low")
    return { helpful = h, unhelpful = u, total = total, rate = rate, tone = tone }
end

-- 格式化脚本是否需要 Key（原脚本自带卡密）的标识文案
function Runtime.keyBadgeText(script)
    if type(script) ~= "table" or type(script.requiresKey) ~= "boolean" then return "卡密待同步" end
    return script.requiresKey and "🔑 需Key" or "免Key"
end

-- 生成官网直购链接；已知合法 gameId 时自动附带 ?gameId= 精准定位当前游戏
function Runtime.purchaseUrl(gameId)
    local base = "https://www.zldelf.cloud/store"
    if type(gameId) == "string" and #gameId >= 1 and #gameId <= 64 and gameId:match("^[A-Za-z0-9_-]+$") then
        return base .. "?gameId=" .. gameId
    end
    return base
end

-- 提取支持的游戏总列表（可按关键字搜索过滤），以及当前游戏的专属与通用脚本分组
function Runtime.gameGroups(scripts, universeId, placeId, query)
    local currentGame = Runtime.currentGame(scripts, universeId, placeId)
    local currentGid = currentGame and currentGame.id or nil
    local currentScripts, universalScripts = {}, {}
    local currentLoadCount = 0
    local byGame, order = {}, {}
    local sorted = Runtime.search(scripts or {}, "", universeId, placeId)
    for _, script in ipairs(sorted) do
        local rank = Runtime.rank(script, universeId, placeId)
        if script.universal then
            table.insert(universalScripts, script)
        elseif rank == 0 then
            if not currentGid and type(script.gameId) == "string" and script.gameId ~= "" then
                currentGid = script.gameId
            end
            currentLoadCount = currentLoadCount + math.max(0, math.floor(tonumber(script.loadCount) or 0))
            table.insert(currentScripts, script)
        end
    end
    for _, script in ipairs(sorted) do
        local rank = Runtime.rank(script, universeId, placeId)
        if not script.universal and rank > 0 then
            local gid = tostring(script.gameId or (type(script.game) == "table" and script.game.id) or "other")
            if not (currentGid and gid == currentGid and rank == 1) then
                local group = byGame[gid]
                if not group then
                    local g = type(script.game) == "table" and script.game or {}
                    local uId = type(script.universeIds) == "table" and tonumber(script.universeIds[1]) or nil
                    group = {
                        key = "game:" .. gid,
                        gameId = gid,
                        nameZh = (type(g.nameZh) == "string" and g.nameZh ~= "" and g.nameZh) or gid,
                        nameEn = (type(g.nameEn) == "string" and g.nameEn ~= "" and g.nameEn) or "英文名称未配置",
                        universeId = uId,
                        isCurrent = false,
                        totalLoadCount = 0,
                        scripts = {},
                    }
                    byGame[gid] = group
                    table.insert(order, group)
                end
                group.totalLoadCount = group.totalLoadCount + math.max(0, math.floor(tonumber(script.loadCount) or 0))
                table.insert(group.scripts, script)
            end
        end
    end
    table.sort(order, function(a, b)
        local ac, bc = a.totalLoadCount or 0, b.totalLoadCount or 0
        if ac ~= bc then return ac > bc end
        return tostring(a.gameId) < tostring(b.gameId)
    end)
    local currentEntry = {
        key = "current",
        gameId = currentGid,
        nameZh = (currentGame and type(currentGame.nameZh) == "string" and currentGame.nameZh ~= "" and currentGame.nameZh) or "当前游戏",
        nameEn = currentGame and ((type(currentGame.nameEn) == "string" and currentGame.nameEn ~= "" and currentGame.nameEn) or "英文名称未配置") or "游戏资料待同步",
        universeId = tonumber(universeId) or 0,
        isCurrent = true,
        totalLoadCount = currentLoadCount,
        scripts = currentScripts,
        universalScripts = universalScripts,
    }
    local hotCandidates = {}
    if currentEntry.totalLoadCount > 0 then table.insert(hotCandidates, currentEntry) end
    for _, group in ipairs(order) do
        if group.totalLoadCount > 0 then table.insert(hotCandidates, group) end
    end
    table.sort(hotCandidates, function(a, b)
        if a.totalLoadCount ~= b.totalLoadCount then return a.totalLoadCount > b.totalLoadCount end
        if a.isCurrent ~= b.isCurrent then return a.isCurrent end
        return tostring(a.gameId or "") < tostring(b.gameId or "")
    end)
    for rankIndex, grp in ipairs(hotCandidates) do
        grp.hotRank = rankIndex
    end
    local q = string.lower((type(query) == "string" and query or ""):match("^%s*(.-)%s*$"))
    local function groupMatches(grp)
        if q == "" then return true end
        local words = { grp.nameZh or "", grp.nameEn or "", grp.gameId or "" }
        for _, s in ipairs(grp.scripts or {}) do
            table.insert(words, s.nameZh or "")
            table.insert(words, s.nameEn or "")
            table.insert(words, type(s.scenario) == "string" and s.scenario or "")
        end
        for _, s in ipairs(grp.universalScripts or {}) do
            table.insert(words, s.nameZh or "")
            table.insert(words, s.nameEn or "")
            table.insert(words, type(s.scenario) == "string" and s.scenario or "")
        end
        return string.find(string.lower(table.concat(words, " ")), q, 1, true) ~= nil
    end
    local list = {}
    if q == "" or groupMatches(currentEntry) then
        table.insert(list, currentEntry)
    end
    for _, group in ipairs(order) do
        if groupMatches(group) then
            table.insert(list, group)
        end
    end
    return list, currentEntry, 1 + #order
end

-- 解析 ISO-8601 UTC 时间字符串为 Unix 毫秒时间戳（纯 Lua，跨运行环境一致）
function Runtime.parseIsoMillis(value)
    if type(value) ~= "string" then return nil end
    local y, m, d, hh, mm, ss, frac = value:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)(%.?%d*)Z$")
    y, m, d, hh, mm, ss = tonumber(y), tonumber(m), tonumber(d), tonumber(hh), tonumber(mm), tonumber(ss)
    if not y or not m or not d or m < 1 or m > 12 or d < 1 or d > 31 or hh > 23 or mm > 59 or ss > 60 then
        return nil
    end
    local ms = 0
    if frac and #frac > 1 then
        ms = tonumber((frac:sub(2) .. "000"):sub(1, 3)) or 0
    end
    local yy = y - (m <= 2 and 1 or 0)
    local era = math.floor(yy / 400)
    local yoe = yy - era * 400
    local mp = m + (m > 2 and -3 or 9)
    local doy = math.floor((153 * mp + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    local days = era * 146097 + doe - 719468
    return ((days * 86400 + hh * 3600 + mm * 60 + ss) * 1000) + ms
end

local function beijingParts(unixMillis)
    local totalMinutes = math.floor(unixMillis / 60000) + 480
    local minute = totalMinutes % 60
    local totalHours = math.floor(totalMinutes / 60)
    local hour = totalHours % 24
    local dayIndex = math.floor(totalHours / 24)
    local z = dayIndex + 719468
    local era = math.floor((z >= 0 and z or z - 146096) / 146097)
    local doe = z - era * 146097
    local yoe = math.floor((doe - math.floor(doe / 1460) + math.floor(doe / 36524) - math.floor(doe / 146096)) / 365)
    local y = yoe + era * 400
    local doy = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100))
    local mp = math.floor((5 * doy + 2) / 153)
    local d = doy - math.floor((153 * mp + 2) / 5) + 1
    local m = mp + (mp < 10 and 3 or -9)
    if m <= 2 then y = y + 1 end
    return y, m, d, hour, minute, dayIndex
end

-- 将脚本更新时间格式化为友好相对/北京时间文案（供每日更新轮播与弹窗展示）
function Runtime.updateTimeText(updatedMillis, nowMillis)
    if type(updatedMillis) ~= "number" or updatedMillis ~= updatedMillis or math.abs(updatedMillis) == math.huge then
        return "近期"
    end
    local _, m, d, hh, mm, updDay = beijingParts(updatedMillis)
    if type(nowMillis) == "number" and nowMillis == nowMillis and math.abs(nowMillis) ~= math.huge then
        local diffSec = (nowMillis - updatedMillis) / 1000
        if diffSec >= -300 and diffSec < 300 then
            return "刚刚"
        elseif diffSec >= 300 and diffSec < 3600 then
            return tostring(math.floor(diffSec / 60)) .. "分钟前"
        end
        local _, _, _, _, _, nowDay = beijingParts(nowMillis)
        local dayDiff = nowDay - updDay
        if dayDiff == 0 then
            return string.format("今日 %02d:%02d", hh, mm)
        elseif dayDiff == 1 then
            return string.format("昨天 %02d:%02d", hh, mm)
        elseif dayDiff >= 2 and dayDiff <= 6 then
            return tostring(dayDiff) .. "天前"
        end
    end
    return string.format("%02d-%02d", m, d)
end

-- 提取按更新时间倒序排列的最近更新脚本列表及今日更新总数
function Runtime.recentUpdates(scripts, nowMillis, maxCount)
    local limit = math.max(1, math.floor(tonumber(maxCount) or 10))
    local nowDay = nil
    if type(nowMillis) == "number" and nowMillis == nowMillis and math.abs(nowMillis) ~= math.huge then
        local _, _, _, _, _, d = beijingParts(nowMillis)
        nowDay = d
    end
    local items = {}
    local todayCount = 0
    for _, script in ipairs(scripts or {}) do
        if type(script) == "table" and script.enabled ~= false then
            local updMs = Runtime.parseIsoMillis(script.updatedAt)
            if updMs then
                local pubMs = Runtime.parseIsoMillis(script.publishedAt)
                local rev = tonumber(script.revision)
                local isNew = (rev ~= nil and rev <= 1) or (pubMs ~= nil and math.abs(updMs - pubMs) <= 600000)
                local _, _, _, _, _, updDay = beijingParts(updMs)
                local isToday = nowDay ~= nil and updDay == nowDay
                if isToday then todayCount += 1 end
                local g = type(script.game) == "table" and script.game or {}
                local gameName = script.universal and "通用脚本"
                    or ((type(g.nameZh) == "string" and g.nameZh ~= "" and g.nameZh) or tostring(script.gameId or "其他游戏"))
                local scriptName = (type(script.nameZh) == "string" and script.nameZh ~= "" and script.nameZh)
                    or tostring(script.nameEn or script.id or "未命名脚本")
                table.insert(items, {
                    script = script,
                    kind = isNew and "new" or "update",
                    kindLabel = isNew and "上新" or "更新",
                    gameName = gameName,
                    scriptName = scriptName,
                    updatedMillis = updMs,
                    timeText = Runtime.updateTimeText(updMs, nowMillis),
                    isToday = isToday,
                })
            end
        end
    end
    table.sort(items, function(a, b)
        if a.updatedMillis ~= b.updatedMillis then return a.updatedMillis > b.updatedMillis end
        local al = math.max(0, math.floor(tonumber(a.script.loadCount) or 0))
        local bl = math.max(0, math.floor(tonumber(b.script.loadCount) or 0))
        if al ~= bl then return al > bl end
        return tostring(a.script.id or "") > tostring(b.script.id or "")
    end)
    if #items > limit then
        local trimmed = {}
        for i = 1, limit do trimmed[i] = items[i] end
        items = trimmed
    end
    return items, todayCount
end

-- 规范化后端返回的最近购买记录（已由服务端脱敏）
function Runtime.normalizeRecentPurchases(rawItems)
    local result = {}
    if type(rawItems) ~= "table" then return result end
    for _, item in ipairs(rawItems) do
        if type(item) == "table"
            and type(item.buyerMask) == "string" and item.buyerMask ~= ""
            and type(item.itemLabel) == "string" and item.itemLabel ~= ""
            and type(item.occurredAt) == "string" and item.occurredAt ~= "" then
            local action = item.action == "开通了" and "开通了" or "购买了"
            local gameId = (type(item.gameId) == "string" and item.gameId ~= "") and item.gameId or nil
            table.insert(result, {
                buyerMask = item.buyerMask,
                action = action,
                itemLabel = item.itemLabel,
                gameId = gameId,
                occurredAt = item.occurredAt,
            })
        end
    end
    return result
end

-- 格式化单条购买气泡的主文案与副文案
function Runtime.purchaseBubbleText(item, nowMillis)
    if type(item) ~= "table" then return "", "" end
    local buyer = tostring(item.buyerMask or "匿名用户")
    local action = item.action == "开通了" and "开通了" or "购买了"
    local label = tostring(item.itemLabel or "全游戏 VIP")
    local occurredMs = Runtime.parseIsoMillis(item.occurredAt)
    local timeText = Runtime.updateTimeText(occurredMs, nowMillis)
    return buyer .. " " .. action .. " " .. label, timeText .. " · 点击前往官网商店 →"
end

-- One horizontal workspace on every device; undersized viewports scale it as a unit.
function Runtime.layout(availableWidth, availableHeight, count, universalCount, gameNavCount, showUniversal, hasDailyUpdates)
    availableWidth = math.max(1, tonumber(availableWidth) or 600)
    availableHeight = math.max(1, tonumber(availableHeight) or 560)
    local width = math.max(700, math.min(1040, availableWidth))
    local height = math.max(444, math.min(720, availableHeight, math.floor(width * 0.7)))
    local scale = math.min(1, availableWidth / width, availableHeight / height)
    count = math.max(0, tonumber(count) or 0)
    universalCount = math.max(0, tonumber(universalCount) or 0)
    gameNavCount = math.max(0, tonumber(gameNavCount) or 0)
    if showUniversal == nil then showUniversal = true end
    local showTicker = hasDailyUpdates == true
    local compact = width < 900 or height < 580
    local pad, gap, cardHeight = 20, 12, compact and 166 or 186
    local left = compact and 220 or 256
    local mainWidth = width - left - pad
    local columns = 3
    local cellWidth = math.floor((mainWidth - 8 - gap * (columns - 1)) / columns)
    local function sectionHeight(items, showHeader)
        local headerH = showHeader and 24 or 0
        local sectionRows = math.ceil(math.max(0, tonumber(items) or 0) / columns)
        return headerH + (sectionRows > 0 and sectionRows * cardHeight + (sectionRows - 1) * gap + 4 or 44)
    end
    local showCurrentHeader = universalCount > 0 or count == 0
    local currentHeight = sectionHeight(count, showCurrentHeader)
    local universalHeight = (showUniversal and universalCount > 0) and sectionHeight(universalCount, true) or (showUniversal and count == 0 and sectionHeight(0, true) or 0)
    local gridContentHeight = universalHeight > 0 and (currentHeight + 12 + universalHeight) or currentHeight
    local mainTop = compact and 68 or 76
    local navBarHeight = 44
    local tickerTop = mainTop + navBarHeight + 6
    local tickerHeight = showTicker and (compact and 30 or 32) or 0
    local detailTop = showTicker and (tickerTop + tickerHeight + 6) or (mainTop + navBarHeight + 8)
    local detailHeight = compact and 60 or 72
    local gridTop = detailTop + detailHeight + 6
    local footerY = height - 52
    local gameCardHeight = compact and 112 or 124
    local gameRows = math.ceil(gameNavCount / columns)
    local galleryTop = detailTop
    local galleryHeight = compact and (height - galleryTop - 10) or (footerY - galleryTop - 6)
    local galleryContentHeight = gameRows > 0 and (gameRows * gameCardHeight + (gameRows - 1) * gap + 24) or 56
    return { width = width, height = height, scale = scale, pad = pad, gap = gap,
        cardHeight = cardHeight, compact = compact, left = left, mainWidth = mainWidth,
        mainTop = mainTop, navBarHeight = navBarHeight, tickerTop = tickerTop, tickerHeight = tickerHeight,
        detailTop = detailTop, detailHeight = detailHeight,
        gridTop = gridTop, columns = columns, cellWidth = cellWidth,
        showCurrentHeader = showCurrentHeader, showUniversalSection = universalHeight > 0,
        gridContentHeight = gridContentHeight, currentHeight = currentHeight, universalHeight = universalHeight, footerY = footerY,
        gridHeight = compact and (height - gridTop - 10) or (footerY - gridTop - 6),
        gameCardHeight = gameCardHeight, galleryTop = galleryTop, galleryHeight = galleryHeight,
        galleryContentHeight = galleryContentHeight }
end

function Runtime.scenario(script)
    if type(script.scenario) ~= "string" then return "场景信息待接口同步" end
    local value = script.scenario:gsub("%s+", " "):match("^%s*(.-)%s*$")
    return value ~= "" and value or "未设置场景"
end

-- 此处仅格式化展示，不用于授权或租约判断。
function Runtime.remaining(seconds)
    if seconds == nil then return "长期有效" end
    if type(seconds) ~= "number" or seconds ~= seconds or math.abs(seconds) == math.huge then return "时间待同步" end
    if seconds <= 0 then return "已到期" end
    if seconds >= 86400 then return "剩余 " .. math.floor(seconds / 86400) .. " 天" end
    if seconds >= 3600 then return "剩余 " .. math.floor(seconds / 3600) .. " 小时" end
    if seconds >= 60 then return "剩余 " .. math.floor(seconds / 60) .. " 分钟" end
    return "剩余不足 1 分钟"
end

-- 将 ISO 时间或毫秒时间戳格式化为北京时间（UTC+8）YYYY-MM-DD HH:mm 供授权卡片展示
function Runtime.expiryDateText(expiresAt, unixMillis)
    if expiresAt == nil then return "长期有效" end
    if type(unixMillis) ~= "number" or unixMillis ~= unixMillis or math.abs(unixMillis) == math.huge then
        return "时间待同步"
    end
    local totalMinutes = math.floor(unixMillis / 60000) + 480
    local minute = totalMinutes % 60
    local totalHours = math.floor(totalMinutes / 60)
    local hour = totalHours % 24
    local z = math.floor(totalHours / 24) + 719468
    local era = math.floor((z >= 0 and z or z - 146096) / 146097)
    local doe = z - era * 146097
    local yoe = math.floor((doe - math.floor(doe / 1460) + math.floor(doe / 36524) - math.floor(doe / 146096)) / 365)
    local y = yoe + era * 400
    local doy = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100))
    local mp = math.floor((5 * doy + 2) / 153)
    local d = doy - math.floor((153 * mp + 2) / 5) + 1
    local m = mp + (mp < 10 and 3 or -9)
    if m <= 2 then y = y + 1 end
    return string.format("%04d-%02d-%02d %02d:%02d", y, m, d, hour, minute)
end

function Runtime.currentGame(scripts, universeId, placeId)
    local selected, score = nil, math.huge
    for _, script in ipairs(scripts) do
        local rank = Runtime.rank(script, universeId, placeId)
        if not script.universal and rank <= 1 and rank < score and type(script.game) == "table" and script.game.id == script.gameId then
            selected, score = script.game, rank
        end
    end
    return selected
end

function Runtime.deadline(sentAt, remaining)
    assert(type(remaining) == "number" and remaining == remaining and remaining > 0, "租约已失效")
    return sentAt + math.min(remaining, 300)
end

return Runtime

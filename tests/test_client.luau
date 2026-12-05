local fs = require("@lune/fs")
local luau = require("@lune/luau")
local rb = require("@lune/roblox")
local serde = require("@lune/serde")
local datetime = require("@lune/datetime")
local task = require("@lune/task")
local process = require("@lune/process")
local Crypto = luau.load(fs.readFile("src/crypto.lua"))()
local Runtime = luau.load(fs.readFile("src/runtime.lua"))()
local CLIENT_KEY_ID = process.env.HUB_CLIENT_KEY_ID or "hub-dev-local"
local CLIENT_PEPPER = process.env.HUB_CLIENT_PEPPER or "dev-only-hub-client-pepper-not-for-production-0000"
local clientSource = fs.readFile(process.env.HUB_TEST_LOADER or "src/client.lua")
local originalSource = "assert(select('#', ...) == 0, '原脚本不接收 Hub 参数'); counters.starts += 1; return function() counters.cleanups += 1 end"
local fixtures, passed = {}, 0
local function untilTrue(callback)
    local deadline = os.clock() + 5
    repeat if callback() then return end; task.wait(0.01) until os.clock() >= deadline
    error("等待条件超时")
end
local function fixture(options)
    options = options or {}
    local objects, threads = {}, {}
    local counter = {logins=0, loads=0, heartbeats=0, deletes=0, pings=0, loadIds={}, catalogs=0, recentPurchases=0, feedbackLoads=0, feedbackPosts=0, feedbackVotes={}, guiLookups=0, starts=0, cleanups=0, kicks={}, warnings={}, sources={}, rawLoadBodies={}, openedUrls={}, copiedTexts={}}
    local feedbackState = {counts={}, selections={}}
    if type(options.initialFeedbacks)=="table" then
        for id,sel in pairs(options.initialFeedbacks) do feedbackState.selections[id]=sel end
    end
    local server = {deniedParents=options.deniedParents,guiUnavailable=options.guiUnavailable,nowMillis=datetime.fromIsoDate("2027-04-08T16:00:00Z").unixTimestampMillis,source=options.source or originalSource, lease=options.lease or 300,
        delayLogin=options.delayLogin or 0, delayLoad=options.delayLoad or 0,
        delayHeartbeat=options.delayHeartbeat or 0, loginError=options.loginError,
        loadError=options.loadError, heartbeatError=options.heartbeatError, feedbackError=options.feedbackError, feedbackReadError=options.feedbackReadError,
        networkHeartbeat=options.networkHeartbeat, invalidHeartbeat=options.invalidHeartbeat, loginNetworkOnce=options.loginNetworkOnce,
        serverTimeOffset=options.serverTimeOffset or 0, omitCatalogServerTime=options.omitCatalogServerTime, enforceClockSkew=options.enforceClockSkew,
        tamperLoadTag=options.tamperLoadTag, tamperLoadNonce=options.tamperLoadNonce, tamperLoadId=options.tamperLoadId,
        sessionClientNonce=nil, sessionServerNonce=nil}
    local hubEnv = {}
    if not options.noKey then hubEnv.HUB_KEY=options.externalKey~=nil and options.externalKey or "RSH_" .. string.rep("a",43) end
    if options.legacyHub then hubEnv.__RSZH_HUB={alive=true,focus=function()error("旧实例不应复用")end} end
    local function signal()
        local listeners = {}
        return {
            Connect=function(_, callback)
                local c = {Connected=true}
                function c:Disconnect() self.Connected=false end
                table.insert(listeners,{c,callback});return c
            end,
            Fire=function(_, ...)
                for _, entry in ipairs(table.clone(listeners)) do if entry[1].Connected then entry[2](...) end end
            end,
        }
    end
    local function create(class)
        local native = rb.Instance.new(class)
        local data = {ClassName=class,AbsolutePosition=rb.Vector2.new(0,0),AbsoluteSize=rb.Vector2.new(600,560),Activated=signal(),MouseButton1Click=signal(),MouseButton1Up=signal(),FocusLost=signal(),InputBegan=signal(),InputChanged=signal(),InputEnded=signal(),ChildAdded=signal(),Destroying=signal(),signals={},native=native}
        if options.centeredButtons and class=="TextButton" then data.AnchorPoint=rb.Vector2.new(0.5,0.5) end
        local item = setmetatable({}, {
            __index=function(_,key)
                if data[key]~=nil then return data[key] end
                local ok,value=pcall(function()return native[key]end)
                if ok then return value end
                return nil
            end,
            __newindex=function(self,key,value)
                if server.uiWriteError and key=="Text" then error("fixture UI write error") end
                if key=="Parent" then
                    if value~=nil then
                        assert(type(value)=="table" and (value.native or value.fixtureParent),"Parent must be an Instance")
                        if server.deniedParents and server.deniedParents[value.Name] then error("fixture parent permission denied") end
                    end
                    native.Parent=type(value)=="table" and value.native or nil
                elseif key~="AbsolutePosition" and key~="AbsoluteSize" and key~="AbsoluteContentSize" and key~="destroyed" then
                    local ok,err=pcall(function()native[key]=value end)
                    assert(ok,"无效 Roblox 属性："..class.."."..key.." / "..tostring(err))
                end
                data[key]=value
                if key=="Parent" and type(value)=="table" and value.ChildAdded then
                    value.ChildAdded:Fire(self)
                end
            end,
        })
        data.CaptureFocus=function()counter.focusedKeyInput=true end
        data.MockSetLoaded=function(value)
            data.IsLoaded=value
            if data.signals.IsLoaded then data.signals.IsLoaded:Fire() end
        end
        data.GetPropertyChangedSignal=function(_,name)
            if not data.signals[name] then data.signals[name]=signal() end
            return data.signals[name]
        end
        data.Destroy=function(self)
            if self.destroyed then return end
            self.destroyed=true;self.Destroying:Fire()
            for _,child in ipairs(objects)do if child.Parent==self then child:Destroy()end end
            self.Parent=nil
        end
        table.insert(objects,item);return item
    end
    local function find(text)
        local fallback
        for _, item in ipairs(objects) do
            if not item.destroyed and item.Text and item.Text:find(text,1,true) then
                if item.ClassName=="TextButton" then return item end
                fallback=item
            end
        end
        return assert(fallback,"控件缺失："..text)
    end
    local taskShim = {wait=task.wait,cancel=task.cancel}
    local spawns = 0
    function taskShim.spawn(callback,...)
        spawns += 1
        local thread
        if options.starveWatchdog and process.env.HUB_TEST_STARVE_WATCHDOG=="1" and spawns==1 then
            thread=task.spawn(function(...)task.wait(2);callback(...)end,...)
        else thread=task.spawn(callback,...) end
        table.insert(threads,thread);return thread
    end
    local generation=0
    local playerGui = {Name="PlayerGui",ClassName="PlayerGui",fixtureParent=true}
    local player = {WaitForChild=function()
        counter.guiLookups+=1
        if server.guiUnavailable then error("fixture PlayerGui unavailable") end
        if server.guiDelay then task.wait(server.guiDelay) end
        return playerGui
    end}
    if not options.missingKick then
        function player:Kick(message)
            table.insert(counter.kicks,message)
            if options.kickFails then error("fixture Kick failure") end
        end
    end
    local userInput = {InputChanged=signal(),InputEnded=signal(),WindowFocusReleased=signal()}
    local services = {
        UserInputService=userInput,
        Players={LocalPlayer=player},
        HttpService={JSONEncode=function(_,v)return serde.encode("json",v)end,JSONDecode=function(_,v)return serde.decode("json",v)end,
            GenerateGUID=function()generation+=1;return string.format("00000000-0000-4000-8000-%012d",generation)end},
    }
    local environment = {
        Crypto=Crypto,CLIENT_KEY_ID=CLIENT_KEY_ID,CLIENT_PEPPER=CLIENT_PEPPER,
        Runtime=Runtime,API="https://TARGET",task=taskShim,counters=counter,
        DateTime={fromIsoDate=function(value)return {UnixTimestampMillis=datetime.fromIsoDate(value).unixTimestampMillis}end,
            now=function()counter.dateReads=(counter.dateReads or 0)+1;return {UnixTimestampMillis=server.nowMillis}end},
        game={GameId=1,PlaceId=2,GetService=function(_,name)return services[name]end},
        getgenv=function()return hubEnv end,gethwid=function()
            if options.hwidThrows then error("fixture HWID error") end
            return options.hwidValue~=nil and options.hwidValue or "fixture-device"
        end,
        identifyexecutor=function()return "fixture-executor" end,
        Instance={new=create},UDim2=rb.UDim2,UDim=rb.UDim,Vector2=rb.Vector2,Color3=rb.Color3,Enum=rb.Enum,
        warn=function(message)table.insert(counter.warnings,message)end,
    }
    if options.withHui then
        local huiContainer = {Name="HiddenGui",ClassName="Folder",fixtureParent=true}
        environment.gethui = function() counter.huiLookups = (counter.huiLookups or 0) + 1; if options.huiThrows then error("fixture gethui error") end;return options.huiInvalid and "invalid-parent" or huiContainer end
        environment.huiContainer = huiContainer
    end
    if options.withHidden then
        environment.get_hidden_gui=function()return {Name="SecondaryHiddenGui",ClassName="Folder",fixtureParent=true}end
    end
    if options.withCoreGui then
        local coreContainer = {Name="CoreGui",ClassName="CoreGui",fixtureParent=true}
        services.CoreGui = coreContainer
        environment.coreContainer = coreContainer
    end
    if options.withOpenBrowser then
        environment.openbrowser = function(url)
            if options.delayOpenBrowser then task.wait(options.delayOpenBrowser) end
            if options.openBrowserFails then error("fixture openbrowser failure") end
            if options.openBrowserReturnsFalse then return false end
            table.insert(counter.openedUrls, "openbrowser:" .. tostring(url))
        end
    end
    if options.withGuiService then
        services.GuiService = {
            OpenBrowserWindow = function(_, url)
                if options.guiServiceFails then error("fixture GuiService denied") end
                table.insert(counter.openedUrls, "GuiService:" .. tostring(url))
            end,
        }
    end
    if options.withLinkingService then
        services.LinkingService = {
            OpenUrl = function(_, url)
                if options.linkingServiceFails then error("fixture LinkingService denied") end
                table.insert(counter.openedUrls, "LinkingService:" .. tostring(url))
            end,
        }
    end
    if options.deniedBrowserMembers then
        local denied = setmetatable({}, {__index=function()error("fixture restricted browser member")end})
        services.GuiService = denied
        services.LinkingService = denied
    end
    if options.withClipboard then
        environment.setclipboard = function(value)
            if options.clipboardReturnsFalse then return false end
            table.insert(counter.copiedTexts, tostring(value))
        end
    end
    if options.httpGet then
        counter.httpGets = {}
        environment.game.HttpGet = function(_, url)
            table.insert(counter.httpGets, url)
            return options.httpGet(url)
        end
    end
    if options.alternateClipboard then
        environment.toclipboard = environment.setclipboard
        environment.setclipboard = true
    end
    if options.alternateHwid then environment.getexecutorhwid=environment.gethwid end
    if options.noHwid or options.alternateHwid then environment.gethwid=nil end
    local clockShift = 0
    local function serverNowSec()
        return math.floor(server.nowMillis / 1000) + math.floor(clockShift) + (server.serverTimeOffset or 0)
    end
    environment.os=table.clone(os)
    environment.os.clock=function()return os.clock()*(options.fastHeartbeats and 80 or 1)+clockShift end
    local entry={id="hall-7",gameId="demo",nameZh="授权检查",nameEn="Check",enabled=true,universal=false,lifecycle="managed",placeIds={2},universeIds={1},tags={},aliases={},scenario="授权连接 / 状态检查",shortDescription="不应显示这段简介"}
    if options.fallbackApi then environment.FALLBACK_API = options.fallbackApi end
    counter.urls = {}
    counter.requests = {}
    environment.request=function(args)
        table.insert(counter.urls, args.Url)
        table.insert(counter.requests, args)
        if options.transport then
            local response = options.transport(args)
            if response then return response end
        end
        if options.primaryNetworkDown and (not options.fallbackApi or args.Url:find(options.fallbackApi, 1, true) ~= 1) then
            return { StatusCode = 0, Body = "" }
        end
        if not args.Body then assert(args.Headers["Content-Type"]==nil,"空正文请求不声明 JSON") end
        local data, err, status
        local isLoadReq = false
        if args.Url:find("/ping",1,true) then
            counter.pings+=1
            data={service="rszh-hub",protocol=2,serverTime=serverNowSec()}
        elseif args.Url:find("/catalog",1,true) then
            counter.catalogs+=1
            if options.destroyDuringCatalog then
                for _,o in ipairs(objects)do if o.Name=="RSZH_Hub" and not o.destroyed then o:Destroy()end end
            end
            data={version="hall-fixture",scripts=options.catalog or {entry}}
            if not server.omitCatalogServerTime then data.serverTime=serverNowSec() end
        elseif args.Url:find("/recent-purchases",1,true) then
            counter.recentPurchases+=1
            if options.recentPurchasesError then
                err=options.recentPurchasesError; status=503
            else
                data={items=options.recentPurchases or {}, serverTime=serverNowSec()}
            end
        elseif args.Url:find("/heartbeat",1,true) then
            counter.heartbeats+=1;local networkFailure=server.networkHeartbeat;task.wait(server.delayHeartbeat)
            if networkFailure then err="NETWORK_ERROR";status=503
            else err=server.heartbeatError end
            local body=serde.decode("json",args.Body)
            data={sessionId=server.invalidHeartbeat and "another-session" or "fixture",sequence=body.sequence,remainingLeaseSeconds=300,kind=options.kind or "GAME",gameId=options.gameId or "demo",entitlementExpiresAt=options.expiresAt}
        elseif args.Url:find("/feedbacks",1,true) then
            counter.feedbackLoads+=1
            local snapshot=table.clone(feedbackState.selections)
            if options.delayFeedbackRead then task.wait(options.delayFeedbackRead) end
            err=server.feedbackReadError
            data={votes=snapshot}
        elseif args.Url:find("/feedback",1,true) then
            local id=args.Url:match("/api/hub/scripts/(hall%-%d+)/feedback$")
            local targetScript=nil
            for _,script in ipairs(options.catalog or {entry})do if script.id==id then targetScript=script end end
            assert(targetScript,"仅评价目录中存在的脚本")
            local body=serde.decode("json",args.Body)
            counter.feedbackPosts+=1
            table.insert(counter.feedbackVotes,{id=id,vote=body.vote})
            err=server.feedbackError
            if not err and (options.kind or "GAME")=="GAME" and (options.gameId or "demo")~=targetScript.gameId then
                err="HUB_GAME_NOT_GRANTED";status=403
            end
            if not err then
                local c=feedbackState.counts[id]
                if not c then
                    c={helpful=tonumber(targetScript.helpfulCount) or 0,unhelpful=tonumber(targetScript.unhelpfulCount) or 0}
                    feedbackState.counts[id]=c
                end
                local prev=feedbackState.selections[id]
                local nextSel=(body.vote=="HELPFUL" or body.vote=="UNHELPFUL") and body.vote or nil
                if prev=="HELPFUL" and nextSel~="HELPFUL" then c.helpful=math.max(0,c.helpful-1)
                elseif prev=="UNHELPFUL" and nextSel~="UNHELPFUL" then c.unhelpful=math.max(0,c.unhelpful-1) end
                if nextSel=="HELPFUL" and prev~="HELPFUL" then c.helpful+=1
                elseif nextSel=="UNHELPFUL" and prev~="UNHELPFUL" then c.unhelpful+=1 end
                feedbackState.selections[id]=nextSel
                data={id=id,helpfulCount=c.helpful,unhelpfulCount=c.unhelpful,selection=nextSel}
            end
        elseif args.Url:find("/load",1,true) then
            isLoadReq = true
            local id=args.Url:match("/api/hub/scripts/(hall%-%d+)/load$")
            local targetScript=nil
            for _,script in ipairs(options.catalog or {entry})do if script.id==id then targetScript=script end end
            assert(targetScript~=nil,"仅加载目录中存在的脚本")
            local body=serde.decode("json",args.Body)
            assert(type(body)=="table" and body.alg==Crypto.ALG,"Protocol v2 load 须声明加密算法")
            assert(type(body.nonce)=="string" and #body.nonce==32,"Protocol v2 load 须携带 32 位 nonce")
            assert(type(body.ts)=="number" and body.ts>0,"Protocol v2 load 须携带时间戳")
            assert(server.sessionClientNonce and server.sessionServerNonce,"load 前应已完成 v2 会话密钥协商")
            local encKey,macKey=Crypto.deriveSessionKeys(CLIENT_PEPPER,"fixture","HS1.fixture",server.sessionClientNonce,server.sessionServerNonce)
            local expectedLoadSig=Crypto.signLoad(macKey,id,"fixture",body.nonce,body.ts,body.alg)
            assert(body.sig==expectedLoadSig,"Protocol v2 load 请求签名不匹配")
            table.insert(counter.loadIds,id)
            counter.loads+=1;task.wait(server.delayLoad);err=server.loadError
            if not err and server.enforceClockSkew and math.abs(body.ts-serverNowSec())>120 then
                err="HUB_CLOCK_SKEW";status=401
            end
            if not err then
                server.scriptLoadCounts=server.scriptLoadCounts or {}
                local nextCount=(server.scriptLoadCounts[id] or tonumber(targetScript.loadCount) or 0)+1
                server.scriptLoadCounts[id]=nextCount
                local plainJson=serde.encode("json",{
                    id=server.tamperLoadId or id,
                    version=id.."-r1",
                    source=server.source,
                    loadCount=nextCount,
                    nonce=server.tamperLoadNonce or body.nonce,
                })
                local ivHex=string.format("%024x",counter.loads)
                local env=Crypto.encryptLoadPayload(encKey,macKey,id,"fixture",ivHex,plainJson)
                if server.tamperLoadTag then
                    env.tag=(env.tag:sub(1,1)=="0" and "1" or "0")..env.tag:sub(2)
                end
                data=env
            end
        elseif args.Method=="DELETE" then counter.deletes+=1;counter.logoutSawKicks=#counter.kicks;data=serde.null
        else
            local body=serde.decode("json",args.Body)
            assert(body.key==(options.expectedKey or "RSH_"..string.rep("a",43)),"仅发送夹具指定 Key")
            assert(body.clientKeyId==CLIENT_KEY_ID,"Protocol v2 登录须携带 clientKeyId")
            assert(type(body.clientNonce)=="string" and #body.clientNonce==32,"Protocol v2 登录须携带 32 位 clientNonce")
            assert(type(body.ts)=="number" and body.ts>0,"Protocol v2 登录须携带时间戳")
            local expectedLoginSig=Crypto.signLogin(CLIENT_PEPPER,body.clientKeyId,body.key,body.hwid,body.requestId,body.universeId,body.placeId,body.clientNonce,body.ts)
            assert(body.sig==expectedLoginSig,"Protocol v2 登录请求签名不匹配")
            counter.lastHwid=body.hwid
            counter.logins+=1;task.wait(server.delayLogin);err=server.loginError
            if server.loginNetworkOnce and counter.logins==1 then err="NETWORK_ERROR";status=503 end
            if not err and server.enforceClockSkew and math.abs(body.ts-serverNowSec())>300 then
                err="HUB_CLOCK_SKEW";status=401
            end
            if not err then
                local sNonce=string.format("%032x",counter.logins)
                server.sessionClientNonce=body.clientNonce
                server.sessionServerNonce=sNonce
                data={token="HS1.fixture",sessionId="fixture",remainingLeaseSeconds=server.lease,kind=options.kind or "GAME",gameId=options.gameId or "demo",entitlementExpiresAt=options.expiresAt,serverNonce=sNonce,serverTime=serverNowSec(),protocol=2}
            end
        end
        if err then return {StatusCode=status or 401,Body=serde.encode("json",{success=false,error={code=err}})} end
        local rawBody = serde.encode("json",{success=true,data=data})
        if isLoadReq then table.insert(counter.rawLoadBodies, rawBody) end
        return {StatusCode=200,Body=rawBody}
    end
    environment.loadstring=function(source)
        table.insert(counter.sources,source)
        local ok,fn=pcall(luau.load,source,{environment=environment})
        if not ok then return nil,fn end
        if options.endDuringCompile then
            for _,o in ipairs(objects)do if o.Text=="结束本局" and not o.destroyed then o.Activated:Fire()end end
        end
        if options.closeDuringCompile then
            for _,o in ipairs(objects)do if o.Name=="RSZH_Hub" and not o.destroyed then o:Destroy()end end
        end
        return fn
    end
    local client=luau.load(clientSource,{environment=environment})
    local f={counter=counter,server=server,env=hubEnv,objects=objects,find=find,client=client,inputService=userInput}
    function f.advanceClock(seconds) clockShift += seconds end
    function f.byName(name)
        for _,item in ipairs(objects) do if item.Name==name and not item.destroyed then return item end end
        error("对象缺失："..name)
    end
    function f.resize(width,height)
        f.byName("RSZH_Hub").AbsoluteSize=rb.Vector2.new(width/0.94,(height+40)/0.9)
        local viewport=f.byName("HubViewport")
        viewport.AbsoluteSize=rb.Vector2.new(width,height)
        viewport:GetPropertyChangedSignal("AbsoluteSize"):Fire()
    end
    function f.click(text)local target=find(text);assert(target.Visible~=false,"点击目标应可见");target.Activated:Fire()end
    function f.play()f.click("授权检查")end
    function f.close()
        local ok,button=pcall(find,"关闭界面")
        if ok then button.Activated:Fire() end
    end
    function f.finish()
        if f.owner and f.owner.alive then f.owner.focus();f.click("结束本局") end
    end
    function f.destroy()for _,o in ipairs(objects)do if o.Name=="RSZH_Hub" and not o.destroyed then o:Destroy()end end end
    counter.clearUI=f.destroy
    function f.cleanup()
        server.guiUnavailable=false;server.guiDelay=nil;server.uiWriteError=false;server.deniedParents=nil
        pcall(f.finish)
        if f.owner then assert(not f.owner.alive, "手动结束本局应终止控制器") end
        for _,thread in ipairs(threads)do if coroutine.status(thread)~="dead" then pcall(task.cancel,thread)end end
    end
    table.insert(fixtures,f)
    if options.missingKick or options.legacyHub then
        assert(not pcall(client),"缺少 Kick 或旧策略单例时不启动新脚本")
        assert(hubEnv.HUB_KEY==nil,"初始化被拒绝也清理外部 Key")
        return f
    end
    client();f.owner=hubEnv.__RSZH_HUB;assert(hubEnv.HUB_KEY==nil,"外部 Key 使用后清理")
    -- 默认夹具等待无延迟的自动登录；延迟用例保留真实竞态。
    if not options.noKey and server.delayLogin==0 and not options.destroyDuringCatalog then
        untilTrue(function()return f.byName("SessionStatus").Text~="正在校验授权…"end)
    end
    return f
end
local function check(name,callback)
    local ok,err=pcall(callback)
    for _,f in ipairs(fixtures)do
        local cleanOk,cleanError=pcall(f.cleanup)
        if not cleanOk then ok=false;err=cleanError end
    end
    fixtures={}
    if not ok then warn(name.."："..tostring(err));process.exit(1) end
    passed+=1
end

-- Optional scene export uses synthetic catalog data; no live API or real Key is read.
if process.env.HUB_UI_PREVIEW_DIR then
    check("导出三端布局预览",function()
        local sample={}
        local names={"资源收集助手","地图快捷导航","角色状态面板","画面与性能设置","采集路径标记","通用界面工具"}
        local descriptions={"资源采集 / 日常任务","地图探索 / 快捷导航","角色状态 / 任务追踪","画面调整 / 性能优化","路线标记 / 兴趣点","通用工具 / 界面管理"}
        for index,name in ipairs(names) do table.insert(sample,{id="hall-"..index,gameId="preview",nameZh=name,nameEn="Preview "..index,scenario=descriptions[index],shortDescription="不应显示简介",requiresKey=index%3==1,enabled=true,universal=index>3,game={id="preview",nameZh="游戏布局示例",nameEn="Game Preview"},placeIds=index<=3 and {2} or {},universeIds={},aliases={},tags={}}) end
        for i=1,4 do table.insert(sample,{id="hall-"..(i+10),gameId="other-"..i,nameZh="游戏工具"..i,nameEn="Other Script "..i,requiresKey=i%2==0,enabled=true,universal=false,game={id="other-"..i,nameZh="其他示例游戏"..i,nameEn="Other Game "..i},placeIds={100+i},universeIds={200+i},scenario="浏览预览 / 状态检查",aliases={},tags={}})end
        local cases={{"pc",1440,900,1040,720},{"tablet",1024,768,962,691},{"phone",844,390,793,311},{"landscape",667,375,627,297},{"pc-member",1440,900,1040,720,"MEMBER"},{"phone-member",844,390,793,311,"MEMBER"},{"phone-game",844,390,793,311,"GAME"}}
        table.insert(cases,{"pc-gallery",1440,900,1040,720,"MEMBER","gallery"})
        table.insert(cases,{"phone-gallery",844,390,793,311,"MEMBER","gallery"})
        local output=process.env.HUB_UI_PREVIEW_DIR
        fs.writeDir(output)
        for _,screen in ipairs(cases) do
            local f=fixture({catalog=sample,noKey=not screen[6],kind=screen[6],gameId="preview",expiresAt="2027-04-08T16:05:33.375Z"});f.resize(screen[4],screen[5])
            if screen[7]=="gallery" then f.byName("TabAllGames").Activated:Fire() end
            local nodes,ids={},{}
            for index,o in ipairs(f.objects) do ids[o]=index end
            local function dim(value)return value and {value.X.Scale,value.X.Offset,value.Y.Scale,value.Y.Offset} or nil end
            local function color(value)return value and {math.round(value.R*255),math.round(value.G*255),math.round(value.B*255)} or nil end
            for index,o in ipairs(f.objects) do
                if not o.destroyed then
                    local entry={id=index,parent=ids[o.Parent],class=o.ClassName,name=o.Name,text=o.Text,placeholder=o.PlaceholderText,
                        position=dim(o.Position),size=dim(o.Size),visible=o.Visible,background=color(o.BackgroundColor3),textColor=color(o.TextColor3),
                        backgroundTransparency=o.BackgroundTransparency,textTransparency=o.TextTransparency,textSize=o.TextSize,
                        font=o.Font and tostring(o.Font),align=o.TextXAlignment and tostring(o.TextXAlignment),vertical=o.TextYAlignment and tostring(o.TextYAlignment),
                        zIndex=o.ZIndex,order=o.LayoutOrder,scrolling=o.ScrollingEnabled,canvas=dim(o.CanvasSize),cellSize=dim(o.CellSize),cellPadding=dim(o.CellPadding),columns=o.FillDirectionMaxCells,
                        anchor=o.AnchorPoint and {o.AnchorPoint.X,o.AnchorPoint.Y},radius=o.CornerRadius and o.CornerRadius.Offset,stroke=color(o.Color),scale=o.Scale}
                    if o.Name=="HubViewport" then entry.size={0,screen[4],0,screen[5]} end
                    table.insert(nodes,entry)
                end
            end
            fs.writeFile(output.."/"..screen[1]..".json",serde.encode("json",{width=screen[2],height=screen[3],nodes=nodes}))
        end
    end)
end

check("独立容器可用时不等待 PlayerGui，且实际挂载到该容器",function()
    local f=fixture({withHui=true,withCoreGui=true,guiUnavailable=true})
    assert(f.byName("RSZH_Hub").Parent.Name=="HiddenGui")
    assert(f.counter.guiLookups==0 and f.counter.huiLookups==1)
end)
check("gethui 异常或挂载受限时逐级尝试第二隐藏容器和 PlayerGui",function()
    local a=fixture({withHui=true,huiThrows=true,withHidden=true,withCoreGui=true})
    assert(a.byName("RSZH_Hub").Parent.Name=="SecondaryHiddenGui")
    local b=fixture({withHui=true,huiInvalid=true,withCoreGui=true,deniedParents={CoreGui=true}})
    assert(b.byName("RSZH_Hub").Parent.Name=="PlayerGui")
    local c=fixture({withHui=true,withHidden=true,withCoreGui=true,deniedParents={HiddenGui=true,SecondaryHiddenGui=true}})
    assert(c.byName("RSZH_Hub").Parent.Name=="CoreGui")
end)
check("挂载完全失败时释放未挂载的 ScreenGui 并保留后台控制器",function()
    local f=fixture({withHui=true,withHidden=true,withCoreGui=true})
    f.destroy();f.server.deniedParents={HiddenGui=true,SecondaryHiddenGui=true,CoreGui=true,PlayerGui=true}
    f.client()
    assert(f.owner.alive and #f.counter.kicks==0)
    for _,o in ipairs(f.objects)do if o.ClassName=="ScreenGui" then assert(o.destroyed,"挂载失败不遗留空根界面")end end
    f.server.deniedParents=nil;f.owner.focus()
    assert(f.byName("RSZH_Hub").Parent.Name=="HiddenGui" and f.counter.logins==1)
end)
check("鼠标移出后的 Up 不执行动作，原生完整点击仍可用",function()
    local f=fixture()
    local stop=f.byName("EndSession")
    stop.InputBegan:Fire({UserInputType=rb.Enum.UserInputType.MouseButton1,Position=rb.Vector3.new(50,50,0)})
    stop.MouseButton1Up:Fire(900,900)
    assert(f.owner.alive and #f.counter.kicks==0)
    stop.MouseButton1Click:Fire();assert(#f.counter.kicks==1)
end)
check("原始触控释放仅接受同一手指，移出和返回滑动均不误触",function()
    local f=fixture()
    local card=f.byName("ScriptCard_hall-7")
    card.AbsolutePosition=rb.Vector2.new(0,0);card.AbsoluteSize=rb.Vector2.new(100,100)
    local a={UserInputType=rb.Enum.UserInputType.Touch,Position=rb.Vector3.new(50,50,0)}
    card.InputBegan:Fire(a)
    card.InputEnded:Fire({UserInputType=rb.Enum.UserInputType.Touch,Position=rb.Vector3.new(50,50,0)});task.wait(0.02)
    assert(f.counter.loads==0,"第二根手指结束不触发第一根手指")
    a.Position=rb.Vector3.new(130,50,0);card.InputChanged:Fire(a)
    a.Position=rb.Vector3.new(50,50,0);card.InputEnded:Fire(a);task.wait(0.02)
    assert(f.counter.loads==0,"滑出再返回不当成点击")
    local edge={UserInputType=rb.Enum.UserInputType.Touch,Position=rb.Vector3.new(98,50,0)}
    card.InputBegan:Fire(edge);edge.Position=rb.Vector3.new(102,50,0);card.InputEnded:Fire(edge);task.wait(0.02)
    assert(f.counter.loads==0,"轻微移动但释放在按钮外也不点击")
    local tap={UserInputType=rb.Enum.UserInputType.Touch,Position=rb.Vector3.new(50,50,0)}
    card.InputBegan:Fire(tap);tap.Position=rb.Vector3.new(53,51,0);card.InputEnded:Fire(tap)
    untilTrue(function()return f.counter.starts==1 end)
    assert(f.counter.loads==1)
end)
check("焦点丢失、视图隐藏、禁用或滚动后的触控释放不执行",function()
    for _,mode in ipairs({"focus","hidden","disabled","scroll"})do
        local f=fixture();local card=f.byName("ScriptCard_hall-7")
        local tap={UserInputType=rb.Enum.UserInputType.Touch,Position=rb.Vector3.new(50,50,0)}
        card.InputBegan:Fire(tap)
        if mode=="focus" then f.inputService.WindowFocusReleased:Fire()
        elseif mode=="hidden" then f.byName("HubWindow").Visible=false
        elseif mode=="disabled" then card.Active=false
        else f.byName("ScriptGrid").CanvasPosition=rb.Vector2.new(0,10)end
        card.InputEnded:Fire(tap);task.wait(0.02)
        assert(f.counter.loads==0 and #f.counter.kicks==0,mode)
    end
end)
check("卡密提示缺失时显示待同步且免卡密项目仍要求 Hub Key",function()
    local f=fixture({noKey=true})
    assert(f.byName("KeyBadge").Text=="卡密待同步")
    f.byName("ScriptCard_hall-7").Activated:Fire()
    assert(f.byName("AuthPrompt").Visible and f.counter.logins==0 and f.counter.loads==0)
    local free=fixture({noKey=true,catalog={{id="hall-7",gameId="demo",nameZh="免卡密夹具",nameEn="Keyless fixture",requiresKey=false,enabled=true,universal=false,placeIds={2},universeIds={1},aliases={},tags={}}}})
    assert(free.byName("KeyBadge").Text=="免Key")
    free.byName("ScriptCard_hall-7").Activated:Fire()
    assert(free.byName("AuthPrompt").Visible and free.counter.logins==0 and free.counter.loads==0)
end)

check("缺少真实 HWID 时不以执行器名称或账号替代设备校验",function()
    local f=fixture({noHwid=true})
    assert(f.counter.logins==0 and f.counter.loads==0 and #f.counter.kicks==0)
    assert(f.byName("SessionStatus").Text=="此运行环境缺少 HWID 接口")
    assert(f.env.HUB_KEY==nil and f.owner.alive)
end)
check("保留原 HWID 备选接口及原样请求值",function()
    local f=fixture({alternateHwid=true,hwidValue=" fixture-device "})
    assert(f.counter.logins==1 and f.counter.lastHwid==" fixture-device ")
    assert(f.counter.loads==0 and #f.counter.kicks==0)
end)
check("异常或越界 HWID 不请求登录且不误踢",function()
    for _,options in ipairs({{hwidThrows=true},{hwidValue=""},{hwidValue=7},{hwidValue=string.rep("a",513)}}) do
        local f=fixture(options)
        assert(f.counter.logins==0 and f.counter.loads==0 and #f.counter.kicks==0)
        assert(f.byName("SessionStatus").Text=="设备标识无效，请检查运行环境")
    end
end)
check("按下触屏或鼠标不加载脚本，释放兼容事件只执行一次",function()
    local f=fixture()
    local card=f.byName("ScriptCard_hall-7")
    card.InputBegan:Fire({UserInputType=rb.Enum.UserInputType.Touch})
    card.InputBegan:Fire({UserInputType=rb.Enum.UserInputType.MouseButton1})
    task.wait(0.18)
    assert(f.counter.loads==0 and f.counter.starts==0,"按下与滑动不视为点击")
    card.MouseButton1Click:Fire();card.Activated:Fire()
    untilTrue(function()return f.counter.starts==1 end)
    assert(f.counter.loads==1 and f.counter.logins==1)
end)
check("校验与结束按钮仅在释放事件触发且兼容事件去重",function()
    local f=fixture({noKey=true})
    f.byName("KeyInput").Text="RSH_"..string.rep("a",43)
    local validate,stop=f.byName("ValidateKey"),f.byName("EndSession")
    validate.InputBegan:Fire({UserInputType=rb.Enum.UserInputType.Touch})
    stop.InputBegan:Fire({UserInputType=rb.Enum.UserInputType.MouseButton1})
    task.wait(0.18)
    assert(f.counter.logins==0 and #f.counter.kicks==0 and f.owner.alive)
    validate.Activated:Fire();validate.MouseButton1Click:Fire()
    untilTrue(function()return f.counter.logins==1 end)
    assert(f.counter.loads==0)
    stop.MouseButton1Click:Fire();stop.Activated:Fire()
    assert(#f.counter.kicks==1 and not f.owner.alive)
end)
check("回车显式校验 Key 而普通失焦不校验不加载",function()
    local f=fixture({noKey=true})
    local input=f.byName("KeyInput")
    input.Text="RSH_"..string.rep("a",43)
    input.FocusLost:Fire(false);task.wait(0.03)
    assert(f.counter.logins==0)
    input.FocusLost:Fire(true)
    untilTrue(function()return f.counter.logins==1 end)
    assert(f.counter.loads==0 and #f.counter.kicks==0)
end)
check("重跑入口只恢复现有控制器而不尝试局部热更新",function()
    local f=fixture()
    f.owner.uiVersion="old-fixture"
    f.owner.closeView=function()error("不应主动关闭现有控制器界面")end
    local owner=f.owner
    f.client()
    assert(f.env.__RSZH_HUB==owner and f.counter.logins==1 and f.counter.loads==0)
end)
check("重复导航销毁的卡片不会响应残留事件",function()
    local f=fixture()
    local old=f.byName("ScriptCard_hall-7")
    f.byName("TabAllGames").Activated:Fire()
    f.byName("GameNav_current").Activated:Fire()
    assert(old.destroyed and old.Parent==nil)
    old.Activated:Fire();old.MouseButton1Click:Fire();task.wait(0.03)
    assert(f.counter.loads==0 and f.counter.starts==0)
end)
check("未校验授权错误可显示两行且各控件不重叠",function()
    local f=fixture({noHwid=true})
    for _,size in ipairs({{700,340},{793,311},{627,297},{1040,720}}) do
        f.resize(size[1],size[2])
        local status,input,button=f.byName("SessionStatus"),f.byName("KeyInput"),f.byName("ValidateKey")
        assert(status.Size.Y.Offset>=28,"紧凑模式保留两行状态空间")
        assert(status.Position.Y.Offset+status.Size.Y.Offset<=input.Position.Y.Offset)
        assert(input.Position.Y.Offset+input.Size.Y.Offset<=button.Position.Y.Offset)
        assert(button.Position.Y.Offset+button.Size.Y.Offset<=f.byName("Authorization").Size.Y.Offset)
        local auth,window=f.byName("Authorization"),f.byName("HubWindow")
        assert(auth.Position.Y.Offset+auth.Size.Y.Offset<=window.Size.Y.Offset)
    end
end)

check("登录浏览心跳恢复都不预取正文，仅显式点击时按需加载并支持再次点击",function()
    local f=fixture({kind="MEMBER"})
    assert(f.counter.logins==1 and f.counter.loads==0 and #f.counter.sources==0 and f.counter.starts==0)
    f.resize(793,311);f.click("收起");f.byName("ToggleHub").Activated:Fire()
    f.close();f.client();untilTrue(function()return f.counter.heartbeats>=1 end)
    assert(f.counter.loads==0 and #f.counter.sources==0 and f.counter.starts==0)
    f.play();untilTrue(function()return f.counter.starts==1 end)
    assert(f.counter.loads==1 and f.counter.sources[1]==originalSource)
    f.play();untilTrue(function()return f.counter.starts==2 end)
    assert(f.counter.loads==2 and f.counter.starts==2)
end)
check("脚本正在加载时并发连点只执行一次，加载完成后允许再次点击",function()
    local f=fixture({delayLoad=0.15})
    f.play();f.play()
    untilTrue(function()return f.counter.starts==1 end)
    assert(f.counter.loads==1 and f.counter.starts==1)
    f.play();untilTrue(function()return f.counter.starts==2 end)
    assert(f.counter.loads==2 and f.counter.starts==2)
end)
check("外部 Key 自动校验且不自动启动脚本",function()
    local f=fixture()
    untilTrue(function()return f.counter.logins==1 and f.byName("SessionStatus").Text:find("授权有效",1,true)end)
    assert(f.counter.loads==0 and f.counter.starts==0 and f.env.HUB_KEY==nil)
    assert(f.byName("KeyInput").Text=="","完整 Key 不回填到界面")
    assert(not f.byName("KeyInput").Visible and not f.byName("ValidateKey").Visible)
    f.play();untilTrue(function()return f.counter.starts==1 end)
end)
check("未登录卡片弹窗包含购买与去输入双按钮且不隐式提交输入的 Key",function()
    local f=fixture({noKey=true})
    assert(f.byName("KeyInput").ClipsDescendants and f.byName("KeyInput").TextTruncate==rb.Enum.TextTruncate.AtEnd,"Key 输入框应裁剪并省略溢出文本")
    f.play()
    assert(f.byName("AuthPromptOverlay").Visible and f.byName("AuthPromptTitle").Text=="请先校验 Key")
    assert(not pcall(f.byName,"AuthPromptLater"),"弹窗不含废弃的稍后再说按钮")
    assert(f.counter.logins==0 and f.counter.loads==0 and #f.counter.kicks==0)
    assert(f.byName("AuthPromptOverlay").Modal and f.byName("AuthPromptOverlay").ZIndex>f.byName("DragHandle").ZIndex)
    for _,size in ipairs({{627,297},{1040,720}})do
        f.resize(size[1],size[2])
        local prompt,window=f.byName("AuthPrompt"),f.byName("HubWindow")
        assert(prompt.Size.X.Offset<=window.Size.X.Offset and prompt.Size.Y.Offset<=window.Size.Y.Offset)
        local buyBtn,valBtn=f.byName("AuthPromptBuy"),f.byName("AuthPromptValidate")
        assert(buyBtn.Size.Y.Offset>=44 and valBtn.Size.Y.Offset>=44)
        assert(buyBtn.Position.X.Offset+buyBtn.Size.X.Offset+8<=valBtn.Position.X.Offset)
        assert(valBtn.Position.X.Offset+valBtn.Size.X.Offset<=prompt.Size.X.Offset-20)
    end
    f.byName("AuthPromptValidate").Activated:Fire();assert(not f.byName("AuthPromptOverlay").Visible)
    f.byName("KeyInput").Text="RSH_"..string.rep("a",43);f.play()
    assert(f.counter.logins==0 and f.counter.loads==0,"输入了 Key 仍需明确校验")
    f.byName("AuthPromptValidate").Activated:Fire()
    assert(not f.byName("AuthPromptOverlay").Visible and f.counter.focusedKeyInput)
    f.click("校验 Key");untilTrue(function()return f.byName("SessionStatus").Text:find("授权有效",1,true)end)
    f.play();untilTrue(function()return f.counter.starts==1 end)
end)
check("无 Key 打开后重跑带 Key 入口会提交到现有控制器",function()
    local key="RSH_"..string.rep("b",43)
    local f=fixture({noKey=true,expectedKey=key})
    f.close();f.env.HUB_KEY="  "..key.."  ";f.client()
    untilTrue(function()return f.byName("SessionStatus").Text:find("授权有效",1,true)end)
    assert(f.env.__RSZH_HUB==f.owner and f.env.HUB_KEY==nil)
    assert(f.counter.logins==1 and f.counter.catalogs==1 and f.counter.loads==0)
    f.env.HUB_KEY=key;f.client();task.wait(0.03)
    assert(f.counter.logins==1,"有效会话不因重跑入口重复登录")
end)
check("自动校验期间点击卡片只提示等待，成功后关闭提示",function()
    local f=fixture({delayLogin=0.2})
    f.play();assert(f.byName("AuthPromptOverlay").Visible)
    assert(f.byName("AuthPromptTitle").Text=="正在校验 Key")
    f.env.HUB_KEY="RSH_"..string.rep("a",43);f.client()
    untilTrue(function()return f.byName("SessionStatus").Text:find("授权有效",1,true)end)
    assert(not f.byName("AuthPromptOverlay").Visible and f.counter.logins==1 and f.counter.loads==0)
end)
check("外部 Key 校验失败后可手动重试，不因失败误踢",function()
    local f=fixture({loginError="HUB_KEY_INVALID"})
    assert(f.byName("SessionStatus").Text:find("Key 无效",1,true) and #f.counter.kicks==0)
    f.play();assert(f.byName("AuthPromptOverlay").Visible and f.counter.loads==0)
    f.byName("AuthPromptValidate").Activated:Fire()
    f.server.loginError=nil;f.byName("KeyInput").Text="RSH_"..string.rep("a",43)
    f.click("校验 Key");untilTrue(function()return f.byName("SessionStatus").Text:find("授权有效",1,true)end)
    assert(f.counter.logins==2 and f.counter.loads==0 and f.env.HUB_KEY==nil)
end)
check("空白和非字符串外部 Key 不自动登录",function()
    for _,key in ipairs({"  ",123})do
        local f=fixture({externalKey=key});f.play()
        assert(f.counter.logins==0 and f.counter.loads==0 and f.env.HUB_KEY==nil)
        assert(f.byName("AuthPromptOverlay").Visible)
    end
end)
check("等待弹窗在登录失败后关闭并展示真实失败状态",function()
    local f=fixture({delayLogin=0.2,loginError="HUB_KEY_INVALID"})
    f.play();assert(f.byName("AuthPromptOverlay").Visible)
    untilTrue(function()return f.byName("SessionStatus").Text:find("Key 无效",1,true)end)
    assert(not f.byName("AuthPromptOverlay").Visible and #f.counter.kicks==0 and f.counter.loads==0)
end)
check("旧版本单例不静默丢弃重新传入的 Key",function()
    local f=fixture({noKey=true});f.owner.submitKey=nil
    f.env.HUB_KEY="RSH_"..string.rep("a",43);f.client()
    assert(f.counter.logins==0 and #f.counter.warnings==1)
    assert(f.counter.warnings[1]:find("重新进入游戏",1,true) and f.env.HUB_KEY==nil)
end)
check("授权卡片分状态展示，恢复后保留格式化权益",function()
    local f=fixture({kind="MEMBER",expiresAt="2027-04-08T16:05:33.375Z"})
    local accent=rb.Color3.fromRGB(240,100,75)
    assert(f.byName("AuthBadge").Text=="已校验" and f.byName("EntitlementKind").Text=="👑 全游戏会员 VIP")
    assert(f.byName("EntitlementKind").TextColor3==accent)
    assert(f.byName("ExpiryValue").Text=="剩余 5 分钟")
    assert(f.byName("ExpiryLabel").Text=="剩余有效期")
    assert(f.byName("ExpiryDateLabel").Text=="到期时间" and f.byName("ExpiryDateValue").Text=="2027-04-09 00:05")
    assert(not f.byName("KeyInput").Visible and not f.byName("ValidateKey").Visible and not f.byName("SessionStatus").Visible)
    f.destroy();f.client()
    assert(f.byName("ExpiryValue").Text=="剩余 5 分钟" and f.byName("ExpiryDateValue").Text=="2027-04-09 00:05" and f.counter.logins==1)
    assert(f.byName("EntitlementKind").Visible and not f.byName("KeyInput").Visible)
    local empty=fixture({noKey=true})
    assert(empty.byName("AuthBadge").Text=="未校验" and empty.byName("KeyInput").Visible)
    assert(not empty.byName("ExpiryValue").Visible and not empty.byName("ExpiryDateValue").Visible and not empty.byName("EntitlementKind").Visible)
    local busy=fixture({delayLogin=0.2})
    assert(busy.byName("AuthBadge").Text=="校验中" and not busy.byName("ValidateKey").Active and not busy.byName("KeyInput").TextEditable)
    untilTrue(function()return busy.byName("AuthBadge").Text=="已校验"end)
end)
check("后续心跳更新权益日期，不重复登录或影响租约",function()
    local options={kind="MEMBER",expiresAt="2027-04-08T16:05:33.375Z",fastHeartbeats=true}
    local f=fixture(options)
    options.expiresAt="2027-05-01T00:00:00.000Z"
    untilTrue(function()return f.byName("ExpiryValue").Text=="剩余 22 天"end)
    assert(f.byName("ExpiryDateValue").Text=="2027-05-01 08:00")
    assert(f.counter.logins==1 and f.counter.loads==0 and #f.counter.kicks==0)
end)
check("长期会员和单游戏到期展示不改变后台截止时间",function()
    local member=fixture({kind="MEMBER"})
    assert(member.byName("ExpiryValue").Text=="长期有效" and member.byName("ExpiryDateValue").Text=="长期有效")
    local game=fixture({expiresAt="2027-04-10T16:00:00.000Z"})
    assert(game.byName("EntitlementKind").Text=="🎮 单游戏 · 30 天" and game.byName("ExpiryValue").Text=="剩余 2 天" and game.byName("ExpiryDateValue").Text=="2027-04-11 00:00")
end)
local universalCatalog={
    {id="hall-7",gameId="demo",nameZh="授权检查",nameEn="Current",enabled=true,universal=false,placeIds={2},universeIds={1},tags={},aliases={},scenario="当前场景"},
    {id="hall-9",gameId="common",nameZh="通用工具",nameEn="Common",enabled=true,universal=true,placeIds={},universeIds={},tags={},aliases={},scenario="通用场景"},
}
check("全游戏会员手动加载通用脚本，并支持同局叠加加载其他脚本",function()
    local f=fixture({kind="MEMBER",catalog=universalCatalog})
    assert(f.counter.loads==0,"登录不自动执行通用脚本")
    f.byName("ScriptCard_hall-9").Activated:Fire();untilTrue(function()return f.counter.starts==1 end)
    assert(f.counter.loadIds[1]=="hall-9" and f.byName("ScriptCard_hall-9").Parent.Name=="UniversalCards")
    local function action(id)
        for _,o in ipairs(f.objects)do if not o.destroyed and o.Name=="CardAction" and o.Parent.Name=="ScriptCard_"..id then return o.Text end end
    end
    assert(action("hall-9")=="运行中 · 再次加载" and action("hall-7")=="▶ 点击加载")
    f.play();untilTrue(function()return f.counter.starts==2 end)
    assert(f.counter.loads==2 and f.counter.loadIds[2]=="hall-7")
    assert(action("hall-9")=="运行中 · 再次加载" and action("hall-7")=="运行中 · 再次加载")
    f.destroy();f.client();assert(action("hall-9")=="运行中 · 再次加载" and action("hall-7")=="运行中 · 再次加载" and f.counter.loads==2)
end)
check("单游戏 Key 的通用项目仍按 gameId 判断，不扩大权益",function()
    local f=fixture({catalog=universalCatalog,withClipboard=true})
    f.byName("ScriptCard_hall-9").Activated:Fire();task.wait(0.03)
    assert(f.counter.loads==0 and #f.counter.kicks==0 and f.find("此 Key 未包含"))
    assert(f.byName("AuthPromptOverlay").Visible)
    local buy = f.byName("AuthPromptBuy")
    assert(buy and buy.ClassName=="TextButton")
    buy.Activated:Fire()
    assert(f.counter.copiedTexts[#f.counter.copiedTexts]=="https://www.zldelf.cloud/store")
    local matching=fixture({catalog=universalCatalog,gameId="common"})
    matching.byName("ScriptCard_hall-9").Activated:Fire();untilTrue(function()return matching.counter.starts==1 end)
    assert(matching.counter.loadIds[1]=="hall-9")
end)
check("通用区未校验同样弹窗且不触发请求",function()
    local f=fixture({catalog=universalCatalog,noKey=true})
    f.byName("ScriptCard_hall-9").Activated:Fire()
    assert(f.byName("AuthPromptOverlay").Visible and f.counter.logins==0 and f.counter.loads==0)
end)
check("没有当前游戏时仍可展示并加载通用脚本",function()
    local f=fixture({catalog={universalCatalog[2]},kind="MEMBER"})
    assert(f.byName("CurrentEmpty").Visible and not f.byName("UniversalEmpty").Visible)
    f.byName("ScriptCard_hall-9").Activated:Fire();untilTrue(function()return f.counter.starts==1 end)
end)
for _,mode in ipairs({"close","destroy","collapse"})do
    for _,code in ipairs({"HUB_SESSION_REPLACED","HUB_VIP_REQUIRED","HUB_LICENSE_EXPIRED"})do
        check("不运行脚本时 UI "..mode.." 后仍结束失效授权 "..code,function()
            local f=fixture()
            if mode=="close" then f.close()elseif mode=="destroy" then f.destroy()else f.click("收起")end
            f.server.heartbeatError=code
            untilTrue(function()return #f.counter.kicks==1 end)
            assert(f.counter.starts==0 and #f.counter.kicks==1 and not f.owner.alive)
        end)
    end
end
check("界面刷新异常只关闭视图，不中止后台授权心跳",function()
    local f=fixture({fastHeartbeats=true})
    f.server.uiWriteError=true
    untilTrue(function()return #f.counter.warnings==1 end)
    untilTrue(function()return f.counter.heartbeats>=2 end)
    assert(f.owner.alive and #f.counter.kicks==0 and f.counter.deletes==0)
    f.server.uiWriteError=false;f.client()
    assert(f.byName("AuthBadge").Text=="已校验" and f.counter.logins==1)
end)
check("剩余时间随 UI 计时刷新，壁钟变化不改租约或结束本局",function()
    local f=fixture({expiresAt="2027-04-08T16:02:00Z"})
    assert(f.byName("ExpiryValue").Text=="剩余 2 分钟")
    f.server.nowMillis+=75000
    untilTrue(function()return f.byName("ExpiryValue").Text=="剩余不足 1 分钟"end)
    f.server.nowMillis+=60000
    untilTrue(function()return f.byName("ExpiryValue").Text=="已到期"end)
    assert(#f.counter.kicks==0 and f.owner.alive,"展示时间不代替服务端和单调时钟授权判断")
    f.close();local reads=f.counter.dateReads;task.wait(1.1)
    assert(f.counter.dateReads==reads,"关闭界面后 UI 计时器释放")
    f.client();assert(f.byName("ExpiryValue").Text=="已到期" and f.counter.logins==1)
end)
check("无效日期只提示待同步，不影响授权和脚本加载",function()
    local f=fixture({expiresAt="invalid"})
    assert(f.byName("ExpiryValue").Text=="时间待同步" and f.byName("AuthBadge").Text=="已校验")
    f.play();untilTrue(function()return f.counter.starts==1 end)
end)
check("当前游戏头部使用独立中英文资料和原生图标",function()
    local entry={id="hall-7",gameId="demo",nameZh="授权检查",nameEn="Script",enabled=true,placeIds={2},universeIds={1},scenario="场景",aliases={"不应作为游戏名"},tags={},
        game={id="demo",nameZh="中文游戏",nameEn="English Game",imageUrl="https://tr.rbxcdn.com/icon.png"}}
    local f=fixture({catalog={entry}})
    assert(f.byName("LibraryTitle").Text=="中文游戏" and f.byName("CurrentGameNameEn").Text=="English Game")
    assert(f.byName("CurrentGameImage").Image=="rbxthumb://type=GameIcon&id=1&w=150&h=150")
    assert(f.byName("CurrentGamePlaceholder").Visible,"图片加载前保留占位")
    f.byName("CurrentGameImage").MockSetLoaded(true)
    assert(not f.byName("CurrentGamePlaceholder").Visible,"图像就绪后隐藏占位")
    for _,screen in ipairs({{1040,720},{793,311},{627,297}})do
        f.resize(screen[1],screen[2])
        local image,title,en,status,list=f.byName("CurrentGameImage"),f.byName("LibraryTitle"),f.byName("CurrentGameNameEn"),f.byName("OperationStatus"),f.byName("ScriptGrid")
        assert(image.Position.X.Offset+image.Size.X.Offset<title.Position.X.Offset)
        assert(title.Position.X.Offset+title.Size.X.Offset<=f.byName("ScriptCount").Position.X.Offset)
        assert(en.Position.Y.Offset+en.Size.Y.Offset<=status.Position.Y.Offset and status.Position.Y.Offset+status.Size.Y.Offset<list.Position.Y.Offset)
    end
    f.destroy();f.client();assert(f.byName("LibraryTitle").Text=="中文游戏" and f.counter.catalogs==1)
end)
check("旧目录和未配置游戏名不从脚本标题或通用项猜测",function()
    local f=fixture()
    assert(f.byName("LibraryTitle").Text=="当前游戏" and f.byName("CurrentGameNameEn").Text=="游戏资料待同步")
    assert(f.counter.catalogs==1 and f.counter.loads==0)
end)
check("按钮中心锚点的偏移回归",function()
    local f=fixture({centeredButtons=true})
    for _,size in ipairs({{700,340},{793,351},{1040,720}})do
        f.resize(size[1],size[2])
        for _,name in ipairs({"ValidateKey","CloseView","CollapseView","EndSession","BuyScripts"})do
            local item=f.byName(name)
            assert(item.AnchorPoint==rb.Vector2.new(0,0),"位置按左上角计算，必须显式重置锚点："..name)
        end
    end
end)
check("原样执行、分区布局、关闭与单实例恢复",function()
    local f=fixture();local panel=f.byName("HubWindow")
    f.resize(640,320)
    assert(not panel.ScrollingEnabled and f.byName("ScriptGrid").ScrollingEnabled)
    assert(not pcall(f.byName,"ScriptSearch") and not pcall(f.byName,"AllScripts") and not pcall(f.byName,"AvailableScripts"))
    f.play();untilTrue(function()return f.counter.starts==1 end)
    assert(f.counter.sources[1]==originalSource,"正文逐字执行，不注入代码")
    f.play();untilTrue(function()return f.counter.starts==2 end)
    assert(f.counter.loads==2)
    f.click("收起");assert(f.byName("ToggleHub").Visible and not panel.Visible);f.env.HUB_KEY="RSH_"..string.rep("b",43)
    f.client();assert(f.byName("HubWindow").Visible and not f.byName("ToggleHub").Visible and f.counter.logins==1 and f.env.HUB_KEY==nil)
    f.close()
    assert(#f.counter.kicks==0 and f.counter.deletes==0 and f.owner.alive and f.env.__RSZH_HUB==f.owner)
    f.client();assert(f.find("运行中") and f.counter.guiLookups==2)
    assert(f.counter.logins==1 and f.counter.loads==2 and f.counter.starts==2 and f.counter.catalogs==1)
    f.finish();untilTrue(function()return f.counter.deletes==1 end)
    assert(#f.counter.kicks==1 and f.counter.cleanups==0,"返回函数不当作卸载契约")
    assert(not f.env.__RSZH_HUB)
end)
check("PC、平板、手机及横屏布局与触控区域",function()
    local f=fixture()
    for _,size in ipairs({{1040,720,3},{962,691,3},{793,351,3},{627,337,3},{640,300,3}}) do
        f.resize(size[1],size[2])
        local layout=Runtime.layout(size[1],size[2],1)
        local window,list,grid=f.byName("HubWindow"),f.byName("ScriptGrid"),f.byName("CurrentCardLayout")
        assert(grid.ClassName=="UIGridLayout" and grid.FillDirectionMaxCells==size[3])
        local heading,collapse,close=f.byName("Heading"),f.byName("CollapseView"),f.byName("CloseView")
        assert(heading.Position.X.Offset+heading.Size.X.Offset<=collapse.Position.X.Offset)
        assert(collapse.Position.X.Offset+collapse.Size.X.Offset<=close.Position.X.Offset)
        assert(not f.byName("ToggleHub").Visible,"展开时浮动恢复按钮不遮挡内容")
        assert(not window.ScrollingEnabled and list.ScrollingEnabled,"仅卡片区域滚动")
        assert(window.Size.X.Offset>window.Size.Y.Offset and grid.FillDirectionMaxCells==3,"始终使用横版三列")
        assert(window.Size.X.Offset*layout.scale<=size[1]+0.01 and window.Size.Y.Offset*layout.scale<=size[2]+0.01,"小屏整体缩放后位于视口内")
        assert(grid.CellSize.X.Offset>0 and grid.CellSize.Y.Offset==layout.cardHeight)
        local stop=f.byName("EndSession")
        assert(list.Position.Y.Offset+list.Size.Y.Offset<=stop.Position.Y.Offset or list.Position.X.Offset>=stop.Position.X.Offset+stop.Size.X.Offset,"卡片不覆盖结束按钮")
        for _,name in ipairs({"ValidateKey","CloseView","CollapseView","EndSession","BuyScripts","ToggleHub","TabCurrentGame","TabAllGames","GameSearchInput"}) do
            assert(f.byName(name).Size.Y.Offset>=44,"触控目标至少44px："..name)
        end
        local auth,buy=f.byName("Authorization"),f.byName("BuyScripts")
        assert(auth.Position.Y.Offset+auth.Size.Y.Offset+8<=buy.Position.Y.Offset,"购买按钮与授权卡片保持间距")
        assert(buy.Position.Y.Offset+buy.Size.Y.Offset<=stop.Position.Y.Offset or buy.Position.X.Offset+buy.Size.X.Offset<=stop.Position.X.Offset,"购买按钮与结束本局按钮不重叠")
        assert(buy.Position.X.Offset+buy.Size.X.Offset<=list.Position.X.Offset,"购买按钮仅位于左侧栏，不侵入主列表")
        local footer=f.byName("EndSession")
        local bottom=footer.Position.Y.Offset+footer.Size.Y.Offset
        assert(bottom<=layout.height)
    end
    assert(f.byName("Scenario").Text=="授权连接 / 状态检查")
    assert(f.byName("Scenario").RichText==false)
end)
check("真实属性与缩放锚点几何检查",function()
    local f=fixture({centeredButtons=true})
    for _,size in ipairs({{700,340},{793,351},{1040,720}})do
        f.resize(size[1],size[2])
        local function rect(name)
            local o=f.byName(name)
            local x=o.Position.X.Offset-o.AnchorPoint.X*o.Size.X.Offset
            local y=o.Position.Y.Offset-o.AnchorPoint.Y*o.Size.Y.Offset
            return {x=x,y=y,w=o.Size.X.Offset,h=o.Size.Y.Offset}
        end
        local function apart(a,b)return a.x+a.w<=b.x or b.x+b.w<=a.x or a.y+a.h<=b.y or b.y+b.h<=a.y end
        assert(apart(rect("CollapseView"),rect("CloseView")),"收起和关闭不重叠")
        assert(apart(rect("AuthTitle"),rect("AuthBadge")),"授权标题与状态不重叠")
        assert(apart(rect("KeyInput"),rect("ValidateKey")),"Key 输入与按钮不重叠")
        assert(f.byName("ValidateKey").Style==rb.Enum.ButtonStyle.Custom)
        assert(f.byName("HubWindow").ClassName=="Frame")
        assert(f.byName("RSZH_Hub").DisplayOrder==10000,"Hub 高于普通游戏背包界面")
        assert(f.byName("DragHandle").Position.X.Offset+f.byName("DragHandle").Size.X.Offset<=rect("CollapseView").x,"拖动区域不覆盖操作按钮")
    end
    assert(not pcall(f.byName,"ShortDescription"),"卡片不再创建简介控件")
end)
check("鼠标拖动、触控独占与窗口边界",function()
    local f=fixture({noKey=true});f.resize(1040,720)
    f.byName("RSZH_Hub").AbsoluteSize=rb.Vector2.new(1440,900)
    local handle=f.byName("DragHandle")
    local mouse={UserInputType=rb.Enum.UserInputType.MouseButton1,Position=rb.Vector3.new(100,100,0)}
    handle.InputBegan:Fire(mouse)
    f.inputService.InputChanged:Fire({UserInputType=rb.Enum.UserInputType.MouseMovement,Position=rb.Vector3.new(160,130,0)})
    local host=f.byName("HubViewport")
    assert(host.Position.X.Offset==60 and host.Position.Y.Offset==10)
    f.inputService.InputEnded:Fire(mouse)
    f.inputService.InputChanged:Fire({UserInputType=rb.Enum.UserInputType.MouseMovement,Position=rb.Vector3.new(200,200,0)})
    assert(host.Position.X.Offset==60)
    local touch={UserInputType=rb.Enum.UserInputType.Touch,Position=rb.Vector3.new(100,100,0)}
    handle.InputBegan:Fire(touch)
    f.inputService.InputChanged:Fire({UserInputType=rb.Enum.UserInputType.Touch,Position=rb.Vector3.new(500,500,0)})
    assert(host.Position.X.Offset==60,"其他手指不接管拖动")
    touch.Position=rb.Vector3.new(5000,5000,0);f.inputService.InputChanged:Fire(touch)
    assert(host.Position.X.Offset==192 and host.Position.Y.Offset==42,"不移出屏幕")
    f.inputService.WindowFocusReleased:Fire()
    touch.Position=rb.Vector3.new(0,0,0);f.inputService.InputChanged:Fire(touch)
    assert(host.Position.X.Offset==192)
    f.close();f.inputService.InputChanged:Fire(touch)
    assert(f.counter.logins==0 and #f.counter.kicks==0,"拖动和关闭 UI 不影响授权")
end)
check("卡片填充控件不叠加默认边框",function()
    local f=fixture({noKey=true})
    for _,name in ipairs({"CardAction","KeyBadge","GameMatchBadge","VoteHelpful","VoteUnhelpful"}) do
        local item=f.byName(name)
        assert(item.BackgroundTransparency==0)
        assert(item.BorderSizePixel==0,"自定义圆角控件应移除原生边框："..name)
    end
end)
check("三端紧凑与标准卡片字段和加载区域不重叠",function()
    local scripts={
        {id="hall-7",gameId="demo",nameZh=string.rep("长标题",12),nameEn="Long title",enabled=true,requiresKey=true,placeIds={2},universeIds={},tags={},aliases={},scenario="场景字段",helpfulCount=12,unhelpfulCount=2},
        {id="hall-9",gameId="common",nameZh="通用工具",nameEn="Common",enabled=true,universal=true,requiresKey=false,placeIds={},universeIds={},tags={},aliases={},scenario="通用场景",helpfulCount=1,unhelpfulCount=4},
    }
    local f=fixture({catalog=scripts,noKey=true})
    for _,size in ipairs({{1040,720},{962,691},{900,580},{900,579},{899,629},{793,311},{627,297},{640,300}})do
        f.resize(size[1],size[2])
        local cell=f.byName("CurrentCardLayout").CellSize
        local title,scenario,count,action=f.byName("ScriptName"),f.byName("Scenario"),f.byName("LoadCount"),f.byName("CardAction")
        local vh,vu,divider=f.byName("VoteHelpful"),f.byName("VoteUnhelpful"),f.byName("CardDivider")
        assert(title.Position.Y.Offset+title.Size.Y.Offset<=scenario.Position.Y.Offset)
        assert(scenario.Position.Y.Offset+scenario.Size.Y.Offset<=count.Position.Y.Offset)
        assert(count.Position.Y.Offset+count.Size.Y.Offset<=vh.Position.Y.Offset,"执行次数独占一行位于评价按钮上方")
        assert(count.Size.X.Offset>=cell.X.Offset-24,"执行次数独占整行宽度避免三列截断")
        assert(vh.Position.X.Offset+vh.Size.X.Offset<vu.Position.X.Offset,"好评与差评按钮保留水平间距不重叠")
        assert(vu.Position.X.Offset+vu.Size.X.Offset<=cell.X.Offset-8,"差评按钮不超出卡片右边界")
        assert(vh.Position.Y.Offset+vh.Size.Y.Offset+10<=action.Position.Y.Offset,"评价按钮与底部加载按钮之间至少保留 10px 呼吸间距")
        assert(divider.Position.Y.Offset>vh.Position.Y.Offset+vh.Size.Y.Offset and divider.Position.Y.Offset<action.Position.Y.Offset,"分割线位于评价行与加载按钮之间")
        assert(action.Position.Y.Offset+action.Size.Y.Offset<=cell.Y.Offset-8)
        local actionWidth=action.Size.X.Scale*cell.X.Offset+action.Size.X.Offset
        assert(action.Position.X.Offset>=8 and action.Position.X.Offset+actionWidth<=cell.X.Offset-8)
        local list=f.byName("ScriptGrid")
        assert(list.Size.Y.Offset>=24+cell.Y.Offset+4,"首排卡片及滚动区域内边距完整显示")
        assert(list.Position.Y.Offset+list.Size.Y.Offset<=f.byName("HubWindow").Size.Y.Offset-8)
        local footer=f.byName("FooterNote")
        if footer.Visible then assert(list.Position.Y.Offset+list.Size.Y.Offset<=footer.Position.Y.Offset)end
    end
    assert(f.counter.logins==0 and f.counter.loads==0,"布局调整不发起授权或正文请求")
end)
check("加载 CTA 显示运行状态并支持多次点击重载",function()
    local f=fixture({noKey=true})
    assert(f.byName("CardAction").Text=="🔑 校验后加载")
    f.byName("ScriptCard_hall-7").Activated:Fire()
    assert(f.counter.logins==0 and f.counter.loads==0 and f.find("请先校验 Key"))
    f.env.HUB_KEY="RSH_"..string.rep("a",43)
    f.client()
    untilTrue(function()return f.byName("CardAction").Text=="▶ 点击加载"end)
    f.byName("ScriptCard_hall-7").Activated:Fire()
    untilTrue(function()return f.counter.starts==1 end)
    assert(f.byName("CardAction").Text=="运行中 · 再次加载")
    assert(f.byName("CardAction").TextColor3==rb.Color3.fromRGB(115,205,166))
    f.byName("ScriptCard_hall-7").Activated:Fire()
    untilTrue(function()return f.counter.starts==2 end)
    assert(f.counter.loads==2 and f.counter.starts==2 and f.counter.sources[2]==originalSource)
    assert(f.byName("CardAction").Text=="运行中 · 再次加载")
end)
check("游戏画廊双语标题、图片和底栏在三端边界内分离",function()
    local scripts={{id="hall-7",gameId="demo",nameZh="当前工具",nameEn="Current Tool",scenario="当前场景",enabled=true,placeIds={2},universeIds={},tags={},aliases={},game={id="demo",nameZh=string.rep("当前游戏长标题",8),nameEn="Long Current Game"}}}
    for i=1,20 do table.insert(scripts,{id="hall-"..(i+10),gameId="other-"..i,nameZh="其他工具"..i,nameEn="Other Tool",enabled=true,placeIds={100+i},universeIds={},tags={},aliases={},game={id="other-"..i,nameZh=string.rep("其他游戏长标题",8),nameEn="Long Other Game"}})end
    local f=fixture({catalog=scripts,noKey=true})
    f.byName("TabAllGames").Activated:Fire()
    for _,size in ipairs({{1040,720},{962,691},{900,580},{900,579},{899,629},{793,311},{627,297},{640,300}})do
        f.resize(size[1],size[2])
        local grid=f.byName("GameGalleryLayout")
        local cell=grid.CellSize
        assert(grid.FillDirectionMaxCells==3 and cell.X.Offset>0)
        for _,id in ipairs({"GameNav_current","GameNav_other-1"})do
            local nav=f.byName(id)
            local parts={}
            for _,node in ipairs(f.objects)do if not node.destroyed and node.Parent==nav then parts[node.Name]=node end end
            for _,name in ipairs({"NavIcon","NavBadge","NavTitle","NavNameEn","NavSub","NavEnter"})do
                local part=parts[name]
                assert(part.Position.X.Offset>=0 and part.Position.Y.Offset>=0)
                assert(part.Position.X.Offset+part.Size.X.Offset<=cell.X.Offset)
                assert(part.Position.Y.Offset+part.Size.Y.Offset<=cell.Y.Offset)
            end
            assert(parts.NavTitle.TextWrapped and parts.NavTitle.Size.Y.Offset>=30)
            assert(parts.NavBadge.Position.Y.Offset+parts.NavBadge.Size.Y.Offset<=parts.NavTitle.Position.Y.Offset)
            assert(parts.NavTitle.Position.Y.Offset+parts.NavTitle.Size.Y.Offset<=parts.NavNameEn.Position.Y.Offset)
            assert(parts.NavNameEn.Position.Y.Offset+parts.NavNameEn.Size.Y.Offset<=parts.NavSub.Position.Y.Offset)
            assert(parts.NavIcon.Position.X.Offset+parts.NavIcon.Size.X.Offset<=parts.NavTitle.Position.X.Offset)
            assert(parts.NavIcon.Position.Y.Offset+parts.NavIcon.Size.Y.Offset<=parts.NavSub.Position.Y.Offset)
        end
        local list=f.byName("GameNavList")
        local rows=math.ceil(21/3)
        assert(list.CanvasSize.Y.Offset>=rows*cell.Y.Offset+(rows-1)*12+24,"末行画廊卡片滚动范围及底部留白完整")
        assert(list.Size.Y.Offset>=cell.Y.Offset+4,"至少一排游戏卡片完整可见")
        local window,footer,stop=f.byName("HubWindow"),f.byName("FooterNote"),f.byName("EndSession")
        assert(list.Position.Y.Offset+list.Size.Y.Offset<=window.Size.Y.Offset-8,"全部游戏画廊不超出窗口底部")
        if footer.Visible then
            assert(list.Position.Y.Offset+list.Size.Y.Offset<=footer.Position.Y.Offset,"桌面端画廊不覆盖底栏说明")
            assert(list.Position.Y.Offset+list.Size.Y.Offset<=stop.Position.Y.Offset,"桌面端画廊不覆盖结束按钮")
        else
            assert(list.Size.Y.Offset>=2*cell.Y.Offset+12+4,"紧凑端画廊完整展示两排卡片不裁切下边")
        end
    end
    -- 验证真实 Roblox UIGridLayout.AbsoluteContentSize 超过理论值时动态扩展画廊滚动高度
    f.resize(793,311)
    local galleryGrid=f.byName("GameGalleryLayout")
    local navList=f.byName("GameNavList")
    local beforeCanvas=navList.CanvasSize.Y.Offset
    galleryGrid.AbsoluteContentSize=rb.Vector2.new(400,2000)
    galleryGrid:GetPropertyChangedSignal("AbsoluteContentSize"):Fire()
    assert(navList.CanvasSize.Y.Offset>beforeCanvas and f.byName("GameCardsContainer").Size.Y.Offset==navList.CanvasSize.Y.Offset,"按实际内容高度同步画廊滚动范围")
    assert(f.counter.logins==0 and f.counter.loads==0,"浏览画廊和调整尺寸只读元数据")
end)
check("ZS 品牌与 f0644b 主题色保持一致",function()
    local f=fixture()
    local accent=rb.Color3.fromRGB(240,100,75)
    assert(f.byName("Brand").Text=="ZS" and f.byName("Heading").Text=="ZS HUB")
    assert(f.byName("Brand").BackgroundColor3==accent)
    assert(f.byName("ValidateKey").BackgroundColor3==accent)
    assert(f.byName("CardAction").TextColor3==accent)
    assert(f.byName("CurrentCardLayout").FillDirectionMaxCells==3 and f.byName("UniversalCardLayout").FillDirectionMaxCells==3)
end)
check("仅显示当前游戏和通用两区，浏览不触发登录或加载",function()
    local scripts={
        {id="hall-8",gameId="other",nameZh="其他游戏工具",nameEn="Other",enabled=true,universal=false,placeIds={},universeIds={99},tags={},aliases={}},
        {id="hall-7",gameId="demo",nameZh="当前游戏工具",nameEn="Current",enabled=true,universal=false,placeIds={2},universeIds={1},scenario="收集物品与快捷导航",tags={},aliases={}},
        {id="hall-9",gameId="common",nameZh="通用工具",nameEn="Common",enabled=true,universal=true,placeIds={2},universeIds={},tags={},aliases={}},
    }
    local f=fixture({catalog=scripts,noKey=true})
    assert(f.byName("ScriptCard_hall-7").Parent.Name=="CurrentCards")
    assert(f.byName("ScriptCard_hall-9").Parent.Name=="UniversalCards","通用优先按标记归类，不重复归当前游戏")
    assert(not pcall(f.byName,"ScriptCard_hall-8") and f.byName("ScriptCount").Text=="2 个脚本")
    assert(f.byName("CurrentCount").Text=="1 个" and f.byName("UniversalCount").Text=="1 个")
    assert(f.byName("UniversalSection").Position.Y.Offset>f.byName("CurrentSection").Position.Y.Offset)
    assert(f.counter.logins==0 and f.counter.loads==0 and #f.counter.kicks==0)
end)
check("分区滚动高度和跨设备授权信息不重叠",function()
    local many={}
    for i=1,30 do
        table.insert(many,{id="hall-"..i,gameId="demo",nameZh="夹具项目"..i,nameEn="Fixture",enabled=true,universal=i>15,placeIds={2},universeIds={},tags={},aliases={}})
    end
    local f=fixture({catalog=many,kind="MEMBER",expiresAt="2027-04-08T16:05:33.375Z"})
    for _,screen in ipairs({{1040,720},{962,691},{793,311},{627,297}})do
        f.resize(screen[1],screen[2])
        local current,universal=f.byName("CurrentSection"),f.byName("UniversalSection")
        assert(current.Position.Y.Offset+current.Size.Y.Offset<universal.Position.Y.Offset)
        assert(universal.Position.Y.Offset+universal.Size.Y.Offset<=f.byName("ScriptGrid").CanvasSize.Y.Offset)
        assert(f.byName("ScriptGrid").CanvasSize.Y.Offset>f.byName("ScriptGrid").Size.Y.Offset)
        assert(f.byName("CurrentCardLayout").FillDirectionMaxCells==3 and f.byName("UniversalCardLayout").FillDirectionMaxCells==3)
        local label,value,dateLabel,dateValue,note=f.byName("ExpiryLabel"),f.byName("ExpiryValue"),f.byName("ExpiryDateLabel"),f.byName("ExpiryDateValue"),f.byName("GrantNote")
        assert(label.Position.Y.Offset+label.Size.Y.Offset<=value.Position.Y.Offset and value.Position.Y.Offset+value.Size.Y.Offset<=dateLabel.Position.Y.Offset)
        assert(dateLabel.Position.Y.Offset+dateLabel.Size.Y.Offset<=dateValue.Position.Y.Offset and dateValue.Position.Y.Offset+dateValue.Size.Y.Offset<=note.Position.Y.Offset)
        assert(note.Position.Y.Offset+note.Size.Y.Offset<=f.byName("Authorization").Size.Y.Offset)
        local auth,stop=f.byName("Authorization"),f.byName("EndSession")
        assert(auth.Position.Y.Offset+auth.Size.Y.Offset<stop.Position.Y.Offset,"左侧授权卡片与底部结束本局按钮不重叠")
        local collapse,tabCur=f.byName("CollapseView"),f.byName("TabCurrentGame")
        assert(collapse.Position.Y.Offset+collapse.Size.Y.Offset+8<=tabCur.Position.Y.Offset,"顶部收起按钮与下方导航栏保持至少 8px 间距")
        local grid=f.byName("ScriptGrid")
        local firstRowRequired=(f.byName("CurrentTitle").Visible and 24 or 0)+f.byName("CurrentCardLayout").CellSize.Y.Offset
        assert(grid.Size.Y.Offset>=firstRowRequired,"带通用脚本分区的混排模式下首排脚本卡片也须 100% 完整展示")
    end
end)
check("空目录、旧 API 缺少场景与长文本均有稳定布局",function()
    local f=fixture({catalog={}})
    assert(f.byName("CurrentEmpty").Visible and f.byName("UniversalEmpty").Visible and f.byName("CurrentEmpty").Parent~=f.byName("CurrentCards"))
    assert(f.byName("ScriptCount").Text=="0 个脚本")
    local long=fixture({catalog={{id="hall-7",gameId="demo",nameZh=string.rep("很长的中文标题",15),nameEn="Long",enabled=true,universal=true,placeIds={},universeIds={},tags={},aliases={}}}})
    long.resize(627,337)
    assert(long.byName("Scenario").Text=="场景信息待接口同步")
    assert(long.byName("ScriptName").TextWrapped and long.byName("ScriptName").TextTruncate==rb.Enum.TextTruncate.AtEnd)
end)
check("原生断开先于尽力注销请求",function()
    local f=fixture();f.play();untilTrue(function()return f.counter.starts==1 end)
    f.finish();untilTrue(function()return f.counter.deletes==1 end)
    assert(f.counter.logoutSawKicks==1,"网络注销不应阻塞 Kick")
end)
check("初次 Key 错误仅拒绝加载",function()
    local f=fixture({loginError="HUB_KEY_INVALID"});f.play();untilTrue(function()return pcall(f.find,"校验未完成")end)
    assert(f.find("校验未完成") and #f.counter.kicks==0 and f.counter.loads==0)
    f.close();assert(#f.counter.kicks==0)
end)
for _,code in ipairs({"HUB_SESSION_REPLACED","HUB_KEY_INVALID","HUB_LICENSE_REVOKED","HUB_LICENSE_EXPIRED","HUB_VIP_REQUIRED","HUB_SESSION_INVALID"})do
    check("心跳失效 "..code,function()
        local f=fixture({heartbeatError=code});f.play();f.close();untilTrue(function()return #f.counter.kicks==1 end)
        assert(not f.env.__RSZH_HUB);task.wait(0.05);assert(#f.counter.kicks==1)
    end)
end
check("过期登录响应仅提示并注销，不误踢",function()
    local f=fixture({lease=0});f.play()
    untilTrue(function()return f.counter.deletes==1 end)
    assert(f.find("登录响应已过期") and #f.counter.kicks==0 and f.counter.starts==0)
end)
check("未加载脚本的已登录会话也在失效时退出本局",function()
    local f=fixture({heartbeatError="HUB_LICENSE_EXPIRED"})
    untilTrue(function()return #f.counter.kicks==1 end);assert(f.counter.starts==0)
end)
check("独立看门狗与晚到心跳不复活",function()
    local f=fixture({lease=0.25,delayHeartbeat=0.7,starveWatchdog=true});f.play();f.destroy()
    untilTrue(function()return #f.counter.kicks==1 end)
    assert(f.counter.kicks[1]:find("租约",1,true));task.wait(0.8)
    assert(#f.counter.kicks==1 and f.counter.logins==1 and not f.env.__RSZH_HUB)
end)
check("关闭界面后跨过90秒网络故障仍沿300秒原租约运行",function()
    local f=fixture({networkHeartbeat=true});f.play();f.close()
    untilTrue(function()return f.counter.heartbeats>=1 end)
    f.advanceClock(95);task.wait(0.1)
    assert(f.owner.alive and #f.counter.kicks==0 and f.counter.starts==1)
    f.advanceClock(206)
    untilTrue(function()return #f.counter.kicks==1 end)
    assert(not f.owner.alive and not f.env.__RSZH_HUB)
end)
check("跨过90秒后明确顶号错误仍立即结束而非等满租约",function()
    local f=fixture({heartbeatError="HUB_SESSION_REPLACED"});f.close();f.advanceClock(95)
    untilTrue(function()return #f.counter.kicks==1 end)
    assert(not f.owner.alive and f.counter.kicks[1]:find("授权",1,true))
end)
check("请求跨过10秒仍等待，超过20秒才触发幂等重试",function()
    local f=fixture({noKey=true,delayLogin=1.5})
    f.owner.submitKey("RSH_"..string.rep("a",43))
    untilTrue(function()return f.counter.logins==1 end)
    f.advanceClock(11);task.wait(0.1)
    assert(f.counter.logins==1 and f.byName("SessionStatus").Text=="正在校验授权…")
    f.advanceClock(10)
    untilTrue(function()return f.counter.logins==2 end)
    assert(#f.counter.kicks==0)
end)
check("短暂网络失败先重试，成功后保留本局",function()
    local f=fixture({lease=4.5,networkHeartbeat=true});f.play();f.close()
    untilTrue(function()return f.counter.heartbeats==1 end)
    assert(#f.counter.kicks==0);f.server.networkHeartbeat=false
    untilTrue(function()return f.counter.heartbeats>=2 end)
    task.wait(0.03);assert(#f.counter.kicks==0 and f.env.__RSZH_HUB.alive)
end)
check("持续断网按原租约结束",function()
    local f=fixture({lease=0.25,networkHeartbeat=true});f.play();f.destroy()
    untilTrue(function()return #f.counter.kicks==1 end);assert(f.counter.kicks[1]:find("租约",1,true))
end)
check("加载接口发现授权失效立刻结束",function()
    local f=fixture({loadError="HUB_SESSION_REPLACED"});f.play()
    untilTrue(function()return #f.counter.kicks==1 end);assert(f.counter.starts==0)
end)
check("游戏权限不匹配不误踢",function()
    local f=fixture({loadError="HUB_GAME_NOT_GRANTED"});f.play()
    untilTrue(function()return pcall(f.find,"加载失败")end)
    assert(#f.counter.kicks==0 and f.counter.starts==0 and f.find("加载失败"))
end)
check("下载期间关闭界面仍完成已请求的后台加载",function()
    local f=fixture({delayLoad=0.3});f.play();untilTrue(function()return f.counter.loads==1 end)
    f.close();untilTrue(function()return f.counter.starts==1 end)
    assert(#f.counter.kicks==0 and f.counter.deletes==0 and f.owner.alive)
    f.client();assert(f.find("运行中") and f.counter.loads==1 and f.counter.logins==1)
end)
check("登录期间关闭界面继续后台授权",function()
    local f=fixture({delayLogin=0.2});f.click("校验 Key");f.close();task.wait(0.3)
    assert(f.counter.deletes==0 and #f.counter.kicks==0 and f.owner.alive)
    f.client();assert(f.find("授权有效"));f.client();task.wait(0.03)
    assert(f.counter.logins==1)
end)
check("重试登录期间关闭界面不注销会话",function()
    local f=fixture({delayLogin=0.1,loginNetworkOnce=true});f.click("校验 Key")
    untilTrue(function()return f.counter.logins==2 end);f.close();task.wait(0.2)
    assert(f.counter.deletes==0 and #f.counter.kicks==0 and f.owner.alive)
    f.client();assert(f.find("授权有效"))
end)
check("编译期间清理界面不取消原脚本",function()
    local f=fixture({closeDuringCompile=true});f.play()
    untilTrue(function()return f.counter.starts==1 end)
    assert(f.counter.deletes==0 and #f.counter.kicks==0 and f.owner.alive)
    f.client();assert(f.find("运行中"))
end)
check("未运行时销毁界面保留已登录会话",function()
    local f=fixture();untilTrue(function()return pcall(f.find,"授权有效")end)
    f.destroy();untilTrue(function()return f.counter.heartbeats==1 end)
    assert(f.counter.deletes==0 and #f.counter.kicks==0 and f.env.__RSZH_HUB==f.owner)
    f.client();assert(f.find("授权有效") and f.counter.logins==1)
end)
check("运行后清理界面只释放视图，仍后台校验",function()
    local f=fixture();f.play();untilTrue(function()return f.counter.starts==1 end)
    f.destroy();untilTrue(function()return f.counter.heartbeats==1 end)
    assert(#f.counter.kicks==0 and f.counter.deletes==0 and f.env.__RSZH_HUB==f.owner)
    f.client();assert(f.find("运行中") and f.counter.starts==1)
end)
check("结束本局按钮明确断开游戏",function()
    local f=fixture();f.click("结束本局");assert(#f.counter.kicks==1)
end)
check("编译失败不误踢且可重试",function()
    local f=fixture({source="local ="});f.play();untilTrue(function()return pcall(f.find,"脚本编译失败")end)
    assert(f.find("脚本编译失败") and #f.counter.kicks==0)
    f.server.source=originalSource;f.play();untilTrue(function()return f.counter.starts==1 end)
end)
check("原脚本报错不自动踢人，后台授权监控继续且支持再次点击重试",function()
    local f=fixture({source="counters.starts += 1; task.wait(0.15); error('fixture script failure')"});f.play();f.close()
    task.wait(0.3);assert(#f.counter.kicks==0 and f.owner.alive and f.counter.starts==1)
    f.client();assert(f.find("脚本启动异常") and f.byName("CardAction").Text=="启动异常 · 重试")
    f.server.source=originalSource
    f.play();untilTrue(function()return f.counter.starts==2 end)
    assert(f.byName("CardAction").Text=="运行中 · 再次加载")
    f.finish();assert(#f.counter.kicks==1)
end)
local function cardAction(f, id)
    for _,o in ipairs(f.objects) do
        if not o.destroyed and o.Name=="CardAction" and o.Parent.Name=="ScriptCard_"..id then return o.Text end
    end
    error("card action missing: "..id)
end
check("持续运行的原脚本不占用下载锁，仍可叠加其他脚本",function()
    local f=fixture({kind="MEMBER",catalog=universalCatalog,source="counters.starts += 1; task.wait(30)"})
    f.play();untilTrue(function()return f.counter.starts==1 end)
    assert(cardAction(f,"hall-7")=="运行中 · 再次加载")
    assert(f.byName("OperationStatus").Text:find("运行中",1,true))
    f.server.source=originalSource
    f.byName("ScriptCard_hall-9").Activated:Fire()
    untilTrue(function()return f.counter.starts==2 end)
    assert(f.counter.loads==2 and f.counter.loadIds[2]=="hall-9")
    assert(cardAction(f,"hall-7")=="运行中 · 再次加载" and cardAction(f,"hall-9")=="运行中 · 再次加载")
    f.destroy();f.client();assert(f.counter.logins==1 and f.counter.loads==2)
    f.server.heartbeatError="HUB_SESSION_REPLACED"
    f.advanceClock(35);untilTrue(function()return #f.counter.kicks==1 end)
    assert(not f.owner.alive and f.counter.starts==2)
end)
check("同脚本重执行后旧实例晚到异常不覆盖新实例状态",function()
    local f=fixture({source="counters.starts += 1; task.wait(0.2); error('old invocation failed')"})
    f.play();untilTrue(function()return f.counter.starts==1 end)
    f.server.source=originalSource
    f.play();untilTrue(function()return f.counter.starts==2 end)
    task.wait(0.3)
    assert(f.counter.loads==2 and cardAction(f,"hall-7")=="运行中 · 再次加载")
    assert(f.byName("OperationStatus").Text:find("运行中",1,true))
    assert(#f.counter.kicks==0 and f.owner.alive)
end)
check("旧脚本结束不解开其他下载的防连点锁或覆盖最新全局状态",function()
    local f=fixture({kind="MEMBER",catalog=universalCatalog,source="counters.starts += 1; task.wait(0.15); error('older script failed')"})
    f.play();untilTrue(function()return f.counter.starts==1 end)
    f.server.source=originalSource;f.server.delayLoad=0.4
    f.byName("ScriptCard_hall-9").Activated:Fire()
    untilTrue(function()return f.counter.loads==2 end)
    task.wait(0.2)
    f.play();task.wait(0.03)
    assert(f.counter.loads==2 and cardAction(f,"hall-9")=="正在加载…")
    assert(f.byName("OperationStatus").Text:find("正在下载",1,true))
    untilTrue(function()return f.counter.starts==2 end)
    assert(cardAction(f,"hall-7")=="启动异常 · 重试" and cardAction(f,"hall-9")=="运行中 · 再次加载")
    assert(f.byName("OperationStatus").Text:find("通用工具",1,true))
end)
check("原脚本启动挂起不阻止授权监控",function()
    local f=fixture({source="counters.starts += 1; task.wait(0.8)",lease=0.25,delayHeartbeat=1});f.play()
    untilTrue(function()return #f.counter.kicks==1 end);assert(f.counter.starts==1)
end)
check("无效心跳响应不续租",function()
    local f=fixture({invalidHeartbeat=true,lease=0.6});f.play()
    untilTrue(function()return f.counter.heartbeats==1 end);task.wait(0.1);assert(#f.counter.kicks==0)
    untilTrue(function()return #f.counter.kicks==1 end);assert(f.counter.kicks[1]:find("租约",1,true))
end)
check("Kick 报错不伪报成功，停止加载与续租",function()
    local f=fixture({heartbeatError="HUB_SESSION_REPLACED",kickFails=true});f.play()
    untilTrue(function()return #f.counter.warnings==1 end);assert(f.find("请立即手动离开本局"))
    local logins,loads,heartbeats=f.counter.logins,f.counter.loads,f.counter.heartbeats
    f.byName("ValidateKey").Activated:Fire();f.play();task.wait(0.3)
    assert(f.counter.logins==logins and f.counter.loads==loads and f.counter.heartbeats==heartbeats and #f.counter.kicks==1)
end)
check("关闭界面后顶号仍只结束一次本局",function()
    local f=fixture({heartbeatError="HUB_SESSION_REPLACED"});f.play();f.destroy()
    untilTrue(function()return #f.counter.kicks==1 end)
    assert(f.counter.kicks[1]:find("其他实例或设备",1,true));task.wait(0.1);assert(#f.counter.kicks==1)
end)
check("原脚本启动时自行清理 Hub UI 不误踢",function()
    local f=fixture({source="counters.starts += 1; counters.clearUI()"});f.play()
    untilTrue(function()return f.counter.starts==1 end)
    assert(f.owner.alive and #f.counter.kicks==0 and f.counter.deletes==0)
    f.client();assert(f.find("运行中") and f.counter.starts==1 and f.counter.logins==1)
end)
check("多次销毁恢复不重复登录、加载、目录或监控",function()
    local f=fixture();f.play();untilTrue(function()return f.counter.starts==1 end)
    for i=1,5 do if i%2==0 then f.close()else f.destroy()end;f.client()end
    untilTrue(function()return f.counter.heartbeats>=1 end);task.wait(0.3)
    assert(f.counter.heartbeats==1 and f.counter.logins==1 and f.counter.loads==1 and f.counter.starts==1 and f.counter.catalogs==1)
    assert(f.env.__RSZH_HUB==f.owner and #f.counter.kicks==0 and f.counter.deletes==0)
end)
check("界面恢复失败不终止授权，恢复后可继续操作",function()
    local f=fixture();f.play();untilTrue(function()return f.counter.starts==1 end);f.close()
    f.server.guiUnavailable=true;f.client()
    assert(f.owner.alive and #f.counter.kicks==0 and #f.counter.warnings==1)
    untilTrue(function()return f.counter.heartbeats==1 end)
    f.server.guiUnavailable=false;f.client();assert(f.find("运行中"));f.finish()
end)
check("并发恢复界面只创建一份视图",function()
    local f=fixture();f.play();untilTrue(function()return f.counter.starts==1 end);f.close()
    f.server.guiDelay=0.2
    task.spawn(f.client);task.wait(0.03);f.client();task.wait(0.25)
    local active=0;for _,o in ipairs(f.objects)do if o.Name=="RSZH_Hub" and not o.destroyed then active+=1 end end
    assert(active==1 and f.counter.guiLookups==2 and f.counter.logins==1 and f.counter.catalogs==1 and #f.counter.kicks==0)
end)
check("界面恢复等待期间租约仍按时耗尽",function()
    local f=fixture({lease=0.25,networkHeartbeat=true});f.play();untilTrue(function()return f.counter.starts==1 end);f.destroy()
    f.server.guiDelay=0.6;f.client()
    assert(#f.counter.kicks==1 and not f.owner.alive and not f.env.__RSZH_HUB)
    local active=0;for _,o in ipairs(f.objects)do if o.Name=="RSZH_Hub" and not o.destroyed then active+=1 end end
    assert(active==0,"结束后晚到的 UI 不复活")
end)
check("初次目录返回时界面已删除，恢复时复用目录",function()
    local f=fixture({destroyDuringCatalog=true});assert(f.owner.alive and #f.counter.kicks==0)
    f.client();assert(f.find("授权检查") and f.counter.catalogs==1)
end)
check("手动结束后不执行晚到下载",function()
    local f=fixture({delayLoad=0.4});f.play();untilTrue(function()return f.counter.loads==1 end);f.finish()
    task.wait(0.5);assert(f.counter.starts==0 and #f.counter.kicks==1)
end)
check("手动结束后晚到的登录会话仍注销",function()
    local f=fixture({delayLogin=0.2});f.play();f.finish()
    untilTrue(function()return f.counter.deletes==1 end)
    assert(#f.counter.kicks==1 and f.counter.starts==0 and not f.env.__RSZH_HUB)
end)
check("手动结束后晚到的重试登录会话仍注销",function()
    local f=fixture({delayLogin=0.1,loginNetworkOnce=true});f.click("校验 Key")
    untilTrue(function()return f.counter.logins==2 end);f.finish()
    untilTrue(function()return f.counter.deletes==1 end);assert(#f.counter.kicks==1)
end)
check("编译期间手动结束仍拒绝执行函数",function()
    local f=fixture({endDuringCompile=true});f.play();untilTrue(function()return #f.counter.kicks==1 end)
    assert(f.counter.starts==0)
end)
check("界面关闭时 Kick 失败仍输出明确警告",function()
    local f=fixture({heartbeatError="HUB_SESSION_REPLACED",kickFails=true});f.play();f.close()
    untilTrue(function()return #f.counter.warnings==1 end)
    assert(not f.owner.alive and #f.counter.kicks==1 and f.counter.warnings[1]:find("手动离开",1,true))
end)
check("缺少结束游戏能力时不加载",function()
    local f=fixture({missingKick=true});assert(f.counter.logins==0 and f.counter.loads==0)
end)
check("旧策略单例要求重新进入游戏",function()
    local f=fixture({legacyHub=true});assert(f.counter.logins==0 and f.counter.loads==0)
end)
check("支持游戏总列表切换、非当前游戏置灰禁加载与执行次数累加",function()
    local scripts={
        {id="hall-7",gameId="demo",nameZh="当前游戏工具",nameEn="Current",enabled=true,universal=false,placeIds={2},universeIds={1},scenario="当前场景",loadCount=10,requiresKey=true,
            game={id="demo",nameZh="当前测试游戏",nameEn="Current Game"}},
        {id="hall-8",gameId="other",nameZh="其他游戏工具",nameEn="Other",enabled=true,universal=false,placeIds={99},universeIds={88},scenario="其他场景",loadCount=42,requiresKey=true,
            game={id="other",nameZh="其他支持游戏",nameEn="Other Supported Game"}},
        {id="hall-9",gameId="common",nameZh="通用辅助工具",nameEn="Common",enabled=true,universal=true,placeIds={},universeIds={},scenario="通用场景",loadCount=5,requiresKey=false},
    }
    local f=fixture({catalog=scripts,kind="MEMBER"})
    assert(f.byName("GameNavCount").Text=="2 款" and f.byName("TabAllGames").Text=="全部游戏 (2)")
    assert(f.byName("GameSearchInput").PlaceholderText=="搜索游戏或脚本名称…")
    assert(f.byName("LibraryTitle").Text=="当前测试游戏" and f.byName("GameMatchBadge").Text=="当前游戏")
    assert(f.byName("ScriptGrid").Visible and not f.byName("GameNavList").Visible,"默认展示当前游戏详情与脚本")
    local function cardPart(cardId,partName)
        local card=f.byName("ScriptCard_"..cardId)
        for _,o in ipairs(f.objects)do if not o.destroyed and o.Parent==card and o.Name==partName then return o end end
        error("卡片子控件缺失："..cardId.."."..partName)
    end
    local function navPart(navId,partName)
        local nav=f.byName(navId)
        for _,o in ipairs(f.objects)do if not o.destroyed and o.Parent==nav and o.Name==partName then return o end end
        error("导航子控件缺失："..navId.."."..partName)
    end
    assert(navPart("GameNav_current","NavIcon").Image=="rbxthumb://type=GameIcon&id=1&w=150&h=150")
    assert(navPart("GameNav_other","NavIcon").Image=="rbxthumb://type=GameIcon&id=88&w=150&h=150")
    assert(navPart("GameNav_current","NavTitle").TextWrapped and navPart("GameNav_current","NavTitle").Size.Y.Offset>=30,"全部游戏卡片标题支持两行换行展示")
    assert(cardPart("hall-7","LoadCount").Text=="已执行 10 次")
    assert(cardPart("hall-7","KeyBadge").Text=="🔑 需Key")
    assert(cardPart("hall-9","LoadCount").Text=="已执行 5 次")
    assert(cardPart("hall-9","KeyBadge").Text=="免Key")
    -- 点击顶部「全部游戏」Tab 切换到 3 列全部游戏大画廊
    f.byName("TabAllGames").Activated:Fire()
    assert(f.byName("GameNavList").Visible and not f.byName("ScriptGrid").Visible and not f.byName("GameDetailCard").Visible)
    assert(f.byName("GameGalleryLayout").FillDirectionMaxCells==3)
    -- 测试全局游戏搜索框过滤大画廊与脚本列表
    local searchBox=f.byName("GameSearchInput")
    searchBox.Text="其他支持"
    searchBox:GetPropertyChangedSignal("Text"):Fire()
    assert(not pcall(f.byName,"GameNav_current") and pcall(f.byName,"GameNav_other"),"按搜索词过滤游戏大卡片")
    searchBox.Text="不存在的关键词"
    searchBox:GetPropertyChangedSignal("Text"):Fire()
    assert(f.byName("GameNavEmpty").Visible,"无匹配游戏时展示空状态")
    f.byName("TabCurrentGame").Activated:Fire()
    assert(f.byName("CurrentEmpty").Visible and f.byName("UniversalEmpty").Visible,"无匹配脚本时显示空提示而非回退全量")
    searchBox.Text=""
    searchBox:GetPropertyChangedSignal("Text"):Fire()
    assert(pcall(f.byName,"GameNav_current") and pcall(f.byName,"GameNav_other"))
    -- 模拟真机 AbsoluteSize 瞬时归零，验证点击进入其他游戏详情不会缩小界面
    f.resize(1040,720)
    f.byName("TabAllGames").Activated:Fire()
    f.byName("HubViewport").AbsoluteSize=rb.Vector2.new(0,0)
    f.byName("RSZH_Hub").AbsoluteSize=rb.Vector2.new(0,0)
    f.byName("GameNav_other").Activated:Fire()
    assert(f.byName("WorkspaceScale").Scale==1,"视口瞬时为 0 时保留上一次有效尺寸，不缩小界面")
    assert(f.byName("ScriptGrid").Visible and not f.byName("GameNavList").Visible and f.byName("BackToGallery").Visible)
    assert(f.byName("LibraryTitle").Text=="其他支持游戏" and f.byName("CurrentGameNameEn").Text=="Other Supported Game")
    assert(f.byName("GameMatchBadge").Text=="非当前游戏")
    assert(f.byName("CurrentGameImage").Image=="rbxthumb://type=GameIcon&id=88&w=150&h=150")
    assert(not f.byName("UniversalSection").Visible,"浏览其他专属游戏时隐藏通用分区")
    local otherCard=f.byName("ScriptCard_hall-8")
    assert(not otherCard.Selectable and not otherCard.AutoButtonColor,"非当前游戏卡片置灰禁用交互高亮")
    assert(cardPart("hall-8","CardAction").Text=="非当前游戏")
    assert(cardPart("hall-8","LoadCount").Text=="已执行 42 次")
    -- 点击非当前游戏卡片不会触发加载或编译
    otherCard.Activated:Fire();task.wait(0.03)
    assert(f.counter.loads==0 and f.counter.starts==0 and #f.counter.kicks==0)
    assert(cardPart("hall-8","LoadCount").Text=="已执行 42 次")
    -- 点击「← 全部游戏」返回大画廊，再点击「当前游戏」Tab 切回当前游戏并执行加载，验证执行次数 +1
    f.byName("BackToGallery").Activated:Fire()
    assert(f.byName("GameNavList").Visible)
    f.byName("TabCurrentGame").Activated:Fire()
    assert(f.byName("LibraryTitle").Text=="当前测试游戏" and f.byName("UniversalSection").Visible)
    f.byName("ScriptCard_hall-7").Activated:Fire()
    untilTrue(function()return f.counter.starts==1 end)
    assert(cardPart("hall-7","LoadCount").Text=="已执行 11 次")
    -- 销毁并恢复界面后保留递增后的执行次数
    f.destroy();f.client()
    assert(cardPart("hall-7","LoadCount").Text=="已执行 11 次")
end)
check("独立容器挂载、按钮缩放清理与同指触控释放兼容",function()
    local fHui=fixture({withHui=true,withCoreGui=true})
    assert(fHui.counter.guiLookups==0 and fHui.counter.huiLookups==1,"优先挂载到 gethui 隔离容器，避免被游戏 PlayerGui 脚本劫持")
    local fCore=fixture({withCoreGui=true,noKey=true})
    assert(fCore.counter.guiLookups==0)
    local validate=fCore.byName("ValidateKey")
    assert(validate.AutoButtonColor==false,"关闭原生自动变色效果")
    -- 模拟游戏脚本向按钮强行注入 UIScale 试图在点击时缩小按钮
    local rogueScale=rb.Instance.new("UIScale")
    assert(rogueScale.ClassName=="UIScale")
    local fakeScale={ClassName="UIScale",destroyed=false,Destroy=function(self)self.destroyed=true end}
    validate.ChildAdded:Fire(fakeScale)
    assert(fakeScale.destroyed,"外部向按钮注入的 UIScale 应被立即销毁，防止点击缩小")
    -- 模拟移动端执行器仅触发 InputBegan + InputEnded（不触发 Activated）的场景
    fCore.byName("KeyInput").Text="RSH_"..string.rep("a",43)
    local tap={UserInputType=rb.Enum.UserInputType.Touch,Position=rb.Vector3.new(50,50,0)}
    validate.InputBegan:Fire(tap)
    assert(fCore.counter.logins==0,"仅按下时不触发")
    tap.Position=rb.Vector3.new(54,52,0);validate.InputEnded:Fire(tap)
    untilTrue(function()return fCore.counter.logins==1 end)
    -- 模拟按下后大幅滑动（超过24px），释放时不误触点击
    local tabAll=fCore.byName("TabAllGames")
    local slide={UserInputType=rb.Enum.UserInputType.Touch,Position=rb.Vector3.new(100,100,0)}
    tabAll.InputBegan:Fire(slide)
    slide.Position=rb.Vector3.new(160,160,0);tabAll.InputChanged:Fire(slide);tabAll.InputEnded:Fire(slide)
    assert(not fCore.byName("GameNavList").Visible,"大幅滑动释放不误触按钮")
    -- 正常原地释放切换 Tab
    local tabTap={UserInputType=rb.Enum.UserInputType.Touch,Position=rb.Vector3.new(100,100,0)}
    tabAll.InputBegan:Fire(tabTap)
    tabTap.Position=rb.Vector3.new(102,101,0);tabAll.InputEnded:Fire(tabTap)
    assert(fCore.byName("GameNavList").Visible,"触控原地释放正常切换全部游戏画廊")
end)
check("主入口网络不可达时自动切换海外 Cloudflare 备用入口并记住可用线路",function()
    local fallback="https://edge.zldelf.cloud"
    local f=fixture({fallbackApi=fallback,primaryNetworkDown=true})
    untilTrue(function()return f.counter.logins==1 and f.counter.catalogs==1 end)
    assert(f.find("授权有效") and #f.counter.kicks==0)
    f.play()
    untilTrue(function()return f.counter.starts==1 end)
    assert(f.counter.loads==1 and #f.counter.kicks==0)
    local loadUrl
    for _,url in ipairs(f.counter.urls) do
        if url:find("/load",1,true) then loadUrl=url end
    end
    assert(loadUrl and loadUrl:find(fallback,1,true)==1,"切换成功后后续加载直走可用备用入口")
end)
local edge = "https://edge.zldelf.cloud"
local function isEdge(args) return args.Url:find(edge, 1, true) == 1 end
check("入口返回 HTML 错误页时回退，明确授权错误不跨线路重试",function()
    local f=fixture({fallbackApi=edge,transport=function(args)
        if not isEdge(args) then return {StatusCode=403,Body="<html>edge denied</html>"} end
    end})
    untilTrue(function()return f.counter.logins==1 and f.counter.catalogs==1 end)
    f.play();untilTrue(function()return f.counter.starts==1 end)
    assert(isEdge(f.counter.requests[#f.counter.requests]))
    local attempts=0
    local denied=fixture({fallbackApi=edge,transport=function(args)
        if args.Url:find("/sessions",1,true) and args.Method=="POST" then
            attempts+=1
            return {StatusCode=401,Body=serde.encode("json",{success=false,error={code="HUB_KEY_INVALID"}})}
        end
    end})
    assert(attempts==1 and denied.find("Key 无效") and #denied.counter.kicks==0)
end)
check("429 不换线路或自动重试，保留明确的限流提示",function()
    local attempts=0
    local f=fixture({fallbackApi=edge,transport=function(args)
        if args.Url:find("/sessions",1,true) and args.Method=="POST" then
            attempts+=1
            return {StatusCode=429,Body="too many requests"}
        end
    end})
    task.wait(0.1)
    assert(attempts==1 and f.find("请求过于频繁") and f.counter.logins==0 and #f.counter.kicks==0)
end)
check("双线路合计20秒预算且登录重试复用同一请求ID",function()
    local calls={}
    local f=fixture({noKey=true,fallbackApi=edge,transport=function(args)
        if args.Url:find("/sessions",1,true) and args.Method=="POST" then
            table.insert(calls,args)
            task.wait(3)
            return {StatusCode=0,Body=""}
        end
    end})
    f.owner.submitKey("RSH_"..string.rep("a",43))
    untilTrue(function()return #calls==1 end)
    f.advanceClock(12.1);untilTrue(function()return #calls==2 end)
    assert(isEdge(calls[2]))
    f.advanceClock(7);task.wait(0.08);assert(#calls==2)
    f.advanceClock(1.1);untilTrue(function()return #calls>=3 end)
    assert(serde.decode("json",calls[1].Body).requestId==serde.decode("json",calls[3].Body).requestId)
end)
check("登录成功与目录在途失败交错后补取目录",function()
    local catalogAttempts=0
    local f=fixture({fallbackApi=edge,transport=function(args)
        if args.Url:find("/catalog",1,true) then
            catalogAttempts+=1
            if catalogAttempts<=2 then task.wait(0.15);return {StatusCode=503,Body=""} end
        elseif args.Url:find("/sessions",1,true) and args.Method=="POST" then
            task.wait(0.02)
        end
    end})
    untilTrue(function()return f.counter.catalogs==1 end)
    assert(catalogAttempts==3 and f.counter.logins==1 and f.find("授权有效"))
end)
check("官网购买按钮自动调用浏览器并兼容多执行器与剪贴板回退",function()
    local targetUrl="https://www.zldelf.cloud/store?gameId=demo"
    local f1=fixture({noKey=true,withOpenBrowser=true,withClipboard=true})
    assert(f1.byName("BuyScripts").Visible and f1.byName("BuyScripts").Text:find("官网购买",1,true))
    f1.byName("BuyScripts").Activated:Fire()
    assert(#f1.counter.openedUrls==1 and f1.counter.openedUrls[1]=="openbrowser:"..targetUrl)
    assert(#f1.counter.copiedTexts==1 and f1.counter.copiedTexts[1]==targetUrl)
    assert(f1.byName("BuyScripts").Text:find("已打开官网",1,true))
    assert(f1.counter.logins==0 and f1.counter.loads==0 and #f1.counter.kicks==0)
    local f2=fixture({noKey=true,withGuiService=true})
    f2.byName("BuyScripts").Activated:Fire()
    assert(#f2.counter.openedUrls==1 and f2.counter.openedUrls[1]=="GuiService:"..targetUrl)
    assert(f2.byName("BuyScripts").Text:find("已打开官网",1,true))
    local f3=fixture({noKey=true,withGuiService=true,guiServiceFails=true,withClipboard=true})
    f3.byName("BuyScripts").Activated:Fire()
    assert(#f3.counter.openedUrls==0 and #f3.counter.copiedTexts==1 and f3.counter.copiedTexts[1]==targetUrl)
    assert(f3.byName("BuyScripts").Text:find("已复制",1,true) and f3.byName("SessionStatus").Text:find(targetUrl,1,true))
    local f4=fixture({noKey=true})
    f4.byName("BuyScripts").Activated:Fire()
    assert(#f4.counter.openedUrls==0 and #f4.counter.copiedTexts==0 and f4.byName("SessionStatus").Text:find(targetUrl,1,true))
    assert(f4.counter.logins==0 and f4.counter.loads==0 and #f4.counter.kicks==0)
end)
check("未校验 Key 弹窗购买按钮精准携带游戏 ID 跳转官网商店",function()
    local scripts={
        {id="hall-7",gameId="roblox-doors",nameZh="DOORS 主脚本",nameEn="DOORS",enabled=true,placeIds={2},universeIds={1},
            game={id="roblox-doors",nameZh="DOORS",nameEn="DOORS"}},
        {id="hall-9",gameId="common",nameZh="通用脚本",nameEn="Universal",enabled=true,universal=true,placeIds={},universeIds={}},
    }
    local f=fixture({catalog=scripts,noKey=true,withOpenBrowser=true,withClipboard=true})
    local buyPromptBtn,validateBtn=f.byName("AuthPromptBuy"),f.byName("AuthPromptValidate")
    assert(buyPromptBtn.Size.Y.Offset>=44 and validateBtn.Size.Y.Offset>=44,"弹窗双按钮均满足触控高度")
    assert(buyPromptBtn.Position.X.Offset+buyPromptBtn.Size.X.Offset<=validateBtn.Position.X.Offset,"弹窗双按钮不重叠")
    f.byName("ScriptCard_hall-7").Activated:Fire()
    assert(f.byName("AuthPromptOverlay").Visible)
    buyPromptBtn.Activated:Fire()
    assert(not f.byName("AuthPromptOverlay").Visible)
    assert(f.counter.openedUrls[1]=="openbrowser:https://www.zldelf.cloud/store?gameId=roblox-doors")
    -- 点击通用脚本时跳转通用商店页（不带 universal gameId）
    f.byName("ScriptCard_hall-9").Activated:Fire()
    assert(f.byName("AuthPromptOverlay").Visible)
    buyPromptBtn.Activated:Fire()
    assert(f.counter.openedUrls[2]=="openbrowser:https://www.zldelf.cloud/store")
    assert(f.counter.logins==0 and f.counter.loads==0 and #f.counter.kicks==0)
end)
check("浏览器属性受限仍回退剪贴板且不发起授权或加载",function()
    local f=fixture({noKey=true,deniedBrowserMembers=true,withClipboard=true})
    f.byName("BuyScripts").Activated:Fire()
    assert(#f.counter.copiedTexts==1 and f.byName("BuyScripts").Text:find("已复制",1,true))
    assert(f.counter.logins==0 and f.counter.loads==0 and #f.counter.kicks==0)
end)
check("浏览器和剪贴板显式拒绝不误报成功并兼容有效别名",function()
    local f=fixture({noKey=true,withOpenBrowser=true,openBrowserReturnsFalse=true,withClipboard=true})
    f.byName("BuyScripts").Activated:Fire()
    assert(#f.counter.openedUrls==0 and #f.counter.copiedTexts==1)
    assert(f.byName("BuyScripts").Text:find("已复制",1,true))
    local rejected=fixture({noKey=true,withClipboard=true,clipboardReturnsFalse=true})
    rejected.byName("BuyScripts").Activated:Fire()
    assert(#rejected.counter.copiedTexts==0 and rejected.byName("BuyScripts").Text=="请访问 zldelf.cloud")
    local alias=fixture({noKey=true,withClipboard=true,alternateClipboard=true})
    alias.byName("BuyScripts").Activated:Fire()
    assert(#alias.counter.copiedTexts==1 and alias.byName("BuyScripts").Text:find("已复制",1,true))
end)
check("购买入口等待期间关闭恢复不覆盖新界面的授权提示",function()
    local f=fixture({noKey=true,withOpenBrowser=true,delayOpenBrowser=0.1})
    local old=f.byName("BuyScripts")
    local pending=task.spawn(function()old.Activated:Fire()end)
    task.wait(0.02);f.close();f.client()
    local status=f.byName("SessionStatus").Text
    task.wait(0.15)
    assert(old.destroyed and old.Text:find("官网购买",1,true),"旧界面销毁后不回写反馈")
    assert(f.byName("SessionStatus").Text==status,"旧购买回调不覆盖新视图状态")
    assert(f.owner.alive and #f.counter.kicks==0 and f.counter.logins==0 and f.counter.loads==0)
    pcall(task.cancel,pending)
end)
check("全部游戏按累计执行次数排列热门趋势并展示 TOP 徽章",function()
    local scripts={
        {id="hall-7",gameId="cur-game",nameZh="当前脚本",nameEn="Cur",enabled=true,placeIds={2},universeIds={1},loadCount=15,
            game={id="cur-game",nameZh="当前游戏",nameEn="Current Game"}},
        {id="hall-11",gameId="cold",nameZh="冷门脚本",nameEn="Cold",enabled=true,placeIds={11},universeIds={11},loadCount=3,
            game={id="cold",nameZh="冷门游戏",nameEn="Cold Game"}},
        {id="hall-12",gameId="hot-top",nameZh="热门脚本1",nameEn="Hot1",enabled=true,placeIds={12},universeIds={12},loadCount=120,
            game={id="hot-top",nameZh="最热游戏",nameEn="Top Hot"}},
        {id="hall-13",gameId="hot-top",nameZh="热门脚本2",nameEn="Hot2",enabled=true,placeIds={12},universeIds={12},loadCount=80,
            game={id="hot-top",nameZh="最热游戏",nameEn="Top Hot"}},
        {id="hall-14",gameId="hot-mid",nameZh="次热脚本",nameEn="Mid",enabled=true,placeIds={14},universeIds={14},loadCount=95,
            game={id="hot-mid",nameZh="次热游戏",nameEn="Mid Hot"}},
        {id="hall-15",gameId="zero",nameZh="零次脚本",nameEn="Zero",enabled=true,placeIds={15},universeIds={15},loadCount=0,
            game={id="zero",nameZh="零次游戏",nameEn="Zero Game"}},
    }
    local f=fixture({catalog=scripts,kind="MEMBER"})
    f.resize(1040,720)
    f.byName("TabAllGames").Activated:Fire()
    local function navPart(navId,partName)
        local nav=f.byName(navId)
        for _,o in ipairs(f.objects)do if not o.destroyed and o.Parent==nav and o.Name==partName then return o end end
        error("导航子控件缺失："..navId.."."..partName)
    end
    assert(f.byName("GameNav_current").LayoutOrder==1,"当前游戏固定排在首位")
    assert(f.byName("GameNav_hot-top").LayoutOrder==2,"累计 200 次的最热游戏排在第二位")
    assert(f.byName("GameNav_hot-mid").LayoutOrder==3,"95 次的次热游戏排在第三位")
    assert(f.byName("GameNav_cold").LayoutOrder==4,"3 次的冷门游戏排在第四位")
    assert(f.byName("GameNav_zero").LayoutOrder==5,"0 次游戏排在末尾")
    local accent=rb.Color3.fromRGB(240,100,75)
    assert(navPart("GameNav_hot-top","NavBadge").Text=="🔥 热门 #1" and navPart("GameNav_hot-top","NavBadge").TextColor3==accent)
    assert(navPart("GameNav_hot-mid","NavBadge").Text=="🔥 热门 #2" and navPart("GameNav_hot-mid","NavBadge").TextColor3==accent)
    assert(navPart("GameNav_cold","NavBadge").Text=="支持游戏")
    assert(navPart("GameNav_hot-top","NavSub").Text:find("200",1,true) and navPart("GameNav_hot-top","NavSub").Text:find("🔥",1,true))
    assert(navPart("GameNav_zero","NavSub").Text=="1 个支持脚本")
    -- 加载一次当前游戏脚本后切回全部游戏，热度和次数实时递增
    f.byName("TabCurrentGame").Activated:Fire()
    f.byName("ScriptCard_hall-7").Activated:Fire()
    untilTrue(function()return f.counter.starts==1 end)
    f.byName("TabAllGames").Activated:Fire()
    assert(navPart("GameNav_current","NavSub").Text:find("16",1,true),"执行后返回全部游戏立即反映最新次数")
end)
check("脚本好用不好用评价支持拉取状态、切换取消、权限边界与防误触加载",function()
    local scripts={
        {id="hall-7",gameId="demo",nameZh="当前好评脚本",nameEn="Good",enabled=true,placeIds={2},universeIds={1},helpfulCount=4,unhelpfulCount=1,
            game={id="demo",nameZh="当前游戏",nameEn="Demo"}},
        {id="hall-8",gameId="other",nameZh="他游预警脚本",nameEn="Warn",enabled=true,placeIds={88},universeIds={88},helpfulCount=1,unhelpfulCount=4,
            game={id="other",nameZh="其他游戏",nameEn="Other"}},
    }
    -- 1. 未登录点击评价弹授权提示且不加载脚本
    local unauth=fixture({catalog=scripts,noKey=true})
    unauth.byName("VoteHelpful").Activated:Fire()
    assert(unauth.byName("AuthPromptOverlay").Visible and unauth.counter.loads==0 and unauth.counter.feedbackPosts==0)
    -- 2. 登录后拉取已有评价，支持切换与取消，且点击或触摸评价按钮绝不误触脚本加载
    local f=fixture({catalog=scripts,kind="GAME",gameId="demo",initialFeedbacks={["hall-7"]="HELPFUL"}})
    untilTrue(function()return f.counter.feedbackLoads==1 end)
    local vh,vu,card=f.byName("VoteHelpful"),f.byName("VoteUnhelpful"),f.byName("ScriptCard_hall-7")
    assert(vh.Text=="👍 4" and vu.Text=="👎 1")
    assert(vh.BackgroundColor3==rb.Color3.fromRGB(27,56,46),"登录后高亮已有好评")
    -- 点击差评切换 HELPFUL -> UNHELPFUL，同时模拟父卡片同帧 Activated 不误触发加载
    vu.Activated:Fire()
    card.Activated:Fire()
    untilTrue(function()return f.counter.feedbackPosts==1 end)
    assert(f.counter.feedbackVotes[1].vote=="UNHELPFUL" and vh.Text=="👍 3" and vu.Text=="👎 2")
    assert(vu.BackgroundColor3==rb.Color3.fromRGB(72,34,38),"切换后高亮差评")
    assert(f.counter.loads==0 and f.counter.starts==0,"点击评价按钮不得触发脚本加载")
    -- 再次点击差评取消评价（CLEAR）
    vu.Activated:Fire()
    untilTrue(function()return f.counter.feedbackPosts==2 end)
    assert(f.counter.feedbackVotes[2].vote=="CLEAR" and vh.Text=="👍 3" and vu.Text=="👎 1")
    assert(f.counter.loads==0 and f.counter.starts==0)
    -- 移动端 Touch 落在 VoteHelpful 区域时，card 忽略触摸、仅触发投票
    card.AbsolutePosition=rb.Vector2.new(100,100);card.AbsoluteSize=rb.Vector2.new(200,140)
    vh.AbsolutePosition=rb.Vector2.new(200,190);vh.AbsoluteSize=rb.Vector2.new(40,20)
    local t={UserInputType=rb.Enum.UserInputType.Touch,Position=rb.Vector3.new(210,198,0)}
    card.InputBegan:Fire(t);vh.InputBegan:Fire(t)
    card.InputEnded:Fire(t);vh.InputEnded:Fire(t)
    untilTrue(function()return f.counter.feedbackPosts==3 end)
    assert(f.counter.feedbackVotes[3].vote=="HELPFUL" and vh.Text=="👍 4" and f.counter.loads==0)
    -- 关闭界面重开后保持评价高亮和计数
    f.close();f.client()
    assert(f.byName("VoteHelpful").Text=="👍 4" and f.byName("VoteHelpful").BackgroundColor3==rb.Color3.fromRGB(27,56,46))
    -- 3. 单游戏 Key 查看其他游戏脚本时不可评价；VIP 会员可跨游戏评价且低好评脚本标红预警
    f.byName("TabAllGames").Activated:Fire()
    f.byName("GameNav_other").Activated:Fire()
    local otherVu=f.byName("VoteUnhelpful")
    assert(otherVu.Text=="👎 4" and otherVu.TextColor3==rb.Color3.fromRGB(244,164,164),"低好评脚本差评按钮自动标红预警")
    otherVu.Activated:Fire()
    task.wait(0.05)
    assert(f.counter.feedbackPosts==3 and f.byName("SessionStatus").Text:find("未包含该游戏",1,true))
    local vip=fixture({catalog=scripts,kind="MEMBER"})
    untilTrue(function()return vip.counter.feedbackLoads==1 end)
    vip.byName("TabAllGames").Activated:Fire()
    vip.byName("GameNav_other").Activated:Fire()
    vip.byName("VoteHelpful").Activated:Fire()
    untilTrue(function()return vip.counter.feedbackPosts==1 end)
    assert(vip.counter.feedbackVotes[1].id=="hall-8" and vip.counter.feedbackVotes[1].vote=="HELPFUL" and vip.byName("VoteHelpful").Text=="👍 2")
    assert(vip.counter.loads==0)
end)
check("评价状态读取完成前保持等待，随后按真实 votes 字段取消已有评价",function()
    local scripts={{id="hall-7",gameId="demo",nameZh="授权检查",nameEn="Check",enabled=true,universeIds={1},placeIds={2},helpfulCount=1,unhelpfulCount=0}}
    local f=fixture({catalog=scripts,initialFeedbacks={["hall-7"]="HELPFUL"},delayFeedbackRead=0.15})
    f.byName("VoteHelpful").Activated:Fire()
    task.wait(0.03)
    assert(f.counter.feedbackPosts==0,"状态未同步时不猜测本次是投票还是取消")
    untilTrue(function()return f.byName("VoteHelpful").BackgroundColor3==rb.Color3.fromRGB(27,56,46) end)
    f.byName("VoteHelpful").Activated:Fire()
    untilTrue(function()return f.counter.feedbackPosts==1 end)
    assert(f.counter.feedbackVotes[1].vote=="CLEAR" and f.byName("VoteHelpful").Text=="👍 0")
    assert(f.counter.loads==0 and f.counter.starts==0 and #f.counter.kicks==0)
end)
check("评价状态读取失败后由用户点击重试，关闭恢复保持后台监控",function()
    local f=fixture({feedbackReadError="FEEDBACK_UNAVAILABLE"})
    untilTrue(function()return f.counter.feedbackLoads==1 end)
    f.byName("VoteHelpful").Activated:Fire()
    untilTrue(function()return f.counter.feedbackLoads==2 end)
    assert(f.counter.feedbackPosts==0 and #f.counter.kicks==0)
    f.close();f.client();f.server.feedbackReadError=nil
    f.byName("VoteHelpful").Activated:Fire()
    untilTrue(function()return f.counter.feedbackPosts==1 end)
    assert(f.counter.feedbackLoads==3 and f.counter.feedbackVotes[1].vote=="HELPFUL")
    assert(f.owner.alive and f.counter.logins==1 and f.counter.loads==0)
end)
check("请求默认声明 identity 防压缩乱码，并兼容缺 StatusCode 的 Success 响应与粘贴整段 HUB_KEY",function()
    local validKey = "RSH_" .. string.rep("x", 43)
    local sentKey = nil
    local f = fixture({noKey=true, expectedKey=validKey, transport=function(args)
        if args.Url:find("/catalog", 1, true) then
            assert(args.Headers and args.Headers["Accept-Encoding"] == "identity", "请求头须显式声明 Accept-Encoding: identity")
            return { Success = true, Body = serde.encode("json", { success = true, data = { scripts = {
                { id = "hall-7", gameId = "demo", nameZh = "兼容测试脚本", nameEn = "Compat", enabled = true, placeIds = { 2 }, universeIds = { 1 } }
            } } }) }
        elseif args.Url:find("/sessions", 1, true) and args.Method == "POST" then
            local decoded = serde.decode("json", args.Body)
            sentKey = decoded.key
            if decoded.key ~= validKey then
                return { StatusCode = 400, Body = serde.encode("json", { success = false, error = { code = "VALIDATION_ERROR" } }) }
            end
        end
    end})
    untilTrue(function() return pcall(f.byName, "ScriptCard_hall-7") end)
    -- 错误格式显示中文友好提示
    f.owner.submitKey("not-a-valid-key")
    untilTrue(function() return f.byName("SessionStatus").Text:find("Key 格式不正确", 1, true) ~= nil end)
    -- 粘贴带 getgenv().HUB_KEY = "..." 的整段代码自动提取 47 位合法 Key
    f.owner.submitKey('getgenv().HUB_KEY = "' .. validKey .. '"\nloadstring(game:HttpGet("https://github.com/test"))()')
    untilTrue(function() return f.counter.logins == 1 end)
    assert(sentKey == validKey, "应自动从整段加载代码中提取 47 位 RSH_ 卡密")
end)
check("request 加载目录失败时回退 game:HttpGet 并记住可用线路",function()
    local fallback = "https://edge.zldelf.cloud"
    local f = fixture({noKey=true, fallbackApi=fallback, primaryNetworkDown=true,
        transport=function(args)
            if args.Url:find("/catalog", 1, true) then return { StatusCode = 0, Body = "" } end
        end,
        httpGet=function(url)
            if url:find(fallback, 1, true) == 1 then
                return serde.encode("json", { success = true, data = { scripts = {
                    { id = "hall-7", gameId = "demo", nameZh = "HttpGet 兜底脚本", nameEn = "Fallback", enabled = true, placeIds = { 2 }, universeIds = { 1 } }
                } } })
            end
            error("primary HttpGet blocked")
        end,
    })
    untilTrue(function() return pcall(f.byName, "ScriptCard_hall-7") end)
    assert(#f.counter.httpGets == 2, "应依次尝试主线路与备用线路的 HttpGet 兜底")
    assert(f.byName("RetryCatalog").Visible == false)
end)
check("目录拉取失败（含已自动登录）显示错误与手动重试按钮，且支持自动退避恢复",function()
    -- 1. 已预填 HUB_KEY 自动登录成功但目录双路失败 -> 仍显示目录错误和 RetryCatalog 按钮，点击重试即恢复
    local failCatalog = true
    local f1 = fixture({fallbackApi=edge, transport=function(args)
        if args.Url:find("/catalog", 1, true) and failCatalog then
            return { StatusCode = 503, Body = "" }
        end
    end})
    untilTrue(function() return f1.counter.logins == 1 and f1.byName("RetryCatalog").Visible end)
    assert(f1.byName("OperationStatus").Text:find("目录加载失败", 1, true), "即使已授权也要在主区提示目录失败")
    assert(f1.byName("RetryCatalog").Size.Y.Offset >= 44)
    failCatalog = false
    f1.byName("RetryCatalog").Activated:Fire()
    untilTrue(function() return f1.counter.catalogs == 1 and f1.byName("RetryCatalog").Visible == false end)
    assert(f1.byName("ScriptCard_hall-7") ~= nil)
    -- 2. 未点击手动重试时，3 秒后自动退避重拉并恢复
    local failAuto = true
    local f2 = fixture({noKey=true, transport=function(args)
        if args.Url:find("/catalog", 1, true) and failAuto then
            return { StatusCode = 503, Body = "" }
        end
    end})
    untilTrue(function() return f2.byName("RetryCatalog").Visible end)
    failAuto = false
    f2.advanceClock(3.2)
    untilTrue(function() return f2.counter.catalogs == 1 and f2.byName("RetryCatalog").Visible == false end)
    assert(f2.byName("ScriptCard_hall-7") ~= nil)
end)
check("每日更新滚动轮播条展示、自动轮播、点击直达与全部更新弹窗",function()
    -- 1. 旧后端无 updatedAt 字段时，轮播条自动隐藏不占空间
    local fLegacy = fixture({noKey=true})
    assert(not fLegacy.byName("DailyUpdateBar").Visible, "无更新时间元数据时自动隐藏每日更新条")
    -- 2. 有 updatedAt 时显示顶部紧凑轮播条并自动按时间倒序轮播
    local scripts = {
        { id="hall-21", gameId="garden", nameZh="全自动收菜", nameEn="AutoFarm", enabled=true, placeIds={99}, universeIds={88},
          updatedAt="2027-04-08T16:00:00.000Z", publishedAt="2027-04-08T16:00:00.000Z", revision=1,
          game={ id="garden", nameZh="种植花园", nameEn="Grow a Garden" } },
        { id="hall-22", gameId="common", nameZh="通用飞行加速", nameEn="Fly", enabled=true, universal=true, placeIds={}, universeIds={},
          updatedAt="2027-04-08T14:00:00.000Z", publishedAt="2027-04-01T10:00:00.000Z", revision=4 },
        { id="hall-7", gameId="demo", nameZh="当前游戏老脚本", nameEn="Current", enabled=true, placeIds={2}, universeIds={1},
          updatedAt="2027-04-05T08:00:00.000Z", publishedAt="2027-04-01T08:00:00.000Z", revision=2,
          game={ id="demo", nameZh="测试主游", nameEn="Demo Game" } },
    }
    local f = fixture({catalog=scripts, noKey=true})
    local bar = f.byName("DailyUpdateBar")
    assert(bar.Visible, "有更新时间时应展示每日更新滚动条")
    assert(f.byName("DailyUpdateCounter").Text == "1/3")
    assert(f.byName("DailyUpdateSlotA_Tag").Text == "上新")
    assert(f.byName("DailyUpdateSlotA_Summary").Text:find("种植花园 · 全自动收菜", 1, true))
    assert(f.byName("DailyUpdateSlotA_Time").Text == "刚刚")
    assert(f.byName("DailyUpdateBadge").Text:find("+1", 1, true))
    -- 校验三端分辨率下轮播条位于 Tab 栏下方、详情卡/画廊上方且无重叠
    for _, size in ipairs({{1040,720},{900,580},{793,311},{627,297},{640,300}}) do
        f.resize(size[1], size[2])
        local tab, detail, grid = f.byName("TabCurrentGame"), f.byName("GameDetailCard"), f.byName("ScriptGrid")
        assert(tab.Position.Y.Offset + tab.Size.Y.Offset < bar.Position.Y.Offset)
        assert(bar.Position.Y.Offset + bar.Size.Y.Offset < detail.Position.Y.Offset)
        assert(grid.Size.Y.Offset >= 24 + f.byName("CurrentCardLayout").CellSize.Y.Offset + 4)
    end
    -- 自动轮播切到第 2 条（通用脚本更新）
    f.advanceClock(4.0)
    untilTrue(function() return f.byName("DailyUpdateCounter").Text == "2/3" end)
    assert(f.byName("DailyUpdateSlotB_Tag").Text == "更新")
    assert(f.byName("DailyUpdateSlotB_Summary").Text:find("通用脚本 · 通用飞行加速", 1, true))
    -- 点击轮播条直接定位并高亮该通用脚本
    f.byName("DailyUpdateViewport").Activated:Fire()
    local card22 = f.byName("ScriptCard_hall-22")
    assert(card22 ~= nil and f.byName("SessionStatus").Text:find("通用飞行加速", 1, true))
    local highlightedStroke = nil
    for _, o in ipairs(f.objects) do if not o.destroyed and o.Parent == card22 and o.ClassName == "UIStroke" then highlightedStroke = o end end
    assert(highlightedStroke and highlightedStroke.Thickness == 2 and highlightedStroke.Color == rb.Color3.fromRGB(240, 100, 75), "跳转后目标卡片应高亮边框")
    -- 点击“全部 ›”展开最近更新弹窗，点击第 1 条直达其他游戏“种植花园”详情页
    f.byName("DailyUpdateAllBtn").Activated:Fire()
    assert(f.byName("UpdateListOverlay").Visible)
    f.byName("UpdateRow_1").Activated:Fire()
    assert(not f.byName("UpdateListOverlay").Visible)
    assert(f.byName("LibraryTitle").Text == "种植花园" and f.byName("ScriptCard_hall-21") ~= nil)
end)
check("收起后的悬浮按钮支持鼠标/触控拖动、边界限制与防误触展开",function()
    local f = fixture({noKey=true})
    f.resize(940, 500)
    f.byName("RSZH_Hub").AbsoluteSize = rb.Vector2.new(1000, 600)
    f.click("收起")
    local panel, toggle = f.byName("HubWindow"), f.byName("ToggleHub")
    assert(toggle.Visible and not panel.Visible)
    assert(toggle.Position.X.Scale == 1 and toggle.Position.X.Offset == -132 and toggle.Position.Y.Offset == 12)
    -- 1. 鼠标拖动 > 8px：移动悬浮按钮，松手后紧随的 Activated 不误触展开
    local mouse = {UserInputType=rb.Enum.UserInputType.MouseButton1, Position=rb.Vector3.new(900, 30, 0)}
    toggle.InputBegan:Fire(mouse)
    f.inputService.InputChanged:Fire({UserInputType=rb.Enum.UserInputType.MouseMovement, Position=rb.Vector3.new(700, 150, 0)})
    assert(toggle.Position.X.Offset == -332 and toggle.Position.Y.Offset == 132, "鼠标拖动应按位移更新悬浮窗位置")
    f.inputService.InputEnded:Fire(mouse)
    toggle.Activated:Fire()
    assert(toggle.Visible and not panel.Visible, "拖动刚结束时的释放事件不应误触展开 Hub")
    -- 2. 拖动超出屏幕边界时强制限制在屏内（保留 8px 边距）
    local touch = {UserInputType=rb.Enum.UserInputType.Touch, Position=rb.Vector3.new(700, 150, 0)}
    toggle.InputBegan:Fire(touch)
    -- 另一根手指不接管拖动
    f.inputService.InputChanged:Fire({UserInputType=rb.Enum.UserInputType.Touch, Position=rb.Vector3.new(100, 100, 0)})
    assert(toggle.Position.X.Offset == -332 and toggle.Position.Y.Offset == 132, "多指触控时其他手指不接管悬浮窗拖动")
    touch.Position = rb.Vector3.new(-5000, -5000, 0); f.inputService.InputChanged:Fire(touch)
    assert(1000 + toggle.Position.X.Offset == 8 and toggle.Position.Y.Offset == 8, "左上边界限制为 8px")
    touch.Position = rb.Vector3.new(5000, 5000, 0); f.inputService.InputChanged:Fire(touch)
    assert(1000 + toggle.Position.X.Offset == 1000 - 116 - 8 and toggle.Position.Y.Offset == 600 - 44 - 8, "右下边界不移出屏幕")
    f.inputService.InputEnded:Fire(touch)
    -- 3. 过了防误触窗口后轻点可正常展开，且再次收起时保留位置并随窗口缩放重夹紧
    f.advanceClock(0.3)
    toggle.Activated:Fire()
    assert(panel.Visible and not toggle.Visible, "拖动结束后正常点击应展开 Hub")
    f.click("收起")
    assert(toggle.Visible and 1000 + toggle.Position.X.Offset == 876 and toggle.Position.Y.Offset == 548, "再次收起保留上次拖动位置")
    f.byName("RSZH_Hub").AbsoluteSize = rb.Vector2.new(640, 320)
    f.byName("HubViewport"):GetPropertyChangedSignal("AbsoluteSize"):Fire()
    assert(640 + toggle.Position.X.Offset <= 640 - 116 - 8 and toggle.Position.Y.Offset <= 320 - 44 - 8, "屏幕变小时悬浮按钮自动重夹紧不丢失")
end)
check("Protocol v2 密文传输保密性、篡改标签与回显不匹配拒绝执行",function()
    local f = fixture()
    f.play()
    untilTrue(function() return f.counter.starts == 1 end)
    assert(#f.counter.rawLoadBodies == 1)
    assert(f.counter.rawLoadBodies[1]:find("chacha20-hmac-sha256-v1", 1, true) ~= nil, "load 响应应为加密信封")
    assert(f.counter.rawLoadBodies[1]:find("原脚本不接收 Hub 参数", 1, true) == nil, "load 传输报文不得包含明文源码")
    assert(f.counter.sources[1] == originalSource, "客户端内存解密后应准确还原脚本源码")

    local badTag = fixture({tamperLoadTag=true})
    badTag.play()
    untilTrue(function() return badTag.byName("SessionStatus").Text:find("服务响应异常", 1, true) ~= nil end)
    assert(#badTag.counter.sources == 0 and badTag.counter.starts == 0 and #badTag.counter.kicks == 0, "tag 篡改应拒绝执行且不误踢")

    local badNonce = fixture({tamperLoadNonce="00000000000000000000000000000000"})
    badNonce.play()
    untilTrue(function() return badNonce.byName("SessionStatus").Text:find("服务响应异常", 1, true) ~= nil end)
    assert(#badNonce.counter.sources == 0 and badNonce.counter.starts == 0, "回显 nonce 不匹配应拒绝执行")

    local badId = fixture({tamperLoadId="hall-999"})
    badId.play()
    untilTrue(function() return badId.byName("SessionStatus").Text:find("服务响应异常", 1, true) ~= nil end)
    assert(#badId.counter.sources == 0 and badId.counter.starts == 0, "回显 scriptId 不匹配应拒绝执行")
end)
check("Protocol v2 时钟偏差自动经 /api/hub/ping 校准并重试登录与加载",function()
    local f = fixture({omitCatalogServerTime=true, enforceClockSkew=true, serverTimeOffset=1000})
    untilTrue(function() return f.byName("SessionStatus").Text:find("授权有效", 1, true) ~= nil end)
    assert(f.counter.logins == 2 and f.counter.pings == 1, "登录遇 HUB_CLOCK_SKEW 应自动调 ping 校时后重试")

    f.server.serverTimeOffset = 2200
    f.play()
    untilTrue(function() return f.counter.starts == 1 end)
    assert(f.counter.loads == 2 and f.counter.pings == 2, "加载遇 HUB_CLOCK_SKEW 应自动调 ping 校时后重试")
end)
check("Protocol v2 客户端版本过旧返回 426 时展示明确升级提示",function()
    local f = fixture({loginError="HUB_CLIENT_UPGRADE_REQUIRED"})
    assert(f.byName("SessionStatus").Text:find("Hub 版本已过期", 1, true) ~= nil)
    assert(#f.counter.kicks == 0 and f.counter.loads == 0)
end)
check("Protocol v2 503 脚本源不可用不回退备用线路，登录网络重试后遇时钟偏差可自动校时",function()
    local edgeUrl = "https://edge.zldelf.cloud"
    local loadCalls = 0
    local f = fixture({
        fallbackApi = edgeUrl,
        transport = function(args)
            if args.Url:find("/load", 1, true) then
                loadCalls += 1
                return { StatusCode = 503, Body = serde.encode("json", { success = false, error = { code = "HUB_SCRIPT_SOURCE_UNAVAILABLE" } }) }
            end
        end,
    })
    f.play()
    untilTrue(function() return f.byName("SessionStatus").Text:find("脚本源暂时不可用", 1, true) ~= nil end)
    assert(loadCalls == 1 and #f.counter.sources == 0 and #f.counter.kicks == 0, "结构化 503 应直接提示用户而不向备用线路重放同一 nonce")

    local f2 = fixture({
        loginNetworkOnce = true,
        omitCatalogServerTime = true,
        enforceClockSkew = true,
        serverTimeOffset = 1000,
    })
    untilTrue(function() return f2.byName("SessionStatus").Text:find("授权有效", 1, true) ~= nil end)
    assert(f2.counter.logins == 3 and f2.counter.pings == 1, "首次网络失败重试遇 HUB_CLOCK_SKEW 后应自动经 /ping 校时再登录成功")

    -- 模拟主线响应丢包但服务端已消费首个 nonce，切到备用线重试应重新生成 nonce 并一次成功（不触发 409 HUB_REQUEST_REPLAY）
    local seenLoadNonces = {}
    local loadNonces = {}
    local droppedPrimaryLoad = false
    local f3 = fixture({
        fallbackApi = edgeUrl,
        transport = function(args)
            if args.Url:find("/load", 1, true) then
                local body = serde.decode("json", args.Body)
                table.insert(loadNonces, body.nonce)
                if seenLoadNonces[body.nonce] then
                    return { StatusCode = 409, Body = serde.encode("json", { success = false, error = { code = "HUB_REQUEST_REPLAY" } }) }
                end
                seenLoadNonces[body.nonce] = true
                if not droppedPrimaryLoad and args.Url:find(edgeUrl, 1, true) ~= 1 then
                    droppedPrimaryLoad = true
                    return { StatusCode = 0, Body = "" }
                end
            end
        end,
    })
    f3.play()
    untilTrue(function() return f3.counter.starts == 1 end)
    assert(#loadNonces == 2 and loadNonces[1] ~= loadNonces[2], "换线重试 /load 必须生成全新 nonce 与签名")
    assert(f3.counter.loads == 1 and #f3.counter.kicks == 0)
end)
check("心跳阻塞超过12秒仍可接纳晚到200续租且严格限制最大并发在途数",function()
    local edgeUrl = "https://edge.zldelf.cloud"
    local hbCalls, inFlight, maxInFlight = 0, 0, 0
    local releasePrimary, releaseAlt = false, false
    local f = fixture({
        fallbackApi = edgeUrl,
        transport = function(args)
            if args.Url:find("/heartbeat", 1, true) then
                hbCalls += 1
                local body = serde.decode("json", args.Body)
                if hbCalls == 1 then
                    return nil
                end
                inFlight += 1
                if inFlight > maxInFlight then maxInFlight = inFlight end
                if args.Url:find(edgeUrl, 1, true) == 1 then
                    while not releaseAlt do task.wait(0.01) end
                else
                    while not releasePrimary do task.wait(0.01) end
                end
                inFlight -= 1
                return {
                    StatusCode = 200,
                    Body = serde.encode("json", {
                        success = true,
                        data = { sessionId = "fixture", sequence = body.sequence, remainingLeaseSeconds = 300, kind = "GAME", gameId = "demo" },
                    }),
                }
            end
        end,
    })
    untilTrue(function() return hbCalls == 1 end)
    task.wait(0.1)
    -- 第 2 次心跳进入主线阻塞，12 秒后并行探测备线，期间在途并发不得超过 2
    f.advanceClock(33)
    untilTrue(function() return hbCalls == 2 and inFlight == 1 end)
    f.advanceClock(13)
    untilTrue(function() return hbCalls == 3 and inFlight == 2 end)
    -- 再跨过等待窗口与重试间隔，不得继续向已堵死的通道叠加第 4 条心跳
    f.advanceClock(15)
    task.wait(0.3)
    assert(hbCalls == 3 and maxInFlight == 2, "双路均在途时不得继续堆积新心跳")
    -- 阻塞 28 秒后主线终于返回 200（远超旧版 12 秒取消上限），应接纳续租而非丢弃
    releasePrimary = true
    untilTrue(function() return inFlight == 1 end)
    -- 推进时钟超过初始 300 秒租约，验证已由晚到 200 续租成功（未误踢）
    releaseAlt = true
    untilTrue(function() return inFlight == 0 end)
    task.wait(0.1)
    -- 第 2/3 次心跳分别在 t=33 和 t=46 发出，续租至 t=346；推进至 t=310 应仍存活
    f.advanceClock(249)
    task.wait(0.25)
    assert(f.owner.alive and #f.counter.kicks == 0, "超过12秒才返回的200心跳应成功续租")
end)
check("心跳连续失败按 3s->6s->12s->20s 指数退避，恢复后重置为正常周期",function()
    local f = fixture({ fallbackApi = "https://edge.zldelf.cloud", networkHeartbeat = true, lease = 300 })
    untilTrue(function() return f.counter.heartbeats == 2 end)
    task.wait(0.1)
    -- 第 1 轮双路均失败后退避 3s
    f.advanceClock(2.5); task.wait(0.25)
    assert(f.counter.heartbeats == 2, "首次失败 2.5s 内不应提前重试")
    f.advanceClock(1.0)
    untilTrue(function() return f.counter.heartbeats == 4 end)
    task.wait(0.1)
    -- 第 2 轮失败后退避 6s
    f.advanceClock(5.0); task.wait(0.25)
    assert(f.counter.heartbeats == 4, "二次失败应退避 6s 而非固定 3s")
    f.advanceClock(1.5)
    untilTrue(function() return f.counter.heartbeats == 6 end)
    task.wait(0.1)
    -- 第 3 轮失败后退避 12s
    f.advanceClock(10.5); task.wait(0.25)
    assert(f.counter.heartbeats == 6, "三次失败应退避 12s")
    f.advanceClock(2.0)
    untilTrue(function() return f.counter.heartbeats == 8 end)
    task.wait(0.1)
    -- 第 4 轮失败后退避 20s，随后网络恢复
    f.server.networkHeartbeat = false
    f.advanceClock(18.0); task.wait(0.25)
    assert(f.counter.heartbeats == 8, "四次失败应退避 20s")
    f.advanceClock(2.5)
    untilTrue(function() return f.counter.heartbeats == 9 end)
    task.wait(0.1)
    -- 成功后重置回 28-32s 周期：20s 内不再额外发心跳
    f.advanceClock(20.0); task.wait(0.25)
    assert(f.counter.heartbeats == 9 and f.owner.alive and #f.counter.kicks == 0)
end)
check("晚到旧主线200不回滚已切换的备线，晚到401顶号仍立即断开",function()
    local edgeUrl = "https://edge.zldelf.cloud"
    local hbUrls = {}
    local releaseOldPrimary = false
    local oldDone = false
    local f = fixture({
        fallbackApi = edgeUrl,
        transport = function(args)
            if args.Url:find("/heartbeat", 1, true) then
                table.insert(hbUrls, args.Url)
                local idx = #hbUrls
                local body = serde.decode("json", args.Body)
                if idx == 2 then
                    while not releaseOldPrimary do task.wait(0.01) end
                    oldDone = true
                    return {
                        StatusCode = 200,
                        Body = serde.encode("json", {
                            success = true,
                            data = { sessionId = "fixture", sequence = body.sequence, remainingLeaseSeconds = 300, kind = "GAME", gameId = "demo" },
                        }),
                    }
                end
            end
        end,
    })
    untilTrue(function() return #hbUrls == 1 end)
    task.wait(0.1)
    f.advanceClock(33)
    untilTrue(function() return #hbUrls == 2 end)
    -- 主线卡住超过 12s，备用线立即接管并成功
    f.advanceClock(13)
    untilTrue(function() return #hbUrls == 3 end)
    task.wait(0.1)
    assert(hbUrls[3]:find(edgeUrl, 1, true) == 1)
    -- 较早发出的慢主线晚到 200 后，不得把 activeApi 覆写回慢主线
    releaseOldPrimary = true
    untilTrue(function() return oldDone end)
    task.wait(0.1)
    f.advanceClock(33)
    untilTrue(function() return #hbUrls == 4 end)
    assert(hbUrls[4]:find(edgeUrl, 1, true) == 1, "晚到旧主线不应把活跃线路回退为慢主线")

    -- 晚到心跳若返回明确 401 顶号错误，仍须立刻终止本局
    local releaseRevoked = false
    local calls2 = 0
    local f2 = fixture({
        fallbackApi = edgeUrl,
        transport = function(args)
            if args.Url:find("/heartbeat", 1, true) then
                calls2 += 1
                if calls2 == 2 then
                    while not releaseRevoked do task.wait(0.01) end
                    return { StatusCode = 401, Body = serde.encode("json", { success = false, error = { code = "HUB_SESSION_REPLACED" } }) }
                end
            end
        end,
    })
    untilTrue(function() return calls2 == 1 end)
    task.wait(0.1)
    f2.advanceClock(33)
    untilTrue(function() return calls2 == 2 end)
    f2.advanceClock(13)
    untilTrue(function() return calls2 == 3 end)
    task.wait(0.1)
    releaseRevoked = true
    untilTrue(function() return #f2.counter.kicks == 1 end)
    assert(not f2.owner.alive and f2.counter.kicks[1]:find("其他实例或设备", 1, true))
end)
check("心跳请求永久挂死达 45 秒硬超时后释放并发槽并恢复续租",function()
    local calls = 0
    local f = fixture({
        fallbackApi = "https://edge.zldelf.cloud",
        transport = function(args)
            if args.Url:find("/heartbeat", 1, true) then
                calls += 1
                if calls == 2 or calls == 3 then
                    task.wait(120)
                end
            end
        end,
    })
    untilTrue(function() return calls == 1 end)
    task.wait(0.1)
    f.advanceClock(33)
    untilTrue(function() return calls == 2 end)
    -- 主线挂死超过 12s，探测备用线，两路并发槽占满
    f.advanceClock(13)
    untilTrue(function() return calls == 3 end)
    -- 挂死未满 45s 硬超时前（主线 33s、备线 20s），不得再叠加第 4 条请求
    f.advanceClock(20); task.wait(0.25)
    assert(calls == 3, "双路在途未达硬超时前不应并发堆叠")
    -- 主线超过 45 秒硬超时后释放并发槽，自动发出第 4 条心跳并成功续租
    f.advanceClock(15)
    untilTrue(function() return calls == 4 end)
    task.wait(0.1)
    assert(f.owner.alive and #f.counter.kicks == 0)
end)
check("主线挂起且备线瞬断时，下一轮直接探测空闲备线而非重复占满挂死主线",function()
    local edgeUrl = "https://edge.zldelf.cloud"
    local hbUrls = {}
    local edgeDown = true
    local f = fixture({
        fallbackApi = edgeUrl,
        transport = function(args)
            if args.Url:find("/heartbeat", 1, true) then
                table.insert(hbUrls, args.Url)
                local idx = #hbUrls
                if idx == 1 then return nil end
                if args.Url:find(edgeUrl, 1, true) == 1 then
                    if edgeDown then return { StatusCode = 503, Body = "" } end
                    return nil
                else
                    task.wait(120)
                end
            end
        end,
    })
    untilTrue(function() return #hbUrls == 1 end)
    task.wait(0.1)
    f.advanceClock(33)
    untilTrue(function() return #hbUrls == 2 end)
    -- 主线挂起 12s 后探测备线，备线快速 503 释放槽位，此时主线仍在途
    f.advanceClock(13)
    untilTrue(function() return #hbUrls == 3 end)
    task.wait(0.1)
    assert(hbUrls[3]:find(edgeUrl, 1, true) == 1)
    -- 备线恢复后，3s 退避到期应直接探测空闲备线而非继续往已挂死主线塞第 2 条请求
    edgeDown = false
    f.advanceClock(3.5)
    untilTrue(function() return #hbUrls == 4 end)
    task.wait(0.1)
    assert(hbUrls[4]:find(edgeUrl, 1, true) == 1, "主线仍在途时下一轮应直接探测空闲备线")
    assert(f.owner.alive and #f.counter.kicks == 0)
end)
check("连续多次失败进入最后6秒临期仍收紧至3秒抢救续租",function()
    local f = fixture({ fallbackApi = "https://edge.zldelf.cloud", networkHeartbeat = true, lease = 25 })
    -- 第 1 轮失败 (t=0, remaining=25, delay=3)
    untilTrue(function() return f.counter.heartbeats == 2 end); task.wait(0.1)
    f.advanceClock(3.5)
    -- 第 2 轮失败 (t=3.5, remaining=21.5, delay=6)
    untilTrue(function() return f.counter.heartbeats == 4 end); task.wait(0.1)
    f.advanceClock(6.5)
    -- 第 3 轮失败 (t=10, remaining=15, delay=min(12, 4.5)=4.5)
    untilTrue(function() return f.counter.heartbeats == 6 end); task.wait(0.1)
    f.advanceClock(5.0)
    -- 第 4 轮失败 (t=15, remaining=10, delay=min(20, 3)=3)
    untilTrue(function() return f.counter.heartbeats == 8 end); task.wait(0.1)
    f.advanceClock(4.5)
    -- 第 5 轮失败进入最后 5.5 秒（<= 6s），旧逻辑会跳过 clamp 睡 20s 导致被踢；修复后收紧至 3s
    untilTrue(function() return f.counter.heartbeats == 10 end); task.wait(0.1)
    f.server.networkHeartbeat = false
    f.advanceClock(3.5)
    untilTrue(function() return f.counter.heartbeats == 11 end); task.wait(0.1)
    assert(f.owner.alive and #f.counter.kicks == 0, "租约剩余<=6秒时应仍按3秒抢救续租成功")
end)
check("最近购买气泡仅对未校验/单游用户弹出，支持跳转官网、收起隐藏、点×静默及 VIP 自动隐藏",function()
    local items = {
        { buyerMask="131****7030", action="购买了", itemLabel="种植花园 · 30天 Key", itemType="HUB_GAME_KEY", gameId="roblox-12345", occurredAt="2027-04-08T15:57:00.000Z" },
        { buyerMask="188****2049", action="开通了", itemLabel="全游戏 VIP（1个月）", itemType="VIP_REDEEM", gameId=nil, occurredAt="2027-04-08T15:40:00.000Z" },
    }
    -- 1. 未校验 Key 用户：3s 后弹出第 1 条、点击跳转带 gameId 的商店、4.5s 后隐藏并轮播到第 2 条、收起隐藏、点 × 静默
    local f = fixture({noKey=true, withOpenBrowser=true, recentPurchases=items})
    untilTrue(function() return f.counter.recentPurchases == 1 end)
    local bubble = f.byName("PurchaseBubble")
    assert(not bubble.Visible, "初始 3 秒内不立即弹出购买气泡")
    f.advanceClock(3.2)
    untilTrue(function() return bubble.Visible end)
    assert(f.byName("PurchaseBubbleTitle").Text == "131****7030 购买了 种植花园 · 30天 Key")
    assert(f.byName("PurchaseBubbleSub").Text:find("3分钟前", 1, true) or f.byName("PurchaseBubbleSub").Text:find("刚刚", 1, true))
    -- 校验桌面与手机紧凑端气泡不超出窗口且不覆盖结束本局按钮
    for _, screen in ipairs({{1040,720},{793,311},{640,300}}) do
        f.resize(screen[1], screen[2])
        local win, stop = f.byName("HubWindow"), f.byName("EndSession")
        assert(bubble.Position.X.Offset >= 0 and bubble.Position.X.Offset + bubble.Size.X.Offset <= win.Size.X.Offset)
        assert(bubble.Position.Y.Offset >= 0 and bubble.Position.Y.Offset + bubble.Size.Y.Offset <= win.Size.Y.Offset)
        local apart = bubble.Position.Y.Offset + bubble.Size.Y.Offset <= stop.Position.Y.Offset
            or bubble.Position.X.Offset >= stop.Position.X.Offset + stop.Size.X.Offset
        assert(apart, "购买气泡不覆盖结束本局按钮")
    end
    f.byName("PurchaseBubbleBody").Activated:Fire()
    assert(#f.counter.openedUrls == 1 and f.counter.openedUrls[1]:find("store?gameId=roblox-12345", 1, true), "点击气泡应跳转对应游戏商店")
    -- 4.5s 后自动隐藏，间隔 12.5s 后弹出第 2 条
    f.advanceClock(4.7)
    untilTrue(function() return not bubble.Visible end)
    f.advanceClock(12.5)
    untilTrue(function() return bubble.Visible end)
    assert(f.byName("PurchaseBubbleTitle").Text == "188****2049 开通了 全游戏 VIP（1个月）")
    -- 收起窗口立即隐藏气泡
    f.click("收起")
    assert(not bubble.Visible, "收起窗口时购买气泡应立即隐藏")
    f.byName("ToggleHub").Activated:Fire()
    f.advanceClock(13.0)
    untilTrue(function() return bubble.Visible end)
    -- 点击 × 关闭后本轮不再弹出
    f.byName("PurchaseBubbleClose").Activated:Fire()
    assert(not bubble.Visible)
    f.advanceClock(20.0); task.wait(0.25)
    assert(not bubble.Visible, "点击 × 后当前会话不再弹出购买气泡")

    -- 2. 单游戏 Key 用户也展示购买气泡
    local fGame = fixture({kind="GAME", gameId="demo", recentPurchases=items})
    untilTrue(function() return fGame.counter.logins == 1 and fGame.counter.recentPurchases == 1 end)
    fGame.advanceClock(3.2)
    untilTrue(function() return fGame.byName("PurchaseBubble").Visible end)

    -- 3. 全游戏 VIP 会员不弹出购买气泡；且接口失败时静默降级不影响核心流程
    local fVip = fixture({kind="MEMBER", recentPurchases=items})
    untilTrue(function() return fVip.counter.logins == 1 and fVip.counter.catalogs == 1 end)
    fVip.advanceClock(10.0); task.wait(0.25)
    assert(not fVip.byName("PurchaseBubble").Visible, "全游戏 VIP 不展示购买气泡")

    local fErr = fixture({noKey=true, recentPurchasesError="UPSTREAM_UNAVAILABLE"})
    untilTrue(function() return fErr.counter.catalogs == 1 and fErr.counter.recentPurchases >= 1 end)
    fErr.advanceClock(5.0); task.wait(0.25)
    assert(not fErr.byName("PurchaseBubble").Visible and fErr.byName("ScriptCard_hall-7") ~= nil, "购买气泡接口异常时应静默降级")
end)
print("通过："..passed.." 项界面/监控解耦、原样加载、授权失效断开与竞态回归；Kick 为本地替身")

-- 模拟 Kick 不销毁测试 VM；仅在全部检查通过后结束夹具进程，不宣称回收原脚本任务。
process.exit(0)

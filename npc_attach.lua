--!nocheck
--[[
    AutoEverything
    One script for the connected Potassium client.

    Lobby / main game are detected from the place id.  The main-game half is
    state driven: it listens to the game's own remote events, plays battles by
    scoring every usable action against the live BattleState, answers timed
    defence prompts, and advances the adventure screens (ready, path votes,
    path-event mini games, camp, travel, results).

    The script only uses the stock game remotes and the shared game catalogs.
    No files, hooks or exploits are required beyond the executor itself.

    Stop it with:  getgenv().AutoEverything.stop()
]]

local CONFIG = {
    AutoGathering = true,
    AutoBattle = true,
    AutoDodge = true,
    AutoVote = true,
    AutoPathEvent = true,
    AutoCamp = true,
    AutoTravel = true,
    AutoEndScreen = true,
    AutoCutscene = true,
    AutoDuel = true,
    AutoDialogue = true,
    RiskAware = true,
    AlwaysSnowPath = true,
    AutoLobby = true,
    AutoClaims = true,
    AutoLobbyTree = true,
    AutoPickSubclass = true,
    PreferredSubclass = "Random",
    AutoInvestStats = true,
    PreferredStat = "Constitution",
    AutoWheel = true,
    AutoSpins = true,
    UseNormalSpins = true,
    UseLuckySpins = true,
    AutoParty = true,
    -- 0 uses all owned normal/lucky race spins before starting the adventure.
    -- Set a positive number to do only that many per lobby visit.
    MaxAutoSpins = 0,
    -- Discord-compatible webhook status updates (Books + winter event assets).
    WebhookUrl = "",
    WebhookEnabled = true,
    WebhookInterval = 30,
    WebhookOnChange = true,
    -- Optional fine-grained switches (all default on, toggle freely in WindUI).
    ClaimDaily = true,
    ClaimPlaytime = true,
    ClaimQuests = true,
    ClaimXmas = true,
    ClaimBestiary = true,
    ClaimGroupChest = true,
    WheelHourly = true,
    WheelDaily = true,
    WheelExtra = true,
    CampHeal = true,
    CampFeast = true,
    CampSharpen = true,
    AutoCampCraft = true,
    AutoCampEquip = true,
    Region1XFarm = true,
    -- Per-slot targets chosen in the Loadout tab, stored as JSON text
    -- (e.g. {"Weapon":"Plaguebound Tome"}). Blank slot = auto best gear.
    LoadoutSlots = "{}",
    -- Comma-separated boss names or card/event keywords to favour; empty = normal risk-aware choices.
    PreferredBosses = "",
    -- Prefer harder / richer paths while healthy; a low-HP party picks safer cards.
    PreferHighReward = true,
    -- Set to false if you do not want the script to write its small debug log.
    WriteLogFile = true,
    LogFile = "auto_everything.log",
    Verbose = true,
}

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Workspace = game:GetService("Workspace")
local HttpService = game:GetService("HttpService")
local LocalPlayer = Players.LocalPlayer
local MyUnitId = "P" .. LocalPlayer.UserId

-- WindUI options are persisted here. Every toggle / slider calls setOption,
-- and executing the script again reloads the file before building the panel.
local OPTIONS_FILE = "AutoEverything_options.json"
local function saveOptions()
    if typeof(writefile) ~= "function" then return false end
    local out = {}
    for k, v in pairs(CONFIG) do
        local t = type(v)
        if t == "boolean" or t == "number" or t == "string" then out[k] = v end
    end
    local ok = pcall(writefile, OPTIONS_FILE, HttpService:JSONEncode(out))
    return ok
end
local function loadOptions()
    if typeof(isfile) ~= "function" or typeof(readfile) ~= "function" then return end
    if not isfile(OPTIONS_FILE) then return end
    local okRead, raw = pcall(readfile, OPTIONS_FILE)
    if not okRead or type(raw) ~= "string" or raw == "" then return end
    local okDecode, saved = pcall(HttpService.JSONDecode, HttpService, raw)
    if not okDecode or type(saved) ~= "table" then return end
    for k, v in pairs(saved) do
        if type(CONFIG[k]) == type(v) and (type(v) == "boolean" or type(v) == "number" or type(v) == "string") then
            CONFIG[k] = v
        end
    end
end
loadOptions()
local function setOption(key, value)
    CONFIG[key] = value
    saveOptions()
end

--==============================================================
-- Logging / tiny utilities
--==============================================================
local logLines = {}
local function log(fmt, ...)
    local ok, msg = pcall(string.format, fmt, ...)
    if not ok then msg = tostring(fmt) end
    local line = string.format("[%s] %s", os.date("%H:%M:%S"), tostring(msg))
    logLines[#logLines + 1] = line
    if #logLines > 250 then table.remove(logLines, 1) end
    if CONFIG.Verbose then pcall(print, "[AutoEverything] " .. tostring(msg)) end
    if CONFIG.WriteLogFile and typeof(writefile) == "function" then
        pcall(writefile, CONFIG.LogFile, table.concat(logLines, "\n"))
    end
end

local function has(list, value)
    if type(list) ~= "table" then return false end
    for _, v in ipairs(list) do if v == value then return true end end
    return false
end

local function findUnit(B, id)
    for _, u in ipairs((B and B.units) or {}) do
        if u.id == id then return u end
    end
    return nil
end

local function copyList(list)
    local out = {}
    for i, v in ipairs(list or {}) do out[i] = v end
    return out
end

local function seqKey(a, b, c)
    return tostring(a) .. ":" .. tostring(b) .. ":" .. tostring(c)
end

--==============================================================
-- Shared state and connection bookkeeping
--==============================================================
local State = {
    adventure = nil,
    run = nil,
    battle = nil,
    inventory = nil,
    status = nil,
    lobby = nil,
    conns = {},
    threads = {},
    ui = nil,
    webhook = { lastSent = 0, lastAttempt = 0, lastSig = nil, lastResult = "idle", force = nil },
}
local running = true
local started = false
local stopped = false
local instanceId = tostring(os.clock()) .. ":" .. tostring(math.random(1, 1000000000))

local function connect(signal, fn)
    local ok, conn = pcall(function() return signal:Connect(fn) end)
    if ok and conn then State.conns[#State.conns + 1] = conn end
    return conn
end

local function spawnTracked(fn, ...)
    local args = { ... }
    local thread = task.spawn(function() fn(table.unpack(args)) end)
    State.threads[#State.threads + 1] = thread
    return thread
end

--==============================================================
-- Webhook status updates (Books + winter event assets)
--==============================================================
local function getExecutorRequest()
    local ok, fn = pcall(function()
        local env = (typeof(getgenv) == "function" and getgenv()) or nil
        local f = type(env) == "table" and (env.request or env.http_request) or nil
        if type(f) == "function" then return f end
        local fe = (typeof(getfenv) == "function" and getfenv()) or nil
        if type(fe) == "table" then
            f = fe.request or fe.http_request
            if type(f) == "function" then return f end
            local tbl = fe.http
            if type(tbl) == "table" and type(tbl.request) == "function" then return tbl.request end
        end
        return nil
    end)
    if ok and type(fn) == "function" then return fn end
    return nil
end

local function httpPostJSON(url, body)
    local fn = getExecutorRequest()
    if fn then
        local ok, res = pcall(fn, { Url = url, Method = "POST", Headers = { ["Content-Type"] = "application/json" }, Body = body })
        if ok and type(res) == "table" then
            local status = tonumber(res.StatusCode or res.status or res.statuscode or res.Status)
            local success = res.ok == true or res.success == true or (status and status >= 200 and status < 300) or false
            return success, status or (success and "ok" or res.body or res.StatusMessage or "request failed")
        end
        return false, (ok and "unexpected response" or res)
    end
    local ok, res = pcall(function()
        return HttpService:RequestAsync({ Url = url, Method = "POST", Headers = { ["Content-Type"] = "application/json" }, Body = body })
    end)
    if ok and type(res) == "table" then
        return res.Success == true, res.StatusCode or res.StatusMessage
    end
    return false, ok and "no HTTP transport" or res
end

local function webhookSnapshot()
    local lp = LocalPlayer
    local function number(name) return math.floor(tonumber(lp:GetAttribute(name)) or 0) end
    local xmasRaw = lp:GetAttribute("XmasPass")
    local xmas = {}
    if type(xmasRaw) == "string" and xmasRaw ~= "" then pcall(function() xmas = HttpService:JSONDecode(xmasRaw) end)
    elseif type(xmasRaw) == "table" then xmas = xmasRaw end
    if type(xmas) ~= "table" then xmas = {} end
    local function count(t) local n = 0; for _ in pairs(type(t) == "table" and t or {}) do n = n + 1 end; return n end
    local owned = tostring(lp:GetAttribute("ShopOwned") or "")
    local ownedList = {}
    for token in string.gmatch(owned, "[^,]+") do
        local trimmed = string.match(token, "^%s*(.-)%s*$")
        if trimmed and trimmed ~= "" then ownedList[#ownedList + 1] = trimmed end
    end
    return {
        books = number("Currency"),
        snowflakes = number("Snowflakes"),
        snowflakesEarned = number("SnowflakesEarned"),
        passTier = tonumber(xmas.tier) or 0,
        passXp = tonumber(xmas.xp) or 0,
        premiumPass = xmas.premiumOwned == true,
        claimedFree = count(xmas.free),
        claimedPremium = count(xmas.premium),
        winterShopItems = ownedList,
        normalSpins = number("NormalSpins"),
        luckySpins = number("LuckySpins"),
    }
end

local function webhookSignature(s)
    return table.concat({ tostring(s.books), tostring(s.snowflakes), tostring(s.snowflakesEarned), tostring(s.passTier), tostring(s.passXp),
        tostring(s.premiumPass), tostring(s.claimedFree), tostring(s.claimedPremium), table.concat(s.winterShopItems, ","),
        tostring(s.normalSpins), tostring(s.luckySpins) }, "|")
end

local function sendWebhook(reason, force)
    if not CONFIG.WebhookEnabled then return false, "webhook disabled" end
    local url = tostring(CONFIG.WebhookUrl or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if url == "" then
        State.webhook.lastResult = "no URL"
        return false, "no URL"
    end
    local s = webhookSnapshot()
    local passLine = string.format("Tier %s • %s XP • premium %s", tostring(s.passTier), tostring(s.passXp), s.premiumPass and "yes" or "no")
    local items = #s.winterShopItems > 0 and table.concat(s.winterShopItems, ", ") or "none recorded"
    local content = string.format("Books: %s | Snowflakes: %s | Winter pass: %s", tostring(s.books), tostring(s.snowflakes), passLine)
    local payload = {
        username = "AutoEverything",
        content = content,
        embeds = { {
            title = "AutoEverything • status update",
            description = string.format("Books: **%s**\nSnowflakes: **%s** (earned %s)\nChristmas pass: **%s**", tostring(s.books), tostring(s.snowflakes), tostring(s.snowflakesEarned), passLine),
            color = 5763719,
            fields = {
                { name = "Books", value = tostring(s.books), inline = true },
                { name = "Snowflakes", value = tostring(s.snowflakes), inline = true },
                { name = "Winter earned", value = tostring(s.snowflakesEarned), inline = true },
                { name = "Winter shop items owned", value = items:sub(1, 1000), inline = false },
                { name = "Christmas pass rewards claimed", value = string.format("Free %d • Premium %d", s.claimedFree, s.claimedPremium), inline = false },
                { name = "Normal / Lucky spins", value = string.format("%s / %s", tostring(s.normalSpins), tostring(s.luckySpins)), inline = true },
            },
            footer = { text = string.format("Reason: %s • Place %s • %s", tostring(reason or "update"), tostring(game.PlaceId), os.date("%Y-%m-%d %H:%M:%S")) },
        } },
    }
    local okEnc, body = pcall(HttpService.JSONEncode, HttpService, payload)
    if not okEnc then return false, "json encode failed" end
    local ok, status = httpPostJSON(url, body)
    State.webhook.lastAttempt = os.clock()
    if ok then
        State.webhook.lastSent = os.clock()
        State.webhook.lastSig = webhookSignature(s)
        State.webhook.lastResult = "sent"
        log("webhook update sent (%s)", tostring(reason or "update"))
        return true, status
    end
    State.webhook.lastResult = "failed: " .. tostring(status)
    log("webhook update failed: %s", tostring(status))
    return false, status
end

local function tickWebhook()
    -- The Books / Snowflakes / winter-pass attributes only mean anything in the
    -- lobby. Send exactly TWO lobby snapshots per visit: one on entry and one
    -- after claims / spins have had time to settle. Never run this in the
    -- adventure, where those attributes read 0.
    if game.PlaceId ~= 101838676101389 then return end
    if not CONFIG.WebhookEnabled then return end
    local url = tostring(CONFIG.WebhookUrl or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if url == "" then return end
    local now = os.clock()
    State.webhook.lobbyVisits = State.webhook.lobbyVisits or 0
    if State.webhook.lobbyVisits >= 2 then return end
    if State.webhook.lobbyVisits == 0 then
        local ok = sendWebhook("lobby enter", true)
        if ok then
            State.webhook.lobbyVisits = 1
            State.webhook.lobbyFirstAt = now
        end
        return
    end
    -- Second and final lobby update: after the claim / spin burst, without
    -- waiting for the old periodic timer.
    if now - (State.webhook.lobbyFirstAt or now) >= 2.2 then
        -- Claim the slot BEFORE yielding to HTTP so the pre-teleport path
        -- cannot also see lobbyVisits == 1 and send a third message.
        State.webhook.lobbyVisits = 2
        if not sendWebhook("lobby after claims", true) then State.webhook.lobbyVisits = 1 end
    end
end

-- Adventure progress webhook: sent after every third finished battle.
local function runWebhookSnapshot()
    local st = State
    local inv = type(st.inventory) == "table" and st.inventory or {}
    local run = type(st.run) == "table" and st.run or {}
    local adv = type(st.adventure) == "table" and st.adventure or {}
    local uid = LocalPlayer.UserId
    local me = nil
    for _, m in ipairs(adv.members or {}) do
        if m.userId == uid then me = m break end
    end
    me = me or {}
    local gear = {}
    for _, g in ipairs(type(inv.gear) == "table" and inv.gear or {}) do
        local name = type(g) == "table" and (g.itemId or g.id or g.name) or tostring(g)
        if name and name ~= "" then gear[#gear + 1] = tostring(name) end
    end
    local invested = {}
    for k, v in pairs(type(inv.invested) == "table" and inv.invested or {}) do
        if tonumber(v) and tonumber(v) > 0 then invested[#invested + 1] = tostring(k) .. " " .. tostring(math.floor(tonumber(v))) end
    end
    table.sort(invested)
    local function count(t) local n = 0; for _ in pairs(type(t) == "table" and t or {}) do n = n + 1 end; return n end
    local rw = st.runWebhook or {}
    local chosen = run.chosenName and tostring(run.chosenName) or (run.chosen and ("card " .. tostring(run.chosen))) or "on the road"
    return {
        battles = tonumber(rw.battles) or 0,
        phase = tostring(run.phase or "?"),
        region = tonumber(run.region) or 0,
        stage = tonumber(run.stage) or 0,
        stages = tonumber(run.stages) or 8,
        chosen = chosen,
        hp = tonumber(me.hp) or 0,
        maxHp = tonumber(me.maxHp) or 0,
        level = tonumber(me.level) or 0,
        xp = tonumber(me.xp) or 0,
        xpNext = tonumber(me.xpNext) or tonumber(me.xpForNext) or 0,
        gold = tonumber(inv.gold) or 0,
        gear = gear,
        materials = count(inv.materials),
        consumables = count(inv.consumables),
        stashGear = count(type(inv.stash) == "table" and inv.stash.gear or {}),
        invested = table.concat(invested, ", "),
        statPoints = tonumber(inv.statPoints) or 0,
        classId = tostring(me.classId or "?"),
        subclass = tostring(me.subclass or ""),
        race = tostring(me.race or ""),
    }
end

local function sendRunWebhook(reason)
    if not CONFIG.WebhookEnabled then return false end
    local url = tostring(CONFIG.WebhookUrl or ""):gsub("^%s+", ""):gsub("%s+$", "")
    if url == "" then return false end
    local s = runWebhookSnapshot()
    local gearText = #s.gear > 0 and table.concat(s.gear, ", ") or "none"
    local statText = (s.invested ~= "" and s.invested or "none") .. (s.statPoints > 0 and (" (unspent " .. s.statPoints .. ")") or "")
    local content = string.format("Adventure update after battle %d: Level %d %s | HP %d/%d | Gold %d | %s", s.battles, s.level,
        (s.subclass ~= "" and s.subclass or s.classId), s.hp, s.maxHp, s.gold, s.chosen)
    local payload = {
        username = "AutoEverything",
        content = content,
        embeds = { {
            title = "AutoEverything - adventure progress",
            description = string.format("**Region %d • Stage %d/%d** — %s\n**HP** %d/%d • **Level** %d\n**Gold** %d\n**Gear** %s", s.region, s.stage, s.stages, s.chosen, s.hp, s.maxHp, s.level, s.gold, gearText:sub(1, 1000)),
            color = 3447003,
            fields = {
                { name = "HP", value = string.format("%d / %d", s.hp, s.maxHp), inline = true },
                { name = "Gold", value = tostring(s.gold), inline = true },
                { name = "Level", value = tostring(s.level) .. (s.xp > 0 and (" • XP " .. s.xp .. (s.xpNext > 0 and ("/" .. s.xpNext) or "")) or ""), inline = true },
                { name = "Gear", value = gearText:sub(1, 1000), inline = false },
                { name = "Items", value = string.format("materials %d • consumables %d • stash gear %d", s.materials, s.consumables, s.stashGear), inline = true },
                { name = "Stats", value = statText:sub(1, 1000), inline = true },
                { name = "Region / path", value = string.format("%d • stage %d/%d • %s", s.region, s.stage, s.stages, s.chosen), inline = false },
            },
            footer = { text = string.format("After %d completed battles • %s • %s", s.battles, tostring(reason or "progress"), os.date("%Y-%m-%d %H:%M:%S")) },
        } },
    }
    local okEnc, body = pcall(HttpService.JSONEncode, HttpService, payload)
    if not okEnc then return false end
    local ok, status = httpPostJSON(url, body)
    if ok then
        State.runWebhook.lastSent = os.clock()
        State.runWebhook.lastResult = "sent"
        log("run webhook sent after %d battles", s.battles)
        return true, status
    end
    State.runWebhook.lastResult = "failed: " .. tostring(status)
    log("run webhook failed: %s", tostring(status))
    return false, status
end

--==============================================================
-- MAIN GAME
--==============================================================
local function mainPlace()
    local Remotes = ReplicatedStorage:WaitForChild("Remotes", 30)
    if not Remotes then return end
    local Shared = ReplicatedStorage:WaitForChild("Shared", 30)
    local okA, ActionCatalog = pcall(require, Shared:WaitForChild("ActionCatalog", 20))
    local okC, CombatConfig = pcall(require, Shared:WaitForChild("CombatConfig", 20))
    local okD, DamageMath = pcall(require, Shared:WaitForChild("DamageMath", 20))
    local okR, ReactionConfig = pcall(require, Shared:WaitForChild("ReactionConfig", 20))
    local okDuel, DuelCatalog = pcall(require, Shared:WaitForChild("DuelCatalog", 20))
    local okCP, ClassPassives = pcall(require, Shared:WaitForChild("ClassPassives", 20))
    local okRace, RaceCatalog = pcall(require, Shared:WaitForChild("RaceCatalog", 20))
    local okItem, ItemCatalog = pcall(require, Shared:WaitForChild("ItemCatalog", 20))
    if not (okA and okC and okD and okR) then
        log("main: missing shared combat catalogs (%s %s %s %s)", tostring(okA), tostring(okC), tostring(okD), tostring(okR))
        return
    end

    local AdventureRequest = Remotes:WaitForChild("AdventureRequest", 30)
    local AdventureState = Remotes:WaitForChild("AdventureState", 30)
    local RunState = Remotes:WaitForChild("RunState", 30)
    local BattleState = Remotes:WaitForChild("BattleState", 30)
    local BattleRequest = Remotes:WaitForChild("BattleRequest", 30)
    local BattlePrompt = Remotes:WaitForChild("BattlePrompt", 30)
    local BonePrompt = Remotes:FindFirstChild("BonePrompt")
    local BossTrialPrompt = Remotes:FindFirstChild("BossTrialPrompt")
    local InventoryState = Remotes:FindFirstChild("InventoryState")
    local Status = Remotes:FindFirstChild("Status")
    if not (AdventureRequest and AdventureState and RunState and BattleState and BattleRequest) then
        log("main: required remotes are not available")
        return
    end

    -- The catalogue's Get() closes over the mutable live table.  getupvalues is
    -- an executor utility; use it only for a complete list of action ids.
    local rawActions = nil
    if typeof(getupvalues) == "function" then
        local okU, ups = pcall(getupvalues, ActionCatalog.Get)
        if okU and type(ups) == "table" and type(ups[1]) == "table" then rawActions = ups[1] end
    end
    local allActionIds = {}
    if rawActions then
        for id in pairs(rawActions) do allActionIds[#allActionIds + 1] = id end
        table.sort(allActionIds)
    end

    --==========================================================
    -- Battle helpers
    --==========================================================
    local function targetKind(def)
        local t = def.target
        if t == "foe" then return "enemy" end
        if t == "anyAlly" then return "allyOrSelf" end
        if t == "allFoes" then return "allEnemies" end
        return t
    end

    local function isAttack(def)
        return def.id == "BasicAttack" or def.attack == true or def.power ~= nil or def.hitPower ~= nil
    end

    local function livingAllies(B, actor)
        local out = {}
        for _, v in ipairs(B.units or {}) do
            if v.side == "party" and not v.ko and not v.summon and v.id ~= actor.id then out[#out + 1] = v end
        end
        return out
    end

    local function aliveEnemies(B)
        local out = {}
        for _, v in ipairs(B.units or {}) do
            if v.side == "enemy" and not v.ko and not v.gone and not v.untargetable then out[#out + 1] = v end
        end
        return out
    end

    local function tauntedTarget(B, actor)
        local src = type(actor.statusSources) == "table" and actor.statusSources.Taunted or nil
        if not src then return nil end
        for _, v in ipairs(B.units or {}) do
            if v.id == src and not v.ko and not has(v.statuses, "Hidden") then return v end
        end
        return nil
    end

    -- Approximate availability exactly as the stock CommandPanel does.  A
    -- server refusal still removes the action for the rest of this turn.
    local function usable(actor, def, B)
        local id = def.id
        if has(actor.statuses, "Silenced") and id ~= "BasicAttack" and id ~= "Guard" then return false end
        local cd = type(actor.cooldowns) == "table" and actor.cooldowns[id] or nil
        if type(cd) == "number" and cd > 0 then return false end
        if def.oncePerBattle and type(actor.usedOnce) == "table" and has(actor.usedOnce, id) then return false end
        if def.needsStored and not actor.stored then return false end
        if def.finisher and (actor.combo or 0) < (def.comboMin or 1) then return false end
        if def.comboCost and (actor.combo or 0) < def.comboCost then return false end
        if def.lbLegendary and not has(actor.statuses, "LBLegendary") then return false end
        if def.furyCost and ((actor.passive and actor.passive.n) or 0) < def.furyCost then return false end
        if def.free and actor.freeActionUsed then return false end
        if id == "BloodPact" and (actor.hp or 0) <= math.round((actor.maxHp or 0) * (CombatConfig.BLOOD_PACT_HP or 0.15)) then return false end
        local cost = def.cost or 0
        if cost > 0 and has(actor.statuses, "Overtime") then cost = cost + 2 end
        if cost > (actor.energy or 0) then return false end
        local tk = targetKind(def)
        if tk == "ally" and #livingAllies(B, actor) == 0 then return false end
        if tk == "koAlly" then
            local any = false
            for _, v in ipairs(B.units or {}) do if v.side == "party" and v.ko and not v.summon then any = true break end end
            if not any then return false end
        end
        if tk == "jailedAlly" then
            local any = false
            for _, v in ipairs(B.units or {}) do if v.side == "party" and not v.ko and has(v.statuses, "Imprisoned") then any = true break end end
            if not any then return false end
        end
        if def.needsMark then
            local any = false
            for _, v in ipairs(B.units or {}) do if v.side == "enemy" and not v.ko and has(v.statuses, "DeathMark") then any = true break end end
            if not any then return false end
        end
        return true
    end

    local function targetOptions(actor, def, B)
        local tk = targetKind(def)
        if tk == "enemy" then
            local list = {}
            local taunt = isAttack(def) and tauntedTarget(B, actor) or nil
            for _, v in ipairs(B.units or {}) do
                if v.side == "enemy" and not v.ko and not v.gone and not v.untargetable then
                    local hid = isAttack(def) and has(v.statuses, "Hidden")
                    if not hid and (not taunt or taunt.id == v.id) then list[#list + 1] = v end
                end
            end
            return list
        elseif tk == "ally" then
            return livingAllies(B, actor)
        elseif tk == "allyOrSelf" then
            local list = { actor }
            for _, v in ipairs(livingAllies(B, actor)) do
                local dup = false
                for _, x in ipairs(list) do if x.id == v.id then dup = true break end end
                if not dup then list[#list + 1] = v end
            end
            return list
        elseif tk == "koAlly" then
            local list = {}
            for _, v in ipairs(B.units or {}) do if v.side == "party" and v.ko and not v.summon then list[#list + 1] = v end end
            return list
        elseif tk == "jailedAlly" then
            local list = {}
            for _, v in ipairs(B.units or {}) do if v.side == "party" and not v.ko and has(v.statuses, "Imprisoned") then list[#list + 1] = v end end
            return list
        end
        -- self, allAllies, allEnemies: one no-target option (the game sends nil)
        return { false }
    end

    local function defPower(def)
        if def.id == "BasicAttack" then return 1 end
        if type(def.hitPower) == "number" then return def.hitPower end
        if type(def.power) == "number" then return def.power end
        return nil
    end

    local function expectedHit(attacker, target, power, def)
        if type(power) ~= "number" or power <= 0 then return 0 end
        if type(attacker.stats) ~= "table" or type(target.stats) ~= "table" then return 0 end
        local ok, value = pcall(function()
            local params = DamageMath.AttackParams(attacker, attacker.stats, target.stats, target.statuses or {}, power)
            local preview = nil
            if okCP and type(attacker.passive) == "table" and def and type(ClassPassives.Preview) == "function" then
                local okP, result = pcall(ClassPassives.Preview, attacker.passive, def, params)
                if okP then preview = result end
            end
            local range = DamageMath.Range(params)
            if preview and preview.sureHit then range.hitChance = 1 end
            local avg = (range.min + range.max) * 0.5
            local critAvg = (range.critMin + range.critMax) * 0.5
            local cc = tonumber(range.critChance) or 0
            local hc = tonumber(range.hitChance) or 0
            return hc * ((1 - cc) * avg + cc * critAvg)
        end)
        if ok and type(value) == "number" then return value end
        return 0
    end

    local function damageOf(actor, target, def, B)
        local p = defPower(def)
        local total = 0
        local hits = tonumber(def.hits) or 1
        if p then
            total = expectedHit(actor, target, p, def) * hits
            if type(def.finalPower) == "number" then total = total + expectedHit(actor, target, def.finalPower, def) end
            if type(def.splashPower) == "number" then
                for _, e in ipairs(aliveEnemies(B)) do
                    if e.id ~= target.id then total = total + expectedHit(actor, e, def.splashPower, def) end
                end
            end
            if type(def.bouncePower) == "number" then total = total + expectedHit(actor, target, def.bouncePower, def) * (def.bounces or 1) end
            if def.delayed and type(def.power) == "number" and def.hitPower and def.power > def.hitPower then
                -- A delayed nuke is not immediate damage, but it is still worth playing.
                total = total + expectedHit(actor, target, def.power, def) * 0.7
            end
        else
            local d = string.lower(def.description or "")
            if d:find("damage at the start of each") then
                local turns = tonumber(def.turns) or 3
                local mit = 100 / (math.max(0, (target.stats and target.stats.magRes) or 0) + 100)
                total = target.maxHp * 0.08 * turns * mit
                -- Agony's text caps each boss/trainer tick at 96% of Magic Power.
                if target.boss or target.trainer or target.enemyId == "Boss" then
                    local cap = 0.96 * (((actor.stats and actor.stats.magPow) or 0) * mit)
                    total = math.min(total, cap * turns)
                end
            end
        end
        return total
    end

    local function threatFrom(enemy, actor)
        local best = 0
        local ids = { "BasicAttack" }
        for _, id in ipairs(enemy.skills or {}) do ids[#ids + 1] = id end
        for _, id in ipairs(ids) do
            local def = ActionCatalog.Get(id)
            if def and type(def.power) == "number" and def.power > 0 and not def.healPercent then
                local cd = type(enemy.cooldowns) == "table" and tonumber(enemy.cooldowns[id]) or 0
                if (cd or 0) <= 0 and (def.cost or 0) <= (enemy.energy or 0) + 1 then
                    local p = def.id == "BasicAttack" and 1 or (def.hitPower or def.power)
                    local d = expectedHit(enemy, actor, p, def) * (tonumber(def.hits) or 1)
                    if d > best then best = d end
                end
            end
        end
        return best
    end

    local function incomingThreat(B, actor)
        local total = 0
        for _, e in ipairs(aliveEnemies(B)) do total = total + threatFrom(e, actor) end
        return total
    end

    -- Boss-add target priority, read from the live action catalogue:
    --  * RimeMoths, MetalPebble, SkeletonSoldiers (Gravedigger / HollowKing)
    --    fall with their owner -> ignore them and focus the owner.
    --  * Dimension Cutter's Mirage Double empowers him when broken -> kill it.
    --  * Rally adds (Pebble/Goblin/Bandit/Cultist) can be called again, so the
    --    boss is normally the better target unless the add is cheap to finish.
    local function enemyTargetFactor(actor, target, B, basicRef)
        if type(target) ~= "table" or target.side ~= "enemy" then return 1 end
        local owner = target.summonedBy and findUnit(B, target.summonedBy) or nil
        if target.summon and owner and not owner.ko then
            local an = string.lower(tostring(target.enemyId or target.name or ""))
            if an:find("mirage", 1, true) or an:find("dcmi", 1, true) then return 1.45 end
            local on = string.lower(tostring(owner.enemyId or owner.name or ""))
            if on:find("motherfrost", 1, true) or on:find("frost", 1, true)
                or on:find("mechanic", 1, true) or on:find("gravedigger", 1, true) or on:find("hollowking", 1, true)
                or on:find("hollow king", 1, true) then
                local ownerTargetable = not owner.gone and not owner.untargetable and not has(owner.statuses, "Hidden")
                return ownerTargetable and 0.02 or 1
            end
            -- Re-summonable adds: only finish one when it is already almost dead.
            local hp = tonumber(target.hp) or 0
            if hp > 0 and hp <= (basicRef or 1) * 0.8 then return 1.05 end
            return 0.5
        end
        if target.boss then return 1.08 end
        return 1
    end

    -- Remember who the hero is: race, class passives and the permanent tree.
    -- Vampire's Bloodthirst, for example, is lifesteal on every damaging hit.
    local function actorLifesteal(actor)
        local rate = 0
        local a = State.adventure
        local member = nil
        for _, m in ipairs((a and a.members) or {}) do
            if m.userId == actor.userId then member = m break end
        end
        local race = member and member.race or nil
        if not race and actor.userId == LocalPlayer.UserId then race = LocalPlayer:GetAttribute("Race") end
        if okRace and race and type(RaceCatalog.Stats) == "function" then
            local ok, raceStats = pcall(RaceCatalog.Stats, race, actor.classId)
            if ok and type(raceStats) == "table" and type(raceStats.lifesteal) == "number" then rate = rate + raceStats.lifesteal end
        end
        if member and type(member.tree) == "table" and type(member.tree.lifesteal) == "number" then
            rate = rate + member.tree.lifesteal
        end
        if type(actor.stats) == "table" and type(actor.stats.lifesteal) == "number" then rate = rate + actor.stats.lifesteal end
        return rate
    end

    -- Reasoned scoring: expected damage, capped by remaining health, plus
    -- concrete value for healing, control, debuffs, revive and defensive tools.
    local function scoreAction(actor, target, def, B)
        local tk = targetKind(def)
        local enemies = aliveEnemies(B)
        local refTarget = target or enemies[1] or actor
        local basicDef = ActionCatalog.Get("BasicAttack")
        local basicRef = basicDef and expectedHit(actor, refTarget, 1, basicDef) or 1
        if basicRef <= 0 then basicRef = 1 end
        local dmg = 0
        local effective = 0
        if tk == "enemy" and target then
            dmg = damageOf(actor, target, def, B)
            local hp = tonumber(target.hp) or 0
            effective = math.min(dmg, math.max(0, hp))
            if dmg >= hp and hp > 0 then effective = effective + basicRef * 0.4 end
        elseif tk == "allEnemies" then
            for _, e in ipairs(enemies) do
                local d = damageOf(actor, e, def, B)
                dmg = dmg + d
                effective = effective + math.min(d, math.max(0, tonumber(e.hp) or 0))
            end
        elseif type(def.power) == "number" and def.power > 0 then
            -- A damaging "ally"/self entry is unusual; still value the damage.
            dmg = damageOf(actor, refTarget, def, B)
            effective = math.min(dmg, math.max(0, tonumber(refTarget.hp) or 0))
        end

        local low = string.lower(def.description or "")
        local missing = math.max(0, (actor.maxHp or 0) - (actor.hp or 0))
        local utility = 0
        local heal = 0
        if type(def.healPercent) == "number" then heal = actor.maxHp * def.healPercent end
        if type(def.heal) == "number" then heal = heal + def.heal end
        if heal == 0 then
            local pct = tonumber(low:match("heal (%d+)%% of your max hp"))
            if pct then heal = actor.maxHp * pct / 100 end
            local pdmg = tonumber(low:match("heal (%d+)%% of the damage"))
            if pdmg then heal = math.max(heal, dmg * pdmg / 100) end
            if heal == 0 and (low:find("lifesteal", 1, true) or low:find("drain", 1, true)) then
                heal = dmg * 0.2
            end
        end
        -- Universal lifesteal from the hero's race / permanent tree applies to
        -- damaging actions too; add it to the action's own heal/drain effect.
        if dmg > 0 then heal = heal + dmg * actorLifesteal(actor) end
        if missing > 0 and heal > 0 then
            utility = utility + math.min(missing, heal) * (1.1 + 0.9 * missing / math.max(1, actor.maxHp))
        end
        if low:find("revive", 1, true) or low:find("arise", 1, true) then utility = utility + basicRef * 1.5 end
        if low:find("stun", 1, true) or low:find("asleep", 1, true) or low:find("petrified", 1, true)
            or low:find("lose their next turn", 1, true) or low:find("bind", 1, true) or low:find("stunned", 1, true) then
            utility = utility + basicRef * 1.1
        end
        if low:find("interrupt", 1, true) then
            local charging = false
            for _, e in ipairs(enemies) do if has(e.statuses, "Charging") then charging = true break end end
            if charging then utility = utility + basicRef * 1.6 end
        end
        if low:find("hexed", 1, true) or low:find("vulnerable", 1, true) or low:find("armour break", 1, true)
            or low:find("exposed", 1, true) or low:find("brittle", 1, true) or low:find("+15% damage taken", 1, true) then
            if not (target and has(target.statuses, "Hexed") and low:find("hexed", 1, true)) then
                utility = utility + basicRef * 0.3
            end
        end
        if low:find("silence", 1, true) then utility = utility + basicRef * 0.35 end
        if low:find("shield", 1, true) or low:find("less damage", 1, true) or low:find("guard", 1, true) then
            utility = utility + math.min(basicRef * 0.6, missing * 0.5)
        end
        if low:find("taunt", 1, true) then utility = utility + basicRef * 0.15 end
        if low:find("poison", 1, true) or low:find("burn", 1, true) or low:find("bleed", 1, true)
            or low:find("curse", 1, true) then
            utility = utility + basicRef * 0.2
        end
        local cost = tonumber(def.cost) or 0
        local score = effective + utility - cost * basicRef * 0.06
        if target and type(target) == "table" and target.side == "enemy" then
            score = score * enemyTargetFactor(actor, target, B, basicRef)
        end
        return score, dmg, utility, heal
    end

    local function freeActionWanted(actor, def)
        if def.id == "BloodPact" then
            return (actor.hp or 0) > (actor.maxHp or 0) * 0.55 and (actor.energy or 0) <= 6
        end
        return true
    end

    local function clashReaction(c)
        local need = tonumber(c and c.taps) or 0
        local window = tonumber(c and c.time) or 2
        -- The server wants the count reached AND elapsed time inside the window.
        -- Finishing at the exact deadline is a loss risk: report a comfortable
        -- sub-window time with a legal (but brisk) taps/second rate.
        local elapsed = math.min(window * 0.8, math.max(0.08, need / 18))
        return { kind = "clash", taps = need, time = elapsed }
    end

    local function buildReaction(B, actor, def, targetId)
        local offer = B.offer
        if type(offer) ~= "table" or offer.turnId ~= B.turnId then return nil end
        if offer.unitId and offer.unitId ~= actor.id then return nil end
        local p = defPower(def)
        if not p or p <= 0 then return nil end
        local tgt = targetId and type(offer.targets) == "table" and offer.targets[targetId] or nil
        local beats = ReactionConfig.Beats and ReactionConfig.Beats(def) or nil
        if beats then
            local src = nil
            if tgt then
                if tgt.clash then
                    local c = tgt.clash
                    return clashReaction(c)
                end
                src = tgt.strike or tgt.combo or tgt
            end
            if not src then src = offer.area end
            if src then
                local offsets = {}
                for i = 1, beats do offsets[i] = 0 end
                return { kind = "combo", offsets = offsets }
            end
        end
        if tgt then
            if tgt.clash then
                local c = tgt.clash
                return clashReaction(c)
            end
            if tgt.strike then return { kind = "strike", offset = 0 } end
        end
        return nil
    end

    local Decisions = { actedTurn = nil, activeTurn = nil, freeSent = {}, denied = {}, pendingUntil = 0, lastDenied = {}, lastGuardTurn = nil }

    local function commitBattle(plan, B, actor)
        local key = tostring(State.battleSeq or 0) .. ":" .. tostring(B.turnId) .. ":" .. actor.id
        if Decisions.activeTurn ~= key then
            Decisions.activeTurn = key
            Decisions.denied = {}
            Decisions.freeSent = {}
        end
        local payload = {
            action = plan.id,
            targetId = plan.targetId,
            turnId = B.turnId,
            itemId = plan.itemId,
            reaction = plan.reaction,
        }
        local ok, res = pcall(function() return BattleRequest:InvokeServer(payload) end)
        local accepted = ok and type(res) == "table" and res.ok == true
        if accepted then
            if plan.id == "Guard" then Decisions.lastGuardTurn = B.turnId end
            if plan.free then
                Decisions.freeSent[plan.id] = true
                Decisions.pendingUntil = os.clock() + 0.35
            else
                Decisions.actedTurn = key
                Decisions.pendingUntil = os.clock() + 0.7
            end
            local rtag = ""
            if type(plan.reaction) == "table" then
                if plan.reaction.kind == "clash" then rtag = " [CLASH " .. tostring(plan.reaction.taps) .. " taps/" .. string.format("%.2f", plan.reaction.time or 0) .. "s]"
                elseif plan.reaction.kind == "combo" then rtag = " [COMBO beats=" .. tostring(#(plan.reaction.offsets or {})) .. "]"
                elseif plan.reaction.kind == "strike" then rtag = " [STRIKE timing]"
                else rtag = " [" .. tostring(plan.reaction.kind) .. "]" end
            end
            log("battle turn %s %s -> %s%s [dmg~%.0f heal~%.0f score %.1f]%s%s", tostring(B.turnId), actor.name or actor.id,
                tostring(plan.id), plan.targetId and (" -> " .. tostring(plan.targetId)) or "",
                plan.dmg or 0, plan.heal or 0, plan.score or 0, plan.free and " [free]" or "", rtag)
        else
            Decisions.denied[plan.id] = true
            Decisions.pendingUntil = os.clock() + 0.25
            local why = (ok and type(res) == "table" and res.error) or (not ok and res) or "no reason"
            log("battle refused %s: %s", tostring(plan.id), tostring(why))
        end
    end

    local function chooseBattleAction(actor, B)
        local turnKey = tostring(State.battleSeq or 0) .. ":" .. tostring(B.turnId) .. ":" .. actor.id
        if Decisions.activeTurn ~= turnKey then
            Decisions.activeTurn = turnKey
            Decisions.denied = {}
            Decisions.freeSent = {}
        end
        if Decisions.actedTurn == turnKey then return nil end

        local candidates = { "BasicAttack", "Guard", "Focus" }
        for _, id in ipairs(actor.skills or {}) do candidates[#candidates + 1] = id end
        if not actor.summon then
            for _, v in ipairs(B.units or {}) do
                if v.side == "party" and not v.ko and not v.summon and v.id ~= actor.id and has(v.statuses, "Imprisoned") then
                    candidates[#candidates + 1] = "FreeAlly"
                    break
                end
            end
        end
        if has(actor.statuses, "SAMarked") and not has(actor.statuses, "SAStepAside") then
            candidates[#candidates + 1] = "SAMove"
        end
        local seen = {}
        local best, bestInfo = nil, nil
        local guardDef, focusDef = ActionCatalog.Get("Guard"), ActionCatalog.Get("Focus")
        local enemies = aliveEnemies(B)
        for _, id in ipairs(candidates) do
            if not seen[id] then
                seen[id] = true
                local def = ActionCatalog.Get(id)
                if def and not Decisions.denied[id] and usable(actor, def, B) then
                    if def.free then
                        if not Decisions.freeSent[id] and not (actor.freeActionUsed and true) and freeActionWanted(actor, def) then
                            local targets = targetOptions(actor, def, B)
                            local tgt = targets[1]
                            local tid = (tgt and tgt.id) or nil
                            local plan = { id = id, targetId = tid, free = true, score = 99, reaction = buildReaction(B, actor, def, tid) }
                            -- free actions are immediate and do not consume the turn
                            if id ~= "UseItem" then return plan end
                        end
                    elseif id ~= "Guard" and id ~= "Focus" then
                        local options = targetOptions(actor, def, B)
                        for _, tgt in ipairs(options) do
                            local score, dmg, util, heal = scoreAction(actor, tgt or false, def, B)
                            if score > (best and best.score or -1e9) then
                                local tid = tgt and tgt.id or nil
                                best = { id = id, targetId = tid, score = score, dmg = dmg, util = util, heal = heal,
                                         reaction = buildReaction(B, actor, def, tid) }
                            end
                        end
                    end
                end
            end
        end

        -- Defensive fallback / genuinely smart guard decision.
        local threat = incomingThreat(B, actor)
        local guardRed = 0.6
        if type(actor.stats) == "table" and type(actor.stats.guardReduction) == "number" then guardRed = actor.stats.guardReduction end
        local hp = tonumber(actor.hp) or 0
        local hpRatio = hp / math.max(1, tonumber(actor.maxHp) or 1)
        local lethal = threat >= hp and threat > 0 and hp > 0
        -- Guard is a survival button, not the default attack: only consider it
        -- when HP is low and the incoming hit would actually kill.
        local guardNeeded = lethal and hpRatio <= 0.45
        local guardScore = 0
        if guardNeeded then
            guardScore = threat * guardRed + 10
            -- Never chain-guard: at least one damaging/healing turn in between.
            if Decisions.lastGuardTurn and B.turnId - Decisions.lastGuardTurn <= 3 then
                guardScore = guardScore * 0.1
            end
        end
        if guardDef and not Decisions.denied.Guard and usable(actor, guardDef, B) and guardScore > (best and best.score or -1e9) then
            best = { id = "Guard", score = guardScore, dmg = 0, util = threat * guardRed, heal = 0 }
        end
        if not best then
            if guardDef and not Decisions.denied.Guard and usable(actor, guardDef, B) then
                best = { id = "Guard", score = guardScore, dmg = 0, util = threat * guardRed, heal = 0 }
            elseif focusDef and not Decisions.denied.Focus and usable(actor, focusDef, B) then
                best = { id = "Focus", score = 0 }
            end
        end
        return best
    end

    local function tickBattle()
        if not CONFIG.AutoBattle then return end
        local B = State.battle
        if type(B) ~= "table" or not B.active then return end
        if B.phase ~= "AwaitingAction" then return end
        if os.clock() < Decisions.pendingUntil then return end
        local actorId = B.activeId
        local actor = findUnit(B, actorId)
        if not actor or actor.ko then return end
        local ours = actorId == MyUnitId or (actor.controlled and actor.summonedBy == MyUnitId)
        if not ours then return end
        if not B.offer then return end -- state can arrive a frame before the offer
        local plan = chooseBattleAction(actor, B)
        if not plan then return end
        -- Ignore stale plans if the turn changed while scoring.
        if State.battle ~= B or not B.active or B.phase ~= "AwaitingAction" or B.turnId ~= plan.turnId and plan.turnId ~= nil then return end
        commitBattle(plan, B, actor)
    end

    --==========================================================
    -- Timed defence prompts (ring timing and read-the-intent)
    --==========================================================
    local promptSeen = {}
    local function answerPrompt(payload)
        if not CONFIG.AutoDodge or type(payload) ~= "table" then return end
        local id = payload.id
        if id == nil then return end
        local k = tostring(id)
        if promptSeen[k] then return end
        promptSeen[k] = true
        if payload.kind == "read" then
            local answer = ReactionConfig.ANSWER[payload.intent]
            if answer then
                local ok, err = pcall(function() BattlePrompt:FireServer({ pick = answer, id = id }) end)
                log("dodge READ %s -> %s %s", tostring(payload.name or payload.intent), tostring(answer), ok and "sent" or tostring(err))
            end
        elseif payload.kind == "ring" then
            local okT = pcall(function()
                local target = os.clock() + (tonumber(payload.time) or 0)
                State.threads[#State.threads + 1] = task.spawn(function()
                    local delay = target - os.clock()
                    if delay > 0.035 then task.wait(delay - 0.025) end
                    while os.clock() < target do end
                    local offset = os.clock() - target
                    local ok, err = pcall(function() BattlePrompt:FireServer({ offset = offset, id = id }) end)
                    log("dodge RING %s off=%+.3fs %s", tostring(payload.name or payload.intent), offset, ok and "sent" or tostring(err))
                end)
            end)
            if not okT then log("ring timer failed: %s", tostring(okT)) end
        end
    end

    -- Verron, the Final Arbiter (Trial of Bones): the options are
    -- blue = stand still, low = jump, high = crouch. Answered on the separate
    -- BonePrompt remote, not BattlePrompt.
    local function answerBonePrompt(payload)
        if not CONFIG.AutoDodge or type(payload) ~= "table" or payload.kind ~= "bones" then return end
        local id = payload.id
        if id == nil then return end
        local k = "bones:" .. tostring(id)
        if promptSeen[k] then return end
        promptSeen[k] = true
        local map = { blue = "stand", low = "jump", high = "crouch" }
        local pick = map[payload.bone]
        if pick and BonePrompt then
            local ok, err = pcall(function() BonePrompt:FireServer({ id = id, pick = pick }) end)
            log("arbiter bones %s -> %s %s", tostring(payload.bone), pick, ok and "sent" or tostring(err))
        end
    end

    -- Boss trials (Rustjaw = quake, Hollow King = soul). These are separate
    -- from BattlePrompt; ignoring them leaves the battle stuck in Resolving.
    local function answerBossTrial(payload)
        if not CONFIG.AutoDodge or type(payload) ~= "table" then return end
        local id = payload.id
        if id == nil then return end
        local k = "bosstrial:" .. tostring(id)
        if promptSeen[k] then return end
        promptSeen[k] = true
        if payload.kind == "soul" then
            local rise = tonumber(payload.rise) or 0.45
            local maxEnd = 0
            for _, w in ipairs(payload.wisps or {}) do
                local launch = tonumber(w.launch) or 0
                local flight = tonumber(w.flight) or 2
                local delay = launch + rise + flight * 0.45
                maxEnd = math.max(maxEnd, delay + flight * 0.2)
                State.threads[#State.threads + 1] = task.spawn(function()
                    task.wait(math.max(0.05, delay))
                    pcall(function() BossTrialPrompt:FireServer({ id = id, catch = w.id }) end)
                    log("boss trial soul: caught wisp %s", tostring(w.id))
                end)
            end
            State.threads[#State.threads + 1] = task.spawn(function()
                task.wait(maxEnd + 0.25)
                pcall(function() BossTrialPrompt:FireServer({ id = id, done = true }) end)
            end)
        elseif payload.kind == "quake" then
            local duration = tonumber(payload.time) or 6
            local rings = payload.rings or {}
            for _, v in ipairs(rings) do duration = math.max(duration, (tonumber(v) or 0) + 2) end
            State.threads[#State.threads + 1] = task.spawn(function()
                local stop = os.clock() + duration
                while os.clock() < stop and running do
                    pcall(function() BossTrialPrompt:FireServer({ id = id, jump = true }) end)
                    task.wait(0.1)
                end
                local cleared = {}
                for i = 1, #rings do cleared[i] = true end
                pcall(function() BossTrialPrompt:FireServer({ id = id, cleared = cleared }) end)
                log("boss trial quake: jumped through %d rings", #rings)
            end)
        else
            pcall(function() BossTrialPrompt:FireServer({ id = id, none = true }) end)
        end
    end

    --==========================================================
    -- Non-battle adventure pacing
    --==========================================================
    local lastSent = {}
    local function rateOK(key, interval)
        local last = lastSent[key]
        if last and os.clock() - last < (interval or 2) then return false end
        lastSent[key] = os.clock()
        return true
    end

    local function request(action, arg)
        local ok, res = pcall(function() return AdventureRequest:InvokeServer(action, arg) end)
        if not ok then
            log("request %s error: %s", tostring(action), tostring(res))
            return false, nil
        end
        if type(res) == "table" and res.ok == false then
            log("request %s refused: %s", tostring(action), tostring(res.error))
            return false, res.error
        end
        return true, nil
    end

    local campBusyUntil = 0

    local function tryCampServices()
        if not CONFIG.AutoCamp then return false end
        if os.clock() < campBusyUntil then return true end
        local r, inv, a = State.run, State.inventory, State.adventure
        local cf = type(r) == "table" and r.campFire or nil
        if type(cf) ~= "table" or type(inv) ~= "table" then return false end
        local prices = cf.prices or {}
        local gold = tonumber(inv.gold) or 0
        local me
        for _, m in ipairs((a and a.members) or {}) do if m.userId == LocalPlayer.UserId then me = m break end end
        local function svc(payload, name)
            payload.requestId = HttpService:GenerateGUID(false)
            payload.fromBank = false
            local ok, err = request("CampService", payload)
            if ok then
                campBusyUntil = os.clock() + 0.9
                log("camp: %s", name)
                return true
            end
            campBusyUntil = os.clock() + 0.5
            log("camp: %s failed: %s", name, tostring(err))
            return true
        end
        -- Rest first when missing a meaningful amount and we can afford it.
        if CONFIG.CampHeal and me and type(me.hp) == "number" and type(me.maxHp) == "number" and me.hp < me.maxHp then
            local price = tonumber(prices.Heal) or 0
            if gold >= price and (me.maxHp - me.hp) >= me.maxHp * 0.15 then
                if svc({ service = "Heal" }, "Heal") then return true end
            end
        end
        if CONFIG.CampFeast and not cf.feast and gold >= (tonumber(prices.Feast) or math.huge) then
            if svc({ service = "Feast" }, "Feast") then return true end
        end
        -- Sharpen gear that is actually equipped, when the next step is affordable.
        local sharpen = prices.Sharpen or {}
        for _, g in ipairs(inv.gear or {}) do
            if CONFIG.CampSharpen and g.equippedIn and not g.sharpenWait then
                local step = (tonumber(g.sharpen) or 0) + 1
                local price = tonumber(sharpen[step])
                if price and gold >= price and g.sharpenNext and next(g.sharpenNext) ~= nil then
                    if svc({ service = "Sharpen", uid = g.uid }, "Sharpen " .. tostring(g.itemId)) then return true end
                end
            end
        end
        return false
    end

    -- Campfire Crafting / Auto-equip.
    -- LOADOUT CRITERIA: CONFIG.LoadoutSlots is a JSON object of per-slot item
    -- names chosen in the Loadout tab (Weapon, Helmet, Chestplate, Leggings,
    -- Boots, Charm, Accessory). A chosen slot target is exclusive for crafting
    -- and wins equipping. Blank slots use class-aware power scoring: rarity +
    -- useful stat weights, respecting CanEquip subclass restrictions.
    local campCraftBusyUntil = 0
    local campEquipBusyUntil = 0
    local function normCriteria(text)
        local s = string.lower(tostring(text or ""))
        s = s:gsub("['’]s%f[%A]", ""):gsub("['’]", "")
        s = s:gsub("[^%w]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
        return s
    end
    local function criteriaTerms(raw)
        local out, seen = {}, {}
        for part in string.gmatch(tostring(raw or ""), "[^,;\\n]+") do
            local n = normCriteria(part)
            if n ~= "" and n ~= "best" and n ~= "auto" and n ~= "class" and n ~= "default" and n ~= "any" and not seen[n] then
                seen[n] = true
                out[#out + 1] = n
            end
        end
        return out
    end
    local function textMatches(text, terms)
        if #terms == 0 then return false end
        local hay = normCriteria(text)
        if hay == "" then return false end
        for _, term in ipairs(terms) do
            if term ~= "" and (hay:find(term, 1, true) or term:find(hay, 1, true)) then return true end
        end
        return false
    end
    local function playerClassInfo()
        for _, m in ipairs((State.adventure and State.adventure.members) or {}) do
            if m.userId == LocalPlayer.UserId then return tostring(m.classId or ""), tostring(m.subclass or "") end
        end
        return "", ""
    end
    local function itemInfo(id)
        if okItem and type(ItemCatalog.Get) == "function" then
            local good, it = pcall(ItemCatalog.Get, id)
            if good and type(it) == "table" then return it end
        end
        return nil
    end
    local function canEquipItem(it, cls, sub)
        if type(it) ~= "table" then return false end
        if okItem and type(ItemCatalog.CanEquip) == "function" then
            local ok, can = pcall(ItemCatalog.CanEquip, it, cls, sub)
            if ok then return can == true end
        end
        if type(it.classes) == "table" and #it.classes > 0 then
            for _, c in ipairs(it.classes) do if tostring(c) == cls then return true end end
            return false
        end
        return true
    end
    local gearBaseValue = { Common = 6, Uncommon = 10, Rare = 20, Epic = 40, Legendary = 80, Mythic = 160 }
    local function gearPower(it, cls)
        if type(it) ~= "table" then return 0 end
        local weights = { maxHp = 0.25, physAtk = 2, magPow = 2, physDef = 2, magRes = 1.5, speed = 1,
            accuracy = 25, evasion = 20, critChance = 80, critDamage = 20, faith = 1.5, luck = 1.5 }
        local main = okItem and type(ItemCatalog.CLASS_STAT) == "table" and ItemCatalog.CLASS_STAT[cls] or nil
        if main then weights[main] = (weights[main] or 1) + 2 end
        if cls == "Warlock" then weights.magPow = math.max(weights.magPow or 0, 3) end
        local score = (gearBaseValue[it.rarity] or 0) * 100
        for k, v in pairs(type(it.bonuses) == "table" and it.bonuses or {}) do
            if type(v) == "number" then score = score + v * (weights[k] or 1) end
        end
        if type(it.classes) == "table" and #it.classes > 0 then score = score + 35 end
        if it.trait or it.spellSkill then score = score + 20 end
        return score
    end
    -- Per-slot loadout criteria chosen in the Loadout tab. Stored as a JSON
    -- object in the string option LoadoutSlots, e.g. {"Weapon":"Plaguebound Tome"}.
    local function loadoutSlotTargets()
        local out = {}
        local raw = tostring(CONFIG.LoadoutSlots or "")
        if raw == "" then return out end
        local ok, decoded = pcall(HttpService.JSONDecode, HttpService, raw)
        if ok and type(decoded) == "table" then
            for slot, wanted in pairs(decoded) do
                if type(wanted) == "string" and wanted ~= "" then out[tostring(slot)] = wanted end
            end
        end
        return out
    end
    local function itemMatchesLoadout(it, rec, slotTargets)
        if type(slotTargets) ~= "table" then return false end
        local slot = it and it.slot and tostring(it.slot) or ""
        local wanted = slot ~= "" and slotTargets[slot] or nil
        if not wanted then return false end
        local wn = normCriteria(wanted)
        for _, field in ipairs({ it and it.name, it and it.id, rec and rec.result, rec and rec.id }) do
            if field and normCriteria(field) == wn then return true end
        end
        return false
    end

    -- Equip the best owned legal gear for each slot. Explicit per-slot Loadout
    -- targets always beat normal score picks; otherwise highest class value wins.
    local function tryCampEquip()
        if not (CONFIG.AutoCamp and CONFIG.AutoCampEquip) then return false end
        if os.clock() < campEquipBusyUntil then return true end
        local r, inv = State.run, State.inventory
        if type(r) ~= "table" or r.phase ~= "Camp" or type(inv) ~= "table" then return false end
        local cls, sub = playerClassInfo()
        if cls == "" then return false end
        local terms = loadoutSlotTargets()
        local campKey = tostring(r.region or 0) .. ":" .. tostring(r.stage or 0) .. ":" .. tostring(r.snow and r.snow.stage or "")
        if State.campEquipKey ~= campKey then
            State.campEquipKey = campKey
            State.campEquipDenied = {}
        end
        local denied = State.campEquipDenied or {}
        State.campEquipDenied = denied
        local bestBySlot = {}
        for _, g in ipairs(inv.gear or {}) do
            local it = itemInfo(g.itemId)
            if it and it.kind == "gear" and it.slot and canEquipItem(it, cls, sub) and not denied[tostring(g.uid)] then
                local slot = tostring(it.slot)
                local score = gearPower(it, cls)
                if itemMatchesLoadout(it, nil, terms) then score = score + 1e9 end
                local prev = bestBySlot[slot]
                if not prev or score > prev.score then bestBySlot[slot] = { g = g, it = it, score = score, slot = slot } end
            end
        end
        local choice = nil
        for _, b in pairs(bestBySlot) do
            if not b.g.equippedIn and (not choice or b.score > choice.score) then choice = b end
        end
        if not choice then return false end
        local ok, err = request("Equip", choice.g.uid)
        campEquipBusyUntil = os.clock() + (ok and 1.0 or 0.8)
        if ok then
            local wanted = itemMatchesLoadout(choice.it, nil, terms)
            log("campfire equip: %s -> %s (%s, power %.0f%s)", tostring(choice.it.name or choice.g.itemId), tostring(choice.slot),
                tostring(choice.it.rarity or "?"), choice.score, wanted and ", loadout target" or "")
        else
            denied[tostring(choice.g.uid)] = true
            log("campfire equip: %s failed: %s", tostring(choice.it.name or choice.g.itemId), tostring(err))
        end
        return true
    end

    -- Craft only missing class-legal upgrades. One best item per slot per camp:
    -- a chosen Loadout-tab target for that slot is exclusive; otherwise power picks.
    -- If a target is unaffordable now it stays on the list for a later camp.
    local function tryCampCraft()
        if not (CONFIG.AutoCamp and CONFIG.AutoCampCraft) then return false end
        if os.clock() < campCraftBusyUntil then return true end
        local r, inv, a = State.run, State.inventory, State.adventure
        if type(r) ~= "table" or type(inv) ~= "table" then return false end
        local campKey = tostring(r.region or 0) .. ":" .. tostring(r.stage or 0) .. ":" .. tostring(r.snow and r.snow.stage or "")
        if State.campCraftKey ~= campKey then
            State.campCraftKey = campKey
            State.campCrafted = {}
            State.campCraftedSlots = {}
            State.campCraftFailed = {}
        end
        local crafted = State.campCrafted or {}
        local craftedSlots = State.campCraftedSlots or {}
        local failed = State.campCraftFailed or {}
        State.campCrafted, State.campCraftedSlots, State.campCraftFailed = crafted, craftedSlots, failed
        local counts = {}
        local function addMats(list)
            if type(list) ~= "table" then return end
            for k, v in pairs(list) do
                if type(v) == "table" then
                    local id = v.itemId or v.id or v.materialId or v.name
                    local n = tonumber(v.count or v.amount or v.qty) or 0
                    if id and n > 0 then counts[tostring(id)] = (counts[tostring(id)] or 0) + n end
                elseif type(k) == "string" and type(v) == "number" and v > 0 then
                    counts[k] = (counts[k] or 0) + v
                end
            end
        end
        addMats(inv.materials)
        if type(inv.stash) == "table" then addMats(inv.stash.materials) end
        local cls, sub = playerClassInfo()
        if cls == "" then return false end
        local terms = loadoutSlotTargets()
        local owned, bestOwnedBySlot = {}, {}
        for _, g in ipairs(inv.gear or {}) do
            if type(g) == "table" and g.itemId then
                owned[tostring(g.itemId)] = true
                local it = itemInfo(g.itemId)
                if it and it.kind == "gear" and it.slot and canEquipItem(it, cls, sub) then
                    local slot = tostring(it.slot)
                    local sc = gearPower(it, cls)
                    if itemMatchesLoadout(it, nil, terms) then sc = sc + 1e9 end
                    if not bestOwnedBySlot[slot] or sc > bestOwnedBySlot[slot] then bestOwnedBySlot[slot] = sc end
                end
            end
        end
        if type(inv.stash) == "table" then
            for _, g in ipairs(type(inv.stash.gear) == "table" and inv.stash.gear or {}) do
                if type(g) == "table" and g.itemId then owned[tostring(g.itemId)] = true end
            end
        end
        local candidates = {}
        for _, rec in ipairs(inv.recipes or {}) do
            if type(rec) == "table" and rec.id and not crafted[tostring(rec.id)] then
                local retryAt = tonumber(failed[tostring(rec.id)]) or 0
                if os.clock() >= retryAt then
                    local it = itemInfo(rec.result)
                    local allowed = it and it.kind == "gear" and it.slot and canEquipItem(it, cls, sub)
                    if allowed and not owned[tostring(rec.result)] then
                        local slot = tostring(it.slot)
                        local sc = gearPower(it, cls)
                        local wanted = itemMatchesLoadout(it, rec, terms)
                        if wanted then sc = sc + 1e9 end
                        local targetLocked = terms[slot] ~= nil
                        if not craftedSlots[slot] and (not targetLocked or wanted) and sc > (bestOwnedBySlot[slot] or 0) then
                            local affordable, matCount = true, 0
                            for _, m in ipairs(rec.materials or {}) do
                                local need = tonumber(m.count) or 0
                                local have = counts[tostring(m.itemId)] or 0
                                if have < need then affordable = false break end
                                matCount = matCount + need
                            end
                            if affordable then
                                candidates[#candidates + 1] = { rec = rec, it = it, score = sc, slot = slot, wanted = wanted,
                                    name = it.name or rec.result, rarity = it.rarity or "?" }
                            end
                        end
                    end
                end
            end
        end
        if #candidates == 0 then return false end
        table.sort(candidates, function(x, y)
            if x.wanted ~= y.wanted then return x.wanted end
            if x.score ~= y.score then return x.score > y.score end
            return tostring(x.rec.id) < tostring(y.rec.id)
        end)
        local pick = candidates[1]
        local payload = { recipeId = pick.rec.id, requestId = HttpService:GenerateGUID(false) }
        local ok, err = request("Craft", payload)
        if ok then
            crafted[tostring(pick.rec.id)] = true
            craftedSlots[pick.slot] = true
            campCraftBusyUntil = os.clock() + 1.0
            log("campfire craft: %s for %s (%s%s) -> ok", tostring(pick.name), tostring(pick.slot), tostring(pick.rarity),
                pick.wanted and ", loadout target" or "")
        else
            failed[tostring(pick.rec.id)] = os.clock() + 12
            campCraftBusyUntil = os.clock() + 0.8
            log("campfire craft: %s failed: %s", tostring(pick.rec.id), tostring(err))
        end
        return true
    end

    --==========================================================
    -- Risk awareness: only pick optional fights the party can afford
    --==========================================================
    local function partyReadiness()
        local a = State.adventure
        local count, levels, health = 0, 0, 0
        for _, m in ipairs((a and a.members) or {}) do
            if m.present ~= false then
                count = count + 1
                levels = levels + (tonumber(m.level) or 1)
                local hp = tonumber(m.hp) or tonumber(m.maxHp) or 1
                local mx = math.max(1, tonumber(m.maxHp) or hp)
                health = health + math.clamp(hp / mx, 0, 1)
            end
        end
        if count == 0 then count, levels, health = 1, 1, 1 end
        return { count = count, level = levels / count, hpRatio = health / count }
    end

    -- The card stars are the game's own difficulty rating.  Grow the comfort
    -- ceiling with character level and party size, shrink it when hurt.
    local function affordableStars()
        if not CONFIG.RiskAware then return 6, partyReadiness() end
        local pr = partyReadiness()
        -- Deliberately conservative: six-star cards (e.g. A Chair in the Storm
        -- -> Dimension Cutter) are still lethal at level 9-10. Only raise the
        -- ceiling to 6 once the party is around level 12 / has real stats.
        local stars = 2 + math.floor(pr.level / 3)
        if pr.count >= 3 then stars = stars + 1 end
        if pr.count >= 4 then stars = stars + 1 end
        if pr.hpRatio < 0.75 then stars = stars - 1 end
        if pr.hpRatio < 0.50 then stars = stars - 1 end
        -- Region 2 hits much harder; stay one tier lower there. Also never
        -- auto-vote a 6-star card in the risk-aware mode (those optional
        -- bosses killed the test runs at level 9-13).
        local region = tonumber(State.run and State.run.region) or 1
        if region >= 2 then stars = stars - 1 end
        -- Region 1 farming: healthy -> four-star cards for fast level XP.
        -- Low HP -> only low-risk cards and lean on the campfire Rest/Heal.
        if CONFIG.Region1XFarm and region == 1 then
            if pr.hpRatio >= 0.70 then stars = 4 else stars = math.min(stars, 2) end
        end
        return math.clamp(stars, 2, 5), pr
    end

    local function chosenCard(r)
        if type(r.cards) ~= "table" or r.chosen == nil then return nil end
        return r.cards[r.chosen] or r.cards[tostring(r.chosen)] or nil
    end

    -- Preferred bosses: names or card/event keywords. A few boss names are
    -- aliased to the card that leads to them (White Star -> Verron etc.).
    local bossAliases = {
        verron = { "white star", "verron", "arbiter" },
        arbiter = { "white star", "verron", "arbiter" },
        demonswordsman = { "shrine before dawn", "demon swordsman" },
        kugoblack = { "rift of roses", "kugo black" },
        legendarybroccoli = { "frozen sea", "legendary broccoli" },
        vendingmimic = { "midnight konbini", "vending mimic" },
        rustjaw = { "fairy ring", "gate tyrant", "rustjaw" },
        gatetyrant = { "fairy ring", "gate tyrant", "rustjaw" },
        hollowking = { "bat cave", "hollow king" },
    }
    local function bossMatchesText(text)
        local terms = criteriaTerms(CONFIG.PreferredBosses)
        if #terms == 0 then return false end
        if textMatches(text, terms) then return true end
        local hay = normCriteria(text)
        for _, term in ipairs(terms) do
            local key = term:gsub(" ", "")
            local aliases = bossAliases[term] or bossAliases[key]
            if aliases then
                for _, alias in ipairs(aliases) do
                    if hay:find(normCriteria(alias), 1, true) then return true end
                end
            end
        end
        return false
    end

    local function canTakeOptionalFight(r)
        if not CONFIG.RiskAware then return true end
        local cap, pr = affordableStars()
        if pr.hpRatio < 0.75 then return false end
        local card = chosenCard(r)
        local stars = card and tonumber(card.stars) or 0
        if pr.hpRatio >= 0.70 and card and bossMatchesText(tostring(card.name or "") .. " " .. tostring(card.description or "")) then
            return true
        end
        -- Optional encounters are what killed the earlier test runs (White
        -- Star / Arbiter, Midnight Konbini / Vending Mimic, 6-star Rift of
        -- Roses). Only take them when dramatically overlevelled.
        return pr.level >= 25 and pr.hpRatio >= 0.9 and stars <= cap
    end

    local function looksLikeSnow(value, seen)
        if type(value) == "string" then
            local low = string.lower(value)
            if low:find("snow", 1, true) or low:find("frost", 1, true) or low:find("winter", 1, true)
                or low:find("blizzard", 1, true) or low:find("frozen", 1, true) or low:find("glacier", 1, true)
                or low:find("yule", 1, true) or low:find("hollow market", 1, true) or low:find("%f[%a]ice%f[%A]") then
                return true
            end
            return false
        elseif type(value) == "table" then
            seen = seen or {}
            if seen[value] then return false end
            seen[value] = true
            for k, v in pairs(value) do
                if type(k) == "string" and (looksLikeSnow(k, seen) or (type(v) == "string" and looksLikeSnow(v, seen))) then return true end
                if type(v) == "string" and looksLikeSnow(v, seen) then return true end
            end
        end
        return false
    end

    local optionScore
    local pathTried = {}
    local pathDenied = {}
    local pathWait = {}
    local duelScheduled = {}
    local duelChoices = {}

    local function tickRoadside(r)
        local phase = r.phase
        local stage = r.stage or 0
        local key = "road:" .. tostring(phase) .. ":" .. tostring(stage) .. ":" .. tostring(r.deadline or "")
        if pathTried[key] or not rateOK(key, 1.2) then return end
        local choice
        if phase == "Rest" or r.roadKind == "Rest" then
            local pr = partyReadiness()
            local restAt = (CONFIG.Region1XFarm and (tonumber(r.region) or 1) == 1) and 0.75 or 0.68
            choice = (pr.hpRatio < restAt) and "Rest" or "Train"
        else
            -- Rotate the three search tables so the pack gets a mix of
            -- crafting materials.  Stage 0 starts with Forest.
            choice = ((tonumber(stage) or 0) % 3) + 1
        end
        local ok, err = request("PathChoice", choice)
        if ok then pathTried[key] = true end
        log("roadside %s stage %s: choose %s -> %s%s", tostring(phase), tostring(stage), tostring(choice), ok and "ok" or "failed", err and (" " .. tostring(err)) or "")
    end

    local function tickTrainer(r)
        local t = type(r.trainer) == "table" and r.trainer or nil
        if not t then return end
        local uid = tostring(LocalPlayer.UserId)
        local talk = type(t.talks) == "table" and t.talks[uid] or nil
        local key = "trainer:" .. tostring(r.stage) .. ":" .. tostring(t.stepAt or "") .. ":" .. tostring(talk and talk.step or "") .. ":" .. tostring(t.fight and t.fight.by or "")
        if pathTried[key] then return end
        local choice = nil
        local reason = ""
        local cap, pr = affordableStars()
        local brave = (not CONFIG.RiskAware) or (pr.level >= 5 and pr.hpRatio >= 0.8 and cap >= 4)
        if t.fight and not t.fighting and not t.ending then
            local agreed = type(t.fight.agreed) == "table" and t.fight.agreed[uid]
            if not agreed then
                choice = brave and "join" or "refuse"
                reason = brave and "party is prepared" or "optional duel is too dangerous for current level/HP"
            end
        elseif talk and not t.fighting and not t.ending then
            if talk.step == "intro" then
                choice = "approach"
            elseif talk.step == "offer" then
                choice = talk.teach and "teach" or "learn"
            elseif talk.step == "threat" then
                choice = brave and "agree" or "back"
                reason = choice == "back" and "declining dangerous optional fight" or ""
            end
        end
        if not choice then return end
        if not rateOK(key, 0.9) then return end
        local ok, err = request("TrainerChoice", choice)
        if ok then pathTried[key] = true end
        log("trainer stage %s: %s%s -> %s%s", tostring(r.stage), choice, reason ~= "" and (" (" .. reason .. ")") or "", ok and "ok" or "failed", err and (" " .. tostring(err)) or "")
    end

    local function tickAltar(r)
        local a = type(r.altar) == "table" and r.altar or nil
        if not a then return end
        local key = "altar:" .. tostring(r.stage) .. ":" .. tostring(a.step) .. ":" .. tostring(a.stepAt or a.deadline or "")
        if pathTried[key] or not rateOK(key, 1.0) then return end
        if a.step == "choice" then
            local ok2, pr = affordableStars()
            local brave = CONFIG.RiskAware and pr.level >= 7 and pr.hpRatio >= 0.85 and pr.count >= 2
            local choice = brave and "sacrifice" or "refuse"
            local ok, err = request("AltarChoice", { choice = choice })
            if ok then pathTried[key] = true end
            log("altar: %s -> %s%s", choice, ok and "ok" or "failed", err and (" " .. tostring(err)) or "")
        elseif a.step == "pick" then
            local target = (a.lineup or {})[1]
            if target then
                local ok, err = request("AltarChoice", { choice = "pick", target = target })
                if ok then pathTried[key] = true end
                log("altar: pick %s -> %s%s", tostring(target), ok and "ok" or "failed", err and (" " .. tostring(err)) or "")
            end
        end
    end

    local function tickStar(r)
        local s = type(r.star) == "table" and r.star or nil
        if not s then return end
        local key = "star:" .. tostring(r.stage) .. ":" .. tostring(s.step) .. ":" .. tostring(s.stepAt or s.deadline or "")
        if pathTried[key] or not rateOK(key, 1.0) then return end
        if s.step == "choice" then
            local brave = canTakeOptionalFight(r)
            local choice = brave and "touch" or "leave"
            local ok, err = request("StarChoice", { choice = choice })
            if ok then pathTried[key] = true end
            log("star: %s (%s) -> %s%s", choice, brave and "strong enough" or "walking away: not strong enough", ok and "ok" or "failed", err and (" " .. tostring(err)) or "")
        end
    end

    local function tickGlade(r)
        local g = type(r.glade) == "table" and r.glade or nil
        if not g then return end
        local uid = tostring(LocalPlayer.UserId)
        local key = "glade:" .. tostring(r.stage) .. ":" .. tostring(g.scene) .. ":" .. tostring(g.step) .. ":" .. tostring(g.stepAt or g.deadline or "")
        if pathTried[key] or not rateOK(key, 1.0) then return end
        if g.step == "ask" and type(g.choices) == "table" and #g.choices > 0 then
            local best, bestScore = nil, -1e9
            for _, c in ipairs(g.choices) do
                local s = optionScore(c, canTakeOptionalFight(r))
                if s > bestScore then best, bestScore = c, s end
            end
            if best then
                local ok, err = request("GladeChoice", { kind = "pick", id = best.id })
                if ok then pathTried[key] = true end
                log("glade %s: pick %s -> %s%s", tostring(g.scene), tostring(best.id), ok and "ok" or "failed", err and (" " .. tostring(err)) or "")
            end
        elseif g.step == "offer" then
            local eligible = type(g.eligible) == "table" and g.eligible[uid]
            if eligible then
                local brave = canTakeOptionalFight(r)
                local answer = brave and "yes" or "no"
                local ok, err = request("GladeChoice", { kind = "offer", answer = answer })
                if ok then pathTried[key] = true end
                log("glade offer: %s -> %s%s", answer, ok and "ok" or "failed", err and (" " .. tostring(err)) or "")
            end
        end
    end

    -- Mini games are scheduled as soon as RunState advertises their timeline.
    local miniSeen = {}
    local function scheduleAtServerTime(target, fn)
        State.threads[#State.threads + 1] = task.spawn(function()
            local now = Workspace:GetServerTimeNow()
            local delay = target - now
            if delay > 0.05 then task.wait(delay - 0.03) end
            while Workspace:GetServerTimeNow() < target do end
            fn()
        end)
    end

    local function miniSend(payload, label)
        local ok, res = pcall(function() return AdventureRequest:InvokeServer("MiniGameInput", payload) end)
        State.pathChoiceNotBefore = math.max(State.pathChoiceNotBefore or 0, os.clock() + 1.0)
        local good = ok and not (type(res) == "table" and res.ok == false)
        local detail = ""
        if type(res) == "table" then detail = " {ok=" .. tostring(res.ok) .. ", error=" .. tostring(res.error) .. "}"
        elseif not ok then detail = " " .. tostring(res) end
        log("minigame %s -> %s%s", label, good and "ok" or "failed", detail)
    end

    local function scheduleMiniGame(pe)
        if not CONFIG.AutoPathEvent then return end
        local g = type(pe) == "table" and pe.game or nil
        if type(g) ~= "table" or type(pe.mode) ~= "string" or pe.mode ~= "game" then return end
        local mk = tostring(pe.id) .. ":" .. tostring(g.startAt or g.inputAt or pe.stepAt) .. ":" .. tostring(g.kind)
        if miniSeen[mk] then return end
        miniSeen[mk] = true
        local kind = g.kind
        if kind == "coop" then
            local calls = g.calls or {}
            for i, call in ipairs(calls) do
                local now = Workspace:GetServerTimeNow()
                local target = tonumber(call) or now
                if now <= target + 2.0 then
                    local function fire()
                        if Workspace:GetServerTimeNow() < target then return end
                        miniSend({ call = i, t = Workspace:GetServerTimeNow() }, "coop call " .. i)
                    end
                    if now >= target then task.defer(fire) else scheduleAtServerTime(target + 0.01, fire) end
                end
            end
        elseif kind == "timing" then
            for i, rnd in ipairs(g.rounds or {}) do
                local startT = tonumber(rnd.start) or 0
                local len = tonumber(rnd.length) or 0
                local period = tonumber(rnd.period) or 1
                local zone = tonumber(rnd.zone) or 0.5
                local now = Workspace:GetServerTimeNow()
                local bestT = nil
                for k = 0, 10 do
                    local a1 = startT + k * 2 * period + period * zone
                    local a2 = startT + k * 2 * period + period * (2 - zone)
                    for _, cand in ipairs({ a1, a2 }) do
                        if cand >= startT and cand <= startT + len and cand >= now - 0.02 then
                            if not bestT or cand < bestT then bestT = cand end
                        end
                    end
                end
                if bestT then
                    local t = bestT
                    scheduleAtServerTime(t + 0.005, function()
                        miniSend({ round = i, t = Workspace:GetServerTimeNow() }, "timing round " .. i)
                    end)
                elseif now >= startT and now <= startT + len then
                    task.defer(function() miniSend({ round = i, t = Workspace:GetServerTimeNow() }, "timing late " .. i) end)
                end
            end
        elseif kind == "memory" then
            local seq = g.sequence
            if type(seq) == "table" and #seq > 0 then
                local at = tonumber(g.inputAt) or Workspace:GetServerTimeNow()
                local function fire() miniSend({ seq = copyList(seq) }, "memory sequence") end
                if Workspace:GetServerTimeNow() >= at then task.defer(fire) else scheduleAtServerTime(at + 0.05, fire) end
            else
                -- First state can arrive before the rune sequence is populated.
                -- Forget this key so the next update schedules the real order.
                miniSeen[mk] = nil
            end
        elseif kind == "luck" then
            local uid = tostring(LocalPlayer.UserId)
            local opened = type(g.opened) == "table" and g.opened[uid] or nil
            if not opened then
                -- Wait for the game to actually start; an input before startAt is
                -- accepted by the invoke but not counted ("Play the game!").
                local startT = tonumber(g.startAt) or Workspace:GetServerTimeNow()
                local function fire() miniSend({ chest = 2 }, "luck chest 2") end
                if Workspace:GetServerTimeNow() >= startT then
                    task.defer(fire)
                else
                    scheduleAtServerTime(startT + 0.08, fire)
                end
            end
        else
            log("minigame kind %s has no dedicated handler", tostring(kind))
        end
    end

    local function tickDuel(r)
        if not CONFIG.AutoDuel then return end
        local d = type(r.duel) == "table" and r.duel or nil
        if not d then return end
        local step = d.step
        local uid = tostring(LocalPlayer.UserId)
        local now = Workspace:GetServerTimeNow()
        local stamp = tostring(d.round) .. ":" .. tostring(d.stepAt) .. ":" .. tostring(d.deadline)
        if step == "ask" then
            local readyAt = (tonumber(d.stepAt) or 0) + 0.8
            if okDuel and type(DuelCatalog.Get) == "function" then
                local ok, def = pcall(DuelCatalog.Get, d.id)
                if ok and type(def) == "table" and def.rounds and def.rounds[d.round] then
                    readyAt = (tonumber(d.stepAt) or 0) + #(def.rounds[d.round].ask or "") / 30 + 0.15
                end
            end
            if now >= readyAt then
                local key = "ask:" .. tostring(d.id) .. ":" .. stamp
                if not duelChoices[key] and rateOK(key, 2) then
                    -- All replies are narrative flavour. Prefer a friendly/curious one
                    -- if the definition is readable, otherwise answer 1.
                    local index = 1
                    local ok, def = pcall(function() return DuelCatalog.Get(d.id) end)
                    local round = ok and type(def) == "table" and def.rounds and def.rounds[d.round] or nil
                    local replies = round and round.replies or {}
                    local bestScore = -1e9
                    for i, rep in ipairs(replies) do
                        local txt = string.lower(tostring(rep.text or ""))
                        local sc = 0
                        if txt:find("protect", 1, true) or txt:find("friends", 1, true) or txt:find("worthy", 1, true)
                            or txt:find("power", 1, true) or txt:find("yes", 1, true) or txt:find("both", 1, true) then sc = sc + 2 end
                        if txt:find("nothing", 1, true) or txt:find("passing", 1, true) or txt:find("...", 1, true) then sc = sc - 1 end
                        if sc > bestScore then bestScore, index = sc, i end
                    end
                    local ok2, err = request("DuelChoice", { kind = "reply", index = index })
                    if ok2 then duelChoices[key] = true end
                    log("duel %s round %s: reply %d -> %s%s", tostring(d.id), tostring(d.round), index, ok2 and "ok" or "failed", err and (" " .. tostring(err)) or "")
                end
            end
        elseif step == "parry" then
            local key = "parry:" .. tostring(d.stepAt) .. ":" .. tostring(d.cutAt)
            if not duelScheduled[key] then
                duelScheduled[key] = true
                local cutAt = tonumber(d.cutAt)
                if cutAt then
                    State.threads[#State.threads + 1] = task.spawn(function()
                        local wait = cutAt - Workspace:GetServerTimeNow()
                        if wait > 0.06 then task.wait(wait - 0.03) end
                        while Workspace:GetServerTimeNow() < cutAt do end
                        local at = Workspace:GetServerTimeNow()
                        local ok2, err = request("DuelParry", { at = at })
                        log("duel %s: PARRY at %+.0f ms -> %s%s", tostring(d.id), (at - cutAt) * 1000, ok2 and "ok" or "failed", err and (" " .. tostring(err)) or "")
                    end)
                end
            end
        elseif step == "offer" then
            local eligible = type(d.eligible) == "table" and d.eligible[uid]
            if eligible then
                local key = "offer:" .. tostring(d.id) .. ":" .. stamp
                if not duelChoices[key] and rateOK(key, 1) then
                    local ok2, err = request("DuelChoice", { kind = "offer", answer = "learn" })
                    if ok2 then duelChoices[key] = true end
                    log("duel %s: accept subclass offer -> %s%s", tostring(d.id), ok2 and "ok" or "failed", err and (" " .. tostring(err)) or "")
                end
            end
        end
    end

    optionScore = function(opt, allowFight)
        local score = 0
        if CONFIG.AlwaysSnowPath and looksLikeSnow(opt) then score = score + 100000 end
        local name = string.lower(tostring(opt.name or opt.id or ""))
        local text = string.lower(tostring(opt.text or ""))
        if bossMatchesText(tostring(opt.name or "") .. " " .. tostring(opt.text or "") .. " " .. tostring(opt.desc or opt.description or "")) then
            score = score + 300
        end
        if opt.id == "win" or name:find("rolls away", 1, true) or name:find("success", 1, true) then score = score + 100 end
        if opt.id == "lose" then score = score - 100 end
        if opt.fight then
            if allowFight == false then
                score = score - 45
            else
                score = score + 8
            end
        end
        for _, s in ipairs({ "reward", "gold", "treasure", "blessed", "relic", "curio", "opening", "power", "upgrade", "heal", "full", "learn", "teach", "master", "treasure", "gift" }) do
            if text:find(s, 1, true) then score = score + 3 end
        end
        for _, s in ipairs({ "lose", "damage", "hp", "curse", "penalty", "trap", "ambush" }) do
            if name:find(s, 1, true) then score = score - 4 end
        end
        for _, s in ipairs({ "walk away", "leave", "flee", "escape", "back down", "refuse", "decline" }) do
            if name:find(s, 1, true) then score = score + 2 end
        end
        if opt.available == false then score = score - 1000 end
        return score
    end

    local function partyMeetsNeeds(needs)
        if type(needs) ~= "string" or needs == "" then return true end
        local low = string.lower(needs)
        local memberText = {}
        local a = State.adventure
        for _, m in ipairs((a and a.members) or {}) do
            for _, v in ipairs({ m.classId, m.race, m.subclass }) do
                if type(v) == "string" and v ~= "" then memberText[#memberText + 1] = string.lower(v) end
            end
        end
        local mentionsKnown = false
        for _, name in ipairs({ "warrior", "rogue", "archer", "mage", "healer", "warlock", "brawler", "ronin", "scythe", "sixeyes", "hakari", "bones", "oracle" }) do
            if low:find(name, 1, true) then
                mentionsKnown = true
                for _, mt in ipairs(memberText) do if mt:find(name, 1, true) then return true end end
            end
        end
        return not mentionsKnown
    end

    local function chooseOption(options, allowFight)
        local best, bestScore = nil, -1e9
        for i, opt in ipairs(options or {}) do
            local s = optionScore(opt, allowFight)
            if s > bestScore then best, bestScore = opt, s end
        end
        return best, bestScore
    end

    local function tickWorld()
        local r, a = State.run, State.adventure
        if type(r) ~= "table" or type(a) ~= "table" then return end
        local phase = r.phase
        local stage = r.stage or 0

        -- Subclass choice window. A named preference is honoured when it is
        -- offered; the default "Random" rolls uniformly among the subclasses
        -- actually available to the current class/run.
        if CONFIG.AutoPickSubclass and type(r.subclassPick) == "table" then
            local picks = r.subclassPick[tostring(LocalPlayer.UserId)]
            if type(picks) == "table" and #picks > 0 then
                local chosen = nil
                local pref = tostring(CONFIG.PreferredSubclass or "")
                local lowPref = string.lower(pref)
                if pref ~= "" and lowPref ~= "random" and lowPref ~= "auto" then
                    for _, id in ipairs(picks) do if id == pref then chosen = id break end end
                end
                if not chosen then chosen = picks[math.random(1, #picks)] end
                local key = "subpick:" .. tostring(stage) .. ":" .. tostring(r.region) .. ":" .. table.concat(picks, ",")
                if not pathTried[key] and rateOK(key, 1.5) then
                    local ok, err = request("PickSubclass", { subclassId = chosen })
                    if ok then pathTried[key] = true end
                    log("subclass: pick %s from [%s] using %s -> %s%s", tostring(chosen), table.concat(picks, ","), tostring(pref), ok and "ok" or "failed", err and (" " .. tostring(err)) or "")
                end
                return
            end
        end

        -- Skip long story / hall / dialogue cutscenes. The game exposes a
        -- CutsceneSkip event with {open, voters, votes, needed}; vote as soon
        -- as it opens instead of waiting out a 60s+ cinematic.
        if CONFIG.AutoCutscene and type(State.cutscene) == "table" and State.cutscene.open then
            local voters = State.cutscene.voters or {}
            local already = false
            for _, v in ipairs(voters) do if tostring(v) == tostring(LocalPlayer.UserId) then already = true break end end
            if not already and rateOK("cutsceneSkip", 1.2) then
                local ok, err = request("SkipCutscene")
                if ok then log("cutscene: skip vote sent (%s/%s)", tostring(State.cutscene.votes or 0), tostring(State.cutscene.needed or 1))
                else log("cutscene: skip failed %s", tostring(err)) end
            end
        end

        -- Auto-invest every available stat point into the chosen stat. The
        -- dropdown in WindUI defaults to Constitution (Strength, Dexterity,
        -- Agility, Intelligence, Faith, Luck and Charm are also selectable).
        if CONFIG.AutoInvestStats and (phase == "Camp" or phase == "Merchant") and type(State.inventory) == "table" then
            local pts = tonumber(State.inventory.statPoints) or 0
            local stat = tostring(CONFIG.PreferredStat or "Constitution")
            if pts > 0 and rateOK("investStats:" .. tostring(pts), 1.0) then
                local ok, err = request("InvestPoints", { [stat] = pts })
                if ok then
                    log("stats: invested %d points in %s -> ok", pts, stat)
                else
                    log("stats: invest %d in %s refused: %s", pts, stat, tostring(err))
                end
            end
        end

        if phase == "Gathering" and CONFIG.AutoGathering then
            local me
            for _, m in ipairs(a.members or {}) do if m.userId == LocalPlayer.UserId then me = m break end end
            if a.state == "Ready" then
                if me and not me.ready and rateOK(seqKey("ready", stage), 1) then
                    local ok = request("SetReady", true)
                    log("gathering: SetReady %s", ok and "ok" or "failed")
                elseif me and me.ready and a.canBegin and a.leaderUserId == LocalPlayer.UserId then
                    if rateOK("begin:" .. tostring(stage), 4) then
                        local ok, err = request("BeginAdventure")
                        log("gathering: BeginAdventure %s%s", ok and "ok" or "failed", err and (" (" .. tostring(err) .. ")") or "")
                    end
                end
            end
            return
        end

        if phase == "Battle" then return end

        if phase == "Vote" and CONFIG.AutoVote then
            local cards = r.cards or {}
            if #cards > 0 then
                local cap, pr = affordableStars()
                local region = tonumber(r.region) or 1
                local idx, best = 1, -1e9
                for i, c in ipairs(cards) do
                    local stars = tonumber(c.stars) or 1
                    local sc = stars * 10
                    local snow = CONFIG.AlwaysSnowPath and looksLikeSnow(c)
                    if snow then
                        -- Always take a snow option over a non-snow one, but when
                        -- every card on the snow trail counts as snow, prefer the
                        -- LOWEST-star card so we do not walk into a 6-star boss
                        -- at orange HP just to prove a point.
                        sc = sc + 100000 - stars * 100
                    end
                    if CONFIG.RiskAware and stars > cap then
                        -- Too dangerous for this party: strongly avoid it, but
                        -- if every card is above the ceiling take the least bad.
                        sc = sc - (stars - cap) * 100
                    end
                    if CONFIG.Region1XFarm and region == 1 and pr.hpRatio < 0.70 and not snow then
                        -- Low HP: prefer a safe rest/healing card if one is on the ballot.
                        local t = string.lower(tostring(c.name or "") .. " " .. tostring(c.description or ""))
                        if t:find("camp", 1, true) or t:find("rest", 1, true) or t:find("heal", 1, true)
                            or t:find("spring", 1, true) or t:find("sanctuary", 1, true) or t:find("refuge", 1, true)
                            or t:find("shrine", 1, true) or t:find("hearth", 1, true) then
                            sc = sc + 25
                        end
                    end
                    if bossMatchesText(tostring(c.name or "") .. " " .. tostring(c.description or "")) then
                        sc = sc + 300
                    end
                    -- Events that the script can play perfectly are attractive;
                    -- hard unknown events are de-prioritised slightly.
                    if c.event == "Game_Coop" or c.event == "Game_Timing" or c.event == "Game_Memory" then sc = sc + 2 end
                    if sc > best then best, idx = sc, i end
                end
                local deadline = tostring(r.deadline or "")
                -- A stage can vote more than once (snow sub-stages and the first
                -- vote after coming back). Key by the actual ballot, not just
                -- the stage/snow counter, or the return vote is skipped.
                local ballot = {}
                for _, c in ipairs(cards) do ballot[#ballot + 1] = tostring(c.name or c.event or c.id or "?") .. ":" .. tostring(c.stars or 0) end
                local k = "vote:" .. stage .. ":" .. tostring(r.snow and r.snow.stage or "main") .. ":" .. table.concat(ballot, "|")
                local voted = type(r.votes) == "table" and (r.votes[tostring(LocalPlayer.UserId)] ~= nil or r.votes[LocalPlayer.UserId] ~= nil)
                if voted then pathTried[k] = true end
                if not pathTried[k] and not voted and rateOK("voteRate:" .. k, 1.5) then
                    local ok, err = request("Vote", idx)
                    if ok then pathTried[k] = true end
                    log("vote stage %s: card %s (%s, %s stars%s; comfort<=%s lvl%.1f hp%d%%) -> %s%s", tostring(stage), tostring(idx),
                        tostring(cards[idx] and cards[idx].name), tostring(cards[idx] and cards[idx].stars),
                        looksLikeSnow(cards[idx]) and CONFIG.AlwaysSnowPath and " SNOW-PATH" or "",
                        tostring(cap), pr.level, math.floor(pr.hpRatio * 100),
                        ok and "ok" or "failed", err and (" " .. tostring(err)) or "")
                end
            end
            return
        end

        if phase == "Travel" and CONFIG.AutoTravel then
            local deadline = tostring(r.deadline or "")
            local k = "skip:" .. stage .. ":" .. deadline
            if not pathTried[k] and rateOK(k, 1.0) then
                local skip = type(r.travelSkip) == "table" and r.travelSkip[tostring(LocalPlayer.UserId)]
                if not skip then
                    local ok, err = request("SkipTravel")
                    if ok then pathTried[k] = true end
                    log("travel: skip -> %s%s", ok and "ok" or "failed", err and (" " .. tostring(err)) or "")
                end
            end
            return
        end

        if phase == "Rest" or phase == "Scavenge" or phase == "Outcome" then
            if phase ~= "Outcome" then tickRoadside(r) end
            return
        end

        if phase == "Trainer" then
            if CONFIG.AutoDialogue then tickTrainer(r) end
            return
        end

        if phase == "Altar" then
            if CONFIG.AutoDialogue then tickAltar(r) end
            return
        end

        if phase == "Star" then
            if CONFIG.AutoDialogue then tickStar(r) end
            return
        end

        if phase == "Glade" then
            if CONFIG.AutoDialogue then tickGlade(r) end
            return
        end

        if phase == "Camp" or phase == "Merchant" then
            if phase == "Camp" and CONFIG.AutoCamp and tryCampEquip() then return end
            if CONFIG.AutoCamp and tryCampServices() then return end
            if phase == "Camp" and CONFIG.AutoCamp and tryCampCraft() then return end
            local readySet = type(r.campReady) == "table" and r.campReady[tostring(LocalPlayer.UserId)] or nil
            if not readySet and rateOK("campready:" .. stage, 1.2) then
                local ok, err = request("CampReady", true)
                log("camp stage %s: CampReady -> %s%s", tostring(stage), ok and "ok" or "failed", err and (" " .. tostring(err)) or "")
            end
            return
        end

        if phase == "Duel" then
            tickDuel(r)
            return
        end

        if phase == "PathEvent" or phase == "Event" then
            if phase == "PathEvent" and type(r.pathEvent) == "table" then
                local pe = r.pathEvent
                scheduleMiniGame(pe)
                if CONFIG.AutoPathEvent and pe.step ~= "results" then
                    local options = pe.options or {}
                    if #options > 0 then
                        local readyToPick = false
                        if pe.mode == "game" then
                            local uid = tostring(LocalPlayer.UserId)
                            local g = pe.game
                            local done = false
                            if type(g) == "table" then
                                -- Never overwrite an "opened / scored" result with an empty done map.
                                if type(g.done) == "table" and g.done[uid] ~= nil and g.done[uid] ~= false and g.done[uid] ~= 0 then done = true end
                                if type(g.scores) == "table" and g.scores[uid] ~= nil then done = true end
                                if type(g.opened) == "table" and g.opened[uid] ~= nil then done = true end
                                local ends = tonumber(g.ends)
                                if ends and Workspace:GetServerTimeNow() > ends + 0.1 then done = true end
                            end
                            readyToPick = done or (pe.step == "choosing" and type(g) ~= "table")
                        else
                            -- Story / vote events show their options first as a reading
                            -- intro (all unavailable), then open the vote.
                            readyToPick = pe.step == "choosing"
                        end
                        if readyToPick and os.clock() >= (State.pathChoiceNotBefore or 0) then
                            local key = tostring(stage) .. ":" .. tostring(pe.id) .. ":" .. tostring(pe.stepAt or pe.deadline)
                            local waitUntil = pathWait[key] or 0
                            if not pathTried[key] and os.clock() >= waitUntil then
                                -- Build a local filtered list. Never mutate the state
                                -- tables: the server refresh replaces them but a local
                                -- mutation can hide every option until timeout.
                                local usable = {}
                                for _, o in ipairs(options) do
                                    local dk = key .. ":" .. tostring(o.id)
                                    if o.available ~= false and not pathDenied[dk] and partyMeetsNeeds(o.needs) then
                                        usable[#usable + 1] = o
                                    end
                                end
                                local opt = nil
                                if #usable > 0 then opt = chooseOption(usable, canTakeOptionalFight(r)) end
                                if not opt and pe.default then
                                    local did = tostring(pe.default)
                                    local dk = key .. ":" .. did
                                    if not pathDenied[dk] then
                                        for _, o in ipairs(options) do
                                            if tostring(o.id) == did and o.available ~= false and partyMeetsNeeds(o.needs) then opt = o break end
                                        end
                                    end
                                end
                                if opt then
                                    if not rateOK(key, 1.0) then return end
                                    local ok, err = request("PathEventChoice", { choice = opt.id })
                                    if ok then
                                        pathTried[key] = true
                                        log("pathevent %s: %s%s -> ok", tostring(pe.id), tostring(opt.name or opt.id), opt.fight and (canTakeOptionalFight(r) and " [fight: ready]" or " [fight avoided if possible: party not ready]") or "")
                                    else
                                        local low = string.lower(tostring(err or ""))
                                        log("pathevent %s: %s refused: %s", tostring(pe.id), tostring(opt.name or opt.id), tostring(err))
                                        if low:find("needs", 1, true) or low:find("requires", 1, true) or low:find("need a", 1, true) or low:find("only ", 1, true) then
                                            pathDenied[key .. ":" .. tostring(opt.id)] = true
                                            pathWait[key] = 0
                                        elseif low:find("play the game", 1, true) or low:find("nothing to choose", 1, true) or low:find("not yet", 1, true) or low:find("wait", 1, true) then
                                            pathWait[key] = os.clock() + 1.5
                                        else
                                            pathDenied[key .. ":" .. tostring(opt.id)] = true
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
            return
        end

        if phase == "Defeat" or phase == "Victory" then
            if CONFIG.AutoEndScreen and rateOK("endscreen:" .. tostring(phase) .. ":" .. tostring(stage), 4) then
                local ok, err = request("ReturnToLobby")
                log("ending (%s, stage %s): ReturnToLobby -> %s%s", tostring(phase), tostring(stage), ok and "ok" or "failed", err and (" " .. tostring(err)) or "")
            end
            return
        end

        if phase == "RegionComplete" or phase == "Complete" then
            if CONFIG.AutoEndScreen and rateOK("complete:" .. stage, 5) then
                local ok, err = request("ReturnToLobby")
                log("complete: ReturnToLobby -> %s%s", ok and "ok" or "failed", err and (" " .. tostring(err)) or "")
            end
            return
        end
    end

    --==========================================================
    -- Wire it up
    --==========================================================
    connect(AdventureState.OnClientEvent, function(s) State.adventure = s end)
    connect(RunState.OnClientEvent, function(s) State.run = s end)
    connect(BattleState.OnClientEvent, function(s) State.battle = s end)
    if InventoryState then connect(InventoryState.OnClientEvent, function(s) State.inventory = s end) end
    if Status then connect(Status.OnClientEvent, function(s) State.status = s end) end
    if BattlePrompt then connect(BattlePrompt.OnClientEvent, function(p) answerPrompt(p) end) end
    if BonePrompt then connect(BonePrompt.OnClientEvent, function(p) answerBonePrompt(p) end) end
    if BossTrialPrompt then connect(BossTrialPrompt.OnClientEvent, function(p) answerBossTrial(p) end) end
    local CutsceneSkip = Remotes:FindFirstChild("CutsceneSkip")
    if CutsceneSkip then connect(CutsceneSkip.OnClientEvent, function(s) if type(s) == "table" then State.cutscene = s end end) end

    local function tickBattleCounter()
        State.runWebhook = State.runWebhook or { battles = 0, inBattle = false }
        local rw = State.runWebhook
        local B = State.battle
        if type(B) == "table" and B.active == true then
            if not rw.inBattle then State.battleSeq = (tonumber(State.battleSeq) or 0) + 1 end
            rw.inBattle = true
        elseif rw.inBattle then
            rw.inBattle = false
            rw.battles = (tonumber(rw.battles) or 0) + 1
            if rw.battles % 3 == 0 then
                spawnTracked(function() pcall(sendRunWebhook, "every 3 battles") end)
            end
        end
    end

    local lastLoopError = nil
    spawnTracked(function()
        while running do
            local ok, err = pcall(function()
                tickWorld()
                tickBattleCounter()
                tickBattle()
            end)
            if not ok and tostring(err) ~= lastLoopError then
                lastLoopError = tostring(err)
                log("loop error: %s", tostring(err))
            end
            task.wait(0.08)
        end
    end)

    spawnTracked(function()
        task.wait(0.4)
        pcall(function() AdventureRequest:InvokeServer("Refresh") end)
        log("main game automation started (place %d)", game.PlaceId)
    end)
    started = true
end

--==============================================================
-- LOBBY
--==============================================================
local function lobbyPlace()
    local Remotes = ReplicatedStorage:WaitForChild("Remotes", 30)
    local LobbyRequest = Remotes:FindFirstChild("LobbyRequest")
    local LobbyState = Remotes:FindFirstChild("LobbyState")
    if not (LobbyRequest and LobbyState) then return end

    local Shared = ReplicatedStorage:WaitForChild("Shared", 20)
    local okQC, QuestCatalog = pcall(require, Shared:WaitForChild("QuestCatalog", 20))
    local okWC, WheelCatalog = pcall(require, Shared:WaitForChild("WheelCatalog", 20))
    local okEC, EventCatalog = pcall(require, Shared:WaitForChild("EventCatalog", 20))
    local okTree, ClassTreeCatalog = pcall(require, Shared:WaitForChild("ClassTreeCatalog", 20))
    local lp = LocalPlayer
    local lastLobby = nil
    local lastLobbyAt = 0
    local lobbySent = {}
    State.lobbyInfo = { claims = {}, spins = 0 }

    local function allow(key, interval)
        local t = os.clock()
        if lobbySent[key] and t - lobbySent[key] < interval then return false end
        lobbySent[key] = t
        return true
    end

    local function call(action, arg)
        local res = table.pack(pcall(function() return LobbyRequest:InvokeServer(action, arg) end))
        State.lobbyInfo.lastRequestAt = os.clock()
        if not res[1] then
            log("lobby %s error: %s", tostring(action), tostring(res[2]))
            return false, nil
        end
        local r = res[2]
        if type(r) == "table" then
            if r.ok == false then return false, r.error or r.reason or "refused" end
            -- The stock ctx.call wrapper returns result.ok and result.error;
            -- success payloads for RaceSpin etc. are carried in that field.
            return true, r.error or r.value or r.result or r.message
        end
        if r == false then return false, "refused" end
        return true, r
    end

    local function attrNum(name) return tonumber(lp:GetAttribute(name)) or 0 end
    local function attrStr(name) return tostring(lp:GetAttribute(name) or "") end
    local lastJSON = {}
    local function attrJSON(name)
        local raw = attrStr(name)
        if lastJSON[name] and lastJSON[name].raw == raw then return lastJSON[name].value end
        local ok, value = pcall(function() return HttpService:JSONDecode(raw) end)
        if not ok or type(value) ~= "table" then value = {} end
        lastJSON[name] = { raw = raw, value = value }
        return value
    end

    local function noteClaim(name, ok, data)
        local text = type(data) == "string" and data or (data == nil and "" or tostring(data))
        if ok then
            log("lobby claimed %s%s", name, text ~= "" and (": " .. text) or "")
            State.lobbyInfo.claims[name] = text
        elseif text ~= "" then
            log("lobby claim %s refused: %s", name, text)
        end
    end

    local function tickLobbyClaims()
        if not CONFIG.AutoClaims then return end
        -- Daily login reward.
        if CONFIG.ClaimDaily and lp:GetAttribute("DailyReady") == true and allow("daily", 3) then
            local ok, data = call("ClaimDaily")
            noteClaim("daily", ok, data)
        end
        -- Playtime gifts (only indexes that the catalog marks ready).
        if okQC and allow("playtimeScan", 1.2) then
            pcall(function()
                local now = Workspace:GetServerTimeNow()
                local raw = HttpService:JSONDecode(attrStr("QuestData") ~= "" and attrStr("QuestData") or "{}")
                local data = QuestCatalog.Normalize(QuestCatalog.Copy(raw), now)
                local played = QuestCatalog.PlayedNow(data, now - (tonumber(lp:GetAttribute("PlaytimeAt")) or now), now)
                local gifts = QuestCatalog.Gifts(data, played)
                local readyIndexes = {}
                for _, g in pairs(gifts) do
                    if CONFIG.ClaimPlaytime and type(g) == "table" and g.index and g.ready and not g.claimed then readyIndexes[#readyIndexes + 1] = g.index end
                end
                table.sort(readyIndexes)
                for _, index in ipairs(readyIndexes) do
                    if allow("playtime:" .. tostring(index), 2) then
                        local ok, res = call("ClaimPlaytime", { index = index })
                        noteClaim("playtime " .. tostring(index), ok, res)
                    end
                end
            end)
            -- Completed daily / weekly / challenge quests.
            pcall(function()
                local now = Workspace:GetServerTimeNow()
                local raw = HttpService:JSONDecode(attrStr("QuestData") ~= "" and attrStr("QuestData") or "{}")
                local data = QuestCatalog.Normalize(QuestCatalog.Copy(raw), now)
                local status = QuestCatalog.Status(data)
                for _, e in ipairs(QuestCatalog.Each(status)) do
                    if CONFIG.ClaimQuests and e and e.quest and e.done and not e.claimed and allow("quest:" .. tostring(e.quest.id), 3) then
                        local ok, res = call("ClaimQuest", { questId = e.quest.id })
                        noteClaim("quest " .. tostring(e.quest.id), ok, res)
                    end
                end
            end)
        end
        -- Christmas pass free rewards.
        if CONFIG.ClaimXmas and allow("xmas", 4) then
            local ok, data = call("XmasPassClaimAll")
            if ok then noteClaim("xmas pass", ok, data) else State.lobbyInfo.claims.xmasWait = data end
        end
        -- Bestiary milestones (claims whatever the server considers claimable).
        if CONFIG.ClaimBestiary and allow("bestiary", 8) then
            local ok, data = call("BestiaryClaim", { all = true })
            if ok then noteClaim("bestiary", ok, data) end
        end
        -- Guild / community chest.
        if CONFIG.ClaimGroupChest and lp:GetAttribute("GroupRewardClaimed") == false and allow("group", 30) then
            local ok, data = call("GroupRewardClaim")
            if ok then noteClaim("group chest", ok, data) end
        end
        -- Spend free skill-tree points on every class that has some.
        if CONFIG.AutoLobbyTree and allow("treeCheck", 2) then
            local trees = attrJSON("ClassTrees")
            State.treeFailed = State.treeFailed or {}
            State.randomTreePath = State.randomTreePath or {}
            for cls, info in pairs(trees) do
                if type(info) == "table" and (tonumber(info.points) or 0) > 0 and allow("tree:" .. tostring(cls), 2) then
                    local upgraded = false
                    local pointsKey = tostring(cls) .. ":" .. tostring(info.points)
                    -- Preferred path first: find which of sub1/sub2/sub3 is the
                    -- configured subclass (Warlock: sub1 = Cursebinder).
                    local priority = {}
                    local branch = nil
                    local wantedSubclass = tostring(CONFIG.PreferredSubclass or "")
                    local lowWanted = string.lower(wantedSubclass)
                    if okTree then
                        local cdef = ClassTreeCatalog.CLASSES and ClassTreeCatalog.CLASSES[cls]
                        if type(cdef) == "table" and type(cdef.subclasses) == "table" then
                            if (wantedSubclass == "" or lowWanted == "random" or lowWanted == "auto") and #cdef.subclasses > 0 then
                                if not State.randomTreePath[cls] then State.randomTreePath[cls] = cdef.subclasses[math.random(1, #cdef.subclasses)] end
                                wantedSubclass = State.randomTreePath[cls]
                            end
                            for i, name in ipairs(cdef.subclasses) do if name == wantedSubclass then branch = i end end
                        end
                    end
                    if branch then
                        priority = { "sub" .. branch, "vitality", "sub" .. branch .. "deep", "sub" .. branch .. "crown",
                            "mastery", "study", "studydeep", "executioner", "ferocity", "focus", "armor", "lifeblood",
                            "stoneskin", "tempo", "swift", "veil", "renewal", "warding", "spellguard", "plunder", "rally", "titan", "phantom", "apex" }
                    else
                        priority = { "vitality", "mastery", "study", "sub1", "sub2", "sub3", "executioner", "ferocity", "focus", "armor", "lifeblood",
                            "stoneskin", "tempo", "swift", "veil", "renewal", "warding", "spellguard", "plunder", "rally", "titan", "phantom", "apex" }
                    end
                    local ranks = type(info.ranks) == "table" and info.ranks or {}
                    for _, nodeId in ipairs(priority) do
                        local key = tostring(cls) .. ":" .. nodeId .. ":" .. pointsKey
                        if not State.treeFailed[key] and (tonumber(ranks[nodeId]) or 0) < (tonumber(ClassTreeCatalog.MAX_RANK) or 5) then
                            local ok, data = call("UpgradeTreeNode", { classId = cls, nodeId = nodeId })
                            if ok then
                                upgraded = true
                                log("lobby upgraded %s tree toward %s: %s -> %s", tostring(cls), tostring(wantedSubclass), tostring(nodeId), tostring(data or "ok"))
                                State.lobbyInfo.claims["tree " .. tostring(cls)] = tostring(nodeId) .. ": " .. tostring(data or "ok")
                            else
                                State.treeFailed[key] = true
                            end
                            break
                        end
                    end
                    if not upgraded then
                        local ok, data = call("UpgradeAllTree", { classId = cls })
                        if ok then
                            log("lobby upgraded %s skill tree: %s", tostring(cls), tostring(data or "ok"))
                            State.lobbyInfo.claims["tree " .. tostring(cls)] = tostring(data or "ok")
                        end
                    end
                end
            end
        end
    end

    local function tickWheel()
        if not CONFIG.AutoWheel then return end
        if not okWC then return end
        local now = Workspace:GetServerTimeNow()
        local h, d = WheelCatalog.Wait(attrNum("WheelHourAt"), attrNum("WheelDay"), now)
        if CONFIG.WheelHourly and type(h) == "number" and h <= 0 and allow("wheel:hourly", 2.5) then
            local ok, data = call("WheelSpin", { kind = "hourly" })
            if ok then log("lobby hourly wheel spun") end
        end
        if CONFIG.WheelDaily and type(d) == "number" and d <= 0 and allow("wheel:daily", 2.5) then
            local ok, data = call("WheelSpin", { kind = "daily" })
            if ok then log("lobby daily wheel spun") end
        end
        if CONFIG.WheelExtra and attrNum("WheelExtra") > 0 and allow("wheel:extra", 2.5) then
            local ok, data = call("WheelSpin", { kind = "extra" })
            if ok then log("lobby extra wheel spun") end
        end
    end

    local function freeSpinCount()
        local n = CONFIG.UseNormalSpins and attrNum("NormalSpins") or 0
        local l = CONFIG.UseLuckySpins and attrNum("LuckySpins") or 0
        return n + l
    end

    local function tickRaceSpins()
        if not CONFIG.AutoSpins then return end
        local info = State.lobbyInfo
        -- RaceSpin rejects with "Wait a moment" if any other LobbyRequest just
        -- ran. Keep a quiet gap, then the normal 1.05s cadence between spins.
        if os.clock() - (info.lastRequestAt or 0) < 1.15 then return end
        if os.clock() < (info.spinBackoffUntil or 0) then return end
        if not allow("raceSpin", 1.05) then return end
        local spinCap = tonumber(CONFIG.MaxAutoSpins) or 0
        if spinCap > 0 and info.spins >= spinCap then return end
        local kind
        if CONFIG.UseNormalSpins and attrNum("NormalSpins") > 0 then kind = "normal"
        elseif CONFIG.UseLuckySpins and attrNum("LuckySpins") > 0 then kind = "lucky" end
        if not kind then return end
        local ok, data = call("RaceSpin", { confirm = true, kind = kind, books = false })
        if ok then
            info.spins = info.spins + 1
            info.spinFailures = 0
            info.spinFirstFailAt = nil
            -- The stock client acknowledges every revealed result.  Without
            -- this the server keeps answering "Wait a moment".
            pcall(function() LobbyRequest:InvokeServer("RaceShown") end)
            local text = type(data) == "string" and data or ""
            if info.spins <= 5 or info.spins % 25 == 0 then
                log("lobby %s race spin #%d%s", kind, info.spins, text ~= "" and (" -> " .. text:sub(1, 120)) or "")
            end
        else
            info.spinFailures = (info.spinFailures or 0) + 1
            info.spinFirstFailAt = info.spinFirstFailAt or os.clock()
            if info.spinFailures == 1 or info.spinFailures % 3 == 0 then
                log("lobby race spin refused (%d): %s", info.spinFailures, tostring(data))
            end
            -- Back off without hanging the rest of the lobby loop.
            info.spinBackoffUntil = os.clock() + 3
            local lowErr = string.lower(tostring(data or ""))
            if lowErr:find("slot", 1, true) and lowErr:find("locked", 1, true) then
                -- The free open race slots are full (slot 1 is the protected
                -- original race). Further spins cannot happen until a slot is
                -- changed manually in Appearance, so do not stall the run.
                info.spinBlocked = true
                log("lobby race spins paused: no open slot (%s)", tostring(data))
            elseif info.spinFailures >= 8 or os.clock() - info.spinFirstFailAt > 45 then
                info.spinBlocked = true
                log("lobby race spins unavailable right now; continuing to the adventure")
            end
        end
    end

    local function tickParty()
        if not CONFIG.AutoParty then return end
        local s = State.lobby
        if type(s) ~= "table" then return end
        local you = s.you or {}
        local myParty = nil
        for _, p in ipairs(s.parties or {}) do
            if p.id == you.partyId then myParty = p break end
            for _, m in ipairs(p.members or {}) do
                if m.userId == LocalPlayer.UserId then myParty = p break end
            end
            if myParty then break end
        end

        local spinsLeft = freeSpinCount()
        local spinCap = tonumber(CONFIG.MaxAutoSpins) or 0
        local spinsDone = true
        if CONFIG.AutoSpins and not State.lobbyInfo.spinBlocked then
            if spinCap > 0 then
                spinsDone = State.lobbyInfo.spins >= spinCap
            else
                spinsDone = spinsLeft <= 0
            end
        end

        if not myParty then
            if allow("createParty", 4) then
                local ok, data = call("CreateParty")
                if ok then log("lobby created party") end
            end
            return
        end
        if myParty.state == "Launching" then return end
        local me
        for _, m in ipairs(myParty.members or {}) do if m.userId == LocalPlayer.UserId then me = m break end end
        if not me then return end
        if not me.ready then
            if allow("ready", 1.5) then
                local ok, data = call("SetReady", true)
                if ok then log("lobby ready") end
            end
            return
        end
        if me.isLeader and spinsDone then
            local allReady = true
            for _, m in ipairs(myParty.members or {}) do if not (m.ready and m.classId) then allReady = false end end
            if allReady and allow("startAdventure", 2.5) then
                -- Fast lobby visits can teleport before the 2.2s timer in
                -- tickWebhook fires. Send the second (last) lobby snapshot here.
                if (tonumber(State.webhook.lobbyVisits) or 0) < 2 and CONFIG.WebhookEnabled then
                    State.webhook.lobbyVisits = 2
                    if not sendWebhook("lobby before adventure", true) then State.webhook.lobbyVisits = 1 end
                end
                local ok, data = call("StartAdventure")
                if ok then log("lobby started adventure") else log("lobby StartAdventure refused: %s", tostring(data)) end
            end
        end
    end

    connect(LobbyState.OnClientEvent, function(s) lastLobby = s; lastLobbyAt = os.clock(); State.lobby = s end)

    local lastLobbyError = nil
    spawnTracked(function()
        while running do
            local ok, err = pcall(function()
                tickRaceSpins()
                tickLobbyClaims()
                tickWheel()
                tickParty()
            end)
            if not ok and tostring(err) ~= lastLobbyError then
                lastLobbyError = tostring(err)
                log("lobby loop error: %s", tostring(err))
            end
            task.wait(0.15)
        end
    end)
    spawnTracked(function()
        task.wait(0.4)
        pcall(function() LobbyRequest:InvokeServer("Refresh") end)
        log("lobby automation started (place %d)", game.PlaceId)
    end)
    started = true
end

--==============================================================
-- WindUI control panel
--==============================================================
local function startWindUI()
    local okUI, WindUI = pcall(function()
        local fn = loadstring(game:HttpGet("https://raw.githubusercontent.com/Footagesus/WindUI/main/dist/main.lua"))
        if not fn then error("WindUI source did not compile") end
        return fn()
    end)
    if not okUI or type(WindUI) ~= "table" then
        log("WindUI could not load (automation still running): %s", tostring(WindUI))
        return
    end
    -- WindUI can fire dropdown callbacks while constructing its widgets. Do
    -- not let that overwrite the saved class / stat preference at startup.
    State.uiIgnoreUntil = os.clock() + 2.0
    local okBuild, err = pcall(function()
        local Window = WindUI:CreateWindow({
            Title = "AutoEverything",
            Folder = "AutoEverything",
            Icon = "solar:folder-2-bold-duotone",
            IconSize = 22,
            NewElements = true,
            HideSearchBar = false,
            OpenButton = {
                Title = "Open AutoEverything",
                CornerRadius = UDim.new(1, 0),
                StrokeThickness = 2,
                Enabled = true,
                Draggable = true,
                OnlyMobile = false,
                Scale = 0.5,
                Color = ColorSequence.new(Color3.fromHex("#30d88a"), Color3.fromHex("#6b8cff")),
            },
            Topbar = { Height = 44, ButtonsType = "Mac" },
        })
        if getgenv then
            local env = getgenv()
            if env.AutoEverything then env.AutoEverything.ui = Window; env.AutoEverything.window = Window end
        end
        State.ui = Window
        pcall(function()
            Window:Tag({
                Title = "v1.0",
                Icon = "github",
                Color = Color3.fromHex("#1c1c1c"),
                Border = true,
            })
        end)

        local Main = Window:Tab({ Title = "Main", Icon = "solar:home-2-bold", Border = true })
        Main:Section({ Title = "Automation", Opened = true })
        local function bindBool(key, title, desc)
            Main:Toggle({
                Title = title,
                Desc = desc,
                Value = CONFIG[key] == true,
                Callback = function(v) setOption(key, v == true) end,
            })
        end
        bindBool("AutoBattle", "Smart battles", "Score every usable skill, strike for perfect timing, dodge / ward / block prompts.")
        bindBool("AutoDodge", "Defence prompts", "Answer the timed ring and read-the-intent prompts during enemy turns.")
        bindBool("AutoPathEvent", "Path events & mini games", "Play co-op, timing, memory and luck games, then pick the reward.")
        bindBool("AutoVote", "Risk-aware path votes", "Prefer richer cards when strong; pick low-star cards when weak or hurt.")
        bindBool("AutoCamp", "Camp services", "Rest when hurt and affordable, buy Feast / Sharpe, then ready up.")
        bindBool("AutoTravel", "Skip travel", "Press Continue / Skip Travel as soon as possible.")
        bindBool("AutoGathering", "Ready & begin", "Set Ready in the gathering lobby and let the leader begin.")
    bindBool("AutoEndScreen", "Defeat / results cleanup", "Return to the lobby automatically after a defeat or cleared region.")
    bindBool("AutoCutscene", "Skip cutscenes", "Vote to skip long story / hall / dialogue cutscenes as soon as skipping is open.")
        bindBool("AutoDialogue", "NPC conversations", "Auto answer duels, trainers, altars, stars and glade choices; declines optional fights unless strong.")
        bindBool("AutoDuel", "Duel mini games", "Auto choose replies, time the parry, accept a subclass offer if eligible.")
        bindBool("AlwaysSnowPath", "Always take the snow path", "Whenever a path card or event option mentions snow / frost / winter / frozen / Hollow Market, choose it over everything else.")

        local Combat = Window:Tab({ Title = "Combat", Icon = "solar:cursor-square-bold", Border = true })
        Combat:Section({ Title = "Strategy", Opened = true })
        Combat:Toggle({
            Title = "Risk-aware encounters",
            Desc = "Do not take optional fights when HP is low or the party is under-levelled for the card's star rating.",
            Value = CONFIG.RiskAware == true,
            Callback = function(v) setOption("RiskAware", v == true) end,
        })
        Combat:Paragraph({
            Title = "How attacks are scored",
            Desc = "The AI reads the live unit sheet: race (Vampire lifesteal etc.), class passive, weapon / spell power, hit chance, crit, guards, cooldowns, energy and statuses. Damage is estimated from DamageMath. Heals, drain, shared lifesteal, shields, control, Hexed / exposed targets and lethal damage all add to the score. Low HP raises the value of healing and Guard.",
        })

        local Party = Window:Tab({ Title = "Lobby", Icon = "solar:folder-2-bold-duotone", Border = true })
        Party:Section({ Title = "Free rewards", Opened = true })
        Party:Toggle({ Title = "Claims & skill tree", Desc = "Daily, playtime gifts, quests, bestiary, Christmas pass, group chest, free tree points.", Value = CONFIG.AutoClaims == true, Callback = function(v) setOption("AutoClaims", v == true) end })
        Party:Toggle({ Title = "Hourly / daily wheel", Desc = "Spin the wheels when ready and use extra spins you already own.", Value = CONFIG.AutoWheel == true, Callback = function(v) setOption("AutoWheel", v == true) end })
        Party:Toggle({ Title = "Race spins", Desc = "Use owned normal and lucky race spins only. Never buys Robux spins.", Value = CONFIG.AutoSpins == true, Callback = function(v) setOption("AutoSpins", v == true) end })
        Party:Toggle({ Title = "Use normal spins", Desc = "Spend the owned Normal Spins counter on race spins.", Value = CONFIG.UseNormalSpins == true, Callback = function(v) setOption("UseNormalSpins", v == true) end })
        Party:Toggle({ Title = "Use lucky spins", Desc = "Spend the owned Lucky Spins counter on better race spins.", Value = CONFIG.UseLuckySpins == true, Callback = function(v) setOption("UseLuckySpins", v == true) end })
        Party:Slider({
            Title = "Max race spins per visit",
            Desc = "0 = use all owned spins. A positive number stops early.",
            Step = 1,
            Value = { Min = 0, Max = 600, Default = math.min(600, tonumber(CONFIG.MaxAutoSpins) or 0) },
            Callback = function(v)
                if type(v) == "table" then
                    if type(v.Value) == "number" then v = v.Value
                    elseif type(v[1]) == "number" then v = v[1]
                    elseif type(v[1]) == "table" then v = v[1].Value end
                end
                local n = tonumber(v)
                if n then setOption("MaxAutoSpins", math.max(0, math.floor(n))) end
            end,
        })
        Party:Toggle({ Title = "Auto party", Desc = "Create a party if needed, SetReady, and StartAdventure as leader when ready.", Value = CONFIG.AutoParty == true, Callback = function(v) setOption("AutoParty", v == true) end })
        Party:Toggle({ Title = "Lobby skill tree", Desc = "Spend free points with UpgradeAllTree for every class that has some.", Value = CONFIG.AutoLobbyTree == true, Callback = function(v) setOption("AutoLobbyTree", v == true) end })

        local Loadout = Window:Tab({ Title = "Loadout", Icon = "solar:folder-2-bold-duotone", Border = true })
        local Bosses = Window:Tab({ Title = "Bosses", Icon = "solar:cursor-square-bold", Border = true })
        local Optional = Window:Tab({ Title = "Optional", Icon = "solar:folder-2-bold-duotone", Border = true })
        Optional:Section({ Title = "Pick exactly which extras run", Opened = true })
        local function bindOptional(key, title, desc)
            Optional:Toggle({ Title = title, Desc = desc, Value = CONFIG[key] == true, Callback = function(v) setOption(key, v == true) end })
        end
        bindOptional("ClaimDaily", "Daily reward", "Claim the login reward when it is ready.")
        bindOptional("ClaimPlaytime", "Playtime gifts", "Open every ready 5–120 minute playtime gift.")
        bindOptional("ClaimQuests", "Completed quests", "Claim finished daily, weekly, challenge and invite quests.")
        bindOptional("ClaimXmas", "Christmas pass rewards", "Claim every free pass reward that is ready.")
        bindOptional("ClaimBestiary", "Bestiary milestones", "Claim all available bestiary reward pages.")
        bindOptional("ClaimGroupChest", "Group / guild chest", "Try the guild supplies chest when it is not yet claimed.")
        bindOptional("WheelHourly", "Hourly prize wheel", "Spin the free hourly wheel when READY!.")
        bindOptional("WheelDaily", "Daily prize wheel", "Spin the free daily wheel when READY!.")
        bindOptional("WheelExtra", "Owned extra wheel spins", "Use WheelExtra spins that are already owned.")
        bindOptional("CampHeal", "Rest at campfire", "Pay camp gold to heal when missing 15%+ HP.")
        bindOptional("CampFeast", "Feast at campfire", "Buy the party-wide damage Feast once per camp when affordable.")
        bindOptional("CampSharpen", "Auto-upgrade equipped gear", "Campfire Sharpen: spend camp gold on upgrade steps for equipped gear up to max.")
        bindOptional("AutoCampCraft", "Auto-craft for my class", "At campfire, choose the best affordable class-legal gear upgrade for an empty/weaker slot and craft it (one per slot per camp; Loadout tab targets first). No random off-class/duplicate gear.")
        bindOptional("AutoCampEquip", "Auto-equip best gear", "At campfire, equip the highest-scoring legal gear for each slot for your current class and subclass. Loadout tab targets take priority.")
        bindOptional("Region1XFarm", "Region 1: farm 4-star XP cards", "While HP is healthy, prefer 4-star cards in region 1 for faster leveling. Below 70% HP prefer safer cards, rest/campfire-heal at the next chance.")
        -- Loadout tab: one searchable dropdown per gear-slot category. Values
        -- are real ItemCatalog gear names. Selections are stored per slot in
        -- CONFIG.LoadoutSlots as JSON text (saveOptions persists strings).
        local loadoutBySlot, loadoutSeen = {}, {}
        local okCatalog, ItemCatalogUI = pcall(function()
            return require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("ItemCatalog", 20))
        end)
        if okCatalog and type(ItemCatalogUI) == "table" then
            -- ItemCatalog keeps its entries in the live table closed over by
            -- Get(); the exported module table is mostly metadata/functions.
            local roots, walked = {}, {}
            for _, v in pairs(ItemCatalogUI) do if type(v) == "table" then roots[#roots + 1] = v end end
            if typeof(getupvalues) == "function" then
                local okUps, ups = pcall(getupvalues, ItemCatalogUI.Get)
                if okUps and type(ups) == "table" then
                    for _, v in pairs(ups) do if type(v) == "table" then roots[#roots + 1] = v end end
                end
            end
            local function addItem(entry, depth)
                if type(entry) ~= "table" or walked[entry] or depth > 3 then return end
                walked[entry] = true
                if entry.kind == "gear" and type(entry.name) == "string" then
                    local name = entry.name:gsub("^%s+", ""):gsub("%s+$", "")
                    local slot = tostring(entry.slot or "")
                    if slot ~= "" and name ~= "" then
                        local key = slot .. "|" .. name
                        if not loadoutSeen[key] then
                            loadoutSeen[key] = true
                            loadoutBySlot[slot] = loadoutBySlot[slot] or {}
                            loadoutBySlot[slot][#loadoutBySlot[slot] + 1] = name
                        end
                    end
                    return
                end
                for _, v in pairs(entry) do if type(v) == "table" then addItem(v, depth + 1) end end
            end
            for _, root in ipairs(roots) do addItem(root, 0) end
        end
        local slotOrder = { "Weapon", "Helmet", "Chestplate", "Leggings", "Boots", "Charm", "Accessory" }
        local totalGearChoices = 0
        for _, slot in ipairs(slotOrder) do
            if type(loadoutBySlot[slot]) == "table" then table.sort(loadoutBySlot[slot]) end
            totalGearChoices = totalGearChoices + #(loadoutBySlot[slot] or {})
        end
        local loadoutTargets = {}
        local okDecodeGoals, decodedGoals = pcall(HttpService.JSONDecode, HttpService, tostring(CONFIG.LoadoutSlots or "{}"))
        if okDecodeGoals and type(decodedGoals) == "table" then
            for slot, wanted in pairs(decodedGoals) do if type(wanted) == "string" and wanted ~= "" then loadoutTargets[tostring(slot)] = wanted end end
        end
        Loadout:Section({ Title = "Loadout criteria by slot", Opened = true })
        Loadout:Paragraph({
            Title = "Pick a target item for each slot",
            Desc = "Each category lists real game gear from ItemCatalog. A chosen target is the only thing the AI will craft for that slot and it gets equipped first once owned. Leave a category blank for automatic best class-legal upgrades. Targets must be usable by your class/subclass and available from a recipe/owned inventory to be obtained.",
        })
        local slotDescriptions = {
            Weapon = "Main-hand weapons (Pactbound cannot equip normal weapons).",
            Helmet = "Head armor.",
            Chestplate = "Chest armor.",
            Leggings = "Leg armor.",
            Boots = "Footwear.",
            Charm = "Charm-slot gear (buffs / special spells).",
            Accessory = "Accessories and trinkets.",
        }
        for _, slot in ipairs(slotOrder) do
            local slotName = slot
            local values = loadoutBySlot[slotName] or {}
            local selected = loadoutTargets[slotName]
            if selected and not loadoutSeen[slotName .. "|" .. selected] then selected = nil end
            Loadout:Dropdown({
                Title = slotName,
                Desc = (slotDescriptions[slotName] or "") .. " " .. #values .. " choices. Blank = automatic best.",
                Values = values,
                Value = selected or "",
                AllowNone = true,
                SearchBarEnabled = true,
                Callback = function(v)
                    if os.clock() < (State.uiIgnoreUntil or 0) then return end
                    if type(v) == "table" then v = v.Title or v.Value or v[1] or "" end
                    local name = tostring(v or ""):gsub("^%s+", ""):gsub("%s+$", "")
                    if name ~= "" and name ~= "--" then loadoutTargets[slotName] = name else loadoutTargets[slotName] = nil end
                    local okEnc, encoded = pcall(HttpService.JSONEncode, HttpService, loadoutTargets)
                    if okEnc then setOption("LoadoutSlots", encoded) end
                end,
            })
        end
        Loadout:Button({ Title = "Clear loadout criteria", Justify = "Center", Icon = "solar:trash-bin-trash-bold", Callback = function()
            for k in pairs(loadoutTargets) do loadoutTargets[k] = nil end
            setOption("LoadoutSlots", "{}")
        end })
        Loadout:Paragraph({
            Title = "Saved automatically",
            Desc = "Each slot selection writes AutoEverything_options.json immediately and autoloads next execution/teleport.",
        })

        -- Boss picker: actual boss names from the live EnemyCatalog, searchable
        -- multi-select. Blank = normal risk-aware path choices.
        local bossValues, bossSeen = {}, {}
        local okEnemyCatalog, EnemyCatalogUI = pcall(function()
            return require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("EnemyCatalog", 20))
        end)
        if okEnemyCatalog and type(EnemyCatalogUI) == "table" then
            local roots, walked = {}, {}
            for _, v in pairs(EnemyCatalogUI) do if type(v) == "table" then roots[#roots + 1] = v end end
            if typeof(getupvalues) == "function" then
                local okUps, ups = pcall(getupvalues, EnemyCatalogUI.Get)
                if okUps and type(ups) == "table" then
                    for _, v in pairs(ups) do if type(v) == "table" then roots[#roots + 1] = v end end
                end
            end
            local function addBoss(entry, depth)
                if type(entry) ~= "table" or walked[entry] or depth > 3 then return end
                walked[entry] = true
                if type(entry.name) == "string" and (entry.boss == true or entry.tier == "boss") then
                    local name = entry.name:gsub("^%s+", ""):gsub("%s+$", "")
                    if name ~= "" and not bossSeen[name] then bossSeen[name] = true; bossValues[#bossValues + 1] = name end
                    return
                end
                for _, v in pairs(entry) do if type(v) == "table" then addBoss(v, depth + 1) end end
            end
            for _, root in ipairs(roots) do addBoss(root, 0) end
        end
        table.sort(bossValues)
        log("WindUI lists: %d gear choices, %d boss choices", totalGearChoices, #bossValues)
        local bossSelected = {}
        for part in string.gmatch(tostring(CONFIG.PreferredBosses or ""), "[^;\\n]+") do
            local name = part:gsub("^%s+", ""):gsub("%s+$", "")
            if bossSeen[name] then bossSelected[#bossSelected + 1] = name end
        end
        Bosses:Section({ Title = "Bosses to do", Opened = true })
        Bosses:Paragraph({
            Title = "Pick any bosses you want the AI to pursue",
            Desc = "Searchable multi-select of real bosses from EnemyCatalog. Selected bosses get a large priority boost in votes and path/event choices. Aliases map known cards: White Star -> Verron, Frozen Sea -> Legendary Broccoli, Rift of Roses -> Kugo Black, Shrine Before Dawn -> Demon Swordsman. Leave blank = normal risk-aware choices. HP below 70% still rests at campfire.",
        })
        Bosses:Dropdown({
            Title = "Bosses to do (pick from the list)",
            Desc = "Searchable multi-select of real bosses from EnemyCatalog. Selected bosses get a big priority boost in votes and path/event choices (e.g. The White Star -> Verron, The Frozen Sea -> Legendary Broccoli). Blank = normal risk-aware choices. HP below 70% still rests at campfire.",
            Values = bossValues,
            Value = bossSelected,
            Multi = true,
            AllowNone = true,
            SearchBarEnabled = true,
            Callback = function(v)
                if os.clock() < (State.uiIgnoreUntil or 0) then return end
                local picked = {}
                if type(v) == "table" then
                    for _, entry in ipairs(v) do
                        if type(entry) == "table" then entry = entry.Title or entry.Value or entry[1] end
                        if type(entry) == "string" and entry ~= "" then picked[#picked + 1] = entry end
                    end
                elseif type(v) == "string" and v ~= "" then
                    picked[1] = v
                end
                setOption("PreferredBosses", table.concat(picked, "; "))
            end,
        })
        bindOptional("AutoSpins", "Race spin master switch", "Master switch for normal / lucky race spins.")
        bindOptional("UseNormalSpins", "Spend normal spins", "Use owned Normal Spins on the race wheel.")
        bindOptional("UseLuckySpins", "Spend lucky spins", "Use owned Lucky Spins on the better race wheel.")
        bindOptional("WebhookOnChange", "Webhook on change", "Push a Books / winter status update when the numbers change.")
        bindOptional("AutoPickSubclass", "Auto-pick subclass", "Choose the preferred subclass when the camp / boss-rush chooser offers it.")
        Optional:Dropdown({
            Title = "Preferred subclass (class tree path)",
            Desc = "Random (default) rolls among the subclasses actually offered for your current class; it also picks a random class-tree path. Pick a named subclass to force it. Saved automatically; this profile is set to Pactbound.",
            Values = {
                "Random", "Cursebinder", "Pactbound",
                "Guardian", "Berserker", "Assassin", "ShadowMonarch", "Elementalist", "Spiritcaller", "Priest", "Paladin", "Sharpshooter", "Beastmaster",
                "DimensionCutter", "DemonSwordsman", "Hidan", "GokuBlack", "Castorice", "CursedStriker", "Projectionist", "TimelessMage", "SpiritArcher",
            },
            Value = CONFIG.PreferredSubclass or "Random",
            Callback = function(v)
                if os.clock() < (State.uiIgnoreUntil or 0) then return end
                if type(v) == "table" then v = v.Value or v.Title or v.Text or v[1] or "" end
                local text = tostring(v or ""):gsub("^%s+", ""):gsub("%s+$", "")
                if text ~= "" then
                    setOption("PreferredSubclass", text)
                    State.treeFailed = {}
                end
            end,
        })
        bindOptional("AutoInvestStats", "Auto-invest stat points", "Spend every available stat point automatically in the selected stat.")
        Optional:Dropdown({
            Title = "Put stat points into",
            Desc = "Default: Constitution (max HP and physical defence). Used whenever stat points are available during an adventure.",
            Values = { "Constitution", "Strength", "Dexterity", "Agility", "Intelligence", "Faith", "Luck", "Charm" },
            Value = CONFIG.PreferredStat or "Constitution",
            Callback = function(v)
                if os.clock() < (State.uiIgnoreUntil or 0) then return end
                if type(v) == "table" then v = v.Value or v.Title or v.Text or v[1] or "" end
                local text = tostring(v or ""):gsub("^%s+", ""):gsub("%s+$", "")
                if text ~= "" then setOption("PreferredStat", text) end
            end,
        })
        Optional:Button({ Title = "Save config now", Justify = "Center", Icon = "solar:file-text-bold", Callback = function()
            local ok = saveOptions()
            pcall(function() WindUI:Notify({ Title = "AutoEverything config", Content = ok and "Saved to AutoEverything_options.json (autoloads on execute)." or "Could not write config file.", Icon = "solar:info-circle-bold", Duration = 4 }) end)
        end })

        local Hooks = Window:Tab({ Title = "Webhook", Icon = "solar:file-text-bold", Border = true })
        Hooks:Section({ Title = "Books + winter status webhook", Opened = true })
        Hooks:Paragraph({
            Title = "What gets sent",
            Desc = "LOBBY: Books (Currency), Snowflakes, Snowflakes earned, Christmas pass tier / XP / premium, claimed pass rewards, winter shop items and spins — exactly two updates per lobby visit (on entry and after claims settle). ADVENTURE: a separate progress update is sent after every 3 completed battles with HP, gold, gear/items, stats, level and current region/stage.",
        })
        Hooks:Input({
            Title = "Webhook URL",
            Desc = "Paste a Discord webhook URL (or any endpoint that accepts JSON POST). Leave blank to disable.",
            Placeholder = "https://discord.com/api/webhooks/...",
            Value = CONFIG.WebhookUrl or "",
            Callback = function(v)
                if type(v) == "table" then v = v.Value or v.Text or v[1] or "" end
                setOption("WebhookUrl", tostring(v or ""))
                State.webhook.lastSent = 0
                State.webhook.lastSig = nil
            end,
        })
        Hooks:Toggle({ Title = "Webhook enabled", Desc = "Send status updates to the URL above.", Value = CONFIG.WebhookEnabled == true, Callback = function(v) setOption("WebhookEnabled", v == true); State.webhook.lastSent = 0 end })
        Hooks:Button({ Title = "Send status now", Justify = "Center", Icon = "solar:cursor-square-bold", Callback = function()
            task.spawn(function()
                if game.PlaceId == 101838676101389 then pcall(sendWebhook, "manual", true)
                else pcall(sendRunWebhook, "manual") end
            end)
        end })
        Hooks:Paragraph({
            Title = "Last webhook result",
            Desc = "getgenv().AutoEverything.state.webhook.lastResult",
        })

        local About = Window:Tab({ Title = "About", Icon = "solar:info-circle-bold", Border = true })
        About:Section({ Title = "AutoEverything", Opened = true })
        About:Paragraph({
            Title = "One script, both places",
            Desc = "Run this same file in the lobby and in the adventure. It detects the place. Lobby mode claims rewards, uses free spins, spends skill points and readies the party. Adventure mode plays every phase, dodges enemy telegraphs, and plays smart combat using the live battle math. Re-run after teleporting if your executor does not persist scripts across places.",
        })
        About:Button({ Title = "Stop automation", Color = Color3.fromHex("#ff4830"), Justify = "Center", Icon = "shredder", Callback = function()
            local env = getgenv and getgenv()
            if env and env.AutoEverything and env.AutoEverything.stop then env.AutoEverything.stop() end
        end })
        About:Paragraph({
            Title = "Config autosave / autoload",
            Desc = "Every WindUI toggle, slider and saved text option writes AutoEverything_options.json. Executing the script again loads that file automatically, stops the previous instance, removes its WindUI window and starts the fresh copy with your saved choices. Click Save config now in Optional any time.",
        })
        pcall(function()
            WindUI:Notify({ Title = "AutoEverything", Content = "Loaded. Stop from the About tab or getgenv().AutoEverything.stop()", Icon = "solar:bell-bold", Duration = 5 })
        end)
    end)
    if not okBuild then log("WindUI panel build failed: %s", tostring(err)) end
end

--==============================================================
-- Entry point
--==============================================================
local ENV = (typeof(getgenv) == "function" and getgenv()) or _G

-- The executor clears getgenv() on a real server teleport, so keep a retry
-- script in Potassium's teleport queue. It reloads this same file in the next
-- place (lobby -> adventure, or ReturnToLobby after defeat/victory), which
-- arms it again for the following teleport.
local RETRY_DISABLED_FILE = "AutoEverything_retry_disabled.flag"
local function clearRetryDisabledFlag()
    pcall(function()
        if type(isfile) == "function" and isfile(RETRY_DISABLED_FILE) and type(delfile) == "function" then delfile(RETRY_DISABLED_FILE) end
    end)
end
local function installAutoRetry()
    clearRetryDisabledFlag()
    if ENV.__AutoEverythingRetryArmed then return true end
    local q = queue_on_teleport or (rawget and rawget(ENV, "queue_on_teleport")) or ENV.queue_on_teleport
    if type(q) ~= "function" then log("auto-retry: queue_on_teleport is unavailable"); return false end
    local retryCode = [==[
local ok, err = pcall(function()
    if type(isfile) == "function" and isfile("AutoEverything_retry_disabled.flag") then return end
    local source = readfile("AutoEverything.luau")
    local fn, compileError = loadstring(source, "AutoEverything")
    if not fn then error(compileError or "AutoEverything.luau did not compile") end
    return fn()
end)
if not ok then
    pcall(writefile, "AutoEverything_loader_error.txt", tostring(err))
    warn("[AutoEverything] queued retry failed: " .. tostring(err))
end
]==]
    local ok, err = pcall(q, retryCode)
    if not ok then log("auto-retry: queue_on_teleport failed: %s", tostring(err)); return false end
    ENV.__AutoEverythingRetryArmed = true
    log("auto-retry: armed for next teleport")
    return true
end

local function antiAfkPoke()
    local ok = pcall(function()
        local vu = game:GetService("VirtualUser")
        vu:CaptureController()
        -- Right click at the corner is harmless to the game UI and resets the
        -- same idle counter that would otherwise trigger the 20-minute AFK kick.
        pcall(function() vu:ClickButton2(Vector2.new(0, 0)) end)
    end)
    return ok
end

local function installAntiAFK()
    if State.antiAfkArmed then return end
    State.antiAfkArmed = true
    local hookOK = pcall(function()
        local conn = LocalPlayer.Idled:Connect(function()
            if running then
                antiAfkPoke()
                log("anti-afk: idle timer reset")
            end
        end)
        State.conns[#State.conns + 1] = conn
    end)
    if not hookOK then log("anti-afk: Idled hook unavailable; heartbeat only") end
    spawnTracked(function()
        while running do
            task.wait(300)
            if running then antiAfkPoke() end
        end
    end)
    log("anti-afk: guard armed")
end

-- Executing the script again replaces the old instance: stop its loops,
-- disconnect its remotes, cancel pending timed prompts and destroy its WindUI
-- window before creating this instance. Only one copy stays alive.
local previous = ENV.AutoEverything
if type(previous) == "table" then
    pcall(function() if type(previous.stop) == "function" then previous.stop("replaced by new execution") end end)
    if type(previous.state) == "table" then
        pcall(function()
            for _, c in ipairs(previous.state.conns or {}) do pcall(function() c:Disconnect() end) end
            previous.state.conns = {}
        end)
        pcall(function()
            local cur = coroutine.running()
            for _, t in ipairs(previous.state.threads or {}) do if t ~= cur then pcall(task.cancel, t) end end
            previous.state.threads = {}
        end)
    end
    if previous.ui then pcall(function() previous.ui:Destroy() end) end
    ENV.AutoEverything = nil
end
-- Re-read once more: the previous instance saved its live WindUI choices
-- while shutting down, so a reload continues with exactly those options.
loadOptions()

local function stopEverything(reason)
    if stopped then return false end
    stopped = true
    running = false
    saveOptions()
    if tostring(reason or "") ~= "replaced by new execution" then
        pcall(writefile, RETRY_DISABLED_FILE, "AutoEverything stopped by user at " .. os.date("%Y-%m-%d %H:%M:%S"))
    end
    for _, c in ipairs(State.conns) do pcall(function() c:Disconnect() end) end
    State.conns = {}
    local cur = coroutine.running()
    for _, t in ipairs(State.threads) do
        if t ~= cur then pcall(task.cancel, t) end
    end
    State.threads = {}
    local ui = State.ui
    State.ui = nil
    if ui then pcall(function() ui:Destroy() end) end
    log("stopped (%s)", tostring(reason or "requested"))
    if ENV.AutoEverything and ENV.AutoEverything.id == instanceId then ENV.AutoEverything = nil end
    return true
end

ENV.AutoEverything = {
    id = instanceId,
    version = "1.0",
    config = CONFIG,
    state = State,
    save = saveOptions,
    saveOptions = saveOptions,
    sendWebhookNow = function(reason)
        if game.PlaceId == 101838676101389 then return sendWebhook(reason or "manual", true) end
        return sendRunWebhook(reason or "manual")
    end,
    stop = function(reason) return stopEverything(reason) end,
}

installAutoRetry()
installAntiAFK()

if game.PlaceId == 101838676101389 then
    spawnTracked(lobbyPlace)
else
    spawnTracked(mainPlace)
end
spawnTracked(startWindUI)
spawnTracked(function()
    while running do
        pcall(tickWebhook)
        task.wait(1)
    end
end)

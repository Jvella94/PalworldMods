-- AutoLabQueue: when your guild's Pal Labor Research Lab is idle, start the
-- highest-priority research that is available. Runs on the game client and uses
-- the same "Start research" request as the lab screen, so the server still checks
-- materials, prerequisites and lab rank.
-- It starts OFF on every client. Only a client whose player presses the toggle key
-- runs it, so one person drives the queue and other clients stay idle.

local Config = {
    -- Toggle key (any UE4SS Key name, e.g. "F7", "F8", "NUM_ZERO") and optional modifiers.
    ToggleKey = "F7",
    ToggleModifiers = { },   -- e.g. { "CONTROL" } or { "CONTROL", "SHIFT" }
    EnabledOnStart = false,
    Verbose = true,          -- detailed diagnostic logging; set false once everything works
    -- The server mod AutoLabQueueServer starts research now. Set true only if it is not installed.
    QueueResearch = false,
    CheckIntervalMs = 10000,
    -- A research the server rejects (usually missing materials) is skipped for this long.
    RetryCooldownSeconds = 300,

    -- 1) Exact research row IDs to do first, in order (see the log for IDs).
    PinnedResearchIds = {
        -- "Handcraft_CraftSpeed_1",
    },

    -- 2) Effect types, best first. Anything not listed comes after these, in table order.
    SubTypePriority = {
        "LabResearchSpeed",
        "TechnologyUnlock",
        "CraftSpeed_Handcraft", "CraftSpeed_Mining", "CraftSpeed_Deforest",
        "CraftSpeed_EmitFlame", "CraftSpeed_Watering", "CraftSpeed_Seeding",
        "CraftSpeed_GenerateElectricity", "CraftSpeed_ProductMedicine", "CraftSpeed_Cool",
        "PalEggHatchingSpeed", "FarmCropGrowupSpeed", "FarmCropHarvestNumRate",
        "ProductItemConsumeMaterialNumRate", "ProductExtraItemProbability_Sphere",
        "ProductExtraItemProbability_Ingot", "ProductExtraItemProbability_Bullet",
        "ProductExtraItemProbability_Food", "ProductExtraItemProbability_Ore",
        "ProductExtraItemProbability", "ExpeditionTimeCostRate", "ExpeditionRewardRate",
        "OilExtractionSpeedRate", "EnergyStorageRate", "ConsumeEnergyRate",
        "ItemCorruptionSpeedRate", "AttackRateBaseCampWorker", "DefenseRateBaseCampWorker",
    },

    -- 3) Tie-break between lab branches, best first. Remove a branch to never auto-queue it.
    CategoryPriority = {
        "Handcraft", "Mining", "Deforest", "EmitFlame", "Watering", "Seeding",
        "GenerateElectricity", "ProductMedicine", "Cool",
    },
    -- 4) Final tie-break: lower RequiredWorkAmount first.

    -- Auto-assign: send idle base Pals with the current research's work skill to the lab.
    -- The server mod AutoLabQueueServer assigns lab Pals now; set true only if it is not installed.
    AutoAssign = {
        Enabled = false,
        MaxLabWorkers = 1,        -- the research bench has a single work slot
        MinSuitabilityRank = 1,   -- minimum skill level in the research's branch (e.g. Kindling 2)
        AssignCooldownSeconds = 60, -- a Pal the server refuses is not retried for this long
    },
}

-- Enum orders from the game headers (EPalLabCategorySubType / EPalWorkSuitability).
local SubTypeNames = { [0]="None","CraftSpeed_EmitFlame","CraftSpeed_Watering","CraftSpeed_Seeding",
    "CraftSpeed_GenerateElectricity","CraftSpeed_Handcraft","CraftSpeed_Deforest","CraftSpeed_Mining",
    "CraftSpeed_ProductMedicine","CraftSpeed_Cool","AttackRateBaseCampWorker","DefenseRateBaseCampWorker",
    "ProductExtraItemProbability","ProductExtraItemProbability_Bullet","ProductExtraItemProbability_Sphere",
    "ProductExtraItemProbability_Ingot","ProductExtraItemProbability_Food","ProductExtraItemProbability_Ore",
    "ProductItemConsumeMaterialNumRate","LabResearchSpeed","PalEggHatchingSpeed","EnergyStorageRate",
    "ConsumeEnergyRate","ExpeditionRewardRate","ExpeditionTimeCostRate","FarmCropGrowupSpeed",
    "FarmCropHarvestNumRate","ItemCorruptionSpeedRate","OilExtractionSpeedRate","TechnologyUnlock" }
local WorkNames = { [0]="None","EmitFlame","Watering","Seeding","GenerateElectricity","Handcraft",
    "Collection","Deforest","Mining","OilExtraction","ProductMedicine","Cool","Transport","MonsterFarm","Anyone" }

local function Log(msg) print("[AutoLabQueue] " .. msg .. "\n") end
-- Debug lines: only when Verbose; a keyed line is only repeated when its text changes.
local debugLast = {}
local function Debug(msg, key)
    if not Config.Verbose then return end
    if key then
        if debugLast[key] == msg then return end
        debugLast[key] = msg
    end
    Log("[debug] " .. msg)
end
local function IndexMap(list) local m = {} for i, v in ipairs(list) do m[v] = i end return m end
local SubRank, CatRank, PinRank = IndexMap(Config.SubTypePriority), IndexMap(Config.CategoryPriority), IndexMap(Config.PinnedResearchIds)

local enabled = Config.EnabledOnStart
local cooldownUntil = {}   -- researchId -> os.time()
local pendingId, pendingAt = nil, 0
local loggedIds = false

local function Valid(o) return o ~= nil and o:IsValid() end
local function NameStr(n) if n == nil then return "None" end local ok, s = pcall(function() return n:ToString() end) return ok and s or tostring(n) end

local function FindResearchTable()
    for _, name in ipairs({ "DT_LabResearchDataTable_Common", "DT_LabResearchDataTable" }) do
        local dt = FindObject("DataTable", name)
        if Valid(dt) then return dt end
    end
end

local lastStatus = nil
local function Status(msg)
    if msg ~= lastStatus then Log(msg) lastStatus = msg end
end

-- The lab screen's model (PalUIGuildLabModel_ByMapObject) only exists once the
-- Research Lab screen has been opened. Catch it when it is created and keep
-- using it for as long as the game keeps it alive.
local cachedModel = nil
local function IsRealInstance(o)
    return Valid(o) and not o:GetFullName():find("Default__", 1, true)
end

local function RememberModel(m, how)
    if IsRealInstance(m) and m ~= cachedModel then
        cachedModel = m
        Log("Captured lab model (" .. how .. "): " .. m:GetFullName())
    end
end

local RunTickSoon = nil   -- set once Tick exists

pcall(NotifyOnNewObject, "/Script/Pal.PalUIGuildLabModel_ByMapObject", function(obj)
    RememberModel(obj, "lab screen opened")
    -- Start the next research straight away instead of waiting for the next check.
    if RunTickSoon then ExecuteWithDelay(500, function() RunTickSoon() end) end
end)

-- On-screen reminder shown when research has finished but the lab screen's
-- model is gone (the game only creates it while the lab screen is open).
local reminderWidget, reminderText = nil, nil
local function ShowReminder(text)
    if text == nil then
        if Valid(reminderWidget) then pcall(function() reminderWidget:RemoveFromParent() end) end
        reminderWidget, reminderText = nil, nil
        return
    end
    if Valid(reminderWidget) and Valid(reminderText) then reminderText:SetText(FText(text)) return end
    local ok = pcall(function()
        local pc = nil
        for _, c in ipairs(FindAllOf("PalPlayerController") or {}) do
            if Valid(c) and c:IsLocalController() then pc = c break end
        end
        if not pc then return end
        local wbl = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
        local w = wbl:Create(pc:GetWorld(), StaticFindObject("/Script/UMG.UserWidget"), pc)
        local tree = w.WidgetTree
        local root = StaticConstructObject(StaticFindObject("/Script/UMG.CanvasPanel"), tree, FName("AutoLabQueueCanvas"))
        local t = StaticConstructObject(StaticFindObject("/Script/UMG.TextBlock"), tree, FName("AutoLabQueueText"))
        tree.RootWidget = root
        t.Font.Size = 16
        t:SetColorAndOpacity({ SpecifiedColor = { R = 1.0, G = 0.85, B = 0.3, A = 1.0 }, ColorUseRule = 0 })
        t:SetShadowOffset({ X = 1.0, Y = 1.0 })
        t:SetShadowColorAndOpacity({ R = 0, G = 0, B = 0, A = 0.9 })
        t:SetText(FText(text))
        local slot = root:AddChildToCanvas(t)
        slot:SetAnchors({ Minimum = { X = 0.5, Y = 0.0 }, Maximum = { X = 0.5, Y = 0.0 } })
        slot:SetAlignment({ X = 0.5, Y = 0.0 })
        slot:SetAutoSize(true)
        slot:SetPosition({ X = 0.0, Y = 120.0 })
        root:SetVisibility(3)
        w:SetVisibility(3)
        w:AddToViewport(6)
        reminderWidget, reminderText = w, t
    end)
    if not ok then reminderWidget, reminderText = nil, nil end
end

local function FindLabModel()
    if IsRealInstance(cachedModel) then return cachedModel end
    if cachedModel ~= nil then Log("Lab model released by the game - open the Research Lab screen again") end
    cachedModel = nil
    for _, cls in ipairs({ "PalUIGuildLabModel_ByMapObject", "PalUIGuildLabModel" }) do
        for _, m in ipairs(FindAllOf(cls) or {}) do
            if IsRealInstance(m) then RememberModel(m, "search") return m end
        end
    end
    return nil
end
-- One-time diagnostic: log the classes of loaded lab-related objects so the
-- real lab UI/model class can be identified from UE4SS.log.
local dumpedLabClasses = false
local function DumpLabClasses()
    if dumpedLabClasses then return end
    dumpedLabClasses = true
    local seen, count = {}, 0
    ForEachUObject(function(obj)
        if count >= 60 or not Valid(obj) then return end
        local okc, clsObj = pcall(function() return obj:GetClass() end)
        if not okc or not Valid(clsObj) then return end
        local name = clsObj:GetFName():ToString()
        if not seen[name] and IsRealInstance(obj) and (name:find("Lab", 1, true) or name:find("Research", 1, true)) then
            seen[name] = true
            count = count + 1
            Log("Diag: lab-related class " .. name .. "  e.g. " .. obj:GetFullName())
        end
    end)
    Log("Diag: " .. count .. " live lab-related objects found")
end

local function FindGuildLab()
    local labs = FindAllOf("PalGuildLab")
    if not labs then return nil, 0 end
    local first = nil
    for _, l in ipairs(labs) do
        if Valid(l) and not l:GetFullName():find("Default__", 1, true) then first = first or l end
    end
    return first, #labs
end

local function CompletedSet(lab)
    local done = {}
    lab.ResearchRepInfoArray.Items:ForEach(function(_, elem)
        local e = elem:get()
        if e.RequiredWorkAmount > 0 and e.WorkAmount >= e.RequiredWorkAmount then done[NameStr(e.ResearchId)] = true end
    end)
    return done
end

local function PickNext(dt, done)
    local best, bestKey = nil, nil
    local now = os.time()
    dt:ForEachRow(function(rowName, row)
        local id = NameStr(rowName)
        if done[id] or (cooldownUntil[id] or 0) > now then return end
        local req = NameStr(row.RequiredResearchId)
        if req ~= "None" and req ~= "" and not done[req] then return end
        local cat = WorkNames[row.LabCategoryWorkSuitability] or "?"
        if not CatRank[cat] and not PinRank[id] then return end -- branch disabled
        local sub = SubTypeNames[row.LabCategorySubType] or "None"
        local key = { PinRank[id] or 1e6, SubRank[sub] or 1e5, CatRank[cat] or 1e5, row.RequiredWorkAmount }
        local better = bestKey == nil
        if not better then for i = 1, 4 do if key[i] ~= bestKey[i] then better = key[i] < bestKey[i] break end end end
        if better then best, bestKey = { id = id, cat = cat, sub = sub, work = row.RequiredWorkAmount }, key end
        if not loggedIds then Log(string.format("row %s  branch=%s  type=%s  work=%d  requires=%s", id, cat, sub, row.RequiredWorkAmount, req)) end
    end)
    loggedIds = true
    return best
end

-- ---------------------------------------------------------------------------
-- Auto-assign idle Pals to the lab's research job.
-- Uses the same server request as throwing a Pal at a work station.
-- ---------------------------------------------------------------------------
local rowSuitability = nil      -- researchId -> EPalWorkSuitability value
local assignCooldown = {}       -- individual guid string -> os.time()
local lastAssignStatus = nil
local function AStatus(msg)
    if msg ~= lastAssignStatus then Log(msg) lastAssignStatus = msg end
end

local function GuidStr(g)
    if g == nil then return "" end
    local ok, s = pcall(function() return string.format("%08X%08X%08X%08X", g.A, g.B, g.C, g.D) end)
    return ok and s or ""
end
local function GuidTable(g) return { A = g.A, B = g.B, C = g.C, D = g.D } end

local function ResearchSuitability(dt, researchId)
    if rowSuitability == nil then
        rowSuitability = {}
        dt:ForEachRow(function(rowName, row) rowSuitability[NameStr(rowName)] = row.LabCategoryWorkSuitability end)
    end
    return rowSuitability[researchId]
end

-- With several players connected, every player's network component can be
-- replicated to this client. A server request sent through someone else's
-- component is dropped silently, so only use the one owned by this player.
local loggedOwnerChains = false
local function FindOwnBaseCampComponent()
    local pc = nil
    for _, c in ipairs(FindAllOf("PalPlayerController") or {}) do
        if IsRealInstance(c) and c:IsLocalController() then pc = c break end
    end
    if not pc then return nil, "no local player controller" end
    local owners = { [pc:GetFullName()] = true }
    pcall(function() if Valid(pc.PlayerState) then owners[pc.PlayerState:GetFullName()] = true end end)
    pcall(function() if Valid(pc.Pawn) then owners[pc.Pawn:GetFullName()] = true end end)
    local seen, chains = 0, {}
    for _, comp in ipairs(FindAllOf("PalNetworkBaseCampComponent") or {}) do
        if IsRealInstance(comp) then
            seen = seen + 1
            -- Walk up the owner chain (component -> network transmitter -> controller ...).
            local chain = {}
            local ok, cur = pcall(function() return comp:GetOwner() end)
            if not ok then cur = nil end
            for _ = 1, 4 do
                if not Valid(cur) then break end
                local n = cur:GetFullName()
                chain[#chain + 1] = n
                if owners[n] then
                    Debug("Using base camp component " .. comp:GetFullName() .. " (owned via " .. n .. ")", "netcomp")
                    return comp, nil
                end
                local ok2, nxt = pcall(function() return cur:GetOwner() end)
                cur = ok2 and nxt or nil
            end
            chains[#chains + 1] = (#chain > 0) and table.concat(chain, " <- ") or "no owner"
        end
    end
    if not loggedOwnerChains then
        loggedOwnerChains = true
        Log("Diag: local controller " .. pc:GetFullName())
        for i, ch in ipairs(chains) do Log("Diag: base camp component " .. i .. " owners: " .. ch) end
    end
    return nil, seen .. " network base camp components found, none owned by this player"
end
local function FindLabWork()
    for _, w in ipairs(FindAllOf("PalWorkLabResearch") or {}) do
        if IsRealInstance(w) then return w end
    end
end

-- Check on the next tick whether the last assignment actually took effect.
lastAssign = nil
function VerifyLastAssign()
    if not lastAssign or os.time() - lastAssign.at < 5 then return end
    local result = "not found among loaded Pals"
    for _, comp in ipairs(FindAllOf("PalCharacterParameterComponent") or {}) do
        if IsRealInstance(comp) then
            local ind = comp.IndividualParameter
            if Valid(ind) and GuidStr(ind.IndividualId.InstanceId) == lastAssign.key then
                if comp:IsAssignedToAnyWork() then
                    local wn = "?"
                    pcall(function() wn = comp:GetWorkAssign():GetWork():GetClass():GetFName():ToString() end)
                    result = "assigned to " .. wn .. (comp:IsAssignedFixed() and " (fixed)" or "")
                else
                    result = "still idle - the server did not apply the assignment"
                end
                break
            end
        end
    end
    Log("Assign check: " .. lastAssign.name .. " is " .. result)
    lastAssign = nil
end

local function AutoAssignTick(dt, researchId)
    local cfg = Config.AutoAssign
    if not cfg.Enabled then Debug("Auto-assign disabled in config", "assign") return end
    local suit = ResearchSuitability(dt, researchId)
    if suit == nil then AStatus("Auto-assign: research " .. researchId .. " not found in the research table") return end
    VerifyLastAssign()
    local work = FindLabWork()
    if not Valid(work) then AStatus("Auto-assign: lab research job not loaded (stay near the base)") return end
    local net, why = FindOwnBaseCampComponent()
    if not net then AStatus("Auto-assign: cannot send requests - " .. why) return end

    local workName = work:GetFullName()
    local campStr = GuidStr(work.BaseCampIdBelongTo)
    local assigned, best, bestRank = 0, nil, -1
    local now = os.time()
    Debug("Auto-assign: research " .. researchId .. " needs " .. (WorkNames[suit] or "?") .. " (enum " .. tostring(suit) ..
        "), job " .. workName .. ", base camp " .. campStr .. ", sending via " .. net:GetFullName(), "assignctx")
    local st = { scanned = 0, otherCamp = 0, onLab = 0, busy = 0, unavailable = 0, noSkill = 0, lowRank = 0, cooldown = 0, eligible = 0 }
    local labWorkers = {}

    for _, comp in ipairs(FindAllOf("PalCharacterParameterComponent") or {}) do
        if IsRealInstance(comp) then
            st.scanned = st.scanned + 1
            local ind = comp.IndividualParameter
            if Valid(ind) and GuidStr(ind:GetBaseCampId()) ~= campStr then st.otherCamp = st.otherCamp + 1 end
            if Valid(ind) and GuidStr(ind:GetBaseCampId()) == campStr then
                local onLab = false
                if comp:IsAssignedToAnyWork() then
                    local wa = comp:GetWorkAssign()
                    if Valid(wa) then
                        local w = wa:GetWork()
                        onLab = Valid(w) and (w:GetFullName() == workName
                            or w:GetClass():GetFName():ToString() == "PalWorkLabResearch")
                    end
                    if onLab then
                        assigned = assigned + 1
                        st.onLab = st.onLab + 1
                        local nm = "?" pcall(function() nm = ind:GetCharacterID():ToString() end)
                        labWorkers[#labWorkers + 1] = nm
                    else
                        st.busy = st.busy + 1
                    end
                elseif ind:IsDead() or ind:IsSleeping() or ind:GetWorkerSick() ~= 0 then
                    st.unavailable = st.unavailable + 1
                else
                    local id = ind.IndividualId
                    local key = GuidStr(id.InstanceId)
                    local has = ind:HasWorkSuitability(suit)
                    local rank = has and ind:GetWorkSuitabilityRank(suit) or 0
                    if not has then st.noSkill = st.noSkill + 1
                    elseif rank < cfg.MinSuitabilityRank then st.lowRank = st.lowRank + 1
                    elseif (assignCooldown[key] or 0) > now then st.cooldown = st.cooldown + 1
                    else st.eligible = st.eligible + 1 end
                    if has and rank >= cfg.MinSuitabilityRank and rank > bestRank and (assignCooldown[key] or 0) <= now then
                        best, bestRank = { id = id, key = key, ind = ind }, rank
                    end
                end
            end
        end
    end

    Debug(string.format("Auto-assign scan: %d Pals seen, %d other bases, %d on lab [%s], %d busy elsewhere, %d asleep/sick/dead, %d idle without skill, %d below rank, %d on cooldown, %d eligible",
        st.scanned, st.otherCamp, st.onLab, table.concat(labWorkers, ", "), st.busy, st.unavailable, st.noSkill, st.lowRank, st.cooldown, st.eligible), "assignscan")
    if assigned >= cfg.MaxLabWorkers then AStatus("Auto-assign: lab has " .. assigned .. " Pals on research") return end
    if not best then AStatus("Auto-assign: no idle " .. (WorkNames[suit] or "?") .. " Pal available (" .. assigned .. " on lab)") return end

    local name = ""
    pcall(function() local out = {} best.ind:GetNickname(out) name = out.outName and out.outName:ToString() or "" end)
    if name == "" then pcall(function() name = best.ind:GetCharacterID():ToString() end) end
    lastAssignStatus = nil
    Log(string.format("Assigning %s (%s %d, suitability enum %s) to lab research (%d on lab, max %d)", name, WorkNames[suit] or "?", bestRank, tostring(suit), assigned, cfg.MaxLabWorkers))
    assignCooldown[best.key] = now + cfg.AssignCooldownSeconds
    Debug("Assign request: camp " .. campStr .. ", job " .. GuidStr(work:GetId()) .. ", Pal " .. GuidStr(best.id.PlayerUId) .. "/" .. best.key)
    local okReq, reqErr = pcall(function()
        net:RequestFixedAssignWorkInBaseCamp_ToServer(
            GuidTable(work.BaseCampIdBelongTo),
            GuidTable(work:GetId()),
            { PlayerUId = GuidTable(best.id.PlayerUId), InstanceId = GuidTable(best.id.InstanceId), DebugName = "" })
    end)
    if not okReq then Log("Assign request failed to send: " .. tostring(reqErr)) return end
    lastAssign = { name = name, key = best.key, at = now }
end

local function Tick()
    if not enabled then return end
    local lab, labCount = FindGuildLab()
    if not Valid(lab) then Status("Waiting: no guild lab found (PalGuildLab instances: " .. labCount .. ")") return end
    local current = NameStr(lab.CurrentResearchId)
    do
        local okD, d = pcall(CompletedSet, lab)
        local n = 0 if okD then for _ in pairs(d) do n = n + 1 end end
        Debug(string.format("Tick: guild lab %s (%d found), current=%s, %d completed, lab model %s",
            lab:GetFullName(), labCount, current, n, IsRealInstance(cachedModel) and "captured" or "not captured"), "tick")
    end
    if current ~= "None" and current ~= "" then
        local okDone, doneNow = pcall(CompletedSet, lab)
        if okDone and doneNow[current] then
            Status("Finished " .. current .. " - picking the next research")
            current = "None"
        end
    end

    if current ~= "None" and current ~= "" then
        if pendingId then Log("Started " .. current) end
        pendingId = nil
        Status("Lab busy with " .. current)
        ShowReminder(nil)
        local dt = FindResearchTable()
        if Valid(dt) then
            local ok, err = pcall(AutoAssignTick, dt, current)
            if not ok then Log("Auto-assign error: " .. tostring(err)) end
        end
        return
    end
    if pendingId then
        if os.time() - pendingAt < 15 then return end
        Log("Server did not start " .. pendingId .. " (missing materials or lab rank?) - retrying later")
        cooldownUntil[pendingId] = os.time() + Config.RetryCooldownSeconds
        pendingId = nil
    end

    if not Config.QueueResearch then Status("Lab idle - research queueing is handled by the server") ShowReminder(nil) return end
    local dt, model = FindResearchTable(), FindLabModel()
    if not Valid(dt) then Status("Waiting: research table DT_LabResearchDataTable not found") return end
    if not Valid(model) then
        Status("Waiting: lab screen closed - open the Research Lab screen to start the next research")
        ShowReminder("Research finished - open the Research Lab to queue the next one")
        return
    end
    ShowReminder(nil)

    local done = CompletedSet(lab)
    local doneCount = 0 for _ in pairs(done) do doneCount = doneCount + 1 end
    local nextR = PickNext(dt, done)
    if not nextR then Status("Idle: nothing available (" .. doneCount .. " completed; others locked, disabled or on cooldown)") return end
    lastStatus = nil
    Log(string.format("Requesting %s (%s / %s, work %d)", nextR.id, nextR.cat, nextR.sub, nextR.work))
    pendingId, pendingAt = nextR.id, os.time()
    local okReq, reqErr = pcall(function() model:RequestStartResearch(FName(nextR.id)) end)
    if not okReq then Log("Start-research request failed to send: " .. tostring(reqErr)) end
end

RunTickSoon = function()
    ExecuteInGameThread(function()
        local ok, err = pcall(Tick)
        if not ok then Log("Error: " .. tostring(err)) end
    end)
end

LoopAsync(Config.CheckIntervalMs, function()
    ExecuteInGameThread(function()
        local ok, err = pcall(Tick)
        if not ok then Log("Error: " .. tostring(err)) end
    end)
    return false
end)

local function Toggle()
    enabled = not enabled
    pendingId = nil
    dumpedLabClasses = false
    lastStatus = nil
    if not enabled then ShowReminder(nil) end
    Log("Auto queue " .. (enabled and "ON (this client)" or "OFF"))
end

local key = Key[Config.ToggleKey]
if key == nil then
    Log("Unknown ToggleKey '" .. tostring(Config.ToggleKey) .. "', falling back to F7")
    key = Key.F7
end
local mods = {}
for _, m in ipairs(Config.ToggleModifiers) do
    if ModifierKey[m] then table.insert(mods, ModifierKey[m]) else Log("Unknown modifier '" .. m .. "' ignored") end
end
if #mods > 0 then RegisterKeyBind(key, mods, Toggle) else RegisterKeyBind(key, Toggle) end

local label = table.concat(Config.ToggleModifiers, "+") .. (#Config.ToggleModifiers > 0 and "+" or "") .. Config.ToggleKey
Log(string.format("Config: QueueResearch=%s, AutoAssign=%s (max %d, min rank %d), interval %d ms, verbose %s",
    tostring(Config.QueueResearch), tostring(Config.AutoAssign.Enabled), Config.AutoAssign.MaxLabWorkers,
    Config.AutoAssign.MinSuitabilityRank, Config.CheckIntervalMs, tostring(Config.Verbose)))
Log("Loaded (" .. (enabled and "ON" or "OFF") .. "). Press " .. label .. " to toggle. Open the lab once per session.")

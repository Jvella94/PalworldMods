-- AutoLabQueueServer: server-side Pal Labor Research Lab auto-queue.
-- Starts the next research on the server as soon as a lab is idle, so nobody
-- has to open the lab screen.
--
-- How it works: the game sends "start research" as a packed byte message. The
-- first time any player starts a research by hand, this script records that
-- message (the player id and the byte layout) and saves it to template.txt.
-- From then on it rebuilds the same message with the next research's name and
-- hands it to the lab's own server function, so the game still checks
-- materials, prerequisites and lab rank.

local Config = {
    Enabled = true,
    CheckIntervalMs = 10000,
    RetryCooldownSeconds = 300,   -- a research the server refuses is skipped for this long
    LogBytes = true,              -- log captured and rebuilt messages (useful while testing)
    Verbose = true,               -- detailed diagnostic logging; set false once everything works
    -- Only request research whose materials are all in the base's storage containers.
    RequireMaterials = true,
    -- TEMPORARY: log every base-work request players send to the server (Monitoring Stand
    -- fixed assignment, work preferences, throwing a Pal). Turn off once captured.
    CaptureWorkRequests = false,

    PinnedResearchIds = {
        -- "Mining3",
    },
    SubTypePriority = {
        "LabResearchSpeed", "TechnologyUnlock",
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
    CategoryPriority = {
        "Handcraft", "Mining", "Deforest", "EmitFlame", "Watering", "Seeding",
        "GenerateElectricity", "ProductMedicine", "Cool",
    },

    -- In-game chat notices for players (research changes, base Pals loaded/unloaded).
    Chat = {
        Enabled = true,
        Category = "Guild",   -- EPalChatCategory name; use "Global" if guild messages do not show up
        SenderName = "AutoLab",
        -- Send as a player so guild chat reaches that player's guild. Off = no player id, so the
        -- game should show SenderName; if guild messages then stop appearing, set Category = "Global".
        UsePlayerId = true,
        Timestamps = true,    -- prefix messages with the server time, e.g. [18:19:42]
    },

    -- Auto-assign: put an idle base Pal with the current research's work skill on the bench.
    AutoAssign = {
        Enabled = true,
        MaxLabWorkers = 1,          -- the research bench has a single work slot
        MinSuitabilityRank = 1,     -- minimum skill level in the research's branch
        AssignCooldownSeconds = 60, -- a Pal the server refuses is not retried for this long
        -- Nearly every base Pal always has some job. Allow taking a Pal off an ordinary
        -- job when no idle Pal has the skill (Pals you fixed to a station are never moved).
        AllowReassignBusy = true,
        -- Only queue research that some Pal at the lab's base can do.
        RequireEligiblePal = true,
        -- If the running research has no capable Pal at the base and nobody is on the
        -- bench for this long, cancel it so a research that can be worked on is started.
        CancelIneligibleCurrent = true,
        IneligibleGraceSeconds = 15,
        -- If the chosen Pal has the research's work type switched off at the Monitoring Stand,
        -- switch it on while the Pal is on the bench and back off afterwards.
        TempEnableWorkType = true,
        -- Required skill level per research when the table has no level field, e.g. Watering1_4 = 5.
        RequiredLevelOverrides = { Watering1_4 = 5, Cool1_4 = 5 },
    },
}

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

local function Log(msg) print("[AutoLabQueueServer] " .. msg .. "\n") end
local lastStatus = nil
local function Status(msg) if msg ~= lastStatus then Log(msg) lastStatus = msg end end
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
local function Hex(bytes, max)
    local parts = {}
    for i = 1, math.min(#bytes, max or 256) do parts[#parts + 1] = string.format("%02X", bytes[i]) end
    return table.concat(parts, " ") .. ((#bytes > (max or 256)) and " ..." or "")
end
local function Ascii(bytes)
    local s = {}
    for i = 1, #bytes do local b = bytes[i] s[#s + 1] = (b >= 32 and b < 127) and string.char(b) or "." end
    return table.concat(s)
end
local function Valid(o) return o ~= nil and o:IsValid() end
local function Real(o) return Valid(o) and not o:GetFullName():find("Default__", 1, true) end
local function NameStr(n)
    if n == nil then return "None" end
    local ok, s = pcall(function() return n:ToString() end)
    return ok and s or tostring(n)
end
local function IndexMap(list) local m = {} for i, v in ipairs(list) do m[v] = i end return m end
local SubRank, CatRank, PinRank = IndexMap(Config.SubTypePriority), IndexMap(Config.CategoryPriority), IndexMap(Config.PinnedResearchIds)

local rowsById = nil   -- researchId -> { req, cat, sub, work }

-- ---------------------------------------------------------------------------
-- Message template
-- ---------------------------------------------------------------------------
local scriptDir = (debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*[/\\])") or "")
local templatePath = scriptDir .. "template.txt"
local template = nil

-- Confirmed message format (captured from a manual start):
--   int32 little-endian character count including the terminator,
--   the research id in UTF-16LE, then a 2-byte zero terminator.
-- e.g. "Handcraft2_3" -> 0D 00 00 00 48 00 61 00 ... 33 00 00 00
local function EncodeId(researchId)
    local n = #researchId + 1
    local out = { n % 256, math.floor(n / 256) % 256, math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256 }
    for k = 1, #researchId do out[#out + 1] = researchId:byte(k) out[#out + 1] = 0 end
    out[#out + 1] = 0 out[#out + 1] = 0
    return out
end

local function DecodeId(bytes)
    if #bytes < 6 then return nil end
    local n = bytes[1] + bytes[2] * 256 + bytes[3] * 65536 + bytes[4] * 16777216
    if n < 1 or 4 + n * 2 ~= #bytes then return nil end
    local chars = {}
    for i = 0, n - 2 do
        local lo, hi = bytes[5 + i * 2], bytes[6 + i * 2]
        if hi ~= 0 or lo == 0 then return nil end
        chars[#chars + 1] = string.char(lo)
    end
    return table.concat(chars)
end

-- Keeps the old call sites working: returns a layout only if bytes encode exactly this id.
local function Analyse(bytes, researchId)
    if DecodeId(bytes) == researchId then return { idAt = 5, idLen = #researchId } end
    return nil
end
local function SetTemplate(playerId, bytes, researchId, source)
    local layout = Analyse(bytes, researchId)
    if not layout then
        Log("Captured a start-research message for " .. researchId .. " but could not find the name in it; bytes: " .. table.concat(bytes, ","))
        return false
    end
    local re = EncodeId(researchId)
    local same = #re == #bytes
    if same then for i = 1, #re do if re[i] ~= bytes[i] then same = false break end end end
    Log("Self-test: rebuilding " .. researchId .. " " .. (same and "matches the captured bytes exactly" or "DOES NOT match the captured bytes"))
    template = { playerId = playerId, bytes = bytes, sampleId = researchId,
                 idAt = layout.idAt, idLen = layout.idLen, lenAt = layout.lenAt }
    Log(string.format("Template %s from player %d (%s): %d bytes", source, playerId, researchId, #bytes))
    if Config.LogBytes then
        Log("Template bytes (hex): " .. Hex(bytes))
        Log("Template bytes (text): " .. Ascii(bytes))
    end
    return true
end

local function SaveTemplate()
    local f = io.open(templatePath, "w")
    if not f then Log("Could not write " .. templatePath .. " - the template will be lost on restart") return end
    f:write(tostring(template.playerId), "\n", table.concat(template.bytes, ","), "\n", template.sampleId, "\n",
        template.funcName or "", "\n")
    f:close()
    Log("Template saved to " .. templatePath)
end

local function LoadTemplate()
    Debug("Template file: " .. templatePath)
    local f = io.open(templatePath, "r")
    if not f then Log("No saved template yet - start one research by hand after the server is up") return end
    local pid, csv, sample, func = f:read("l"), f:read("l"), f:read("l"), f:read("l")
    f:close()
    local bytes = {}
    for b in (csv or ""):gmatch("%d+") do bytes[#bytes + 1] = tonumber(b) end
    if tonumber(pid) and #bytes > 0 and sample then
        SetTemplate(tonumber(pid), bytes, sample, "loaded from file")
        if template and func and func ~= "" then template.funcName = func Log("Saved network route: " .. func) end
    else Log("Saved template is unreadable (player=" .. tostring(pid) .. ", " .. #bytes .. " bytes, sample=" .. tostring(sample) .. ") - it will be recaptured") end
end

local function BuildBytes(researchId)
    return EncodeId(researchId)
end

-- ---------------------------------------------------------------------------
-- Capture a manual start (the lab's server function is called by name when a
-- client's request arrives, so a hook on it sees the real message).
-- ---------------------------------------------------------------------------
local function ReadBytes(archiveParam)
    local bytes = {}
    local archive = archiveParam:get()
    archive.Bytes:ForEach(function(_, elem) bytes[#bytes + 1] = elem:get() end)
    return bytes
end

local hooked, hookTried = false, false
-- Bytes to write into the next RequestStartResearch_ServerInternal call. Passing a
-- Lua table as the archive arrives empty, so the hook fills the real array in place.
local injectBytes = nil
-- ---------------------------------------------------------------------------
-- TEMPORARY request capture: hook every client->server request on the base / Pal
-- network components and log its parameters, to learn what the Monitoring Stand sends.
-- ---------------------------------------------------------------------------
local selfRequest = false   -- true while this script sends its own assign request
local captureInstalled = false

local function DescribeValue(v, prop, depth)
    depth = depth or 0
    local tv = type(v)
    if tv == "number" or tv == "boolean" or tv == "string" or v == nil then return tostring(v) end
    local cls = ""
    pcall(function() cls = prop:GetClass():GetFName():ToString() end)
    local s = nil
    if cls == "StructProperty" and depth < 3 then
        local parts = {}
        pcall(function()
            prop:GetStruct():ForEachProperty(function(sp)
                local n = sp:GetFName():ToString()
                local ok, sv = pcall(function() return v[n] end)
                parts[#parts + 1] = n .. "=" .. (ok and DescribeValue(sv, sp, depth + 1) or "?")
            end)
        end)
        if #parts > 0 then
            -- Collapse guids to hex.
            local g = nil
            pcall(function() if v.A ~= nil and v.D ~= nil and #parts == 4 then g = GuidStr(v) end end)
            s = g or ("{" .. table.concat(parts, ", ") .. "}")
        end
    elseif cls == "ArrayProperty" then
        local items = {}
        pcall(function()
            v:ForEach(function(i, e)
                if i <= 64 then
                    local x = e:get()
                    items[#items + 1] = type(x) == "number" and string.format("%02X", x) or DescribeValue(x, nil, depth + 1)
                end
            end)
        end)
        s = "[" .. table.concat(items, " ") .. "]"
    end
    if not s then
        for _, f in ipairs({ function() return v:ToString() end, function() return v:GetFullName() end,
                             function() return NameStr(v) end }) do
            local ok, x = pcall(f)
            if ok and x and x ~= "" then s = tostring(x) break end
        end
    end
    return s or ("<" .. cls .. ">")
end

local function InstallWorkCapture()
    if captureInstalled or not Config.CaptureWorkRequests then return end
    captureInstalled = true
    local classes = { "PalNetworkBaseCampComponent", "PalNetworkIndividualComponent", "PalNetworkPlayerComponent",
        "PalNetworkWorkProgressComponent", "PalNetworkCharacterContainerComponent", "PalNetworkItemComponent" }
    local skip = { RequestStartResearch_ServerInternal = true, RequestCancelResearch_ServerInternal = true }
    local total = 0
    for _, cn in ipairs(classes) do
        local cls = StaticFindObject("/Script/Pal." .. cn)
        if not (cls and cls:IsValid()) then
            Log("Capture: class " .. cn .. " not found")
        else
            local names = {}
            pcall(function()
                cls:ForEachFunction(function(fn)
                    local n = fn:GetFName():ToString()
                    if (n:find("Server") or n:find("Request")) and not skip[n] then names[#names + 1] = { n = n, fn = fn } end
                end)
            end)
            local ok, bad = 0, {}
            for _, e in ipairs(names) do
                local params = {}
                pcall(function() e.fn:ForEachProperty(function(p) params[#params + 1] = p end) end)
                local path = "/Script/Pal." .. cn .. ":" .. e.n
                local okH = pcall(function()
                    RegisterHook(path, function(ctx, ...)
                        local args, out = { ... }, {}
                        for i, a in ipairs(args) do
                            local p = params[i]
                            local pn = "arg" .. i
                            pcall(function() pn = p:GetFName():ToString() end)
                            local okv, v = pcall(function() return a:get() end)
                            out[#out + 1] = pn .. "=" .. (okv and DescribeValue(v, p) or "?")
                        end
                        local who = ""
                        pcall(function() who = " on " .. ctx:get():GetFullName():match("[^%.]+$") end)
                        Log(string.format("Capture%s: %s.%s%s %s", selfRequest and " [ours]" or "", cn, e.n, who, table.concat(out, ", ")))
                    end)
                end)
                if okH then ok = ok + 1 else bad[#bad + 1] = e.n end
            end
            total = total + ok
            local nl = {} for _, e in ipairs(names) do nl[#nl + 1] = e.n end
            Log("Capture: " .. cn .. " requests: " .. table.concat(nl, ", "))
            Log(string.format("Capture: %s - hooked %d of %d request functions%s", cn, ok, #names,
                #bad > 0 and (" (failed: " .. table.concat(bad, ", ") .. ")") or ""))
        end
    end
    Log("Capture: watching " .. total .. " request functions - use the Monitoring Stand now")
end

local function InstallCapture()
    InstallWorkCapture()
    if hooked or hookTried then return end
    hookTried = true
    local ok, err = pcall(RegisterHook, "/Script/Pal.PalMapObjectLabModel:RequestStartResearch_ServerInternal",
        function(self, requestPlayerId, archive)
            local okc, e = pcall(function()
                local pid = requestPlayerId:get()
                if injectBytes then
                    local want = injectBytes
                    injectBytes = nil
                    local arr = archive:get().Bytes
                    local before = 0 pcall(function() before = #arr end)
                    for i = 1, #want do arr[i] = want[i] end
                    local after = ReadBytes(archive)
                    local okSame = #after == #want
                    if okSame then for i = 1, #want do if after[i] ~= want[i] then okSame = false break end end end
                    Log(string.format("Inject: wrote %d bytes into the request (was %d, now %d, %s)",
                        #want, before, #after, okSame and "verified" or "MISMATCH"))
                    return
                end
                local bytes = ReadBytes(archive)
                local labName = "?"
                pcall(function() labName = self:get():GetFullName() end)
                Log(string.format("Hook: RequestStartResearch_ServerInternal called by player %s with %d bytes on %s",
                    tostring(pid), #bytes, labName))
                Debug("Hook bytes (hex): " .. Hex(bytes))
                Debug("Hook bytes (text): " .. Ascii(bytes))
                if rowsById == nil then Log("Hook: research table not loaded yet, cannot identify the research") end
                local decoded = DecodeId(bytes)
                Debug("Hook: decoded research id " .. tostring(decoded))
                local best = (decoded and rowsById and rowsById[decoded]) and decoded or nil
                if decoded and rowsById and not rowsById[decoded] then
                    Log("Hook: decoded " .. decoded .. " but it is not in the research table")
                end
                if best then
                    Log("Hook: message is for research " .. best)
                    local same = template and template.playerId == pid and template.sampleId == best
                        and #template.bytes == #bytes
                    if not same and SetTemplate(pid, bytes, best, "captured") then SaveTemplate()
                    elseif same then Debug("Hook: matches the saved template") end
                else
                    Log("Saw a start-research message from player " .. tostring(pid) .. " but no research id matched; bytes: " .. table.concat(bytes, ","))
                end
            end)
            if not okc then Log("Capture error: " .. tostring(e)) end
        end)
    local okCancel, errCancel = pcall(RegisterHook, "/Script/Pal.PalMapObjectLabModel:RequestCancelResearch_ServerInternal",
        function(self, requestPlayerId, archive)
            local okc, e = pcall(function()
                if injectBytes then
                    local want = injectBytes
                    injectBytes = nil
                    local arr = archive:get().Bytes
                    for i = 1, #want do arr[i] = want[i] end
                    local after = ReadBytes(archive)
                    Log(string.format("Inject (cancel): wrote %d bytes, request now has %d", #want, #after))
                    return
                end
                local bytes = ReadBytes(archive)
                Log(string.format("Hook: RequestCancelResearch_ServerInternal by player %s for %s",
                    tostring(requestPlayerId:get()), tostring(DecodeId(bytes))))
            end)
            if not okc then Log("Cancel hook error: " .. tostring(e)) end
        end)
    if okCancel then Log("Hook installed: PalMapObjectLabModel:RequestCancelResearch_ServerInternal")
    else Log("Could not hook RequestCancelResearch_ServerInternal: " .. tostring(errCancel)) end
    if ok then Log("Hook installed: PalMapObjectLabModel:RequestStartResearch_ServerInternal")
    else Log("Could not hook RequestStartResearch_ServerInternal: " .. tostring(err)) end

    -- Network route: every map-object request from a client arrives through this
    -- server RPC (function name + packed bytes), so a hook here always fires.
    local ok2, err2 = pcall(RegisterHook, "/Script/Pal.PalNetworkMapObjectComponent:RequestConcreteModel_Server_FPalNetArchive",
        function(self, instanceId, functionName, value)
            local okc, e = pcall(function()
                local fname = NameStr(functionName:get())
                local bytes = ReadBytes(value)
                local comp = self:get()
                local idStr = "?"
                pcall(function() local g = instanceId:get() idStr = string.format("%08X%08X%08X%08X", g.A, g.B, g.C, g.D) end)
                Debug(string.format("Net hook: %s on model %s, %d bytes, via %s", fname, idStr, #bytes, comp:GetFullName()))
                if not fname:find("Research", 1, true) then return end
                Log(string.format("Net hook: research request %s on model %s (%d bytes)", fname, idStr, #bytes))
                Debug("Net hook bytes (hex): " .. Hex(bytes))
                Debug("Net hook bytes (text): " .. Ascii(bytes))
                if not fname:find("Start", 1, true) then return end
                local decoded = DecodeId(bytes)
                local best = (decoded and rowsById and rowsById[decoded]) and decoded or nil
                if not best then Log("Net hook: could not decode a known research id (decoded " .. tostring(decoded) .. ")") return end
                Log("Net hook: message is for research " .. best)
                local pid = template and template.playerId or -1
                if SetTemplate(pid, bytes, best, "captured from network request") then
                    template.funcName = fname
                    SaveTemplate()
                end
            end)
            if not okc then Log("Net hook error: " .. tostring(e)) end
        end)
    if ok2 then Log("Hook installed: PalNetworkMapObjectComponent:RequestConcreteModel_Server_FPalNetArchive")
    else Log("Could not hook RequestConcreteModel_Server_FPalNetArchive: " .. tostring(err2)) end
    hooked = ok or ok2
    if hooked then Log("Watching for a manual research start to learn the message format") end
end

-- ---------------------------------------------------------------------------
-- Research data
-- ---------------------------------------------------------------------------
rankField = nil
-- ---------------------------------------------------------------------------
-- Display names and required levels from the game's other data tables
-- ---------------------------------------------------------------------------
local function FindRowIn(dt, name)
    local ok, row = pcall(function() return dt:FindRow(name) end)
    if ok and row then return row end
    return nil
end

local function AllDataTables()
    local list = {}
    for _, d in ipairs(FindAllOf("DataTable") or {}) do if Valid(d) then list[#list + 1] = d end end
    return list
end

local nameTable, nameTableSearched = nil, false
-- Friendly name of a research (falls back to its id).
function ResearchName(id)
    local r = rowsById and rowsById[id]
    if not r or r.textId == "" or r.textId == "None" then return id end
    if r.display then return r.display end
    if not nameTableSearched then
        nameTableSearched = true
        for _, d in ipairs(AllDataTables()) do
            local row = FindRowIn(d, r.textId)
            if row then
                local ok, s = pcall(function() return row.TextData:ToString() end)
                if ok and s and s ~= "" then nameTable = d Log("Research names read from " .. d:GetFullName()) break end
            end
        end
        if not nameTable then Log("Could not find the text table for research names (TextId " .. r.textId .. ") - using ids") end
    end
    if nameTable then
        local row = FindRowIn(nameTable, r.textId)
        local ok, s = pcall(function() return row.TextData:ToString() end)
        if ok and s and s ~= "" then r.display = s return s end
    end
    return id
end

local assignTable, assignField, assignSearched = nil, nil, false
-- Required work level from the research's AssignDefineId row, if such a table exists.
function AssignRank(r)
    if not r or r.assignId == "" or r.assignId == "None" then return nil end
    if r.assignRank ~= nil then return r.assignRank or nil end
    if not assignSearched then
        assignSearched = true
        for _, d in ipairs(AllDataTables()) do
            if d ~= nameTable and FindRowIn(d, r.assignId) then
                local fields = {}
                pcall(function()
                    d.RowStruct:ForEachProperty(function(prop)
                        local n = prop:GetFName():ToString()
                        fields[#fields + 1] = n .. ":" .. prop:GetClass():GetFName():ToString()
                        if not assignField and (n:find("Rank") or n:find("Level")) then assignField = n end
                    end)
                end)
                Log("AssignDefineId " .. r.assignId .. " found in " .. d:GetFullName() .. "; fields: " .. table.concat(fields, ", "))
                assignTable = d
                break
            end
        end
        Log(assignField and ("Research required level read from " .. assignField .. " in the assign table")
            or "No required-level field in the assign table - use RequiredLevelOverrides")
    end
    local v = false
    if assignTable and assignField then
        local row = FindRowIn(assignTable, r.assignId)
        local ok, x = pcall(function() return row[assignField] end)
        if ok and type(x) == "number" then v = x end
    end
    r.assignRank = v
    return v or nil
end

-- Skill level a research needs in its branch (from the table, else the config minimum).
function NeedRank(r)
    local o = r and r.id and Config.AutoAssign.RequiredLevelOverrides[r.id]
    return math.max(o or (r and r.rank) or AssignRank(r) or 0, Config.AutoAssign.MinSuitabilityRank)
end

local function LoadRows()
    if rowsById then return true end
    local dt = nil
    for _, name in ipairs({ "DT_LabResearchDataTable_Common", "DT_LabResearchDataTable" }) do
        local t = FindObject("DataTable", name)
        if Valid(t) then dt = t break end
    end
    if not dt then return false end
    Log("Research table found: " .. dt:GetFullName())
    rowsById = {}
    -- List the row struct's real fields from reflection; prefer ones that look like a level/rank.
    local rankFields, allFields = {}, {}
    pcall(function()
        local st = dt.RowStruct
        if not (st and st:IsValid()) then st = StaticFindObject("/Script/Pal.PalLabResearchMasterData") end
        if st and st:IsValid() then
            st:ForEachProperty(function(prop)
                local n = prop:GetFName():ToString()
                allFields[#allFields + 1] = n .. ":" .. prop:GetClass():GetFName():ToString()
                if n:find("Rank") or n:find("Level") or n:find("Lv") then rankFields[#rankFields + 1] = n end
            end)
        end
    end)
    Log("Research row fields: " .. (#allFields > 0 and table.concat(allFields, ", ") or "(could not list)"))
    local probeLog = {}
    dt:ForEachRow(function(rowName, row)
        if rankField == nil then
            rankField = false
            for _, fld in ipairs(rankFields) do
                local ok, v = pcall(function() return row[fld] end)
                probeLog[#probeLog + 1] = fld .. "=" .. (ok and tostring(v) or "error")
                if ok and type(v) == "number" then rankField = fld break end
            end
            Log("Required-level field probe on " .. NameStr(rowName) .. ": " .. table.concat(probeLog, ", "))
            Log(rankField and ("Research required level read from " .. rankField)
                or ("No required-level field found - using MinSuitabilityRank " .. Config.AutoAssign.MinSuitabilityRank .. " for every research"))
        end
        rowsById[NameStr(rowName)] = {
            req = NameStr(row.RequiredResearchId),
            cat = WorkNames[row.LabCategoryWorkSuitability] or "?",
            sub = SubTypeNames[row.LabCategorySubType] or "None",
            work = row.RequiredWorkAmount,
            suit = row.LabCategoryWorkSuitability,
            rank = rankField and row[rankField] or nil,
            id = NameStr(rowName),
            textId = NameStr(row.TextId),
            assignId = NameStr(row.AssignDefineId),
            mats = (function()
                local m = {}
                for i = 1, 4 do
                    local id, n = NameStr(row["Material" .. i .. "_Id"]), row["Material" .. i .. "_Count"]
                    if id ~= "None" and id ~= "" and (n or 0) > 0 then m[#m + 1] = { id = id, n = n } end
                end
                return m
            end)(),
        }
    end)
    local n = 0 for _ in pairs(rowsById) do n = n + 1 end
    Log("Loaded " .. n .. " research rows")
    return true
end

local function CompletedSet(guildLab)
    local done = {}
    guildLab.ResearchRepInfoArray.Items:ForEach(function(_, elem)
        local e = elem:get()
        if e.RequiredWorkAmount > 0 and e.WorkAmount >= e.RequiredWorkAmount then done[NameStr(e.ResearchId)] = true end
    end)
    return done
end

-- ---------------------------------------------------------------------------
-- Base storage: item counts in the storage containers of the lab's base
-- ---------------------------------------------------------------------------
local invLogged = false
local function ContainerOf(mod)
    for _, get in ipairs({
        function() return mod:GetContainer() end,
        function() return mod.TargetContainer end,
        function() return mod.Container end,
        function() return mod.ItemContainer end,
    }) do
        local ok, c = pcall(get)
        if ok and Valid(c) then return c end
    end
end

local function CampOfModule(mod)
    local o = nil
    pcall(function() o = mod:GetOuter() end)
    for _ = 1, 3 do
        if not Valid(o) then return nil end
        local ok, g = pcall(function() return o.BaseCampIdBelongTo end)
        if ok and g then
            local s = GuidStr(g)
            if s ~= "" then return s end
        end
        pcall(function() o = o:GetOuter() end)
    end
end

-- Returns item id -> count, or nil if no storage could be read (then materials are not checked).
function BaseInventory(campStr)
    local counts, mods, read, matched, slots = {}, 0, 0, 0, 0
    for _, mod in ipairs(FindAllOf("PalMapObjectItemContainerModule") or {}) do
        if Real(mod) then
            mods = mods + 1
            local camp = CampOfModule(mod)
            if campStr == nil or camp == nil or camp == campStr then
                local c = ContainerOf(mod)
                if c then
                    read = read + 1
                    if camp == campStr then matched = matched + 1 end
                    pcall(function()
                        c.ItemSlotArray:ForEach(function(_, e)
                            local slot = e:get()
                            if Valid(slot) then
                                local id = NameStr(slot.ItemId.StaticId)
                                local n = slot.StackCount or 0
                                if id ~= "None" and id ~= "" and n > 0 then
                                    counts[id] = (counts[id] or 0) + n
                                    slots = slots + 1
                                end
                            end
                        end)
                    end)
                end
            end
        end
    end
    local kinds = 0 for _ in pairs(counts) do kinds = kinds + 1 end
    local line = string.format("Base storage for %s: %d container modules, %d read (%d confirmed in this base), %d stacks, %d item kinds",
        tostring(campStr or "any"), mods, read, matched, slots, kinds)
    if not invLogged then Log(line) invLogged = true else Debug(line, "inv") end
    if read == 0 or slots == 0 then
        Debug("Could not read any base storage - not checking materials", "invfail")
        return nil
    end
    return counts
end

local function MissingMats(r, inv)
    if not inv then return nil end
    local miss = {}
    for _, m in ipairs(r.mats or {}) do
        local have = inv[m.id] or 0
        if have < m.n then miss[#miss + 1] = string.format("%s %d/%d", m.id, have, m.n) end
    end
    return #miss > 0 and miss or nil
end

local lastMissingNote = nil
local cooldownUntil = {}
local function PickNext(done, pool, inv)    local best, bestKey = nil, nil
    local blocked, blockedKey = nil, nil
    local now = os.time()
    local stats = { total = 0, done = 0, cooldown = 0, locked = 0, disabled = 0, noPal = 0, noMats = 0, available = 0 }
    for id, r in pairs(rowsById) do
        stats.total = stats.total + 1
        if done[id] then stats.done = stats.done + 1
        elseif (cooldownUntil[id] or 0) > now then stats.cooldown = stats.cooldown + 1
        elseif not (r.req == "None" or r.req == "" or done[r.req]) then stats.locked = stats.locked + 1
        elseif not (CatRank[r.cat] or PinRank[id]) then stats.disabled = stats.disabled + 1
        elseif pool and Config.AutoAssign.RequireEligiblePal and Capable(pool, r.suit, NeedRank(r)) == 0 then stats.noPal = stats.noPal + 1
        elseif MissingMats(r, inv) then
            stats.noMats = stats.noMats + 1
            local key = { PinRank[id] or 1e6, SubRank[r.sub] or 1e5, CatRank[r.cat] or 1e5, r.work }
            local better = blockedKey == nil
            if not better then for i = 1, 4 do if key[i] ~= blockedKey[i] then better = key[i] < blockedKey[i] break end end end
            if better then blocked, blockedKey = id, key end
        else stats.available = stats.available + 1 end
        local ok = not done[id] and (cooldownUntil[id] or 0) <= now
            and (r.req == "None" or r.req == "" or done[r.req])
            and (CatRank[r.cat] or PinRank[id])
            and not (pool and Config.AutoAssign.RequireEligiblePal and Capable(pool, r.suit, NeedRank(r)) == 0)
            and not MissingMats(r, inv)
        if ok then
            local key = { PinRank[id] or 1e6, SubRank[r.sub] or 1e5, CatRank[r.cat] or 1e5, r.work }
            local better = bestKey == nil
            if not better then
                for i = 1, 4 do if key[i] ~= bestKey[i] then better = key[i] < bestKey[i] break end end
            end
            if better then best, bestKey = id, key end
        end
    end
    Debug(string.format("Candidates: %d total, %d done, %d available, %d locked by prerequisite, %d branch disabled, %d no capable Pal, %d missing materials, %d on cooldown -> %s",
        stats.total, stats.done, stats.available, stats.locked, stats.disabled, stats.noPal, stats.noMats, stats.cooldown, tostring(best)), "pick")
    -- Tell players once what is missing when nothing affordable is left.
    if best then lastMissingNote = nil
    elseif blocked then
        local miss = MissingMats(rowsById[blocked], inv)
        local note = "Research waiting for materials - next up " .. ResearchName(blocked) .. " needs " .. table.concat(miss, ", ")
        if note ~= lastMissingNote then Log(note) Chat(note) lastMissingNote = note end
    end
    return best
end

-- ---------------------------------------------------------------------------
-- Auto-assign idle Pals to lab research jobs (server side).
-- Uses the same request as throwing a Pal at a station; on the server the call
-- runs directly, so no client is involved.
-- ---------------------------------------------------------------------------
function GuidStr(g)
    if g == nil then return "" end
    local ok, s = pcall(function() return string.format("%08X%08X%08X%08X", g.A, g.B, g.C, g.D) end)
    return ok and s or ""
end
local function GuidTable(g) return { A = g.A, B = g.B, C = g.C, D = g.D } end

local assignCooldown = {}   -- Pal instance guid -> os.time()
local lastAssigns = {}      -- job name -> { name, key, at, via }
local badSenders = {}       -- component full name -> true when its requests were not applied
local labCamp = {}          -- lab model full name -> base camp guid string (learned from its research job)

-- For each work skill, how many Pals at the base could take the lab job right now
-- (idle, or on an ordinary job when reassignment is allowed). campStr nil = any base.
-- Pals in the pool with at least the given level in that work branch.
function Capable(pool, s, need)
    local n = 0
    for _, r in ipairs((pool and pool[s]) or {}) do if r >= need then n = n + 1 end end
    return n
end

-- Only Pals caught by a player count: visiting NPCs can carry the base id without being yours.
-- A Pal working at a base has an empty OwnerPlayerUId (it belongs to the guild); the player who
-- caught it is kept in OldOwnerPlayerUIds, so both have to be checked.
local notOwnedLogged = {}
local ZERO_GUID = "00000000000000000000000000000000"
function IsOwnedPal(ind)
    local owner = ""
    pcall(function() owner = GuidStr(ind.SaveParameter.OwnerPlayerUId) end)
    if owner ~= ZERO_GUID then return true end   -- has an owner, or it could not be read
    local previous = 0
    local readOk = pcall(function()
        ind.SaveParameter.OldOwnerPlayerUIds:ForEach(function(_, elem)
            if GuidStr(elem:get()) ~= ZERO_GUID then previous = previous + 1 end
        end)
    end)
    -- If the past owners cannot be read, do not exclude the Pal.
    if not readOk or previous > 0 then return true end
    local key = ""
    pcall(function() key = GuidStr(ind.IndividualId.InstanceId) end)
    if not notOwnedLogged[key] then
        notOwnedLogged[key] = true
        Log("Ignoring " .. PalName(ind) .. ": at the base but never owned by a player")
    end
    return false
end
-- includeAsleep: count sleeping Pals too (they can do the research once they wake up).
function SkillPool(campStr, includeAsleep)
    local cfg = Config.AutoAssign
    local pool, total = {}, 0
    for _, comp in ipairs(FindAllOf("PalCharacterParameterComponent") or {}) do
        if Real(comp) then
            local ind = comp.IndividualParameter
            if Valid(ind) then
                local camp = GuidStr(ind:GetBaseCampId())
                local inBase = camp ~= "00000000000000000000000000000000" and (campStr == nil or camp == campStr) and IsOwnedPal(ind)
                local usable = inBase and not (ind:IsDead() or (ind:IsSleeping() and not includeAsleep) or ind:GetWorkerSick() ~= 0)
                    and (not comp:IsAssignedToAnyWork() or (cfg.AllowReassignBusy and not comp:IsAssignedFixed()))
                if usable then
                    total = total + 1
                    for s = 1, 11 do
                        if ind:HasWorkSuitability(s) and ind:GetWorkSuitabilityRank(s) >= 1 then
                            pool[s] = pool[s] or {}
                            table.insert(pool[s], ind:GetWorkSuitabilityRank(s))
                        end
                    end
                end
            end
        end
    end
    local parts = {}
    for s = 1, 11 do if pool[s] then table.sort(pool[s]) parts[#parts + 1] = (WorkNames[s] or s) .. "=" .. #pool[s] .. " (Lv " .. table.concat(pool[s], "/") .. ")" end end
    Debug("Skill pool for base " .. tostring(campStr or "any") .. (includeAsleep and " (incl. asleep)" or "") .. ": " .. total .. " usable Pals; " .. table.concat(parts, ", "), "pool:" .. tostring(campStr) .. tostring(includeAsleep))
    return pool
end

function PalName(ind)
    local name = ""
    pcall(function() local out = {} ind:GetNickname(out) name = out.outName and out.outName:ToString() or "" end)
    if name == "" then pcall(function() name = ind:GetCharacterID():ToString() end) end
    return name ~= "" and name or "?"
end

local function JobResearchId(work, labModels)
    local id = nil
    pcall(function() id = NameStr(work.ResearchId) end)
    if id and id ~= "None" and id ~= "" then return id end
    -- Fall back to the lab building that owns this job.
    local owner = GuidStr(work.OwnerMapObjectConcreteModelId)
    for _, m in pairs(labModels) do
        if GuidStr(m.ModelInstanceId) == owner then return NameStr(m.CurrentResearchId) end
    end
    return nil
end

local goodSender = nil   -- full name of a sender whose assignment was confirmed
local function PickSender()
    if goodSender then
        for _, comp in ipairs(FindAllOf("PalNetworkBaseCampComponent") or {}) do
            if Real(comp) and comp:GetFullName() == goodSender then return comp end
        end
        goodSender = nil
    end
    for _, comp in ipairs(FindAllOf("PalNetworkBaseCampComponent") or {}) do
        if Real(comp) and not badSenders[comp:GetFullName()] then return comp end
    end
    -- Every sender failed once; start over rather than give up.
    badSenders = {}
    for _, comp in ipairs(FindAllOf("PalNetworkBaseCampComponent") or {}) do
        if Real(comp) then return comp end
    end
end

local function VerifyAssign(jobName, comps)
    local la = lastAssigns[jobName]
    if not la or os.time() - la.at < 5 then return end
    lastAssigns[jobName] = nil
    for _, comp in ipairs(comps) do
        local ind = comp.IndividualParameter
        if Valid(ind) and GuidStr(ind.IndividualId.InstanceId) == la.key then
            if comp:IsAssignedToAnyWork() then
                local wn = "?"
                pcall(function() wn = comp:GetWorkAssign():GetWork():GetClass():GetFName():ToString() end)
                Log("Assign check: " .. la.name .. " is assigned to " .. wn .. (comp:IsAssignedFixed() and " (fixed)" or ""))
                if wn == "PalWorkLabResearch" then
                    Chat(la.name .. " assigned to the research bench")
                    goodSender = la.via
                else
                    -- The request was accepted but not applied: this sender (often a stale or other
                    -- player's connection) does not work, so try the next one.
                    Log("Assign check: request via " .. la.via .. " did not keep " .. la.name .. " on the bench - trying another sender next time")
                    badSenders[la.via] = true
                    if goodSender == la.via then goodSender = nil end
                end
            else
                Log("Assign check: " .. la.name .. " is still idle - request via " .. la.via .. " was not applied")
                badSenders[la.via] = true
            end
            return
        end
    end
    Log("Assign check: " .. la.name .. " is no longer loaded")
end

-- ---------------------------------------------------------------------------
-- Work types switched off at the Monitoring Stand: read the setting, switch it on for
-- the bench Pal, and switch it back off when the Pal leaves the bench.
-- ---------------------------------------------------------------------------
local workOffReader = nil        -- function(ind, s) -> true (off) / false (on) / nil (unknown)
local workOffProbed = false
local tempEnabled = {}           -- Pal instance guid -> { s = suitability, name = string }
local tempEnabledPath = scriptDir .. "temp_enabled_worktypes.txt"

local function SaveTempEnabled()
    local f = io.open(tempEnabledPath, "w")
    if not f then Log("Could not write " .. tempEnabledPath) return end
    for k, v in pairs(tempEnabled) do f:write(k, " ", v.s, " ", (v.name or "?"):gsub("%s", "_"), "\n") end
    f:close()
end

local function LoadTempEnabled()
    local f = io.open(tempEnabledPath, "r")
    if not f then return end
    local n = 0
    for line in f:lines() do
        local k, s, name = line:match("^(%x+) (%d+) (%S+)")
        if k then tempEnabled[k] = { s = tonumber(s), name = name } n = n + 1 end
    end
    f:close()
    if n > 0 then Log("Work types to switch back off after a restart: " .. n) end
end

-- Find how the game exposes "work type switched off". Logs what it tried, once.
local function ProbeWorkOff(ind)
    if workOffProbed then return end
    workOffProbed = true
    local fns = {}
    pcall(function()
        ind:GetClass():ForEachFunction(function(fn)
            local n = fn:GetFName():ToString()
            if n:find("WorkSuitability") or n:find("Work") and (n:find("Off") or n:find("Disable") or n:find("Prohibit")) then
                fns[#fns + 1] = n
            end
        end)
    end)
    Log("Work-type functions on the Pal: " .. (#fns > 0 and table.concat(fns, ", ") or "(none listed)"))
    local fields = {}
    pcall(function()
        local sp = ind.SaveParameter
        StaticFindObject("/Script/Pal.PalIndividualCharacterSaveParameter"):ForEachProperty(function(p)
            local n = p:GetFName():ToString()
            if n:find("Work") then fields[#fields + 1] = n .. ":" .. p:GetClass():GetFName():ToString() end
        end)
    end)
    Log("Work fields in the Pal's save data: " .. (#fields > 0 and table.concat(fields, ", ") or "(none listed)"))
    -- Monitoring Stand switches live in SaveParameter.WorkSuitabilityOptionInfo. Log its layout
    -- and use an array field that looks like the "switched off" list.
    pcall(function()
        local optProp = nil
        StaticFindObject("/Script/Pal.PalIndividualCharacterSaveParameter"):ForEachProperty(function(p)
            if p:GetFName():ToString() == "WorkSuitabilityOptionInfo" then optProp = p end
        end)
        local st = optProp and optProp:GetStruct()
        if not st then Log("WorkSuitabilityOptionInfo: struct type not found") return end
        local parts, offField, onField = {}, nil, nil
        st:ForEachProperty(function(p)
            local n = p:GetFName():ToString()
            local c = p:GetClass():GetFName():ToString()
            parts[#parts + 1] = n .. ":" .. c
            if c == "ArrayProperty" then
                if n:find("Off") or n:find("Disable") or n:find("Prohibit") or n:find("Ban") then offField = offField or n end
                if n:find("On") and not n:find("Off") or n:find("Enable") or n:find("Allow") or n:find("Permit") then onField = onField or n end
            end
        end)
        local opt = ind.SaveParameter.WorkSuitabilityOptionInfo
        local function list(field)
            local out = {}
            opt[field]:ForEach(function(_, e) out[#out + 1] = e:get() end)
            return out
        end
        local sample = {}
        for _, n in ipairs({ offField, onField }) do
            if n then local ok, l = pcall(list, n) sample[#sample + 1] = n .. "=[" .. (ok and table.concat(l, ",") or "?") .. "]" end
        end
        Log("WorkSuitabilityOptionInfo fields: " .. table.concat(parts, ", ") .. "; sample " .. PalName(ind) .. ": " .. table.concat(sample, " "))
        local function contains(i, field, s)
            local found = false
            i.SaveParameter.WorkSuitabilityOptionInfo[field]:ForEach(function(_, e) if e:get() == s then found = true end end)
            return found
        end
        if offField then
            workOffReader = function(i, s) return contains(i, offField, s) end
            Log("Reading switched-off work types from WorkSuitabilityOptionInfo." .. offField)
        elseif onField then
            workOffReader = function(i, s) return not contains(i, onField, s) end
            Log("Reading switched-off work types from WorkSuitabilityOptionInfo." .. onField .. " (missing = off)")
        end
    end)
    if workOffReader then return end
    -- Candidate readers, most likely first. Each must return a boolean "off".
    local cands = {
        { "IsWorkSuitabilityOff", function(i, s) return i:IsWorkSuitabilityOff(s) end },
        { "IsOffWorkSuitability", function(i, s) return i:IsOffWorkSuitability(s) end },
        { "IsDisableWorkSuitability", function(i, s) return i:IsDisableWorkSuitability(s) end },
        { "IsWorkSuitabilityDisabled", function(i, s) return i:IsWorkSuitabilityDisabled(s) end },
        { "IsProhibitedWorkSuitability", function(i, s) return i:IsProhibitedWorkSuitability(s) end },
        { "not IsWorkSuitabilityOn", function(i, s) return not i:IsWorkSuitabilityOn(s) end },
        { "not IsOnWorkSuitability", function(i, s) return not i:IsOnWorkSuitability(s) end },
        { "not IsEnableWorkSuitability", function(i, s) return not i:IsEnableWorkSuitability(s) end },
    }
    for _, fn in ipairs(fns) do
        local looksOnOff = fn:find("Off") or fn:find("Disable") or fn:find("Prohibit") or fn:find("Enable") or fn:find("Permit") or fn:find("Allow")
        if looksOnOff and not fn:find("^Get") and not fn:find("^Set") and not fn:find("^Has") and not fn:find("Rank") then
            -- Any other boolean-looking query from the class list, tried as-is.
            cands[#cands + 1] = { fn .. " (listed)", function(i, s) local r = i[fn](i, s) if type(r) ~= "boolean" then error("not bool") end
                return (fn:find("Off") or fn:find("Disable") or fn:find("Prohibit")) and r or not r end }
        end
    end
    for _, c in ipairs(cands) do
        local ok, r = pcall(c[2], ind, 1)
        if ok and type(r) == "boolean" then
            workOffReader = c[2]
            Log("Reading switched-off work types via " .. c[1])
            return
        end
    end
    Log("Could not find how switched-off work types are stored - the script will switch the work type on " ..
        "for every bench Pal but cannot know whether to switch it back off")
end

function WorkTypeOff(ind, s)
    ProbeWorkOff(ind)
    if not workOffReader then return nil end
    local ok, r = pcall(workOffReader, ind, s)
    if ok and type(r) == "boolean" then return r end
    return nil
end

local function SendWorkType(sender, id, s, on)
    local ok, err = pcall(function()
        selfRequest = true
        sender:RequestChangeWorkSuitability_ToServer(
            { PlayerUId = GuidTable(id.PlayerUId), InstanceId = GuidTable(id.InstanceId), DebugName = "" }, s, on)
    end)
    selfRequest = false
    return ok, err
end

-- Before pinning: switch the research's work type on if the Pal has it off.
-- Returns true when it just switched it on - the caller then pins on the next check,
-- because a pin sent together with the switch is not kept.
function EnsureWorkTypeOn(sender, comp, ind, key, s, name)
    if not Config.AutoAssign.TempEnableWorkType then return false end
    local off = WorkTypeOff(ind, s)
    if off == false then return false end
    if off == nil then
        Debug("Cannot read whether " .. name .. " has " .. (WorkNames[s] or s) .. " switched off - not changing it", "wtunk:" .. key)
        return false
    end
    local ok, err = SendWorkType(sender, ind.IndividualId, s, true)
    if not ok then Log("Could not switch on " .. (WorkNames[s] or s) .. " for " .. name .. ": " .. tostring(err)) return false end
    if off == true then
        tempEnabled[key] = { s = s, name = name, at = os.time() }
        SaveTempEnabled()
        Log(string.format("%s had %s switched off - switched it on while on the bench (will switch it back off later)", name, WorkNames[s] or s))
        Chat(name .. " had " .. (WorkNames[s] or s) .. " switched off - enabled it while researching")
        return true
    else
        Log(string.format("Switched %s on for %s (could not tell whether it was off, so it will be left on)", WorkNames[s] or s, name))
    end
end

-- Each tick: switch work types back off for Pals that are no longer on a lab job.
function RestoreWorkTypes(comps)
    if next(tempEnabled) == nil then return end
    local changed = false
    for _, comp in ipairs(comps) do
        local ind = comp.IndividualParameter
        if Valid(ind) then
            local key = GuidStr(ind.IndividualId.InstanceId)
            local te = tempEnabled[key]
            if te and os.time() - (te.at or 0) < 45 then
                -- just switched on; give the pin time to land before restoring
            elseif te then
                local onLab = false
                pcall(function() onLab = comp:GetWorkAssign():GetWork():GetClass():GetFName():ToString() == "PalWorkLabResearch" end)
                if not onLab then
                    local sender = PickSender()
                    if sender then
                        local ok, err = SendWorkType(sender, ind.IndividualId, te.s, false)
                        if ok then
                            Log(string.format("%s left the bench - switched %s back off", PalName(ind), WorkNames[te.s] or te.s))
                            tempEnabled[key] = nil
                            changed = true
                        else
                            Log("Could not switch " .. (WorkNames[te.s] or te.s) .. " back off for " .. PalName(ind) .. ": " .. tostring(err))
                        end
                    end
                end
            end
        end
    end
    if changed then SaveTempEnabled() end
end

local function AutoAssignTick(labModels)
    local cfg = Config.AutoAssign
    if not cfg.Enabled then return end
    local works = {}
    for _, w in ipairs(FindAllOf("PalWorkLabResearch") or {}) do if Real(w) then works[#works + 1] = w end end
    if next(tempEnabled) ~= nil then
        local all = {}
        for _, c in ipairs(FindAllOf("PalCharacterParameterComponent") or {}) do if Real(c) then all[#all + 1] = c end end
        local okR, errR = pcall(RestoreWorkTypes, all)
        if not okR then Log("Restore work types error: " .. tostring(errR)) end
    end
    if #works == 0 then Debug("Auto-assign: no lab research jobs loaded", "assignjobs") return end
    local comps = {}
    for _, comp in ipairs(FindAllOf("PalCharacterParameterComponent") or {}) do if Real(comp) then comps[#comps + 1] = comp end end
    Debug(string.format("Auto-assign: %d lab job(s), %d Pal components", #works, #comps), "assignjobs")

    local doneNow = {}
    for _, g in ipairs(FindAllOf("PalGuildLab") or {}) do
        if Real(g) then for id in pairs(CompletedSet(g)) do doneNow[id] = true end end
    end
    for _, work in ipairs(works) do
        local jobName = work:GetFullName()
        local owner = GuidStr(work.OwnerMapObjectConcreteModelId)
        for k, m in pairs(labModels) do
            if GuidStr(m.ModelInstanceId) == owner then
                local camp = GuidStr(work.BaseCampIdBelongTo)
                if labCamp[k] ~= camp then labCamp[k] = camp Log("Lab " .. k .. " belongs to base " .. camp) end
            end
        end
        VerifyAssign(jobName, comps)
        local researchId = JobResearchId(work, labModels)
        local row = researchId and rowsById[researchId]
        -- Skip jobs left over from research that is finished or no longer on its lab.
        local stale = nil
        if row then
            local labCurrent = nil
            for _, m in pairs(labModels) do
                if GuidStr(m.ModelInstanceId) == owner then labCurrent = NameStr(m.CurrentResearchId) end
            end
            if labCurrent and labCurrent ~= researchId then stale = "the lab is now on " .. labCurrent
            elseif doneNow[researchId] then stale = "it is finished" end
        end
        if stale then
            Debug("Auto-assign: skipping job for " .. researchId .. " - " .. stale, "stale:" .. jobName .. researchId)
        elseif not row then
            Debug("Auto-assign: job " .. jobName .. " has no known research (" .. tostring(researchId) .. ")", "job:" .. jobName)
        else
            local suit = row.suit
            local need = NeedRank(row)
            local campStr = GuidStr(work.BaseCampIdBelongTo)
            local now = os.time()
            local st = { camp = 0, onLab = 0, busy = 0, unavailable = 0, noSkill = 0, lowRank = 0, cooldown = 0, eligible = 0 }
            local assigned, best, bestRank, labWorkers = 0, nil, -1, {}
            local bestBusy = nil
            for _, comp in ipairs(comps) do
                local ind = comp.IndividualParameter
                if Valid(ind) and GuidStr(ind:GetBaseCampId()) == campStr and IsOwnedPal(ind) then
                    st.camp = st.camp + 1
                    if comp:IsAssignedToAnyWork() then
                        local onLab = false
                        pcall(function()
                            local w = comp:GetWorkAssign():GetWork()
                            onLab = Valid(w) and (w:GetFullName() == jobName or w:GetClass():GetFName():ToString() == "PalWorkLabResearch")
                        end)
                        if onLab then
                            assigned = assigned + 1 st.onLab = st.onLab + 1
                            labWorkers[#labWorkers + 1] = PalName(ind)
                        else
                            st.busy = st.busy + 1
                            -- Candidate for reassignment: ordinary (not fixed) job and the right skill.
                            if cfg.AllowReassignBusy and not comp:IsAssignedFixed()
                                and not (ind:IsDead() or ind:IsSleeping() or ind:GetWorkerSick() ~= 0) then
                                local key = GuidStr(ind.IndividualId.InstanceId)
                                local has = ind:HasWorkSuitability(suit)
                                local rank = has and ind:GetWorkSuitabilityRank(suit) or 0
                                if has and rank >= need and (assignCooldown[key] or 0) <= now then
                                    st.reassignable = (st.reassignable or 0) + 1
                                    if not bestBusy or rank > bestBusy.rank then
                                        bestBusy = { comp = comp, ind = ind, key = key, rank = rank }
                                    end
                                end
                            end
                        end
                    elseif ind:IsDead() or ind:IsSleeping() or ind:GetWorkerSick() ~= 0 then
                        st.unavailable = st.unavailable + 1
                    else
                        local key = GuidStr(ind.IndividualId.InstanceId)
                        local has = ind:HasWorkSuitability(suit)
                        local rank = has and ind:GetWorkSuitabilityRank(suit) or 0
                        if not has then st.noSkill = st.noSkill + 1
                        elseif rank < need then st.lowRank = st.lowRank + 1
                        elseif (assignCooldown[key] or 0) > now then st.cooldown = st.cooldown + 1
                        else
                            st.eligible = st.eligible + 1
                            if rank > bestRank then best, bestRank = { comp = comp, ind = ind, key = key }, rank end
                        end
                    end
                end
            end
            local fromBusy = false
            if not best and bestBusy then best, bestRank, fromBusy = bestBusy, bestBusy.rank, true end
            Debug(string.format("Auto-assign %s (%s): base %s has %d Pals - %d on lab [%s], %d busy (%d could be moved), %d asleep/sick/dead, %d idle without skill, %d below rank, %d on cooldown, %d idle eligible",
                researchId, WorkNames[suit] or "?", campStr, st.camp, st.onLab, table.concat(labWorkers, ", "), st.busy,
                st.reassignable or 0, st.unavailable, st.noSkill, st.lowRank, st.cooldown, st.eligible), "scan:" .. jobName)

            if assigned >= cfg.MaxLabWorkers then
                -- bench is full
            elseif not best then
                -- nobody suitable; the scan line above says why
            else
                local sender = PickSender()
                if not sender then
                    Status("Auto-assign: no PalNetworkBaseCampComponent available to send the request")
                else
                    local name = PalName(best.ind)
                    local id = best.ind.IndividualId
                    local fromWhat = ""
                    if fromBusy then
                        pcall(function() fromWhat = " (moved off " .. best.comp:GetWorkAssign():GetWork():GetClass():GetFName():ToString() .. ")" end)
                    end
                    Log(string.format("Assigning %s (%s %d)%s to %s research via %s",
                        name, WorkNames[suit] or "?", bestRank, fromWhat, researchId, sender:GetFullName()))
                    assignCooldown[best.key] = now + cfg.AssignCooldownSeconds
                    local okE, justOn = pcall(EnsureWorkTypeOn, sender, best.comp, best.ind, best.key, suit, name)
                    if not okE then Log("Work type check failed: " .. tostring(justOn)) end
                    if okE and justOn then
                        Log("Pinning " .. name .. " on the next check, after the work type switch applies")
                        assignCooldown[best.key] = nil
                        goto nextwork
                    end
                    local ok, err = pcall(function()
                        selfRequest = true
                        local indId = { PlayerUId = GuidTable(id.PlayerUId), InstanceId = GuidTable(id.InstanceId), DebugName = "" }
                        -- Same request the Monitoring Stand sends (location 0 = the bench slot).
                        local okLoc, errLoc = pcall(function()
                            sender:RequestFixedAssignWorkInBaseCampAtLocation_ToServer(
                                GuidTable(work.BaseCampIdBelongTo), GuidTable(work:GetId()), indId, 0)
                        end)
                        if not okLoc then
                            Log("Stand-style assign failed (" .. tostring(errLoc) .. ") - using the plain fixed assign")
                            sender:RequestFixedAssignWorkInBaseCamp_ToServer(
                                GuidTable(work.BaseCampIdBelongTo), GuidTable(work:GetId()), indId)
                        end
                    end)
                    selfRequest = false
                    if not ok then
                        Log("Assign request failed: " .. tostring(err))
                    else
                        lastAssigns[jobName] = { name = name, key = best.key, at = now, via = sender:GetFullName() }
                    end
                end
            end
        end
        ::nextwork::
    end
end

-- ---------------------------------------------------------------------------
-- Main loop
-- ---------------------------------------------------------------------------
local pending = {}   -- lab model full name -> { id, at }
local cancelSentAt = {}
local ineligibleSince = {}   -- lab model full name -> { id, at }
local nightNote = {}         -- lab model full name -> research id already announced as waiting for morning

-- Pals of this base (or any base) that the server currently has loaded.
function PalsLoadedAt(campStr)
    local n = 0
    for _, comp in ipairs(FindAllOf("PalCharacterParameterComponent") or {}) do
        if Real(comp) then
            local ind = comp.IndividualParameter
            if Valid(ind) then
                local camp = GuidStr(ind:GetBaseCampId())
                if camp ~= "00000000000000000000000000000000" and (campStr == nil or camp == campStr) then n = n + 1 end
            end
        end
    end
    return n
end

-- In-game chat. The category is looked up by name in EPalChatCategory (logged once) so a
-- wrong guess shows up in the log instead of silently sending to the wrong channel.
local chatCategory, chatSenderOk = nil, {}
local function ResolveChatCategory()
    if chatCategory then return chatCategory end
    local want, found, names = Config.Chat.Category, nil, {}
    pcall(function()
        local e = StaticFindObject("/Script/Pal.EPalChatCategory")
        if e and e:IsValid() then
            e:ForEachName(function(name, value)
                local s = name:ToString():gsub("^.*::", "")
                names[#names + 1] = s .. "=" .. tostring(value)
                if s == want then found = value end
            end)
        end
    end)
    Log("Chat: EPalChatCategory = " .. (#names > 0 and table.concat(names, ", ") or "(enum not found)"))
    if found == nil then
        found = (want == "Global") and 1 or 2
        Log("Chat: category " .. want .. " not found by name - guessing value " .. found)
    end
    chatCategory = found
    return found
end

local function OnlinePlayerUId()
    for _, ps in ipairs(FindAllOf("PalPlayerState") or {}) do
        if Real(ps) then
            local ok, uid = pcall(function() return ps.PlayerUId end)
            if ok and uid then return { A = uid.A, B = uid.B, C = uid.C, D = uid.D } end
        end
    end
    return { A = 0, B = 0, C = 0, D = 0 }
end

function Chat(text)
    if not Config.Chat.Enabled then return end
    local msg = {
        Category = ResolveChatCategory(),
        Sender = Config.Chat.SenderName,
        SenderPlayerUId = Config.Chat.UsePlayerId and OnlinePlayerUId() or { A = 0, B = 0, C = 0, D = 0 },  -- guild messages are shown to the sender's guild
        Message = (Config.Chat.Timestamps and os.date("[%H:%M:%S] ") or "") .. text,
        ReceiverPlayerUId = { A = 0, B = 0, C = 0, D = 0 },
    }
    local tries = {
        { "PalGameStateInGame:BroadcastChatMessage", function()
            local gs = FindFirstOf("PalGameStateInGame")
            if not Real(gs) then error("no PalGameStateInGame") end
            gs:BroadcastChatMessage(msg)
        end },
        { "PalPlayerState:EnterChat_Receive", function()
            local ps = FindFirstOf("PalPlayerState")
            if not Real(ps) then error("no PalPlayerState") end
            ps:EnterChat_Receive(msg)
        end },
    }
    for _, t in ipairs(tries) do
        if chatSenderOk[t[1]] ~= false then
            local ok, err = pcall(t[2])
            if ok then
                if chatSenderOk[t[1]] == nil then Log("Chat: sending via " .. t[1]) end
                chatSenderOk[t[1]] = true
                Debug("Chat: " .. text, "chat:" .. text)
                return
            end
            Log("Chat: " .. t[1] .. " failed: " .. tostring(err))
            chatSenderOk[t[1]] = false
        end
    end
    Log("Chat: no way to send chat worked - message not shown: " .. text)
end

-- Warn once when a base's Pals unload (research pauses while nobody is near) and note when they return.
local palsLoadedState = {}   -- camp -> { loaded = bool, at = time }
function CheckPalsLoaded(campStr, current)
    local n = PalsLoadedAt(campStr)
    local sk = campStr or "any"
    local st = palsLoadedState[sk]
    local now = os.time()
    if n == 0 and st and st.loaded then
        Log(string.format("WARNING: base %s Pals unloaded on the server (nobody nearby?) - research %s is paused until a player returns",
            sk, tostring(current or "None")))
        Chat("Base Pals unloaded (nobody nearby) - research " .. ResearchName(tostring(current or "None")) .. " is paused")
        palsLoadedState[sk] = { loaded = false, at = now }
    elseif n > 0 and st and not st.loaded then
        Log(string.format("Base %s Pals loaded again (%d Pal(s)) after %d s unloaded - research resumes", sk, n, now - st.at))
        Chat(string.format("Base Pals loaded again (%d) - research resumes", n))
        palsLoadedState[sk] = { loaded = true, at = now }
    elseif n > 0 and not st then
        palsLoadedState[sk] = { loaded = true, at = now }
    end
    return n
end

-- The request player id is a per-connection number, so a saved one goes stale after a
-- restart or reconnect. Use the saved id if that player is online, else an online player.
local lastPlayerIdNote = nil
function RequestPlayerId()
    local ids = {}
    for _, cls in ipairs({ "PalPlayerState", "PlayerState" }) do
        for _, ps in ipairs(FindAllOf(cls) or {}) do
            if Real(ps) then
                local ok, id = pcall(function() return ps.PlayerId end)
                if ok and type(id) == "number" then ids[#ids + 1] = id end
            end
        end
        if #ids > 0 then break end
    end
    local chosen, note = template.playerId, nil
    local online = false
    for _, id in ipairs(ids) do if id == template.playerId then online = true end end
    if #ids == 0 then note = "no player states found - using saved id " .. template.playerId
    elseif online then note = "saved player id " .. template.playerId .. " is online"
    else chosen = ids[1] note = "saved player id " .. template.playerId .. " is not online; using " .. chosen .. " (online: " .. table.concat(ids, ", ") .. ")" end
    if note ~= lastPlayerIdNote then Log("Player id: " .. note) lastPlayerIdNote = note end
    return chosen
end

-- Number of Pals at the base currently on a lab research job.
local function LabWorkerCount(campStr)
    local n = 0
    for _, comp in ipairs(FindAllOf("PalCharacterParameterComponent") or {}) do
        if Real(comp) and comp:IsAssignedToAnyWork() then
            local ind = comp.IndividualParameter
            if Valid(ind) and (campStr == nil or GuidStr(ind:GetBaseCampId()) == campStr) then
                local onLab = false
                pcall(function() onLab = comp:GetWorkAssign():GetWork():GetClass():GetFName():ToString() == "PalWorkLabResearch" end)
                if onLab then n = n + 1 end
            end
        end
    end
    return n
end

-- Cancel the lab's current research using the same injected message as a manual cancel.
local function SendCancel(model, key, researchId, why)
    if (cancelSentAt[key] or 0) + 15 > os.time() then
        Debug("Waiting for the cancel of " .. researchId .. " to apply", "cancel:" .. key)
        return
    end
    cancelSentAt[key] = os.time()
    Log("Cancelling " .. researchId .. ": " .. why)
    injectBytes = BuildBytes(researchId)
    local okC, errC = pcall(function()
        model:RequestCancelResearch_ServerInternal(RequestPlayerId(), { Bytes = injectBytes })
    end)
    if injectBytes then Log("Inject (cancel): the hook did not run - bytes were not delivered") injectBytes = nil end
    if not okC then Log("Cancel call failed: " .. tostring(errC))
    else
        local now = NameStr(model.CurrentResearchId)
        Log("Cancel returned; lab current is now " .. now .. (now == researchId and " - the server did not apply the cancel" or ""))
        if now ~= researchId then
            -- The game announces finished research itself, so only report other clears.
            if not why:find("finished") then Chat("Research cleared: " .. ResearchName(researchId) .. " (" .. why .. ")") end
        end
    end
end

-- Connected players (player states); 0 means no base Pals can be loaded, so the lab checks are pointless.
local lastPlayersOnline = nil
local function OnlinePlayerCount()
    local n = 0
    for _, ps in ipairs(FindAllOf("PalPlayerState") or {}) do if Real(ps) then n = n + 1 end end
    return n
end

local function Tick()
    if not Config.Enabled then return end
    local players = OnlinePlayerCount()
    if players == 0 then
        if lastPlayersOnline ~= 0 then Log("No players on the server - pausing lab checks until someone joins") end
        lastPlayersOnline = 0
        return
    elseif lastPlayersOnline == 0 then
        Log(string.format("%d player(s) joined - resuming lab checks", players))
    end
    lastPlayersOnline = players
    if not LoadRows() then Status("Waiting: research table not loaded") return end
    InstallCapture()
    if not template then Status("Waiting: start one research by hand once so the message format can be learned") return end

    local labModels = {}
    for _, cls in ipairs({ "BP_MapObjectLabModel_C", "PalMapObjectLabModel" }) do
        for _, m in ipairs(FindAllOf(cls) or {}) do if Real(m) then labModels[m:GetFullName()] = m end end
    end
    local guildLabs = {}
    for _, g in ipairs(FindAllOf("PalGuildLab") or {}) do if Real(g) then guildLabs[#guildLabs + 1] = g end end
    local labCount = 0 for _ in pairs(labModels) do labCount = labCount + 1 end
    Debug(string.format("Tick: %d lab building(s), %d guild lab(s), template player %d", labCount, #guildLabs, template.playerId), "tick")
    if next(labModels) == nil or #guildLabs == 0 then Status("Waiting: no Research Lab loaded") return end

    for key, model in pairs(labModels) do
        local current = NameStr(model.CurrentResearchId)
        -- Match this lab building to its guild's research progress.
        local guildLab = (#guildLabs == 1) and guildLabs[1] or nil
        if not guildLab then
            for _, g in ipairs(guildLabs) do
                if NameStr(g.CurrentResearchId) == current then guildLab = g break end
            end
        end
        if not guildLab then
            Debug("Lab " .. key .. " (current " .. current .. "): no matching guild lab among " .. #guildLabs .. " - skipped", "lab:" .. key)
        end
        if guildLab then
            local done = CompletedSet(guildLab)
            local idle = current == "None" or current == "" or done[current]
            local doneCount = 0 for _ in pairs(done) do doneCount = doneCount + 1 end
            Debug(string.format("Lab %s: current=%s, guild current=%s, %d completed, idle=%s",
                key, current, NameStr(guildLab.CurrentResearchId), doneCount, tostring(idle)), "lab:" .. key)
            local p = pending[key]
            if not idle then
                if p then Log("Started " .. current) Chat("Research started: " .. ResearchName(current)) pending[key] = nil end
                Status("Lab busy with " .. current)
                local cfgA = Config.AutoAssign
                local row = rowsById[current]
                if cfgA.CancelIneligibleCurrent and row then
                    local camp = labCamp[key]
                    local pool = SkillPool(camp, true)
                    local capable = Capable(pool, row.suit, NeedRank(row))
                    local awake = Capable(SkillPool(camp, false), row.suit, NeedRank(row))
                    if capable > 0 and awake == 0 and LabWorkerCount(camp) == 0 then
                        Debug("Every Pal able to do " .. current .. " is asleep - waiting for morning instead of cancelling", "night:" .. key)
                        if nightNote[key] ~= current then
                            nightNote[key] = current
                            Chat("Pals that can do " .. ResearchName(current) .. " are asleep - research continues in the morning")
                        end
                    elseif awake > 0 then nightNote[key] = nil end
                    local onBench = LabWorkerCount(camp)
                    Debug(string.format("Current %s needs %s Lv %d: %d capable Pal(s), %d on the bench", current,
                        WorkNames[row.suit] or "?", NeedRank(row), capable, onBench), "elig:" .. key)
                    local loadedHere = CheckPalsLoaded(camp, current)
                    if loadedHere == 0 then
                        Debug("Eligibility check skipped for " .. current .. ": no Pals of this base are loaded on the server (nobody nearby?)", "elig:" .. key)
                        if ineligibleSince[key] then Log("Base Pals unloaded - not cancelling " .. current) ineligibleSince[key] = nil end
                    elseif capable == 0 and onBench == 0 then
                        local since = ineligibleSince[key]
                        if not since or since.id ~= current then
                            ineligibleSince[key] = { id = current, at = os.time() }
                            Log(string.format("%s has no capable %s Pal at the base and nobody on the bench - cancelling in %d s unless that changes",
                                current, WorkNames[row.suit] or "?", cfgA.IneligibleGraceSeconds))
                        elseif os.time() - since.at >= cfgA.IneligibleGraceSeconds then
                            cooldownUntil[current] = os.time() + Config.RetryCooldownSeconds
                            ineligibleSince[key] = nil
                            SendCancel(model, key, current, "no Pal at the base can work on it")
                        end
                    elseif ineligibleSince[key] then
                        Log(current .. " can be worked on again (" .. capable .. " capable, " .. onBench .. " on bench) - not cancelling")
                        ineligibleSince[key] = nil
                    end
                end
            elseif p and os.time() - p.at < 15 then
                -- waiting for the server to apply the last request
            else
                if p then
                    Log("Server did not start " .. p.id .. " (missing materials, lab rank or bad message?) - retrying later")
                    cooldownUntil[p.id] = os.time() + Config.RetryCooldownSeconds
                    pending[key] = nil
                end
                if current ~= "None" and current ~= "" and done[current] then
                    -- A finished research stays on the lab and blocks new starts until it is cleared.
                    SendCancel(model, key, current, "it is finished and blocks the next research")
                    goto continue
                end
                local pool = SkillPool(labCamp[key], true)
                if CheckPalsLoaded(labCamp[key], current) == 0 then
                    Debug("Base Pals not loaded - picking research without the capable-Pal filter", "poolskip:" .. key)
                    pool = nil
                end
                local inv = Config.RequireMaterials and BaseInventory(labCamp[key]) or nil
                local nextId = PickNext(done, pool, inv)
                if nextId then
                    local r = rowsById[nextId]
                    Log(string.format("Requesting %s (%s / %s, work %d) as player %d", nextId, r.cat, r.sub, r.work, template.playerId))
                    pending[key] = { id = nextId, at = os.time() }
                    lastStatus = nil
                    local bytes = BuildBytes(nextId)
                    if Config.LogBytes then
                        Log("Sending bytes (hex): " .. Hex(bytes))
                        Log("Sending bytes (text): " .. Ascii(bytes))
                    end
                    local okCall, callErr
                    local net = FindFirstOf("PalNetworkMapObjectComponent")
                    if false and template.funcName and Real(net) then -- network route kept for diagnostics only
                        Log("Sending via network route " .. template.funcName .. " on " .. net:GetFullName())
                        okCall, callErr = pcall(function()
                            local g = model.ModelInstanceId
                            net:RequestConcreteModel_Server_FPalNetArchive({ A = g.A, B = g.B, C = g.C, D = g.D },
                                FName(template.funcName), { Bytes = bytes })
                        end)
                    else
                        Log("Sending via RequestStartResearch_ServerInternal as player " .. template.playerId)
                        if not hooked then Log("Warning: hook not installed, bytes cannot be injected") end
                        injectBytes = bytes
                        okCall, callErr = pcall(function()
                            model:RequestStartResearch_ServerInternal(RequestPlayerId(), { Bytes = bytes })
                        end)
                    end
                    if injectBytes then
                        Log("Inject: the hook did not run during the call - bytes were not delivered")
                        injectBytes = nil
                    end
                    if not okCall then
                        Log("Call to RequestStartResearch_ServerInternal failed: " .. tostring(callErr))
                    else
                        Log("Call returned; lab current is now " .. NameStr(model.CurrentResearchId) ..
                            ", guild current " .. NameStr(guildLab.CurrentResearchId))
                    end
                else
                    Status("Idle: nothing available to research (or no Pal at the base can do what is left)")
                end
            end
        end
        ::continue::
    end
    local okA, errA = pcall(AutoAssignTick, labModels)
    if not okA then Log("Auto-assign error: " .. tostring(errA)) end
end

Log("Config: Enabled=" .. tostring(Config.Enabled) .. ", interval " .. Config.CheckIntervalMs .. " ms, cooldown " ..
    Config.RetryCooldownSeconds .. " s, verbose " .. tostring(Config.Verbose) .. ", script dir " .. scriptDir)
LoadTemplate()
LoadTempEnabled()
LoopAsync(Config.CheckIntervalMs, function()
    ExecuteInGameThread(function()
        local ok, err = pcall(Tick)
        if not ok then Log("Error: " .. tostring(err)) end
    end)
    return false
end)
Log("Loaded")

-- PlayerSpeedometer: UE4SS Lua UI mod for Palworld (client-side)
-- Shows the local player's current movement speed on screen.

local Config = {
    UpdateMs   = 100,        -- refresh interval
    Unit       = "kmh",      -- "kmh" (km/h), "ms" (m/s) or "uu" (Unreal units/s)
    ShowHorizontal = true,   -- ground speed readout (X/Y)
    ShowVertical   = true,   -- vertical speed readout (Z, + up / - down)
    FontSize   = 22,
    PosX       = 40,         -- screen position (px from top-left)
    PosY       = 300,
}

local widget, textBlock = nil, nil

local function IsValidObj(o) return o ~= nil and o:IsValid() end

local function GetLocalPawn()
    local pc = FindFirstOf("PalPlayerController")
    if not IsValidObj(pc) or not pc:IsLocalController() then
        -- Fallback: search all controllers for the local one
        pc = nil
        for _, c in ipairs(FindAllOf("PlayerController") or {}) do
            if IsValidObj(c) and c:IsLocalController() then pc = c break end
        end
    end
    if not pc then return nil end
    local pawn = pc.Pawn
    if IsValidObj(pawn) then return pawn end
    return nil
end

local function Fmt(label, cms)
    if Config.Unit == "ms" then
        return string.format("%s: %.2f (m/s) (%.0f u/s)", label, cms / 100, cms)
    elseif Config.Unit == "uu" then
        return string.format("%s: %.0f (u/s)", label, cms)
    end
    return string.format("%s: %.1f (km/h) (%.0f u/s)", label, cms * 0.036, cms)
end

local function FormatSpeed(v)
    local lines = {}
    if Config.ShowHorizontal then
        lines[#lines + 1] = Fmt("Speed", math.sqrt(v.X * v.X + v.Y * v.Y))
    end
    if Config.ShowVertical then
        -- signed: positive = rising, negative = falling
        lines[#lines + 1] = Fmt("Vertical", v.Z)
    end
    return table.concat(lines, "\n")
end
local function CreateWidget()
    local gi = FindFirstOf("GameInstance")
    if not IsValidObj(gi) then return false end

    local userWidgetClass = StaticFindObject("/Script/UMG.UserWidget")
    local treeClass       = StaticFindObject("/Script/UMG.WidgetTree")
    local canvasClass     = StaticFindObject("/Script/UMG.CanvasPanel")
    local textClass       = StaticFindObject("/Script/UMG.TextBlock")
    if not (userWidgetClass:IsValid() and treeClass:IsValid() and canvasClass:IsValid() and textClass:IsValid()) then
        return false
    end

    widget = StaticConstructObject(userWidgetClass, gi, FName("PlayerSpeedometerWidget"))
    widget.WidgetTree = StaticConstructObject(treeClass, widget, FName("PlayerSpeedometerTree"))

    local canvas = StaticConstructObject(canvasClass, widget.WidgetTree, FName("PlayerSpeedometerCanvas"))
    widget.WidgetTree.RootWidget = canvas

    textBlock = StaticConstructObject(textClass, widget.WidgetTree, FName("PlayerSpeedometerText"))
    textBlock.Font.Size = Config.FontSize
    textBlock:SetColorAndOpacity({ SpecifiedColor = { R = 1, G = 1, B = 1, A = 1 }, ColorUseRule = 0 })
    textBlock:SetShadowOffset({ X = 1.5, Y = 1.5 })
    textBlock:SetShadowColorAndOpacity({ R = 0, G = 0, B = 0, A = 0.85 })
    textBlock:SetText(FText("--"))

    local slot = canvas:AddChildToCanvas(textBlock)
    slot:SetAutoSize(true)
    slot:SetPosition({ X = Config.PosX, Y = Config.PosY })

    widget:AddToViewport(99)
    print("[PlayerSpeedometer] Widget created\n")
    return true
end

local function Tick()
    if not IsValidObj(widget) or not IsValidObj(textBlock) then
        widget, textBlock = nil, nil
        if not CreateWidget() then return end
    end
    if not Config.ShowHorizontal and not Config.ShowVertical then return end
    local pawn = GetLocalPawn()
    if pawn then
        textBlock:SetText(FText(FormatSpeed(pawn:GetVelocity())))
    else
        textBlock:SetText(FText("--"))
    end
end

LoopAsync(Config.UpdateMs, function()
    ExecuteInGameThread(function()
        local ok, err = pcall(Tick)
        if not ok then print("[PlayerSpeedometer] " .. tostring(err) .. "\n") end
    end)
    return false -- keep looping
end)

print("[PlayerSpeedometer] Loaded\n")

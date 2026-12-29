-- PlayerSpeedometer: UE4SS Lua UI mod for Palworld (client-side)
-- Shows the local player's (or current mount's) movement speed on screen.
-- Lower-left HUD line just below the hunger bar: 13 pt cyan text with a dark
-- outline and shadow. Each speed shows Palworld movement units in brackets.

local Config = {
    UpdateMs       = 250,     -- refresh interval in ms
    Unit           = "Mps",   -- "Mps" (m/s), "Kph" (km/h), "Mph" (mph) or "Game" (units/s)
    ShowHorizontal = true,    -- ground speed (X/Y)
    ShowVertical   = true,    -- vertical speed (Z, arrow up / down), after the ground speed on the same line
    -- Offset from the default spot below the hunger bar (negative X = left, negative Y = up).
    OffsetX        = 0,
    OffsetY        = 0,
}

-- HUD layout constants
local BASE_X, BASE_Y   = 68.0, -28.0
local LINE_W, LINE_H   = 300.0, 28.0   -- wide enough for both readouts on one line
local FONT_SIZE        = 13.0
local TEXT_COLOR       = { R = 0.35, G = 0.94, B = 1.0, A = 1.0 }
local SHADOW_COLOR     = { R = 0.0, G = 0.025, B = 0.035, A = 0.95 }
local OUTLINE_COLOR    = { R = 0.0, G = 0.025, B = 0.035, A = 1.0 }
local VIS_HIT_TEST_INVISIBLE = 3

local widget, textBlock, slot = nil, nil, nil
local lastText = nil

local function IsValidObj(o) return o ~= nil and o:IsValid() end

local function GetLocalController()
    local pc = FindFirstOf("PalPlayerController")
    if IsValidObj(pc) and pc:IsLocalController() then return pc end
    for _, c in ipairs(FindAllOf("PlayerController") or {}) do
        if IsValidObj(c) and c:IsLocalController() then return c end
    end
    return nil
end

local function FormatValue(gameSpeed)
    local units = string.format(" (%.0f)", gameSpeed)   -- Palworld movement units
    if Config.Unit == "Game" then return string.format("%.0f", gameSpeed) end
    if Config.Unit == "Kph" then return string.format("%.1f km/h", gameSpeed * 0.036) .. units end
    if Config.Unit == "Mph" then return string.format("%.1f mph", gameSpeed * 0.0223693629) .. units end
    return string.format("%.1f m/s", gameSpeed / 100.0) .. units
end

local function LineCount()
    return (Config.ShowHorizontal or Config.ShowVertical) and 1 or 0
end

local function FormatSpeed(v)
    local parts = {}
    if Config.ShowHorizontal then
        parts[#parts + 1] = FormatValue(math.sqrt(v.X * v.X + v.Y * v.Y))
    end
    if Config.ShowVertical then
        local z = v.Z
        local arrow = z > 0.5 and "↑ " or (z < -0.5 and "↓ " or "")
        parts[#parts + 1] = arrow .. FormatValue(math.abs(z))
    end
    return table.concat(parts, "   ")
end

local function DestroyWidget()
    if IsValidObj(widget) then pcall(function() widget:RemoveFromParent() end) end
    widget, textBlock, slot, lastText = nil, nil, nil, nil
end

local function CreateWidget(pc)
    local world = pc:GetWorld()
    local wbl = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    local userWidgetClass = StaticFindObject("/Script/UMG.UserWidget")
    local canvasClass = StaticFindObject("/Script/UMG.CanvasPanel")
    local sizeBoxClass = StaticFindObject("/Script/UMG.SizeBox")
    local textClass = StaticFindObject("/Script/UMG.TextBlock")
    for _, o in ipairs({ world, wbl, userWidgetClass, canvasClass, sizeBoxClass, textClass }) do
        if not IsValidObj(o) then return false end
    end

    widget = wbl:Create(world, userWidgetClass, pc)
    if not IsValidObj(widget) then widget = nil return false end
    local tree = widget.WidgetTree
    if not IsValidObj(tree) then DestroyWidget() return false end

    local root = StaticConstructObject(canvasClass, tree, FName("PlayerSpeedometerCanvas"))
    local sizeBox = StaticConstructObject(sizeBoxClass, tree, FName("PlayerSpeedometerSizeBox"))
    textBlock = StaticConstructObject(textClass, tree, FName("PlayerSpeedometerText"))
    tree.RootWidget = root

    local lines = math.max(LineCount(), 1)
    sizeBox:SetWidthOverride(LINE_W)
    sizeBox:SetHeightOverride(LINE_H * lines)

    textBlock.Font.Size = FONT_SIZE
    textBlock:SetJustification(0) -- left
    textBlock:SetColorAndOpacity({ SpecifiedColor = TEXT_COLOR, ColorUseRule = 0 })
    textBlock:SetShadowOffset({ X = 1.0, Y = 1.0 })
    textBlock:SetShadowColorAndOpacity(SHADOW_COLOR)
    pcall(function()
        local font = textBlock.Font
        local outline = font.OutlineSettings
        outline.OutlineSize = 1
        outline.OutlineColor = OUTLINE_COLOR
        font.OutlineSettings = outline
        textBlock.Font = font
        textBlock:SetFont(font)
    end)
    textBlock:SetText(FText(FormatValue(0.0)))
    sizeBox:AddChild(textBlock)

    -- Anchored bottom-left, below the hunger bar.
    slot = root:AddChild(sizeBox)
    slot:SetAnchors({ Minimum = { X = 0.0, Y = 1.0 }, Maximum = { X = 0.0, Y = 1.0 } })
    slot:SetAlignment({ X = 0.0, Y = 1.0 })
    slot:SetAutoSize(false)
    slot:SetPosition({ X = BASE_X + Config.OffsetX, Y = BASE_Y + Config.OffsetY })
    slot:SetSize({ X = LINE_W, Y = LINE_H * lines })
    slot:SetZOrder(0)

    root:SetVisibility(VIS_HIT_TEST_INVISIBLE)
    widget.bIsFocusable = false
    widget:SetVisibility(VIS_HIT_TEST_INVISIBLE)
    widget:AddToViewport(5)
    print("[PlayerSpeedometer] Widget created\n")
    return true
end

local function Tick()
    if LineCount() == 0 then return end
    local pc = GetLocalController()
    if not pc then DestroyWidget() return end
    if not (IsValidObj(widget) and IsValidObj(textBlock)) then
        DestroyWidget()
        if not CreateWidget(pc) then return end
    end
    local pawn = pc.Pawn
    local text = IsValidObj(pawn) and FormatSpeed(pawn:GetVelocity()) or "--"
    if text ~= lastText then
        textBlock:SetText(FText(text))
        lastText = text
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

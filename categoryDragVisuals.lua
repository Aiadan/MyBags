local addonName, AddonNS = ...

-- Floating preview frame that follows the cursor while a category header is
-- being dragged across columns. Used by the addon-owned bagView/bankPanel
-- (and, for now, the legacy gui.lua category headers that haven't been
-- removed yet). Public API:
--   AddonNS.CategoryDragVisuals:Start(categoryName)  -- on OnDragStart
--   AddonNS.CategoryDragVisuals:Stop()               -- on OnDragStop

local CategoryDragVisuals = {}
AddonNS.CategoryDragVisuals = CategoryDragVisuals

local draggableFrame = CreateFrame("Frame", nil, UIParent, "BackdropTemplate")
local activeDraggedCategoryName = nil
local activeDragShiftState = nil

draggableFrame:SetSize(320, AddonNS.Const.CATEGORY_HEIGHT * 3.2)
draggableFrame:SetBackdrop({
    bgFile = "Interface/Tooltips/UI-Tooltip-Background",
    edgeFile = "Interface/Tooltips/UI-Tooltip-Border",
    edgeSize = 16,
    insets = { left = 4, right = 4, top = 4, bottom = 4 },
})
draggableFrame:SetBackdropColor(0, 0, 0, 0.9)
draggableFrame:SetMovable(true)
draggableFrame:SetPoint("CENTER")
draggableFrame:Hide()
draggableFrame:SetFrameStrata("TOOLTIP")

draggableFrame.nameLine = draggableFrame:CreateFontString(nil, "ARTWORK", "GameFontNormal")
draggableFrame.nameLine:SetPoint("TOPLEFT", draggableFrame, "TOPLEFT", 12, -10)
draggableFrame.nameLine:SetPoint("TOPRIGHT", draggableFrame, "TOPRIGHT", -12, -10)
draggableFrame.nameLine:SetJustifyH("LEFT")
draggableFrame.nameLine:SetWordWrap(false)
draggableFrame.nameLine:SetTextColor(1, 1, 1, 1)
draggableFrame.nameLine:SetFontObject("GameFontHighlight")
draggableFrame.nameLine:SetShadowColor(0, 0, 0, 1)
draggableFrame.nameLine:SetShadowOffset(1, -1)

draggableFrame.hintLine = draggableFrame:CreateFontString(nil, "ARTWORK", "GameFontNormalSmall")
draggableFrame.hintLine:SetPoint("TOPLEFT", draggableFrame.nameLine, "BOTTOMLEFT", 0, -4)
draggableFrame.hintLine:SetPoint("TOPRIGHT", draggableFrame, "TOPRIGHT", -12, -4)
draggableFrame.hintLine:SetJustifyH("LEFT")
draggableFrame.hintLine:SetWordWrap(true)
draggableFrame.hintLine:SetShadowColor(0, 0, 0, 1)
draggableFrame.hintLine:SetShadowOffset(1, -1)

local function refreshDragTooltipText()
    if not activeDraggedCategoryName then
        return
    end
    local categoryNameText = activeDraggedCategoryName .. "|r"
    local shiftDown = IsShiftKeyDown()
    if activeDragShiftState ~= shiftDown then
        activeDragShiftState = shiftDown
        if shiftDown then
            draggableFrame.hintLine:SetText("|cff72f272Moving |r" ..
                categoryNameText .. "|cff72f272 and all categories below it|r")
        else
            draggableFrame.hintLine:SetText("|cff72f272Hold Shift:|r|cffc8c8c8 to move |r" ..
                categoryNameText .. "|cffc8c8c8 and all categories below it|r")
        end
    end
    draggableFrame.nameLine:SetText(activeDraggedCategoryName)
end

local function startDragging()
    draggableFrame:SetScript("OnUpdate", function()
        local x, y = GetCursorPosition()
        local scale = UIParent:GetEffectiveScale()
        draggableFrame:SetPoint("TOPLEFT", UIParent, "BOTTOMLEFT", x / scale, y / scale)
        refreshDragTooltipText()
    end)
end

local function stopDragging()
    draggableFrame:SetScript("OnUpdate", nil)
    activeDraggedCategoryName = nil
    activeDragShiftState = nil
end

-- Declared with `.` + `_` first arg so callers can use `:Start(name)` /
-- `:Stop()` without luacheck flagging the implicit self as unused. The
-- module has no per-instance state -- everything lives in upvalues above.
function CategoryDragVisuals.Start(_, categoryName)
    activeDraggedCategoryName = categoryName or "Unassigned"
    refreshDragTooltipText()
    draggableFrame:Show()
    startDragging()
end

function CategoryDragVisuals.Stop(_)
    draggableFrame:Hide()
    stopDragging()
end

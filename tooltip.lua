local addonName, AddonNS = ...

-- Item tooltip extension: appends MyBags' matched-categories list and the
-- raw query-attribute payload to GameTooltip whenever it shows an item.
-- Triggered via TooltipDataProcessor (the post-call mechanism Blizzard
-- introduced in 10.0). Shift-held expands the matched-category list;
-- without shift we show only the "Hold Shift" hint (configurable via
-- TooltipSettings:ShouldShowShiftHintWhenNotHeld).
--
-- MODIFIER_STATE_CHANGED on LSHIFT/RSHIFT re-runs the tooltip pipeline so
-- the user can toggle shift while the tooltip is open and see the
-- expansion appear/disappear without having to re-hover.
--
-- Self-contained: no dependency on the legacy `container` frame or any
-- panel-specific state. Both the addon-owned bagView and bankPanel set
-- _myBagsItemId and MyBagsScope on their item buttons, so the tooltip
-- helpers walk those fields naturally on either panel.

local function resolveTooltipItemId(owner)
    if owner._myBagsItemId then
        return owner._myBagsItemId
    end
    local bagID = owner.GetBagID and owner:GetBagID() or nil
    local slotID = owner.GetID and owner:GetID() or nil
    if bagID == nil or slotID == nil then
        return nil
    end
    local info = C_Container.GetContainerItemInfo(bagID, slotID)
    return info and info.itemID or nil
end

local function resolveTooltipItemFrame(owner)
    local current = owner
    local depth = 0
    while current and depth < 6 do
        if current.GetBagID and current.GetID then
            local bagID = current:GetBagID()
            local slotID = current:GetID()
            if bagID ~= nil and slotID ~= nil then
                return current
            end
        end
        current = current.GetParent and current:GetParent() or nil
        depth = depth + 1
    end
    return nil
end

local function getScopeFromTooltipOwner(owner)
    if owner and owner.MyBagsScope then
        return owner.MyBagsScope
    end
    return "bag"
end

local function formatCategoryReason(itemID, category, reasonKind)
    local categoryId = category:GetId()
    if not categoryId:match("^cus%-") then
        return nil
    end
    if reasonKind == "manual" then
        return "Manual assignment"
    end
    if reasonKind == "query" then
        return "Priority: " .. AddonNS.CustomCategories:GetEffectivePriority(category)
    end
    if AddonNS.CustomCategories:IsManuallyAssignedToCategory(itemID, category) then
        return "Manual assignment"
    end
    return "Priority: " .. AddonNS.CustomCategories:GetEffectivePriority(category)
end

local MYBAGS_TOOLTIP_TITLE = "|cffff2459My|r Bags"
local MYBAGS_TOOLTIP_HINT_COLOR_PREFIX = "|cff72f272"
local QUERY_TOOLTIP_ATTRIBUTE_COLOR = "|cffffd100"
local QUERY_TOOLTIP_VALUE_COLOR = "|cff80d8ff"
local QUERY_TOOLTIP_MEANING_COLOR = "|cff9aa3b2"

local function addQueryAttributesToTooltip(tooltip, itemID, owner)
    local payload = AddonNS.CustomCategories:GetItemQueryPayload(itemID, owner)
    if not payload then
        return
    end

    local rows = AddonNS.QueryCategories:GetTooltipAttributeRows(payload)
    if #rows == 0 then
        return
    end

    GameTooltip_AddNormalLine(tooltip, MYBAGS_TOOLTIP_TITLE .. MYBAGS_TOOLTIP_HINT_COLOR_PREFIX .. " query attributes:|r")
    for index = 1, #rows do
        local row = rows[index]
        local line = " - " ..
            QUERY_TOOLTIP_ATTRIBUTE_COLOR .. row.name .. "|r: " ..
            QUERY_TOOLTIP_VALUE_COLOR .. tostring(row.value) .. "|r"
        if row.meaning and row.meaning ~= "" then
            line = line .. " " .. QUERY_TOOLTIP_MEANING_COLOR .. "(" .. row.meaning .. ")|r"
        end
        GameTooltip_AddNormalLine(tooltip, line)
    end
end

local function addCategoriesToTooltip(tooltip)
    if AddonNS.TooltipSettings:IsTooltipDisabled() then
        return
    end
    local owner = resolveTooltipItemFrame(tooltip:GetOwner())
    if not owner then
        return
    end
    local itemID = resolveTooltipItemId(owner)
    if not itemID then
        return
    end
    local scope = getScopeFromTooltipOwner(owner)
    GameTooltip_AddBlankLineToTooltip(tooltip)
    if not IsShiftKeyDown() then
        if AddonNS.TooltipSettings:ShouldShowShiftHintWhenNotHeld() then
            GameTooltip_AddNormalLine(tooltip,  MYBAGS_TOOLTIP_TITLE .. MYBAGS_TOOLTIP_HINT_COLOR_PREFIX ..
                " - Hold Shift to show matched categories|r")
            GameTooltip_AddBlankLineToTooltip(tooltip)
        end
        return
    end

    local matches = AddonNS.Categories:GetMatches(itemID, owner, {
        allowDuplicateCategoryIds = true,
        includeScopeDisabled = true,
        scope = scope,
    })
    if #matches == 0 then
        return
    end

    GameTooltip_AddNormalLine(tooltip, MYBAGS_TOOLTIP_TITLE .. MYBAGS_TOOLTIP_HINT_COLOR_PREFIX .." matched categories:|r")
    local seenManualByCategoryId = {}
    for i = 1, #matches do
        local category = matches[i]
        local categoryId = category:GetId()
        local reasonKind = nil
        if categoryId:match("^cus%-") and AddonNS.CustomCategories:IsManuallyAssignedToCategory(itemID, category) then
            if seenManualByCategoryId[categoryId] then
                reasonKind = "query"
            else
                reasonKind = "manual"
                seenManualByCategoryId[categoryId] = true
            end
        end
        local reason = formatCategoryReason(itemID, category, reasonKind)
        local line = i .. ". " .. category:GetName()
        if categoryId:match("^cus%-") and not AddonNS.CustomCategories:IsVisibleInScope(category, scope) then
            line = line .. " (disabled in this scope)"
        end
        if reason then
            line = line .. " (" .. reason .. ")"
        end
        GameTooltip_AddNormalLine(tooltip, line)
    end
    GameTooltip_AddBlankLineToTooltip(tooltip)
    addQueryAttributesToTooltip(tooltip, itemID, owner)
    GameTooltip_AddBlankLineToTooltip(tooltip)
end

TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, addCategoriesToTooltip)

local function refreshTooltipOnShiftStateChange()
    if AddonNS.TooltipSettings:IsTooltipDisabled() then
        return
    end
    if not GameTooltip:IsShown() then
        return
    end
    local owner = resolveTooltipItemFrame(GameTooltip:GetOwner())
    if not owner then
        return
    end
    local bagID = owner:GetBagID()
    local slotID = owner:GetID()
    local info = C_Container.GetContainerItemInfo(bagID, slotID)
    if not info then
        return
    end
    GameTooltip:SetOwner(owner, "ANCHOR_RIGHT")
    GameTooltip:SetBagItem(bagID, slotID)
end

function AddonNS.Events:MODIFIER_STATE_CHANGED(eventName, key, state)
    if key == "LSHIFT" or key == "RSHIFT" then
        refreshTooltipOnShiftStateChange()
    end
end

AddonNS.Events:RegisterEvent("MODIFIER_STATE_CHANGED")

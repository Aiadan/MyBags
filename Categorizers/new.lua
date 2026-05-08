local addonName, AddonNS = ...

local NewItemCategorizer = {}
local CATEGORIZER_ID = "new"

local newItems = {}

local rawNew = {
    GetId = function() return "" end,
    GetName = function() return "|cff9999ffNew" end,
    IsProtected = function() return true end,
    OnRightClick = function()
        return NewItemCategorizer:OnRightClick()
    end,
    OnItemUnassigned = function(_, _, context)
        if not context then
            return
        end
        local sourceButton = context.pickedItemButton or context.targetItemButton
        if not sourceButton then
            return
        end
        local bagID = sourceButton:GetBagID()
        local slotIndex = sourceButton:GetID()
        C_NewItems.RemoveNewItem(bagID, slotIndex)
        newItems[bagID] = newItems[bagID] or {}
        newItems[bagID][slotIndex] = nil
    end,
}

local function category()
    return rawNew
end

function NewItemCategorizer:ListCategories()
    return { rawNew }
end

function NewItemCategorizer:GetAlwaysVisibleCategories()
    return { }
end

function NewItemCategorizer:Categorize(itemID, itemButton)
    if not AddonNS.NewItemsSettings:IsEnabled() then
        return nil
    end
    local containerIndex = itemButton:GetBagID()
    local slotIndex = itemButton:GetID()
    local isNew = C_NewItems.IsNewItem(containerIndex, slotIndex)
    if isNew then
        newItems[containerIndex] = newItems[containerIndex] or {}
        newItems[containerIndex][slotIndex] = itemID
    end
    if newItems[containerIndex] and newItems[containerIndex][slotIndex] == itemID then
        return category()
    end
    return nil
end

function NewItemCategorizer:OnRightClick()
    C_NewItems.ClearAll()
    newItems = {}
    -- CATEGORY_RULES_CHANGED before CATEGORIZER_CATEGORIES_UPDATED so the
    -- per-panel Categorize cache version bumps before the deferred refresh
    -- consults it; otherwise the refresh hits the stale cache and items
    -- stay glued to the cleared "New" category.
    AddonNS.Events:TriggerCustomEvent(AddonNS.Const.Events.CATEGORY_RULES_CHANGED, NewItemCategorizer)
    AddonNS.Events:TriggerCustomEvent(AddonNS.Const.Events.CATEGORIZER_CATEGORIES_UPDATED, NewItemCategorizer)
    return true
end

function NewItemCategorizer:CheckNewItems(bagID)
    if not bagID then
        return
    end
    newItems[bagID] = newItems[bagID] or {}
    -- Prune entries whose slots have moved or been emptied.
    for slotIndex, expectedItemID in pairs(newItems[bagID]) do
        local itemLocation = ItemLocation:CreateFromBagAndSlot(bagID, slotIndex)
        if (not itemLocation:IsValid() or expectedItemID ~= C_Item.GetItemID(itemLocation)) then
            newItems[bagID][slotIndex] = nil
        end
    end
    -- Capture currently-new slots so items received while bags are closed
    -- still land in the "New" category once the panel opens. The addon-
    -- owned panel is genuinely hidden when closed, so its acquireAndCategorize
    -- pass (the only other site that calls Categorize and seeds this table)
    -- never runs in that window. Without this scan, a quick BAG_UPDATE storm
    -- followed by Blizzard auto-clearing C_NewItems.IsNewItem would lose the
    -- "newness" before the user ever sees it. The legacy bag chrome got
    -- this for free because its hidden-but-IsShown container kept the
    -- per-slot Categorize loop running on every BAG_UPDATE.
    if not AddonNS.NewItemsSettings:IsEnabled() then
        return
    end
    local numSlots = C_Container.GetContainerNumSlots(bagID) or 0
    for slotIndex = 1, numSlots do
        if C_NewItems.IsNewItem(bagID, slotIndex) then
            local itemID = C_Container.GetContainerItemID(bagID, slotIndex)
            if itemID then
                newItems[bagID][slotIndex] = itemID
            end
        end
    end
end

AddonNS.Categories:RegisterCategorizer("New", NewItemCategorizer, CATEGORIZER_ID)

AddonNS.Events:RegisterEvent("BAG_UPDATE", NewItemCategorizer.CheckNewItems)

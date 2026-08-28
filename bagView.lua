local addonName, AddonNS = ...

-- Stage B.2: addon-owned bag panel with categorized layout.
-- Items are categorized via the existing categorizer pipeline, grouped into
-- columns via Categories:ArrangeCategoriesIntoColumns, then placed in a
-- per-column grid. Search, drag-drop hooks, and category headers come in
-- subsequent steps.

local ITEM_SIZE = 37
local PANEL_PAD_X = 12
local PANEL_TOP_BELOW_CHROME = 50
local PANEL_PAD_BOTTOM = 36

local isCollapsed = AddonNS.Collapsed.isCollapsed

local panel
local pool
local applyBagBarLayout
local configControls

-- Persistent state across refreshes. Cleared at the start of each refresh.
local arrangedItems = {}
local wrappersByBagSlot = {}
local headerFrames = {}
local activeHeaderCount = 0
local searchAnchorLocked = false
local withdrawZone

local function getBagCapacityState()
    local freeItemSlots = 0
    local totalItemSlots = 0
    for bagID = Enum.BagIndex.Backpack, Constants.InventoryConstants.NumBagSlots do
        local slotsInBag = C_Container.GetContainerNumFreeSlots(bagID)
        local slotsTotal = C_Container.GetContainerNumSlots(bagID)
        freeItemSlots = freeItemSlots + slotsInBag
        totalItemSlots = totalItemSlots + slotsTotal
    end
    local freeReagentSlots = C_Container.GetContainerNumFreeSlots(Enum.BagIndex.ReagentBag)
    local totalReagentSlots = C_Container.GetContainerNumSlots(Enum.BagIndex.ReagentBag)
    local takenItemSlots = totalItemSlots - freeItemSlots
    local takenReagentSlots = totalReagentSlots - freeReagentSlots

    return {
        items = {
            taken = takenItemSlots,
            free = freeItemSlots,
            total = totalItemSlots,
        },
        reagents = {
            taken = takenReagentSlots,
            free = freeReagentSlots,
            total = totalReagentSlots,
        },
    }
end

-- Transitional export consumed by the legacy gui.lua free-slot count overlay.
-- Drop this line when gui.lua is removed in Stage D step 6.
AddonNS.GetBagCapacityState = getBagCapacityState

-- Replicates the per-button half of ContainerFrameMixin:UpdateItems
-- (Blizzard ContainerFrame.lua:1030-1078) so icons / quality borders /
-- counts / quest markers / cooldowns paint correctly on our pool's buttons.
--
-- prefetchedInfo: optional. When the caller already has a
-- ContainerItemInfoCache payload, hand it in to skip a redundant live
-- C_Container.GetContainerItemInfo. The cache feeds isLocked and
-- isFiltered too, so the OnEvent handler below MUST invalidate on
-- ITEM_LOCK_CHANGED and INVENTORY_SEARCH_UPDATE -- otherwise dragged
-- items paint un-greyed and the search highlight goes stale.
local function paintItemButton(btn, bagID, slotID, prefetchedInfo)
    local info = prefetchedInfo or C_Container.GetContainerItemInfo(bagID, slotID)
    local texture = info and info.iconFileID
    local itemCount = info and info.stackCount
    local locked = info and info.isLocked
    local quality = info and info.quality
    local readable = info and info.IsReadable
    local itemLink = info and info.hyperlink
    local isFiltered = info and info.isFiltered
    local noValue = info and info.hasNoValue
    local isBound = info and info.isBound
    local questInfo = C_Container.GetContainerItemQuestInfo(bagID, slotID)

    ClearItemButtonOverlay(btn)
    btn:SetHasItem(texture)
    btn:SetItemButtonTexture(texture)
    SetItemButtonQuality(btn, quality, itemLink, false, isBound)
    SetItemButtonCount(btn, itemCount)
    SetItemButtonDesaturated(btn, locked)
    btn:UpdateQuestItem(questInfo.isQuestItem, questInfo.questID, questInfo.isActive)
    btn:UpdateNewItem(quality)
    btn:UpdateJunkItem(quality, noValue)
    btn:UpdateCooldown(texture)
    btn:SetReadable(readable)
    btn:SetMatchesSearch(not isFiltered)
    -- ContainerFrameItemButtonTemplate has hidden="true" (ContainerFrame.xml:77);
    -- mirrors Blizzard UpdateItems' final per-button Show().
    btn:Show()
end

-- Clears arrangedItems and wrappersByBagSlot in place (preserving identity --
-- arrangedItems is captured by closures elsewhere if we ever expose it).
local function resetState()
    for k in pairs(arrangedItems) do arrangedItems[k] = nil end
    for k in pairs(wrappersByBagSlot) do wrappersByBagSlot[k] = nil end
end

-- Builds one 16x16 icon button anchored to either the right edge of the
-- header (anchorTo nil) or the left edge of the previously placed button.
-- Mirrors the legacy gui.lua:674-770 row layout (rightmost=delete, then
-- duplicate, edit, scopeVisibility) but factored out so both panels can
-- share the construction. Visibility/click-handler wiring is the caller's
-- responsibility -- we just produce a hidden button with Icon+Highlight.
local function buildIconButton(parent, atlas, texture, tint, anchorTo)
    local b = CreateFrame("Button", nil, parent)
    b:SetSize(16, 16)
    if anchorTo then
        b:SetPoint("RIGHT", anchorTo, "LEFT", -2, 0)
    else
        b:SetPoint("RIGHT", parent, "RIGHT", -2, 0)
    end
    b:SetFrameLevel(parent:GetFrameLevel() + 5)
    b:Hide()

    b.Icon = b:CreateTexture(nil, "ARTWORK")
    b.Icon:SetAllPoints()
    if atlas then b.Icon:SetAtlas(atlas) elseif texture then b.Icon:SetTexture(texture) end
    if tint then b.Icon:SetVertexColor(tint[1], tint[2], tint[3], tint[4]) end

    b.Highlight = b:CreateTexture(nil, "HIGHLIGHT")
    b.Highlight:SetAllPoints()
    if atlas then b.Highlight:SetAtlas(atlas) elseif texture then b.Highlight:SetTexture(texture) end
    if tint then b.Highlight:SetVertexColor(tint[1], tint[2], tint[3], tint[4]) end
    b.Highlight:SetAlpha(0.45)
    b.Highlight:SetBlendMode("ADD")

    return b
end

-- Lazily creates a category-header frame at slot i in headerFrames.
-- DragAndDrop.categoryOnMouseUp dispatches click-to-collapse (cursor empty)
-- vs drop-to-recategorize (cursor holding item) based on cursor state.
-- DragAndDrop.categoryOnReceiveDrag handles the cross-category item move
-- when a drop lands on the header. self.ItemCategory is the field name
-- both handlers expect; self.MyBagsScope tells getScopeFromButton this
-- header is bag-scope. Edit/duplicate/delete buttons are wired here once
-- per pooled header; their visibility is updated per refresh in
-- applyHeaderControlsVisibility based on category type and config mode.
local function ensureHeader(i)
    local h = headerFrames[i]
    if not h then
        h = CreateFrame("Frame", nil, panel)
        h:SetHeight(AddonNS.Const.CATEGORY_HEIGHT)
        h.MyBagsScope = "bag"
        h:EnableMouse(true)
        h:SetScript("OnMouseUp", AddonNS.DragAndDrop.categoryOnMouseUp)
        h:SetScript("OnReceiveDrag", AddonNS.DragAndDrop.categoryOnReceiveDrag)
        -- Category drag start is permanent-wired but config-mode gated.
        -- The wrapper bails early outside config mode -> categoryStartDrag
        -- never fires -> isCategoryDragActive stays false -> downstream
        -- category-on-category and category-on-column handlers self-gate
        -- because they all check isCategoryDragActive before firing.
        --
        -- OnDragStop only hides the visual hint frame. We deliberately do
        -- NOT call cleanUp from OnDragStop: it fires before (or races
        -- with) the receiver's OnReceiveDrag, so zeroing
        -- isCategoryDragActive there would make the category-move branch
        -- in categoryOnReceiveDrag/backgroundOnReceiveDrag silently skip.
        -- The legacy gui.lua:939 makes the same choice. Receivers' cleanUp
        -- runs after the move event fires; if no valid drop target was
        -- hit, stale isCategoryDragActive is harmlessly overwritten by
        -- the next categoryStartDrag.
        h:RegisterForDrag("LeftButton")
        h:SetScript("OnDragStart", function(self)
            if not AddonNS.BagViewState:IsCategoriesConfigMode() then return end
            AddonNS.DragAndDrop.categoryStartDrag(self)
            AddonNS.CategoryDragVisuals:Start(self.ItemCategory:GetDisplayName() or "Unassigned")
        end)
        h:SetScript("OnDragStop", function()
            AddonNS.CategoryDragVisuals:Stop()
        end)
        h.text = h:CreateFontString(nil, "ARTWORK", "GameFontNormal")
        h.text:SetAllPoints(h)
        h.text:SetJustifyH("LEFT")
        h.text:SetJustifyV("MIDDLE")
        h.text:SetWordWrap(false)

        -- Per-category controls. Right-to-left ordering matches the legacy
        -- gui.lua header layout. Bag panel does not include the scope
        -- visibility (eye) button -- per user spec, that's bank-only.
        h.deleteButton = buildIconButton(h, "common-icon-delete", nil, nil, nil)
        h.duplicateButton = buildIconButton(
            h, nil,
            "Interface\\AddOns\\MyBags\\textures\\icon-duplicate",
            { 1, 0.85, 0.2, 1 },
            h.deleteButton
        )
        h.editButton = buildIconButton(h, "GM-icon-settings", nil, { 1, 0.85, 0.2, 1 }, h.duplicateButton)
        -- GM-icon-settings has internal padding around the gear; expand the
        -- texture past the 16x16 hit-rect so the visible cog matches the
        -- delete/duplicate icons. Highlight uses a smaller overflow so the
        -- additive glow doesn't bleed into adjacent buttons. Mirrors
        -- gui.lua:715-725 exactly.
        h.editButton.Icon:ClearAllPoints()
        h.editButton.Icon:SetPoint("TOPLEFT", h.editButton, "TOPLEFT", -4, 4)
        h.editButton.Icon:SetPoint("BOTTOMRIGHT", h.editButton, "BOTTOMRIGHT", 4, -4)
        h.editButton.Highlight:ClearAllPoints()
        h.editButton.Highlight:SetPoint("TOPLEFT", h.editButton, "TOPLEFT", -2, 2)
        h.editButton.Highlight:SetPoint("BOTTOMRIGHT", h.editButton, "BOTTOMRIGHT", 2, -2)

        h.editButton:SetScript("OnEnter", function(self)
            local category = self:GetParent().ItemCategory
            if not category then return end
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            GameTooltip:SetText("Edit \"" .. (category:GetName() or "") .. "\" category")
            GameTooltip:Show()
        end)
        h.editButton:SetScript("OnLeave", function() GameTooltip:Hide() end)
        h.editButton:SetScript("OnClick", function(self)
            local category = self:GetParent().ItemCategory
            if category then
                AddonNS.CategoriesGUI:SelectCategoryById(category:GetId())
            end
        end)

        h.duplicateButton:SetScript("OnEnter", function(self)
            local category = self:GetParent().ItemCategory
            if not category then return end
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            GameTooltip:SetText("Duplicate \"" .. (category:GetName() or "") .. "\" category")
            GameTooltip:Show()
        end)
        h.duplicateButton:SetScript("OnLeave", function() GameTooltip:Hide() end)
        h.duplicateButton:SetScript("OnClick", function(self)
            local category = self:GetParent().ItemCategory
            if category then
                AddonNS.CustomCategories:DuplicateCategory(category)
            end
        end)

        h.deleteButton:SetScript("OnEnter", function(self)
            local category = self:GetParent().ItemCategory
            if not category then return end
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            GameTooltip:SetText("Delete \"" .. (category:GetName() or "") .. "\" category")
            GameTooltip:AddLine("Hold-shift to skip confirmation prompt", 1, 0.82, 0, true)
            GameTooltip:Show()
        end)
        h.deleteButton:SetScript("OnLeave", function() GameTooltip:Hide() end)
        h.deleteButton:SetScript("OnClick", function(self)
            local category = self:GetParent().ItemCategory
            if not category then return end
            if IsShiftKeyDown() then
                StaticPopupDialogs["DELETE_CATEGORY_CONFIRM"].OnAccept(nil, category)
                return
            end
            local dialog = StaticPopup_Show("DELETE_CATEGORY_CONFIRM", category:GetName() or "")
            if dialog then
                dialog.data = category
            end
        end)

        headerFrames[i] = h
    end
    return h
end

-- Per-refresh visibility update for the per-category icon buttons. Custom
-- categories show edit; non-protected customs additionally show duplicate
-- and delete (matches the legacy gui.lua:1004-1013 gating). The header
-- text right-anchor moves to the leftmost visible button so labels can't
-- overrun the icons.
local function applyHeaderControlsVisibility(h, isCategoriesConfigMode)
    local category = h.ItemCategory
    local customCategories = AddonNS.CustomCategories:GetCategories()
    local isCustom = category and customCategories[category:GetId()] ~= nil
    local canEdit = isCategoriesConfigMode and isCustom
    local canDelete = canEdit and not category:IsProtected()

    h.editButton:SetShown(canEdit)
    h.duplicateButton:SetShown(canDelete)
    h.deleteButton:SetShown(canDelete)

    h.text:ClearAllPoints()
    h.text:SetPoint("TOPLEFT", h, "TOPLEFT", 0, 0)
    h.text:SetPoint("BOTTOM", h, "BOTTOM", 0, 0)
    local leftmost
    if h.editButton:IsShown() then leftmost = h.editButton
    elseif h.duplicateButton:IsShown() then leftmost = h.duplicateButton
    elseif h.deleteButton:IsShown() then leftmost = h.deleteButton end
    if leftmost then
        h.text:SetPoint("RIGHT", leftmost, "LEFT", -4, 0)
    else
        h.text:SetPoint("RIGHT", h, "RIGHT", 0, 0)
    end
end

local function hideAllHeaders()
    for i = 1, activeHeaderCount do
        local h = headerFrames[i]
        if h then
            h:Hide()
            h:ClearAllPoints()
        end
    end
    activeHeaderCount = 0
end

-- Locks the panel's TOPRIGHT corner to its current screen position the first
-- time search is active in a session. Without this, filtering jitters the
-- panel because the default CENTER anchor causes resize-from-center on every
-- keystroke. TOPRIGHT matches the search box's own anchor, so the user's
-- typing target stays still while the panel collapses leftward+downward.
-- One-shot: we don't unlock on clear (re-anchoring then would re-introduce
-- the jitter we're trying to prevent). User can drag to relocate.
local function applySearchAnchorLock()
    if searchAnchorLocked then return end
    if not (BagItemSearchBox and BagItemSearchBox:GetText() ~= "") then return end
    local top, right = panel:GetTop(), panel:GetRight()
    if top and right then
        panel:ClearAllPoints()
        panel:SetPoint("TOPRIGHT", UIParent, "BOTTOMLEFT", right, top)
        searchAnchorLocked = true
    end
end

-- Per-(bagID, slotID, itemID, scope, version) Categorize cache. Mirrors
-- bankPanel's approach: a FramePool's wrappers are not slot-stable across
-- pool:ReleaseAll cycles, so a per-button cache (the legacy main.lua:24-46
-- pattern) would have a low hit rate. The version is bumped on ITEM_MOVED
-- only (genuine drag-to-category-header reassignment); CATEGORIZER_
-- CATEGORIES_UPDATED is deliberately not a bump trigger because async
-- ContinueOnItemLoad callbacks fire it per-item during deposit/withdraw
-- bursts, and treating each as an invalidation creates a storm. The
-- "skip caching when C_Item.GetItemInfo is nil" guard handles
-- still-loading items correctly without a version bump. IsNewItem is
-- folded into the cache key (not a version bump) because it changes
-- per-slot on loot and mouseover, and a version bump would flush the
-- whole bag cache on every new-item transition.
local bagCategorizationVersion = 0
local bagCategoryCache = {}
local function invalidateBagCategorizationVersion()
    bagCategorizationVersion = bagCategorizationVersion + 1
    bagCategoryCache = {}
end
local function categorizeCached(bagID, slotID, info, btn)
    -- isNew is part of the key so a slot that flips new/not-new (loot,
    -- container-open, mail-take, or right-click-clear of the New category)
    -- re-categorizes instead of returning a stale pre-flip category. Query
    -- the categorizer's combined view (its own transition tracker +
    -- C_NewItems.IsNewItem) so we cover acquisition paths Blizzard's flag
    -- skips.
    local isNew = AddonNS.NewItemCategorizer:IsConsideredNew(bagID, slotID, info.itemID) and 1 or 0
    local key = table.concat({
        tostring(bagID),
        tostring(slotID),
        tostring(info.itemID),
        tostring(info.stackCount),
        tostring(info.quality),
        tostring(info.hyperlink),
        tostring(isNew),
        "bag",
        tostring(bagCategorizationVersion),
    }, ":")
    local cached = bagCategoryCache[key]
    if cached ~= nil then
        return cached
    end
    local category = AddonNS.Categories:Categorize(info.itemID, btn)
    if C_Item.GetItemInfo(info.itemID) then
        bagCategoryCache[key] = category
    end
    return category
end

-- Plain right-click on a bag item while a bank is open must DEPOSIT, not use
-- the item. Blizzard drives that distinction through the bankType argument of
-- C_Container.UseContainerItem (ContainerFrame.lua:1442): nil = use/equip, a
-- BankType = deposit. Stock code sources it from BankFrame:GetActiveBankType(),
-- which gates on BankPanel:IsShown() and therefore always returns nil for us
-- (see bankPanel.lua tryInstallHooks) -- so equippable gear was being equipped.
--
-- This runs as a PreClick HOOK, never as a replacement OnClick script.
-- ContainerFrameItemButtonTemplate installs its OnClick from Blizzard XML
-- (ContainerFrame.xml:150, <OnClick method="OnClick"/>). A script installed
-- from XML by Blizzard executes secure; SetScript called from addon code
-- replaces it with an addon closure, and the stock use/equip path then hits
-- ADDON_ACTION_FORBIDDEN on the protected C_Container.UseContainerItem at
-- ContainerFrame.lua:1442. HookScript appends instead of replacing, so
-- Blizzard's handler still runs and still runs secure. Same shape
-- EnhanceQoLBags uses for this feature (BagsCore.lua:288 ->
-- WarbandBank.lua:4433).
--
-- A PreClick hook cannot cancel the OnClick that follows it. After we deposit,
-- Blizzard's OnClick still fires on the same slot -- expected to be a no-op
-- because the slot is empty by then. UNVERIFIED: that depends on the client
-- predicting the move immediately, which is the thing to watch for in game.
-- EnhanceQoLBags ships the same pattern with no suppression of its own.
--
-- The refund popup mirrors ContainerFrame.lua:1437-1439 so depositing a
-- still-refundable item into the warband bank keeps its warning.
local function itemButtonPreClick(self, button)
    if button ~= "RightButton" or IsModifiedClick() then
        return
    end
    local bankType = AddonNS.BankPanel.GetOpenBankType()
    if not bankType then
        return
    end
    local itemLocation = ItemLocation:CreateFromBagAndSlot(self:GetBagID(), self:GetID())
    if BankUtil_IsAccountBankDepositRefundable(itemLocation) then
        StaticPopup_Show("ACCOUNT_BANK_DEPOSIT_NO_REFUND_CONFIRM", nil, nil, {
            itemToDeposit = Item:CreateFromItemGUID(C_Item.GetItemGUID(itemLocation)),
            targetItemLocation = nil,
        })
    else
        C_Container.UseContainerItem(self:GetBagID(), self:GetID(), nil, bankType, false)
    end
end

-- Step 1: acquire a wrapper per bag slot, paint its button, categorize.
-- Wrappers default hidden; the layout step shows the ones it places.
local function acquireAndCategorize()
    pool:ReleaseAll()
    resetState()

    local searchActive = BagItemSearchBox and BagItemSearchBox:GetText() ~= ""

    for bagID = Enum.BagIndex.Backpack, Enum.BagIndex.ReagentBag do
        local numSlots = C_Container.GetContainerNumSlots(bagID) or 0
        for slotID = 1, numSlots do
            -- Empty-slot skip: cache returns nil for empty slots; no wrapper,
            -- paint, categorize, or baseline entry is needed. Hoisting the
            -- fetch above pool:Acquire skips ~all per-slot work for empty
            -- slots in mostly-empty bags. Mirrors bankPanel's pattern.
            local info = AddonNS.ContainerItemInfoCache:Get(bagID, slotID)
            if info then
                local wrapper = pool:Acquire()
                wrapper:SetParent(panel)
                wrapper:Hide()

                local btn = wrapper.button
                btn:SetBagID(bagID)
                btn:SetID(slotID)
                btn:UpdateExtended()
                paintItemButton(btn, bagID, slotID, info)
                btn.MyBagsScope = "bag"
                if not btn.dragHooked then
                    btn:HookScript("OnDragStart", AddonNS.DragAndDrop.itemStartDrag)
                    btn:HookScript("OnDragStop", AddonNS.DragAndDrop.itemStopDrag)
                    btn:HookScript("PreClick", AddonNS.DragAndDrop.itemOnClick)
                    btn:HookScript("PreClick", itemButtonPreClick)
                    btn:HookScript("OnReceiveDrag", AddonNS.DragAndDrop.itemOnReceiveDrag)
                    btn.dragHooked = true
                end

                wrappersByBagSlot[bagID .. ":" .. slotID] = wrapper

                btn._myBagsItemId = info.itemID
                -- info.isFiltered is fresh because the OnEvent handler
                -- invalidates ContainerItemInfoCache on
                -- INVENTORY_SEARCH_UPDATE. Gate on searchActive so an empty
                -- search box never reads a stale flag.
                local isFiltered = searchActive and info.isFiltered
                local category = categorizeCached(bagID, slotID, info, btn)
                btn.ItemCategory = category
                if isFiltered then
                    AddonNS.SearchCategoryBaseline:Add(arrangedItems, category, btn, false, true)
                else
                    AddonNS.SearchCategoryBaseline:Add(arrangedItems, category, btn, true, searchActive)
                end
            end
        end
    end
end

-- Step 2: walk one column's categories and position the wrappers for each
-- placed item. Mirrors main.lua placeItemsInGrid (line 627). Renders text-only
-- category headers (B.5 substage 1); backdrop / hover state / configure-mode
-- controls land in later substages of B.5. Returns the bottom Y of the column
-- for panel-sizing.
local function placeColumn(categoryObjs, columnStartX, isCategoriesConfigMode)
    local itemSize = ITEM_SIZE + AddonNS.Const.ORIGINAL_SPACING
    local currentRow = {}
    local currentRowY = 0
    local rowWithNewCategory = false

    local function flushRow()
        for slot, btn in ipairs(currentRow) do
            local key = btn:GetBagID() .. ":" .. btn:GetID()
            local wrapper = wrappersByBagSlot[key]
            if wrapper then
                wrapper:ClearAllPoints()
                wrapper:SetPoint(
                    "TOPLEFT", panel, "TOPLEFT",
                    columnStartX + (slot - 1) * itemSize,
                    -(PANEL_TOP_BELOW_CHROME + currentRowY)
                )
                wrapper:Show()
            end
        end
        currentRow = {}
        currentRowY = currentRowY + itemSize
        rowWithNewCategory = false
    end

    local function placeHeader(categoryObj, categoryItemsCount, xSlotOffset, widthSlots)
        activeHeaderCount = activeHeaderCount + 1
        local h = ensureHeader(activeHeaderCount)
        h.ItemCategory = categoryObj.category
        h:Show()
        h:ClearAllPoints()
        h:SetPoint(
            "TOPLEFT", panel, "TOPLEFT",
            columnStartX + xSlotOffset * itemSize,
            -(PANEL_TOP_BELOW_CHROME + currentRowY - AddonNS.Const.CATEGORY_HEIGHT)
        )
        h:SetWidth(itemSize * widthSlots)
        h.text:SetText(categoryObj.category:GetDisplayName(categoryItemsCount))
        applyHeaderControlsVisibility(h, isCategoriesConfigMode)
    end

    for i, categoryObj in ipairs(categoryObjs) do
        local items = categoryObj.items or {}
        local categoryItemsCount = categoryObj.itemsCount or #items
        local isCategoryCollapsed = isCollapsed(categoryObj.category, "bag")
        local isHeaderOnly = isCategoryCollapsed or categoryItemsCount == 0
        local categoryRequiresNewLine = isCategoriesConfigMode
            or isHeaderOnly
            or categoryObj.category.separateLine
        local categoryRequiresFullRowWidth = isCategoriesConfigMode or isHeaderOnly
        local requiredNewLine = categoryRequiresNewLine
            or #currentRow == 0
            or (rowWithNewCategory and #currentRow + categoryItemsCount > AddonNS.Const.ITEMS_PER_ROW)
            or not rowWithNewCategory

        if i == 1 then
            currentRowY = currentRowY + AddonNS.Const.CATEGORY_HEIGHT
        elseif requiredNewLine then
            if #currentRow > 0 then
                flushRow()
            end
            currentRowY = currentRowY + AddonNS.Const.CATEGORY_HEIGHT + AddonNS.Const.COLUMN_SPACING
        end

        -- Header width policy (mirrors main.lua:678-693): full row in config
        -- mode or for header-only entries; otherwise the items count, expanded
        -- to the row's right boundary when this category is effectively the
        -- last one on its row (no next, next overflows, next forces a new
        -- line, or next is header-only / separateLine).
        local nextCategoryObj = categoryObjs[i + 1]
        local nextForcesNewLine = true
        if nextCategoryObj then
            local nextItemsCount = nextCategoryObj.itemsCount or #(nextCategoryObj.items or {})
            local nextIsCollapsed = isCollapsed(nextCategoryObj.category, "bag")
            local nextIsHeaderOnly = nextIsCollapsed or nextItemsCount == 0
            nextForcesNewLine = isCategoriesConfigMode
                or nextIsHeaderOnly
                or nextCategoryObj.category.separateLine
                or (#currentRow + categoryItemsCount + nextItemsCount > AddonNS.Const.ITEMS_PER_ROW)
        end

        local widthSlots
        if categoryRequiresFullRowWidth then
            widthSlots = AddonNS.Const.ITEMS_PER_ROW
        elseif nextForcesNewLine then
            widthSlots = AddonNS.Const.ITEMS_PER_ROW - #currentRow
        else
            widthSlots = categoryItemsCount
        end
        widthSlots = math.min(AddonNS.Const.ITEMS_PER_ROW, widthSlots)
        placeHeader(categoryObj, categoryItemsCount, #currentRow, widthSlots)

        rowWithNewCategory = true

        if not isHeaderOnly then
            for j = #items, 1, -1 do
                local item = items[j]
                if item ~= AddonNS.itemButtonPlaceholder then
                    table.insert(currentRow, item)
                    if #currentRow >= AddonNS.Const.ITEMS_PER_ROW then
                        flushRow()
                    end
                end
            end
        end
    end

    if #currentRow > 0 then
        flushRow()
    end

    return currentRowY
end

-- Categorize() can fire CATEGORIZER_CATEGORIES_UPDATED synchronously when
-- item data is cached, via ContinueOnItemLoad in Categorizers/custom.lua:773.
-- That event re-enters refresh, which would wipe our in-progress state mid
-- iteration. The current refresh has all the data it needs to complete; we
-- drop nested calls and let subsequent events trigger fresh refreshes once
-- the cache is stable. See CLAUDE.md "Postmortem: Category layout
-- displacement bug" for the same mechanism's previous bite.
local refreshing = false

local function refresh()
    if refreshing then return end
    refreshing = true

    applySearchAnchorLock()
    applyBagBarLayout()

    -- Tint the edit-mode button: gold when active, white otherwise. Visual
    -- cue that mirrors the legacy's setCogColor behavior in categoriesGUI.lua.
    if panel.editModeButton and panel.editModeButton.Icon then
        if AddonNS.BagViewState:IsCategoriesConfigMode() then
            panel.editModeButton.Icon:SetVertexColor(1, 0.82, 0, 1)
        else
            panel.editModeButton.Icon:SetVertexColor(1, 1, 1, 1)
        end
    end

    -- Show-hidden checkbox: edit-mode-only. Mirrors bankPanel.lua's block.
    if panel.showHiddenCheckbox then
        if AddonNS.BagViewState:IsCategoriesConfigMode() then
            panel.showHiddenCheckbox:SetChecked(AddonNS.BagViewState:ShouldShowScopeDisabledInConfigMode())
            panel.showHiddenCheckbox:Show()
        else
            panel.showHiddenCheckbox:Hide()
        end
    end

    acquireAndCategorize()
    hideAllHeaders()

    local categoryAssignments = AddonNS.Categories:ArrangeCategoriesIntoColumns(arrangedItems, "bag")

    local itemSize = ITEM_SIZE + AddonNS.Const.ORIGINAL_SPACING
    local columnSize = itemSize * AddonNS.Const.ITEMS_PER_ROW + AddonNS.Const.COLUMN_SPACING
    local isCategoriesConfigMode = AddonNS.BagViewState:IsCategoriesConfigMode()

    local maxColumnBottomY = 0
    local rightmostColumnBottomY = 0
    for colIndex, categoryObjs in ipairs(categoryAssignments) do
        local columnStartX = PANEL_PAD_X + (colIndex - 1) * columnSize
        local columnBottom = placeColumn(categoryObjs, columnStartX, isCategoriesConfigMode)
        if columnBottom > maxColumnBottomY then
            maxColumnBottomY = columnBottom
        end
        rightmostColumnBottomY = columnBottom
    end

    -- Configure-mode controls (Add/Export/Import). Stacked under the rightmost
    -- column when config mode is active; advance rightmostColumnBottomY so the
    -- withdraw zone (next block) anchors below them rather than overlapping.
    if isCategoriesConfigMode then
        local effectiveColIndex = math.max(#categoryAssignments - 1, 0)
        local controlX = PANEL_PAD_X + effectiveColIndex * columnSize
        local controlHeight = AddonNS.Const.CATEGORY_HEIGHT
        local controlSpacing = AddonNS.Const.COLUMN_SPACING
        local startY = rightmostColumnBottomY + (rightmostColumnBottomY > 0 and controlSpacing or 0)
        local order = { configControls.add, configControls.export, configControls.import }
        for i, b in ipairs(order) do
            b:ClearAllPoints()
            b:SetPoint(
                "TOPLEFT", panel, "TOPLEFT",
                controlX,
                -(PANEL_TOP_BELOW_CHROME + startY + (i - 1) * (controlHeight + controlSpacing))
            )
            b:SetWidth(itemSize * AddonNS.Const.ITEMS_PER_ROW)
            b:Show()
        end
        local controlsBottom = startY + (controlHeight + controlSpacing) * 2 + controlHeight
        rightmostColumnBottomY = controlsBottom
        if controlsBottom > maxColumnBottomY then
            maxColumnBottomY = controlsBottom
        end
    else
        configControls.add:Hide()
        configControls.export:Hide()
        configControls.import:Hide()
    end

    -- Withdraw zone: gated on the addon-owned bank panel being visible AND
    -- the player having at least one free bag slot. Hidden whenever the bank
    -- isn't open so it doesn't permanently occupy bag-panel real estate.
    local bankShown = AddonNS.NewBankPanel and AddonNS.NewBankPanel:IsShown()
    local hasFreeBagSlot = false
    if bankShown then
        for bagID = Enum.BagIndex.Backpack, Enum.BagIndex.ReagentBag do
            if (C_Container.GetContainerNumFreeSlots(bagID) or 0) > 0 then
                hasFreeBagSlot = true
                break
            end
        end
    end

    if bankShown and hasFreeBagSlot then
        local effectiveColIndex = math.max(#categoryAssignments - 1, 0)
        local zoneX = PANEL_PAD_X + effectiveColIndex * columnSize
        local gap = rightmostColumnBottomY > 0 and AddonNS.Const.COLUMN_SPACING or 0
        withdrawZone:ClearAllPoints()
        withdrawZone:SetPoint(
            "TOPLEFT", panel, "TOPLEFT",
            zoneX,
            -(PANEL_TOP_BELOW_CHROME + rightmostColumnBottomY + gap)
        )
        withdrawZone:SetWidth(itemSize * AddonNS.Const.ITEMS_PER_ROW)
        withdrawZone:SetHeight(AddonNS.Const.CATEGORY_HEIGHT + ITEM_SIZE)
        withdrawZone:Show()

        local zoneBottom = rightmostColumnBottomY + gap + AddonNS.Const.CATEGORY_HEIGHT + ITEM_SIZE
        if zoneBottom > maxColumnBottomY then
            maxColumnBottomY = zoneBottom
        end
    else
        withdrawZone:Hide()
    end

    local numColumns = math.max(#categoryAssignments, 1)
    local panelWidth = PANEL_PAD_X * 2 + numColumns * columnSize - AddonNS.Const.COLUMN_SPACING
    local panelHeight = PANEL_TOP_BELOW_CHROME + maxColumnBottomY + PANEL_PAD_BOTTOM
    panel:SetSize(panelWidth, panelHeight)

    -- Auto-scale: shrink the whole panel via SetScale when natural size
    -- exceeds the viewport. See bankPanel.lua's matching block for the full
    -- rationale -- this mirrors that approach (and FrameParameters.lua's
    -- treatment of the legacy frames) so wide/tall bag inventories don't
    -- spill off-screen.
    local screenHeight = GetScreenHeight() or 0
    local screenWidth = GetScreenWidth() or 0
    if screenHeight > 0 and screenWidth > 0 then
        local SCREEN_PADDING = 48
        local availHeight = screenHeight - SCREEN_PADDING
        local availWidth = screenWidth - SCREEN_PADDING
        local hScale = panelHeight > availHeight and (availHeight / panelHeight) or 1
        local wScale = panelWidth > availWidth and (availWidth / panelWidth) or 1
        local scale = math.min(hScale, wScale, 1)
        if scale < 0.5 then scale = 0.5 end
        panel:SetScale(scale)
    end

    if panel.FreeSlots then
        local capacity = getBagCapacityState()
        panel.FreeSlots:SetText(capacity.items.free .. " free || " .. capacity.reagents.free .. " reagent")
    end

    refreshing = false
end

-- Withdraw drop zone: mirror of bankPanel's deposit zone. Appears below the
-- rightmost column when the addon-owned bank panel is visible AND the player
-- has at least one free bag slot. Cursor-with-item drops here move the item
-- into the first free bag slot via PickupContainerItem; no source-aware logic
-- is needed because the cursor item is just placed wherever the open slot is.
local function buildWithdrawZone(p)
    local zone = CreateFrame("Frame", nil, p)
    zone:Hide()

    local header = zone:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    header:SetPoint("TOPLEFT", zone, "TOPLEFT", 0, 0)
    header:SetPoint("TOPRIGHT", zone, "TOPRIGHT", 0, 0)
    header:SetHeight(AddonNS.Const.CATEGORY_HEIGHT)
    header:SetJustifyH("LEFT")
    header:SetJustifyV("MIDDLE")
    header:SetText("Withdraw")
    zone.header = header

    local slot = CreateFrame("Button", nil, zone, "BackdropTemplate")
    slot:SetSize(ITEM_SIZE, ITEM_SIZE)
    slot:SetPoint("TOPLEFT", zone, "TOPLEFT", 0, -AddonNS.Const.CATEGORY_HEIGHT)
    slot:SetBackdrop({
        bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        edgeSize = 12,
        insets = { left = 3, right = 3, top = 3, bottom = 3 },
    })
    slot:SetBackdropColor(0, 0, 0, 0.7)
    slot:SetBackdropBorderColor(0.5, 0.5, 0.6, 1)
    slot:RegisterForDrag("LeftButton")
    slot:RegisterForClicks("LeftButtonUp")

    local plus = slot:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    plus:SetPoint("CENTER")
    plus:SetText("+")
    plus:SetTextColor(0.6, 0.85, 1, 0.9)

    local hl = slot:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(1, 1, 1, 0.15)

    local function withdrawCursorItem()
        if not CursorHasItem() then return end
        for bagID = Enum.BagIndex.Backpack, Enum.BagIndex.ReagentBag do
            local numSlots = C_Container.GetContainerNumSlots(bagID) or 0
            for slotID = 1, numSlots do
                if not C_Container.GetContainerItemInfo(bagID, slotID) then
                    C_Container.PickupContainerItem(bagID, slotID)
                    return
                end
            end
        end
    end

    slot:SetScript("OnReceiveDrag", withdrawCursorItem)
    slot:SetScript("OnClick", withdrawCursorItem)
    slot:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText("Drop an item here to withdraw it into your bag.")
        GameTooltip:Show()
    end)
    slot:SetScript("OnLeave", function() GameTooltip:Hide() end)

    zone.slot = slot
    return zone
end

-- Configure-mode-only controls: + Add Category / Export Categories / Import
-- Categories. Three full-width buttons stacked at the bottom of the rightmost
-- column, mirroring the legacy layout in main.lua:741-775 (which injects them
-- as fake categoryPositions entries). We don't go through that machinery, so
-- we build dedicated frames here and position them in refresh() once the
-- column layout has settled. Click handlers reuse the existing dialogs and
-- toggle methods on AddonNS.CategoriesGUI -- no logic is reimplemented.
local function ensureConfigControl(p, label, onClick)
    local b = CreateFrame("Button", nil, p, "BackdropTemplate")
    b:SetHeight(AddonNS.Const.CATEGORY_HEIGHT)
    b:SetBackdrop({
        bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        edgeSize = 12,
        insets = { left = 3, right = 3, top = 3, bottom = 3 },
    })
    b:SetBackdropColor(0, 0, 0, 0.45)
    b:SetBackdropBorderColor(0.45, 0.45, 0.55, 1)
    b:RegisterForClicks("LeftButtonUp")
    b:SetScript("OnClick", onClick)

    local hl = b:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(1, 1, 1, 0.10)

    local fs = b:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    fs:SetAllPoints()
    fs:SetJustifyH("CENTER")
    fs:SetJustifyV("MIDDLE")
    fs:SetText(label)
    b.text = fs
    b:Hide()
    return b
end

local function buildConfigControls(p)
    local controls = {}
    controls.add = ensureConfigControl(p, "+ Add Category", function()
        StaticPopup_Show("CREATE_CATEGORY_CONFIRM")
    end)
    controls.export = ensureConfigControl(p, "Export Categories", function()
        AddonNS.CategoriesGUI:ToggleExportFrame()
    end)
    controls.import = ensureConfigControl(p, "Import Categories", function()
        AddonNS.CategoriesGUI:ToggleImportFrame()
    end)
    p.configControls = controls
    return controls
end

-- Edit-mode toggle button (the "gear" affordance). Same UIPanelIconDropdownButtonTemplate
-- the legacy uses in categoriesGUI.lua:313 -- exposes a .Icon child we can
-- tint to indicate active vs inactive state. Left-click flips BagViewState
-- mode; right-click opens the global default-sort-order popover via
-- CategoriesGUI:ToggleSettingsPopover, mirroring the legacy cog's
-- left/right split. BAG_VIEW_MODE_CHANGED fires from SetMode and triggers
-- refresh, which paints the icon and (in placeColumn) re-laysout categories
-- one-per-row in config mode.
local function buildEditModeButton(p)
    local btn = CreateFrame("Button", nil, p, "UIPanelIconDropdownButtonTemplate")
    btn:SetSize(20, 20)
    btn:SetPoint("TOPRIGHT", p, "TOPRIGHT", -12, -28)
    btn:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    btn:SetScript("OnClick", function(self, button)
        if button == "RightButton" then
            AddonNS.CategoriesGUI:ToggleSettingsPopover(self)
            return
        end
        if AddonNS.BagViewState:IsCategoriesConfigMode() then
            AddonNS.BagViewState:SetMode("normal")
        else
            AddonNS.BagViewState:SetMode("categories_config")
        end
    end)
    btn:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText("Left-click: Toggle category edit mode\nRight-click: Settings")
        GameTooltip:AddLine("Drag category headers to reorder them across columns.", 1, 1, 1, true)
        GameTooltip:Show()
    end)
    btn:SetScript("OnLeave", function() GameTooltip:Hide() end)
    p.editModeButton = btn
    return btn
end

-- Show-hidden checkbox: bag-side mirror of bankPanel.lua's buildShowHiddenCheckbox.
-- Visible only in edit mode; checked state mirrors BagViewState so a toggle from
-- one panel reflects in the other.
local function buildShowHiddenCheckbox(p)
    local cb = CreateFrame("CheckButton", nil, p, "ChatConfigCheckButtonTemplate")
    cb:SetSize(30, 30)
    cb:SetHitRectInsets(7, 7, 7, 7)
    -- Mirrors bankPanel's offset: search box anchors at -36 with width 150
    -- (right edge -36, left edge -186); -196 sits ~10px left of the search-
    -- box left edge, giving the same visual gap as bank-side.
    cb:SetPoint("TOPRIGHT", p, "TOPRIGHT", -196, -24)
    if cb.Text then cb.Text:SetText(""); cb.Text:Hide() end
    cb:SetScript("OnClick", function(self)
        AddonNS.BagViewState:SetShowScopeDisabledInConfigMode(self:GetChecked() == true)
    end)
    cb:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText("Show hidden categories")
        GameTooltip:AddLine(
            "Display categories hidden in this scope so you can un-hide them.",
            1, 1, 1, true
        )
        GameTooltip:Show()
    end)
    cb:SetScript("OnLeave", function() GameTooltip:Hide() end)
    cb:Hide()
    p.showHiddenCheckbox = cb
    return cb
end

local function buildBagPanel()
    local p = AddonNS.CreatePanel("MyBagsBagPanel")
    if p.TitleContainer and p.TitleContainer.TitleText then
        p.TitleContainer.TitleText:SetText("MyBags")
    end
    if p.CloseButton then
        p.CloseButton:SetScript("OnClick", function()
            ToggleBackpack()
        end)
    end
    -- The portrait isn't useful here. Hide PortraitContainer and swap the
    -- NineSlice border so the top-left corner uses the plain metal art
    -- (PortraitFrameTemplate's UI-Frame-PortraitMetal-CornerTopLeft includes
    -- a decorative ring around where the portrait would be).
    if p.PortraitContainer then
        p.PortraitContainer:Hide()
    end
    if p.SetBorder then
        p:SetBorder("ButtonFrameTemplateNoPortrait")
    end
    -- Player money display in the bottom-right padding region. SmallMoneyFrame
    -- template handles gold/silver/copper rendering; MoneyFrame_SetType("PLAYER")
    -- subscribes it to PLAYER_MONEY events so it updates live.
    local money = CreateFrame("Frame", "MyBagsBagPanelMoneyFrame", p, "SmallMoneyFrameTemplate")
    MoneyFrame_SetType(money, "PLAYER")
    -- -28 (vs the default -8) clears a 16x16 PanelResizeButton in the
    -- BOTTOMRIGHT corner. The handle itself anchors at (-2, 2); the gap
    -- between handle's left edge (-18) and money frame's right edge (-28)
    -- is 10px of breathing room.
    money:SetPoint("BOTTOMRIGHT", p, "BOTTOMRIGHT", -28, 8)
    p.MoneyFrame = money

    -- Free slot count. Anchored to the left of the money frame so it floats
    -- with it. Updated every refresh by summing GetContainerNumFreeSlots
    -- across the player's bags.
    local freeSlots = p:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    freeSlots:SetPoint("RIGHT", money, "LEFT", -10, 0)
    p.FreeSlots = freeSlots

    return p
end

panel = buildBagPanel()
pool = AddonNS.CreateItemButtonPool(panel, "MyBagsBagItem", ITEM_SIZE)
withdrawZone = buildWithdrawZone(panel)
buildEditModeButton(panel)
buildShowHiddenCheckbox(panel)
configControls = buildConfigControls(panel)

-- Background drop target. backgroundOnReceiveDrag dispatches based on
-- cursor contents: item drops always work (assigns to the column-tail
-- category for the column under cursor X); category drops fire only when
-- isCategoryDragActive is true, which only flips inside config mode (the
-- OnDragStart wrapper on each header gates that). MyBagsScope is read by
-- getScopeFromButton inside the dispatcher, so we tag the panel once.
panel.MyBagsScope = "bag"
panel:SetScript("OnReceiveDrag", AddonNS.DragAndDrop.backgroundOnReceiveDrag)

-- Bump above MEDIUM (action-bar default) so action-bar button labels and
-- keybind hint text don't render on top of the panel. Mirrors bankPanel.
panel:SetFrameStrata("HIGH")

-- Reparent the global search box to our panel so users can type to filter.
-- Blizzard's SetItemSearch (driven by this box's OnTextChanged) updates the
-- per-item isFiltered flag and fires INVENTORY_SEARCH_UPDATE; we refresh on
-- that event rather than OnTextChanged so isFiltered is current when read.
-- Guarded by panel:IsShown() because the search box is invisible while our
-- panel is hidden (a no-op then); the show() path and UpdateSearchBox hook
-- both call this so the reparent always lands while the panel is visible.
local function reparentSearchBoxToPanel()
    if panel:IsShown() and BagItemSearchBox then
        BagItemSearchBox:SetParent(panel)
        BagItemSearchBox:ClearAllPoints()
        BagItemSearchBox:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -36, -28)
        BagItemSearchBox:SetWidth(150)
        BagItemSearchBox:Show()
    end
end

-- Bag-bar visibility toggle. Reparent the 4 character bag slots + reagent
-- bag slot, but keep them collapsed by default behind a +/- button at
-- bottom-left. Rationale:
--   1. Bag swapping is rare; an always-visible bag bar clutters the panel.
--   2. Blizzard's BagsBar runs its own layout pass when the user clicks
--      the base UI's BagBarExpandToggle arrow (or any other layout
--      trigger), which iterates these slots by global name and may
--      anchor/hide them out from under our reparenting. Default-collapsing
--      means that disruption is invisible. When the user clicks +,
--      applyBagBarLayout reparents fresh into our panel, overriding any
--      prior interference. While collapsed, slots are reparented to
--      SneakyFrame so Blizzard's layout passes cannot show them through
--      us (same trick myBagsCore uses for ContainerFrames).
-- MainMenuBarBackpackButton is intentionally left on the main bar so the
-- user keeps that primary affordance there.
local BAG_SLOT_NAMES = {
    "CharacterBag0Slot",
    "CharacterBag1Slot",
    "CharacterBag2Slot",
    "CharacterBag3Slot",
    "CharacterReagentBag0Slot",
}

local BAG_BAR_TOGGLE_X = 8
local BAG_BAR_TOGGLE_SIZE = 20
local BAG_BAR_GAP = 6
local BAG_SLOT_SIZE = 24
local BAG_SLOT_STRIDE = 26
local BAG_SLOT_FIRST_X = BAG_BAR_TOGGLE_X + BAG_BAR_TOGGLE_SIZE + BAG_BAR_GAP

local PLUS_GLYPH = "+"
-- U+2212 MINUS SIGN, written as decimal byte escapes because WoW's Lua 5.1
-- runtime does not recognize \x.. hex escapes (it silently drops the
-- backslash, leaving the literal text "xe2x88x92"). 226/136/146 are the
-- UTF-8 bytes for the same code point. This glyph visually balances "+"
-- where ASCII hyphen "-" is too thin.
local MINUS_GLYPH = "\226\136\146"

local bagBarExpanded = false
local bagBarToggle -- assigned by buildBagBarToggle below

-- Forward-declared as `local applyBagBarLayout` near the top of this file
-- so refresh() (defined earlier) can reference the upvalue. Re-applies on
-- every show()/refresh() so transient drift from BagsBar's layout passes
-- gets corrected -- same pattern we use for reparentSearchBoxToPanel.
function applyBagBarLayout()
    if bagBarExpanded then
        local x = BAG_SLOT_FIRST_X
        for _, name in ipairs(BAG_SLOT_NAMES) do
            local slot = _G[name]
            if slot then
                slot:SetParent(panel)
                slot:ClearAllPoints()
                slot:SetSize(BAG_SLOT_SIZE, BAG_SLOT_SIZE)
                slot:SetPoint("BOTTOMLEFT", panel, "BOTTOMLEFT", x, 6)
                slot:Show()
                x = x + BAG_SLOT_STRIDE
            end
        end
    else
        for _, name in ipairs(BAG_SLOT_NAMES) do
            local slot = _G[name]
            if slot then
                slot:SetParent(AddonNS.SneakyFrame)
            end
        end
    end
end

local function setBagBarExpanded(expanded)
    bagBarExpanded = expanded
    applyBagBarLayout()
    if bagBarToggle and bagBarToggle.icon then
        bagBarToggle.icon:SetText(expanded and MINUS_GLYPH or PLUS_GLYPH)
    end
end

local function buildBagBarToggle(p)
    local b = CreateFrame("Button", nil, p)
    b:SetSize(BAG_BAR_TOGGLE_SIZE, BAG_BAR_TOGGLE_SIZE)
    b:SetPoint("BOTTOMLEFT", p, "BOTTOMLEFT", BAG_BAR_TOGGLE_X, 8)
    b:SetFrameLevel(p:GetFrameLevel() + 5)

    b.icon = b:CreateFontString(nil, "ARTWORK")
    b.icon:SetFont(STANDARD_TEXT_FONT, 20, "OUTLINE")
    b.icon:SetTextColor(1, 0.82, 0, 1)
    b.icon:SetPoint("CENTER", b, "CENTER", 0, 0)
    b.icon:SetText(PLUS_GLYPH)

    b.highlight = b:CreateTexture(nil, "HIGHLIGHT")
    b.highlight:SetAllPoints()
    b.highlight:SetColorTexture(1, 1, 1, 0.18)

    local function showBagBarTooltip(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        if bagBarExpanded then
            GameTooltip:SetText("Hide bag slots")
            GameTooltip:AddLine("Collapse the bag-slot bar.", 1, 1, 1, true)
        else
            GameTooltip:SetText("Show bag slots")
            GameTooltip:AddLine("Expand the bag-slot bar so you can swap or change bags.", 1, 1, 1, true)
        end
        GameTooltip:Show()
    end

    b:SetScript("OnClick", function(self)
        setBagBarExpanded(not bagBarExpanded)
        -- Re-run the tooltip build so the just-flipped state's text shows
        -- without requiring a mouse-leave/re-enter; GameTooltip is a single
        -- global frame and the SetOwner+SetText+Show pipeline overwrites
        -- it in place.
        showBagBarTooltip(self)
    end)
    b:SetScript("OnEnter", showBagBarTooltip)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)

    return b
end

bagBarToggle = buildBagBarToggle(panel)
applyBagBarLayout()

-- Reset state on hide via OnHide rather than the addon's hide() helper:
-- UISpecialFrames Esc-close calls panel:Hide() directly, bypassing hide().
-- Both the bag-bar collapse and the symmetric "exit edit mode if both panels
-- are hidden" check must live here so Esc-close behaves the same as the
-- close button / bag button / hide() helper.
panel:HookScript("OnHide", function()
    setBagBarExpanded(false)
    local bankShown = AddonNS.NewBankPanel and AddonNS.NewBankPanel:IsShown()
    AddonNS.BagViewState:ExitConfigModeIfOtherPanelHidden(bankShown)
    if not bankShown and AddonNS.CategoriesGUI.OnBagsClosed then
        AddonNS.CategoriesGUI:OnBagsClosed()
    end
end)

AddonNS.HideBlizzardBags()
AddonNS.BagPanel = panel

-- UISpecialFrames is WoW's mechanism for "close this frame on Esc and don't
-- propagate Esc to the main menu." Frame is identified by name string, so
-- a future rename of MyBagsBagPanel must update here too.
table.insert(UISpecialFrames, "MyBagsBagPanel")

local function isShown()
    return panel:IsShown()
end

local function show()
    panel:Show()
    reparentSearchBoxToPanel()
    applyBagBarLayout()
    refresh()
end

local function hide()
    -- Edit-mode reset and bag-bar collapse live in the OnHide hook above so
    -- Esc-close (UISpecialFrames -> panel:Hide() bypassing hide()) gets the
    -- same treatment as this path.
    panel:Hide()
end

AddonNS.InstallToggleInterceptors(show, hide, isShown)

-- Coalesce burst event-driven refreshes onto a single RunNextFrame tick.
-- See bankPanel.lua's matching block for full rationale: a single deposit
-- fires 5-6 events, and without coalescing each triggers a synchronous
-- ~50ms refresh. The first burst event schedules a deferred refresh and
-- subsequent events in the same tick are absorbed.
local refreshScheduled = false
local function scheduleRefresh()
    if refreshScheduled then return end
    refreshScheduled = true
    RunNextFrame(function()
        refreshScheduled = false
        if panel:IsShown() then refresh() end
    end)
end

-- Public Refresh API. Mirrors AddonNS.BankPanel's shape so SetNumColumns
-- and other dispatchers can call into either panel without caring whether
-- the refresh runs sync or coalesced; scheduleRefresh's own RunNextFrame
-- closure already gates on panel:IsShown().
AddonNS.BagView = { Refresh = scheduleRefresh }

-- BANKFRAME_OPENED/CLOSED drive withdraw-zone visibility: the zone shows
-- only while the bank is open, so we need a refresh when bank state flips
-- to add or remove the zone (otherwise it'd stay in whatever state it was
-- in when the most recent BAG_UPDATE fired).
local eventFrame = CreateFrame("Frame")
eventFrame:RegisterEvent("BAG_UPDATE")
eventFrame:RegisterEvent("BAG_UPDATE_DELAYED")
eventFrame:RegisterEvent("INVENTORY_SEARCH_UPDATE")
eventFrame:RegisterEvent("BANKFRAME_OPENED")
eventFrame:RegisterEvent("BANKFRAME_CLOSED")
-- ITEM_LOCK_CHANGED covers the slot-unlock transition that ITEM_MOVED's
-- pre-ClearCursor ordering misses. See bankPanel.lua's matching block for
-- the full rationale -- without it, drag-to-recategorize leaves icons
-- greyed until an unrelated BAG_UPDATE eventually repaints.
eventFrame:RegisterEvent("ITEM_LOCK_CHANGED")
eventFrame:SetScript("OnEvent", function(_, event, bagID)
    -- main.lua's AddonNS.Events:BAG_UPDATE handler also invalidates
    -- ContainerItemInfoCache for the bag range, so this block is partly
    -- redundant while main.lua is still loaded. We mirror the invalidation
    -- here anyway because (a) main.lua's handler does NOT cover
    -- ITEM_LOCK_CHANGED or INVENTORY_SEARCH_UPDATE -- and the prefetched-
    -- info pattern above reads isLocked / isFiltered from the cache, so
    -- those events MUST invalidate or icons paint stale; and (b) Stage D
    -- step 6 deletes main.lua, at which point this becomes the sole
    -- invalidation site. Double invalidation in the BAG_UPDATE path is
    -- harmless.
    if event == "BAG_UPDATE" or event == "BAG_UPDATE_DELAYED" then
        if bagID and bagID <= Enum.BagIndex.ReagentBag then
            AddonNS.ContainerItemInfoCache:InvalidateBag(bagID)
        elseif bagID == nil then
            AddonNS.ContainerItemInfoCache:InvalidateAll()
        end
    elseif event == "ITEM_LOCK_CHANGED" then
        if bagID then
            AddonNS.ContainerItemInfoCache:InvalidateBag(bagID)
        end
    elseif event == "INVENTORY_SEARCH_UPDATE" then
        AddonNS.ContainerItemInfoCache:InvalidateAll()
    end
    scheduleRefresh()
end)

-- Blizzard's ContainerFrameMixin:UpdateSearchBox unconditionally reparents
-- BagItemSearchBox to its container (ContainerFrame.lua:969-986). It fires
-- on bag updates / layout passes and would otherwise silently undo our
-- reparent. Hook the two containers that can claim it (combined view +
-- backpack). hooksecurefunc on the mixin itself wouldn't work -- Mixin()
-- copies function references onto instances, so the instance methods are
-- already separate from the mixin slot.
reparentSearchBoxToPanel()

if ContainerFrameCombinedBags and ContainerFrameCombinedBags.UpdateSearchBox then
    hooksecurefunc(ContainerFrameCombinedBags, "UpdateSearchBox", reparentSearchBoxToPanel)
end
local backpackFrame = _G.ContainerFrame1
if backpackFrame and backpackFrame.UpdateSearchBox then
    hooksecurefunc(backpackFrame, "UpdateSearchBox", reparentSearchBoxToPanel)
end

-- Custom events: refresh whenever categorization, collapse state, or layout
-- assignments change. The existing iterator in main.lua subscribes to the
-- same events for the (now-hidden) ContainerFrameCombinedBags; we duplicate
-- here so the addon panel stays in sync. Stage D removes the duplicate.
local Events = AddonNS.Const.Events
-- Bump the Categorize cache version on ITEM_MOVED (drag-to-header
-- reassignment) and CATEGORY_RULES_CHANGED (e.g. right-click "New" to
-- clear). See bankPanel.lua's matching registration for why we
-- deliberately do NOT bump on CATEGORIZER_CATEGORIES_UPDATED -- that
-- event is also fired by async ContinueOnItemLoad callbacks and would
-- create a per-load storm of cache flushes during deposit bursts.
AddonNS.Events:RegisterCustomEvent(Events.ITEM_MOVED, invalidateBagCategorizationVersion)
AddonNS.Events:RegisterCustomEvent(Events.CATEGORY_RULES_CHANGED, invalidateBagCategorizationVersion)
AddonNS.Events:RegisterCustomEvent(Events.CATEGORIZER_CATEGORIES_UPDATED, scheduleRefresh)
AddonNS.Events:RegisterCustomEvent(Events.COLLAPSED_CHANGED, scheduleRefresh)
-- ITEM_MOVED (not ITEM_CATEGORY_CHANGED) is what triggerItemMoved emits in
-- dragndrop.lua:160 when an item is dropped onto a category header --
-- ITEM_CATEGORY_CHANGED is defined in init.lua but never fired anywhere.
-- The legacy bag chrome refreshes via QueueContainerUpdateItemLayout but
-- our addon-owned panel needs its own subscription to ITEM_MOVED to
-- relayout under the new category assignment.
AddonNS.Events:RegisterCustomEvent(Events.ITEM_MOVED, scheduleRefresh)
AddonNS.Events:RegisterCustomEvent(Events.CATEGORY_MOVED, scheduleRefresh)
AddonNS.Events:RegisterCustomEvent(Events.CATEGORY_MOVED_TO_COLUMN, scheduleRefresh)
AddonNS.Events:RegisterCustomEvent(Events.BAG_VIEW_MODE_CHANGED, scheduleRefresh)
AddonNS.Events:RegisterCustomEvent(Events.SCOPE_DISABLED_CONFIG_VISIBILITY_CHANGED, scheduleRefresh)

-- Column-resize handle. Anchored at BOTTOMRIGHT with no rotation so the
-- arrow points down-right and the cursor drags the panel's right edge:
-- drag right grows, drag left shrinks. previewArea covers just the items
-- region so the column-overlay highlights don't bleed onto the title bar
-- or bottom-row chrome.
local previewArea = CreateFrame("Frame", nil, panel)
previewArea:SetPoint("TOPLEFT", panel, "TOPLEFT", PANEL_PAD_X, -PANEL_TOP_BELOW_CHROME)
previewArea:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT", -PANEL_PAD_X, PANEL_PAD_BOTTOM)

local function getBagColumnPixelWidth()
    local itemSize = ITEM_SIZE + AddonNS.Const.ORIGINAL_SPACING
    return itemSize * AddonNS.Const.ITEMS_PER_ROW + AddonNS.Const.COLUMN_SPACING
end

local bagResizeController = AddonNS.ResizeHandle:Create({
    parentFrame = panel,
    previewParent = previewArea,
    anchor = {
        point = "BOTTOMRIGHT",
        relativeTo = panel,
        relativePoint = "BOTTOMRIGHT",
        x = -2,
        y = 2,
    },
    GetColumnPixelWidth = getBagColumnPixelWidth,
    GetCurrentColumns = function()
        return AddonNS.CategoryStore:GetColumnCount("bag")
    end,
    GetWidth = function() return panel:GetWidth() end,
    GetHeight = function() return panel:GetHeight() end,
    SetWidth = function(width) panel:SetWidth(width) end,
    SetHeight = function(height) panel:SetHeight(height) end,
    CalculateDesiredWidth = function(startWidth, deltaX)
        return startWidth + deltaX
    end,
    ApplyTargetColumns = function(target)
        AddonNS:SetNumColumns(target, "bag")
    end,
    OnCancel = function()
        AddonNS.BagView:Refresh()
    end,
    ShouldShow = function()
        return panel:IsShown() and not InCombatLockdown()
    end,
    IsDisabled = InCombatLockdown,
})

local function refreshBagResizeHandle()
    bagResizeController:Refresh()
end

panel:HookScript("OnShow", refreshBagResizeHandle)
panel:HookScript("OnHide", function()
    bagResizeController:Stop()
    refreshBagResizeHandle()
end)

AddonNS.Events:RegisterCustomEvent(Events.BAG_VIEW_MODE_CHANGED, refreshBagResizeHandle)
AddonNS.Events:RegisterEvent("PLAYER_REGEN_DISABLED", function()
    bagResizeController:Stop()
    refreshBagResizeHandle()
end)
AddonNS.Events:RegisterEvent("PLAYER_REGEN_ENABLED", refreshBagResizeHandle)

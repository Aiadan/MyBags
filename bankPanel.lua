local addonName, AddonNS = ...

-- Stage C.2: addon-owned bank panel with categorized layout.
-- Mirrors bagView.lua's architecture: items are categorized via the existing
-- categorizer pipeline, grouped into columns via
-- Categories:ArrangeCategoriesIntoColumns, and placed in a per-column grid
-- with text-only category headers. Switching scopes (Character / Warband) in
-- the legacy bank propagates here via a SetBankType hook. Search, drag-drop,
-- and configure-mode controls land in C.3-C.4.

local ITEM_SIZE = 37
local PANEL_PAD_X = 12
local PANEL_TOP_BELOW_CHROME = 50
local PANEL_PAD_BOTTOM = 36

-- Bottom-row chrome layout. The bottom of the panel hosts five horizontally
-- adjacent elements: capacity label + purchase button (left), AutoDepositFrame
-- (DepositButton + IncludeReagentsCheckbox, middle), and MoneyFrame (right).
-- Each element has a fixed width Blizzard's templates / our anchors enforce.
-- We keep them side-by-side, never overlapping; refresh() bumps panelWidth up
-- to BOTTOM_ROW_MIN_WIDTH(activeBankType) when the natural content width
-- would be too narrow to fit them.
local CAPACITY_LABEL_WIDTH = 50
local CAPACITY_LABEL_X = 28 -- panel-relative left edge of the capacity label
local CAPACITY_PURCHASE_GAP = 4
local PURCHASE_BUTTON_WIDTH = 20
local CAPACITY_DEPOSIT_GAP = 8
local DEPOSIT_BUTTON_WIDTH = 256
local DEPOSIT_CHECKBOX_GAP = 10
-- IncludeReagentsCheckbox is a 24x23 frame; we hide its inline label (180px)
-- and replace it with a hover tooltip in reparentAutoDepositFrame. The 8px
-- slack is for visual breathing room between elements.
local CHECKBOX_AREA_WIDTH = 32
local CHECKBOX_MONEY_GAP = 8
-- Reserves space for the BOTTOMRIGHT-anchored 16x16 PanelResizeButton plus
-- a small visual gutter. The handle itself is at (-2, 2); leaving 28px of
-- right pad keeps the money frame's right edge ~10px clear of the handle's
-- left edge.
local BOTTOM_RIGHT_PAD = 28
local MONEY_FRAME_PLAYER_WIDTH = 180
local MONEY_FRAME_WARBAND_WIDTH = 394

-- Where AutoDepositFrame's BOTTOMLEFT anchor lands in panel-coords -- past
-- the capacity area so the DepositButton never sits behind capacity.
local DEPOSIT_FRAME_LEFT_X = CAPACITY_LABEL_X + CAPACITY_LABEL_WIDTH
    + CAPACITY_PURCHASE_GAP + PURCHASE_BUTTON_WIDTH + CAPACITY_DEPOSIT_GAP

local function bottomRowMinWidth(activeBankType)
    local moneyWidth = (activeBankType == Enum.BankType.Account)
        and MONEY_FRAME_WARBAND_WIDTH or MONEY_FRAME_PLAYER_WIDTH
    return DEPOSIT_FRAME_LEFT_X
        + DEPOSIT_BUTTON_WIDTH
        + DEPOSIT_CHECKBOX_GAP
        + CHECKBOX_AREA_WIDTH
        + CHECKBOX_MONEY_GAP
        + moneyWidth
        + BOTTOM_RIGHT_PAD
end

local isCollapsed = AddonNS.Collapsed.isCollapsed

local function getBankCapacityState(bankTabIds)
    local totalSlots = 0
    local takenSlots = 0
    for index = 1, #(bankTabIds or {}) do
        local tabID = bankTabIds[index]
        local slotCount = C_Container.GetContainerNumSlots(tabID)
        totalSlots = totalSlots + slotCount
        for slotID = 1, slotCount do
            local info = C_Container.GetContainerItemInfo(tabID, slotID)
            if info then
                takenSlots = takenSlots + 1
            end
        end
    end

    return {
        taken = takenSlots,
        free = totalSlots - takenSlots,
        total = totalSlots,
    }
end

local panel
local pool
local configControls

-- Persistent state across refreshes. Cleared at the start of each refresh.
-- arrangedItems is the categorize-time accumulator passed to
-- ArrangeCategoriesIntoColumns; wrappersByBagSlot lets placeColumn map each
-- placed item button back to its pool wrapper for positioning.
local arrangedItems = {}
local wrappersByBagSlot = {}
local headerFrames = {}
local activeHeaderCount = 0
local searchAnchorLocked = false
local depositZone

-- Per-button paint pipeline. Same as bagView.lua's paintItemButton; the
-- shared portion will be extracted to myBagsCore.lua in Stage D once both
-- panels stabilize. ContainerFrameItemButtonTemplate's hidden="true" still
-- requires the trailing btn:Show().
--
-- prefetchedInfo: optional, bypasses the C_Container.GetContainerItemInfo
-- call when the caller already has the info from ContainerItemInfoCache.
-- Saves ~0.04ms per slot in the dense-bank case (172 slots -> ~7ms per
-- refresh). Caller is responsible for invalidating the cache on events
-- that change isLocked (ITEM_LOCK_CHANGED) and isFiltered
-- (INVENTORY_SEARCH_UPDATE) -- see the OnEvent handler below.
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
    btn:Show()
end

-- Clears arrangedItems and wrappersByBagSlot in place (preserves identity).
local function resetState()
    for k in pairs(arrangedItems) do arrangedItems[k] = nil end
    for k in pairs(wrappersByBagSlot) do wrappersByBagSlot[k] = nil end
end

-- See bagView.lua's matching helper. Same factory, duplicated for the
-- same reason placeColumn / paintItemButton are duplicated (Stage D
-- extraction lift).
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

local CATEGORY_VISIBLE_TEXTURE = "Interface\\FriendsFrame\\StatusIcon-Online"
local CATEGORY_HIDDEN_TEXTURE = "Interface\\FriendsFrame\\StatusIcon-Offline"

local function getScopeVisibilityLabel(scope)
    if scope == "bank-account" then return "Warbank" end
    return "Bank"
end

-- Lazily creates a category-header frame at slot i in headerFrames.
-- MyBagsScope is set per refresh in placeColumn, not here, because one panel
-- hosts two scopes (Character / Warband) so the header pool can't be tagged
-- once at construction. Edit/duplicate/delete + scopeVisibility (eye) buttons
-- are wired here once per pooled header; visibility is updated per refresh
-- in applyHeaderControlsVisibility.
local function ensureHeader(i)
    local h = headerFrames[i]
    if not h then
        h = CreateFrame("Frame", nil, panel)
        h:SetHeight(AddonNS.Const.CATEGORY_HEIGHT)
        h:EnableMouse(true)
        h:SetScript("OnMouseUp", AddonNS.DragAndDrop.categoryOnMouseUp)
        h:SetScript("OnReceiveDrag", AddonNS.DragAndDrop.categoryOnReceiveDrag)
        -- Category drag start, gated on configure mode. OnDragStop only
        -- hides the visual hint; see bagView's matching block for why we
        -- never call cleanUp from OnDragStop.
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

        -- Per-category controls. Right-to-left: delete, duplicate, edit,
        -- scopeVisibility (the eye -- bank panel only, per user spec).
        h.deleteButton = buildIconButton(h, "common-icon-delete", nil, nil, nil)
        h.duplicateButton = buildIconButton(
            h, nil,
            "Interface\\AddOns\\MyBags\\textures\\icon-duplicate",
            { 1, 0.85, 0.2, 1 },
            h.deleteButton
        )
        h.editButton = buildIconButton(h, "GM-icon-settings", nil, { 1, 0.85, 0.2, 1 }, h.duplicateButton)
        -- See bagView's matching block: GM-icon-settings has internal
        -- padding so the cog needs to overflow its 16x16 hit-rect to look
        -- the same size as the other icons.
        h.editButton.Icon:ClearAllPoints()
        h.editButton.Icon:SetPoint("TOPLEFT", h.editButton, "TOPLEFT", -4, 4)
        h.editButton.Icon:SetPoint("BOTTOMRIGHT", h.editButton, "BOTTOMRIGHT", 4, -4)
        h.editButton.Highlight:ClearAllPoints()
        h.editButton.Highlight:SetPoint("TOPLEFT", h.editButton, "TOPLEFT", -2, 2)
        h.editButton.Highlight:SetPoint("BOTTOMRIGHT", h.editButton, "BOTTOMRIGHT", 2, -2)

        h.scopeVisibilityButton = buildIconButton(h, nil, CATEGORY_VISIBLE_TEXTURE, nil, h.editButton)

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

        h.scopeVisibilityButton:SetScript("OnEnter", function(self)
            local parent = self:GetParent()
            local category = parent.ItemCategory
            local scope = parent.MyBagsScope or "bank-character"
            if not category then return end
            local scopeLabel = getScopeVisibilityLabel(scope)
            local visible = AddonNS.CustomCategories:IsVisibleInScope(category, scope)
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            if visible then
                GameTooltip:SetText("Visible in " .. scopeLabel)
            else
                GameTooltip:SetText("Hidden in " .. scopeLabel)
            end
            GameTooltip:AddLine(
                "When hidden, this category is not considered for categorization or display in " .. scopeLabel .. ".",
                1, 1, 1, true
            )
            GameTooltip:Show()
        end)
        h.scopeVisibilityButton:SetScript("OnLeave", function() GameTooltip:Hide() end)
        h.scopeVisibilityButton:SetScript("OnClick", function(self)
            local parent = self:GetParent()
            local category = parent.ItemCategory
            local scope = parent.MyBagsScope or "bank-character"
            if not category then return end
            local visible = AddonNS.CustomCategories:IsVisibleInScope(category, scope)
            AddonNS.CustomCategories:SetVisibleInScope(category, scope, not visible)
        end)

        headerFrames[i] = h
    end
    return h
end

-- Per-refresh visibility update for the per-category icon buttons. Custom
-- categories show edit + scopeVisibility; non-protected customs additionally
-- show duplicate + delete (matches gui.lua:1004-1013 gating). The header
-- text right-anchor moves to the leftmost visible button so labels can't
-- overrun the icons. The scopeVisibility eye paints visible/hidden art per
-- the active scope on every refresh.
local function applyHeaderControlsVisibility(h, isCategoriesConfigMode, scope)
    local category = h.ItemCategory
    local customCategories = AddonNS.CustomCategories:GetCategories()
    local isCustom = category and customCategories[category:GetId()] ~= nil
    local canEdit = isCategoriesConfigMode and isCustom
    local canDelete = canEdit and not category:IsProtected()
    local canScopeVisibility = canEdit

    h.editButton:SetShown(canEdit)
    h.duplicateButton:SetShown(canDelete)
    h.deleteButton:SetShown(canDelete)
    h.scopeVisibilityButton:SetShown(canScopeVisibility)

    if canScopeVisibility then
        local visible = AddonNS.CustomCategories:IsVisibleInScope(category, scope)
        local tex = visible and CATEGORY_VISIBLE_TEXTURE or CATEGORY_HIDDEN_TEXTURE
        h.scopeVisibilityButton.Icon:SetTexture(tex)
        h.scopeVisibilityButton.Highlight:SetTexture(tex)
    end

    h.text:ClearAllPoints()
    h.text:SetPoint("TOPLEFT", h, "TOPLEFT", 0, 0)
    h.text:SetPoint("BOTTOM", h, "BOTTOM", 0, 0)
    local leftmost
    if h.scopeVisibilityButton:IsShown() then leftmost = h.scopeVisibilityButton
    elseif h.editButton:IsShown() then leftmost = h.editButton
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

-- Build the bank-tab bagID lists once. nil entries are skipped (game version
-- might not define all enum slots), and unowned tabs report 0 slots from
-- GetContainerNumSlots so they naturally render nothing.
local CHARACTER_TABS = {}
local ACCOUNT_TABS = {}
for i = 1, 6 do
    local id = Enum.BagIndex["CharacterBankTab_" .. i]
    if id then table.insert(CHARACTER_TABS, id) end
end
for i = 1, 5 do
    local id = Enum.BagIndex["AccountBankTab_" .. i]
    if id then table.insert(ACCOUNT_TABS, id) end
end

-- Scope helpers. We have to read BankPanel:GetActiveBankType directly rather
-- than going through BankFrame:GetActiveBankType -- the latter (BankFrame.lua:68)
-- gates on BankPanel:IsShown(), and with BankFrame reparented to SneakyFrame
-- by HideBlizzardBank, BankPanel inherits invisibility, so the BankFrame helper
-- always returns nil. That made every refresh fall through to Character,
-- producing the "Warband tab is selected but Character slots render" bug.
-- BankPanel:GetActiveBankType reads BankPanel.bankType directly, which our
-- scope tab clicks set via BankPanel:SetBankType regardless of visibility.
-- Fallback to Character covers the pre-first-SetBankType window.
local function getActiveBankType()
    if BankPanel and BankPanel.GetActiveBankType then
        return BankPanel:GetActiveBankType() or Enum.BankType.Character
    end
    return Enum.BankType.Character
end

local function tabsForBankType(bankType)
    if bankType == Enum.BankType.Account then return ACCOUNT_TABS end
    return CHARACTER_TABS
end

local function titleForBankType(bankType)
    return bankType == Enum.BankType.Account and "MyBags Warband Bank" or "MyBags Bank"
end

-- Pulls the purchased bank tab IDs for the given bank type. Mirrors
-- bankView.lua's getPurchasedTabIdsForActiveType but reads directly from
-- C_Bank rather than from a panel cache, since our panel doesn't carry
-- BankPanel's purchasedBankTabData field.
local function getPurchasedTabIds(activeBankType)
    local tabData = C_Bank.FetchPurchasedBankTabData(activeBankType) or {}
    local tabIds = {}
    for index = 1, #tabData do
        local id = tabData[index] and tabData[index].ID
        if type(id) == "number" and id > 0 then
            table.insert(tabIds, id)
        end
    end
    return tabIds
end

-- Locks the panel's TOPRIGHT corner to its current screen position the first
-- time search is active in a session. Same rationale as bagView: search
-- shrinks the panel and the default CENTER anchor causes resize-from-center
-- jitter on every keystroke. TOPRIGHT matches BankItemSearchBox's own anchor
-- inside the panel, so the user's typing target stays still while the panel
-- collapses leftward+downward. One-shot per session; clearing search keeps
-- the lock so the panel doesn't snap back mid-typing.
local function applySearchAnchorLock()
    if searchAnchorLocked then return end
    if not (BankItemSearchBox and BankItemSearchBox:GetText() ~= "") then return end
    local top, right = panel:GetTop(), panel:GetRight()
    if top and right then
        panel:ClearAllPoints()
        panel:SetPoint("TOPRIGHT", UIParent, "BOTTOMLEFT", right, top)
        searchAnchorLocked = true
    end
end

-- Per-(bagID, slotID, itemID, scope, version) Categorize cache. Stored in
-- a module-level table; the bag side at main.lua:24-46 stores per-button
-- because Blizzard's bag buttons are slot-stable, but we use a FramePool
-- whose wrappers are not slot-stable across pool:ReleaseAll cycles, so a
-- per-button cache would have a low hit rate. The version is bumped on
-- ITEM_MOVED (genuine drag-to-category-header reassignment); we drop the
-- table on each bump rather than keeping stale-version keys, since items
-- rotate through slots over a session and the table would grow unbounded
-- otherwise. CATEGORIZER_CATEGORIES_UPDATED deliberately does NOT bump --
-- see the registration block below for why.
local bankCategorizationVersion = 0
local bankCategoryCache = {}
local function invalidateBankCategorizationVersion()
    bankCategorizationVersion = bankCategorizationVersion + 1
    bankCategoryCache = {}
end
local function categorizeCached(bagID, slotID, info, btn, scopeLabel)
    local key = table.concat({
        tostring(bagID),
        tostring(slotID),
        tostring(info.itemID),
        tostring(info.stackCount),
        tostring(info.quality),
        tostring(info.hyperlink),
        scopeLabel,
        tostring(bankCategorizationVersion),
    }, ":")
    local cached = bankCategoryCache[key]
    if cached ~= nil then
        return cached
    end
    local category = AddonNS.Categories:Categorize(info.itemID, btn)
    -- Only cache once the item's info has finished loading on the client.
    -- C_Item.GetItemInfo returns nil while a load is pending. Until it
    -- resolves, the categorizer's result is "provisional" -- custom.lua
    -- :766-777 fell through to non-query categorizers because it couldn't
    -- evaluate query attributes without item info. Caching that
    -- provisional answer would lock the item into the wrong category
    -- until bagID/slotID/itemID changes (rarely, for an item that's just
    -- sitting there). Skipping the write means we recompute this one
    -- item every refresh until its info loads, but already-loaded items
    -- stay cached. Cost: ~0.2ms x N-still-loading per refresh instead
    -- of ~0.2ms x N-total. ContinueOnItemLoad in custom.lua:771 ensures
    -- "info loaded" eventually triggers a refresh that hits this path
    -- with C_Item.GetItemInfo non-nil and finally caches the result.
    if C_Item.GetItemInfo(info.itemID) then
        bankCategoryCache[key] = category
    end
    return category
end

-- Step 1: walk every slot in every tab of the active scope, paint each
-- wrapper's button, classify via Categories:Categorize, and accumulate into
-- arrangedItems. Wrappers default-hidden; placeColumn reveals only the ones
-- it lands. Empty slots have no info -> skipped, stay hidden (same as
-- bagView's pattern). Search wiring mirrors bagView: BankItemSearchBox text
-- is mirrored across BagItemSearchBox/GuildItemSearchBox by Blizzard's
-- BagSearch_OnTextChanged and runs through C_Container.SetItemSearch, which
-- sets info.isFiltered on every container slot (bag tabs and bank tabs).
local function acquireAndCategorize(scopeLabel, tabs)
    pool:ReleaseAll()
    resetState()

    local searchActive = BankItemSearchBox and BankItemSearchBox:GetText() ~= ""

    for _, bagID in ipairs(tabs) do
        local numSlots = C_Container.GetContainerNumSlots(bagID) or 0
        for slotID = 1, numSlots do
            -- Empty-slot skip: the cache returns nil for empty slots, and an
            -- empty slot needs no wrapper, no paint, no categorize, no
            -- baseline entry. Hoisting the cache fetch above pool:Acquire
            -- means a sparsely-filled bank (typical: ~5% fill on character
            -- bank) skips ~95% of the per-slot work. The previous wrapper
            -- for this slot (if any) was already hidden by pool:ReleaseAll
            -- at the top of acquireAndCategorize, so nothing leaks visually.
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
                -- MyBagsScope must be set BEFORE Categorize -- the
                -- categorizer pipeline reads it via scopeFromItemButton in
                -- categories.lua to pick scope-specific custom-category
                -- visibility.
                btn.MyBagsScope = scopeLabel
                -- Hook drag scripts once per button (they survive pool
                -- reuse). HookScript stacks AFTER
                -- ContainerFrameItemButtonTemplate's secure scripts so
                -- Blizzard's bag-slot-to-bag-slot move keeps working; our
                -- hooks add the cross-category cases. dragHooked guards
                -- against re-stacking on every refresh -- HookScript is
                -- additive, not replacing.
                if not btn.dragHooked then
                    btn:HookScript("OnDragStart", AddonNS.DragAndDrop.itemStartDrag)
                    btn:HookScript("OnDragStop", AddonNS.DragAndDrop.itemStopDrag)
                    btn:HookScript("PreClick", AddonNS.DragAndDrop.itemOnClick)
                    btn:HookScript("OnReceiveDrag", AddonNS.DragAndDrop.itemOnReceiveDrag)
                    btn.dragHooked = true
                end

                wrappersByBagSlot[bagID .. ":" .. slotID] = wrapper

                -- _myBagsItemId is the cached id ItemsOrder:Sort and
                -- SortOrder:SortItemButtons key off of (sortOrder.lua:170).
                -- Without it, the per-item query payload lookup returns nil
                -- for every button, the comparator branch never fires, and
                -- table.sort silently no-ops -- which is why category sort
                -- expressions appear broken on the addon-owned panels.
                btn._myBagsItemId = info.itemID
                -- info.isFiltered is fresh because the OnEvent handler
                -- invalidates ContainerItemInfoCache on
                -- INVENTORY_SEARCH_UPDATE (and on ITEM_LOCK_CHANGED for
                -- isLocked). When searchActive is false, isFiltered is
                -- identically false on every slot.
                local isFiltered = searchActive and info.isFiltered
                local category = categorizeCached(bagID, slotID, info, btn, scopeLabel)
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
-- placed item. Direct port of bagView.placeColumn parameterized on scopeLabel
-- (so isCollapsed and the header's MyBagsScope use the active bank scope).
-- Returns the bottom Y of the column for panel-sizing.
local function placeColumn(categoryObjs, columnStartX, isCategoriesConfigMode, scopeLabel)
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
        h.MyBagsScope = scopeLabel
        h:Show()
        h:ClearAllPoints()
        h:SetPoint(
            "TOPLEFT", panel, "TOPLEFT",
            columnStartX + xSlotOffset * itemSize,
            -(PANEL_TOP_BELOW_CHROME + currentRowY - AddonNS.Const.CATEGORY_HEIGHT)
        )
        h:SetWidth(itemSize * widthSlots)
        h.text:SetText(categoryObj.category:GetDisplayName(categoryItemsCount))
        applyHeaderControlsVisibility(h, isCategoriesConfigMode, scopeLabel)
    end

    for i, categoryObj in ipairs(categoryObjs) do
        local items = categoryObj.items or {}
        local categoryItemsCount = categoryObj.itemsCount or #items
        local isCategoryCollapsed = isCollapsed(categoryObj.category, scopeLabel)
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

        -- See bagView.lua's matching block for the width policy rationale --
        -- this is the bank-panel mirror, scope-aware via scopeLabel.
        local nextCategoryObj = categoryObjs[i + 1]
        local nextForcesNewLine = true
        if nextCategoryObj then
            local nextItemsCount = nextCategoryObj.itemsCount or #(nextCategoryObj.items or {})
            local nextIsCollapsed = isCollapsed(nextCategoryObj.category, scopeLabel)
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

-- Forward declarations so refresh() can call these; the function bodies are
-- defined below alongside the BankPanel hook installation.
local reparentAutoDepositFrame
local reparentMoneyFrame

-- Same re-entry guard as bagView: Categorize() can synchronously fire
-- CATEGORIZER_CATEGORIES_UPDATED via ContinueOnItemLoad in custom.lua, which
-- would re-enter refresh and wipe arrangedItems mid-iteration. Drop nested
-- calls; subsequent events trigger fresh refreshes.
local refreshing = false

local function refresh()
    if refreshing then return end
    refreshing = true

    applySearchAnchorLock()

    local activeBankType = getActiveBankType()
    local tabs = tabsForBankType(activeBankType)
    local scopeLabel = (activeBankType == Enum.BankType.Account) and "bank-account" or "bank-character"
    -- Tag the panel itself so backgroundOnReceiveDrag (registered at panel
    -- construction below) routes drops through the active scope's
    -- categorizer. Updated each refresh because scope flips on Bank/Warband
    -- tab clicks and our SetBankType hook reruns refresh on each change.
    panel.MyBagsScope = scopeLabel

    -- Tint edit-mode button: gold when config mode is active, white otherwise.
    if panel.editModeButton and panel.editModeButton.Icon then
        if AddonNS.BagViewState:IsCategoriesConfigMode() then
            panel.editModeButton.Icon:SetVertexColor(1, 0.82, 0, 1)
        else
            panel.editModeButton.Icon:SetVertexColor(1, 1, 1, 1)
        end
    end

    -- Show-hidden checkbox: visible only in edit mode; checked state mirrors
    -- BagViewState so a toggle from the bag panel reflects here too.
    if panel.showHiddenCheckbox then
        if AddonNS.BagViewState:IsCategoriesConfigMode() then
            panel.showHiddenCheckbox:SetChecked(AddonNS.BagViewState:ShouldShowScopeDisabledInConfigMode())
            panel.showHiddenCheckbox:Show()
        else
            panel.showHiddenCheckbox:Hide()
        end
    end

    if panel.TitleContainer and panel.TitleContainer.TitleText then
        panel.TitleContainer.TitleText:SetText(titleForBankType(activeBankType))
    end

    if panel.scopeTabs then
        -- Hide tabs whose bank type the current banker doesn't grant access
        -- to. C_Bank.CanUseBank reflects per-interaction permission: warband-
        -- only bankers return false for Character, character-only bankers
        -- (theoretically) return false for Account. Re-anchor visible tabs
        -- flush so a hidden first tab doesn't leave a gap.
        local prevVisible
        for _, t in ipairs(panel.scopeTabs) do
            local usable = (not C_Bank.CanUseBank) or C_Bank.CanUseBank(t.bankType)
            t:SetShown(usable)
            if usable then
                t:ClearAllPoints()
                if not prevVisible then
                    t:SetPoint("TOPLEFT", panel, "BOTTOMLEFT", 11, 2)
                else
                    t:SetPoint("TOPLEFT", prevVisible, "TOPRIGHT", 1, 0)
                end
                if t.bankType == activeBankType then
                    PanelTemplates_SelectTab(t)
                else
                    PanelTemplates_DeselectTab(t)
                end
                prevVisible = t
            end
        end
    end

    -- Capacity label + purchase-tab visibility. CanPurchaseBankTab returns
    -- false once the player owns the max tabs OR doesn't have permission;
    -- HasMaxBankTabs is the explicit "no more tabs to buy" check. We require
    -- both to gate the +.
    local tabIds = getPurchasedTabIds(activeBankType)
    local capacityState = getBankCapacityState(tabIds)
    if panel.capacityOverlay and panel.capacityOverlay.label then
        panel.capacityOverlay.label:SetText(string.format("%d/%d", capacityState.taken, capacityState.total))
    end
    if panel.purchaseTabButton then
        panel.purchaseTabButton.bankType = activeBankType
        local canBuy = C_Bank.CanPurchaseBankTab and C_Bank.CanPurchaseBankTab(activeBankType)
        local atMax = C_Bank.HasMaxBankTabs and C_Bank.HasMaxBankTabs(activeBankType)
        panel.purchaseTabButton:SetShown(canBuy and not atMax)
    end

    reparentAutoDepositFrame()
    reparentMoneyFrame(activeBankType)

    acquireAndCategorize(scopeLabel, tabs)
    hideAllHeaders()

    local categoryAssignments = AddonNS.Categories:ArrangeCategoriesIntoColumns(arrangedItems, scopeLabel)

    local itemSize = ITEM_SIZE + AddonNS.Const.ORIGINAL_SPACING
    local columnSize = itemSize * AddonNS.Const.ITEMS_PER_ROW + AddonNS.Const.COLUMN_SPACING
    local isCategoriesConfigMode = AddonNS.BagViewState:IsCategoriesConfigMode()

    local maxColumnBottomY = 0
    local rightmostColumnBottomY = 0
    for colIndex, categoryObjs in ipairs(categoryAssignments) do
        local columnStartX = PANEL_PAD_X + (colIndex - 1) * columnSize
        local columnBottom = placeColumn(categoryObjs, columnStartX, isCategoriesConfigMode, scopeLabel)
        if columnBottom > maxColumnBottomY then
            maxColumnBottomY = columnBottom
        end
        rightmostColumnBottomY = columnBottom
    end

    -- Configure-mode controls (Add/Export/Import). Stacked under the rightmost
    -- column when config mode is active; advance rightmostColumnBottomY so the
    -- deposit zone (next block) anchors below them rather than overlapping.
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

    -- Deposit zone visibility: gated on the active scope having any free
    -- slot. Anchored to the rightmost column's bottom so it falls naturally
    -- below the last category there. If categoryAssignments is empty (fresh
    -- empty bank scope), effectiveColIndex collapses to 0 and the zone lands
    -- at the panel's left edge with no above-column gap.
    local hasFreeSlot = false
    for _, bagID in ipairs(tabs) do
        if (C_Container.GetContainerNumFreeSlots(bagID) or 0) > 0 then
            hasFreeSlot = true
            break
        end
    end

    if hasFreeSlot then
        local effectiveColIndex = math.max(#categoryAssignments - 1, 0)
        local zoneX = PANEL_PAD_X + effectiveColIndex * columnSize
        local gap = rightmostColumnBottomY > 0 and AddonNS.Const.COLUMN_SPACING or 0
        depositZone:ClearAllPoints()
        depositZone:SetPoint(
            "TOPLEFT", panel, "TOPLEFT",
            zoneX,
            -(PANEL_TOP_BELOW_CHROME + rightmostColumnBottomY + gap)
        )
        depositZone:SetWidth(itemSize * AddonNS.Const.ITEMS_PER_ROW)
        depositZone:SetHeight(AddonNS.Const.CATEGORY_HEIGHT + ITEM_SIZE)
        depositZone:Show()

        local zoneBottom = rightmostColumnBottomY + gap + AddonNS.Const.CATEGORY_HEIGHT + ITEM_SIZE
        if zoneBottom > maxColumnBottomY then
            maxColumnBottomY = zoneBottom
        end
    else
        depositZone:Hide()
    end

    local numColumns = math.max(#categoryAssignments, 1)
    local panelWidth = PANEL_PAD_X * 2 + numColumns * columnSize - AddonNS.Const.COLUMN_SPACING
    -- Clamp up to the bottom-row chrome's minimum width so capacity, the
    -- AutoDepositFrame, and the MoneyFrame all fit side-by-side without
    -- overlap. Warband scope's 394-wide MoneyFrame is the dominant term
    -- and forces the panel wider when the warband tab is active.
    local minWidth = bottomRowMinWidth(activeBankType)
    if panelWidth < minWidth then
        panelWidth = minWidth
    end
    local panelHeight = PANEL_TOP_BELOW_CHROME + maxColumnBottomY + PANEL_PAD_BOTTOM
    panel:SetSize(panelWidth, panelHeight)

    -- Auto-scale to fit the viewport. Same approach FrameParameters.lua uses
    -- on the legacy frames: when natural size would exceed screen height or
    -- width, shrink the whole panel via SetScale rather than resizing each
    -- icon. One render-time multiplier proportionally scales every child
    -- (icons, headers, search box, money frame). SetScale shrinks toward the
    -- active anchor -- CENTER by default, TOPRIGHT after search-lock --
    -- which keeps the panel visible. Floor at 0.5 so category labels and
    -- icons stay readable; the legacy's 0.05 floor is too aggressive in
    -- practice. SCREEN_PADDING leaves a small gutter off each axis.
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

    refreshing = false
end

-- Coalesce burst event-driven refreshes onto a single RunNextFrame tick.
-- Without this, a single deposit fires 5-6 events (BAG_UPDATE per affected
-- bag, BAG_UPDATE_DELAYED, ITEM_LOCK_CHANGED on pickup+release, custom
-- ITEM_MOVED) and each triggers a full ~50ms re-render synchronously --
-- ~250ms of frozen frames per logical action. Mirrors main.lua's
-- lockedUpdates pattern at main.lua:281-289: the first burst event
-- schedules a deferred refresh and absorbs subsequent events in the same
-- tick. BANKFRAME_OPENED stays synchronous because the panel may have no
-- prior state on first-open and a 1-frame empty flash is visible.
local refreshScheduled = false
local function scheduleRefresh()
    if refreshScheduled then return end
    refreshScheduled = true
    RunNextFrame(function()
        refreshScheduled = false
        if panel:IsShown() then refresh() end
    end)
end

-- Capacity overlay shows used/total slots for the active scope. Yellow text
-- mirrors the legacy bankView.lua. Custom-built rather than reparenting
-- BankPanel.Header because Header carries title text and BankPanel-coupled
-- refresh logic we don't want. Sits in the bottom-left corner; the
-- AutoDepositFrame is shifted right (in reparentAutoDepositFrame) to
-- start past CAPACITY_AREA_WIDTH so the two never overlap.
local function buildCapacityOverlay(p)
    local overlay = CreateFrame("Frame", nil, p)
    overlay:SetSize(50, 20)
    overlay:SetPoint("BOTTOMLEFT", p, "BOTTOMLEFT", 28, 12)

    local label = overlay:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    label:SetAllPoints()
    label:SetJustifyH("LEFT")
    label:SetTextColor(1, 0.82, 0.2, 1)

    overlay.label = label
    p.capacityOverlay = overlay
end

-- Red+ button next to the capacity label. Defers the actual purchase to
-- Blizzard's CONFIRM_BUY_BANK_TAB popup so the gold cost and confirmation
-- flow stay native.
local function buildPurchaseTabButton(p)
    local btn = CreateFrame("Button", nil, p)
    btn:SetSize(20, 20)
    btn:SetPoint("LEFT", p.capacityOverlay, "RIGHT", 4, 0)

    local icon = btn:CreateTexture(nil, "ARTWORK")
    icon:SetAllPoints()
    icon:SetAtlas("128-RedButton-Plus")

    local highlight = btn:CreateTexture(nil, "HIGHLIGHT")
    highlight:SetAllPoints()
    highlight:SetAtlas("128-RedButton-Plus")
    highlight:SetAlpha(0.55)
    highlight:SetBlendMode("ADD")

    btn:SetScript("OnClick", function(frame)
        StaticPopup_Show("CONFIRM_BUY_BANK_TAB", nil, nil, { bankType = frame.bankType })
    end)
    btn:SetScript("OnEnter", function(frame)
        GameTooltip:SetOwner(frame, "ANCHOR_TOP")
        GameTooltip:SetText("Click to purchase the next bank tab and increase bank capacity.")
        GameTooltip:Show()
    end)
    btn:SetScript("OnLeave", function() GameTooltip:Hide() end)

    btn:Hide()
    p.purchaseTabButton = btn
end

-- Bank/Warband scope switcher. Built once at panel construction; selection
-- state is reapplied each refresh from activeBankType. OnClick funnels through
-- BankPanel:SetBankType, which our hook turns into a refresh -- so a click
-- here behaves identically to clicking the legacy bank's tab strip.
local function buildScopeTabs(p)
    local defs = {
        { bankType = Enum.BankType.Character, label = "Bank" },
        { bankType = Enum.BankType.Account, label = "Warband Bank" },
    }
    local tabs = {}
    local prev
    for _, def in ipairs(defs) do
        local btn = CreateFrame("Button", nil, p, "PanelTabButtonTemplate")
        btn:SetText(def.label)
        btn.bankType = def.bankType
        if not prev then
            btn:SetPoint("TOPLEFT", p, "BOTTOMLEFT", 11, 2)
        else
            btn:SetPoint("TOPLEFT", prev, "TOPRIGHT", 1, 0)
        end
        PanelTemplates_TabResize(btn, 0)
        btn:SetScript("OnClick", function()
            if BankPanel and BankPanel.SetBankType then
                AddonNS.TaintLog("WRITE BankPanel:SetBankType(" .. tostring(def.bankType) .. ") @ bankPanel.lua:992 (tab click)")
                BankPanel:SetBankType(def.bankType)
            end
        end)
        table.insert(tabs, btn)
        prev = btn
    end
    p.scopeTabs = tabs
end

-- Deposit drop zone: a single header + one empty slot rendered below the
-- rightmost column when the active bank scope has at least one free slot.
-- Cursor-with-item drops here (or LeftButtonUp clicks) move the item into
-- the first free slot of the active scope via C_Container.PickupContainerItem.
-- The next BAG_UPDATE refresh categorizes the deposited item normally via
-- acquireAndCategorize -- no special "Deposit" pseudo-category is needed
-- because the zone only exists as drop-target chrome, not as a category that
-- items live in.
local function buildDepositZone(p)
    local zone = CreateFrame("Frame", nil, p)
    zone:Hide()

    local header = zone:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    header:SetPoint("TOPLEFT", zone, "TOPLEFT", 0, 0)
    header:SetPoint("TOPRIGHT", zone, "TOPRIGHT", 0, 0)
    header:SetHeight(AddonNS.Const.CATEGORY_HEIGHT)
    header:SetJustifyH("LEFT")
    header:SetJustifyV("MIDDLE")
    header:SetText("Deposit")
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

    -- Inner loop walks the active scope's tabs (rebuilt fresh per drop so
    -- mid-session scope switches always deposit to the currently shown
    -- scope, not the one cached at zone-creation time).
    local function depositCursorItem()
        if not CursorHasItem() then return end
        local activeBankType = getActiveBankType()
        local tabs = tabsForBankType(activeBankType)
        for _, bagID in ipairs(tabs) do
            local numSlots = C_Container.GetContainerNumSlots(bagID) or 0
            for slotID = 1, numSlots do
                if not C_Container.GetContainerItemInfo(bagID, slotID) then
                    C_Container.PickupContainerItem(bagID, slotID)
                    return
                end
            end
        end
    end

    slot:SetScript("OnReceiveDrag", depositCursorItem)
    slot:SetScript("OnClick", depositCursorItem)
    slot:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_TOP")
        GameTooltip:SetText("Drop an item here to deposit it into the bank.")
        GameTooltip:Show()
    end)
    slot:SetScript("OnLeave", function() GameTooltip:Hide() end)

    zone.slot = slot
    return zone
end

-- Configure-mode controls. Mirror of bagView's helper -- duplicated for
-- the same reason placeColumn / paintItemButton are duplicated (Stage D
-- extraction lift). Shows + Add / Export / Import buttons stacked below
-- the rightmost column when config mode is active.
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

-- See bagView.lua's matching helper for the full rationale; this is the
-- bank-panel mirror. Anchored just left of the bank search box.
local function buildShowHiddenCheckbox(p)
    local cb = CreateFrame("CheckButton", nil, p, "ChatConfigCheckButtonTemplate")
    cb:SetSize(30, 30)
    cb:SetHitRectInsets(7, 7, 7, 7)
    -- Search box anchors at panel_right - 186 but its rounded chrome paints
    -- a few pixels past that anchor; bank panel also paints the search box
    -- on a higher frame level than the checkbox, so anchoring the frame
    -- right at exactly -186 lets the search-box art overlap the checkbox.
    -- Push left by ~10px so there's a clear visual gap matching the
    -- search-box <-> edit-button gap on the right side of the row.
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

-- Edit-mode toggle. See bagView.lua's matching helper for the full
-- rationale -- this is the bank-panel mirror, identical except for being
-- locally defined so the closure stays panel-scoped.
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

local function buildBankPanel()
    local p = AddonNS.CreatePanel("MyBagsBankPanel")
    if p.TitleContainer and p.TitleContainer.TitleText then
        p.TitleContainer.TitleText:SetText("MyBags Bank")
    end
    if p.CloseButton then
        p.CloseButton:SetScript("OnClick", function()
            C_Bank.CloseBankFrame()
        end)
    end
    if p.PortraitContainer then
        p.PortraitContainer:Hide()
    end
    if p.SetBorder then
        p:SetBorder("ButtonFrameTemplateNoPortrait")
    end
    buildCapacityOverlay(p)
    buildPurchaseTabButton(p)
    buildScopeTabs(p)
    return p
end

panel = buildBankPanel()
pool = AddonNS.CreateItemButtonPool(panel, "MyBagsBankItem", ITEM_SIZE)
depositZone = buildDepositZone(panel)
buildEditModeButton(panel)
configControls = buildConfigControls(panel)
buildShowHiddenCheckbox(panel)

-- Background drop target. Same wiring as bagView; see that file for
-- rationale. MyBagsScope is set per-refresh below (because bank can be
-- in Character or Warband scope), not once at construction.
panel:SetScript("OnReceiveDrag", AddonNS.DragAndDrop.backgroundOnReceiveDrag)

-- Bump above MEDIUM (action-bar default) so action-bar button labels and
-- keybind hint text don't render on top of the panel.
panel:SetFrameStrata("HIGH")

-- Position offset from center so the bank panel doesn't stack directly on
-- the bag panel when both are open. User can drag to relocate.
panel:ClearAllPoints()
panel:SetPoint("CENTER", UIParent, "CENTER", -200, 0)
panel:Hide()

AddonNS.NewBankPanel = panel

-- UISpecialFrames is WoW's "close on Esc" registry, looked up by frame name.
-- With the legacy BankFrame reparented to SneakyFrame (HideBlizzardBank below
-- in tryInstallHooks), Blizzard's own BankFrame entry no longer fires on Esc,
-- so without this our panel would have no Esc handling at all.
table.insert(UISpecialFrames, "MyBagsBankPanel")

-- Esc-close (UISpecialFrames -> panel:Hide() bypassing the X handler) and
-- walk-away-from-NPC both surface as panel:Hide(); only the X click already
-- calls C_Bank.CloseBankFrame on its own. Centralize the server-side close
-- here so every hide path closes the bank session, mirroring Blizzard's own
-- BankFrameMixin:OnHide which also calls CloseBankFrame unconditionally.
-- ExitConfigModeIfOtherPanelHidden lives here for the same reason it does on
-- the bag panel: a UISpecialFrames close path bypasses BANKFRAME_CLOSED.
panel:HookScript("OnHide", function()
    if C_Bank and C_Bank.CloseBankFrame then
        C_Bank.CloseBankFrame()
    end
    local bagShown = AddonNS.BagPanel and AddonNS.BagPanel:IsShown()
    AddonNS.BagViewState:ExitConfigModeIfOtherPanelHidden(bagShown)
    if not bagShown and AddonNS.CategoriesGUI.OnBagsClosed then
        AddonNS.CategoriesGUI:OnBagsClosed()
    end
end)

-- Reparent BankItemSearchBox onto our panel. Unlike BagItemSearchBox (which
-- ContainerFrameMixin:UpdateSearchBox constantly re-parents and we have to
-- defend on container hooks), BankItemSearchBox is a static parentKey child
-- of BankFrame in BankFrame.xml -- Blizzard never re-parents it in Lua, so
-- the reparent sticks. Deferred-existence guard because Blizzard_BankFrame
-- is on-demand: at addon load time BankItemSearchBox may not exist yet.
local function reparentSearchBoxToPanel()
    if panel:IsShown() and BankItemSearchBox then
        BankItemSearchBox:SetParent(panel)
        BankItemSearchBox:ClearAllPoints()
        BankItemSearchBox:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -36, -28)
        BankItemSearchBox:SetWidth(150)
        BankItemSearchBox:Show()
    end
end

-- Hook BankPanel:SetBankType so legacy-bank tab clicks (Bank | Warband Bank)
-- propagate into our refresh. Deferred to first BANKFRAME_OPENED because
-- Blizzard_BankFrame is on-demand -- BankPanel may not exist at file load.
local hooksInstalled = false
local function tryInstallHooks()
    if hooksInstalled then return end
    if not BankPanel or not BankPanel.SetBankType then return end
    hooksecurefunc(BankPanel, "SetBankType", function()
        -- BankPanelMixin:SetBankType (BankFrame.lua:774-777) ends with
        --   if self:IsShown() then self:CloseAllBankPopups(); self:Reset() end
        -- Reset -> RefreshBankPanel -> SetItemDisplayEnabled /
        -- SetMoneyFrameEnabled is the propagation path that flips
        -- AutoDepositFrame visibility and MoneyFrame's PLAYER/ACCOUNT money
        -- type for the new scope. With BankFrame reparented to SneakyFrame,
        -- BankPanel:IsShown() is false, so Reset is skipped and the bottom
        -- bar stays frozen on whatever scope was last initialized (which
        -- happens to be Account because that's the last MoneyFrame OnShow
        -- the chrome ever saw). Manually drive the un-gated public helpers
        -- so the chrome scope tracks our scope tabs.
        if BankPanel.SetItemDisplayEnabled then
            AddonNS.TaintLog("WRITE BankPanel:SetItemDisplayEnabled(true) @ bankPanel.lua:1288 (SetBankType hook)")
            BankPanel:SetItemDisplayEnabled(true)
        end
        if BankPanel.SetMoneyFrameEnabled then
            AddonNS.TaintLog("WRITE BankPanel:SetMoneyFrameEnabled(true) @ bankPanel.lua:1291 (SetBankType hook)")
            BankPanel:SetMoneyFrameEnabled(true)
        end
        scheduleRefresh()
    end)
    -- Two earlier approaches tainted UseContainerItem via different reads of
    -- BankFrame:GetActiveBankType (ContainerFrame.lua:1442 right-click path):
    --   1. Overriding BankFrame.GetActiveBankType itself -- addon function
    --      assigned to a Blizzard method tainted every call into it.
    --   2. Calling BankPanel:Show() so the stock helper's IsShown() gate
    --      passed -- but then the helper proceeded into BankPanel:GetActiveBankType
    --      which reads self.bankType, and that field is tainted because we
    --      write to it via BankPanel:SetBankType from addon code.
    -- The current approach: leave BankPanel:IsShown() false, so the stock
    -- helper short-circuits and returns nil. Bag-item right-click-to-use
    -- then runs with bankType = nil and behaves as a normal "use" -- the
    -- correct behavior for that path. The lost feature is right-click-to-
    -- deposit-from-bag-while-bank-open through Blizzard's ContainerFrame
    -- OnClick; our own bank panel handles deposit via separate paths.
    -- Reparent BankFrame to SneakyFrame so the legacy bank window is hidden
    -- without firing BankFrameMixin:OnHide (which would call CloseBankFrame
    -- and sever the server-side session). Done here rather than at addon
    -- load because Blizzard_BankFrame is on-demand -- BankFrame may not
    -- exist until the player first interacts with a bank NPC. The reparent
    -- also nils OnShow / OnHide / OnEvent on BankFrame; reparented children
    -- (AutoDepositFrame / MoneyFrame / SearchBox) live on `panel` already
    -- and are unaffected.
    if AddonNS.HideBlizzardBank then
        AddonNS.HideBlizzardBank()
    end
    hooksInstalled = true
end

-- Reparent BankPanel.AutoDepositFrame (the bottom-bar with the big red
-- "Deposit All ..." button and the "Include tradeable reagents" checkbox)
-- into our panel. Blizzard's mixin handles the scope-aware label flip and
-- checkbox visibility, so we only own position. Re-applied each refresh
-- because BankPanel layout passes can re-anchor it back. Forward-declared
-- as `local reparentAutoDepositFrame` near the top of this file so refresh()
-- (defined earlier) can reference the upvalue.
function reparentAutoDepositFrame()
    if not BankPanel or not BankPanel.AutoDepositFrame then return end
    local frame = BankPanel.AutoDepositFrame
    local db = frame.DepositButton
    local cb = frame.IncludeReagentsCheckbox

    frame:SetParent(panel)
    frame:SetFrameStrata(panel:GetFrameStrata())
    frame:SetFrameLevel(panel:GetFrameLevel() + 10)
    frame:ClearAllPoints()
    -- Anchored past the capacity area (DEPOSIT_FRAME_LEFT_X) so the
    -- 256-wide DepositButton sits next to capacity, not behind it. Panel
    -- width is clamped in refresh() to keep this frame from overlapping
    -- the right-side MoneyFrame.
    frame:SetPoint("BOTTOMLEFT", panel, "BOTTOMLEFT", DEPOSIT_FRAME_LEFT_X, 6)
    frame:Show()

    -- Children retain their original strata at SetParent / SetFrameStrata.
    -- Without these explicit calls db/cb stay on BankPanel's MEDIUM strata
    -- while our panel is HIGH -- shown=true but rendered behind our chrome.
    -- Same root cause as the action-bar overlap fix earlier this session.
    if db then
        db:ClearAllPoints()
        db:SetPoint("LEFT", frame, "LEFT", 0, 0)
        db:SetWidth(256)
        db:SetFrameStrata(panel:GetFrameStrata())
        db:SetFrameLevel(panel:GetFrameLevel() + 11)
        db:Show()
    end
    if cb then
        cb:ClearAllPoints()
        cb:SetPoint("LEFT", db or frame, "RIGHT", 10, 0)
        cb:SetFrameStrata(panel:GetFrameStrata())
        cb:SetFrameLevel(panel:GetFrameLevel() + 11)

        -- Hide the inline 180px label and replace it with a hover tooltip so
        -- the bottom row stays compact. Blizzard's truncation tooltip (from
        -- TruncatedTooltipFontStringWrapperMixin:OnEnter) is a no-op when
        -- the text isn't rendered, so our HookScript-added tooltip doesn't
        -- conflict. _myBagsTooltipWired gates HookScript to fire once -- this
        -- function runs every refresh, and HookScript stacks handlers.
        if cb.Text then cb.Text:Hide() end
        if not cb._myBagsTooltipWired then
            cb:HookScript("OnEnter", function(self)
                GameTooltip:SetOwner(self, "ANCHOR_TOP")
                GameTooltip:SetText("Include tradeable reagents")
                GameTooltip:AddLine(
                    "When checked, tradeable reagents are included in deposit actions.",
                    1, 1, 1, true
                )
                GameTooltip:Show()
            end)
            cb:HookScript("OnLeave", function() GameTooltip:Hide() end)
            cb._myBagsTooltipWired = true
        end
    end
end

-- Reparent BankPanel.MoneyFrame (the gold display + Withdraw/Deposit money
-- buttons used on the warband bank). Blizzard's BankPanelMoneyFrameMixin
-- handles all the scope-aware behavior: MoneyDisplay flips ACCOUNT/PLAYER
-- via GetBestMoneyType, Withdraw/Deposit buttons gate on
-- DoesBankTypeSupportMoneyTransfer, and width auto-sizes (394 with buttons,
-- 180 without) via UpdateMoneyDisplayAnchoring. So we only own position +
-- strata. Same pattern (and same legacy-refresh hook) as AutoDepositFrame.
function reparentMoneyFrame(activeBankType)
    if not BankPanel or not BankPanel.MoneyFrame then return end
    local mf = BankPanel.MoneyFrame

    -- BankPanel.bankType is nil until something calls SetBankType. Without
    -- it, the SetParent below re-fires Blizzard's MoneyFrame:OnShow ->
    -- Refresh chain, which calls WithdrawButton:Refresh ->
    -- IsActiveBankTypeLocked -> C_Bank.FetchBankLockedReason(nil) and errors
    -- (BankFrame.lua:785). SetBankType is safe before BankPanel:IsShown()
    -- (it gates Reset on IsShown internally). Our SetBankType hook re-enters
    -- refresh; the `refreshing` guard above catches the reentry.
    if BankPanel.SetBankType and not BankPanel:GetActiveBankType() then
        AddonNS.TaintLog("WRITE BankPanel:SetBankType(init) @ bankPanel.lua:1407 (reparentMoneyFrame)")
        BankPanel:SetBankType(activeBankType or getActiveBankType())
    end

    mf:SetParent(panel)
    mf:SetFrameStrata(panel:GetFrameStrata())
    mf:SetFrameLevel(panel:GetFrameLevel() + 10)
    mf:ClearAllPoints()
    -- -28 (vs the historical -12) clears a 16x16 PanelResizeButton in the
    -- BOTTOMRIGHT corner. BOTTOM_RIGHT_PAD above is the matching reservation
    -- in bottomRowMinWidth so the bottom-row clamp respects this offset.
    mf:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT", -28, 6)

    -- Same strata-inheritance gotcha as AutoDepositFrame children: SetParent
    -- doesn't propagate strata, so without these explicit calls the children
    -- render on BankPanel's MEDIUM strata and end up behind panel chrome.
    local function bumpChild(child, levelOffset)
        if not child then return end
        child:SetFrameStrata(panel:GetFrameStrata())
        child:SetFrameLevel(panel:GetFrameLevel() + levelOffset)
    end
    bumpChild(mf.MoneyDisplay, 11)
    bumpChild(mf.WithdrawButton, 11)
    bumpChild(mf.DepositButton, 11)
end

-- BANKFRAME_OPENED fires when the player interacts with a bank NPC; CLOSED
-- fires when the player walks away or closes via C_Bank.CloseBankFrame().
-- INVENTORY_SEARCH_UPDATE fires after C_Container.SetItemSearch updates the
-- per-slot isFiltered flags -- driven by typing into BagItemSearchBox /
-- BankItemSearchBox / GuildItemSearchBox; we use it to relayout under the
-- new search baseline rather than reading stale flags on OnTextChanged.
local eventFrame = CreateFrame("Frame")
eventFrame:RegisterEvent("BANKFRAME_OPENED")
eventFrame:RegisterEvent("BANKFRAME_CLOSED")
eventFrame:RegisterEvent("BAG_UPDATE")
eventFrame:RegisterEvent("BAG_UPDATE_DELAYED")
eventFrame:RegisterEvent("INVENTORY_SEARCH_UPDATE")
-- ITEM_LOCK_CHANGED fires on every slot lock/unlock transition (pickup +
-- release). Without it, dragging an item to a category header leaves the
-- icon greyed: ITEM_MOVED fires before ClearCursor in dragndrop.lua:354-355,
-- so our refresh paints isLocked=true, then the slot unlocks but no event
-- in our subscription set covers that transition until an unrelated
-- BAG_UPDATE_DELAYED eventually fires. Mirrors Blizzard's own
-- ContainerFrame.lua:551 handler which calls UpdateLockedItem on this event.
eventFrame:RegisterEvent("ITEM_LOCK_CHANGED")
eventFrame:SetScript("OnEvent", function(_, event, bagID)
    if event == "BANKFRAME_OPENED" then
        tryInstallHooks()
        panel:Show()
        reparentSearchBoxToPanel()
        refresh()
    elseif event == "BANKFRAME_CLOSED" then
        -- panel:Hide() triggers the OnHide hook above which handles both
        -- C_Bank.CloseBankFrame and the edit-mode exit -- nothing else to
        -- do here.
        panel:Hide()
    else
        -- main.lua's AddonNS.Events:BAG_UPDATE invalidates the per-slot
        -- info cache, but it filters out bagID > Enum.BagIndex.ReagentBag
        -- -- which is exactly the bank-tab range. Legacy bankView used to
        -- pick up that gap; with it deleted, the cache stays stale across
        -- bank withdrawals/deposits, so refresh() reads the OLD item info
        -- and the panel shows orphan empty slots and wrong-sort positions.
        -- Invalidate before refresh so acquireAndCategorize re-fetches.
        if event == "BAG_UPDATE" or event == "BAG_UPDATE_DELAYED" then
            if bagID then
                AddonNS.ContainerItemInfoCache:InvalidateBag(bagID)
            else
                AddonNS.ContainerItemInfoCache:InvalidateAll()
            end
        elseif event == "ITEM_LOCK_CHANGED" then
            -- isLocked is part of the ContainerItemInfoCache payload. Now
            -- that paintItemButton consumes cached info (instead of always
            -- making a live C_Container.GetContainerItemInfo call), the
            -- cache must reflect lock-state changes or dragged items would
            -- paint un-greyed. Invalidate just the affected bag -- ~30-100
            -- slots refetch instead of all 392/196.
            if bagID then
                AddonNS.ContainerItemInfoCache:InvalidateBag(bagID)
            end
        elseif event == "INVENTORY_SEARCH_UPDATE" then
            -- isFiltered is set by C_Container.SetItemSearch on every slot
            -- when the user types in any search box. Since paintItemButton
            -- now reads isFiltered from cached info, we must invalidate
            -- before the deferred refresh paints stale match-search state.
            -- INVENTORY_SEARCH_UPDATE doesn't tell us which bag changed, so
            -- InvalidateAll. Only fires on actual user typing -- not a
            -- per-tick hot path.
            AddonNS.ContainerItemInfoCache:InvalidateAll()
        end
        scheduleRefresh()
    end
end)

-- Custom events: relayout when categorization changes (async ContinueOnItemLoad
-- callbacks reclassify items), a header gets collapsed/uncollapsed, or an item
-- is recategorized via drag-to-header. ITEM_MOVED (not ITEM_CATEGORY_CHANGED,
-- which is defined in init.lua but never fired anywhere) is what
-- triggerItemMoved emits in dragndrop.lua:160 -- HandleItemReassignment
-- updates the custom-category assignment table, but custom.lua's
-- OnItemAssigned doesn't call fireUpdate(), so CATEGORIZER_CATEGORIES_UPDATED
-- doesn't propagate the recategorization. Subscribing to ITEM_MOVED directly
-- closes that gap. CATEGORY_MOVED* fire only from header-to-header drags
-- inside configure mode (not yet exposed on the bank panel), but they're
-- pre-subscribed so the panel reacts the moment that UI lands.
local function refreshIfShown()
    scheduleRefresh()
end
local Events = AddonNS.Const.Events
-- Bump the Categorize cache version on ITEM_MOVED (genuine drag-to-category
-- header reassignment). Deliberately NOT registered on
-- CATEGORIZER_CATEGORIES_UPDATED -- that event conflates two cases:
-- (a) genuine user-driven rule changes from custom.lua:1021-1544 fireUpdate
--     calls (rare; e.g., adding/editing a custom category), and
-- (b) async ContinueOnItemLoad callbacks at custom.lua:773 firing per item
--     as item info finishes loading on the client (very common during
--     deposit/withdraw bursts: a fresh bank slot can have a hyperlink whose
--     full item info hasn't arrived yet).
-- Treating (b) as a cache-invalidation event creates a storm: each
-- finishing-load fires the event, dumps the entire cache, and the next
-- refresh pays the full ~40ms Categorize cost on a dense bank. The
-- "skip caching when C_Item.GetItemInfo is nil" guard in categorizeCached
-- handles (b) correctly without invalidation -- provisional results aren't
-- cached, so they recompute naturally once info loads. Tradeoff: case (a)
-- leaves stale cache entries that won't pick up the new rule until the
-- itemID/slot moves. /reload clears them. Mirrors no other addon's pattern;
-- main.lua:374 invalidates on this event for the bag side and lives with
-- the same per-load storm cost.
AddonNS.Events:RegisterCustomEvent(Events.ITEM_MOVED, invalidateBankCategorizationVersion)
-- CATEGORY_RULES_CHANGED fires on genuine user rule edits (right-click
-- "New" to clear, etc.), distinct from CATEGORIZER_CATEGORIES_UPDATED
-- which also fires for async ContinueOnItemLoad. Bumping on the narrower
-- event preserves the storm-avoidance rationale above.
AddonNS.Events:RegisterCustomEvent(Events.CATEGORY_RULES_CHANGED, invalidateBankCategorizationVersion)
AddonNS.Events:RegisterCustomEvent(Events.CATEGORIZER_CATEGORIES_UPDATED, refreshIfShown)
AddonNS.Events:RegisterCustomEvent(Events.COLLAPSED_CHANGED, refreshIfShown)
AddonNS.Events:RegisterCustomEvent(Events.ITEM_MOVED, refreshIfShown)
AddonNS.Events:RegisterCustomEvent(Events.CATEGORY_MOVED, refreshIfShown)
AddonNS.Events:RegisterCustomEvent(Events.CATEGORY_MOVED_TO_COLUMN, refreshIfShown)
-- BAG_VIEW_MODE_CHANGED fires when the edit-mode toggle flips state. Bank
-- panel needs to refresh on it because placeColumn forces categories to
-- separate rows in config mode (categoryRequiresNewLine), and the icon
-- tint (gold/white) is recomputed inside refresh.
AddonNS.Events:RegisterCustomEvent(Events.BAG_VIEW_MODE_CHANGED, refreshIfShown)
AddonNS.Events:RegisterCustomEvent(Events.SCOPE_DISABLED_CONFIG_VISIBILITY_CHANGED, refreshIfShown)

-- Public Refresh API. Mirrors AddonNS.BagView's shape so SetNumColumns can
-- dispatch a refresh after a column-count change without knowing whether
-- the active scope is bag, character bank, or warband bank. scheduleRefresh
-- already gates on panel:IsShown() inside its RunNextFrame closure.
-- GetOpenBankType tells the bag panel which bank scope a right-clicked bag
-- item should deposit into, or nil when no bank is open. Blizzard's
-- ContainerFrameItemButton_OnClick reads BankFrame:GetActiveBankType() for
-- the same purpose, but that helper gates on BankPanel:IsShown() -- always
-- false here (see the comment in tryInstallHooks) -- so it returns nil and
-- the right-click degrades into a plain "use", which equips gear instead of
-- depositing it. Our panel's own visibility is the correct gate.
AddonNS.BankPanel = {
    Refresh = scheduleRefresh,
    GetOpenBankType = function()
        if not panel:IsShown() then return nil end
        return getActiveBankType()
    end,
}

-- Column-resize handle. Same BOTTOMRIGHT-anchored layout as the bag panel.
-- The active scope (character vs warband) is read at apply time so the
-- handle drives whichever bank type is currently visible. minColumns/
-- maxColumns differ from the bag panel (5..10 vs 3..8) -- normalizeColumnCount
-- in init.lua enforces the same range, so this just gives the handle the
-- right width-to-column math during drag.
local function getBankColumnPixelWidth()
    local itemSize = ITEM_SIZE + AddonNS.Const.ORIGINAL_SPACING
    return itemSize * AddonNS.Const.ITEMS_PER_ROW + AddonNS.Const.COLUMN_SPACING
end

local function bankScopeForActiveType()
    if getActiveBankType() == Enum.BankType.Account then
        return "bank-account"
    end
    return "bank-character"
end

local bankPreviewArea = CreateFrame("Frame", nil, panel)
bankPreviewArea:SetPoint("TOPLEFT", panel, "TOPLEFT", PANEL_PAD_X, -PANEL_TOP_BELOW_CHROME)
bankPreviewArea:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT", -PANEL_PAD_X, PANEL_PAD_BOTTOM)

local bankResizeController = AddonNS.ResizeHandle:Create({
    parentFrame = panel,
    previewParent = bankPreviewArea,
    minColumns = 5,
    maxColumns = 10,
    anchor = {
        point = "BOTTOMRIGHT",
        relativeTo = panel,
        relativePoint = "BOTTOMRIGHT",
        x = -2,
        y = 2,
    },
    GetColumnPixelWidth = getBankColumnPixelWidth,
    GetCurrentColumns = function()
        return AddonNS.CategoryStore:GetColumnCount(bankScopeForActiveType())
    end,
    GetWidth = function() return panel:GetWidth() end,
    GetHeight = function() return panel:GetHeight() end,
    SetWidth = function(width) panel:SetWidth(width) end,
    SetHeight = function(height) panel:SetHeight(height) end,
    CalculateDesiredWidth = function(startWidth, deltaX)
        return startWidth + deltaX
    end,
    ApplyTargetColumns = function(target)
        AddonNS:SetNumColumns(target, bankScopeForActiveType())
    end,
    OnCancel = function()
        AddonNS.BankPanel:Refresh()
    end,
    ShouldShow = function()
        return panel:IsShown() and not InCombatLockdown()
    end,
    IsDisabled = InCombatLockdown,
})

local function refreshBankResizeHandle()
    bankResizeController:Refresh()
end

panel:HookScript("OnShow", refreshBankResizeHandle)
panel:HookScript("OnHide", function()
    bankResizeController:Stop()
    refreshBankResizeHandle()
end)

AddonNS.Events:RegisterCustomEvent(Events.BAG_VIEW_MODE_CHANGED, refreshBankResizeHandle)
AddonNS.Events:RegisterEvent("PLAYER_REGEN_DISABLED", function()
    bankResizeController:Stop()
    refreshBankResizeHandle()
end)
AddonNS.Events:RegisterEvent("PLAYER_REGEN_ENABLED", refreshBankResizeHandle)

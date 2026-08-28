local addonName, AddonNS = ...

local NewItemCategorizer = {}
local CATEGORIZER_ID = "new"

local newItems = {}
-- Arrival sequence per marked slot: newOrder[bagID][slotIndex] holds the
-- counter value assigned when that slot entered the "New" category. The
-- category is laid out in ascending counter order, so items are listed in
-- the order they became new. Always written and cleared together with the
-- matching newItems entry.
local newOrder = {}
local newSequence = 0

local function markNew(bagID, slotIndex, itemID)
    newItems[bagID] = newItems[bagID] or {}
    newOrder[bagID] = newOrder[bagID] or {}
    -- Keep the original sequence while the same item stays in the slot, so a
    -- stack growing or a re-flag doesn't move the item to the end of the list.
    if newItems[bagID][slotIndex] ~= itemID or not newOrder[bagID][slotIndex] then
        newSequence = newSequence + 1
        newOrder[bagID][slotIndex] = newSequence
    end
    newItems[bagID][slotIndex] = itemID
end

local function unmarkNew(bagID, slotIndex)
    if newItems[bagID] then
        newItems[bagID][slotIndex] = nil
    end
    if newOrder[bagID] then
        newOrder[bagID][slotIndex] = nil
    end
end

-- Per-slot snapshot of {itemID, stackCount}. Used to detect slot transitions
-- (empty->filled, itemID change, stackCount increase) that Blizzard's
-- C_NewItems.IsNewItem misses -- e.g. gear materialized from opening an
-- in-inventory container, items pulled from mail, vendor purchases. Seeded
-- on PLAYER_LOGIN so the first BAG_UPDATE doesn't false-positive every
-- existing slot as "new".
local lastSeen = {}
local lastSeenInitialized = false
-- Per-equip-slot snapshot of the currently equipped itemID. Used to detect
-- when an item gets unequipped (directly, or displaced by equipping a
-- replacement) so the item arriving in the bag isn't flagged as "new".
local lastEquipped = {}
-- Multiset of itemIDs that disappeared from a tracked source (equipment slot,
-- bank tab) during the current CheckNewItems pass. When a bag transition
-- would normally mark a slot as new, consumeMatch decrements this set and
-- suppresses the mark, so items that arrived in the bag via unequip or bank
-- withdraw don't go through the "New" category. Cleared at the end of every
-- CheckNewItems call so stale entries can't suppress unrelated future
-- transitions.
local recentlyDisappeared = {}

-- Nothing that is already in the bags at login may show up under "New".
-- The login bag-data burst arrives asynchronously over several BAG_UPDATE
-- batches, and C_NewItems can report slots as new in a fresh session, so
-- both our slot diff and Blizzard's flag would fill the category with the
-- whole inventory. Until this deadline passes, CheckNewItems only
-- baselines: it snapshots every slot and drops both mark sources.
local LOGIN_SETTLE_SECONDS = 5
local loginSettleUntil = nil

local function isLoginBaselining()
    return not lastSeenInitialized
        or (loginSettleUntil ~= nil and GetTime() < loginSettleUntil)
end

local function consumeMatch(itemID)
    local count = recentlyDisappeared[itemID]
    if not count or count <= 0 then
        return false
    end
    if count <= 1 then
        recentlyDisappeared[itemID] = nil
    else
        recentlyDisappeared[itemID] = count - 1
    end
    return true
end

local function recordDisappearance(itemID, n)
    if not itemID or not n or n <= 0 then return end
    recentlyDisappeared[itemID] = (recentlyDisappeared[itemID] or 0) + n
end

local function scanEquipmentChanges()
    for slotIndex = 1, _G.INVSLOT_LAST_EQUIPPED or 19 do
        local currentID = GetInventoryItemID("player", slotIndex)
        local prevID = lastEquipped[slotIndex]
        if prevID and prevID ~= currentID then
            recordDisappearance(prevID, 1)
        end
        lastEquipped[slotIndex] = currentID
    end
end

local function collectBankBagIDs()
    local list = {}
    local function add(id)
        if id then table.insert(list, id) end
    end
    add(Enum.BagIndex.Bank)
    add(Enum.BagIndex.ReagentBank)
    for i = 1, 6 do add(Enum.BagIndex["CharacterBankTab_" .. i]) end
    for i = 1, 5 do add(Enum.BagIndex["AccountBankTab_" .. i]) end
    return list
end
local BANK_BAG_IDS = collectBankBagIDs()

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
        unmarkNew(bagID, slotIndex)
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
    if isLoginBaselining() then
        -- A bag view drawn during the login burst must not re-seed newItems
        -- from a flag the baseline is about to clear.
        return nil
    end
    local containerIndex = itemButton:GetBagID()
    local slotIndex = itemButton:GetID()
    local isNew = C_NewItems.IsNewItem(containerIndex, slotIndex)
    if isNew then
        markNew(containerIndex, slotIndex, itemID)
    end
    if newItems[containerIndex] and newItems[containerIndex][slotIndex] == itemID then
        return category()
    end
    return nil
end

function NewItemCategorizer:OnRightClick()
    C_NewItems.ClearAll()
    newItems = {}
    newOrder = {}
    -- CATEGORY_RULES_CHANGED before CATEGORIZER_CATEGORIES_UPDATED so the
    -- per-panel Categorize cache version bumps before the deferred refresh
    -- consults it; otherwise the refresh hits the stale cache and items
    -- stay glued to the cleared "New" category.
    AddonNS.Events:TriggerCustomEvent(AddonNS.Const.Events.CATEGORY_RULES_CHANGED, NewItemCategorizer)
    AddonNS.Events:TriggerCustomEvent(AddonNS.Const.Events.CATEGORIZER_CATEGORIES_UPDATED, NewItemCategorizer)
    return true
end

-- Walks every slot in bagID, computes delta vs lastSeen, optionally marks
-- "new arrivals" in newItems (only for regular bags after initial seed).
-- Disappearances and stack-count decreases always feed recordDisappearance
-- so equipment / bank transfers in the same frame can suppress their
-- paired arrivals.
local function scanBag(bagID, markTransitionsAsNew)
    lastSeen[bagID] = lastSeen[bagID] or {}
    local snapshot = lastSeen[bagID]
    local numSlots = C_Container.GetContainerNumSlots(bagID) or 0
    for slotIndex = 1, numSlots do
        local currentID = C_Container.GetContainerItemID(bagID, slotIndex)
        local info = C_Container.GetContainerItemInfo(bagID, slotIndex)
        local currentCount = info and info.stackCount or 0
        local prev = snapshot[slotIndex]
        local prevID = prev and prev.itemID
        local prevCount = prev and prev.stackCount or 0

        if prevID and currentID ~= prevID then
            recordDisappearance(prevID, prevCount > 0 and prevCount or 1)
        elseif prevID and currentID == prevID and currentCount < prevCount then
            recordDisappearance(prevID, prevCount - currentCount)
        end

        if markTransitionsAsNew and currentID then
            local appeared = (currentID ~= prevID) or (currentCount > prevCount)
            if appeared then
                if consumeMatch(currentID) then
                    -- Paired with a disappearance from equipment / bank.
                    -- Clear Blizzard's flag too so Categorize doesn't re-seed
                    -- the slot via the C_NewItems.IsNewItem path.
                    C_NewItems.RemoveNewItem(bagID, slotIndex)
                    unmarkNew(bagID, slotIndex)
                else
                    markNew(bagID, slotIndex, currentID)
                end
            end
        end

        if currentID then
            snapshot[slotIndex] = { itemID = currentID, stackCount = currentCount }
        else
            snapshot[slotIndex] = nil
        end
    end
end

local function isRegularBag(bagID)
    return bagID and bagID >= 0 and bagID <= Enum.BagIndex.ReagentBag
end

-- Drops every "new" mark for one bag: ours, and Blizzard's through the same
-- API its ContainerFrame uses in UpdateNewItemList.
local function clearNewMarks(bagID)
    local numSlots = C_Container.GetContainerNumSlots(bagID) or 0
    for slotIndex = 1, numSlots do
        C_NewItems.RemoveNewItem(bagID, slotIndex)
    end
    newItems[bagID] = nil
    newOrder[bagID] = nil
end

function NewItemCategorizer:CheckNewItems(bagID)
    if not bagID then
        return
    end
    if isLoginBaselining() then
        -- Login burst: record the slot state, but mark nothing. Clearing
        -- Blizzard's flag too keeps Categorize and IsConsideredNew, which
        -- read C_NewItems directly, in step with this baseline.
        scanBag(bagID, false)
        if isRegularBag(bagID) then
            clearNewMarks(bagID)
        end
        scanEquipmentChanges()
        recentlyDisappeared = {}
        return
    end
    newItems[bagID] = newItems[bagID] or {}
    -- Prune entries whose slots have moved or been emptied.
    for slotIndex, expectedItemID in pairs(newItems[bagID]) do
        local itemLocation = ItemLocation:CreateFromBagAndSlot(bagID, slotIndex)
        if (not itemLocation:IsValid() or expectedItemID ~= C_Item.GetItemID(itemLocation)) then
            unmarkNew(bagID, slotIndex)
        end
    end
    if not AddonNS.NewItemsSettings:IsEnabled() then
        -- Still keep lastSeen current so a later re-enable doesn't false-flag
        -- every existing slot as a new arrival.
        scanBag(bagID, false)
        return
    end

    -- Equipment delta first: unequipping (or replacing) feeds the
    -- disappearance set so the displaced item's bag arrival is suppressed.
    scanEquipmentChanges()
    -- Bank tab pre-scan only runs while the bank is open. Transfers can't
    -- happen otherwise, and unconditional scanning at every BAG_UPDATE
    -- combined with login-storm event bursts pushed total Lua time past
    -- WoW's 30s watchdog (account-bank-tab GetContainerNumSlots returns
    -- non-zero even when the bank UI is closed, so the cost wasn't free).
    if BankFrame and BankFrame:IsShown() then
        for _, bankBagID in ipairs(BANK_BAG_IDS) do
            if bankBagID ~= bagID then
                scanBag(bankBagID, false)
            end
        end
    end
    -- This bag: detect transitions and either mark as new or suppress
    -- via consumeMatch against the disappearance set we just built.
    scanBag(bagID, isRegularBag(bagID) and lastSeenInitialized)

    -- Catch-all for Blizzard-flagged slots whose transition our diff
    -- missed (e.g. loot landing while bags were closed and the snapshot
    -- hadn't refreshed). Still subject to suppression.
    if isRegularBag(bagID) then
        local numSlots = C_Container.GetContainerNumSlots(bagID) or 0
        for slotIndex = 1, numSlots do
            if C_NewItems.IsNewItem(bagID, slotIndex) then
                local itemID = C_Container.GetContainerItemID(bagID, slotIndex)
                if itemID then
                    if consumeMatch(itemID) then
                        C_NewItems.RemoveNewItem(bagID, slotIndex)
                        unmarkNew(bagID, slotIndex)
                    else
                        markNew(bagID, slotIndex, itemID)
                    end
                end
            end
        end
    end

    -- Do NOT clear recentlyDisappeared here. BAG_UPDATE fires once per
    -- affected bag; if the destination bag isn't the one this pass is
    -- handling, the equipment / bank disappearance must still be in the
    -- set when CheckNewItems runs for the destination bag. The clear
    -- happens on BAG_UPDATE_DELAYED (registered below), which fires once
    -- after the BAG_UPDATE batch settles.
end

function NewItemCategorizer:IsConsideredNew(bagID, slotID, itemID)
    if not AddonNS.NewItemsSettings:IsEnabled() then
        return false
    end
    if isLoginBaselining() then
        return false
    end
    if newItems[bagID] and newItems[bagID][slotID] == itemID then
        return true
    end
    return C_NewItems.IsNewItem(bagID, slotID) == true
end

-- Order the item buttons of the "New" category by the moment each slot
-- became new: oldest arrival first. Slots without a recorded sequence (only
-- Blizzard's flag saw them) go last, ordered by item id for stability.
function NewItemCategorizer:SortItemButtonsByArrival(itemButtonsList)
    if not itemButtonsList or #itemButtonsList <= 1 then
        return
    end
    if itemButtonsList[1] == AddonNS.itemButtonPlaceholder then
        return
    end
    local orderByButton = {}
    for _, itemButton in ipairs(itemButtonsList) do
        local bagOrder = newOrder[itemButton:GetBagID()]
        orderByButton[itemButton] = bagOrder and bagOrder[itemButton:GetID()]
    end
    table.sort(itemButtonsList, function(buttonA, buttonB)
        local orderA = orderByButton[buttonA]
        local orderB = orderByButton[buttonB]
        if orderA and orderB then
            return orderA < orderB
        end
        if orderA then
            return true
        end
        if orderB then
            return false
        end
        return (buttonA._myBagsItemId or 0) < (buttonB._myBagsItemId or 0)
    end)
end

AddonNS.NewItemCategorizer = NewItemCategorizer

AddonNS.Categories:RegisterCategorizer("New", NewItemCategorizer, CATEGORIZER_ID)

AddonNS.Events:RegisterEvent("BAG_UPDATE", NewItemCategorizer.CheckNewItems)

-- Seed lastSeen for every bag, the bank tabs we can see, and equipment slots
-- at login so the first real BAG_UPDATE / equipment change compares against
-- a populated snapshot rather than treating every existing slot as a new
-- arrival. After this, lastSeenInitialized=true unlocks transition detection
-- inside CheckNewItems.
AddonNS.Events:RegisterEvent("PLAYER_LOGIN", function()
    for bagID = 0, Enum.BagIndex.ReagentBag do
        scanBag(bagID, false)
        clearNewMarks(bagID)
    end
    -- Skip bank tabs here: bank is closed at login, and BANKFRAME_OPENED
    -- below handles the first-time seed when the user actually visits a
    -- banker. Scanning closed-bank tabs costs real Lua time because
    -- GetContainerNumSlots for account-bank tab indices returns non-zero
    -- regardless of the bank UI state.
    scanEquipmentChanges()
    recentlyDisappeared = {}
    -- PLAYER_LOGIN is not the end of the bag-data burst: later BAG_UPDATE
    -- batches still arrive. Keep baselining until the burst settles, so a
    -- late batch cannot present the existing inventory as new arrivals.
    loginSettleUntil = GetTime() + LOGIN_SETTLE_SECONDS
    lastSeenInitialized = true
end)

-- Re-snapshot the bank when it opens so contents that changed while it was
-- closed (e.g. account bank touched by another character) don't surface as
-- false disappearances on the next BAG_UPDATE.
-- BAG_UPDATE_DELAYED fires once after a BAG_UPDATE batch settles. Use it to
-- drain any unmatched disappearances so a stale equipment / bank entry can't
-- suppress an unrelated future loot of the same itemID.
AddonNS.Events:RegisterEvent("BAG_UPDATE_DELAYED", function()
    recentlyDisappeared = {}
end)

AddonNS.Events:RegisterEvent("BANKFRAME_OPENED", function()
    for _, bankBagID in ipairs(BANK_BAG_IDS) do
        scanBag(bankBagID, false)
    end
    recentlyDisappeared = {}
end)

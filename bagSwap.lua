local addonName, AddonNS = ...

-- Relocate-then-equip for bag slots.
--
-- The server silently refuses to equip a bag that is sitting inside the bag it
-- would replace. Measured 2026-08-28 with a temporary probe: clicking such a
-- bag onto its own slot consumes the cursor, produces no UI_ERROR_MESSAGE, and
-- fires no BAG_UPDATE_DELAYED -- nothing happens and nothing says why. That is
-- the only way the equip fails; any other refusal means the addon is at fault.
--
-- So this module detects the one blocked case and sequences around it: move the
-- bag into a free slot in a different bag, wait for the server, then equip it.
-- The restriction is server-side and cannot be removed, only stepped around.
--
-- Hook placement is PostClick, for two measured reasons:
--   * MyBags' itemOnClick picks items up on click, so a "drop" onto a bag slot
--     arrives as a click. OnReceiveDrag never fires on these buttons.
--   * A PreClick hook cannot cancel the OnClick that follows it. Emptying the
--     cursor there would make Blizzard's PutItemInBag() return false and fall
--     through to ToggleBag(bagID), which MyBags does not intercept. At
--     PostClick the cursor is already empty, the bag is still in its slot, and
--     Blizzard's handler is done.

AddonNS.BagSwap = {}

local BAG_SLOT_NAMES = {
    "CharacterBag0Slot",
    "CharacterBag1Slot",
    "CharacterBag2Slot",
    "CharacterBag3Slot",
    "CharacterReagentBag0Slot",
}

-- How long to wait for the server to confirm the relocation before giving up.
-- The bag is safe either way: on timeout it is simply sitting in the free slot
-- we moved it to, and the user can retry.
local RELOCATE_TIMEOUT = 3

local function say(message)
    print("|cffff2459My|r|cffffffffBags|r: " .. message)
end

-- Containers that can accept an ordinary bag. Mirrors bagView's own iteration
-- (Backpack .. NumBagSlots). The reagent bag is deliberately absent: it only
-- accepts reagents, so it can never hold the bag we are relocating.
local function eachGeneralBagID()
    local ids = {}
    for bagID = Enum.BagIndex.Backpack, Constants.InventoryConstants.NumBagSlots do
        table.insert(ids, bagID)
    end
    return ids
end

-- The slot in bagID holding itemID, or nil. An item on the cursor is still
-- readable in the slot it came from (measured 2026-08-28: the cursor held
-- 240161 while bag 2 slot 1 still reported holding 240161), which is what makes
-- this detection possible without tracking the pickup.
--
-- Known limit: if the player owns two bags with the same itemID, one inside the
-- target bag and one elsewhere, equipping the outside copy looks like the
-- blocked case. The consequence is a redundant relocate-and-equip of the inside
-- copy, not a lost item, so it is not worth guarding against.
function AddonNS.BagSwap.FindItemSlotInBag(bagID, itemID)
    local numSlots = C_Container.GetContainerNumSlots(bagID) or 0
    for slotID = 1, numSlots do
        local info = C_Container.GetContainerItemInfo(bagID, slotID)
        if info and info.itemID == itemID then
            return slotID
        end
    end
    return nil
end

-- A free slot in any general bag other than excludedBagID, or nil. The
-- exclusion is the whole point: a free slot inside the bag being replaced is
-- useless, because the bag would still be inside itself.
function AddonNS.BagSwap.FindFreeSlotOutside(excludedBagID)
    for _, bagID in ipairs(eachGeneralBagID()) do
        if bagID ~= excludedBagID then
            local numSlots = C_Container.GetContainerNumSlots(bagID) or 0
            for slotID = 1, numSlots do
                if not C_Container.GetContainerItemInfo(bagID, slotID) then
                    return bagID, slotID
                end
            end
        end
    end
    return nil
end

-- ---------------------------------------------------------------------------
-- Relocation state machine
-- ---------------------------------------------------------------------------

local pending = nil
local watcher = nil

local function clearPending()
    pending = nil
    if watcher then
        watcher:UnregisterAllEvents()
    end
end

-- Second half of the sequence: the server has confirmed the move, so the bag
-- now really is outside the bag it replaces and the equip is legal.
local function finishRelocate()
    local job = pending
    clearPending()
    if not job then
        return
    end

    local info = C_Container.GetContainerItemInfo(job.toBag, job.toSlot)
    if not (info and info.itemID == job.itemID) then
        say("bag swap aborted -- the bag is no longer where it was moved to.")
        return
    end

    C_Container.PickupContainerItem(job.toBag, job.toSlot)
    PutItemInBag(job.inventorySlotID)
end

local function ensureWatcher()
    if watcher then
        return watcher
    end
    watcher = CreateFrame("Frame")
    watcher:SetScript("OnEvent", function()
        finishRelocate()
    end)
    return watcher
end

-- First half: take the bag out of the bag it is trapped in. The two pickups are
-- one move -- pick the bag up, put it down in the free slot -- and the result
-- only lands after a server round-trip, which is why the equip has to wait for
-- BAG_UPDATE_DELAYED rather than run on the next line.
local function beginRelocate(fromBag, fromSlot, itemID, inventorySlotID)
    local toBag, toSlot = AddonNS.BagSwap.FindFreeSlotOutside(fromBag)
    if not toBag then
        say("cannot swap this bag -- it is inside the bag it would replace, and there is no free slot in another bag to move it to first.")
        return
    end

    pending = {
        toBag = toBag,
        toSlot = toSlot,
        itemID = itemID,
        inventorySlotID = inventorySlotID,
    }

    C_Container.PickupContainerItem(fromBag, fromSlot)
    C_Container.PickupContainerItem(toBag, toSlot)

    ensureWatcher():RegisterEvent("BAG_UPDATE_DELAYED")
    C_Timer.After(RELOCATE_TIMEOUT, function()
        if pending then
            clearPending()
            say("bag swap timed out. The bag was moved out of the way; click it onto the slot again.")
        end
    end)
end

-- ---------------------------------------------------------------------------
-- Hooks
-- ---------------------------------------------------------------------------

-- PreClick only records what is on the cursor, because PostClick cannot: by
-- then Blizzard's PutItemInBag has consumed it. Nothing is decided here.
local function onBagSlotPreClick(self)
    self.myBagsSwapCursorItemID = nil
    if IsModifiedClick() then
        return
    end
    local infoType, itemID = GetCursorInfo()
    if infoType == "item" and itemID then
        self.myBagsSwapCursorItemID = itemID
    end
end

local function onBagSlotPostClick(self)
    local itemID = self.myBagsSwapCursorItemID
    self.myBagsSwapCursorItemID = nil
    if not itemID or pending then
        return
    end

    local targetBagID = self:GetBagID()
    local trappedSlot = AddonNS.BagSwap.FindItemSlotInBag(targetBagID, itemID)
    if not trappedSlot then
        -- The bag came from somewhere else, so the equip was legal and is
        -- already on its way. Nothing to do.
        return
    end

    beginRelocate(targetBagID, trappedSlot, itemID, self:GetID())
end

function AddonNS.BagSwap.Install()
    for _, name in ipairs(BAG_SLOT_NAMES) do
        local slot = _G[name]
        if slot and not slot.myBagsSwapHooked then
            slot.myBagsSwapHooked = true
            slot:HookScript("PreClick", onBagSlotPreClick)
            slot:HookScript("PostClick", onBagSlotPostClick)
        end
    end
end

-- The bag-slot buttons come from Blizzard_MainMenuBarBagButtons, which is not
-- guaranteed to exist when this file runs.
local loader = CreateFrame("Frame")
loader:RegisterEvent("PLAYER_LOGIN")
loader:SetScript("OnEvent", function()
    AddonNS.BagSwap.Install()
end)

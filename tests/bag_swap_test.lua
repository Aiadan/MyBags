-- Covers the two pure lookups bagSwap.lua bases its decision on. The cursor,
-- click and server-round-trip plumbing is verified in game, not here.

local containers = {}

_G.C_Container = {
    GetContainerNumSlots = function(bagID)
        local bag = containers[bagID]
        return bag and bag.size or 0
    end,
    GetContainerItemInfo = function(bagID, slotID)
        local bag = containers[bagID]
        local itemID = bag and bag.items and bag.items[slotID]
        if not itemID then
            return nil
        end
        return { itemID = itemID }
    end,
    PickupContainerItem = function() end,
}

_G.Enum = {
    BagIndex = {
        Backpack = 0,
        ReagentBag = 5,
    },
}

_G.Constants = {
    InventoryConstants = {
        NumBagSlots = 4,
    },
}

_G.C_Timer = { After = function() end }
_G.CreateFrame = function()
    return {
        RegisterEvent = function() end,
        UnregisterAllEvents = function() end,
        SetScript = function() end,
    }
end
_G.GetCursorInfo = function() return nil end
_G.IsModifiedClick = function() return false end
_G.PutItemInBag = function() end

local addonEnv = {}
local chunk = assert(loadfile("bagSwap.lua"))
chunk("MyBags", addonEnv)

local BagSwap = addonEnv.BagSwap

local function assertEqual(actual, expected, message)
    if actual ~= expected then
        error(string.format("%s: expected %s, got %s", message or "assertion failed",
            tostring(expected), tostring(actual)), 2)
    end
end

local passed = 0
local function test(name, fn)
    fn()
    passed = passed + 1
    print("ok - " .. name)
end

-- A bag whose slots are all empty unless listed in items.
local function bag(size, items)
    return { size = size, items = items or {} }
end

test("finds the trapped bag inside the target bag", function()
    containers = {
        [0] = bag(16),
        [2] = bag(30, { [1] = 240161 }),
    }
    assertEqual(BagSwap.FindItemSlotInBag(2, 240161), 1, "should report the slot holding the bag")
end)

test("reports nothing when the bag is not inside the target bag", function()
    containers = {
        [0] = bag(16, { [3] = 240161 }),
        [2] = bag(30),
    }
    assertEqual(BagSwap.FindItemSlotInBag(2, 240161), nil, "should not match a bag held elsewhere")
end)

test("ignores a different item occupying the target bag", function()
    containers = {
        [2] = bag(30, { [1] = 999999 }),
    }
    assertEqual(BagSwap.FindItemSlotInBag(2, 240161), nil, "should match on itemID, not occupancy")
end)

test("finds a free slot in another bag", function()
    containers = {
        [0] = bag(2, { [1] = 111, [2] = 222 }),
        [1] = bag(2, { [1] = 333 }),
        [2] = bag(30),
    }
    local freeBag, freeSlot = BagSwap.FindFreeSlotOutside(2)
    assertEqual(freeBag, 1, "should skip the full backpack")
    assertEqual(freeSlot, 2, "should return the first free slot in that bag")
end)

test("never relocates into the bag being replaced", function()
    containers = {
        [0] = bag(1, { [1] = 111 }),
        [1] = bag(1, { [1] = 222 }),
        [2] = bag(30),
    }
    local freeBag = BagSwap.FindFreeSlotOutside(2)
    assertEqual(freeBag, nil, "bag 2 is wide open but is the one being replaced")
end)

test("never relocates into the reagent bag", function()
    containers = {
        [0] = bag(1, { [1] = 111 }),
        [5] = bag(30),
    }
    local freeBag = BagSwap.FindFreeSlotOutside(2)
    assertEqual(freeBag, nil, "the reagent bag only accepts reagents")
end)

test("relocating out of the backpack works too", function()
    containers = {
        [0] = bag(30, { [1] = 240161 }),
        [3] = bag(4),
    }
    local freeBag, freeSlot = BagSwap.FindFreeSlotOutside(0)
    assertEqual(freeBag, 3, "should skip the backpack when it is the target")
    assertEqual(freeSlot, 1, "should take the first free slot")
end)

print(string.format("%d test(s) passed", passed))

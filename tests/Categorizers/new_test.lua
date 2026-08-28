local removedBag = nil
local removedSlot = nil
local triggeredEventName = nil
local triggeredEventCategorizer = nil
local triggeredEventLog = {}

-- Blizzard's flag is modelled as real per-slot state, defaulting to "new",
-- so the login baseline's RemoveNewItem calls are observable.
local blizzardNewFlags = setmetatable({}, {
  __index = function(self, bagID)
    local bag = setmetatable({}, { __index = function() return true end })
    self[bagID] = bag
    return bag
  end,
})

C_NewItems = {
  RemoveNewItem = function(bagID, slotIndex)
    removedBag = bagID
    removedSlot = slotIndex
    blizzardNewFlags[bagID][slotIndex] = false
  end,
  IsNewItem = function(bagID, slotIndex)
    return blizzardNewFlags[bagID][slotIndex]
  end,
  ClearAll = function() end,
}

Enum = Enum or { BagIndex = { ReagentBag = 5, Bank = -1, ReagentBank = -3 } }
-- Bag 2 holds one item that was already there before login.
C_Container = C_Container or {
  GetContainerNumSlots = function(bagID) return bagID == 2 and 12 or 0 end,
  GetContainerItemID = function(bagID, slotIndex)
    if bagID == 2 and slotIndex == 11 then return 19019 end
    return nil
  end,
  GetContainerItemInfo = function(bagID, slotIndex)
    if bagID == 2 and slotIndex == 11 then return { itemID = 19019, stackCount = 1 } end
    return nil
  end,
}

local now = 1000
function GetTime()
  return now
end
function GetInventoryItemID()
  return nil
end

local registeredCategorizer = nil
local registeredEvents = {}
local addonEnv = {
  NewItemsSettings = {
    IsEnabled = function()
      return true
    end,
  },
  Const = {
    Events = {
      CATEGORIZER_CATEGORIES_UPDATED = "CATEGORIZER_CATEGORIES_UPDATED",
      CATEGORY_RULES_CHANGED = "CATEGORY_RULES_CHANGED",
    },
  },
  Categories = {
    RegisterCategorizer = function(_, _, categorizer)
      registeredCategorizer = categorizer
    end,
  },
  Events = {
    RegisterEvent = function(_, eventName, handler)
      registeredEvents[eventName] = registeredEvents[eventName] or {}
      table.insert(registeredEvents[eventName], handler)
    end,
    TriggerCustomEvent = function(_, eventName, categorizer)
      triggeredEventName = eventName
      triggeredEventCategorizer = categorizer
      table.insert(triggeredEventLog, eventName)
    end,
  },
  printDebug = function() end,
}

local chunk = assert(loadfile("Categorizers/new.lua"))
chunk("MyBags", addonEnv)

local list = registeredCategorizer:ListCategories()
assert(#list == 1, "new categorizer exposes one category")
local newCategory = list[1]
assert(newCategory ~= nil, "new category exists")

local fakeButton = {
  GetBagID = function() return 2 end,
  GetID = function() return 11 end,
}

local function fire(eventName, ...)
  for _, handler in ipairs(registeredEvents[eventName] or {}) do
    handler(eventName, ...)
  end
end

-- Login: items already in the bags must never land in the New category,
-- whatever Blizzard's flag says.
fire("PLAYER_LOGIN")
assert(registeredCategorizer:Categorize(19019, fakeButton) == nil,
  "Categorize returns nil for an item present at login")
assert(C_NewItems.IsNewItem(2, 11) == false,
  "login baseline clears Blizzard's new flag for slots present at login")

-- A late bag-data batch during the login burst must not read as an arrival.
blizzardNewFlags[2][11] = true
fire("BAG_UPDATE", 2)
assert(registeredCategorizer:Categorize(19019, fakeButton) == nil,
  "Categorize returns nil for a bag update inside the login settle window")
assert(registeredCategorizer:IsConsideredNew(2, 11, 19019) == false,
  "IsConsideredNew is false inside the login settle window")

-- After the burst settles, genuinely new items work as before.
now = now + 60
blizzardNewFlags[2][11] = true

local categorized = registeredCategorizer:Categorize(19019, fakeButton)
assert(categorized == newCategory, "Categorize returns new category when enabled and Blizzard marks item new")

addonEnv.NewItemsSettings.IsEnabled = function()
  return false
end
local disabledCategorized = registeredCategorizer:Categorize(19019, fakeButton)
assert(disabledCategorized == nil, "Categorize returns nil when new categorizer is disabled")

addonEnv.NewItemsSettings.IsEnabled = function()
  return true
end
newCategory:OnItemUnassigned(19019, {
  pickedItemButton = fakeButton,
})

assert(removedBag == 2, "OnItemUnassigned uses context button bag id")
assert(removedSlot == 11, "OnItemUnassigned uses context button slot index")

local refreshed = registeredCategorizer:OnRightClick()
assert(refreshed == true, "OnRightClick reports refresh required")
assert(triggeredEventName == addonEnv.Const.Events.CATEGORIZER_CATEGORIES_UPDATED, "OnRightClick triggers categorizer updated event")
assert(triggeredEventCategorizer == registeredCategorizer, "OnRightClick passes New categorizer as event payload")
assert(triggeredEventLog[1] == addonEnv.Const.Events.CATEGORY_RULES_CHANGED, "OnRightClick fires CATEGORY_RULES_CHANGED before CATEGORIZER_CATEGORIES_UPDATED so panel cache versions bump first")
assert(triggeredEventLog[2] == addonEnv.Const.Events.CATEGORIZER_CATEGORIES_UPDATED, "OnRightClick fires CATEGORIZER_CATEGORIES_UPDATED second")

-- Arrival order: the New category lists items in the order they became new.
local function newItemButton(bagID, slotIndex, itemID)
  return {
    _myBagsItemId = itemID,
    GetBagID = function() return bagID end,
    GetID = function() return slotIndex end,
  }
end

local firstArrival = newItemButton(2, 13, 3001)
local secondArrival = newItemButton(2, 11, 3002)
local thirdArrival = newItemButton(2, 12, 3003)

-- The login baseline cleared Blizzard's flag for every existing slot, so
-- re-raise it per slot to model three separate arrivals.
blizzardNewFlags[2][13] = true
registeredCategorizer:Categorize(3001, firstArrival)
blizzardNewFlags[2][11] = true
registeredCategorizer:Categorize(3002, secondArrival)
blizzardNewFlags[2][12] = true
registeredCategorizer:Categorize(3003, thirdArrival)
-- A second pass over an already-marked slot must not re-date the item.
registeredCategorizer:Categorize(3001, firstArrival)

local buttons = { thirdArrival, firstArrival, secondArrival }
registeredCategorizer:SortItemButtonsByArrival(buttons)
assert(buttons[1] == firstArrival, "oldest arrival sorts first")
assert(buttons[2] == secondArrival, "second arrival sorts second")
assert(buttons[3] == thirdArrival, "newest arrival sorts last")

-- A slot only Blizzard flagged, with no recorded sequence, sorts last.
local unsequenced = newItemButton(3, 4, 3004)
local mixed = { unsequenced, secondArrival, firstArrival }
registeredCategorizer:SortItemButtonsByArrival(mixed)
assert(mixed[1] == firstArrival, "recorded arrivals keep their order ahead of unsequenced slots")
assert(mixed[2] == secondArrival, "recorded arrivals keep their order ahead of unsequenced slots")
assert(mixed[3] == unsequenced, "slot without a recorded sequence sorts last")

-- Leaving the category wipes the recorded arrival order.
newCategory:OnItemUnassigned(3001, { pickedItemButton = firstArrival })
local afterUnassign = { firstArrival, thirdArrival }
registeredCategorizer:SortItemButtonsByArrival(afterUnassign)
assert(afterUnassign[1] == thirdArrival, "an unassigned item loses its arrival order and sorts last")
assert(afterUnassign[2] == firstArrival, "an unassigned item loses its arrival order and sorts last")

-- Verifies categoriesColumnAssignment.lua dispatches per-category items
-- to AddonNS.SortOrder when a comparator is registered, falls back to the
-- default SortOrder comparator when no per-category one exists, and only
-- defers to AddonNS.ItemsOrder when neither comparator is available.
--
-- Regression guard: merge 13bf6dc dropped the SortOrder dispatch in
-- addCategoryToColumn, leaving compiled comparators uninvoked at layout time.

local addonEnv = {
    Const = {
        Events = {
            CUSTOM_CATEGORY_DELETED = "CUSTOM_CATEGORY_DELETED",
            CUSTOM_CATEGORY_CREATED = "CUSTOM_CATEGORY_CREATED",
            CATEGORY_MOVED = "CATEGORY_MOVED",
            CATEGORY_MOVED_TO_COLUMN = "CATEGORY_MOVED_TO_COLUMN",
        },
        DEFAULT_NUM_COLUMNS = 3,
        MIN_NUM_COLUMNS = 3,
        MAX_NUM_COLUMNS = 8,
        UNASSIGNE_CATEGORY_DB_STORAGE_NAME = "UNASSIGNED",
    },
    Events = {
        RegisterCustomEvent = function() end,
        RegisterEvent = function() end,
        OnInitialize = function(_, fn) fn() end,
        TriggerCustomEvent = function() end,
    },
    printDebug = function() end,
    itemButtonPlaceholder = {},
}

dofile("utils/orderedMap.lua")
local storeChunk = assert(loadfile("categoryStore.lua"))
storeChunk("MyBags", addonEnv)
addonEnv.CategoryStore:LoadOrBootstrap({})

addonEnv.Collapsed = { isCollapsed = function() return false end }

addonEnv.Categories = addonEnv.Categories or {}
function addonEnv.Categories:GetConstantCategories(_) return {} end

local sortOrderState = {
    perCategoryComparators = {},
    defaultComparator = nil,
    sortItemButtonsCalls = 0,
}

addonEnv.SortOrder = {}
function addonEnv.SortOrder:GetCompiledSortComparator(rawId)
    return sortOrderState.perCategoryComparators[rawId]
end
function addonEnv.SortOrder:GetDefaultCompiledSortComparator()
    return sortOrderState.defaultComparator
end
function addonEnv.SortOrder:SortItemButtons(list, _comparator)
    sortOrderState.sortItemButtonsCalls = sortOrderState.sortItemButtonsCalls + 1
    -- Reverse in place so callers can observe that this path executed.
    local n = #list
    for i = 1, math.floor(n / 2) do
        list[i], list[n - i + 1] = list[n - i + 1], list[i]
    end
end

local newArrivalState = { sortCalls = 0 }
addonEnv.NewItemCategorizer = {}
function addonEnv.NewItemCategorizer:SortItemButtonsByArrival(list)
    newArrivalState.sortCalls = newArrivalState.sortCalls + 1
    -- Reverse in place so callers can observe that this path executed.
    local n = #list
    for i = 1, math.floor(n / 2) do
        list[i], list[n - i + 1] = list[n - i + 1], list[i]
    end
end

local itemsOrderState = { sortCalls = 0 }
addonEnv.ItemsOrder = {}
function addonEnv.ItemsOrder:Sort(_list)
    itemsOrderState.sortCalls = itemsOrderState.sortCalls + 1
    -- Intentional no-op: leaves order untouched so callers can observe this path.
end

local columnsChunk = assert(loadfile("categoriesColumnAssignment.lua"))
columnsChunk("MyBags", addonEnv)

local function makeCategory(id)
    return {
        id = id,
        GetId = function(self) return self.id end,
        GetName = function(self) return self.id end,
        IsProtected = function() return false end,
    }
end

local category = makeCategory("cus-1")

local function resetForCase()
    addonEnv.CategoryStore:SetLayoutColumns({ { "cus-1" }, {}, {} }, "bag")
    addonEnv.Categories:ReloadRuntimeColumnsFromStore("bag")
    sortOrderState.perCategoryComparators = {}
    sortOrderState.defaultComparator = nil
    sortOrderState.sortItemButtonsCalls = 0
    itemsOrderState.sortCalls = 0
    newArrivalState.sortCalls = 0
end

local function freshButtons()
    return { { id = 1 }, { id = 2 }, { id = 3 } }
end

-- Case 1: per-category comparator wins over both default and ItemsOrder.
do
    resetForCase()
    sortOrderState.perCategoryComparators["1"] = function(a, b) return a.id < b.id end
    local items = freshButtons()
    local original = { items[1], items[2], items[3] }
    local arranged = { [category] = items }
    local assignments = addonEnv.Categories:ArrangeCategoriesIntoColumns(arranged, "bag")
    local stored = assignments[1][1].items
    assert(sortOrderState.sortItemButtonsCalls == 1,
        "per-category: SortItemButtons should be invoked exactly once, got "
        .. tostring(sortOrderState.sortItemButtonsCalls))
    assert(itemsOrderState.sortCalls == 0,
        "per-category: ItemsOrder.Sort must not be invoked when a comparator exists")
    assert(stored[1] == original[3] and stored[2] == original[2] and stored[3] == original[1],
        "per-category: items must reflect the SortOrder path's reversal, not ItemsOrder's no-op")
end

-- Case 2: default comparator runs when there is no per-category comparator.
do
    resetForCase()
    sortOrderState.defaultComparator = function(a, b) return a.id < b.id end
    local items = freshButtons()
    local original = { items[1], items[2], items[3] }
    local arranged = { [category] = items }
    local assignments = addonEnv.Categories:ArrangeCategoriesIntoColumns(arranged, "bag")
    local stored = assignments[1][1].items
    assert(sortOrderState.sortItemButtonsCalls == 1,
        "default fallback: SortItemButtons should be invoked exactly once")
    assert(itemsOrderState.sortCalls == 0,
        "default fallback: ItemsOrder.Sort must not run when a default comparator exists")
    assert(stored[1] == original[3] and stored[3] == original[1],
        "default fallback: items must reflect the SortOrder path's reversal")
end

-- Case 3: ItemsOrder is the only sort path when no comparators are configured.
do
    resetForCase()
    local items = freshButtons()
    local original = { items[1], items[2], items[3] }
    local arranged = { [category] = items }
    local assignments = addonEnv.Categories:ArrangeCategoriesIntoColumns(arranged, "bag")
    local stored = assignments[1][1].items
    assert(sortOrderState.sortItemButtonsCalls == 0,
        "no comparator: SortItemButtons must not run")
    assert(itemsOrderState.sortCalls == 1,
        "no comparator: ItemsOrder.Sort must run exactly once")
    assert(stored[1] == original[1] and stored[2] == original[2] and stored[3] == original[3],
        "no comparator: ItemsOrder.Sort no-op stub must leave the original order intact")
end

-- Case 4: the protected "New" category always sorts by arrival order, even
-- when a default sort expression is configured.
do
    resetForCase()
    local newCategory = makeCategory("new-singleton")
    addonEnv.CategoryStore:SetLayoutColumns({ { "new-singleton" }, {}, {} }, "bag")
    addonEnv.Categories:ReloadRuntimeColumnsFromStore("bag")
    sortOrderState.defaultComparator = function(a, b) return a.id < b.id end
    local items = freshButtons()
    local original = { items[1], items[2], items[3] }
    local arranged = { [newCategory] = items }
    local assignments = addonEnv.Categories:ArrangeCategoriesIntoColumns(arranged, "bag")
    local stored = assignments[1][1].items
    assert(newArrivalState.sortCalls == 1,
        "new category: SortItemButtonsByArrival should be invoked exactly once")
    assert(sortOrderState.sortItemButtonsCalls == 0,
        "new category: the default comparator must not reorder arrival order")
    assert(itemsOrderState.sortCalls == 0,
        "new category: manual item order must not apply")
    assert(stored[1] == original[3] and stored[3] == original[1],
        "new category: items must reflect the arrival-sort path's reversal")
end

print("columns_sort_dispatch_test: ok")

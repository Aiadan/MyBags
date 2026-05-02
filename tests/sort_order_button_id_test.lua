-- Regression: SortOrder:SortItemButtons relies on every button carrying
-- a cached itemID at `_myBagsItemId` so it can build a payloadMap before
-- handing the comparator each pair. The addon-owned bag/bank panels
-- forgot to populate this field on their pooled buttons (bagView.lua,
-- bankPanel.lua); without it the payloadMap stayed empty for every entry,
-- the comparator branch never fired, AND the `idA < idB` fallback also
-- skipped because both ids were nil -- so table.sort silently no-op'd
-- and "main sort by iLvl DESC" looked broken regardless of clause.
--
-- Pipeline note: SortItemButtons' comparator is intentionally inverted
-- relative to the user-facing direction (see sortOrder.lua:96-101) and
-- the consumers in placeColumn reverse-iterate the sorted list (see
-- bagView.lua / bankPanel.lua: `for j = #items, 1, -1`). Inversion +
-- reverse-iteration cancel, producing the correct display order. This
-- test simulates that consumer-side reverse iteration so assertions
-- reflect what the user actually sees, not the intermediate sorted form.

local addonEnv = {
    Const = {
        Events = {},
    },
    Events = {
        TriggerCustomEvent = function() end,
    },
    itemButtonPlaceholder = {},
    CustomCategories = {},
}

-- Stand-in retriever map: SortOrder:ParseSortExpression looks up clause
-- attributes against AddonNS.QueryCategories.RetrieversByLowerName. The
-- real registration lives in Categorizers/custom/query.lua, but for this
-- unit test we only need a tiny set so we can validate ilvl and itemName
-- in both directions.
local function genericRetriever(name)
    return function(payload) return payload[name] end
end
addonEnv.QueryCategories = {
    RetrieversByLowerName = {
        ilvl = { type = "NUMBER", func = genericRetriever("ilvl") },
        itemname = { type = "STRING", func = genericRetriever("itemName") },
    },
}

-- Realistic payload table the real GetItemQueryPayload would return.
local payloadsByItemId = {
    [101] = { itemName = "Charlie", ilvl = 214 },
    [102] = { itemName = "Alpha",   ilvl = 237 },
    [103] = { itemName = "Bravo",   ilvl = 220 },
}

local payloadCallsByItemId = {}
function addonEnv.CustomCategories:GetItemQueryPayload(itemId, _itemButton)
    payloadCallsByItemId[itemId] = (payloadCallsByItemId[itemId] or 0) + 1
    return payloadsByItemId[itemId]
end

local sortOrderChunk = assert(loadfile("Categorizers/custom/sortOrder.lua"))
sortOrderChunk("MyBags", addonEnv)

local SortOrder = addonEnv.SortOrder

local function assertTrue(condition, message)
    if not condition then
        error(message or "assertion failed", 2)
    end
end

-- Mirrors placeColumn's reverse-iteration in bagView.lua/bankPanel.lua.
-- placeColumn iterates `for j = #items, 1, -1` while building each row,
-- so the user-visible order is the SortItemButtons output reversed.
local function displayOrder(buttons)
    local out = {}
    for j = #buttons, 1, -1 do
        out[#out + 1] = buttons[j].name
    end
    return out
end

local function joinNames(names)
    return table.concat(names, ",")
end

-- Three buttons, deliberately given itemIds in an order that does NOT
-- match either ilvl ASC or DESC -- so a no-op sort is detectable.
local function freshButtons()
    return {
        { name = "Charlie", _myBagsItemId = 101 },
        { name = "Alpha",   _myBagsItemId = 102 },
        { name = "Bravo",   _myBagsItemId = 103 },
    }
end

local function assertOrder(buttons, expected, label)
    local actual = displayOrder(buttons)
    for i, name in ipairs(expected) do
        assertTrue(actual[i] == name,
            label .. ": expected " .. joinNames(expected)
            .. " got " .. joinNames(actual))
    end
end

-- Case 1: ilvl DESC with _myBagsItemId populated -> highest ilvl first.
do
    payloadCallsByItemId = {}
    local comparator, err = SortOrder:CompileSortComparator("ilvl DESC")
    assertTrue(err == nil, "compile should succeed: " .. tostring(err))
    assertTrue(comparator ~= nil, "comparator should be returned for non-empty expression")

    local buttons = freshButtons()
    SortOrder:SortItemButtons(buttons, comparator)
    assertOrder(buttons, { "Alpha", "Bravo", "Charlie" }, "ilvl DESC")

    assertTrue(payloadCallsByItemId[101] and payloadCallsByItemId[102]
        and payloadCallsByItemId[103],
        "GetItemQueryPayload should be called once per button to populate the payloadMap")
end

-- Case 2: ilvl ASC with _myBagsItemId populated -> lowest ilvl first.
do
    local comparator = SortOrder:CompileSortComparator("ilvl ASC")
    local buttons = freshButtons()
    SortOrder:SortItemButtons(buttons, comparator)
    assertOrder(buttons, { "Charlie", "Bravo", "Alpha" }, "ilvl ASC")
end

-- Case 3: itemName ASC with _myBagsItemId populated -> alphabetical.
do
    local comparator = SortOrder:CompileSortComparator("itemName ASC")
    local buttons = freshButtons()
    SortOrder:SortItemButtons(buttons, comparator)
    assertOrder(buttons, { "Alpha", "Bravo", "Charlie" }, "itemName ASC")
end

-- Case 4: itemName DESC with _myBagsItemId populated -> reverse alphabetical.
do
    local comparator = SortOrder:CompileSortComparator("itemName DESC")
    local buttons = freshButtons()
    SortOrder:SortItemButtons(buttons, comparator)
    assertOrder(buttons, { "Charlie", "Bravo", "Alpha" }, "itemName DESC")
end

-- Case 5: regression for the exact bug we fixed -- buttons missing
-- _myBagsItemId leave the comparator unable to look up payloads, AND the
-- fallback `idA < idB` branch is also nil-id'd, so table.sort silently
-- leaves the input untouched. If/when SortItemButtons gains a fail-fast
-- guard for this state, this test must be updated to reflect the new
-- contract (currently documents the foot-gun that bit the bag/bank panels).
do
    local comparator = SortOrder:CompileSortComparator("ilvl DESC")
    local buttons = {
        { name = "Charlie" }, -- no _myBagsItemId
        { name = "Alpha"   }, -- no _myBagsItemId
        { name = "Bravo"   }, -- no _myBagsItemId
    }
    local namesBefore = {}
    for i, b in ipairs(buttons) do namesBefore[i] = b.name end
    SortOrder:SortItemButtons(buttons, comparator)
    for i, b in ipairs(buttons) do
        assertTrue(b.name == namesBefore[i],
            "without _myBagsItemId on buttons, SortItemButtons must silently no-op"
            .. " (slot " .. i .. " expected " .. namesBefore[i]
            .. " got " .. tostring(b.name) .. ")")
    end
end

-- Case 6: short-list guard (#list <= 1) returns without consulting payload.
-- Establishes that the function tolerates degenerate input -- important
-- because real bag categories are often single-item.
do
    payloadCallsByItemId = {}
    local comparator = SortOrder:CompileSortComparator("ilvl DESC")
    local empty = {}
    SortOrder:SortItemButtons(empty, comparator)
    assertTrue(#empty == 0, "empty list stays empty")

    local single = { { name = "Solo", _myBagsItemId = 101 } }
    SortOrder:SortItemButtons(single, comparator)
    assertTrue(single[1].name == "Solo", "single-item list stays as-is")
    assertTrue(payloadCallsByItemId[101] == nil,
        "single-item fast path must not invoke GetItemQueryPayload")
end

-- Case 7: itemButtonPlaceholder sentinel short-circuits before payload work.
-- Collapsed categories pass `{ itemButtonPlaceholder }`; sort must skip them.
do
    payloadCallsByItemId = {}
    local comparator = SortOrder:CompileSortComparator("ilvl DESC")
    local list = { addonEnv.itemButtonPlaceholder, { name = "Real", _myBagsItemId = 101 } }
    SortOrder:SortItemButtons(list, comparator)
    assertTrue(list[1] == addonEnv.itemButtonPlaceholder,
        "placeholder sentinel must keep its leading slot")
    assertTrue(payloadCallsByItemId[101] == nil,
        "placeholder short-circuit must skip the payload-map build entirely")
end

print("sort_order_button_id_test: ok")

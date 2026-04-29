local addonEnv = {
  Const = { Events = {
    CATEGORIZER_CATEGORIES_UPDATED = "CATEGORIZER_CATEGORIES_UPDATED",
    CUSTOM_CATEGORY_RENAMED = "CUSTOM_CATEGORY_RENAMED",
    CUSTOM_CATEGORY_DELETED = "CUSTOM_CATEGORY_DELETED",
  }},
  Events = {
    OnInitialize = function() end,
    RegisterCustomEvent = function() end,
    TriggerCustomEvent = function() end,
  },
  Categories = {
    RegisterCategorizer = function() end,
  },
  CustomCategories = {
    GetQuery = function() return "" end,
    SetQuery = function() end,
    GetQueryCategoryRawIds = function() return {} end,
  },
  printDebug = function() end,
}

local queryChunk = assert(loadfile("Categorizers/custom/query.lua"))
queryChunk("MyBags", addonEnv)

local Query = addonEnv._Test.Query
local testItem1 = {
  itemName = "Epic",
  description = "Recovered from a mysterious vault",
  onUseDescription = "Teleports the caster to a hidden vault",
  isCraftingReagent = true,
  itemType = 3,
  ilvl = 120,
  isAnimaItem = true,
  isArtifactPowerItem = false,
  isCorruptedItem = false,
  isWarbound = true,
  isTransmogCollected = true,
}

local testItem2 = { itemType = 4 }
local testItem3 = { itemName = "Epic Sword of Trials", itemType = 3 }
local testItem4 = { itemName = "Epic Shield" }

local testCases = {
  {
    name = "matches itemType 3 with spaces",
    query = "itemType !=4 or itemType != 5 and itemType = 3",
    item = testItem1,
    expected = true,
  },
  {
    name = "rejects itemType 4",
    query = "itemType !=4 or itemType != 5 and itemType = 3",
    item = testItem2,
    expected = false,
  },
  {
    name = "parses without spaces",
    query = "itemType=3",
    item = testItem1,
    expected = true,
  },
  {
    name = "accepts uppercase operators",
    query = "itemType=3 OR itemType=4",
    item = testItem2,
    expected = true,
  },
  {
    name = "accepts case-insensitive attribute names",
    query = "ITEMTYPE = 3 and ItemName = \"Epic Sword\"",
    item = testItem3,
    expected = true,
  },
  {
    name = "keeps unquoted itemName pattern behavior",
    query = "itemName = Epic.*",
    item = testItem3,
    expected = true,
  },
  {
    name = "supports quoted multi-word itemName",
    query = "itemName = \"Epic Sword\"",
    item = testItem3,
    expected = true,
  },
  {
    name = "supports case-insensitive string matching",
    query = "itemName = \"epic sword\"",
    item = testItem3,
    expected = true,
  },
  {
    name = "treats quoted value as pattern",
    query = "itemName = \"Epic.*\"",
    item = testItem3,
    expected = true,
  },
  {
    name = "supports operators inside quoted itemName text",
    query = "itemName = \"Epic OR Sword\" OR itemName = \"Epic Shield\"",
    item = testItem4,
    expected = true,
  },
  {
    name = "numeric comparisons treat missing value as non-match instead of error",
    query = "questid > 0",
    item = testItem2,
    expected = false,
  },
  {
    name = "supports isAnimaItem boolean field",
    query = "isAnimaItem = true",
    item = testItem1,
    expected = true,
  },
  {
    name = "supports isArtifactPowerItem boolean field",
    query = "isArtifactPowerItem = true",
    item = testItem1,
    expected = false,
  },
  {
    name = "supports isCorruptedItem boolean field",
    query = "isCorruptedItem != true",
    item = testItem1,
    expected = true,
  },
  {
    name = "supports isTransmogCollected boolean field",
    query = "isTransmogCollected = true",
    item = testItem1,
    expected = true,
  },
  {
    name = "supports isWarbound boolean field",
    query = "isWarbound = true",
    item = testItem1,
    expected = true,
  },
  -- Regression: the built-in `Warbound` group uses `isWarbound = true AND isBound = false`
  -- to catch warbound items that have NOT yet been soulbound. The payload producer in
  -- Categorizers/custom.lua:buildQueryPayload must report isBound from the raw API flag
  -- so that, once a warbound item is equipped (also becoming soulbound), it falls out of
  -- this group. A previous "tightening" forced isBound=false for any warbound item, which
  -- pinned equipped warbound gear to this group permanently.
  {
    name = "Warbound query matches freshly looted warbound item",
    query = "isWarbound = true AND isBound = false",
    item = { isWarbound = true, isBound = false },
    expected = true,
  },
  {
    name = "Warbound query rejects warbound item that has become soulbound",
    query = "isWarbound = true AND isBound = false",
    item = { isWarbound = true, isBound = true },
    expected = false,
  },
  {
    name = "Warbound query rejects ordinary soulbound item",
    query = "isWarbound = true AND isBound = false",
    item = { isWarbound = false, isBound = true },
    expected = false,
  },
  {
    name = "supports description string field with quoted pattern",
    query = "description = \"mysterious vault\"",
    item = testItem1,
    expected = true,
  },
  {
    name = "supports case-insensitive description matching",
    query = "description = \"MYSTERIOUS VAULT\"",
    item = testItem1,
    expected = true,
  },
  {
    name = "supports onUseDescription string field with quoted pattern",
    query = "onUseDescription = \"hidden vault\"",
    item = testItem1,
    expected = true,
  },
  {
    name = "supports case-insensitive onUseDescription matching",
    query = "onUseDescription = \"TELEPORTS THE CASTER\"",
    item = testItem1,
    expected = true,
  },
}

for _, case in ipairs(testCases) do
  local compiledQuery, quotedValues = Query.prepare(case.query)
  local evaluateItem = Query.evaluate(compiledQuery, quotedValues)
  assert(evaluateItem(case.item) == case.expected, case.name)
end

local adHocEvaluator = addonEnv.QueryCategories:CompileAdHoc("itemType = 3")
assert(type(adHocEvaluator) == "function", "CompileAdHoc returns evaluator for valid query")
assert(adHocEvaluator(testItem1) == true, "CompileAdHoc evaluator matches valid item")
assert(adHocEvaluator(testItem2) == false, "CompileAdHoc evaluator rejects invalid item")

local invalidAttribute = addonEnv.QueryCategories:CompileAdHoc("unknownAttr = 3")
assert(invalidAttribute == nil, "CompileAdHoc returns nil for unknown attribute")

local invalidComparator = addonEnv.QueryCategories:CompileAdHoc("itemType == 3")
assert(invalidComparator == nil, "CompileAdHoc returns nil for invalid comparator")

local invalidSyntax = addonEnv.QueryCategories:CompileAdHoc("itemType = 3 OR")
assert(invalidSyntax == nil, "CompileAdHoc returns nil for malformed syntax")

local tooltipRows = addonEnv.QueryCategories:GetTooltipAttributeRows({
  stackCount = 0,
  expansionID = 10,
  itemType = 2,
  itemSubType = 15,
  bindType = 2,
  isQuestItem = true,
  hasLoot = false,
  itemName = "",
  description = "Recovered from a mysterious vault",
  onUseDescription = "Teleports the caster to a hidden vault",
  isAnimaItem = true,
  isArtifactPowerItem = false,
  isCorruptedItem = false,
  isWarbound = true,
  isTransmogCollected = true,
})
assert(#tooltipRows >= 6, "GetTooltipAttributeRows returns all non-nil attributes")
local rowByName = {}
for _, row in ipairs(tooltipRows) do
  rowByName[row.name] = row
end
assert(rowByName.expansionID and rowByName.expansionID.meaning == "The War Within", "expansionID meaning is resolved")
assert(rowByName.itemType and rowByName.itemType.meaning == "Weapon", "itemType meaning is resolved")
assert(rowByName.itemSubType and rowByName.itemSubType.meaning == "Dagger", "itemSubType meaning is resolved by itemType")
assert(rowByName.stackCount and rowByName.stackCount.value == 0, "numeric zero values are included")
assert(rowByName.hasLoot and rowByName.hasLoot.value == false, "boolean false values are included")
assert(rowByName.itemName and rowByName.itemName.value == "", "empty string values are included")
assert(rowByName.description and rowByName.description.value == "Recovered from a mysterious vault",
  "description string values are included")
assert(rowByName.onUseDescription and rowByName.onUseDescription.value == "Teleports the caster to a hidden vault",
  "onUseDescription string values are included")
assert(rowByName.isAnimaItem and rowByName.isAnimaItem.value == true, "isAnimaItem boolean values are included")
assert(rowByName.isArtifactPowerItem and rowByName.isArtifactPowerItem.value == false,
  "isArtifactPowerItem false values are included")
assert(rowByName.isCorruptedItem and rowByName.isCorruptedItem.value == false, "isCorruptedItem false values are included")
assert(rowByName.isWarbound and rowByName.isWarbound.value == true, "isWarbound boolean values are included")
assert(rowByName.isTransmogCollected and rowByName.isTransmogCollected.value == true,
  "isTransmogCollected boolean values are included")

local classicRows = addonEnv.QueryCategories:GetTooltipAttributeRows({
  expansionID = 0,
})
local classicExpansionRow = nil
for _, row in ipairs(classicRows) do
  if row.name == "expansionID" then
    classicExpansionRow = row
    break
  end
end
assert(classicExpansionRow ~= nil, "GetTooltipAttributeRows keeps expansionID when value is 0")
assert(classicExpansionRow.meaning == "Classic", "expansionID value 0 meaning is resolved")

local tradegoodsRows = addonEnv.QueryCategories:GetTooltipAttributeRows({
  itemType = 7,
  itemSubType = 18,
})
local tradegoodsSubclassRow = nil
for _, row in ipairs(tradegoodsRows) do
  if row.name == "itemSubType" then
    tradegoodsSubclassRow = row
    break
  end
end
assert(tradegoodsSubclassRow ~= nil, "GetTooltipAttributeRows keeps itemSubType for tradegoods")
assert(tradegoodsSubclassRow.meaning == "Optional Reagents", "tradegoods itemSubType meaning is resolved by itemType")

local noTransmogRows = addonEnv.QueryCategories:GetTooltipAttributeRows({
  itemType = 4,
  isTransmogCollected = nil,
})
local hasTransmogRow = false
for _, row in ipairs(noTransmogRows) do
  if row.name == "isTransmogCollected" then
    hasTransmogRow = true
    break
  end
end
assert(hasTransmogRow == false, "GetTooltipAttributeRows hides isTransmogCollected when payload value is nil")

local order = addonEnv.QueryCategories.TooltipAttributeDefinitions.order
local orderPosByName = {}
for index, name in ipairs(order) do
  orderPosByName[name] = index
end
local previousOrderPos = 0
for _, row in ipairs(tooltipRows) do
  local currentPos = orderPosByName[row.name]
  assert(currentPos ~= nil, "row name exists in tooltip order")
  assert(currentPos > previousOrderPos, "rows follow configured tooltip order")
  previousOrderPos = currentPos
end

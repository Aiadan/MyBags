local addonName, AddonNS = ...

local CustomCategorizer = {}
local CustomCategories = {}
AddonNS.CustomCategories = CustomCategories
AddonNS.UserCategorizer = CustomCategorizer

local CATEGORIZER_ID = "cus"
local STORAGE_KEY = "userCategories"
local STORAGE_SCHEMA_VERSION = 2
local BAG_SCOPE = "bag"
local BANK_CHARACTER_SCOPE = "bank-character"
local BANK_ACCOUNT_SCOPE = "bank-account"
local SCOPE_KEYS = {
    BAG_SCOPE,
    BANK_CHARACTER_SCOPE,
    BANK_ACCOUNT_SCOPE,
}
local RUNTIME_EMPTY_CUSTOM_HEADER_COLOR_PREFIX = "|CFFbbbbbb"
local SELECTED_CUSTOM_CATEGORY_PREFIX = "|cffff2020>>|r "

local assignments = {}
local seenItemInfoRefreshByItemId = {}
local sortedQueryRawIds = nil
local invalidate_sorted_query_raw_ids

local function nowMs()
    return GetTimePreciseSec() * 1000
end

local function shouldProcessItemInfoRefresh(itemId)
    local now = nowMs()
    local last = seenItemInfoRefreshByItemId[itemId]
    if last and (now - last) < 1000 then
        return false
    end
    seenItemInfoRefreshByItemId[itemId] = now
    return true
end

local function normalize_array(source)
    local out = {}
    for _, value in ipairs(source or {}) do
        table.insert(out, value)
    end
    return out
end

local function trim(text)
    return text:match("^%s*(.-)%s*$")
end

local function escape_lua_pattern(text)
    return (text:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
end

local function extractOnUseDescriptionText(itemID)
    if not C_Item.GetItemSpell(itemID) then
        return nil
    end
    local tooltipData = C_TooltipInfo.GetItemByID(itemID)
    if not tooltipData or type(tooltipData.lines) ~= "table" then
        return nil
    end
    local localizedPrefix = trim(ITEM_SPELL_TRIGGER_ONUSE or "")
    if localizedPrefix == "" then
        return nil
    end
    local localizedPrefixPattern = "^" .. escape_lua_pattern(localizedPrefix) .. "%s*(.*)$"
    for index = 1, #tooltipData.lines do
        local line = tooltipData.lines[index]
        local leftText = type(line.leftText) == "string" and trim(line.leftText) or nil
        local rightText = type(line.rightText) == "string" and trim(line.rightText) or nil
        local description = leftText and leftText:match(localizedPrefixPattern) or nil
        if description and description ~= "" then
            return trim(description)
        end
        description = rightText and rightText:match(localizedPrefixPattern) or nil
        if description and description ~= "" then
            return trim(description)
        end
    end
    return nil
end

local function fail(message)
    error(message, 0)
end

local function normalize_scope(scope)
    if scope == nil or scope == "" then
        return BAG_SCOPE
    end
    return tostring(scope)
end

local function scope_from_item_button(itemButton)
    if itemButton and itemButton.MyBagsScope then
        return normalize_scope(itemButton.MyBagsScope)
    end
    return BAG_SCOPE
end

local function scope_is_supported(scope)
    local normalizedScope = normalize_scope(scope)
    for index = 1, #SCOPE_KEYS do
        if SCOPE_KEYS[index] == normalizedScope then
            return true
        end
    end
    return false
end

local function normalize_scope_overrides_from_storage(source)
    if type(source) ~= "table" then
        return nil
    end
    local overrides = nil
    for index = 1, #SCOPE_KEYS do
        local scope = SCOPE_KEYS[index]
        if source[scope] == false then
            overrides = overrides or {}
            overrides[scope] = false
        end
    end
    return overrides
end

local function build_scope_visibility(entry)
    local visibility = {}
    local overrides = entry and entry.scopes or nil
    for index = 1, #SCOPE_KEYS do
        local scope = SCOPE_KEYS[index]
        visibility[scope] = not (overrides and overrides[scope] == false)
    end
    return visibility
end

local function default_priority_for_raw_id(rawId)
    local numeric = tonumber(rawId)
    if not numeric then
        error("Custom category raw id must be numeric for priority: " .. tostring(rawId))
    end
    return math.floor(numeric)
end

local function normalize_priority_from_storage(rawId, priority)
    if priority == nil then
        return nil
    end
    local numeric = tonumber(priority)
    if not numeric then
        return nil
    end
    local normalized = math.floor(numeric)
    if normalized == default_priority_for_raw_id(rawId) then
        return nil
    end
    return normalized
end

local function normalize_priority_override(rawId, priority)
    if priority == nil then
        return nil
    end
    local numeric = tonumber(priority)
    if not numeric then
        error("Custom category priority must be numeric for raw id: " .. tostring(rawId))
    end
    local normalized = math.floor(numeric)
    if normalized == default_priority_for_raw_id(rawId) then
        return nil
    end
    return normalized
end

local function effective_priority_for_raw_id(storage, rawId)
    local entry = storage.categories[rawId]
    if not entry then
        return default_priority_for_raw_id(rawId)
    end
    if entry.priority ~= nil then
        return entry.priority
    end
    return default_priority_for_raw_id(rawId)
end

local function strip_raw_id_prefix(rawOrWrappedId)
    if not rawOrWrappedId then
        return nil
    end
    local raw = tostring(rawOrWrappedId)
    raw = raw:gsub("^cat%-", "")
    raw = raw:gsub("^" .. CATEGORIZER_ID .. "%-", "")
    return raw
end

local function make_empty_storage()
    return {
        schemaVersion = STORAGE_SCHEMA_VERSION,
        id = CATEGORIZER_ID,
        name = "Custom",
        nextId = 0,
        categories = {},
    }
end

local function normalize_storage(storage)
    storage = storage or {}
    storage.schemaVersion = STORAGE_SCHEMA_VERSION
    storage.id = storage.id or CATEGORIZER_ID
    storage.name = storage.name or "Custom"
    storage.categories = storage.categories or {}

    local normalizedCategories = {}
    local maxNumericId = 0
    for rawId, data in pairs(storage.categories) do
        local normalizedRawId = tostring(rawId)
        local entry = type(data) == "table" and data or {}
        normalizedCategories[normalizedRawId] = {
            name = entry.name or "",
            protected = entry.protected == true or nil,
            alwaysVisible = entry.alwaysVisible == true or nil,
            query = (entry.query and entry.query ~= "") and entry.query or nil,
            sortOrder = (entry.sortOrder and entry.sortOrder ~= "") and entry.sortOrder or nil,
            priority = normalize_priority_from_storage(normalizedRawId, entry.priority),
            scopes = normalize_scope_overrides_from_storage(entry.scopes),
            items = normalize_array(entry.items),
        }
        local numeric = tonumber(normalizedRawId)
        if numeric and numeric > maxNumericId then
            maxNumericId = numeric
        end
    end
    storage.categories = normalizedCategories
    local nextId = tonumber(storage.nextId) or 0
    storage.nextId = (nextId > maxNumericId) and nextId or maxNumericId
    return storage
end

local function index_names(storage)
    local byName = {}
    for rawId, data in pairs(storage.categories or {}) do
        if data.name then
            byName[data.name] = rawId
        end
    end
    return byName
end

local function reserve_raw_id(storage, preferredName, nameIndex)
    storage.nextId = (tonumber(storage.nextId) or 0) + 1
    local rawId = tostring(storage.nextId)
    storage.categories[rawId] = storage.categories[rawId] or {
        name = preferredName or "",
        items = {},
    }
    if preferredName and preferredName ~= "" then
        nameIndex[preferredName] = rawId
    end
    return rawId
end

local function migrate_from_current_category_store_shape(db, storage)
    local source = db.categorizers and db.categorizers[CATEGORIZER_ID]
    if type(source) ~= "table" then
        return false
    end
    storage.id = source.id or storage.id
    storage.name = source.name or storage.name
    storage.nextId = tonumber(source.nextId) or 0
    storage.categories = {}
    for rawId, data in pairs(source.categories or {}) do
        storage.categories[tostring(rawId)] = {
            name = data.name or "",
            protected = data.protected == true or nil,
            alwaysVisible = data.alwaysVisible == true or nil,
            query = (data.query and data.query ~= "") and data.query or nil,
            priority = normalize_priority_from_storage(tostring(rawId), data.priority),
            scopes = normalize_scope_overrides_from_storage(data.scopes),
            items = normalize_array(data.items),
        }
    end
    return true
end

local function migrate_from_old_db_shape(db, storage)
    local source = db.categories
    if type(source) ~= "table" or next(source) == nil then
        return false
    end
    storage.categories = {}
    for id, record in pairs(source) do
        local sourceRecord = type(record) == "table" and record or {}
        local rawId = strip_raw_id_prefix(sourceRecord.id or id)
        if rawId then
            storage.categories[rawId] = {
                name = sourceRecord.name or "",
                protected = sourceRecord.protected == true or nil,
                alwaysVisible = sourceRecord.alwaysVisible == true or nil,
                query = (sourceRecord.query and sourceRecord.query ~= "") and sourceRecord.query or nil,
                priority = normalize_priority_from_storage(rawId, sourceRecord.priority),
                scopes = normalize_scope_overrides_from_storage(sourceRecord.scopes),
                items = normalize_array(sourceRecord.items),
            }
        end
    end
    return true
end

local function migrate_from_legacy_global_shape(legacyDb, storage)
    if type(legacyDb) ~= "table" then
        return false
    end
    local legacyCustom = legacyDb.customCategories
    local legacyQueries = legacyDb.queryCategories
    local legacyAlways = legacyDb.categoriesToAlwaysShow
    if type(legacyCustom) ~= "table" and type(legacyQueries) ~= "table" and type(legacyAlways) ~= "table" then
        return false
    end

    storage.categories = {}
    local nameIndex = index_names(storage)

    local function get_or_create(name)
        local rawId = nameIndex[name]
        if rawId and storage.categories[rawId] then
            return rawId
        end
        return reserve_raw_id(storage, name, nameIndex)
    end

    for name, items in pairs(legacyCustom or {}) do
        local rawId = get_or_create(name)
        storage.categories[rawId].items = normalize_array(items)
    end
    for name, query in pairs(legacyQueries or {}) do
        local rawId = get_or_create(name)
        storage.categories[rawId].query = (query and query ~= "") and query or nil
    end
    for name, flag in pairs(legacyAlways or {}) do
        if flag then
            local rawId = get_or_create(name)
            storage.categories[rawId].alwaysVisible = true
        end
    end
    return true
end

local function normalize_layout_custom_ids(db, storage)
    local layout = db.layout
    if type(layout) ~= "table" then
        return
    end
    local bagLayout = layout.bag
    if type(bagLayout) == "table" then
        layout = bagLayout
    end
    layout.columns = layout.columns or {}
    layout.collapsed = layout.collapsed or {}
    local nameIndex = index_names(storage)

    local function resolve_layout_id(id)
        if type(id) ~= "string" then
            return id
        end
        if id:match("^" .. CATEGORIZER_ID .. "%-") then
            return id
        end
        if id:match("^cat%-") then
            return CATEGORIZER_ID .. "-" .. id:gsub("^cat%-", "")
        end
        local rawId = nameIndex[id]
        if rawId then
            return CATEGORIZER_ID .. "-" .. rawId
        end
        return id
    end

    for columnIndex = 1, #layout.columns do
        local seen = {}
        local normalizedColumn = {}
        for _, id in ipairs(layout.columns[columnIndex] or {}) do
            local normalized = resolve_layout_id(id)
            local key = type(normalized) == "string" and normalized or tostring(normalized)
            if not seen[key] then
                table.insert(normalizedColumn, normalized)
                seen[key] = true
            end
        end
        layout.columns[columnIndex] = normalizedColumn
    end

    local normalizedCollapsed = {}
    for id, flag in pairs(layout.collapsed or {}) do
        if flag then
            local normalized = resolve_layout_id(id)
            normalizedCollapsed[normalized] = true
        end
    end
    layout.collapsed = normalizedCollapsed
    if type(db.layout) == "table" and type(db.layout.bag) == "table" then
        db.layout.columnCount = db.layout.bag.columnCount
        db.layout.columns = db.layout.bag.columns
        db.layout.collapsed = db.layout.bag.collapsed
    end
end

local function prune_old_custom_shapes(db)
    if db.categorizers then
        db.categorizers[CATEGORIZER_ID] = nil
    end
    db.categories = nil
end

local function reset_layout_to_seed_defaults(db, storage)
    local layout = db.layout or {}
    layout.bag = layout.bag or {}
    local bagLayout = layout.bag
    local nameToWrappedId = {}
    for rawId, data in pairs(storage.categories or {}) do
        if data.name and data.name ~= "" then
            nameToWrappedId[data.name] = CATEGORIZER_ID .. "-" .. tostring(rawId)
        end
    end

    local function requireWrappedId(name)
        local wrappedId = nameToWrappedId[name]
        if not wrappedId then
            error("Missing seeded custom category for layout: " .. tostring(name))
        end
        return wrappedId
    end

    local configuredColumns = AddonNS.CustomDefaultLayoutColumns
    if type(configuredColumns) ~= "table" then
        error("Custom default layout columns missing")
    end

    local resolvedColumns = {}
    for columnIndex = 1, #configuredColumns do
        local configuredColumn = configuredColumns[columnIndex]
        if type(configuredColumn) ~= "table" then
            error("Custom default layout column must be a table at index: " .. tostring(columnIndex))
        end
        resolvedColumns[columnIndex] = {}
        for entryIndex = 1, #configuredColumn do
            local entry = configuredColumn[entryIndex]
            if entry == "new-singleton" or entry == "unassigned" then
                table.insert(resolvedColumns[columnIndex], entry)
            else
                table.insert(resolvedColumns[columnIndex], requireWrappedId(entry))
            end
        end
    end

    bagLayout.columnCount = #resolvedColumns
    bagLayout.columns = resolvedColumns
    bagLayout.collapsed = {}
    layout.columnCount = bagLayout.columnCount
    layout.columns = bagLayout.columns
    layout.collapsed = bagLayout.collapsed
    db.layout = layout
end

function CustomCategories:LoadOrBootstrap(db, legacyDb)
    if not db then
        error("CustomCategories LoadOrBootstrap missing db")
    end
    local storage = db[STORAGE_KEY]
    if type(storage) ~= "table" then
        storage = make_empty_storage()
        if not migrate_from_current_category_store_shape(db, storage) then
            if not migrate_from_old_db_shape(db, storage) then
                migrate_from_legacy_global_shape(legacyDb, storage)
            end
        end
    end
    storage = normalize_storage(storage)
    db[STORAGE_KEY] = storage
    invalidate_sorted_query_raw_ids()
    normalize_layout_custom_ids(db, storage)
    prune_old_custom_shapes(db)
    if next(storage.categories) == nil then
        local payload = AddonNS.CustomDefaultImportPayload
        if type(payload) ~= "table" then
            error("Custom default import payload missing")
        end
        local preview = self:PreviewImport(payload)
        self:ApplyImportPreview(preview)
        reset_layout_to_seed_defaults(db, db[STORAGE_KEY])
        AddonNS.Categories:ReloadRuntimeColumnsFromStore()
    end
end

function CustomCategories:GetStorage()
    if not AddonNS.db then
        error("CustomCategories storage requested before DB init")
    end
    local storage = AddonNS.db[STORAGE_KEY]
    if type(storage) ~= "table" then
        error("CustomCategories storage missing; call LoadOrBootstrap first")
    end
    return storage
end

local function get_db()
    return CustomCategories:GetStorage()
end

local function rebuild_assignments()
    assignments = {}
    local db = get_db()
    for rawId, data in pairs(db.categories) do
        if data.items then
            for _, itemId in ipairs(data.items) do
                assignments[itemId] = rawId
            end
        end
    end
end

local function compare_query_raw_ids(db, leftRawId, rightRawId)
    local leftPriority = effective_priority_for_raw_id(db, leftRawId)
    local rightPriority = effective_priority_for_raw_id(db, rightRawId)
    if leftPriority ~= rightPriority then
        return leftPriority > rightPriority
    end
    local leftName = tostring((db.categories[leftRawId] and db.categories[leftRawId].name) or "")
    local rightName = tostring((db.categories[rightRawId] and db.categories[rightRawId].name) or "")
    local leftLower = string.lower(leftName)
    local rightLower = string.lower(rightName)
    if leftLower ~= rightLower then
        return leftLower < rightLower
    end
    return tostring(leftRawId) < tostring(rightRawId)
end

invalidate_sorted_query_raw_ids = function()
    sortedQueryRawIds = nil
end

local function get_sorted_query_raw_ids(db)
    if sortedQueryRawIds then
        return sortedQueryRawIds
    end
    local ordered = {}
    for rawId, data in pairs(db.categories) do
        if data.query then
            table.insert(ordered, rawId)
        end
    end
    table.sort(ordered, function(leftRawId, rightRawId)
        return compare_query_raw_ids(db, leftRawId, rightRawId)
    end)
    sortedQueryRawIds = ordered
    return sortedQueryRawIds
end

local function is_raw_visible_in_scope(db, rawId, scope)
    local normalizedScope = normalize_scope(scope)
    if not scope_is_supported(normalizedScope) then
        return true
    end
    local entry = db.categories[rawId]
    if not entry then
        return false
    end
    return not (entry.scopes and entry.scopes[normalizedScope] == false)
end

local function new_raw(id, data)
    local raw = {}
    function raw:GetId()
        return id
    end

    function raw:GetName()
        return data.name or ""
    end

    function raw:GetDisplayName(itemsCount)
        local name = data.name or ""
        if itemsCount == 0 and not data.alwaysVisible then
            name = RUNTIME_EMPTY_CUSTOM_HEADER_COLOR_PREFIX .. name
        end
        if itemsCount ~= nil and AddonNS.BagViewState:IsCategoriesConfigMode() and AddonNS.CategoriesGUI:GetSelectedCategoryId() == CATEGORIZER_ID .. "-" .. id then
            name = SELECTED_CUSTOM_CATEGORY_PREFIX .. name
        end
        return name
    end

    function raw:IsProtected()
        return data.protected == true
    end

    function raw:OnLeftClickConfigMode()
        AddonNS.CategoriesGUI:SelectCategoryById(CATEGORIZER_ID .. "-" .. id)
    end

    function raw:IsVisibleInScope(scope)
        local normalizedScope = normalize_scope(scope)
        if not scope_is_supported(normalizedScope) then
            return true
        end
        return not (data.scopes and data.scopes[normalizedScope] == false)
    end

    function raw:OnItemAssigned(itemId, context)
        if not itemId then
            return
        end
        if data.protected then
            return
        end
        local sourceButton = context and (context.pickedItemButton or context.targetItemButton) or nil
        if sourceButton then
            local naturalCategory = AddonNS.Categories:Categorize(itemId, sourceButton)
            if naturalCategory and naturalCategory:GetId() == CATEGORIZER_ID .. "-" .. id then
                return
            end
        end
        local db = get_db()
        db.categories[id].items = db.categories[id].items or {}
        local previous = assignments[itemId]
        if previous and db.categories[previous] and db.categories[previous].items then
            local items = db.categories[previous].items
            for idx = #items, 1, -1 do
                if items[idx] == itemId then
                    table.remove(items, idx)
                end
            end
        end
        assignments[itemId] = id
        for _, existing in ipairs(db.categories[id].items) do
            if existing == itemId then
                return
            end
        end
        table.insert(db.categories[id].items, itemId)
    end

    function raw:OnItemUnassigned(itemId, context)
        if not itemId then
            return
        end
        if data.protected then
            return
        end
        local db = get_db()
        local entry = db.categories[id]
        if not entry or not entry.items then
            return
        end
        for idx = #entry.items, 1, -1 do
            if entry.items[idx] == itemId then
                table.remove(entry.items, idx)
            end
        end
        if assignments[itemId] == id then
            assignments[itemId] = nil
        end
    end

    return raw
end

local function all_raw()
    local db = get_db()
    local list = {}
    for rawId, data in pairs(db.categories) do
        table.insert(list, new_raw(rawId, data))
    end
    return list
end

local function find_by_id(rawId)
    local db = get_db()
    local data = db.categories[rawId]
    if not data then
        return nil
    end
    return new_raw(rawId, data)
end

local function find_by_name(name)
    local db = get_db()
    for rawId, data in pairs(db.categories) do
        if data.name == name then
            return new_raw(rawId, data)
        end
    end
    return nil
end

local function resolve_raw_id(categoryOrId)
    if not categoryOrId then
        return nil
    end
    if type(categoryOrId) == "table" and categoryOrId.GetId then
        local id = categoryOrId:GetId()
        local raw = id:match("^[^%-]+%-(.+)$")
        return raw or id
    end
    if type(categoryOrId) == "table" and categoryOrId.name then
        local found = find_by_name(categoryOrId.name)
        return found and found:GetId() or nil
    end
    return strip_raw_id_prefix(tostring(categoryOrId))
end

-- Weapon subclass IDs each class can equip (Enum.ItemWeaponSubclass values).
-- 0=1HA 1=2HA 2=Bow 3=Gun 4=1HM 5=2HM 6=Polearm 7=1HS 8=2HS 9=Warglaive
-- 10=Staff 13=Fist 15=Dagger 18=Crossbow 19=Wand 20=FishingPole
local WEAPON_PROFICIENCIES = {
    [1]  = {[0]=1,[1]=1,[4]=1,[5]=1,[6]=1,[7]=1,[8]=1,[10]=1,[13]=1,[15]=1},               -- Warrior
    [2]  = {[0]=1,[1]=1,[4]=1,[5]=1,[6]=1,[7]=1,[8]=1},                                     -- Paladin
    [3]  = {[0]=1,[1]=1,[2]=1,[3]=1,[6]=1,[7]=1,[8]=1,[10]=1,[13]=1,[15]=1,[18]=1},         -- Hunter
    [4]  = {[0]=1,[4]=1,[7]=1,[13]=1,[15]=1},                                                -- Rogue
    [5]  = {[4]=1,[10]=1,[15]=1,[19]=1},                                                     -- Priest
    [6]  = {[0]=1,[1]=1,[4]=1,[5]=1,[6]=1,[7]=1,[8]=1},                                     -- Death Knight
    [7]  = {[0]=1,[1]=1,[4]=1,[5]=1,[10]=1,[13]=1,[15]=1},                                  -- Shaman
    [8]  = {[7]=1,[10]=1,[15]=1,[19]=1},                                                     -- Mage
    [9]  = {[7]=1,[10]=1,[15]=1,[19]=1},                                                     -- Warlock
    [10] = {[0]=1,[4]=1,[6]=1,[7]=1,[10]=1,[13]=1},                                         -- Monk
    [11] = {[4]=1,[5]=1,[6]=1,[10]=1,[13]=1,[15]=1},                                        -- Druid
    [12] = {[0]=1,[7]=1,[9]=1,[13]=1},                                                       -- Demon Hunter
    [13] = {[0]=1,[4]=1,[7]=1,[10]=1,[13]=1,[15]=1},                                        -- Evoker
}
local playerClassID = select(3, UnitClass("player"))

local function buildQueryPayload(itemID, itemButton, containerInfo)
    if not itemButton then
        return nil, nil
    end
    if type(itemButton.GetBagID) ~= "function" or type(itemButton.GetID) ~= "function" then
        return nil, nil
    end
    local bagID = itemButton:GetBagID()
    local slotID = itemButton:GetID()
    local resolvedContainerInfo = containerInfo
    if not resolvedContainerInfo then
        resolvedContainerInfo = C_Container.GetContainerItemInfo(bagID, slotID)
    end
    containerInfo = resolvedContainerInfo
    if not containerInfo then
        return nil, nil
    end

    local questInfo = C_Container.GetContainerItemQuestInfo(bagID, slotID) or {}
    local cacheKey = table.concat({
        tostring(bagID),
        tostring(slotID),
        tostring(containerInfo.itemID),
        tostring(containerInfo.stackCount),
        tostring(containerInfo.quality),
        tostring(containerInfo.hyperlink),
        tostring(questInfo.questID),
        tostring(questInfo.isActive),
        tostring(questInfo.isQuestItem),
    }, ":")
    if itemButton._myBagsQueryPayloadCacheKey == cacheKey then
        return itemButton._myBagsQueryPayloadCacheValue, containerInfo
    end

    local itemName, _, _, itemLevel, itemMinLevel, _, _, _, _, _, sellPrice, classID, subclassID, bindType, expansionID, _, isCraftingReagent, itemDescription =
        C_Item.GetItemInfo(containerInfo.hyperlink)
    if not itemName then
        local resolvedItemId = itemID or containerInfo.itemID
        if resolvedItemId and shouldProcessItemInfoRefresh(resolvedItemId) then
            local item = Item:CreateFromItemID(resolvedItemId)
            item:ContinueOnItemLoad(function()
                AddonNS.Events:TriggerCustomEvent(AddonNS.Const.Events.CATEGORIZER_CATEGORIES_UPDATED, CustomCategorizer)
            end)
        end
        return nil, containerInfo
    end
    local inventoryType = C_Item.GetItemInventoryTypeByID(itemID)
    local resolvedItemID = containerInfo.itemID
    local isAnimaItem = C_Item.IsAnimaItemByID(resolvedItemID) == true
    local isArtifactPowerItem = C_Item.IsArtifactPowerItem(resolvedItemID) == true
    local isCorruptedItem = C_Item.IsCorruptedItem(resolvedItemID) == true
    local itemLocation = ItemLocation:CreateFromBagAndSlot(bagID, slotID)
    local isWarbound = C_Item.IsBoundToAccountUntilEquip(itemLocation) == true
        or C_Item.IsItemBindToAccount(containerInfo.hyperlink) == true
    local _, transmogSourceID = C_TransmogCollection.GetItemInfo(containerInfo.hyperlink)
    local transmogSourceInfo = transmogSourceID and C_TransmogCollection.GetSourceInfo(transmogSourceID) or nil
    local isTransmogCollected = nil
    if (transmogSourceInfo) then
        isTransmogCollected = transmogSourceInfo.isCollected
    end
    local upgradeTrack, upgradeTrackID, upgradeLevel, upgradeMaxLevel
    local upgradeInfo = C_Item.GetItemUpgradeInfo(containerInfo.hyperlink)
    if upgradeInfo then
        upgradeTrack = upgradeInfo.trackString
        upgradeTrackID = upgradeInfo.trackStringID
        upgradeLevel = upgradeInfo.currentLevel
        upgradeMaxLevel = upgradeInfo.maxLevel
    end
    local isWrongGearType = nil
    local isWrongPrimaryStat = nil
    if classID == Enum.ItemClass.Armor and subclassID and subclassID >= 1 and subclassID <= 4 then
        isWrongGearType = not IsItemPreferredArmorType(itemLocation)
    elseif classID == Enum.ItemClass.Weapon and subclassID then
        local allowed = WEAPON_PROFICIENCIES[playerClassID]
        if allowed and not allowed[subclassID] then
            isWrongGearType = true
        end
    end
    if inventoryType and inventoryType > 0 and containerInfo.hyperlink then
        local stats = C_Item.GetItemStats(containerInfo.hyperlink)
        if stats then
            local hasStr = (stats["ITEM_MOD_STRENGTH_SHORT"] or 0) > 0
            local hasAgi = (stats["ITEM_MOD_AGILITY_SHORT"] or 0) > 0
            local hasInt = (stats["ITEM_MOD_INTELLECT_SHORT"] or 0) > 0
            if hasStr or hasAgi or hasInt then
                local specIndex = GetSpecialization()
                if specIndex then
                    local _, _, _, _, _, primaryStat = GetSpecializationInfo(specIndex)
                    if primaryStat then
                        local hasPrimary = (primaryStat == 1 and hasStr)
                            or (primaryStat == 2 and hasAgi)
                            or (primaryStat == 4 and hasInt)
                        isWrongPrimaryStat = not hasPrimary
                    end
                end
            end
        end
    end
    local payload = {
        stackCount = containerInfo.stackCount,
        quality = containerInfo.quality,
        isReadable = containerInfo.isReadable,
        hasLoot = containerInfo.hasLoot,
        hasNoValue = containerInfo.hasNoValue,
        itemID = containerInfo.itemID,
        isBound = containerInfo.isBound and not isWarbound,
        itemName = containerInfo.itemName,
        ilvl = itemLevel,
        itemMinLevel = itemMinLevel,
        itemType = classID,
        itemSubType = subclassID,
        inventoryType = inventoryType,
        isEquipable = inventoryType ~= nil and inventoryType > 0,
        sellPrice = sellPrice,
        isCraftingReagent = isCraftingReagent,
        isQuestItem = questInfo.isQuestItem,
        questID = questInfo.questID,
        isQuestItemActive = questInfo.isActive,
        bindType = bindType,
        expansionID = expansionID,
        isAnimaItem = isAnimaItem,
        isArtifactPowerItem = isArtifactPowerItem,
        isCorruptedItem = isCorruptedItem,
        isWarbound = isWarbound,
        description = itemDescription,
        onUseDescription = extractOnUseDescriptionText(resolvedItemID),
        isTransmogCollected = isTransmogCollected,
        upgradeTrack = upgradeTrack,
        upgradeTrackID = upgradeTrackID,
        upgradeLevel = upgradeLevel,
        upgradeMaxLevel = upgradeMaxLevel,
        isWrongGearType = isWrongGearType,
        isWrongPrimaryStat = isWrongPrimaryStat,
    }
    itemButton._myBagsQueryPayloadCacheKey = cacheKey
    itemButton._myBagsQueryPayloadCacheValue = payload
    return payload, containerInfo
end

function CustomCategories:GetItemQueryPayload(itemID, itemButton, containerInfo)
    local payload = buildQueryPayload(itemID, itemButton, containerInfo)
    return payload
end

function CustomCategorizer:ListCategories()
    return all_raw()
end

function CustomCategorizer:GetAlwaysVisibleCategories()
    local list = {}
    local db = get_db()
    for rawId, data in pairs(db.categories) do
        if AddonNS.BagViewState:IsCategoriesConfigMode() or data.alwaysVisible then
            table.insert(list, new_raw(rawId, data))
        end
    end
    return list
end

function CustomCategorizer:Categorize(itemID, itemButton)
    local db = get_db()
    local normalizedScope = scope_from_item_button(itemButton)
    local assignedId = assignments[itemID]
    if assignedId and is_raw_visible_in_scope(db, assignedId, normalizedScope) then
        return find_by_id(assignedId)
    end

    -- Query-based matching remains internal to custom categorizer.
    local itemInfo = CustomCategories:GetItemQueryPayload(itemID, itemButton)
    if not itemInfo then
        return nil
    end

    for _, rawId in ipairs(get_sorted_query_raw_ids(db)) do
        local evaluator = AddonNS.QueryCategories:GetCompiled(rawId)
        if evaluator and evaluator(itemInfo) and is_raw_visible_in_scope(db, rawId, normalizedScope) then
            return new_raw(rawId, db.categories[rawId])
        end
    end
    return nil
end

function CustomCategorizer:GetMatches(itemID, itemButton)
    local assignedId = assignments[itemID]
    local assigned = assignedId and find_by_id(assignedId) or nil
    local matches = assigned and { assigned } or {}
    local itemInfo = CustomCategories:GetItemQueryPayload(itemID, itemButton)
    if not itemInfo then
        if #matches > 0 then
            return matches
        end
        return nil
    end

    local db = get_db()
    for _, rawId in ipairs(get_sorted_query_raw_ids(db)) do
        local evaluator = AddonNS.QueryCategories:GetCompiled(rawId)
        if evaluator and evaluator(itemInfo) then
            table.insert(matches, new_raw(rawId, db.categories[rawId]))
        end
    end
    if #matches > 0 then
        return matches
    end
    return nil
end

AddonNS.Categories:RegisterCategorizer("UserCategories", CustomCategorizer, CATEGORIZER_ID)

local function fireUpdate()
    AddonNS.Events:TriggerCustomEvent(AddonNS.Const.Events.CATEGORIZER_CATEGORIES_UPDATED, CustomCategorizer)
end

AddonNS.CategorShowAlways = {}

function AddonNS.CategorShowAlways:ShouldAlwaysShow(categoryOrId)
    local rawId = resolve_raw_id(categoryOrId)
    if not rawId then
        return false
    end
    local db = get_db()
    local entry = db.categories[rawId]
    return entry and entry.alwaysVisible or false
end

function AddonNS.CategorShowAlways:SetAlwaysShow(categoryOrId, show)
    local rawId = resolve_raw_id(categoryOrId)
    if not rawId then
        return
    end
    CustomCategories:SetAlwaysVisible(rawId, show)
end

function CustomCategories:GetCategories()
    local map = {}
    for _, raw in ipairs(all_raw()) do
        local wrapper = AddonNS.CategoryStore:GetWrapperForRaw(CATEGORIZER_ID, raw)
        if wrapper then
            map[wrapper:GetId()] = wrapper
        end
    end
    return map
end

function CustomCategories:GetScopeVisibility(categoryOrId)
    local resolvedRawId = resolve_raw_id(categoryOrId)
    if not resolvedRawId then
        return build_scope_visibility(nil)
    end
    local db = get_db()
    local entry = db.categories[resolvedRawId]
    if not entry then
        return build_scope_visibility(nil)
    end
    return build_scope_visibility(entry)
end

function CustomCategories:IsVisibleInScope(categoryOrId, scope)
    local normalizedScope = normalize_scope(scope)
    if not scope_is_supported(normalizedScope) then
        return true
    end
    local visibility = self:GetScopeVisibility(categoryOrId)
    return visibility[normalizedScope] == true
end

function CustomCategories:SetVisibleInScope(categoryOrId, scope, visible)
    local resolvedRawId = resolve_raw_id(categoryOrId)
    if not resolvedRawId then
        return
    end
    local normalizedScope = normalize_scope(scope)
    if not scope_is_supported(normalizedScope) then
        error("Unsupported category visibility scope: " .. tostring(scope))
    end
    local db = get_db()
    local entry = db.categories[resolvedRawId]
    if not entry then
        return
    end
    entry.scopes = entry.scopes or {}
    if visible then
        entry.scopes[normalizedScope] = nil
    else
        entry.scopes[normalizedScope] = false
    end
    if next(entry.scopes) == nil then
        entry.scopes = nil
    end
    fireUpdate()
end

function CustomCategories:NewCategory(name, opts)
    opts = opts or {}
    local db = get_db()
    local rawId = tostring((db.nextId or 0) + 1)
    db.nextId = tonumber(rawId)
    db.categories[rawId] = {
        name = name,
        protected = opts.protected or false,
        alwaysVisible = opts.alwaysVisible or false,
        items = {},
    }
    local wrappedId = CATEGORIZER_ID .. "-" .. rawId
    invalidate_sorted_query_raw_ids()
    fireUpdate()
    AddonNS.Events:TriggerCustomEvent(AddonNS.Const.Events.CUSTOM_CATEGORY_CREATED, wrappedId)
    return AddonNS.CategoryStore:GetWrapperForRaw(CATEGORIZER_ID, new_raw(rawId, db.categories[rawId]))
end

function CustomCategories:DuplicateCategory(categoryOrId)
    local sourceRawId = resolve_raw_id(categoryOrId)
    if not sourceRawId then
        return nil
    end
    local db = get_db()
    local sourceEntry = db.categories[sourceRawId]
    if not sourceEntry then
        return nil
    end
    local newRawId = tostring((db.nextId or 0) + 1)
    db.nextId = tonumber(newRawId)
    local newEntry = {
        name = (sourceEntry.name or "") .. " (copy)",
        protected = false,
        alwaysVisible = sourceEntry.alwaysVisible or false,
        items = {},
        query = sourceEntry.query,
        sortOrder = sourceEntry.sortOrder,
        priority = effective_priority_for_raw_id(db, sourceRawId),
    }
    if sourceEntry.scopes then
        newEntry.scopes = {}
        for scope, value in pairs(sourceEntry.scopes) do
            newEntry.scopes[scope] = value
        end
    end
    newEntry.priority = normalize_priority_override(newRawId, newEntry.priority)
    db.categories[newRawId] = newEntry
    if newEntry.query then
        AddonNS.QueryCategories:SyncCompiledQuery(newRawId, newEntry.query)
    end
    if newEntry.sortOrder then
        AddonNS.SortOrder:SyncCompiledSortOrder(newRawId, newEntry.sortOrder)
    end
    local wrappedId = CATEGORIZER_ID .. "-" .. newRawId
    invalidate_sorted_query_raw_ids()
    fireUpdate()
    local sourceWrappedId = CATEGORIZER_ID .. "-" .. sourceRawId
    AddonNS.Events:TriggerCustomEvent(AddonNS.Const.Events.CUSTOM_CATEGORY_CREATED, wrappedId, sourceWrappedId)
    return AddonNS.CategoryStore:GetWrapperForRaw(CATEGORIZER_ID, new_raw(newRawId, db.categories[newRawId]))
end

function CustomCategories:RenameCategory(categoryOrId, newName)
    local rawId = resolve_raw_id(categoryOrId)
    if not rawId then
        return
    end
    local db = get_db()
    local entry = db.categories[rawId]
    if not entry then
        return
    end
    local previousName = entry.name or ""
    entry.name = newName
    invalidate_sorted_query_raw_ids()
    fireUpdate()
    AddonNS.Events:TriggerCustomEvent(AddonNS.Const.Events.CUSTOM_CATEGORY_RENAMED, rawId, newName, previousName)
end

function CustomCategories:DeleteCategory(categoryOrId)
    local rawId = resolve_raw_id(categoryOrId)
    if not rawId then
        return
    end
    local raw = find_by_id(rawId)
    if not raw or raw:IsProtected() then
        return
    end
    local db = get_db()
    db.categories[rawId] = nil
    AddonNS.SortOrder:SyncCompiledSortOrder(rawId, nil)
    invalidate_sorted_query_raw_ids()
    fireUpdate()
    AddonNS.Events:TriggerCustomEvent(AddonNS.Const.Events.CUSTOM_CATEGORY_DELETED, CATEGORIZER_ID .. "-" .. rawId)
end

function CustomCategories:SetAlwaysVisible(categoryOrId, flag)
    local raw = find_by_id(categoryOrId) or find_by_name(categoryOrId)
    if not raw then
        return
    end
    local db = get_db()
    db.categories[raw:GetId()].alwaysVisible = flag and true or nil
    fireUpdate()
end

function CustomCategories:SetQuery(rawId, query)
    local resolvedRawId = resolve_raw_id(rawId)
    if not resolvedRawId then
        return
    end
    local db = get_db()
    local entry = db.categories[resolvedRawId]
    if not entry then
        return
    end
    entry.query = (query and query ~= "") and query or nil
    AddonNS.QueryCategories:SyncCompiledQuery(resolvedRawId, entry.query)
    invalidate_sorted_query_raw_ids()
    fireUpdate()
end

function CustomCategories:SetSortOrder(rawId, sortOrderText)
    local resolvedRawId = resolve_raw_id(rawId)
    if not resolvedRawId then
        return
    end
    local db = get_db()
    local entry = db.categories[resolvedRawId]
    if not entry then
        return
    end
    local text = (sortOrderText and sortOrderText ~= "") and sortOrderText or nil
    entry.sortOrder = text
    AddonNS.SortOrder:SyncCompiledSortOrder(resolvedRawId, text)
    fireUpdate()
end

function CustomCategories:SetPriority(categoryOrId, priorityOrNil)
    local resolvedRawId = resolve_raw_id(categoryOrId)
    if not resolvedRawId then
        return
    end
    local db = get_db()
    local entry = db.categories[resolvedRawId]
    if not entry then
        return
    end
    entry.priority = normalize_priority_override(resolvedRawId, priorityOrNil)
    invalidate_sorted_query_raw_ids()
    fireUpdate()
end

function CustomCategories:AssignToCategory(categoryOrId, itemID)
    if not itemID then
        return
    end
    local rawId = resolve_raw_id(categoryOrId)
    local previous = assignments[itemID]
    if previous then
        local db = get_db()
        local entry = db.categories[previous]
        if entry and entry.items then
            for idx = #entry.items, 1, -1 do
                if entry.items[idx] == itemID then
                    table.remove(entry.items, idx)
                end
            end
        end
        assignments[itemID] = nil
    end
    if not rawId then
        fireUpdate()
        return
    end
    local raw = find_by_id(rawId)
    if not raw or raw:IsProtected() then
        fireUpdate()
        return
    end
    raw:OnItemAssigned(itemID, {})
    fireUpdate()
end

function CustomCategories:AssignToCategoryByName(name, itemID)
    local raw = find_by_name(name)
    return self:AssignToCategory(raw and raw:GetId() or nil, itemID)
end

function CustomCategories:GetSortOrder(rawId)
    local resolvedRawId = resolve_raw_id(rawId)
    if not resolvedRawId then
        return ""
    end
    local entry = get_db().categories[resolvedRawId]
    if not entry then
        return ""
    end
    return entry.sortOrder or ""
end

function CustomCategories:GetQuery(rawId)
    local resolvedRawId = resolve_raw_id(rawId)
    if not resolvedRawId then
        return ""
    end
    local entry = get_db().categories[resolvedRawId]
    if not entry then
        return ""
    end
    return entry.query or ""
end

function CustomCategories:GetStoredPriority(categoryOrId)
    local resolvedRawId = resolve_raw_id(categoryOrId)
    if not resolvedRawId then
        return nil
    end
    local entry = get_db().categories[resolvedRawId]
    if not entry then
        return nil
    end
    return entry.priority
end

function CustomCategories:GetEffectivePriority(categoryOrId)
    local resolvedRawId = resolve_raw_id(categoryOrId)
    if not resolvedRawId then
        return nil
    end
    local db = get_db()
    if not db.categories[resolvedRawId] then
        return nil
    end
    return effective_priority_for_raw_id(db, resolvedRawId)
end

function CustomCategories:IsManuallyAssignedToCategory(itemId, categoryOrId)
    local resolvedRawId = resolve_raw_id(categoryOrId)
    if not resolvedRawId then
        return false
    end
    return assignments[itemId] == resolvedRawId
end

function CustomCategories:GetQueryCategoryRawIds()
    local ids = {}
    for rawId, data in pairs(get_db().categories) do
        if data.query and data.query ~= "" then
            table.insert(ids, rawId)
        end
    end
    return ids
end

local function categorySortByNameThenId(left, right)
    local leftName = string.lower(tostring(left.name or ""))
    local rightName = string.lower(tostring(right.name or ""))
    if leftName == rightName then
        return tostring(left.id) < tostring(right.id)
    end
    return leftName < rightName
end

local function encodeLuaString(value)
    return string.format("%q", value)
end

local function encodeExportPayload(payload)
    local lines = {}
    table.insert(lines, "{")
    table.insert(lines, "  version = " .. tostring(payload.version) .. ",")
    table.insert(lines, "  categories = {")
    for _, category in ipairs(payload.categories) do
        table.insert(lines, "    {")
        table.insert(lines, "      name = " .. encodeLuaString(category.name) .. ",")
        if category.query and category.query ~= "" then
            table.insert(lines, "      query = " .. encodeLuaString(category.query) .. ",")
        end
        if category.sortOrder and category.sortOrder ~= "" then
            table.insert(lines, "      sortOrder = " .. encodeLuaString(category.sortOrder) .. ",")
        end
        if category.priority ~= nil then
            table.insert(lines, "      priority = " .. tostring(category.priority) .. ",")
        end
        if category.alwaysVisible ~= nil then
            table.insert(lines, "      alwaysVisible = " .. tostring(category.alwaysVisible) .. ",")
        end
        local itemValues = {}
        for itemIndex = 1, #(category.items or {}) do
            itemValues[itemIndex] = tostring(category.items[itemIndex])
        end
        table.insert(lines, "      items = { " .. table.concat(itemValues, ", ") .. " },")
        table.insert(lines, "    },")
    end
    table.insert(lines, "  },")
    table.insert(lines, "}")
    return table.concat(lines, "\n")
end

local function decodeImportPayload(text)
    if type(text) ~= "string" then
        fail("Import payload must be a string")
    end
    local trimmed = trim(text)
    if trimmed == "" then
        fail("Import payload is empty")
    end
    if trimmed:sub(1, 1) ~= "{" then
        fail("Import payload must be a Lua table literal (without leading 'return').")
    end
    if loadstring then
        local chunk = loadstring("return " .. trimmed)
        if not chunk then
            fail("Failed to parse import payload")
        end
        setfenv(chunk, {})
        return chunk()
    end
    local chunk = load("return " .. trimmed, "MyBagsImport", "t", {})
    if not chunk then
        fail("Failed to parse import payload")
    end
    return chunk()
end

function CustomCategories:BuildExportPayload(categoryIds)
    local db = get_db()
    local selected = {}
    for index = 1, #(categoryIds or {}) do
        local rawId = resolve_raw_id(categoryIds[index])
        local entry = rawId and db.categories[rawId]
        if entry then
            local wrappedId = CATEGORIZER_ID .. "-" .. rawId
            table.insert(selected, {
                id = wrappedId,
                name = entry.name or "",
                query = entry.query or nil,
                sortOrder = entry.sortOrder or nil,
                priority = effective_priority_for_raw_id(db, rawId),
                alwaysVisible = entry.alwaysVisible == true,
                items = normalize_array(entry.items),
            })
        end
    end
    table.sort(selected, categorySortByNameThenId)
    return {
        version = 2,
        categories = selected,
    }
end

function CustomCategories:EncodeExportPayload(payload)
    return encodeExportPayload(payload)
end

function CustomCategories:DecodeImportPayload(text)
    return decodeImportPayload(text)
end

function CustomCategories:PreviewImport(payloadOrText)
    local payload = payloadOrText
    if type(payloadOrText) == "string" then
        payload = decodeImportPayload(payloadOrText)
    end
    if type(payload) ~= "table" then
        fail("Import payload root must be a table")
    end
    if payload.version ~= 1 and payload.version ~= 2 then
        fail("Unsupported import payload version: " .. tostring(payload.version))
    end
    if type(payload.categories) ~= "table" then
        fail("Import payload must include categories array")
    end

    local seenPayloadItems = {}
    local toCreate = {}
    local normalizedEntries = {}

    for index = 1, #payload.categories do
        local item = payload.categories[index]
        if type(item) ~= "table" then
            fail("Import category at index " .. tostring(index) .. " must be a table")
        end
        local categoryLabel = (type(item.name) == "string" and trim(item.name) ~= "") and
            ("\"" .. trim(item.name) .. "\"") or ("at index " .. tostring(index))
        local name = type(item.name) == "string" and trim(item.name) or ""
        if name == "" then
            fail("Import category " .. categoryLabel .. " has empty name")
        end
        if item.query ~= nil and type(item.query) ~= "string" then
            fail("Import category " .. categoryLabel .. " has invalid query")
        end
        if item.priority ~= nil and type(item.priority) ~= "number" then
            fail("Import category " .. categoryLabel .. " has invalid priority")
        end
        if item.alwaysVisible ~= nil and type(item.alwaysVisible) ~= "boolean" then
            fail("Import category " .. categoryLabel .. " has invalid alwaysVisible")
        end
        if item.sortOrder ~= nil and type(item.sortOrder) ~= "string" then
            fail("Import category " .. categoryLabel .. " has invalid sortOrder")
        end
        local itemsProvided = item.items ~= nil
        local items = {}
        if itemsProvided then
            if type(item.items) ~= "table" then
                fail("Import category " .. categoryLabel .. " has invalid items list")
            end
            local perCategorySeen = {}
            for _, itemIdValue in ipairs(item.items) do
                local numericItemId = tonumber(itemIdValue)
                if not numericItemId or math.floor(numericItemId) ~= numericItemId then
                    fail("Import category " .. categoryLabel .. " has non-numeric item id")
                end
                numericItemId = math.floor(numericItemId)
                if perCategorySeen[numericItemId] then
                    fail("Import category " .. categoryLabel .. " has duplicate item id: " .. tostring(numericItemId))
                end
                perCategorySeen[numericItemId] = true
                if seenPayloadItems[numericItemId] then
                    fail("Import payload item id appears in multiple categories: " .. tostring(numericItemId))
                end
                seenPayloadItems[numericItemId] = true
                table.insert(items, numericItemId)
            end
        end
        local entry = {
            name = name,
            query = (item.query and item.query ~= "") and item.query or nil,
            sortOrder = (item.sortOrder and item.sortOrder ~= "") and item.sortOrder or nil,
            priority = item.priority and math.floor(item.priority) or nil,
            alwaysVisible = item.alwaysVisible == true,
            items = items,
            itemsProvided = itemsProvided,
            existingRawId = nil,
        }
        table.insert(normalizedEntries, entry)
        table.insert(toCreate, entry)
    end

    return {
        payload = payload,
        entries = normalizedEntries,
        toCreate = toCreate,
        toUpdate = {},
    }
end

function CustomCategories:ApplyImportPreview(preview)
    if type(preview) ~= "table" or type(preview.entries) ~= "table" then
        error("Import preview is invalid")
    end
    local db = get_db()
    local providedItemsByRawId = {}
    local allReassignedItemIds = {}

    for _, entry in ipairs(preview.entries) do
        local created = self:NewCategory(entry.name)
        local createdRawId = resolve_raw_id(created)
        local createdEntry = db.categories[createdRawId]
        createdEntry.query = entry.query
        createdEntry.priority = normalize_priority_override(createdRawId, entry.priority)
        createdEntry.alwaysVisible = entry.alwaysVisible == true or nil
        createdEntry.sortOrder = entry.sortOrder
        AddonNS.QueryCategories:SyncCompiledQuery(createdRawId, createdEntry.query)
        if createdEntry.sortOrder then
            AddonNS.SortOrder:SyncCompiledSortOrder(createdRawId, createdEntry.sortOrder)
        end
        entry.existingRawId = createdRawId
        if entry.itemsProvided then
            providedItemsByRawId[createdRawId] = normalize_array(entry.items)
        end
    end

    if next(providedItemsByRawId) then
        for rawId, entryItems in pairs(providedItemsByRawId) do
            local existingItems = db.categories[rawId] and db.categories[rawId].items or {}
            for _, itemId in ipairs(existingItems) do
                allReassignedItemIds[itemId] = true
            end
            for _, itemId in ipairs(entryItems) do
                allReassignedItemIds[itemId] = true
            end
        end

        for _, categoryData in pairs(db.categories) do
            local sourceItems = categoryData.items or {}
            local filtered = {}
            for _, itemId in ipairs(sourceItems) do
                if not allReassignedItemIds[itemId] then
                    table.insert(filtered, itemId)
                end
            end
            categoryData.items = filtered
        end

        for rawId, entryItems in pairs(providedItemsByRawId) do
            db.categories[rawId].items = normalize_array(entryItems)
        end

        rebuild_assignments()
    end

    invalidate_sorted_query_raw_ids()
    fireUpdate()
end

AddonNS.Events:OnInitialize(function()
    rebuild_assignments()
    for rawId, data in pairs(get_db().categories) do
        if data.sortOrder and data.sortOrder ~= "" then
            AddonNS.SortOrder:SyncCompiledSortOrder(rawId, data.sortOrder)
        end
    end
    local defaultSortOrder = AddonNS.CategoryStore:GetDefaultSortOrder()
    if defaultSortOrder and defaultSortOrder ~= "" then
        AddonNS.SortOrder:SetDefaultSortExpression(defaultSortOrder)
    end
end)

AddonNS.Events:RegisterCustomEvent(AddonNS.Const.Events.BAG_VIEW_MODE_CHANGED, function()
    fireUpdate()
end)

local addonName, AddonNS = ...

local function printMsg(msg)
    print("|cffff2459My|r|cffffffffBags|r: " .. msg)
end

-- Taint diagnostic log: AddonNS.TaintLog(msg) appends a timestamped line.
-- Entries buffer in memory until ADDON_LOADED, then route directly into
-- dev_MyBagsTaintLog (SavedVariable). The SavedVariable flushes to disk on
-- /reload or logout; /mybags taintflush triggers a ReloadUI for that.
local taintBuffer = {}
local taintSV

function AddonNS.TaintLog(msg)
    local entry = date("%H:%M:%S") .. " " .. tostring(msg)
    if taintSV then
        taintSV[#taintSV + 1] = entry
    else
        taintBuffer[#taintBuffer + 1] = entry
    end
end

local taintLogLoader = CreateFrame("Frame")
taintLogLoader:RegisterEvent("ADDON_LOADED")
taintLogLoader:SetScript("OnEvent", function(self, _, loadedName)
    if loadedName ~= addonName then return end
    if type(_G.dev_MyBagsTaintLog) ~= "table" then
        _G.dev_MyBagsTaintLog = {}
    end
    taintSV = _G.dev_MyBagsTaintLog
    for i = 1, #taintBuffer do
        taintSV[#taintSV + 1] = taintBuffer[i]
    end
    taintBuffer = {}
    self:UnregisterEvent("ADDON_LOADED")
end)

-- /mybags taintlog on|off — toggles /console taintLog and prints where to find the log
local function handleTaintLog(arg)
    arg = (arg or ""):lower()
    if arg == "on" or arg == "" then
        ConsoleExec("taintLog 2")
        printMsg("taintLog enabled (level 2). Reproduce the failing click, then |cffffd100/mybags taintlog off|r.")
        printMsg("Inspect |cffffd100WTF/Account/<Account>/Logs/taint.log|r — find the first |cffffd100WRITE|r entry touching the item button OnClick chain.")
    elseif arg == "off" then
        ConsoleExec("taintLog 0")
        printMsg("taintLog disabled.")
    else
        printMsg("Usage: /mybags taintlog [on|off]")
    end
end

-- /mybags rebuildbags — recovery command for ADDON_ACTION_FORBIDDEN after taint.
--
-- Blizzard's ContainerFrameCombinedBags.itemButtonPool reuses frames: ReleaseAll()
-- + Acquire() returns the same tainted ItemButtons. To get untainted frames we
-- orphan the current items and swap in a brand-new FramePool, so the next
-- UpdateItemSlots creates fresh frames.
local function handleRebuildBags()
    if InCombatLockdown() then
        printMsg("Cannot rebuild bag buttons during combat.")
        return
    end

    local frame = ContainerFrameCombinedBags
    if not frame or not frame.itemButtonPool then
        printMsg("ContainerFrameCombinedBags not initialized yet.")
        return
    end

    for _, btn in ipairs(frame.Items or {}) do
        btn:Hide()
        btn:ClearAllPoints()
        btn.myBagAddonHooked = nil
        btn._myBagsItemId = nil
        btn._myBagsCategoryCacheKey = nil
        btn._myBagsCategoryCacheValue = nil
        btn._myBagsDefaultSearchMatch = nil
        btn._myBagsIncludeInSearch = nil
        btn.MyBagsScope = nil
        btn.ItemCategory = nil
    end
    frame.Items = {}

    frame.itemButtonPool = CreateFramePool("ItemButton", frame, "ContainerFrameItemButtonTemplate")

    frame:UpdateItemSlots()
    if AddonNS.TriggerContainerUpdateItemLayout then
        AddonNS.TriggerContainerUpdateItemLayout()
    end

    printMsg("Rebuilt bag item buttons. If clicks still fail, reload with |cffffd100/reload|r.")
end

-- WoW provides no public API to flush SavedVariables to disk without /reload,
-- logout, or /exit. ReloadUI is the lightest available trigger.
local function handleTaintFlush()
    printMsg("Reloading UI to flush dev_MyBagsTaintLog to disk...")
    ReloadUI()
end

local function handleTaintClear()
    if _G.dev_MyBagsTaintLog then
        wipe(_G.dev_MyBagsTaintLog)
    end
    printMsg("Cleared dev_MyBagsTaintLog (flush with |cffffd100/mybags taintflush|r to persist).")
end

local function handleHelp()
    printMsg("Commands:")
    print("  |cffffd100/mybags taintlog [on|off]|r — toggle Blizzard taint.log capture")
    print("  |cffffd100/mybags taintflush|r — /reload to flush dev_MyBagsTaintLog SavedVariable to disk")
    print("  |cffffd100/mybags taintclear|r — empty dev_MyBagsTaintLog (does not flush)")
    print("  |cffffd100/mybags rebuildbags|r — rebuild bag item buttons to recover from taint without /reload")
end

-- Auto-enable taintLog on load so the log is already capturing when taint occurs
ConsoleExec("taintLog 2")

SLASH_MYBAGS1 = "/mybags"
SlashCmdList["MYBAGS"] = function(msg)
    msg = msg or ""
    local cmd, rest = msg:match("^(%S*)%s*(.-)$")
    cmd = (cmd or ""):lower()
    if cmd == "taintlog" then
        handleTaintLog(rest)
    elseif cmd == "taintflush" then
        handleTaintFlush()
    elseif cmd == "taintclear" then
        handleTaintClear()
    elseif cmd == "rebuildbags" then
        handleRebuildBags()
    else
        handleHelp()
    end
end

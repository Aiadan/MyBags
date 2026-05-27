local addonName, AddonNS = ...

-- Shared primitives for the addon-owned bag/bank architecture (Stage A of the
-- taint+flicker refactor). None of these are wired into existing flow yet;
-- Stage B/C consume them.

-- =========================================================================
-- SneakyFrame: a single hidden Frame that absorbs every Blizzard bag/bank
-- container so Blizzard's frames stay alive (events, secure code) but never
-- render. Reference: BetterBags core/init.lua:191-236.
-- =========================================================================

local sneakyFrame = CreateFrame("Frame", "MyBagsSneakyFrame")
sneakyFrame:Hide()
AddonNS.SneakyFrame = sneakyFrame

-- Shared sentinel used to mark "this column slot is a placeholder, not a real
-- item" in category column assignments and sort-order comparisons. Identity is
-- the only thing consumers compare against, so it stays an empty table.
AddonNS.itemButtonPlaceholder = {}

local function hideBlizzardBags()
    ContainerFrameCombinedBags:SetParent(sneakyFrame)
    for i = 1, 6 do
        local f = _G["ContainerFrame" .. i]
        if f then
            f:SetParent(sneakyFrame)
        end
    end
end

local function hideBlizzardBank()
    -- Only BankFrame is reparented. BankPanel is taint-cursed: any
    -- SetAlpha/Show/Hide on it during init taints it permanently, and
    -- Blizzard's protected UseContainerItem calls BankFrame:GetActiveBankType()
    -- which reads from BankPanel -- so even backpack clicks would break.
    -- BankPanel is left alone here and configured later via BANKFRAME_OPENED.
    if BankFrame then
        AddonNS.TaintLog("WRITE BankFrame:SetParent(sneakyFrame) @ myBagsCore.lua:34")
        BankFrame:SetParent(sneakyFrame)
        AddonNS.TaintLog("WRITE BankFrame:SetScript(OnShow, nil) @ myBagsCore.lua:35")
        BankFrame:SetScript("OnShow", nil)
        AddonNS.TaintLog("WRITE BankFrame:SetScript(OnHide, nil) @ myBagsCore.lua:36")
        BankFrame:SetScript("OnHide", nil)
        AddonNS.TaintLog("WRITE BankFrame:SetScript(OnEvent, nil) @ myBagsCore.lua:37")
        BankFrame:SetScript("OnEvent", nil)
    end
end

AddonNS.HideBlizzardBags = hideBlizzardBags
AddonNS.HideBlizzardBank = hideBlizzardBank

-- =========================================================================
-- ItemButtonPool: each pool entry is a (wrapper, button) pair. The button's
-- parent stays as its dedicated wrapper for life -- the 10.x item-taint
-- workaround. Pool consumers position the WRAPPER (which is what gets
-- reparented to the visible panel); the button is anchored to fill the
-- wrapper via SetAllPoints. References:
--   BetterBags frames/item.lua:766-775 (creation pattern)
--   BetterBags frames/item.lua:528-530 (dual-SetSize on wrapper + button)
--   BetterBags frames/itemrow.lua:68-69 (wrapper repositioning)
-- Hand-rolled rather than CreateFramePool because the WoW pool gives no
-- creation hook for the wrapper, and the wrapper-pair lifecycle differs
-- from a single-frame pool.
-- =========================================================================

local globalButtonCounter = 0

local ItemButtonPool = {}
ItemButtonPool.__index = ItemButtonPool

function ItemButtonPool:New(panel, namePrefix, itemSize)
    local instance = setmetatable({
        _panel = panel,
        _namePrefix = namePrefix or "MyBagsItemButton",
        _itemSize = itemSize or 37,
        _free = {},
        _active = {},
    }, ItemButtonPool)
    return instance
end

function ItemButtonPool:Acquire()
    local wrapper = table.remove(self._free)
    if not wrapper then
        globalButtonCounter = globalButtonCounter + 1
        local name = self._namePrefix .. globalButtonCounter
        wrapper = CreateFrame("Button", name .. "parent")
        wrapper:SetSize(self._itemSize, self._itemSize)
        local button = CreateFrame("ItemButton", name, wrapper, "ContainerFrameItemButtonTemplate")
        button:SetSize(self._itemSize, self._itemSize)
        button:SetAllPoints(wrapper)
        wrapper.button = button
    end
    self._active[wrapper] = true
    return wrapper
end

function ItemButtonPool:Release(wrapper)
    if not self._active[wrapper] then
        return
    end
    self._active[wrapper] = nil
    wrapper:Hide()
    wrapper:ClearAllPoints()
    wrapper:SetParent(nil)
    table.insert(self._free, wrapper)
end

function ItemButtonPool:ReleaseAll()
    for wrapper in pairs(self._active) do
        wrapper:Hide()
        wrapper:ClearAllPoints()
        wrapper:SetParent(nil)
        table.insert(self._free, wrapper)
    end
    self._active = {}
end

function ItemButtonPool:EnumerateActive()
    return pairs(self._active)
end

AddonNS.ItemButtonPool = ItemButtonPool

local function createItemButtonPool(panel, namePrefix, itemSize)
    return ItemButtonPool:New(panel, namePrefix, itemSize)
end

AddonNS.CreateItemButtonPool = createItemButtonPool

-- =========================================================================
-- Panel factory: addon-owned Frame using PortraitFrameFlatTemplate. Per-view
-- chrome (close button, search box, money frame, title) is added in Stage B/C.
-- =========================================================================

local function createPanel(name, parent)
    local panel = CreateFrame("Frame", name, parent or UIParent, "PortraitFrameFlatTemplate")
    panel:SetSize(360, 480)
    panel:SetPoint("CENTER")
    panel:SetMovable(true)
    panel:EnableMouse(true)
    panel:SetClampedToScreen(true)
    panel:RegisterForDrag("LeftButton")
    panel:SetScript("OnDragStart", panel.StartMoving)
    panel:SetScript("OnDragStop", panel.StopMovingOrSizing)
    panel:SetFrameStrata("MEDIUM")

    -- ButtonFrameTemplateNoPortrait chrome corners are asymmetric: left at
    -- x=-8 (extends 8px outside panel), right at x=4 (extends only 4px).
    -- The inner coverage of the metal edges follows that asymmetry, so the
    -- Bg inset must too -- a wider left inset stops the bg leaking past the
    -- chrome on the left, and a tighter right inset stops a visible gap
    -- between the bg and the right chrome edge.
    if panel.Bg then
        panel.Bg:ClearAllPoints()
        panel.Bg:SetPoint("TOPLEFT", panel, "TOPLEFT", 7, -22)
        panel.Bg:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT", -2, 4)
    end

    panel:Hide()
    return panel
end

AddonNS.CreatePanel = createPanel

-- =========================================================================
-- Toggle interceptor: redirect bag-toggle entry points to addon panels.
-- The B keybind fires TOGGLEBACKPACK -> ToggleBackpack(); OPENALLBAGS fires
-- ToggleAllBags(); the bag-icon click goes through BagSlotOnClick which
-- calls ToggleBag(0) directly without touching ToggleBackpack. We hook the
-- two common entry points and route the button click through ToggleBackpack
-- so all three paths funnel into a hooked function. Stage B will switch to
-- a SetOverrideBinding-based custom binding (BetterBags pattern).
-- =========================================================================

local function installToggleInterceptors(showBagFn, hideBagFn, isShownFn)
    local function syncPanel()
        if isShownFn() then
            hideBagFn()
        else
            showBagFn()
        end
    end

    hooksecurefunc("ToggleBackpack", syncPanel)
    hooksecurefunc("ToggleAllBags", syncPanel)

    if MainMenuBarBackpackButton then
        MainMenuBarBackpackButton:SetScript("OnClick", function()
            ToggleBackpack()
        end)
    end
end

AddonNS.InstallToggleInterceptors = installToggleInterceptors

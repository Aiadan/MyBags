local addonName, AddonNS = ...
local isCollapsed = AddonNS.Collapsed.isCollapsed;
local ITEM_SPACING = AddonNS.Const.ITEM_SPACING;

local ContainerFrameMyBagsMixin = {};
local TaintingContainerFrameMyBagsMixin = {};

function ContainerFrameMyBagsMixin:MyBagsInit()
    self.MyBags = {};
    self.MyBags.arrangedItems = {};
    self.MyBags.positionsInBags = {};
    self.MyBags.categoryPositions = {};
    self.MyBags.rows = 0;
    self.MyBags.height = 0;
    self.MyBags.updateItemLayoutCalledAtLeastOnce = false
    self.MyBags.searchAnchorLockActive = false
    self.MyBags.searchLockedTop = nil
    self.MyBags.searchLockedRight = nil
    self.MyBags.searchLockedScale = nil
end

function ContainerFrameMyBagsMixin:SetSearchAnchorLockActive(isActive)
    local changed = self.MyBags.searchAnchorLockActive ~= isActive
    self.MyBags.searchAnchorLockActive = isActive
    if not isActive then
        self.MyBags.searchLockedTop = nil
        self.MyBags.searchLockedRight = nil
        self.MyBags.searchLockedScale = nil
    end
    return changed
end

function ContainerFrameMyBagsMixin:IsSearchAnchorLockActive()
    return self.MyBags.searchAnchorLockActive
end

function ContainerFrameMyBagsMixin:CaptureSearchAnchorLockPosition()
    if not self:IsSearchAnchorLockActive() then
        return
    end
    self.MyBags.searchLockedTop = self:GetTop()
    self.MyBags.searchLockedRight = self:GetRight()
    self.MyBags.searchLockedScale = self:GetScale()
end

function ContainerFrameMyBagsMixin:GetSearchAnchorLockedScale()
    return self.MyBags.searchLockedScale
end

function ContainerFrameMyBagsMixin:MarkSearchAnchorLockPending()
    self:CaptureSearchAnchorLockPosition()
end

function ContainerFrameMyBagsMixin:ApplyStoredSearchAnchorLock()
    self:ApplySearchAnchorLock(self.MyBags.searchLockedTop, self.MyBags.searchLockedRight)
end

function ContainerFrameMyBagsMixin:ApplySearchAnchorLock(lockedTop, lockedRight)
    if lockedTop == nil or lockedRight == nil then
        return
    end
    self:ClearAllPoints()
    self:SetPoint("TOPRIGHT", UIParent, "BOTTOMLEFT", lockedRight, lockedTop)
end

-- Free function (not a Mixin method). Blizzard's secure ContainerFrame_GenerateFrame
-- calls container:UpdateItemLayout() and container:EnumerateValidItems() on its
-- secure dispatch; mixing addon implementations in taints that dispatch and blocks
-- protected calls like UseContainerItem. Both are kept off ContainerFrameCombinedBags;
-- this layout runs as a deferred post-pass via the hooksecurefunc + RunNextFrame chain
-- installed after the Mixin() call below, and the iterator uses
-- AddonNS.newEnumerateValidItems() directly.
local function applyMyBagsLayout(self)
    self.MyBags.updateItemLayoutCalledAtLeastOnce = true;
    self.MyBags.arrangedItems = {}
    local itemButtons = {}
    for i, itemButton in AddonNS.newEnumerateValidItems(self) do
        table.insert(itemButtons, itemButton);
    end
    local yFrameOffset = self:CalculateHeight() - self:GetPaddingHeight() -
        self:CalculateExtraHeight() + ITEM_SPACING + self:CalculateHeightForCategoriesTitles();

    local anchor = self:GetInitialItemAnchor();

    local _, relativeTo = anchor:Get();
    anchor:Set("TOPLEFT", relativeTo, "TOPLEFT", 0, 0);
    local point, relativeTo, relativePoint, x, y = anchor:Get();

    self:UpdateFrameSize();
    if self:IsSearchAnchorLockActive() then
        self:ApplyStoredSearchAnchorLock()
    end
    for i, itemButton in ipairs(itemButtons) do
        local bagPositions = self.MyBags.positionsInBags[itemButton:GetBagID()]
        local slotPosition = bagPositions and bagPositions[itemButton:GetID()]
        if (itemButton.ItemCategory and not isCollapsed(itemButton.ItemCategory, "bag") and slotPosition) then
            local newXOffset = slotPosition.x;
            local newYOffset = -slotPosition.y + yFrameOffset;
            itemButton:ClearAllPoints();
            itemButton:SetPoint(point, relativeTo, relativePoint, x + newXOffset, y + newYOffset);
            itemButton:Show();
        else
            itemButton:Hide();
        end
    end

    AddonNS.gui:RegenerateCategories(yFrameOffset, self.MyBags.categoryPositions);
    self:UpdateFrameSize();
end

AddonNS.ApplyMyBagsLayout = applyMyBagsLayout

--[[
Note:
this expansion allows to get reagent bags. It cannot overwrite functions of bags,
and has to be hooked as otherwise when player is in combat and opens the bags for
the first time the path gets tainted and it is no longer possible to use items like
potions during combat
]]
local function updateItemSlots(self, ...)
    local bagSize = ContainerFrame_GetContainerNumSlots(Enum.BagIndex.ReagentBag);
    for i = 1, bagSize do
        local itemButton = self:AcquireNewItemButton();
        local slotID = bagSize - i + 1;
        itemButton:Initialize(Enum.BagIndex.ReagentBag, slotID);
    end
end;
hooksecurefunc(ContainerFrameCombinedBags, "UpdateItemSlots", updateItemSlots)

-- Workaround: Blizzard normally opens bags from BankFrame:OnShow after ShowUIPanel(BankFrame).
-- Forcing OpenAllBags before BankFrame_Open changes that order so bag frames are already open
-- before the bank frame runs its normal show flow, which avoids the observed taint path.
local oldBankFrame_Open = BankFrame_Open
function BankFrame_Open()
    OpenAllBags(BankFrame)
    local searchText = BankItemSearchBox:GetText();
    BankItemSearchBox:SetText("");
    oldBankFrame_Open()
    BankItemSearchBox:SetText(searchText);
end

-- need to overwrite this as it is used during enumeration of items in the bags so otherwise it would not incorporate reagentsContainer
local function setBagSize(self)
    self.size = 0;
    for i = 0, Enum.BagIndex.ReagentBag, 1 do
        self.size = self.size + ContainerFrame_GetContainerNumSlots(i);
    end
end
hooksecurefunc(ContainerFrameCombinedBags, "SetBagSize", setBagSize)



function TaintingContainerFrameMyBagsMixin:MatchesBagID(id) -- override to include reagent bags, marked as something that can still easily taint.
    return id >= Enum.BagIndex.Backpack and id <= Enum.BagIndex.ReagentBag;
end

-- ToggleAllBags closes backpack first, then checks IsBagOpen for reagent.
-- Since reagent is merged into combined bags here, report it open to keep close/open accounting consistent.

local orginal_ToggleAllBags = ToggleAllBags;

function ToggleAllBags()
    local isUsingCombinedBags = ContainerFrameSettingsManager:IsUsingCombinedBags();
    if (isUsingCombinedBags) then
        if IsBagOpen(Enum.BagIndex.Backpack) then
            CloseBackpack();
            CloseBag(5)
            EventRegistry:TriggerEvent("ContainerFrame.CloseAllBags");
        else
            OpenBackpack()
        end
    else
        orginal_ToggleAllBags()
    end
end

-- ToggleAllBags end override

function ContainerFrameMyBagsMixin:CalculateHeightForCategoriesTitles()
    return self.MyBags.height - self.MyBags.rows * (self.Items[1]:GetHeight() + ITEM_SPACING);
end

function ContainerFrameMyBagsMixin:CalculateExtraHeight()
    return self:CalculateHeightForCategoriesTitles() + ContainerFrameCombinedBagsMixin.CalculateExtraHeight(self);
end

function ContainerFrameMyBagsMixin:CalculateWidth()
    return ContainerFrameCombinedBagsMixin.CalculateWidth(self) +
        (AddonNS.CategoryStore:GetColumnCount() - 1) * AddonNS.Const.COLUMN_SPACING -
        self:GetColumns() * (AddonNS.Const.ORIGINAL_SPACING - ITEM_SPACING);
end

function ContainerFrameMyBagsMixin:GetRows()
    return self.MyBags.rows;
end

Mixin(ContainerFrameCombinedBags, ContainerFrameMyBagsMixin);

-- Blizzard's secure UpdateItemLayout still runs untouched on the secure dispatch
-- (ContainerFrame_GenerateFrame -> UpdateItemLayout); we queue applyMyBagsLayout
-- one frame later via the existing deferred dispatcher. The deferral is load-bearing:
-- running synchronously here taints bag ItemButton script handlers because addon
-- code touches the buttons inside the secure dispatch window.
hooksecurefunc(ContainerFrameCombinedBags, "UpdateItemLayout", function(self)
    if self == ContainerFrameCombinedBags then
        AddonNS.QueueContainerUpdateItemLayout()
    end
end)

--[[
This is a workaround for quite and interesting tainting. MatchesBagID is called by MainMenuBarBagButtons (currently line 140)
When this is done during during combat this flow gets tainted. Hence we would need to check if bag was opened in a safe space, ie. making sure all
calls were made and then, and only then we can hook those functions. As matchesBagID does not seem to be critical, users might not notice it not working
as expected during combat - this is impacting reagents after all and low chances are someone will try to use / do something with them while fighting.
There is a chance that with recent changes to handling item movements that might not be needed, as I am not sure at current time what would
be caused by remove of that overriding that function. Nontheless this shows how this can be done if needed.
This functionality currently checks for calls to itself, but probably to make it more generic we should just check if bag was open in safe environment and
then hook / mixing / overwrite all needed functions.
]]
local taintingContainerFrameMyBagsMixinMatchesBagIDHooked = false;
local function tryHook(self, id)
    if (not taintingContainerFrameMyBagsMixinMatchesBagIDHooked and id > 0 and not InCombatLockdown()) then
        Mixin(ContainerFrameCombinedBags, TaintingContainerFrameMyBagsMixin);
        taintingContainerFrameMyBagsMixinMatchesBagIDHooked = true;
    end
end
hooksecurefunc(ContainerFrameCombinedBags, "MatchesBagID", tryHook)

ContainerFrameCombinedBags:MyBagsInit();

-- Regression: edit mode (categories_config) must reset to normal whenever
-- a panel hides AND the other panel is not showing. Bag-panel Esc-close
-- via UISpecialFrames bypasses the addon's hide() helper -- the OnHide
-- hook is the only callback that fires on every close path -- so the
-- policy lives on BagViewState and is invoked from both panels' hide
-- paths. This test pins the rule.

local triggeredEvents = {}
local addonEnv = {
    Const = {
        Events = {
            BAG_VIEW_MODE_CHANGED = "BAG_VIEW_MODE_CHANGED",
            SCOPE_DISABLED_CONFIG_VISIBILITY_CHANGED = "SCOPE_DISABLED_CONFIG_VISIBILITY_CHANGED",
        },
    },
    Events = {
        TriggerCustomEvent = function(_, event, value)
            table.insert(triggeredEvents, { event = event, value = value })
        end,
    },
}

local bagViewStateChunk = assert(loadfile("bagViewState.lua"))
bagViewStateChunk("MyBags", addonEnv)

local BagViewState = addonEnv.BagViewState

local function assertTrue(condition, message)
    if not condition then
        error(message or "assertion failed", 2)
    end
end

local function reset()
    triggeredEvents = {}
    BagViewState:SetMode("normal")
    triggeredEvents = {}
end

-- Case 1: in config mode, other panel hidden -> mode flips to normal.
do
    reset()
    BagViewState:SetMode("categories_config")
    assertTrue(BagViewState:IsCategoriesConfigMode(),
        "precondition: should be in categories_config mode")
    triggeredEvents = {}

    BagViewState:ExitConfigModeIfOtherPanelHidden(false)

    assertTrue(not BagViewState:IsCategoriesConfigMode(),
        "config mode + other panel hidden -> must reset to normal")
    assertTrue(BagViewState:GetMode() == "normal",
        "mode should be exactly 'normal'")
    assertTrue(#triggeredEvents == 1,
        "BAG_VIEW_MODE_CHANGED should fire exactly once on the reset")
    assertTrue(triggeredEvents[1].event == "BAG_VIEW_MODE_CHANGED",
        "the fired event should be BAG_VIEW_MODE_CHANGED")
    assertTrue(triggeredEvents[1].value == "normal",
        "event payload should be the new mode 'normal'")
end

-- Case 2: in config mode, other panel still shown -> mode stays config.
-- This is the rule that keeps edit mode "sticky" while either panel is
-- visible -- e.g., closing the bag while the bank stays open shouldn't
-- silently disarm category editing on the still-visible bank panel.
do
    reset()
    BagViewState:SetMode("categories_config")
    triggeredEvents = {}

    BagViewState:ExitConfigModeIfOtherPanelHidden(true)

    assertTrue(BagViewState:IsCategoriesConfigMode(),
        "config mode + other panel still shown -> must stay in config mode")
    assertTrue(#triggeredEvents == 0,
        "no event should fire when mode is unchanged")
end

-- Case 3: not in config mode -> no-op regardless of other panel state.
do
    reset()
    assertTrue(not BagViewState:IsCategoriesConfigMode(),
        "precondition: starting in normal mode")

    BagViewState:ExitConfigModeIfOtherPanelHidden(false)
    assertTrue(BagViewState:GetMode() == "normal",
        "normal mode + other panel hidden -> still normal")

    BagViewState:ExitConfigModeIfOtherPanelHidden(true)
    assertTrue(BagViewState:GetMode() == "normal",
        "normal mode + other panel shown -> still normal")

    assertTrue(#triggeredEvents == 0,
        "no events should fire from no-op transitions")
end

print("bag_view_state_exit_config_test: ok")

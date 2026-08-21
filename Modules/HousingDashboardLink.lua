-------------------------------------------------------------------------------
-- HearthAndSeek: HousingDashboardLink.lua
--
-- Shortcut from Blizzard's Housing Dashboard into the H&S catalog:
--   • Hovering a decor entry appends a branded tooltip hint line.
--   • CTRL+Left-Click on a decor entry opens that item in Hearth & Seek.
--
-- Wiring mirrors the proven Housing Decor Guide approach:
--   • Tooltip: Blizzard's extension event "HousingCatalogEntry.TooltipCreated"
--     (fired by HousingCatalogEntryMixin:OnEnter right before GameTooltip:Show)
--     — additive AddLine on the live GameTooltip; no hooks, no taint.
--   • Clicks: HousingCatalogDecorEntryMixin lives in Blizzard_HousingTemplates,
--     loaded ON DEMAND at first dashboard open — so we posthook its
--     UpdateTypeSpecificVisuals (fires per pooled cell on every paint/rebind)
--     to attach a one-time OnClick HookScript per cell. The decor identity is
--     read LIVE inside each handler (cells are pooled and rebound on scroll).
--
-- The dashboard entry's `entryVariantID.recordID` IS our decorID (both come
-- from C_HousingCatalog records), so resolution is a direct Items[] index;
-- dye/room/bundle cells carry no usable recordID and no-op silently.
-------------------------------------------------------------------------------
local _, NS = ...

local owner = {}  -- EventRegistry callback owner

-- Resolve a dashboard cell to a catalog item (nil for non-decor / unknown).
local function decorItemFor(entry)
    local vid = entry and entry.entryVariantID
    local recordID = vid and vid.recordID
    if not recordID then return nil end
    local items = NS.CatalogData and NS.CatalogData.Items
    return items and items[recordID] or nil
end

-- Open the catalog (grid visible, no manager overlay) focused on the item:
-- clean filter slate + the item's name in the search box (grid shows just it),
-- plus the detail panel.
local function openInCatalog(item)
    local cf = _G["HearthAndSeekCatalogFrame"]
    if cf and not cf:IsShown() and NS.UI and NS.UI.ToggleCatalog then
        NS.UI.ToggleCatalog()
    end
    if NS.UI and NS.UI.CloseAlertsManager then NS.UI.CloseAlertsManager() end
    if NS.UI and NS.UI.CloseCollectionsManager then NS.UI.CloseCollectionsManager() end
    if NS.UI and NS.UI.ResetAllFilters then NS.UI.ResetAllFilters() end
    local box = NS.UI and NS.UI._catalogSearchBox
    if box and item.name then
        box:SetText(item.name)
        box:ClearFocus()
    end
    if NS.UI and NS.UI.CatalogGrid_ApplyFilters then
        NS.UI.CatalogGrid_ApplyFilters()   -- reads the live search box text
    end
    if NS.UI and NS.UI.CatalogDetail_ShowItem then
        NS.UI.CatalogDetail_ShowItem(item)
    end
end

-------------------------------------------------------------------------------
-- Tooltip hint (branded, mirrors the item-tooltip preview hint)
-------------------------------------------------------------------------------
EventRegistry:RegisterCallback("HousingCatalogEntry.TooltipCreated",
    function(_, entry, tooltip)
        if not decorItemFor(entry) then return end
        tooltip:AddLine("|T" .. (NS.LOGO_TEXTURE or "") .. ":14|t "
            .. "|cffffd700[H&S]|r "
            .. "|cff55aaeeCTRL+Left Click|r to open in Hearth & Seek",
            0.85, 0.87, 0.92)
    end, owner)

-------------------------------------------------------------------------------
-- CTRL+Left-Click → open the item in the catalog
-------------------------------------------------------------------------------
local function onCellClick(cell, button)
    if button ~= "LeftButton" or not IsControlKeyDown() then return end
    local item = decorItemFor(cell)
    if item then openInCatalog(item) end
end

local function onCellPaint(cell)
    -- Attach once per pooled cell; identity is read live in the click handler.
    if cell._hsClickHooked then return end
    cell._hsClickHooked = true
    if cell.HookScript then
        cell:HookScript("OnClick", onCellClick)
    end
end

local installed = false
local function install()
    if installed then return end
    if not (HousingCatalogDecorEntryMixin
        and HousingCatalogDecorEntryMixin.UpdateTypeSpecificVisuals) then
        return
    end
    installed = true
    hooksecurefunc(HousingCatalogDecorEntryMixin, "UpdateTypeSpecificVisuals",
        onCellPaint)
end

-- Blizzard_HousingTemplates loads on demand: try now (in case it's already
-- loaded), then retry on every ADDON_LOADED until the mixin appears.
local retryFrame = CreateFrame("Frame")
retryFrame:RegisterEvent("ADDON_LOADED")
retryFrame:SetScript("OnEvent", function(self)
    install()
    if installed then self:UnregisterAllEvents() end
end)
install()

-------------------------------------------------------------------------------
-- HearthAndSeek: MapVendorPins.lua
--
-- World-map pins for housing decor vendors. All the aggregation logic (which
-- vendors, which coordinates, how a sub-map's pins project onto its parent)
-- lives in the pure, unit-tested Core/MapVendorIndex.lua; this file is the
-- WoW-API wiring: the pin mixin (icon, tooltip, click handling) and the
-- MapCanvasDataProviderMixin that registers pins with WorldMapFrame.
--
-- The pin template itself (HearthAndSeekVendorPinTemplate) is declared in
-- UI/CatalogTemplates.xml, which loads after this file — that's fine, because
-- the HearthAndSeekVendorPinMixin global below is only resolved by the game
-- when a pin of that template is first acquired, well after login.
-------------------------------------------------------------------------------
local _, NS = ...

-------------------------------------------------------------------------------
-- Pin mixin
-------------------------------------------------------------------------------
HearthAndSeekVendorPinMixin = CreateFromMixins(MapCanvasPinMixin)

function HearthAndSeekVendorPinMixin:OnLoad()
    -- A Blizzard-registered pin frame level (the one native vignette pins
    -- use). Layering against other pins is confirmed in-game, not here.
    self:UseFrameLevelType("PIN_FRAME_LEVEL_VIGNETTE")
    self:SetScalingLimits(1, 1.0, 1.2)
    self:EnableMouse(true)
end

--- data = { x, y, name, npcID, faction, decorIDs, sourceMapID } (from
--- MapVendorIndex.PinsForMap; x/y on the 0-100 scale of the viewed map).
function HearthAndSeekVendorPinMixin:OnAcquired(data)
    self.x = data.x
    self.y = data.y
    self.name = data.name
    self.npcID = data.npcID
    self.faction = data.faction
    self.decorIDs = data.decorIDs or {}
    self.sourceMapID = data.sourceMapID

    self:SetPosition(data.x / 100, data.y / 100)

    -- Ownership cache is safe to query anytime: it builds itself lazily.
    local missing = 0
    if NS.UI and NS.UI.CatalogGrid_IsCollected then
        for _, decorID in ipairs(self.decorIDs) do
            if not NS.UI.CatalogGrid_IsCollected(decorID) then
                missing = missing + 1
            end
        end
    end
    self.missingCount = missing
    if self.Icon then
        self.Icon:SetDesaturated(missing == 0)
    end
end

local FACTION_COLORS = {
    Alliance = { 0.20, 0.60, 1.00 },
    Horde    = { 1.00, 0.20, 0.20 },
}

function HearthAndSeekVendorPinMixin:OnMouseEnter()
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    GameTooltip:AddLine(self.name or "Vendor", 1, 0.82, 0)

    if self.faction and FACTION_COLORS[self.faction] then
        local c = FACTION_COLORS[self.faction]
        GameTooltip:AddLine(self.faction, c[1], c[2], c[3])
    end

    local decorIDs = self.decorIDs or {}
    local total = #decorIDs
    local noun = (total == 1) and "item" or "items"
    GameTooltip:AddLine(string.format("%d decor %s \194\183 %d missing", -- "·"
        total, noun, self.missingCount or 0), 0.85, 0.85, 0.85)

    local items = NS.CatalogData and NS.CatalogData.Items
    local shown = 0
    if items then
        GameTooltip:AddLine(" ")
        for _, decorID in ipairs(decorIDs) do
            if shown >= 6 then break end
            local it = items[decorID]
            if it and it.name then
                local collected = NS.UI and NS.UI.CatalogGrid_IsCollected
                    and NS.UI.CatalogGrid_IsCollected(decorID)
                -- Item icon before the name: border cropped (5..59 of 64),
                -- tinted grey when collected to match the greyed name.
                local icon = ""
                if it.iconTexture then
                    local tint = collected and "128:128:128" or "255:255:255"
                    icon = "|T" .. it.iconTexture .. ":28:28:0:0:64:64:5:59:5:59:"
                        .. tint .. "|t "
                end
                if collected then
                    GameTooltip:AddLine(icon .. it.name, 0.5, 0.5, 0.5)
                else
                    GameTooltip:AddLine(icon .. it.name, 1, 1, 1)
                end
                shown = shown + 1
            end
        end
        if total > shown then
            GameTooltip:AddLine(string.format("+%d more", total - shown), 0.6, 0.6, 0.6)
        end
    end

    GameTooltip:AddLine(" ")
    GameTooltip:AddLine("|cff00ff00Left Click:|r show these items in Hearth & Seek", 0.7, 0.7, 0.7)
    GameTooltip:AddLine("|cff00ff00Ctrl+Left Click:|r set waypoint", 0.7, 0.7, 0.7)
    GameTooltip:Show()
end

function HearthAndSeekVendorPinMixin:OnMouseLeave()
    GameTooltip:Hide()
end

-- Plain left click: open the catalog restricted to EXACTLY this vendor's
-- decorIDs (not a name search — search only matches an item's PRIMARY
-- vendor, so additional/faction vendors would show an incomplete list).
-- Ctrl+left click: our own waypoint (coordinates are only valid on the map
-- they were measured on; ResolveWaypoint projects onto the nearest ancestor
-- that accepts a user waypoint, or fails for instanced maps like class halls).
-- No SetPropagateMouseClicks: a plain click reaching the canvas underneath
-- would navigate the map away.
function HearthAndSeekVendorPinMixin:OnMouseUp(button)
    if button ~= "LeftButton" then return end

    if IsControlKeyDown() then
        local map = self:GetMap()
        local viewedMapID = map and map:GetMapID()
        local wpMap, wx, wy = NS.Navigation.ResolveWaypoint(viewedMapID, self.x, self.y)
        if wpMap then
            NS.Navigation.SetWaypoint(wpMap, wx, wy, self.name or "Hearth & Seek")
        else
            NS.Utils.PrintMessage(string.format(
                "%s is at %.1f, %.1f (WoW doesn't allow map pins there).",
                self.name or "This vendor", self.x or 0, self.y or 0))
        end
        return
    end

    local itemSet = {}
    for _, decorID in ipairs(self.decorIDs or {}) do
        itemSet[decorID] = true
    end
    -- The world map is a full-screen frame above the catalog's MEDIUM strata:
    -- close it first (as Blizzard does when you open a quest from the map),
    -- or the catalog would open hidden behind it.
    if WorldMapFrame and WorldMapFrame:IsShown() then
        HideUIPanel(WorldMapFrame)
    end
    local cf = _G["HearthAndSeekCatalogFrame"]
    if cf and not cf:IsShown() and NS.UI.ToggleCatalog then
        NS.UI.ToggleCatalog()
    end
    if NS.UI.CloseAlertsManager then NS.UI.CloseAlertsManager() end
    if NS.UI.CloseCollectionsManager then NS.UI.CloseCollectionsManager() end
    if NS.UI.ApplyItemSetFilter then
        NS.UI.ApplyItemSetFilter(itemSet, self.name or "Vendor")
    end
end

-------------------------------------------------------------------------------
-- Vendor index: built lazily, once per session, on first refresh.
-------------------------------------------------------------------------------
local vendorIndex = nil

local function getPlayerFaction()
    local f = UnitFactionGroup and UnitFactionGroup("player")
    if f == "Alliance" or f == "Horde" then return f end
    return nil
end

local function ensureIndex()
    if vendorIndex then return vendorIndex end
    if not (NS.CatalogData and NS.CatalogData.Items and NS.MapVendorIndex) then return nil end
    vendorIndex = NS.MapVendorIndex.BuildVendorMapIndex(NS.CatalogData.Items, {
        zoneToMapID = NS.CatalogData.ZoneToMapID,
        faction     = getPlayerFaction(),
    })
    return vendorIndex
end

-------------------------------------------------------------------------------
-- Data provider
-------------------------------------------------------------------------------
local PIN_TEMPLATE = "HearthAndSeekVendorPinTemplate"

local Provider = CreateFromMixins(MapCanvasDataProviderMixin)

function Provider:RemoveAllData()
    self:GetMap():RemoveAllPinsByTemplate(PIN_TEMPLATE)
end

-- Map types we draw vendor pins on: Zone / Dungeon / Micro / Orphan. NOT
-- Continent / World / Cosmic — those are handled by descendant projection
-- (MapVendorIndex.PinsForMap), not by drawing directly on the continent map.
local function isPinnableMapType(mapType)
    return mapType == Enum.UIMapType.Zone
        or mapType == Enum.UIMapType.Dungeon
        or mapType == Enum.UIMapType.Micro
        or mapType == Enum.UIMapType.Orphan
end

function Provider:RefreshAllData()
    self:RemoveAllData()

    if NS.db and NS.db.settings and NS.db.settings.showMapVendorPins == false then
        return
    end

    local map = self:GetMap()
    local mapID = map and map:GetMapID()
    if not mapID then return end

    local info = C_Map.GetMapInfo(mapID)
    if not (info and isPinnableMapType(info.mapType)) then return end

    local index = ensureIndex()
    if not index then return end

    local pins = NS.MapVendorIndex.PinsForMap(index, mapID, C_Map, CreateVector2D)
    if #pins == 0 then return end

    local missingOnly = NS.db and NS.db.settings and NS.db.settings.mapVendorPinsMissingOnly
    local isCollected = NS.UI and NS.UI.CatalogGrid_IsCollected

    for _, p in ipairs(pins) do
        local skip = false
        if missingOnly and isCollected then
            local anyMissing = false
            for _, decorID in ipairs(p.decorIDs) do
                if not isCollected(decorID) then
                    anyMissing = true
                    break
                end
            end
            skip = not anyMissing
        end
        if not skip then
            map:AcquirePin(PIN_TEMPLATE, p)
        end
    end
end

-------------------------------------------------------------------------------
-- Settings toggles — shared by the world map's filter menu (below) and the
-- catalog Settings panel, so both always show the same state.
-------------------------------------------------------------------------------
NS.MapVendorPins = NS.MapVendorPins or {}
local MapVendorPins = NS.MapVendorPins

local function settings()
    return NS.db and NS.db.settings
end

function MapVendorPins.IsEnabled()
    local s = settings()
    return not (s and s.showMapVendorPins == false)
end

function MapVendorPins.IsMissingOnly()
    local s = settings()
    return (s and s.mapVendorPinsMissingOnly) and true or false
end

--- Redraw the pins if the world map is open (after a setting or the
--- collection state changed).
function MapVendorPins.Refresh()
    if WorldMapFrame and WorldMapFrame:IsShown() then
        Provider:RefreshAllData()
    end
end

local function afterToggle()
    MapVendorPins.Refresh()
    if NS.UI and NS.UI._SyncMapPinSettings then NS.UI._SyncMapPinSettings() end
end

function MapVendorPins.SetEnabled(on)
    local s = settings()
    if s then s.showMapVendorPins = on and true or false end
    afterToggle()
end

function MapVendorPins.SetMissingOnly(on)
    local s = settings()
    if s then s.mapVendorPinsMissingOnly = on and true or false end
    afterToggle()
end

-- The world map's own filter dropdown (the tracking menu in the map's
-- top-right corner): a "Hearth & Seek" section with both toggles.
if Menu and Menu.ModifyMenu then
    Menu.ModifyMenu("MENU_WORLD_MAP_TRACKING", function(_, rootDescription)
        rootDescription:CreateDivider()
        rootDescription:CreateTitle("Hearth & Seek")
        rootDescription:CreateCheckbox("Decor Vendors",
            MapVendorPins.IsEnabled,
            function() MapVendorPins.SetEnabled(not MapVendorPins.IsEnabled()) end)
        local missing = rootDescription:CreateCheckbox("Only Vendors With Missing Items",
            MapVendorPins.IsMissingOnly,
            function() MapVendorPins.SetMissingOnly(not MapVendorPins.IsMissingOnly()) end)
        -- Meaningless while pins are off. Function form: re-evaluated when a
        -- checkbox click refreshes the open menu.
        if missing and missing.SetEnabled then
            missing:SetEnabled(MapVendorPins.IsEnabled)
        end
    end)
end

-------------------------------------------------------------------------------
-- Registration
-------------------------------------------------------------------------------
-- WorldMapFrame normally exists by PLAYER_LOGIN; if the map UI is ever loaded
-- later, keep listening for ADDON_LOADED so the pins still register (a silent
-- no-op here would mean no pins ever, with no error).
local registered = false
local loginFrame = CreateFrame("Frame")
loginFrame:RegisterEvent("PLAYER_LOGIN")
loginFrame:RegisterEvent("ADDON_LOADED")
loginFrame:SetScript("OnEvent", function(self)
    if not registered and WorldMapFrame and WorldMapFrame.AddDataProvider then
        WorldMapFrame:AddDataProvider(Provider)
        registered = true
    end
    if registered then self:UnregisterAllEvents() end
end)

-------------------------------------------------------------------------------
-- Live refresh: collection changes should desaturate/hide pins without
-- requiring the player to close and reopen the map. Debounced like
-- CatalogGrid.lua's own collection-refresh frame; the ownership cache is
-- refreshed first via its exported entry point (it owns the cache, we don't
-- duplicate its internals), then the pins are redrawn if the map is open.
-------------------------------------------------------------------------------
local refreshFrame = CreateFrame("Frame")
refreshFrame:RegisterEvent("HOUSE_DECOR_ADDED_TO_CHEST")

local refreshPending = false
refreshFrame:SetScript("OnEvent", function()
    if refreshPending then return end
    refreshPending = true
    C_Timer.After(0.5, function()
        refreshPending = false
        if NS.UI and NS.UI.RefreshOwnershipCache then
            NS.UI.RefreshOwnershipCache()
        end
        MapVendorPins.Refresh()
    end)
end)

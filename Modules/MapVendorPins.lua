-------------------------------------------------------------------------------
-- HearthAndSeek: MapVendorPins.lua
--
-- World-map pins for housing decor vendors. All the aggregation logic (which
-- vendors, which coordinates, how a sub-map's pins project onto its parent)
-- lives in the pure, unit-tested Core/MapVendorIndex.lua; this file is the
-- WoW-API wiring: the pin mixin (icon, hover card, click handling) and the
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

local function IsCollected(decorID)
    return NS.UI and NS.UI.CatalogGrid_IsCollected
        and NS.UI.CatalogGrid_IsCollected(decorID) or false
end

local STRATA_RANK = {
    BACKGROUND = 1, LOW = 2, MEDIUM = 3, HIGH = 4,
    DIALOG = 5, FULLSCREEN = 6, FULLSCREEN_DIALOG = 7, TOOLTIP = 8,
}

-- Put the catalog on top of the open world map so the player can keep
-- looking at the map. The catalog normally lives in MEDIUM, below the map;
-- it's moved into the map's strata (and raised within it) and moved back
-- when either window closes. Only when the map's strata is HIGH or below:
-- above that, the catalog's own DIALOG popups/flyouts would end up hidden
-- behind it, so the caller closes the map instead (the old behavior).
local function ShowCatalogOverMap(cf)
    local mapStrata = WorldMapFrame:GetFrameStrata()
    local rank = STRATA_RANK[mapStrata]
    if not rank or rank > STRATA_RANK.HIGH then return false end
    if (STRATA_RANK[cf:GetFrameStrata()] or 0) < rank then
        cf._strataBeforeMap = cf._strataBeforeMap or cf:GetFrameStrata()
        cf:SetFrameStrata(mapStrata)
    end
    cf:Raise()
    if not cf._mapStrataHooked then
        cf._mapStrataHooked = true
        local function restore()
            if cf._strataBeforeMap then
                cf:SetFrameStrata(cf._strataBeforeMap)
                cf._strataBeforeMap = nil
            end
        end
        cf:HookScript("OnHide", restore)
        WorldMapFrame:HookScript("OnHide", restore)
    end
    return true
end

-- Open the catalog restricted to EXACTLY these decorIDs (not a name search --
-- search only matches an item's PRIMARY vendor, so additional/faction
-- vendors would show an incomplete list); optionally show one of them in
-- the detail panel. The world map stays open when possible.
local function OpenVendorInCatalog(decorIDs, label, focusItem)
    local itemSet = {}
    for _, decorID in ipairs(decorIDs or {}) do
        itemSet[decorID] = true
    end
    local cf = _G["HearthAndSeekCatalogFrame"]
    if cf and not cf:IsShown() and NS.UI.ToggleCatalog then
        NS.UI.ToggleCatalog()
    end
    if WorldMapFrame and WorldMapFrame:IsShown() then
        if not (cf and ShowCatalogOverMap(cf)) then
            -- The map sits above the catalog's strata: close it (as Blizzard
            -- does when you open a quest from the map), or the catalog
            -- would be hidden behind it.
            HideUIPanel(WorldMapFrame)
        end
    end
    if NS.UI.CloseAlertsManager then NS.UI.CloseAlertsManager() end
    if NS.UI.CloseCollectionsManager then NS.UI.CloseCollectionsManager() end
    if NS.UI.ApplyItemSetFilter then
        NS.UI.ApplyItemSetFilter(itemSet, label or "Vendor")
    end
    if focusItem and NS.UI.CatalogDetail_ShowItem then
        NS.UI.CatalogDetail_ShowItem(focusItem)
    end
end

-- Left click on a pin (or on its hover card): the vendor's items in the
-- catalog. (No Ctrl+Click waypoint of our own: it didn't work from a pin
-- in-game. Right clicks pass through pins to the map, where TomTom's
-- Ctrl+Right Click sets a waypoint at the pin -- see the card's hint.)
local function HandleVendorClick(pin, button)
    if button ~= "LeftButton" then return end
    OpenVendorInCatalog(pin.decorIDs, pin.name)
end

-------------------------------------------------------------------------------
-- Vendor card: the pin's hover panel -- vendor info, a grid of item slots
-- (quality border on a dark backing; greyed + check mark when collected)
-- and the click hints. Our own frame rather than GameTooltip, so the card
-- can be moused into and GameTooltip stays free for the hovered item (which
-- also gets TooltipModelPreview's 3D model, hooked onto GameTooltip).
-------------------------------------------------------------------------------
local CARD_PAD      = 10
local SLOT_SIZE     = 32
local SLOT_GAP      = 4
local GRID_COLS     = 7
local GRID_MAX_ROWS = 4
local CARD_W        = CARD_PAD * 2 + GRID_COLS * SLOT_SIZE + (GRID_COLS - 1) * SLOT_GAP
local TITLE_H       = 18
local LINE_H        = 14
local HIDE_GRACE    = 0.25  -- seconds the cursor may spend between pin and card

local card        -- created on first hover
local slots = {}

local function HideCard()
    if not card then return end
    card:Hide()
    card.owner = nil
    local o = GameTooltip:GetOwner()
    if o and o.isVendorCardSlot then GameTooltip:Hide() end
end

local function Slot_OnEnter(self)
    local it = self.item
    if not (it and card) then return end
    GameTooltip:SetOwner(self, "ANCHOR_NONE")
    -- Beside the card (toward the map's middle), never over the grid.
    if card.onLeft then
        GameTooltip:SetPoint("TOPRIGHT", card, "TOPLEFT", -2, 0)
    else
        GameTooltip:SetPoint("TOPLEFT", card, "TOPRIGHT", 2, 0)
    end
    if it.itemID and it.itemID > 0 then
        GameTooltip:SetItemByID(it.itemID)
    else
        GameTooltip:AddLine(it.name or "?", 1, 1, 1)
    end
    GameTooltip:AddLine(" ")
    GameTooltip:AddLine("|cff00ff00Click:|r show in Hearth & Seek", 0.7, 0.7, 0.7)
    GameTooltip:Show()
end

local function Slot_OnLeave()
    GameTooltip:Hide()
end

local function Slot_OnClick(self)
    local pin = card and card.owner
    if pin and self.item then
        OpenVendorInCatalog(pin.decorIDs, pin.name, self.item)
    end
end

local function GetSlot(i)
    local s = slots[i]
    if s then return s end
    s = CreateFrame("Button", nil, card)
    s:SetSize(SLOT_SIZE, SLOT_SIZE)
    s.isVendorCardSlot = true
    -- Quality-colored square with a dark backing inset 1px: reads as a
    -- quality border around the icon.
    s.border = s:CreateTexture(nil, "BACKGROUND")
    s.border:SetAllPoints()
    s.backing = s:CreateTexture(nil, "BORDER")
    s.backing:SetPoint("TOPLEFT", 1, -1)
    s.backing:SetPoint("BOTTOMRIGHT", -1, 1)
    s.backing:SetColorTexture(0.03, 0.03, 0.05, 1)
    s.icon = s:CreateTexture(nil, "ARTWORK")
    s.icon:SetPoint("TOPLEFT", 2, -2)
    s.icon:SetPoint("BOTTOMRIGHT", -2, 2)
    s.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)  -- crop the icon's own border
    s.check = s:CreateTexture(nil, "OVERLAY")
    s.check:SetSize(14, 14)
    s.check:SetPoint("BOTTOMRIGHT", 3, -3)
    s.check:SetTexture("Interface\\RaidFrame\\ReadyCheck-Ready")
    local hl = s:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints(s.icon)
    hl:SetColorTexture(1, 1, 1, 0.2)
    s:SetScript("OnEnter", Slot_OnEnter)
    s:SetScript("OnLeave", Slot_OnLeave)
    s:SetScript("OnClick", Slot_OnClick)
    slots[i] = s
    return s
end

local function NewLine(font)
    local fs = card:CreateFontString(nil, "OVERLAY", font)
    fs:SetWidth(CARD_W - CARD_PAD * 2)
    fs:SetJustifyH("LEFT")
    fs:SetWordWrap(false)
    return fs
end

local function CreateCard()
    -- Parented to the map (hidden with it); TOOLTIP strata, above the pins.
    card = CreateFrame("Frame", nil, WorldMapFrame, "BackdropTemplate")
    card:SetFrameStrata("TOOLTIP")
    card:SetClampedToScreen(true)
    card:EnableMouse(true)
    -- Same post-combat geometry-taint workaround as TooltipModelPreview:
    -- BackdropTemplate reads GetWidth/GetHeight on show/resize, so serve
    -- the sizes we set ourselves.
    card._w, card._h = CARD_W, 100
    card.GetWidth = function() return card._w end
    card.GetHeight = function() return card._h end
    card:SetBackdrop({
        bgFile   = "Interface\\Tooltips\\UI-Tooltip-Background",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        edgeSize = 12,
        insets   = { left = 3, right = 3, top = 3, bottom = 3 },
    })
    card:SetBackdropColor(0.05, 0.05, 0.08, 0.95)
    card:SetBackdropBorderColor(0.6, 0.6, 0.6, 0.8)

    card.title   = NewLine("HearthAndSeek_Normal")
    card.title:SetPoint("TOPLEFT", CARD_PAD, -CARD_PAD)
    card.faction = NewLine("HearthAndSeek_NormalSmall")
    card.counts  = NewLine("HearthAndSeek_NormalSmall")
    card.counts:SetTextColor(0.85, 0.85, 0.85)
    card.more    = NewLine("HearthAndSeek_NormalSmall")
    card.more:SetTextColor(0.6, 0.6, 0.6)
    card.hint1   = NewLine("HearthAndSeek_NormalSmall")
    card.hint1:SetText("|cff00ff00Click:|r show all in Hearth & Seek")
    card.hint1:SetTextColor(0.7, 0.7, 0.7)
    card.hint2   = NewLine("HearthAndSeek_NormalSmall")
    card.hint2:SetText("|cff00ff00Ctrl+Right Click:|r set waypoint")
    card.hint2:SetTextColor(0.7, 0.7, 0.7)

    -- Clicking the card's background acts like clicking its pin.
    card:SetScript("OnMouseUp", function(self, button)
        if self.owner then HandleVendorClick(self.owner, button) end
    end)
    -- Stay while the cursor is on the pin or the card (with a short grace
    -- to cross between them); hide otherwise.
    card:SetScript("OnUpdate", function(self, elapsed)
        local owner = self.owner
        if self:IsMouseOver() or (owner and owner:IsVisible() and owner:IsMouseOver()) then
            self.away = 0
        else
            self.away = (self.away or 0) + elapsed
            if self.away > HIDE_GRACE then HideCard() end
        end
    end)
    -- A shown child would reappear with the map; hide it with the map.
    WorldMapFrame:HookScript("OnHide", HideCard)
    card:Hide()
end

local function ShowCard(pin)
    if not card then CreateCard() end
    card.owner = pin
    card.away = 0

    card.title:SetText(pin.name or "Vendor")
    local y = -CARD_PAD - TITLE_H
    local fc = pin.faction and FACTION_COLORS[pin.faction]
    if fc then
        card.faction:SetText(pin.faction)
        card.faction:SetTextColor(fc[1], fc[2], fc[3])
        card.faction:SetPoint("TOPLEFT", CARD_PAD, y)
        card.faction:Show()
        y = y - LINE_H
    else
        card.faction:Hide()
    end
    local decorIDs = pin.decorIDs or {}
    local total = #decorIDs
    card.counts:SetText(string.format("%d decor %s \194\183 %d missing", -- middle dot
        total, (total == 1) and "item" or "items", pin.missingCount or 0))
    card.counts:SetPoint("TOPLEFT", CARD_PAD, y)
    y = y - LINE_H - 6

    -- Missing items first, then collected; alphabetical within each.
    local items = NS.CatalogData and NS.CatalogData.Items or {}
    local list = {}
    for _, decorID in ipairs(decorIDs) do
        local it = items[decorID]
        if it then list[#list + 1] = { item = it, collected = IsCollected(decorID) } end
    end
    table.sort(list, function(a, b)
        if a.collected ~= b.collected then return not a.collected end
        return (a.item.name or "") < (b.item.name or "")
    end)

    local shown = math.min(#list, GRID_COLS * GRID_MAX_ROWS)
    for i = 1, shown do
        local e, s = list[i], GetSlot(i)
        local col = (i - 1) % GRID_COLS
        local row = math.floor((i - 1) / GRID_COLS)
        s:ClearAllPoints()
        s:SetPoint("TOPLEFT", card, "TOPLEFT",
            CARD_PAD + col * (SLOT_SIZE + SLOT_GAP), y - row * (SLOT_SIZE + SLOT_GAP))
        s.item = e.item
        s.icon:SetTexture(e.item.iconTexture or "Interface\\Icons\\INV_Misc_QuestionMark")
        s.icon:SetDesaturated(e.collected)
        s.icon:SetAlpha(e.collected and 0.55 or 1)
        local qc = NS.QualityColors and (NS.QualityColors[e.item.quality] or NS.QualityColors[1])
        if qc then
            s.border:SetColorTexture(qc[1], qc[2], qc[3], e.collected and 0.45 or 1)
        else
            s.border:SetColorTexture(0.5, 0.5, 0.5, 1)
        end
        s.check:SetShown(e.collected)
        s:Show()
    end
    for i = shown + 1, #slots do
        slots[i]:Hide()
        slots[i].item = nil
    end
    local rows = math.ceil(shown / GRID_COLS)
    if rows > 0 then
        y = y - rows * SLOT_SIZE - (rows - 1) * SLOT_GAP
    end
    if #list > shown then
        card.more:SetText(string.format("+%d more", #list - shown))
        card.more:SetPoint("TOPLEFT", CARD_PAD, y - 4)
        card.more:Show()
        y = y - 4 - LINE_H
    else
        card.more:Hide()
    end

    y = y - 8
    card.hint1:SetPoint("TOPLEFT", CARD_PAD, y)
    y = y - LINE_H
    -- Ctrl+Right Click is TomTom's world-map waypoint (the right click passes
    -- through the pin to the map); without TomTom nothing handles it.
    if _G["TomTom"] then
        card.hint2:SetPoint("TOPLEFT", CARD_PAD, y)
        card.hint2:Show()
        y = y - LINE_H
    else
        card.hint2:Hide()
    end

    card._h = CARD_PAD - 2 - y
    card:SetSize(CARD_W, card._h)

    -- Open toward the middle of the map (pin coords are 0-100 on the viewed
    -- map), so the card rarely needs clamping.
    card:ClearAllPoints()
    card.onLeft = (pin.x or 0) > 55
    local v = ((pin.y or 0) > 60) and "BOTTOM" or "TOP"
    if card.onLeft then
        card:SetPoint(v .. "RIGHT", pin, v .. "LEFT", -2, 0)
    else
        card:SetPoint(v .. "LEFT", pin, v .. "RIGHT", 2, 0)
    end
    card:Show()
end

function HearthAndSeekVendorPinMixin:OnMouseEnter()
    ShowCard(self)
end

function HearthAndSeekVendorPinMixin:OnMouseLeave() -- luacheck: ignore 212
    -- Nothing to do: the card hides itself once the cursor is off both the
    -- pin and the card (see its OnUpdate).
end

-- No SetPropagateMouseClicks: a plain click reaching the canvas underneath
-- would navigate the map away.
function HearthAndSeekVendorPinMixin:OnMouseUp(button)
    HandleVendorClick(self, button)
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
    -- The pins are released (their pooled frames get handed out again), so
    -- a card describing one of them would go stale: close it.
    HideCard()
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
            local pin = map:AcquirePin(PIN_TEMPLATE, p)
            -- Vendors with something missing draw one level above fully-
            -- collected ones, so where pins overlap (a city's pins projected
            -- onto its zone map) a greyed pin never buries a useful one.
            -- The base level is recorded once: pooled pins are reused.
            if pin and pin.GetFrameLevel then
                pin.baseFrameLevel = pin.baseFrameLevel or pin:GetFrameLevel()
                pin:SetFrameLevel(pin.baseFrameLevel
                    + (((pin.missingCount or 0) > 0) and 1 or 0))
            end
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
-- duplicate its internals), then the pins are redrawn -- only while the map
-- is open (a closed map redraws from the cache when it next opens). Same
-- event set as the grid's refresh: decor can be collected through quests,
-- achievements and storage updates, not just the decor chest.
-------------------------------------------------------------------------------
local refreshFrame = CreateFrame("Frame")
refreshFrame:RegisterEvent("HOUSE_DECOR_ADDED_TO_CHEST")
refreshFrame:RegisterEvent("QUEST_TURNED_IN")
refreshFrame:RegisterEvent("ACHIEVEMENT_EARNED")
refreshFrame:RegisterEvent("HOUSING_STORAGE_UPDATED")
refreshFrame:RegisterEvent("HOUSING_STORAGE_ENTRY_UPDATED")
refreshFrame:RegisterEvent("NEW_HOUSING_ITEM_ACQUIRED")

local refreshPending = false
refreshFrame:SetScript("OnEvent", function()
    if refreshPending then return end
    refreshPending = true
    C_Timer.After(0.5, function()
        refreshPending = false
        if not (WorldMapFrame and WorldMapFrame:IsShown()) then return end
        if NS.UI and NS.UI.RefreshOwnershipCache then
            NS.UI.RefreshOwnershipCache()
        end
        MapVendorPins.Refresh()
    end)
end)

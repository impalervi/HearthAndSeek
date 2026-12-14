-------------------------------------------------------------------------------
-- HearthAndSeek: MapVendorPins.lua
--
-- World-map pins for housing decor vendors. All the aggregation logic (which
-- vendors, which coordinates, how a sub-map's pins project onto its parent,
-- which items go in the hover card) lives in the pure, unit-tested
-- Core/MapVendorIndex.lua; this file is the WoW-API wiring: the pin mixin
-- (icon, hover card, click handling), the MapCanvasDataProviderMixin that
-- registers pins with WorldMapFrame, and the faction-aware vendor index
-- built from it. Collection-state changes reach us through CatalogGrid's
-- single NS.UI.OnOwnershipChanged signal (CatalogGrid.lua owns the
-- ownership cache) rather than a duplicate event frame of our own.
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

--- data = { x, y, name, npcID, faction, decorIDs } (from
--- MapVendorIndex.PinsForMap; x/y on the 0-100 scale of the viewed map).
function HearthAndSeekVendorPinMixin:OnAcquired(data)
    self.x = data.x
    self.y = data.y
    self.name = data.name
    self.npcID = data.npcID
    self.faction = data.faction
    self.decorIDs = data.decorIDs or {}

    self:SetPosition(data.x / 100, data.y / 100)

    -- Greyed when nothing is missing. (RefreshAllData has already built
    -- the ownership cache before acquiring pins.)
    local anyMissing = false
    if NS.UI and NS.UI.CatalogGrid_IsCollected then
        for _, decorID in ipairs(self.decorIDs) do
            if not NS.UI.CatalogGrid_IsCollected(decorID) then
                anyMissing = true
                break
            end
        end
    end
    if self.Icon then
        self.Icon:SetDesaturated(not anyMissing)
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

-- Open the catalog restricted to EXACTLY these decorIDs (not a name search --
-- search only matches an item's PRIMARY vendor, so additional/faction
-- vendors would show an incomplete list); optionally show one of them in
-- the detail panel. The world map stays open when possible: NS.UI.OpenCatalog
-- raises the catalog above it (or closes it, if the map sits above any
-- strata the catalog can safely use) -- see UI/CatalogFrame.lua.
local function OpenVendorInCatalog(decorIDs, label, focusItem)
    local itemSet = {}
    for _, decorID in ipairs(decorIDs or {}) do
        itemSet[decorID] = true
    end
    NS.UI.OpenCatalog({
        itemSet   = itemSet,
        label     = label or "Vendor",
        focusItem = focusItem,
        overFrame = WorldMapFrame,
    })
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
-- 5 rows x 7 = 35 slots. Bigger vendors (up to 66 items) would make the
-- card taller than most of the map; the rest is one click away (pin click
-- opens the full list in the catalog), and the card says so.
local GRID_MAX_ROWS = 5
local CARD_W        = CARD_PAD * 2 + GRID_COLS * SLOT_SIZE + (GRID_COLS - 1) * SLOT_GAP
local TITLE_H       = 18
local LINE_H        = 14
local HIDE_GRACE    = 0.25  -- seconds the cursor may spend between pin and card

-- Card placement thresholds (pin x/y are 0-100 on the viewed map): past
-- CARD_FLIP_X_PCT the card opens to the pin's LEFT instead of its right;
-- past CARD_FLIP_Y_PCT it opens ABOVE the pin (anchored by its own BOTTOM)
-- instead of below -- both keep the card toward the map's middle, where it
-- rarely needs clamping.
local CARD_FLIP_X_PCT = 55
local CARD_FLIP_Y_PCT = 60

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
    local costText = NS.UI and NS.UI.FormatVendorCosts and NS.UI.FormatVendorCosts(it)
    if costText then
        GameTooltip:AddLine("Cost: " .. costText, 0.9, 0.9, 0.9)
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
    local items = NS.CatalogData and NS.CatalogData.Items or {}
    -- With "Show already collected items" OFF (mapVendorPinsMissingOnly)
    -- the grid shows just the missing items; the counts line always
    -- reflects the vendor's FULL list (CardItems' total/missing are computed
    -- before that filter, only `list`/`hidden` are affected by it).
    local missingOnly = NS.db and NS.db.settings and NS.db.settings.mapVendorPinsMissingOnly
    local cards = NS.MapVendorIndex.CardItems(decorIDs, items, IsCollected, {
        missingOnly = missingOnly,
        max = GRID_COLS * GRID_MAX_ROWS,
    })
    card.counts:SetText(string.format("%d decor %s \194\183 %d missing", -- middle dot
        cards.total, (cards.total == 1) and "item" or "items", cards.missing))
    card.counts:SetPoint("TOPLEFT", CARD_PAD, y)
    y = y - LINE_H - 6

    local list = cards.list
    local shown = #list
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
    if cards.hidden > 0 then
        card.more:SetText(string.format("Showing %d of %d - click the pin to see all",
            shown, shown + cards.hidden))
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
    card.onLeft = (pin.x or 0) > CARD_FLIP_X_PCT
    local v = ((pin.y or 0) > CARD_FLIP_Y_PCT) and "BOTTOM" or "TOP"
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
-- Vendor index: built lazily, once per session PER FACTION, and cached per
-- faction thereafter -- a neutral Pandaren who later chooses Alliance or
-- Horde (NEUTRAL_FACTION_SELECT_RESULT, see Registration below) gets a
-- freshly built index for that faction rather than the "show everyone"
-- index it had before choosing.
-------------------------------------------------------------------------------
local vendorIndexByFaction = {}  -- "Alliance" | "Horde" | "neutral" -> index

local function getPlayerFaction()
    -- NS.DebugFaction overrides the real faction the same way the detail
    -- panel's GetPlayerFaction does (see UI/CatalogDetail.lua), so /hs debug
    -- faction also steers which vendor pins show.
    local f = NS.DebugFaction
    if f ~= "Alliance" and f ~= "Horde" then
        f = UnitFactionGroup and UnitFactionGroup("player")
    end
    if f == "Alliance" or f == "Horde" then return f end
    return nil
end

local function ensureIndex()
    if not (NS.CatalogData and NS.CatalogData.Items and NS.MapVendorIndex) then return nil end
    local faction = getPlayerFaction()
    local key = faction or "neutral"
    local index = vendorIndexByFaction[key]
    if index then return index end
    index = NS.MapVendorIndex.BuildVendorMapIndex(NS.CatalogData.Items, {
        zoneToMapID = NS.CatalogData.ZoneToMapID,
        faction     = faction,
    })
    vendorIndexByFaction[key] = index
    return index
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

local refreshing, refreshAgain = false, false

function Provider:RefreshAllData()
    -- Re-entrancy guard: a redraw requested while one is running (e.g. the
    -- ownership-changed signal fired from inside it) runs once afterwards
    -- instead of nesting -- a nested redraw would leave the outer one
    -- acquiring every pin a second time.
    if refreshing then
        refreshAgain = true
        return
    end
    refreshing = true
    -- Build the ownership cache BEFORE drawing (building it fires the
    -- ownership-changed signal, which asks for a redraw).
    if NS.UI and NS.UI.CatalogGrid_EnsureOwnership then
        NS.UI.CatalogGrid_EnsureOwnership()
    end
    refreshAgain = false
    local ok, err = pcall(self.DrawPins, self)
    refreshing = false
    if not ok then error(err, 0) end
    if refreshAgain then
        refreshAgain = false
        self:RefreshAllData()
    end
end

function Provider:DrawPins()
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

    -- Which pins to draw, and whether each has something missing.
    local visible = {}
    for _, p in ipairs(pins) do
        local anyMissing = false
        for _, decorID in ipairs(p.decorIDs) do
            if not IsCollected(decorID) then
                anyMissing = true
                break
            end
        end
        if anyMissing or not missingOnly then
            visible[#visible + 1] = { data = p, missing = anyMissing }
        end
    end

    -- Stable stacking: every pin gets its own frame level from a fixed order,
    -- so overlapping pins keep the same one on top across redraws (pooled
    -- frames are handed out in arbitrary order, and same-level siblings draw
    -- in frame order). Vendors with something missing go above fully-
    -- collected ones (a greyed pin never buries a useful one); otherwise
    -- southern pins over northern ones, then west to east. Hiding pins (the
    -- collected-items toggle) only removes entries, never reorders the rest.
    table.sort(visible, function(a, b)
        if a.missing ~= b.missing then return b.missing end
        if a.data.y ~= b.data.y then return a.data.y < b.data.y end
        if a.data.x ~= b.data.x then return a.data.x < b.data.x end
        return (a.data.npcID or 0) < (b.data.npcID or 0)
    end)

    for rank, v in ipairs(visible) do
        local pin = map:AcquirePin(PIN_TEMPLATE, v.data)
        -- Register the rank as this pin's index within the vignette frame-
        -- level range (the canvas's own per-pin ordering mechanism), so the
        -- order survives the canvas re-applying pin frame levels later. A
        -- plain SetFrameLevel was overwritten by that re-apply, putting all
        -- pins back on one level in arbitrary order.
        if pin and pin.UseFrameLevelType and pin.ApplyFrameLevel then
            pin:UseFrameLevelType("PIN_FRAME_LEVEL_VIGNETTE", rank)
            pin:ApplyFrameLevel()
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
        -- Ticked = the default (show everything). Unticked = missing-only:
        -- hide fully-collected vendors' pins and trim the hover card's grid
        -- to the missing items (setting mapVendorPinsMissingOnly = true).
        local missing = rootDescription:CreateCheckbox(
            "Show already collected items",
            function() return not MapVendorPins.IsMissingOnly() end,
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
-- no-op here would mean no pins ever, with no error). The ownership-changed
-- subscription waits on the same events: CatalogGrid.lua (which defines
-- NS.UI.OnOwnershipChanged) loads after this file, but by PLAYER_LOGIN /
-- our own ADDON_LOADED every file in the TOC has already run.
local registered = false
local ownershipSubscribed = false
local loginFrame = CreateFrame("Frame")
loginFrame:RegisterEvent("PLAYER_LOGIN")
loginFrame:RegisterEvent("ADDON_LOADED")
loginFrame:SetScript("OnEvent", function(self)
    if not registered and WorldMapFrame and WorldMapFrame.AddDataProvider then
        WorldMapFrame:AddDataProvider(Provider)
        registered = true
    end
    if not ownershipSubscribed and NS.UI and NS.UI.OnOwnershipChanged then
        ownershipSubscribed = true
        -- CatalogGrid owns the ownership cache and is the ONLY thing that
        -- rebuilds it; this is the one signal for "collection state may
        -- have changed" (fired on every (re)build, including once a
        -- cold-cache retry finally succeeds), so pins never get stuck
        -- showing a stale "everything missing" snapshot and collection
        -- events no longer trigger a second full rebuild of their own.
        NS.UI.OnOwnershipChanged(MapVendorPins.Refresh)
    end
    if registered and ownershipSubscribed then self:UnregisterAllEvents() end
end)

-------------------------------------------------------------------------------
-- Faction selection: a neutral Pandaren choosing Alliance or Horde changes
-- which faction-locked vendors are pinnable. ensureIndex already caches the
-- index per faction and builds the new one on demand; this just redraws
-- with it if the map happens to be open already.
-------------------------------------------------------------------------------
local factionFrame = CreateFrame("Frame")
factionFrame:RegisterEvent("NEUTRAL_FACTION_SELECT_RESULT")
factionFrame:SetScript("OnEvent", function()
    MapVendorPins.Refresh()
end)

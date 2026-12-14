-------------------------------------------------------------------------------
-- HearthAndSeek: CatalogGrid.lua
-- Icon grid display, filtering engine (with dynamic counts), and scrollable grid.
-------------------------------------------------------------------------------
local addonName, NS = ...

NS.UI = NS.UI or {}

local CatSizing = nil
local gridButtons = {}
local gridParent = nil
local gridModelScenesSuppressed = false
local GRID_H_MARGIN = 24  -- fixed left/right margin inside the center panel
local BASE_ICON_SIZE = 110

-- Compute overlay sizes/offsets scaled to current icon size
local function GetOverlayMetrics()
    local iconSize = CatSizing and CatSizing.GridItemSize or BASE_ICON_SIZE
    local scale = iconSize / BASE_ICON_SIZE
    return {
        checkSize   = math.floor(20 * scale + 0.5),
        checkOffset = math.floor(6 * scale + 0.5),
        starSize    = math.floor(21 * scale + 0.5),
        starOffset  = math.floor(8 * scale + 0.5),
    }
end

-- Compute ModelScene inset scaled to current icon size
local function GetModelInset()
    local iconSize = CatSizing and CatSizing.GridItemSize or BASE_ICON_SIZE
    return math.floor(8 * iconSize / BASE_ICON_SIZE + 0.5)
end

-- Update overlays on all existing grid buttons after icon size change
local function UpdateOverlayMetrics()
    local m = GetOverlayMetrics()
    for _, btn in ipairs(gridButtons) do
        if btn.Collected then
            btn.Collected:SetSize(m.checkSize, m.checkSize)
            btn.Collected:ClearAllPoints()
            btn.Collected:SetPoint("BOTTOMRIGHT", -m.checkOffset, m.checkOffset)
        end
        if btn.FavoriteStar then
            btn.FavoriteStar:SetSize(m.starSize, m.starSize)
            btn.FavoriteStar:ClearAllPoints()
            btn.FavoriteStar:SetPoint("TOPLEFT", m.starOffset, -m.starOffset)
        end
        if btn._modelScene then
            local inset = GetModelInset()
            btn._modelScene:ClearAllPoints()
            btn._modelScene:SetPoint("TOPLEFT", inset, -inset)
            btn._modelScene:SetPoint("BOTTOMRIGHT", -inset, inset)
        end
    end
end

-- Multi-select filter state (empty set = no filter = show all)
local filterState = {
    sources     = {},   -- { ["Vendor"] = true, ... }
    zones       = {},   -- { ["Stormwind City"] = true, ... }
    qualities   = {},   -- { [3] = true, [4] = true, ... }
    professions = {},   -- { ["Tailoring"] = true, ... }
    factions    = {},   -- { ["alliance"] = true, ... } (buckets: alliance/horde/neutral)
    searchText  = "",
    -- Collection state: all true by default (show everything)
    collected       = true,
    notCollected    = true,
    subcategories = {},  -- { [subcatID] = true, ... }
    categories    = {},  -- { [categoryID] = true, ... } — top-level category (OR);
                         -- has no sidebar widget, only its own footer pills.
                         -- Used by the "Alert Filters" preset dropdown.
    themes        = {},  -- { [themeID] = true, ... }

    -- Collections section toggles — table-driven (see COLLECTION_FILTERS
    -- below). Each entry sets `filterState[<key>] = false` here and the
    -- filter loop reads that state through the registry. To add a third
    -- toggle you add one entry to the registry + one default here.
    onlyFavorites = false,
    recentlyAdded = false,
}

-- COLLECTION_FILTERS — registry for toggles in the "Collections" sidebar
-- section (currently "Only Favorites" + "Recently Added"). Each entry
-- drives:
--   - the filterState boolean (keyed by `key`)
--   - save/reset/restore (enumerated by iterating the registry)
--   - dynamic-count accumulator (`dynCounts[countKey]`)
--   - per-item membership check (`matches(id, ctx)`)
--   - the SectionBuilders toggle dispatcher (key matches itemDef.key)
--
-- Adding a third toggle requires ONLY: one entry here, one filterState
-- default above, and one itemDef in UI/CatalogFrame.lua's FILTER_SECTIONS.
-- Save/reset/restore and all dyn-count formulas consume the registry
-- and pick up new entries automatically. No per-formula plumbing work.
local STATIC_COLLECTION_FILTERS = {
    {
        key      = "onlyFavorites",
        countKey = "favorites",
        -- ctx carries per-ApplyFilters caches so matches() doesn't have
        -- to re-resolve NS.favorites / NS.CatalogData on every item.
        matches  = function(id, ctx)
            return ctx.favoritesDB[id] and true or false
        end,
    },
    {
        key      = "recentlyAdded",
        countKey = "recentlyAdded",
        matches  = function(id, ctx)
            return ctx.recentlyAddedSet[id] == true
        end,
    },
}

-- User-defined named collections add one filter entry each. Built fresh
-- each call so creates/renames/deletes are always reflected without an
-- explicit refresh hook on every consumer site. The naming convention
-- "userCol_<name>" is stable across the addon — the same key feeds the
-- filter dropdown checkboxes, filterState, save/restore, and counts.
local function COLLECTION_FILTERS()
    local out = {}
    for i, cf in ipairs(STATIC_COLLECTION_FILTERS) do
        out[i] = cf
    end
    if NS.Collections and NS.Collections.List then
        for _, name in ipairs(NS.Collections.List()) do
            local n = name  -- closure capture
            out[#out + 1] = {
                key      = "userCol_" .. n,
                countKey = "userCol_" .. n,
                userCollectionName = n,
                matches  = function(id)
                    return NS.Collections.Contains(n, id)
                end,
            }
        end
    end
    return out
end
local filteredItems = {}

-- The subcatID → categoryID reverse map now lives in Core/ItemFilter.lua
-- (exposed as ctx.catOfSubcat). Both the per-item predicate and the dynamic-
-- count block below share that single source of truth.

--- Save current filter state to SavedVariables (excludes searchText).
local function SaveFilterState()
    if not (NS.db and NS.db.settings and NS.db.settings.rememberFilters) then return end
    local saved = {
        sources       = CopyTable(filterState.sources),
        zones         = CopyTable(filterState.zones),
        qualities     = CopyTable(filterState.qualities),
        professions   = CopyTable(filterState.professions),
        factions      = CopyTable(filterState.factions),
        subcategories = CopyTable(filterState.subcategories),
        categories    = CopyTable(filterState.categories),
        themes        = CopyTable(filterState.themes),
        collected     = filterState.collected,
        notCollected  = filterState.notCollected,
    }
    -- Registry-driven: persist every Collections-section toggle automatically.
    for _, cf in ipairs(COLLECTION_FILTERS()) do
        saved[cf.key] = filterState[cf.key]
    end
    NS.db.savedFilters = saved
end

--- Expose filter state for sidebar sync.
--- Drop a stale Collections-section filter key from filterState +
--- savedFilters. Called when a user collection is renamed (old key
--- becomes orphaned) or deleted.
function NS.UI.CatalogGrid_ForgetCollectionKey(key)
    if not key then return end
    filterState[key] = nil
    if NS.db and NS.db.savedFilters then
        NS.db.savedFilters[key] = nil
    end
end

function NS.UI.CatalogGrid_GetFilterState()
    return filterState
end

local scrollOffset = 0   -- fractional row offset (e.g. 2.3 = row 2 + 30%)
local totalRows = 0      -- total rows needed for all filtered items
local visibleRows = 5    -- rows visible at once (set from CatSizing.GridRows)
local scrollBarUpdating = false  -- guard against recursive OnValueChanged
local scrollTarget = 0   -- target scroll position for smooth animation
local scrollAnimFrame = nil  -- OnUpdate frame for smooth scrolling
local BASE_SCROLL_SPEED = 15  -- exponential decay constant (scaled by row height)

-------------------------------------------------------------------------------
-- Search synonyms: query term → related terms to also search for.
-- Only single-word exact matches trigger expansion.
-------------------------------------------------------------------------------
local SEARCH_SYNONYMS = {
    -- Seating
    chair       = { "stool", "bench", "seat", "throne" },
    stool       = { "chair", "bench", "seat" },
    bench       = { "chair", "stool", "seat" },
    seat        = { "chair", "stool", "bench", "throne" },
    throne      = { "chair", "seat" },
    -- Tables & surfaces
    table       = { "desk", "counter", "workbench", "stand" },
    desk        = { "table", "counter", "workbench" },
    counter     = { "table", "desk" },
    -- Lighting
    lamp        = { "lantern", "candle", "chandelier", "sconce" },
    lantern     = { "lamp", "candle" },
    candle      = { "lamp", "lantern", "candlestick" },
    chandelier  = { "lamp" },
    light       = { "lamp", "lantern", "candle", "chandelier", "sconce", "torch" },
    -- Storage
    shelf       = { "bookcase", "bookshelf", "rack" },
    bookcase    = { "shelf", "bookshelf", "rack" },
    bookshelf   = { "shelf", "bookcase", "rack" },
    cabinet     = { "cupboard", "wardrobe", "armoire" },
    chest       = { "trunk", "crate", "coffer", "strongbox" },
    crate       = { "chest", "box", "trunk" },
    box         = { "crate", "chest" },
    barrel      = { "keg", "cask" },
    keg         = { "barrel", "cask" },
    -- Structural
    door        = { "doorway", "gate", "archway" },
    doorway     = { "door", "gate", "archway" },
    gate        = { "door", "doorway" },
    wall        = { "partition", "divider" },
    pillar      = { "column", "post" },
    column      = { "pillar", "post" },
    fence       = { "railing", "barrier" },
    railing     = { "fence", "barrier", "banister" },
    stairs      = { "steps", "staircase" },
    steps       = { "stairs", "staircase" },
    -- Nature
    tree        = { "sapling" },
    flower      = { "blossom", "bloom", "poppy", "rose", "lily" },
    plant       = { "bush", "shrub", "fern", "vine", "ivy" },
    bush        = { "shrub", "hedge" },
    shrub       = { "bush", "hedge" },
    -- Decor
    rug         = { "carpet", "mat" },
    carpet      = { "rug", "mat" },
    painting    = { "portrait", "artwork" },
    banner      = { "flag", "pennant", "tapestry" },
    flag        = { "banner", "pennant" },
    tapestry    = { "banner", "curtain" },
    curtain     = { "drape", "tapestry" },
    -- Common
    bed         = { "cot", "hammock", "mattress", "bunk" },
    coffin      = { "casket", "sarcophagus" },
    wagon       = { "cart", "carriage" },
    cart        = { "wagon", "carriage" },
    statue      = { "sculpture", "figurine", "bust" },
    fountain    = { "well" },
    weapon      = { "sword", "axe", "mace", "polearm", "dagger" },
    sword       = { "blade" },
    cauldron    = { "pot", "kettle" },
    pot         = { "cauldron", "kettle", "vase", "planter" },
    -- Theme keywords (map common terms to theme names)
    holy        = { "sacred" },
    divine      = { "sacred" },
    chapel      = { "sacred" },
    cathedral   = { "sacred" },
    altar       = { "sacred" },
    gothic      = { "macabre" },
    spooky      = { "macabre" },
    dark        = { "macabre" },
    creepy      = { "macabre" },
    elegant     = { "noble" },
    regal       = { "noble" },
    royal       = { "noble" },
    magical     = { "arcane" },
    mystic      = { "arcane" },
    enchanted   = { "arcane" },
    cozy        = { "rustic", "tavern" },
    cottage     = { "rustic" },
    library     = { "lorekeeper" },
    scholar     = { "lorekeeper" },
    study       = { "lorekeeper" },
    pub         = { "tavern" },
    inn         = { "tavern" },
    kitchen     = { "tavern" },
    druid       = { "nature" },
    forest      = { "nature" },
    garden      = { "nature" },
    fairy       = { "fae" },
    whimsical   = { "fae" },
    nautical    = { "pirate" },
    ship        = { "pirate" },
    steampunk   = { "tinker" },
    gnome       = { "tinker", "gnomish" },
    engineer    = { "tinker" },
    trophy      = { "armory" },
    military    = { "armory" },
    barracks    = { "armory" },
    demonic     = { "fel" },
    shadow      = { "void" },
    cosmic      = { "void" },
    -- Mail / Postal
    mailbox     = { "postbox", "postal", "postbag" },
    postbox     = { "mailbox", "postal", "postbag" },
    postal      = { "mailbox", "postbox", "postbag" },
    postbag     = { "mailbox", "postbox", "postal" },
    mail        = { "mailbox", "postbox", "postal", "postbag" },
}

--- For short queries (≤3 chars), require word-boundary match to avoid false
--- positives like "pet" matching "carpet". Iterates through all occurrences
--- to find one that sits at word boundaries (non-alpha or string edge).
local function WordStartFind(haystack, needle)
    local pos = 1
    while true do
        local s, e = haystack:find(needle, pos, true)
        if not s then return nil end
        -- Only require a leading word boundary (start-of-word match).
        -- "ax" matches "Axe" and "Battle Axe" but not "relaxing".
        local before = (s == 1) or not haystack:sub(s - 1, s - 1):match("%a")
        if before then return s end
        pos = e + 1
    end
end

--- Check if haystack contains needle. Uses start-of-word matching for short
--- needles (≤3 chars) and plain substring for longer ones.
local function FieldContains(haystack, needle)
    if not haystack then return false end
    if #needle <= 3 then
        return WordStartFind(haystack, needle) ~= nil
    end
    return haystack:find(needle, 1, true) ~= nil
end

--- Expand a query into a list of search terms using the synonym table.
--- Only exact single-word queries trigger expansion.
local function ExpandSynonyms(query)
    local synonyms = SEARCH_SYNONYMS[query]
    if not synonyms then return { query } end
    local terms = { query }
    for _, s in ipairs(synonyms) do
        terms[#terms + 1] = s
    end
    return terms
end

-- Caches
local hyperlinkCache = {}
local ownershipCache = {}       -- decorID → { collected=bool }
local ownershipCacheBuilt = false
local ownershipReady = false    -- cache reflects REAL data (not a cold all-zero read)
local ownershipRetryCount = 0
local OWNERSHIP_MAX_RETRIES = 5
local OWNERSHIP_RETRY_DELAY = 1.0  -- seconds between retries
local achievementCache = nil
local achievementCacheReady = false
local achievementCacheNextID = 1
local ACHIEVEMENT_MAX_ID = 65000
local ACHIEVEMENT_BATCH_SIZE = 5000
local bossEncounterCache = nil
local ownershipListeners = {}  -- fn, fn, ... — see NS.UI.OnOwnershipChanged below

-------------------------------------------------------------------------------
-- Ownership cache (built from C_HousingCatalog runtime data)
-------------------------------------------------------------------------------
local iconCache = {}  -- decorID → runtime iconTexture (lazy backfill for missing static icons)

-- Prime the Housing Catalog backend so that GetCatalogEntryInfoByRecordID
-- returns real quantity data without requiring the user to open the native
-- Housing Dashboard first. Instantiating a catalog searcher and running a
-- search triggers Blizzard's side to populate the client-side cache; we
-- never read from the searcher itself. Silent on clients that don't expose
-- the searcher API (older patches).
local function PrimeHousingCatalog()
    if not C_HousingCatalog or not C_HousingCatalog.CreateCatalogSearcher then return end
    local ok, searcher = pcall(C_HousingCatalog.CreateCatalogSearcher)
    if not ok or not searcher then return end
    if searcher.RunSearch then pcall(searcher.RunSearch, searcher) end
    if searcher.Release then pcall(searcher.Release, searcher) end
end

--- Notify every NS.UI.OnOwnershipChanged subscriber (e.g. MapVendorPins)
--- that the cache was just (re)built. A bad listener can't break the others.
local function FireOwnershipChanged()
    for _, fn in ipairs(ownershipListeners) do
        pcall(fn)
    end
end

local function BuildOwnershipCache()
    if ownershipCacheBuilt then return end
    if not C_HousingCatalog or not C_HousingCatalog.GetCatalogEntryInfoByRecordID then
        -- No housing system on this client: nothing to gate on. Mark ready so
        -- consumers (the zone-alert notifier) don't retry forever, and built
        -- so every IsCollected call doesn't re-fire the listeners (a listener
        -- that reads ownership would recurse).
        ownershipCacheBuilt = true
        ownershipReady = true
        FireOwnershipChanged()
        return
    end
    if not NS.CatalogData or not NS.CatalogData.NameIndex then return end
    PrimeHousingCatalog()
    local entryType = Enum.HousingCatalogEntryType and Enum.HousingCatalogEntryType.Decor or 1

    local missingCount = 0
    local collectedCount = 0

    for _, entry in ipairs(NS.CatalogData.NameIndex) do
        local id = entry[1]
        local ok, info = pcall(C_HousingCatalog.GetCatalogEntryInfoByRecordID, entryType, id, true)
        if ok and info then
            local stored = info.quantity or 0
            local placed = info.numPlaced or 0
            local rdm = info.remainingRedeemable or 0
            local hasItem = (stored + placed + rdm) > 0
            ownershipCache[id] = {
                collected  = hasItem,
            }
            if hasItem then collectedCount = collectedCount + 1 end
        else
            missingCount = missingCount + 1
        end
    end

    ownershipCacheBuilt = true

    -- Retry when the Housing Catalog API isn't primed yet. Two cases:
    --   (a) some lookups returned nil (API outright failed)
    --   (b) every lookup returned info but collectedCount is zero — the
    --       API stays silent with all-zero quantities until the native
    --       Housing Dashboard has been opened once this session
    -- In (b) a genuinely empty player looks the same as an un-primed one,
    -- so cap retries at OWNERSHIP_MAX_RETRIES. HOUSING_STORAGE_UPDATED
    -- (registered on refreshFrame) still rebuilds whenever the Dashboard
    -- is eventually opened.
    local notReady = missingCount > 0 or collectedCount == 0
    if notReady and ownershipRetryCount < OWNERSHIP_MAX_RETRIES then
        ownershipRetryCount = ownershipRetryCount + 1
        C_Timer.After(OWNERSHIP_RETRY_DELAY, function()
            ownershipCacheBuilt = false
            ownershipCache = {}
            BuildOwnershipCache()
            if NS.UI.CatalogGrid_ApplyFilters then
                NS.UI.CatalogGrid_ApplyFilters()
            end
            if NS.UI.RefreshDetailPanel then
                NS.UI.RefreshDetailPanel()
            end
        end)
    else
        -- Warm (real quantities) OR retries exhausted (best effort — a genuinely
        -- empty player is indistinguishable from an un-primed one). Consumers that
        -- must not read a cold all-uncollected cache (the zone-alert notifier) gate
        -- on this.
        ownershipReady = true
    end
    FireOwnershipChanged()
end

--- Try the housing catalog API for the high-quality icon (same source as
--- Housing Dashboard). Caches hits; caches misses per-frame to avoid
--- repeated API calls during smooth scrolling.
local iconMissFrame = 0   -- frame counter for miss cache invalidation
local iconMissSet = {}    -- decorIDs that missed this frame

local function GetCatalogIcon(decorID)
    if iconCache[decorID] then
        return iconCache[decorID]
    end
    -- Per-frame negative cache: don't re-query the same decorID within one frame
    local frame = GetTime()
    if frame ~= iconMissFrame then
        iconMissFrame = frame
        iconMissSet = {}
    end
    if iconMissSet[decorID] then return nil end

    if C_HousingCatalog and C_HousingCatalog.GetCatalogEntryInfoByRecordID then
        local entryType = Enum.HousingCatalogEntryType
            and Enum.HousingCatalogEntryType.Decor or 1
        local ok, info = pcall(
            C_HousingCatalog.GetCatalogEntryInfoByRecordID,
            entryType, decorID, true)
        if ok and info and info.iconTexture then
            iconCache[decorID] = info.iconTexture
            return info.iconTexture
        end
    end
    iconMissSet[decorID] = true
    return nil
end

--- Flat icon fallback: baked iconTexture or GetItemIcon.
local function GetFlatIconFallback(decorID, itemID, bakedIcon)
    if bakedIcon and bakedIcon ~= 0 then return bakedIcon end
    if itemID and GetItemIcon then
        local tex = GetItemIcon(itemID)
        if tex then return tex end
    end
    return nil
end

-------------------------------------------------------------------------------
-- 3D model icon: lazy-created ModelScene overlay for grid buttons.
-- Used when a flat icon is unavailable (nil/0 iconTexture).
-------------------------------------------------------------------------------
local function GetOrCreateModelIcon(btn)
    if btn._modelScene then return btn._modelScene end

    local inset = GetModelInset()
    local scene = CreateFrame("ModelScene", nil, btn,
        "PanningModelSceneMixinTemplate")
    scene:SetPoint("TOPLEFT", inset, -inset)
    scene:SetPoint("BOTTOMRIGHT", -inset, inset)
    scene:SetFrameLevel(btn:GetFrameLevel() + 1)
    scene:EnableMouse(false)
    scene:EnableMouseWheel(false)
    scene:Hide()
    btn._modelScene = scene
    return scene
end

local function ShowModelIcon(btn, item)
    local asset = item.asset
    if not asset or asset <= 0 then return false end

    -- Skip redundant model setup if already showing this item
    if btn._modelDecorID == item.decorID and btn._modelScene
        and btn._modelScene:IsShown() then
        return true
    end

    local scene = GetOrCreateModelIcon(btn)
    scene:ClearScene()

    local actor = NS.ModelSceneUtils and NS.ModelSceneUtils.LoadDecorScene
        and NS.ModelSceneUtils.LoadDecorScene(scene, item.uiModelSceneID)
    if not actor then
        btn._modelDecorID = nil
        return false
    end

    actor:SetPreferModelCollisionBounds(true)
    actor:SetModelByFileID(asset)

    btn._modelDecorID = item.decorID
    btn.Icon:Hide()
    if not gridModelScenesSuppressed then
        scene:Show()
    end
    return true
end

local function HideModelIcon(btn)
    if btn._modelScene then
        btn._modelScene:Hide()
    end
    btn._modelDecorID = nil
    btn.Icon:Show()
end

function NS.UI.RefreshOwnershipCache()
    ownershipCacheBuilt = false
    ownershipReady = false
    ownershipCache = {}
    iconCache = {}
    ownershipRetryCount = 0
    BuildOwnershipCache()
end

--- Whether the ownership cache reflects real collection data (not a cold,
--- all-zero read before the Housing API is primed). The zone-alert notifier
--- gates on this so it never reports an inflated "all uncollected" count.
function NS.UI.CatalogGrid_IsOwnershipReady()
    BuildOwnershipCache()
    return ownershipReady
end

--- Register a callback to be invoked whenever the ownership cache is
--- (re)built -- including once a cold-cache retry finally succeeds. The one
--- signal for "collection state may have changed" shared by every module
--- that needs to react to it (e.g. MapVendorPins' pins), so nothing else
--- has to listen for the same collection events and rebuild the cache a
--- second time.
function NS.UI.OnOwnershipChanged(fn)
    if type(fn) == "function" then
        ownershipListeners[#ownershipListeners + 1] = fn
    end
end

-------------------------------------------------------------------------------
-- Event-driven collection refresh
-- Listens for decor collection, quest completion, and achievement events
-- to keep grid checkmarks and detail panel up-to-date in real time.
-------------------------------------------------------------------------------
local refreshFrame = CreateFrame("Frame")
refreshFrame:RegisterEvent("HOUSE_DECOR_ADDED_TO_CHEST")
refreshFrame:RegisterEvent("QUEST_TURNED_IN")
refreshFrame:RegisterEvent("ACHIEVEMENT_EARNED")
refreshFrame:RegisterEvent("HOUSING_STORAGE_UPDATED")
refreshFrame:RegisterEvent("HOUSING_STORAGE_ENTRY_UPDATED")
refreshFrame:RegisterEvent("NEW_HOUSING_ITEM_ACQUIRED")

local refreshPending = false
local function ScheduleCollectionRefresh()
    if refreshPending then return end -- debounce
    refreshPending = true
    C_Timer.After(0.5, function()
        refreshPending = false
        ownershipCacheBuilt = false
        ownershipReady = false
        ownershipCache = {}
        ownershipRetryCount = 0
        BuildOwnershipCache()
        if NS.UI.CatalogGrid_ApplyFilters then
            NS.UI.CatalogGrid_ApplyFilters()
        end
        if NS.UI.RefreshDetailPanel then
            NS.UI.RefreshDetailPanel()
        end
    end)
end

refreshFrame:SetScript("OnEvent", function()
    if not ownershipCacheBuilt then return end
    ScheduleCollectionRefresh()
end)

-------------------------------------------------------------------------------
-- Resolve item hyperlink from C_HousingCatalog runtime API
-------------------------------------------------------------------------------
local function GetItemHyperlink(decorID)
    if hyperlinkCache[decorID] ~= nil then
        return hyperlinkCache[decorID]
    end
    if not C_HousingCatalog or not C_HousingCatalog.GetCatalogEntryInfoByRecordID then
        hyperlinkCache[decorID] = false
        return false
    end
    local ok, info = pcall(C_HousingCatalog.GetCatalogEntryInfoByRecordID,
        Enum.HousingCatalogEntryType and Enum.HousingCatalogEntryType.Decor or 1,
        decorID, true)
    if ok and info then
        if info.itemLink then
            hyperlinkCache[decorID] = info.itemLink
            return info.itemLink
        end
        if info.itemID and info.itemID > 0 then
            -- Try C_Item for a full hyperlink (needed for chat linking)
            local itemInfo = C_Item and C_Item.GetItemInfo and C_Item.GetItemInfo(info.itemID)
            local itemLink = itemInfo and itemInfo.itemLink
            if itemLink then
                hyperlinkCache[decorID] = itemLink
                return itemLink
            end
            -- Return bare link (works for tooltips) but don't cache —
            -- GetItemInfo may succeed once the server responds
            return "item:" .. info.itemID
        end
    end
    hyperlinkCache[decorID] = false
    return false
end
NS.UI.GetItemHyperlink = GetItemHyperlink

-- Render an item's icon onto a button, mirroring the main grid's
-- priority: housing catalog API → 3D ModelScene → flat fallback.
-- The button must use the HearthAndSeekCatalogItemTemplate (so it
-- has Icon / Collected / FavoriteStar elements). Used by the
-- Collections Manager sub-grid so painting/3D-only items render
-- the same way as in the catalog.
function NS.UI.RenderCatalogItemIcon(btn, item)
    if not btn or not item then return end
    local decorID = item.decorID
    local icon = GetCatalogIcon(decorID)
    if icon then
        HideModelIcon(btn)
        btn.Icon:SetTexture(icon)
    elseif ShowModelIcon(btn, item) then
        -- 3D model visible (Icon hidden by ShowModelIcon)
    else
        HideModelIcon(btn)
        local flat = GetFlatIconFallback(decorID, item.itemID, item.iconTexture)
        btn.Icon:SetTexture(flat or "Interface\\Icons\\INV_Misc_QuestionMark")
    end
    btn.Icon:SetDesaturated(false)
    btn.Icon:SetAlpha(1.0)

    local ownInfo = ownershipCache[decorID]
    btn.Collected:SetShown(ownInfo and ownInfo.collected or false)

    local favDB = NS.favorites or (NS.db and NS.db.favorites)
    btn.FavoriteStar:SetShown(favDB and favDB[decorID] and true or false)
end

-- Render the standard catalog-grid tooltip for `item` anchored to
-- `owner`. Used by both the main grid's OnEnter handler and the
-- Collections Manager's sub-grid (so behaviour stays in sync). The
-- caller is responsible for cursor/hover-bg side effects — this only
-- populates and shows GameTooltip.
function NS.UI.ShowGridItemTooltip(owner, item)
    if not owner or not item then return end
    GameTooltip:SetOwner(owner, "ANCHOR_RIGHT")
    local link = GetItemHyperlink(item.decorID)
    if link then
        GameTooltip:SetHyperlink(link)
    else
        local qc = NS.QualityColors[item.quality] or NS.QualityColors[1]
        GameTooltip:AddLine(item.name, qc[1], qc[2], qc[3])
        if item.sourceType then
            local srcLabel = NS.Utils.FormatSourcesText(NS.Utils.GetItemSources(item))
            local detail = item.sourceDetail or ""
            if detail ~= "" then
                GameTooltip:AddLine(srcLabel .. " |cff888888:|r " .. detail, 1, 1, 1)
            else
                GameTooltip:AddLine(srcLabel, 1, 1, 1)
            end
        end
    end
    GameTooltip:AddLine(" ")
    GameTooltip:AddDoubleLine("|cff00ff00CTRL+Left Click|r", "Preview", nil, nil, nil, 0.7, 0.7, 0.7)
    local chatOpen = ChatEdit_GetActiveWindow and ChatEdit_GetActiveWindow()
    if chatOpen then
        GameTooltip:AddDoubleLine("|cff00ff00SHIFT+Left Click|r", "Link in Chat",
            nil, nil, nil, 0.7, 0.7, 0.7)
    else
        GameTooltip:AddDoubleLine("|cff00ff00SHIFT+Left Click|r",
            NS.UI.CatalogGrid_IsFavorite(item.decorID) and "Unfavorite" or "Favorite",
            nil, nil, nil, 0.7, 0.7, 0.7)
    end
    GameTooltip:AddDoubleLine("|cff00ff00Right-Click|r", "Add to Collection",
        nil, nil, nil, 0.7, 0.7, 0.7)
    if item.sourceType == "Drop" then
        GameTooltip:AddDoubleLine("|cff00ff00CTRL+Right-Click|r", "Open Dungeon Map",
            nil, nil, nil, 0.7, 0.7, 0.7)
    end
    GameTooltip:Show()
end

-------------------------------------------------------------------------------
-- Achievement ID lookup by name (cached, built eagerly in background batches)
-------------------------------------------------------------------------------

-- Process one batch of achievement IDs into the cache.
-- Returns true when the full range has been scanned.
local function BuildAchievementCacheBatch()
    if achievementCacheReady then return true end
    if not GetAchievementInfo then
        achievementCacheReady = true
        return true
    end
    local endID = math.min(achievementCacheNextID + ACHIEVEMENT_BATCH_SIZE - 1,
                           ACHIEVEMENT_MAX_ID)
    for achID = achievementCacheNextID, endID do
        local _, achName = GetAchievementInfo(achID)
        if achName and achName ~= "" then
            achievementCache[achName:lower()] = achID
        end
    end
    achievementCacheNextID = endID + 1
    if achievementCacheNextID > ACHIEVEMENT_MAX_ID then
        achievementCacheReady = true
    end
    return achievementCacheReady
end

-- Kick off background cache build (called from InitCatalogGrid).
-- Processes ACHIEVEMENT_BATCH_SIZE IDs per frame via C_Timer.NewTicker.
local function StartAchievementCacheBuild()
    if achievementCache then return end
    achievementCache = {}
    C_Timer.NewTicker(0, function(ticker)
        if BuildAchievementCacheBatch() then
            ticker:Cancel()
        end
    end)
end

function NS.UI.FindAchievementIDByName(name)
    if not name or name == "" then return nil end
    -- If cache was never started, start and complete it now (safety fallback)
    if not achievementCache then
        achievementCache = {}
    end
    -- If cache is still building, complete it synchronously
    if not achievementCacheReady then
        repeat until BuildAchievementCacheBatch()
    end
    return achievementCache[name:lower()]
end

-------------------------------------------------------------------------------
-- Boss encounter lookup (for Drop items → correct dungeon floor)
-- Builds a name→{encounterID, instanceID} cache from Encounter Journal.
-------------------------------------------------------------------------------
local function FindBossEncounterID(bossName)
    if not bossName or bossName == "" then return nil end
    if not bossEncounterCache then
        bossEncounterCache = {}
        -- Ensure Encounter Journal addon is loaded (required for EJ_* API)
        if C_AddOns and C_AddOns.LoadAddOn then
            pcall(C_AddOns.LoadAddOn, "Blizzard_EncounterJournal")
        end
        if EJ_GetNumTiers and EJ_GetInstanceByIndex and EJ_GetEncounterInfoByIndex
            and EJ_SelectTier and EJ_SelectInstance then
            -- Save current state
            local savedTier = EJ_GetCurrentTier and EJ_GetCurrentTier()
            for tier = 1, EJ_GetNumTiers() do
                EJ_SelectTier(tier)
                for isRaid = 0, 1 do
                    local instIdx = 1
                    while true do
                        local instID = EJ_GetInstanceByIndex(instIdx, isRaid == 1)
                        if not instID or instID == 0 then break end
                        EJ_SelectInstance(instID)
                        local encIdx = 1
                        while true do
                            local eName, _, encID = EJ_GetEncounterInfoByIndex(encIdx)
                            if not eName then break end
                            bossEncounterCache[eName:lower()] = {
                                encounterID = encID,
                                instanceID  = instID,
                            }
                            encIdx = encIdx + 1
                        end
                        instIdx = instIdx + 1
                    end
                end
            end
            -- Restore tier
            if savedTier and EJ_SelectTier then
                pcall(EJ_SelectTier, savedTier)
            end
        end
    end
    return bossEncounterCache[bossName:lower()]
end

--- Find the specific dungeon floor mapID where a boss encounter lives.
--- Falls back to the root zoneMapID if not found.
local function FindBossFloorMap(zoneMapID, encounterID)
    if not zoneMapID or not encounterID then return zoneMapID end
    if not C_EncounterJournal or not C_EncounterJournal.GetEncountersOnMap then
        return zoneMapID
    end
    if not C_Map or not C_Map.GetMapChildrenInfo then return zoneMapID end

    -- Helper: check if encounterID is present on a map
    local function mapHasEncounter(mapID)
        local encs = C_EncounterJournal.GetEncountersOnMap(mapID)
        if encs then
            for _, enc in ipairs(encs) do
                if enc.encounterID == encounterID then
                    return true
                end
            end
        end
        return false
    end

    -- Check root map
    if mapHasEncounter(zoneMapID) then return zoneMapID end

    -- Check child floors
    local children = C_Map.GetMapChildrenInfo(zoneMapID)
    if children then
        for _, child in ipairs(children) do
            if mapHasEncounter(child.mapID) then
                return child.mapID
            end
            -- Check grandchildren (nested floors)
            local grandchildren = C_Map.GetMapChildrenInfo(child.mapID)
            if grandchildren then
                for _, gc in ipairs(grandchildren) do
                    if mapHasEncounter(gc.mapID) then
                        return gc.mapID
                    end
                end
            end
        end
    end

    return zoneMapID
end

-- Get the correct instance mapID for a boss encounter.
-- First checks the hardcoded BossFloorMaps table (from in-game EJ dump),
-- then falls back to Encounter Journal dynamic lookup.
-- Returns: floorMapID (number|nil), encounterID (number|nil)
local function GetBossInstanceMapID(bossName)
    if not bossName or bossName == "" then return nil, nil end

    -- 1) Check baked pipeline data first (most reliable)
    local baked = NS.CatalogData and NS.CatalogData.BossFloorMaps
        and NS.CatalogData.BossFloorMaps[bossName:lower()]
    if baked then
        return baked, nil
    end

    -- 2) Fallback: dynamic EJ lookup
    local bossInfo = FindBossEncounterID(bossName)
    if not bossInfo then return nil, nil end

    if EJ_GetInstanceInfo and EJ_SelectInstance then
        EJ_SelectInstance(bossInfo.instanceID)
        -- dungeonAreaMapID is the 7th return value (instance interior map)
        local _, _, _, _, _, _, dungeonMapID, _, _, mapID10 =
            EJ_GetInstanceInfo(bossInfo.instanceID)
        -- Try the 7th value first, then 10th as fallback
        local instMapID = (dungeonMapID and dungeonMapID > 0) and dungeonMapID
            or (mapID10 and mapID10 > 0) and mapID10 or nil
        if instMapID then
            local floorMapID = FindBossFloorMap(instMapID, bossInfo.encounterID)
            return floorMapID, bossInfo.encounterID
        end
    end

    return nil, bossInfo.encounterID
end

--- Get the dungeon/raid root instance mapID (first floor) for a boss.
--- Unlike GetBossInstanceMapID which returns the boss-specific floor,
--- this returns the instance's base map (entrance level).
local function GetDungeonBaseMapID(bossName)
    if not bossName or bossName == "" then return nil end

    -- Use EJ to find the instance, then get its root map
    local bossInfo = FindBossEncounterID(bossName)
    if not bossInfo then return nil end

    if EJ_GetInstanceInfo and EJ_SelectInstance then
        EJ_SelectInstance(bossInfo.instanceID)
        local _, _, _, _, _, _, dungeonMapID, _, _, mapID10 =
            EJ_GetInstanceInfo(bossInfo.instanceID)
        local instMapID = (dungeonMapID and dungeonMapID > 0) and dungeonMapID
            or (mapID10 and mapID10 > 0) and mapID10 or nil
        return instMapID
    end
    return nil
end

-- Expose boss encounter helpers for CatalogDetail.lua
NS.UI.FindBossEncounterID = FindBossEncounterID
NS.UI.FindBossFloorMap = FindBossFloorMap
NS.UI.GetBossInstanceMapID = GetBossInstanceMapID
NS.UI.GetDungeonBaseMapID = GetDungeonBaseMapID

-------------------------------------------------------------------------------
-- Vendor accessibility check for dual-source items.
-- Pure Vendor items are always accessible. Achievement+Vendor requires the
-- achievement to be completed. Quest+Vendor requires the quest to be done.
-------------------------------------------------------------------------------
local function IsVendorAccessible(item)
    local hasVendor = (item.vendorName and item.vendorName ~= "") or item.factionVendors
    if not hasVendor then return false end
    if item.sourceType == "Vendor" then return true end
    if item.sourceType == "Achievement" and item.achievementName
        and item.achievementName ~= "" then
        local achID = NS.UI.FindAchievementIDByName(item.achievementName)
        if achID and GetAchievementInfo then
            return select(4, GetAchievementInfo(achID)) or false
        end
        return false
    end
    if item.sourceType == "Quest" and item.questID then
        if C_QuestLog and C_QuestLog.IsQuestFlaggedCompleted then
            -- Any version of a variant quest step counts (same rule as the
            -- detail panel's chain)
            return NS.QuestChainSteps.IsStepComplete(item.questID, true)
        end
        return false
    end
    return false
end

-------------------------------------------------------------------------------
-- Standalone 3D Model Viewer (fallback when native preview unavailable)
-------------------------------------------------------------------------------
local modelViewer = nil

local function GetOrCreateModelViewer()
    if modelViewer then return modelViewer end

    local f = CreateFrame("Frame", "HearthAndSeekModelViewer", UIParent, "BackdropTemplate")
    f:SetSize(500, 580)
    f:SetPoint("CENTER", UIParent, "CENTER", 0, 50)
    f:SetBackdrop({
        bgFile   = "Interface\\Buttons\\WHITE8X8",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        edgeSize = 12,
        insets   = { left = 3, right = 3, top = 3, bottom = 3 },
    })
    f:SetBackdropColor(0.05, 0.05, 0.07, 0.97)
    f:SetBackdropBorderColor(0.30, 0.30, 0.35, 1)
    f:SetFrameStrata("DIALOG")
    f:SetToplevel(true)
    f:SetClampedToScreen(true)
    f:SetMovable(true)
    f:SetResizable(true)
    if f.SetResizeBounds then
        f:SetResizeBounds(350, 400, 1000, 1000)
    end
    f:EnableMouse(true)

    tinsert(UISpecialFrames, "HearthAndSeekModelViewer")

    -- Title bar
    local titleBar = CreateFrame("Frame", nil, f)
    titleBar:SetHeight(28)
    titleBar:SetPoint("TOPLEFT", 3, -3)
    titleBar:SetPoint("TOPRIGHT", -3, -3)
    titleBar:EnableMouse(true)
    titleBar:RegisterForDrag("LeftButton")
    titleBar:SetScript("OnDragStart", function() f:StartMoving() end)
    titleBar:SetScript("OnDragStop", function() f:StopMovingOrSizing() end)

    local titleBg = titleBar:CreateTexture(nil, "BACKGROUND")
    titleBg:SetAllPoints()
    titleBg:SetColorTexture(0.10, 0.10, 0.12, 1)

    local titleSep = titleBar:CreateTexture(nil, "ARTWORK")
    titleSep:SetHeight(1)
    titleSep:SetPoint("BOTTOMLEFT", titleBar, "BOTTOMLEFT")
    titleSep:SetPoint("BOTTOMRIGHT", titleBar, "BOTTOMRIGHT")
    titleSep:SetColorTexture(0.25, 0.25, 0.28, 1)

    f._titleText = titleBar:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalLarge")
    f._titleText:SetPoint("LEFT", titleBar, "LEFT", 8, 0)
    f._titleText:SetTextColor(1, 0.82, 0, 1)
    f._titleText:SetText("3D Preview")

    local closeBtn = CreateFrame("Button", nil, titleBar, "UIPanelCloseButton")
    closeBtn:SetPoint("TOPRIGHT", f, "TOPRIGHT", -1, -1)
    closeBtn:SetScript("OnClick", function() f:Hide() end)

    -- Info panel at bottom
    local infoPanel = CreateFrame("Frame", nil, f, "BackdropTemplate")
    infoPanel:SetHeight(80)
    infoPanel:SetPoint("BOTTOMLEFT", 3, 3)
    infoPanel:SetPoint("BOTTOMRIGHT", -3, 3)
    infoPanel:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8" })
    infoPanel:SetBackdropColor(0.04, 0.04, 0.06, 1)

    local infoSep = infoPanel:CreateTexture(nil, "ARTWORK")
    infoSep:SetHeight(1)
    infoSep:SetPoint("TOPLEFT", infoPanel, "TOPLEFT")
    infoSep:SetPoint("TOPRIGHT", infoPanel, "TOPRIGHT")
    infoSep:SetColorTexture(0.25, 0.25, 0.28, 1)

    f._infoSource = infoPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_Normal")
    f._infoSource:SetPoint("TOPLEFT", infoPanel, "TOPLEFT", 8, -8)
    f._infoSource:SetPoint("RIGHT", infoPanel, "RIGHT", -8, 0)
    f._infoSource:SetJustifyH("LEFT")

    f._infoZone = infoPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_Normal")
    f._infoZone:SetPoint("TOPLEFT", f._infoSource, "BOTTOMLEFT", 0, -2)
    f._infoZone:SetJustifyH("LEFT")

    f._infoStorage = infoPanel:CreateFontString(nil, "OVERLAY", "HearthAndSeek_Normal")
    f._infoStorage:SetPoint("TOPLEFT", f._infoZone, "BOTTOMLEFT", 0, -2)
    f._infoStorage:SetJustifyH("LEFT")

    f._infoPanel = infoPanel

    -- ModelScene frame (above info panel) with built-in drag/zoom/pan
    local modelScene = CreateFrame("ModelScene", nil, f,
        "PanningModelSceneMixinTemplate")
    modelScene:SetPoint("TOPLEFT", 6, -31)
    modelScene:SetPoint("BOTTOMRIGHT", infoPanel, "TOPRIGHT", -6, 4)

    -- ModelScene control buttons (zoom, rotate, reset)
    local ctrl = CreateFrame("Frame", nil, f, "ModelSceneControlFrameTemplate")
    ctrl:SetPoint("BOTTOM", modelScene, "BOTTOM", 0, 8)
    ctrl:SetModelScene(modelScene)

    -- Drag-to-rotate: left-drag horizontal = yaw, vertical = pitch (full 360°)
    local dragLastX, dragLastY = nil, nil
    modelScene:HookScript("OnMouseDown", function(self, button)
        if button == "LeftButton" then
            local x, y = GetCursorPosition()
            dragLastX, dragLastY = x, y
        end
    end)
    modelScene:HookScript("OnMouseUp", function(self, button)
        if button == "LeftButton" then dragLastX, dragLastY = nil, nil end
    end)
    modelScene:HookScript("OnUpdate", function(self)
        if dragLastX and dragLastY then
            local x, y = GetCursorPosition()
            local dx = (x - dragLastX) * 0.02
            local dy = (y - dragLastY) * 0.02
            dragLastX, dragLastY = x, y
            local actor = self:GetActorByTag("decor")
            if actor then
                actor:SetYaw((actor:GetYaw() or 0) + dx)
                actor:SetPitch((actor:GetPitch() or 0) - dy)
            end
        end
    end)

    -- Resize grip
    local resizeGrip = CreateFrame("Button", nil, f)
    resizeGrip:SetSize(16, 16)
    resizeGrip:SetPoint("BOTTOMRIGHT", -4, 4)
    resizeGrip:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
    resizeGrip:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight")
    resizeGrip:SetPushedTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Down")
    resizeGrip:SetScript("OnMouseDown", function()
        f:StartSizing("BOTTOMRIGHT")
    end)
    resizeGrip:SetScript("OnMouseUp", function()
        f:StopMovingOrSizing()
    end)

    f._modelScene = modelScene
    f:Hide()
    modelViewer = f
    return f
end

local function OpenModelViewer(item)
    if not item or not item.asset or item.asset <= 0 then
        if NS.Utils and NS.Utils.PrintMessage then
            NS.Utils.PrintMessage("No 3D model available for this decoration.")
        end
        return
    end

    local viewer = GetOrCreateModelViewer()

    -- Title: quality-colored item name
    local qc = NS.QualityColors[item.quality] or NS.QualityColors[1]
    local colorHex = string.format("%02x%02x%02x",
        math.floor(qc[1] * 255), math.floor(qc[2] * 255), math.floor(qc[3] * 255))
    viewer._titleText:SetText("|cff" .. colorHex .. (item.name or "3D Preview") .. "|r")

    -- Source info — deterministic multi-source rendering via
    -- NS.Utils.GetItemSources / FormatSourcesText so the big 3D viewer
    -- matches the detail panel exactly (e.g. "Achievement + Vendor"
    -- ordering + per-label palette colors). sourceDetail is appended
    -- in muted gray to keep the primary call-out readable.
    local srcLabel = NS.Utils.FormatSourcesText(NS.Utils.GetItemSources(item))
    local srcText = srcLabel
    if item.sourceDetail and item.sourceDetail ~= "" then
        srcText = srcText .. " |cff888888:|r " .. item.sourceDetail
    end
    viewer._infoSource:SetText(srcText)
    -- Inline |cff...|r escapes carry per-label color; reset the
    -- fontstring baseline to white so nothing tints them.
    viewer._infoSource:SetTextColor(1, 1, 1, 1)

    -- Zone
    if item.zone and item.zone ~= "" then
        viewer._infoZone:SetText("|cff888888Zone:|r " .. item.zone)
        viewer._infoZone:Show()
    else
        viewer._infoZone:SetText("")
        viewer._infoZone:Hide()
    end

    -- Runtime housing data
    local storageText = ""
    local ownInfo = ownershipCache[item.decorID]
    if ownInfo then
        if ownInfo.collected then
            storageText = "|cff1eff00Owned|r"
        else
            storageText = "|cffff4444Not Collected|r"
        end
    end
    viewer._infoStorage:SetText(storageText)

    -- Load model via ModelScene
    local sceneID = item.uiModelSceneID or 859
    pcall(function()
        viewer._modelScene:TransitionToModelSceneID(
            sceneID,
            CAMERA_TRANSITION_TYPE_IMMEDIATE,
            CAMERA_MODIFICATION_TYPE_DISCARD,
            true)
    end)
    local actor = viewer._modelScene:GetActorByTag("decor")
    if actor then
        actor:SetPreferModelCollisionBounds(true)
        actor:SetModelByFileID(item.asset)
    end
    viewer:Show()
end

local RefreshGridButtons  -- forward declaration (defined below OnLoad)

-------------------------------------------------------------------------------
-- Grid button OnLoad (called from XML template)
-- Atlas bg, TexCoord crop, hover overlay
-------------------------------------------------------------------------------
function HearthAndSeek_CatalogItem_OnLoad(self)
    -- Atlas background (Blizzard housing catalog card)
    local slotBg = self:CreateTexture(nil, "BACKGROUND")
    slotBg:SetAllPoints()
    slotBg:SetAtlas("house-chest-list-Item-default")
    self.SlotBg = slotBg

    -- Hover overlay (atlas with additive blend)
    local hoverBg = self:CreateTexture(nil, "BACKGROUND", nil, 1)
    hoverBg:SetAllPoints()
    hoverBg:SetAtlas("house-chest-list-Item-default")
    hoverBg:SetAlpha(0.75)
    hoverBg:SetBlendMode("ADD")
    hoverBg:Hide()
    self.HoverBg = hoverBg

    -- Icon texture with TexCoord crop (10px inset + tighter crop for clean edges)
    local icon = self:CreateTexture(nil, "ARTWORK")
    icon:SetPoint("TOPLEFT", 10, -10)
    icon:SetPoint("BOTTOMRIGHT", -10, 10)
    icon:SetTexCoord(0.10, 0.90, 0.10, 0.90)
    self.Icon = icon

    -- Collected checkmark (scaled to icon size)
    local m = GetOverlayMetrics()
    local coll = self:CreateTexture(nil, "OVERLAY")
    coll:SetSize(m.checkSize, m.checkSize)
    coll:SetPoint("BOTTOMRIGHT", -m.checkOffset, m.checkOffset)
    coll:SetTexture("Interface\\RaidFrame\\ReadyCheck-Ready")
    coll:Hide()
    self.Collected = coll

    -- Favorite star (display-only, not clickable from grid)
    local favStar = self:CreateTexture(nil, "OVERLAY")
    favStar:SetSize(m.starSize, m.starSize)
    favStar:SetPoint("TOPLEFT", m.starOffset, -m.starOffset)
    favStar:SetAtlas("PetJournal-FavoritesIcon")
    favStar:SetVertexColor(1, 0.82, 0, 1)
    favStar:Hide()
    self.FavoriteStar = favStar

    -- Click handlers
    self:RegisterForClicks("LeftButtonUp", "RightButtonUp")

    self:SetScript("OnClick", function(btn, button)
        if not btn.itemData then return end
        local item = btn.itemData

        if button == "RightButton" then
            if IsControlKeyDown() then
                -- CTRL+Right Click: open the dungeon map (correct floor)
                -- for Drop items. No-op for any other source.
                if item.sourceType == "Drop" and item.sourceDetail
                    and item.sourceDetail ~= "" then
                    local targetMapID = GetBossInstanceMapID(item.sourceDetail)
                    if not targetMapID and item.zone and item.zone ~= ""
                        and NS.UI.GetZoneMapID then
                        targetMapID = NS.UI.GetZoneMapID(item.zone)
                    end
                    if targetMapID and NS.UI.ForceOpenWorldMap then
                        NS.UI.ForceOpenWorldMap(targetMapID)
                    end
                end
            else
                -- Plain right-click: Collections submenu (add/remove this
                -- item to/from user-defined collections).
                if NS.UI.OpenCollectionsSubmenu then
                    NS.UI.OpenCollectionsSubmenu(item.decorID, btn)
                end
            end
            return
        end

        -- Left click
        if IsControlKeyDown() then
            local link = GetItemHyperlink(item.decorID)
            if link then
                DressUpItemLink(link)
            else
                OpenModelViewer(item)
            end
            return
        end
        if IsShiftKeyDown() then
            -- Shift+Click: if chatbox is open, link item in chat; else toggle favorite
            local editBox = ChatEdit_GetActiveWindow and ChatEdit_GetActiveWindow()
            if editBox and item.itemID then
                -- Get a proper hyperlink for chat (bare "item:123" won't render)
                local _, chatLink = GetItemInfo(item.itemID)
                if chatLink then
                    ChatEdit_InsertLink(chatLink)
                end
            else
                NS.UI.CatalogGrid_ToggleFavorite(item.decorID)
                -- Refresh detail panel star if this item is currently shown
                if NS.UI._currentDetailItem
                        and NS.UI._currentDetailItem.decorID == item.decorID
                        and NS.UI.CatalogDetail_ShowItem then
                    NS.UI.CatalogDetail_ShowItem(NS.UI._currentDetailItem)
                end
            end
            return
        end
        if NS.UI.CatalogDetail_ShowItem then
            NS.UI.CatalogDetail_ShowItem(item)
            RefreshGridButtons()
        end
    end)

    -- Hover: native WoW tooltip + interaction hints + magnifying glass cursor
    self:SetScript("OnEnter", function(btn)
        if not btn.itemData then return end
        btn.HoverBg:Show()
        SetCursor("INSPECT_CURSOR")
        if NS.UI.ShowGridItemTooltip then
            NS.UI.ShowGridItemTooltip(btn, btn.itemData)
        end
    end)

    self:SetScript("OnLeave", function(btn)
        btn.HoverBg:Hide()
        ResetCursor()
        GameTooltip:Hide()
    end)
end

-------------------------------------------------------------------------------
-- Refresh grid buttons for current page
-------------------------------------------------------------------------------
RefreshGridButtons = function()
    if not CatSizing then return end
    local cols = CatSizing.GridColumns
    local size = CatSizing.GridItemSize
    local gap  = CatSizing.GridItemSpacing
    local rowInt = math.floor(scrollOffset)
    local frac = scrollOffset - rowInt
    local pixelShift = frac * (size + gap)  -- how far to shift buttons up
    -- Start data one row earlier when scrolled, so the partial top row persists
    local dataRowStart = math.max(0, rowInt - 1)
    local startIdx = dataRowStart * cols + 1
    local topRowOffset = rowInt - dataRowStart  -- 1 when scrolled past row 0, else 0
    local gridWidth = cols * size + (cols - 1) * gap

    for i = 1, (visibleRows + 3) * cols do  -- +3 rows: peek row above + clipped hint + buffer
        local btn = gridButtons[i]
        if not btn then break end

        -- Reposition button with pixel offset for smooth scrolling
        local col = (i - 1) % cols
        local row = math.floor((i - 1) / cols)
        btn:ClearAllPoints()
        btn:SetPoint("CENTER", gridParent, "TOP",
            -gridWidth / 2 + col * (size + gap) + size / 2,
            -(25 + (row - topRowOffset) * (size + gap) + size / 2) + pixelShift)

        local decorID = filteredItems[startIdx + i - 1]

        if decorID then
            local item = NS.CatalogData and NS.CatalogData.Items
                and NS.CatalogData.Items[decorID]
            btn.decorID = decorID
            btn.itemData = item

            if item then
                -- Selected state: active atlas tinted golden for currently shown item
                local selItem = NS.UI._currentDetailItem
                if selItem and selItem.decorID == decorID then
                    btn.SlotBg:SetAtlas("house-chest-list-Item-active")
                    btn.SlotBg:SetDesaturated(true)
                    btn.SlotBg:SetVertexColor(1.0, 0.82, 0.2, 1)
                else
                    btn.SlotBg:SetAtlas("house-chest-list-Item-default")
                    btn.SlotBg:SetDesaturated(false)
                    btn.SlotBg:SetVertexColor(1, 1, 1, 1)
                end

                -- Icon: housing catalog API → 3D model → flat fallback
                local icon = GetCatalogIcon(decorID)
                if icon then
                    HideModelIcon(btn)
                    btn.Icon:SetTexture(icon)
                elseif ShowModelIcon(btn, item) then
                    -- 3D model is now visible, Icon hidden by ShowModelIcon
                else
                    HideModelIcon(btn)
                    local flat = GetFlatIconFallback(decorID, item.itemID,
                        item.iconTexture)
                    btn.Icon:SetTexture(flat
                        or "Interface\\Icons\\INV_Misc_QuestionMark")
                end

                -- Owned checkmark (from ownership cache)
                local ownInfo = ownershipCache[decorID]
                local owned = ownInfo and ownInfo.collected or false
                btn.Collected:SetShown(owned)

                -- Favorite star
                local favDB = NS.favorites or (NS.db and NS.db.favorites)
                btn.FavoriteStar:SetShown(favDB and favDB[decorID] and true or false)

                btn.Icon:SetDesaturated(false)
                btn.Icon:SetAlpha(1.0)
            else
                HideModelIcon(btn)
                btn.Icon:SetTexture("Interface\\Icons\\INV_Misc_QuestionMark")
                btn.Collected:Hide()
                btn.FavoriteStar:Hide()
            end

            btn:Show()
        else
            btn.decorID = nil
            btn.itemData = nil
            btn:Hide()
        end
    end
end

-------------------------------------------------------------------------------
-- Update scroll indicator
-------------------------------------------------------------------------------
local function UpdateScrollIndicator()
    if not gridParent or not gridParent._scrollBar then return end
    local maxScroll = math.max(0, totalRows - visibleRows)
    if maxScroll > 0 then
        scrollBarUpdating = true
        gridParent._scrollBar:SetMinMaxValues(0, maxScroll)
        gridParent._scrollBar:SetValueStep(0.001)  -- fractional for smooth scroll
        gridParent._scrollBar:SetObeyStepOnDrag(false)
        gridParent._scrollBar:SetValue(scrollOffset)
        scrollBarUpdating = false
        gridParent._scrollBar:Show()
    else
        gridParent._scrollBar:Hide()
    end
end

-- Stop any running smooth scroll animation
local function StopSmoothScroll()
    if scrollAnimFrame then
        scrollAnimFrame:SetScript("OnUpdate", nil)
    end
end

-- Smoothly animate scrollOffset toward scrollTarget
local function StartSmoothScroll()
    if not scrollAnimFrame then
        scrollAnimFrame = CreateFrame("Frame")
    end
    scrollAnimFrame:SetScript("OnUpdate", function(_, elapsed)
        local diff = scrollTarget - scrollOffset
        if math.abs(diff) < 0.01 then
            scrollOffset = scrollTarget
            scrollAnimFrame:SetScript("OnUpdate", nil)
        else
            local gap = CatSizing and CatSizing.GridItemSpacing or 10
            local rowH = (CatSizing and CatSizing.GridItemSize or BASE_ICON_SIZE) + gap
            local speed = BASE_SCROLL_SPEED * (BASE_ICON_SIZE + gap) / rowH
            scrollOffset = scrollOffset + diff * math.min(1, elapsed * speed)
        end
        RefreshGridButtons()
        UpdateScrollIndicator()
    end)
end

local function SetScrollTarget(target)
    local maxScroll = math.max(0, totalRows - visibleRows)
    scrollTarget = math.max(0, math.min(target, maxScroll))
    StartSmoothScroll()
end

-------------------------------------------------------------------------------
-- Update count text
-------------------------------------------------------------------------------
local function UpdateCountText()
    if not gridParent or not gridParent._countText then return end

    local totalCount = #filteredItems
    local ownedCount = 0
    for _, decorID in ipairs(filteredItems) do
        local ownInfo = ownershipCache[decorID]
        if ownInfo and ownInfo.collected then
            ownedCount = ownedCount + 1
        end
    end

    gridParent._countText:SetText(string.format("Showing %d items", totalCount))
end

-------------------------------------------------------------------------------
-- Apply filters (main filtering function — single pass with dynamic counts)
--
-- Computes filteredItems AND dynamic counts for all sidebar dimensions.
-- For each dimension, the count reflects "items passing all OTHER filters".
-- This lets the sidebar show how many items would show for each option.
-------------------------------------------------------------------------------
-------------------------------------------------------------------------------
-- Shared filter-evaluation deps. The pure predicate in Core/ItemFilter.lua is
-- dependency-injected; this wires it to the grid's WoW-backed helpers (vendor
-- accessibility + the ownership cache) and the live Collections registry. The
-- Alerts feature reuses this so a saved filter combo evaluates exactly like the
-- sidebar. factionBucket / themeGroupSet / categorySubcats fall back to the
-- module defaults (NS.GetFactionBucket / NS.GetThemeGroupSet / CategorySubcategories).
-------------------------------------------------------------------------------
local function BuildFilterDeps()
    return {
        isVendorAccessible = IsVendorAccessible,
        isCollected = function(id)
            local o = ownershipCache[id]
            return o and o.collected or false
        end,
        collectionFilters = COLLECTION_FILTERS(),
        collectionCtx = {
            favoritesDB      = NS.favorites or (NS.db and NS.db.favorites) or {},
            recentlyAddedSet = NS.CatalogData and NS.CatalogData.RecentlyAdded or {},
        },
    }
end

-- Alerts reuse these: the deps builder + an ownership primer/accessor so a saved
-- filter combo can be evaluated (and "uncollected" resolved) outside the grid
-- without touching the live filter view.
NS.UI.CatalogGrid_BuildFilterDeps = BuildFilterDeps
function NS.UI.CatalogGrid_EnsureOwnership()
    BuildOwnershipCache()
end
function NS.UI.CatalogGrid_IsCollected(id)
    BuildOwnershipCache()
    local o = ownershipCache[id]
    return o and o.collected or false
end

--- Copy a saved filter-set (e.g. an alert's) into the live filter state so it
--- becomes the active filters (shown as footer pills, cleared via Reset). Only
--- the dimensions present are copied; the caller resets first for a clean slate,
--- syncs the sidebar widgets, then applies.
-- Load a saved filter-set into the live filter state (no apply). `opts`:
--   hideCollected -> force the collection filter to "uncollected only"
--   zoneItemSet   -> restrict to this explicit set of decorIDs (or nil = all)
--   zoneItemLabel -> display name for the zone-restriction footer pill
function NS.UI.CatalogGrid_ApplyFilterSet(fs, opts)
    if type(fs) ~= "table" then return end
    opts = opts or {}
    local function copySet(src)
        local out = {}
        if type(src) == "table" then
            for k, v in pairs(src) do out[k] = v end
        end
        return out
    end
    filterState.sources       = copySet(fs.sources)
    filterState.qualities     = copySet(fs.qualities)
    filterState.professions   = copySet(fs.professions)
    filterState.factions      = copySet(fs.factions)
    filterState.subcategories = copySet(fs.subcategories)
    filterState.categories    = copySet(fs.categories)
    filterState.themes        = copySet(fs.themes)
    if fs.collected ~= nil then filterState.collected = fs.collected end
    if fs.notCollected ~= nil then filterState.notCollected = fs.notCollected end
    -- Collections-section toggles (favorites / recently-added / userCol_*).
    for _, cf in ipairs(COLLECTION_FILTERS()) do
        if fs[cf.key] ~= nil then filterState[cf.key] = fs[cf.key] end
    end
    -- Alert filters always show uncollected only (matches the notification).
    if opts.hideCollected then
        filterState.collected    = false
        filterState.notCollected = true
    end
    -- Optional zone allowlist + its display label (transient; never persisted).
    filterState._zoneItemSet = opts.zoneItemSet
    filterState._zoneItemLabel = opts.zoneItemLabel
end

-- Toggle the "current zone only" restriction on the live view, independent of
-- the rest of the active filters. Pass (set, label) to add/replace it, or nil to
-- clear it; re-applies immediately so the footer pill + counts update.
function NS.UI.CatalogGrid_SetZoneRestriction(set, label)
    filterState._zoneItemSet = set
    filterState._zoneItemLabel = label
    NS.UI.CatalogGrid_ApplyFilters()
end

function NS.UI.CatalogGrid_ApplyFilters()
    CatSizing = CatSizing or NS.CatalogSizing
    if not NS.CatalogData or not NS.CatalogData.Items then return end

    -- Ensure ownership cache is built
    BuildOwnershipCache()

    -- Read search text
    if NS.UI._catalogSearchBox then
        filterState.searchText = NS.UI._catalogSearchBox:GetText() or ""
    end

    local allItems = NS.CatalogData.NameIndex or {}

    -- Build the shared filter-evaluation context (Core/ItemFilter.lua) from the
    -- live filter state + the grid's WoW-backed deps. The per-item predicate and
    -- all the derived filter data now live in that module; pull back the handful
    -- of derived tables the dynamic-count block below still reads directly.
    local ctx = NS.ItemFilter.BuildContext(filterState, BuildFilterDeps())
    local activeSubcatsByCategory = ctx.activeSubcatsByCategory
    local totalActiveSubcats      = ctx.totalActiveSubcats
    local aesThemeSet             = ctx.aesThemeSet
    local culThemeSet             = ctx.culThemeSet
    local collectionFilters       = ctx.collectionFilters
    local activeCollectionFilters = ctx.activeCollectionFilters
    local hasThemeFilter          = ctx.hasThemeFilter

    -- Text search stays grid-side: it reads the live search box and the catalog
    -- name tables, and alerts don't use it. Gate on it before the dimension
    -- predicate below.
    local query = strtrim(filterState.searchText):lower()
    local hasQuery = query ~= ""
    local searchTerms = hasQuery and ExpandSynonyms(query) or nil

    -- Dynamic count accumulators
    local dynCounts = {
        sources     = {},
        zones       = {},
        qualities   = {},
        professions = {},
        factions    = {},
        subcategories = {},
        themes      = {},
        collection  = { collected = 0, notCollected = 0 },
        progressCollected = 0,
        progressTotal     = 0,
    }
    -- Registry-driven: initialise an accumulator for each collection toggle.
    for _, cf in ipairs(collectionFilters) do
        dynCounts[cf.countKey] = 0
    end

    -- Single-pass: filter items and compute dynamic counts simultaneously
    filteredItems = {}

    for _, entry in ipairs(allItems) do repeat -- repeat/break/until true = continue
        local id   = entry[1]
        local name = entry[2]   -- lowercase
        local item = NS.CatalogData.Items[id]
        if not item then break end

        -- Text search applies to all dimensions (multi-field, synonym-aware)
        if hasQuery then
            local found = false
            local vendorLower = item.vendorName and item.vendorName:lower()
            local kwLower = item.keywords and item.keywords:lower()
            local zoneLower = item.zone and item.zone:lower()
            local profLower = item.professionName and item.professionName:lower()
            local srcTypeLower = item.sourceType and item.sourceType:lower()
            -- Skip sourceDetail for Quest/Treasure — prevents quest names like
            -- "Spare A Chair" from polluting furniture searches
            local srcType = item.sourceType
            local srcDetailLower = nil
            if srcType ~= "Quest" and srcType ~= "Treasure" then
                srcDetailLower = item.sourceDetail and item.sourceDetail:lower()
            end
            for ti, term in ipairs(searchTerms) do
                local isOriginal = (ti == 1) -- only the user's query searches all fields
                if FieldContains(name, term)
                    or FieldContains(vendorLower, term)
                    or FieldContains(kwLower, term)
                    or (isOriginal and FieldContains(zoneLower, term))
                    or (isOriginal and FieldContains(srcDetailLower, term))
                    or (isOriginal and FieldContains(profLower, term))
                    or (isOriginal and FieldContains(srcTypeLower, term))
                then
                    found = true
                    break
                end
                -- Category/subcategory name matching
                if item.subcategoryIDs then
                    local subcatNames = NS.CatalogData and NS.CatalogData.SubcategoryNames
                    if subcatNames then
                        for _, sid in ipairs(item.subcategoryIDs) do
                            local sname = subcatNames[sid]
                            if sname and FieldContains(sname:lower(), term) then
                                found = true
                                break
                            end
                        end
                    end
                end
                if not found and item.categoryIDs then
                    local catNames = NS.CatalogData and NS.CatalogData.CategoryNames
                    if catNames then
                        for _, cid in ipairs(item.categoryIDs) do
                            local cname = catNames[cid]
                            if cname and FieldContains(cname:lower(), term) then
                                found = true
                                break
                            end
                        end
                    end
                end
                -- Theme name matching (e.g. "sacred", "arcane", "elven")
                if not found and item.themeIDs then
                    local tNames = NS.CatalogData and NS.CatalogData.ThemeNames
                    if tNames then
                        for _, tid in ipairs(item.themeIDs) do
                            local tname = tNames[tid]
                            if tname and FieldContains(tname:lower(), term) then
                                found = true
                                break
                            end
                        end
                    end
                end
                if found then break end
            end
            if not found then break end
        end

        -- Per-item pass/fail via the shared predicate (Core/ItemFilter.lua).
        -- Unpack the full breakdown into the locals the dynamic-count block
        -- below still reads (behaviour is identical to the old inline logic).
        local r = NS.ItemFilter.Evaluate(item, id, ctx)
        local pSrc, pZone, pQual, pProf, pFaction =
            r.pSrc, r.pZone, r.pQual, r.pProf, r.pFaction
        local pCat, pColl, pCollection, pTheme =
            r.pCat, r.pColl, r.pCollection, r.pTheme
        local pCategory = r.pCategory
        local pZoneItem = r.pZoneItem
        local pAes, pCul = r.pAes, r.pCul
        local vendorReady, factionBucket = r.vendorReady, r.factionBucket
        local isCollected, isNotColl, collMatch = r.isCollected, r.isNotColl, r.collMatch

        -- Item passes ALL filters -> add to filtered list
        if r.pass then
            filteredItems[#filteredItems + 1] = id
            dynCounts.progressTotal = dynCounts.progressTotal + 1
            if isCollected then
                dynCounts.progressCollected = dynCounts.progressCollected + 1
            end
        end

        -- The top-level category filter and the zone-item allowlist have no
        -- sidebar dropdown of their own, so each is an "other" filter for every
        -- dynamic count below. Items failing either must not contribute to any
        -- count — skip the whole block for them (they're already excluded from
        -- the grid via r.pass).
        if not pCategory or not pZoneItem then break end

        -----------------------------------------------------------------------
        -- Dynamic counts: for each dimension, count items passing all OTHER
        -----------------------------------------------------------------------

        -- Source counts (exclude source filter, include secondary sources).
        -- Items count in all applicable source buckets simultaneously.
        if pZone and pQual and pProf and pFaction and pColl and pCollection and pCat and pTheme then
            local st = item.sourceType or "Other"
            dynCounts.sources[st] = (dynCounts.sources[st] or 0) + 1
            -- Secondary sources
            if st ~= "Vendor" and vendorReady then
                dynCounts.sources["Vendor"] = (dynCounts.sources["Vendor"] or 0) + 1
            end
            if st ~= "Achievement" and item.achievementName and item.achievementName ~= "" then
                dynCounts.sources["Achievement"] = (dynCounts.sources["Achievement"] or 0) + 1
            elseif st ~= "Achievement" and item.vendorUnlockAchievement and item.vendorUnlockAchievement ~= "" then
                dynCounts.sources["Achievement"] = (dynCounts.sources["Achievement"] or 0) + 1
            end
            if st ~= "Quest" and item.questID and item.questID > 0 and not item.skipQuestChain then
                dynCounts.sources["Quest"] = (dynCounts.sources["Quest"] or 0) + 1
            end
        end

        -- Zone counts (exclude zone filter)
        if pSrc and pQual and pProf and pFaction and pColl and pCollection and pCat and pTheme then
            local z = item.zone or ""
            if z ~= "" then
                dynCounts.zones[z] = (dynCounts.zones[z] or 0) + 1
            end
        end

        -- Quality counts (exclude quality filter)
        if pSrc and pZone and pProf and pFaction and pColl and pCollection and pCat and pTheme then
            local q = item.quality
            if q then
                dynCounts.qualities[q] = (dynCounts.qualities[q] or 0) + 1
            end
        end

        -- Profession counts (exclude profession filter)
        if pSrc and pZone and pQual and pFaction and pColl and pCollection and pCat and pTheme then
            if item.professionName and item.professionName ~= "" then
                local pn = item.professionName
                dynCounts.professions[pn] = (dynCounts.professions[pn] or 0) + 1
            end
        end

        -- Faction counts (exclude faction filter)
        if pSrc and pZone and pQual and pProf and pColl and pCollection and pCat and pTheme then
            dynCounts.factions[factionBucket] = (dynCounts.factions[factionBucket] or 0) + 1
        end

        -- Collection counts (exclude collection filter)
        if pSrc and pZone and pQual and pProf and pFaction and pCollection and pCat and pTheme then
            if isCollected then
                dynCounts.collection.collected = dynCounts.collection.collected + 1
            end
            if isNotColl then
                dynCounts.collection.notCollected = dynCounts.collection.notCollected + 1
            end
        end

        -- Per-toggle counts for each Collections-section filter (registry-
        -- driven). For a given toggle, count items that (a) match that
        -- toggle's predicate unconditionally, and (b) pass every OTHER
        -- active collection filter. This is what lets the sidebar show
        -- "favorites count" that respects an active "Recently Added"
        -- without double-counting itself.
        if pSrc and pZone and pQual and pProf and pFaction and pColl and pCat and pTheme then
            for _, cf in ipairs(collectionFilters) do
                if collMatch[cf.key] then
                    local pOtherColl = true
                    for _, other in ipairs(collectionFilters) do
                        if other.key ~= cf.key
                                and activeCollectionFilters[other.key]
                                and not collMatch[other.key] then
                            pOtherColl = false
                            break
                        end
                    end
                    if pOtherColl then
                        dynCounts[cf.countKey] = (dynCounts[cf.countKey] or 0) + 1
                    end
                end
            end
        end

        -- Category + subcategory counts (group-level self-exclusion).
        --
        -- Each row's count answers: "if I were to enable this option, how
        -- many items would survive the rest of my filters?" — but we
        -- self-exclude at the GROUP level, not the individual subcat. So
        -- when Structural is fully selected, the count next to "Walls" is
        -- the full Walls catalog count (because removing the whole
        -- Structural group leaves no category constraint), while "Beds"
        -- (Furnishings) intersects with Structural → ~0. This keeps
        -- siblings discoverable inside the active group while making
        -- mutually-exclusive groups visibly drop out.
        if pSrc and pZone and pQual and pProf and pFaction and pColl and pCollection and pTheme then
            local subcats = item.subcategoryIDs
            if subcats then
                -- Pass 1: tally item's active subcats per group.
                local groupActive = {}    -- catID → count of item's active subcats in this group
                local itemActiveTotal = 0
                for _, sid in ipairs(subcats) do
                    if filterState.subcategories[sid] then
                        local catID = ctx.catOfSubcat(sid)
                        groupActive[catID] = (groupActive[catID] or 0) + 1
                        itemActiveTotal = itemActiveTotal + 1
                    end
                end

                -- Pass 2: per-subcat counts. Self-exclude THIS group (i.e.
                -- count this item toward sid's bucket iff the item would
                -- still pass pCat with the entire group's filter peeled
                -- away). Group totals are computed at display time as the
                -- sum of these children, so the two always agree visually.
                for _, sid in ipairs(subcats) do
                    local catID = ctx.catOfSubcat(sid)
                    local activeOutside = itemActiveTotal - (groupActive[catID] or 0)
                    local filterOutside = totalActiveSubcats - (activeSubcatsByCategory[catID] or 0)
                    if activeOutside > 0 or filterOutside == 0 then
                        dynCounts.subcategories[sid] = (dynCounts.subcategories[sid] or 0) + 1
                    end
                end
            end
        end

        -- Theme counts: group-aware self-exclusion. An Aesthetic theme's count
        -- ignores the Aesthetic filter but STILL respects the Culture filter
        -- (and vice-versa), so the number next to each option reflects what you
        -- would get if you toggled it given the OTHER group + other facets.
        -- When no theme filter is active, pAes==pCul==true, so this reduces to
        -- "passes all other dimensions" — identical to the other facets.
        if pSrc and pZone and pQual and pProf and pFaction and pColl and pCollection and pCat then
            local tids = item.themeIDs
            if tids then
                for _, tid in ipairs(tids) do
                    if aesThemeSet[tid] then
                        if pCul then dynCounts.themes[tid] = (dynCounts.themes[tid] or 0) + 1 end
                    elseif culThemeSet[tid] then
                        if pAes then dynCounts.themes[tid] = (dynCounts.themes[tid] or 0) + 1 end
                    end
                end
            end
        end

    until true end

    -- Confidence sorting: when theme filter is active, sort by max theme score
    if hasThemeFilter then
        local itemsDB = NS.CatalogData and NS.CatalogData.Items or {}
        table.sort(filteredItems, function(idA, idB)
            local itemA = itemsDB[idA]
            local itemB = itemsDB[idB]
            local sa, sb = 0, 0
            if itemA and itemA.themeScores then
                for tid in pairs(filterState.themes) do
                    local s = itemA.themeScores[tid]
                    if s and s > sa then sa = s end
                end
            end
            if itemB and itemB.themeScores then
                for tid in pairs(filterState.themes) do
                    local s = itemB.themeScores[tid]
                    if s and s > sb then sb = s end
                end
            end
            if sa ~= sb then return sa > sb end
            local nameA = itemA and itemA.name or ""
            local nameB = itemB and itemB.name or ""
            return nameA < nameB
        end)
    end

    -- Scroll state
    StopSmoothScroll()
    local cols = CatSizing.GridColumns
    totalRows = math.max(0, math.ceil(#filteredItems / cols))
    local maxScroll = math.max(0, totalRows - visibleRows)
    scrollOffset = math.min(math.max(scrollOffset, 0), maxScroll)
    scrollTarget = scrollOffset

    -- Refresh grid, scroll indicator, count text
    RefreshGridButtons()
    UpdateScrollIndicator()
    UpdateCountText()

    -- Broadcast dynamic counts to sidebar
    if NS.UI.UpdateFilterCounts then
        NS.UI.UpdateFilterCounts(dynCounts)
    end

    -- Persist filter state for next session
    SaveFilterState()
end

-------------------------------------------------------------------------------
-- Multi-select toggle functions (called from sidebar checkboxes)
-------------------------------------------------------------------------------
function NS.UI.CatalogGrid_ToggleSource(sourceType, checked)
    if checked then
        filterState.sources[sourceType] = true
    else
        filterState.sources[sourceType] = nil
    end
    scrollOffset = 0
    scrollTarget = 0
    NS.UI.CatalogGrid_ApplyFilters()
end

function NS.UI.CatalogGrid_ToggleFaction(faction, checked)
    if checked then
        filterState.factions[faction] = true
    else
        filterState.factions[faction] = nil
    end
    scrollOffset = 0
    scrollTarget = 0
    NS.UI.CatalogGrid_ApplyFilters()
end

function NS.UI.CatalogGrid_ToggleZone(zone, checked)
    if checked then
        filterState.zones[zone] = true
    else
        filterState.zones[zone] = nil
    end
    scrollOffset = 0
    scrollTarget = 0
    NS.UI.CatalogGrid_ApplyFilters()
end

function NS.UI.CatalogGrid_ToggleExpansion(expansion, checked)
    local zoneMap = NS.CatalogData and NS.CatalogData.ZoneToExpansionMap or {}
    local byZone = NS.CatalogData and NS.CatalogData.ByZone or {}
    for zone, exp in pairs(zoneMap) do
        if exp == expansion and byZone[zone] then
            if checked then
                filterState.zones[zone] = true
            else
                filterState.zones[zone] = nil
            end
        end
    end
    scrollOffset = 0
    scrollTarget = 0
    NS.UI.CatalogGrid_ApplyFilters()
end

function NS.UI.CatalogGrid_ToggleQuality(quality, checked)
    if checked then
        filterState.qualities[quality] = true
    else
        filterState.qualities[quality] = nil
    end
    scrollOffset = 0
    scrollTarget = 0
    NS.UI.CatalogGrid_ApplyFilters()
end

function NS.UI.CatalogGrid_ToggleProfession(profession, checked)
    if checked then
        filterState.professions[profession] = true
    else
        filterState.professions[profession] = nil
    end
    scrollOffset = 0
    scrollTarget = 0
    NS.UI.CatalogGrid_ApplyFilters()
end

function NS.UI.CatalogGrid_ToggleAllProfessions(checked)
    local profOrder = NS.CatalogData and NS.CatalogData.ProfessionOrder or {}
    local byProf = NS.CatalogData and NS.CatalogData.ByProfession or {}
    for _, profName in ipairs(profOrder) do
        if byProf[profName] then
            if checked then
                filterState.professions[profName] = true
            else
                filterState.professions[profName] = nil
            end
        end
    end
    scrollOffset = 0
    scrollTarget = 0
    NS.UI.CatalogGrid_ApplyFilters()
end

function NS.UI.CatalogGrid_ToggleCollection(stateKey, checked)
    filterState[stateKey] = checked
    scrollOffset = 0
    scrollTarget = 0
    NS.UI.CatalogGrid_ApplyFilters()
end

-- Dispatcher for the "Collections" section which has multiple toggles
-- (Only Favorites, Recently Added, ...). Called with the item key +
-- checked state by the boolean SectionBuilder when #items > 1.
--
-- Registry-driven: any key from COLLECTION_FILTERS is accepted. Adding
-- a new toggle means adding an entry to that registry plus a
-- filterState default — no change needed here.
function NS.UI.CatalogGrid_ToggleCollections(key, checked)
    for _, cf in ipairs(COLLECTION_FILTERS()) do
        if cf.key == key then
            filterState[key] = checked
            scrollOffset = 0
            scrollTarget = 0
            NS.UI.CatalogGrid_ApplyFilters()
            return
        end
    end
end

function NS.UI.CatalogGrid_ToggleFavorite(decorID)
    local favDB = NS.favorites or (NS.db and NS.db.favorites)
    if not favDB then return end
    if favDB[decorID] then
        favDB[decorID] = nil
    else
        favDB[decorID] = true
    end
    NS.UI.CatalogGrid_ApplyFilters()
end

function NS.UI.CatalogGrid_IsFavorite(decorID)
    local favDB = NS.favorites or (NS.db and NS.db.favorites)
    if not favDB then return false end
    return favDB[decorID] and true or false
end

function NS.UI.CatalogGrid_ToggleSubcategory(subcatID, checked)
    if checked then
        filterState.subcategories[subcatID] = true
    else
        filterState.subcategories[subcatID] = nil
    end
    scrollOffset = 0
    scrollTarget = 0
    NS.UI.CatalogGrid_ApplyFilters()
end

function NS.UI.CatalogGrid_ToggleCategory(catID, checked)
    local catSubcats = NS.CatalogData and NS.CatalogData.CategorySubcategories
    if catSubcats and catSubcats[catID] then
        for _, sid in ipairs(catSubcats[catID]) do
            if checked then
                filterState.subcategories[sid] = true
            else
                filterState.subcategories[sid] = nil
            end
        end
    end
    scrollOffset = 0
    scrollTarget = 0
    NS.UI.CatalogGrid_ApplyFilters()
end

function NS.UI.CatalogGrid_ToggleTheme(themeID, checked)
    if checked then
        filterState.themes[themeID] = true
    else
        filterState.themes[themeID] = nil
    end
    scrollOffset = 0
    scrollTarget = 0
    NS.UI.CatalogGrid_ApplyFilters()
end

function NS.UI.CatalogGrid_ResetFilters()
    filterState.sources = {}
    filterState.zones = {}
    filterState.qualities = {}
    filterState.professions = {}
    filterState.factions = {}
    filterState.subcategories = {}
    filterState.categories = {}
    filterState.themes = {}
    filterState.searchText = ""
    filterState.collected = true
    filterState.notCollected = true
    filterState._zoneItemSet = nil
    filterState._zoneItemLabel = nil
    -- Registry-driven: clear every Collections-section toggle.
    for _, cf in ipairs(COLLECTION_FILTERS()) do
        filterState[cf.key] = false
    end
    scrollOffset = 0
    scrollTarget = 0
    NS.UI.CatalogGrid_ApplyFilters()
end

-------------------------------------------------------------------------------
-- InitCatalogGrid
-------------------------------------------------------------------------------
function NS.UI.InitCatalogGrid(parent)
    CatSizing = NS.CatalogSizing
    gridParent = parent
    parent:SetClipsChildren(true)

    -- Apply saved icon size multiplier before computing layout
    local mult = NS.db and NS.db.settings and NS.db.settings.iconSizeMultiplier
    if mult and mult ~= 1.0 then
        CatSizing.GridItemSize = math.floor(110 * mult)
    end

    -- Restore saved filter state (searchText intentionally excluded)
    local saved = NS.db and NS.db.settings and NS.db.settings.rememberFilters
        and NS.db.savedFilters
    if saved then
        if saved.sources       then filterState.sources       = CopyTable(saved.sources) end
        if saved.zones         then filterState.zones         = CopyTable(saved.zones) end
        -- Drop saved zones the catalog no longer lists (a data update can
        -- rename one, e.g. "Sanctum of Light"); they would match nothing.
        local byZone = NS.CatalogData and NS.CatalogData.ByZone
        if byZone then
            for zone in pairs(filterState.zones) do
                if not byZone[zone] then filterState.zones[zone] = nil end
            end
        end
        if saved.qualities     then filterState.qualities     = CopyTable(saved.qualities) end
        if saved.professions   then filterState.professions   = CopyTable(saved.professions) end
        if saved.factions      then filterState.factions      = CopyTable(saved.factions) end
        if saved.subcategories then filterState.subcategories = CopyTable(saved.subcategories) end
        if saved.categories    then filterState.categories    = CopyTable(saved.categories) end
        if saved.themes        then filterState.themes        = CopyTable(saved.themes) end
        if saved.collected     ~= nil then filterState.collected     = saved.collected end
        if saved.notCollected  ~= nil then filterState.notCollected  = saved.notCollected end
        -- Registry-driven: restore every Collections-section toggle. Keys
        -- missing from saved state are left at their filterState default.
        for _, cf in ipairs(COLLECTION_FILTERS()) do
            if saved[cf.key] ~= nil then filterState[cf.key] = saved[cf.key] end
        end
    end

    -- Compute cols/rows dynamically from available space
    local size = CatSizing.GridItemSize
    local gap  = CatSizing.GridItemSpacing
    local availW = parent:GetWidth() - GRID_H_MARGIN * 2
    local availH = parent:GetHeight() - 55
    local dynamicCols = math.max(1, math.floor((availW + gap) / (size + gap)))
    local dynamicRows = math.max(1, math.floor((availH + gap) / (size + gap)))
    CatSizing.GridColumns = dynamicCols
    CatSizing.ItemsPerPage = dynamicCols * dynamicRows
    visibleRows = dynamicRows

    -- Start building achievement name→ID cache in background batches
    StartAchievementCacheBuild()

    local cols = CatSizing.GridColumns
    local numButtons = (visibleRows + 3) * cols  -- +3 rows: peek above + clipped hint + buffer

    -- Calculate total grid dimensions to center it
    local gridWidth  = cols * size + (cols - 1) * gap

    for i = 1, numButtons do
        local btn = CreateFrame("Button", nil, parent,
                                "HearthAndSeekCatalogItemTemplate")
        btn:SetSize(size, size)
        local col = (i - 1) % cols
        local row = math.floor((i - 1) / cols)
        btn:SetPoint("CENTER", parent, "TOP",
            -gridWidth / 2 + col * (size + gap) + size / 2,
            -(25 + row * (size + gap) + size / 2))
        gridButtons[i] = btn
    end

    parent._lastIconSize = size

    -- Count text — created externally on the bottom status bar if available,
    -- otherwise fall back to a grid-anchored label
    if not parent._countText then
        parent._countText = parent:CreateFontString(nil, "OVERLAY", "HearthAndSeek_NormalSmall")
        parent._countText:SetPoint("BOTTOM", parent, "BOTTOM", 0, 10)
        parent._countText:SetTextColor(0.55, 0.55, 0.55, 1)
    end

    -- Scroll bar (simple Slider with Blizzard thumb art)
    local panelH = parent:GetHeight()
    local gridHeight = panelH > 55 and (panelH - 55) or (visibleRows * size + (visibleRows - 1) * gap)
    local scrollBar = CreateFrame("Slider", nil, parent)
    scrollBar:SetSize(6, gridHeight)
    scrollBar:SetPoint("TOPLEFT", parent, "TOP",
        gridWidth / 2 + 6, -25)
    scrollBar:SetOrientation("VERTICAL")
    scrollBar:SetMinMaxValues(0, 0)
    scrollBar:SetValue(0)
    scrollBar:SetValueStep(0.001)
    scrollBar:SetObeyStepOnDrag(false)

    local trackBg = scrollBar:CreateTexture(nil, "BACKGROUND")
    trackBg:SetAllPoints()
    trackBg:SetColorTexture(0.15, 0.15, 0.15, 0.5)

    scrollBar:SetThumbTexture("Interface\\Buttons\\WHITE8X8")
    local thumb = scrollBar:GetThumbTexture()
    thumb:SetAtlas("minimal-scrollbar-small-thumb-middle")
    thumb:SetSize(6, 40)

    scrollBar:SetScript("OnValueChanged", function(_, value)
        if scrollBarUpdating then return end
        StopSmoothScroll()
        scrollOffset = value
        scrollTarget = value
        RefreshGridButtons()
    end)
    parent._scrollBar = scrollBar

    -- Mouse wheel scrolling on the grid area (smooth)
    parent:EnableMouseWheel(true)
    parent:SetScript("OnMouseWheel", function(_, delta)
        SetScrollTarget(scrollTarget - delta)
    end)
end

-------------------------------------------------------------------------------
-- Dynamic grid reflow (called on window resize or icon size change)
-------------------------------------------------------------------------------
function NS.UI.CatalogGrid_Reflow()
    if not gridParent or not CatSizing then return end

    -- Never compute columns from an unresolved layout. A never-shown grid reports
    -- width 0, which would collapse dynamicCols to 1 and leave a single vertical
    -- column until the next real resize; the OnShow-deferred reflow (CatalogFrame)
    -- re-runs this once the frame is laid out. Gate on WIDTH (not IsVisible) so a
    -- hidden-but-laid-out grid — e.g. while a manager overlay is open — still
    -- reflows correctly on resize.
    if (gridParent:GetWidth() or 0) <= 0 then return end

    local size = CatSizing.GridItemSize
    local gap  = CatSizing.GridItemSpacing
    local availW = gridParent:GetWidth() - GRID_H_MARGIN * 2  -- fixed margins
    local availH = gridParent:GetHeight() - 50  -- top padding + count text

    local newCols = math.max(1, math.floor((availW + gap) / (size + gap)))
    local newRows = math.max(1, math.floor((availH + gap) / (size + gap)))

    -- Skip if nothing changed (check cols, rows, AND icon size)
    local lastSize = gridParent._lastIconSize or CatSizing.GridItemSize
    if newCols == CatSizing.GridColumns and newRows == visibleRows
       and size == lastSize then
        return
    end
    gridParent._lastIconSize = size

    CatSizing.GridColumns = newCols
    visibleRows = newRows
    CatSizing.ItemsPerPage = newCols * newRows

    local numButtons = (newRows + 3) * newCols  -- +3 rows: peek above + clipped hint + buffer
    local gridWidth = newCols * size + (newCols - 1) * gap

    -- Grow button pool if needed
    for i = #gridButtons + 1, numButtons do
        local btn = CreateFrame("Button", nil, gridParent,
                                "HearthAndSeekCatalogItemTemplate")
        btn:SetSize(size, size)
        gridButtons[i] = btn
    end

    -- Reposition all buttons (and resize if icon size changed)
    for i = 1, #gridButtons do
        local btn = gridButtons[i]
        btn:ClearAllPoints()
        if i <= numButtons then
            local col = (i - 1) % newCols
            local row = math.floor((i - 1) / newCols)
            btn:SetSize(size, size)
            btn:SetPoint("CENTER", gridParent, "TOP",
                -gridWidth / 2 + col * (size + gap) + size / 2,
                -(25 + row * (size + gap) + size / 2))
        else
            btn:Hide()
        end
    end

    -- Reposition and resize scroll bar
    if gridParent._scrollBar then
        local gridHeight = gridParent:GetHeight() - 50  -- full panel height minus top + bottom padding
        gridParent._scrollBar:ClearAllPoints()
        gridParent._scrollBar:SetSize(6, gridHeight)
        gridParent._scrollBar:SetPoint("TOPLEFT", gridParent, "TOP",
            gridWidth / 2 + 6, -40)
    end

    -- Recalculate scroll state and refresh
    StopSmoothScroll()
    local cols = CatSizing.GridColumns
    totalRows = math.max(0, math.ceil(#filteredItems / cols))
    local maxScroll = math.max(0, totalRows - visibleRows)
    scrollOffset = math.min(math.max(scrollOffset, 0), maxScroll)
    scrollTarget = scrollOffset

    UpdateOverlayMetrics()
    RefreshGridButtons()
    UpdateScrollIndicator()
end

-------------------------------------------------------------------------------
-- Hide/show grid ModelScene overlays (used when big viewer opens/closes
-- to prevent 3D bleed-through).
-------------------------------------------------------------------------------
function NS.UI.CatalogGrid_SetModelScenesShown(shown)
    gridModelScenesSuppressed = not shown
    for _, btn in ipairs(gridButtons) do
        if btn._modelScene and btn._modelDecorID then
            btn._modelScene:SetShown(shown)
        end
    end
end

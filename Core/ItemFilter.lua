-------------------------------------------------------------------------------
-- HearthAndSeek: ItemFilter.lua
--
-- Pure, dependency-injected filter predicate shared by the catalog grid and the
-- Alerts feature. Given a filter-set table (same shape as the grid's live
-- `filterState`, minus the search box) it decides whether a single catalog item
-- passes every filter dimension: Source, Zone, Quality, Profession, Faction,
-- Category/Subcategory, Collected, the Collections-section toggles
-- (favorites / recently-added / user collections), and Themes.
--
-- Why a separate module:
--   • The grid's ApplyFilters() is welded to the live UI (search box, ownership
--     cache, sidebar counts, SavedVariables writes). Alerts must evaluate a
--     *saved* filter combo without touching any of that.
--   • Everything WoW- or session-specific is INJECTED via `deps` (vendor
--     accessibility, collected lookup, the collection registry, faction/theme
--     helpers), so this file has no WoW API calls and is unit-testable under a
--     plain Lua runtime.
--
-- Text search is deliberately NOT handled here — it belongs to the grid (reads
-- the live search box) and alerts don't use it. Callers gate on search first,
-- then call Evaluate/Matches for the dimensions.
--
-- Public API:
--   ctx     = NS.ItemFilter.BuildContext(fs, deps)   -- build once per pass
--   results = NS.ItemFilter.Evaluate(item, id, ctx)  -- per-item; full breakdown
--   ok      = NS.ItemFilter.Matches(item, id, ctx)   -- per-item; just pass/fail
--
-- `deps` fields (all optional; safe defaults shown):
--   isVendorAccessible(item) -> bool     default: false
--   isCollected(id)          -> bool     default: false
--   collectionFilters        = { {key=, matches=fn(id,cctx)->bool}, ... }  default: {}
--   collectionCtx            = table passed to each matches()             default: {}
--   factionBucket(item)      -> string   default: NS.GetFactionBucket
--   themeGroupSet(groupID)   -> set      default: NS.GetThemeGroupSet
--   categorySubcats          = { [catID]={subcatID,...} }  default: NS.CatalogData.CategorySubcategories
-------------------------------------------------------------------------------
local _, NS = ...

NS.ItemFilter = NS.ItemFilter or {}
local ItemFilter = NS.ItemFilter

local function alwaysFalse() return false end

-------------------------------------------------------------------------------
-- BuildContext: derive all the reusable, filter-set-wide data once so the
-- per-item Evaluate stays cheap across thousands of items.
-------------------------------------------------------------------------------
function ItemFilter.BuildContext(fs, deps)
    fs = fs or {}
    deps = deps or {}

    -- Normalize the multi-select sets so a partially-populated alert filter
    -- (e.g. only `sources` set) never indexes a nil table.
    local sources       = fs.sources       or {}
    local zones         = fs.zones         or {}
    local qualities     = fs.qualities     or {}
    local professions   = fs.professions   or {}
    local factions      = fs.factions      or {}
    local subcategories = fs.subcategories or {}
    local categories    = fs.categories    or {}
    local themes        = fs.themes        or {}

    -- Optional explicit item-ID allowlist. Used by "current zone only" alert
    -- filters to restrict to EXACTLY the decorIDs the notifier's zone index
    -- yields (a union of every obtainable location + faction), so the catalog
    -- view's count matches the chat notification. Inert (nil) for normal use.
    local zoneItemSet = fs._zoneItemSet

    -- These are called unconditionally below, so fall back to a real function
    -- (not just NS.*) — keeps the module usable by a deps-less caller / test.
    local factionBucket = deps.factionBucket or NS.GetFactionBucket
        or function() return "neutral" end
    local themeGroupSet = deps.themeGroupSet or NS.GetThemeGroupSet
        or function() return {} end

    -- Reverse map subcatID -> categoryID (orphans become their own singleton
    -- group via a negative sentinel, so data drift never silently drops them).
    local categorySubcats = deps.categorySubcats
        or (NS.CatalogData and NS.CatalogData.CategorySubcategories)
    local subcatToCategory = {}
    if categorySubcats then
        for catID, subcatList in pairs(categorySubcats) do
            for _, sid in ipairs(subcatList) do
                subcatToCategory[sid] = catID
            end
        end
    end
    local function catOfSubcat(sid)
        return subcatToCategory[sid] or (-sid)
    end

    -- Per-category active-subcat tallies (drive the "OR within group, AND
    -- across groups" category rule).
    local activeSubcatsByCategory = {}
    local totalActiveSubcats = 0
    for sid in pairs(subcategories) do
        local catID = catOfSubcat(sid)
        activeSubcatsByCategory[catID] = (activeSubcatsByCategory[catID] or 0) + 1
        totalActiveSubcats = totalActiveSubcats + 1
    end

    -- Collection (owned/unowned) filter is active only when partially checked.
    local collAll  = fs.collected and fs.notCollected
    local collNone = not fs.collected and not fs.notCollected
    local hasCollFilter = not collAll and not collNone

    -- Themes: Aesthetic (group 2) and Culture (group 1) are separate facets —
    -- UNION within a group, INTERSECTION across the two. If the generated theme
    -- group data isn't loaded yet these come back empty, so an active theme
    -- filter is treated as "no theme filter" until the data lands (self-heals).
    local aesThemeSet = themeGroupSet(2) or {}
    local culThemeSet = themeGroupSet(1) or {}
    local hasAesFilter, hasCulFilter = false, false
    for tid in pairs(themes) do
        if aesThemeSet[tid] then
            hasAesFilter = true
        elseif culThemeSet[tid] then
            hasCulFilter = true
        end
    end

    -- Collections-section registry snapshot + which entries are active for `fs`.
    local collectionFilters = deps.collectionFilters or {}
    local collectionCtx     = deps.collectionCtx or {}
    local activeCollectionFilters = {}
    for _, cf in ipairs(collectionFilters) do
        activeCollectionFilters[cf.key] = fs[cf.key] == true
    end

    return {
        fs                = fs,
        sources           = sources,
        zones             = zones,
        qualities         = qualities,
        professions       = professions,
        factions          = factions,
        subcategories     = subcategories,
        categories        = categories,
        themes            = themes,

        zoneItemSet       = zoneItemSet,
        hasZoneItemSet    = zoneItemSet ~= nil,

        hasSrcFilter      = next(sources)       ~= nil,
        hasZoneFilter     = next(zones)         ~= nil,
        hasQualFilter     = next(qualities)     ~= nil,
        hasProfFilter     = next(professions)   ~= nil,
        hasFactionFilter  = next(factions)      ~= nil,
        hasSubcatFilter   = next(subcategories) ~= nil,
        hasCategoryFilter = next(categories)    ~= nil,

        activeSubcatsByCategory = activeSubcatsByCategory,
        totalActiveSubcats      = totalActiveSubcats,
        catOfSubcat             = catOfSubcat,

        hasCollFilter  = hasCollFilter,

        aesThemeSet    = aesThemeSet,
        culThemeSet    = culThemeSet,
        hasAesFilter   = hasAesFilter,
        hasCulFilter   = hasCulFilter,
        hasThemeFilter = hasAesFilter or hasCulFilter,

        collectionFilters       = collectionFilters,
        collectionCtx           = collectionCtx,
        activeCollectionFilters = activeCollectionFilters,

        isVendorAccessible = deps.isVendorAccessible or alwaysFalse,
        isCollected        = deps.isCollected or alwaysFalse,
        factionBucket      = factionBucket,
    }
end

-------------------------------------------------------------------------------
-- Evaluate: full per-dimension breakdown for one item. Returns a table with a
-- boolean per dimension plus the derived values the grid's dynamic-count block
-- consumes (vendorReady, factionBucket, isCollected, isNotColl, collMatch,
-- pAes, pCul) and `pass` = AND of every dimension.
-------------------------------------------------------------------------------
function ItemFilter.Evaluate(item, id, ctx)
    local fs = ctx.fs

    -- Source: primary sourceType plus secondary sources (dual-source items can
    -- match several source filters at once, e.g. a Quest item also sold by a
    -- vendor once the quest is done).
    local vendorReady = ctx.isVendorAccessible(item)
    local pSrc
    if not ctx.hasSrcFilter then
        pSrc = true
    else
        pSrc = ctx.sources[item.sourceType]
            or (ctx.sources["Vendor"] and vendorReady)
            or (item.achievementName and item.achievementName ~= ""
                and ctx.sources["Achievement"])
            or (item.vendorUnlockAchievement and item.vendorUnlockAchievement ~= ""
                and ctx.sources["Achievement"])
            or (item.questID and item.questID > 0 and not item.skipQuestChain
                and ctx.sources["Quest"])
        pSrc = pSrc and true or false
    end

    -- Coerce to real booleans: a missing item.zone / professionName under an
    -- active filter would otherwise leave these nil, breaking any `== false`
    -- check a caller might make on the breakdown.
    local pZone = (not ctx.hasZoneFilter
        or (item.zone and ctx.zones[item.zone] ~= nil)) and true or false
    local pQual = not ctx.hasQualFilter or (ctx.qualities[item.quality] ~= nil)
    local pProf = (not ctx.hasProfFilter or (item.professionName and item.professionName ~= ""
        and ctx.professions[item.professionName] ~= nil)) and true or false

    local factionBucket = ctx.factionBucket(item)
    local pFaction = not ctx.hasFactionFilter or (ctx.factions[factionBucket] ~= nil)

    -- Category: OR within a group, AND across groups.
    local pCat = true
    if ctx.hasSubcatFilter then
        local subcats = item.subcategoryIDs
        if not subcats then
            pCat = false
        else
            local matchedGroups = nil
            for _, sid in ipairs(subcats) do
                if ctx.subcategories[sid] then
                    local catID = ctx.catOfSubcat(sid)
                    if not matchedGroups then matchedGroups = {} end
                    matchedGroups[catID] = true
                end
            end
            if not matchedGroups then
                pCat = false
            else
                for catID in pairs(ctx.activeSubcatsByCategory) do
                    if not matchedGroups[catID] then
                        pCat = false
                        break
                    end
                end
            end
        end
    end

    -- Top-level category: a flat OR over the item's categoryIDs (like Source).
    -- Independent of the subcategory filter above; alerts use this, the grid
    -- uses subcategories, and both are inert when their set is empty.
    local pCategory = true
    if ctx.hasCategoryFilter then
        pCategory = false
        local cids = item.categoryIDs
        if cids then
            for _, cid in ipairs(cids) do
                if ctx.categories[cid] then
                    pCategory = true
                    break
                end
            end
        end
    end

    -- Collected / not-collected.
    local isCollected = ctx.isCollected(id) and true or false
    local isNotColl   = not isCollected
    local pColl = true
    if ctx.hasCollFilter then
        pColl = false
        if isCollected and fs.collected then pColl = true end
        if isNotColl and fs.notCollected then pColl = true end
    end

    -- Collections-section toggles (registry-driven). collMatch[key] records the
    -- raw membership (independent of whether the toggle is active) so the grid's
    -- dynamic-count block can reuse it.
    local collMatch = {}
    local pCollection = true
    for _, cf in ipairs(ctx.collectionFilters) do
        local m = cf.matches(id, ctx.collectionCtx)
        collMatch[cf.key] = m
        if ctx.activeCollectionFilters[cf.key] and not m then
            pCollection = false
        end
    end

    -- Themes: UNION within each active group, INTERSECTION across the two.
    local pAes, pCul = true, true
    if ctx.hasAesFilter or ctx.hasCulFilter then
        if ctx.hasAesFilter then pAes = false end
        if ctx.hasCulFilter then pCul = false end
        local tids = item.themeIDs
        if tids then
            for _, tid in ipairs(tids) do
                if ctx.themes[tid] then
                    if ctx.aesThemeSet[tid] then
                        pAes = true
                    elseif ctx.culThemeSet[tid] then
                        pCul = true
                    end
                end
            end
        end
    end
    local pTheme = pAes and pCul

    -- Explicit item-ID allowlist (see BuildContext). Inert unless set.
    local pZoneItem = (not ctx.hasZoneItemSet) or (ctx.zoneItemSet[id] == true)

    local pass = pSrc and pZone and pQual and pProf and pFaction
        and pColl and pCollection and pCat and pCategory and pTheme
        and pZoneItem and true or false

    return {
        pass         = pass,
        pSrc         = pSrc,
        pZone        = pZone,
        pZoneItem    = pZoneItem,
        pQual        = pQual,
        pProf        = pProf,
        pFaction     = pFaction,
        pCat         = pCat,
        pCategory    = pCategory,
        pColl        = pColl,
        pCollection  = pCollection,
        pTheme       = pTheme,
        pAes         = pAes,
        pCul         = pCul,
        vendorReady  = vendorReady,
        factionBucket = factionBucket,
        isCollected  = isCollected,
        isNotColl    = isNotColl,
        collMatch    = collMatch,
    }
end

--- Convenience: does the item pass every dimension? (Search handled by caller.)
function ItemFilter.Matches(item, id, ctx)
    return ItemFilter.Evaluate(item, id, ctx).pass
end

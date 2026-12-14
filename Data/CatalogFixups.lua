-------------------------------------------------------------------------------
-- HearthAndSeek: CatalogFixups.lua
--
-- Manual, curated corrections for known-bad *scraped* catalog data. Wowhead's
-- NPC "location" pins are sometimes stale or spurious (an NPC that moved, or a
-- secondary datamined pin), which the scraper faithfully turns into a wrong
-- `zone`/`mapID` or a bogus `additionalVendors` entry. Rather than re-scrape the
-- whole catalog for one bad row, we patch specific NPCs here at load time.
--
-- This runs AFTER Data/CatalogData.lua populates NS.CatalogData.Items and BEFORE
-- anything consumes it (the zone-alert index, the grid, search), so downstream
-- code only ever sees corrected data. It's also regen-proof: re-generating
-- CatalogData.lua from stale sources won't reintroduce a fixed row.
--
-- HOW TO ADD A FIX (as bad data is found in-game / via Wowhead comments):
--   Add an entry to NPC_LOCATION keyed by the vendor's npcID:
--     [<npcID>] = {
--         zone = "<real zone name>", mapID = <real mapID>,   -- relocate primary
--         npcX = <x>, npcY = <y>,                            -- (optional) coords
--         removeMapIDs = { [<badMapID>] = true, ... },        -- drop stale AV pins
--         addVendors = { { name=, npcID=, zone=, mapID=, x=, y= }, ... }, -- extra vendors
--     }
--   Every item whose PRIMARY vendor is that npcID is relocated; additionalVendors
--   on a removeMapIDs map are dropped; addVendors are appended (deduped by mapID).
--
--   For zones the scraper never mapped, add ZONE_MAPIDS (name -> uiMapID) so
--   navigation can resolve them, and TRUSTED_ZONES so their coords pin directly.
-------------------------------------------------------------------------------
local _, NS = ...

NS.CatalogFixups = NS.CatalogFixups or {}
local CatalogFixups = NS.CatalogFixups

-- Curated corrections, keyed by primary vendor npcID.
local NPC_LOCATION = {
    -- Lord Candren moved to Gilneas City (Ruins of Gilneas) in the Midnight
    -- prepatch. Wowhead still carries stale Amirdrassil + Stormwind City pins,
    -- so his 4 Gilnean decor items were being counted for Stormwind alerts.
    -- Confirmed in-game: /way Ruins of Gilneas 56.94 55.91.
    [50307] = {
        zone = "Ruins of Gilneas", mapID = 217, npcX = 56.94, npcY = 55.91,
        -- drop the bogus Stormwind City vendor, and old Darnassus (burned;
        -- WoWDB and other sites still list it as his location)
        removeMapIDs = { [84] = true, [89] = true },
    },

    -- Morta Gage (Arcantina): 14 of her 15 items agree on 41.9, 49.8; one
    -- row carries a stray 35.8, 45.8, which pulled her map pin off her stall.
    [252873] = { npcX = 41.9, npcY = 49.8 },

    -- Sergeant Crowler (Lunarfall): 7 of 8 items sit on Lunarfall's map 582
    -- (the zone table's ID); one row is on 579 with nearby coords -- a stale
    -- copy that drew a second pin on another map.
    [78564] = { zone = "Lunarfall", mapID = 582, npcX = 38.5, npcY = 31.4 },

    -- Zuronar sells in BOTH Naigtal (#2600) and Val (#2599); the scrape captured
    -- neither mapID nor coords, so his 6 items couldn't navigate. Make Naigtal the
    -- primary (navigation target) and list Val as an additional vendor so both
    -- zones' alerts still count these items. /way #2600 48.0 83.0 (Naigtal).
    -- Zuronar has TWO NPC IDs on Wowhead (198166 and 265581) for the same
    -- vendor; a rescrape can land the items on either. 198166 is the
    -- in-game-verified ID, so both keys normalize to it (npcID field) with the
    -- same Naigtal-primary + Val-secondary location data.
    [198166] = {
        npcID = 198166,
        zone = "Naigtal", mapID = 2600, npcX = 48.0, npcY = 83.0,
        addVendors = {
            { name = "Zuronar", npcID = 198166, zone = "Val",
              mapID = 2599, x = 63.5, y = 20.9 },
        },
    },
}
-- Alias the alternate scrape ID to the same correction (defined after the
-- table literal so it can reference the canonical entry).
NPC_LOCATION[265581] = NPC_LOCATION[198166]

-- Real names for vendor NPCs the scrape left as "Unknown Vendor" (or
-- unnamed). Applied wherever the npcID appears: primary vendor,
-- factionVendors and additionalVendors. Names from the NPCs' Wowhead pages.
local NPC_NAMES = {
    [256009] = "Rendron",            -- Silvermoon City (Midnight shop signs)
    [224353] = "Mimzy Miscellanea",  -- Orgrimmar
}

-- Zone name -> uiMapID for zones the scraper never emitted (navigation +
-- zone-alert resolution both key off these).
local ZONE_MAPIDS = {
    ["Naigtal"] = 2600,
    ["Val"]     = 2599,
}

-- Midnight zones that are directly navigable (coords pin on the zone map itself
-- rather than a parent) — mirrors CatalogData.TrustedZoneIDs.
local TRUSTED_ZONES = {
    [2600] = true,  -- Naigtal
    [2599] = true,  -- Val
}

-- Append addVendors entries to an item's additionalVendors, deduped by mapID.
local function applyAddVendors(item, addVendors)
    if type(addVendors) ~= "table" then return end
    item.additionalVendors = item.additionalVendors or {}
    local avs = item.additionalVendors
    for _, nv in ipairs(addVendors) do
        local dup = false
        for _, av in ipairs(avs) do
            if av.mapID == nv.mapID then dup = true break end
        end
        if not dup then
            avs[#avs + 1] = {
                name = nv.name, npcID = nv.npcID, zone = nv.zone,
                mapID = nv.mapID, x = nv.x, y = nv.y,
            }
        end
    end
end

-- A scraped placeholder name the NPC_NAMES table may replace.
local function isPlaceholderName(name)
    return name == nil or name == "" or name == "Unknown Vendor"
end

local function applyNpcNames(item)
    local n = item.npcID and NPC_NAMES[item.npcID]
    if n and isPlaceholderName(item.vendorName) then item.vendorName = n end
    if type(item.factionVendors) == "table" then
        for _, fv in pairs(item.factionVendors) do
            n = type(fv) == "table" and fv.npcID and NPC_NAMES[fv.npcID]
            if n and isPlaceholderName(fv.name) then fv.name = n end
        end
    end
    if type(item.additionalVendors) == "table" then
        for _, av in ipairs(item.additionalVendors) do
            n = type(av) == "table" and av.npcID and NPC_NAMES[av.npcID]
            if n and isPlaceholderName(av.name) then av.name = n end
        end
    end
end

--- Apply all curated fixups. Pure and idempotent — safe to call more than once.
--- `items` (optional) targets a specific items table for unit tests; the zone-
--- table fixups only run against the live catalog (the no-arg self-apply).
function CatalogFixups.Apply(items)
    local explicit = items ~= nil
    items = items or (NS.CatalogData and NS.CatalogData.Items)

    if type(items) == "table" then
        for _, item in pairs(items) do
            if type(item) == "table" then
                applyNpcNames(item)
                local fix = item.npcID and NPC_LOCATION[item.npcID]
                if fix then
                    -- Relocate the primary vendor.
                    if fix.zone  then item.zone  = fix.zone  end
                    if fix.mapID then item.mapID = fix.mapID end
                    if fix.npcX  then item.npcX  = fix.npcX  end
                    if fix.npcY  then item.npcY  = fix.npcY  end
                    -- Normalize the npcID (a vendor with duplicate NPC IDs can
                    -- be re-keyed by a rescrape; pin it to the in-game-verified
                    -- ID so the vendor overlay matches the real NPC).
                    if fix.npcID then item.npcID = fix.npcID end

                    -- Drop stale additional-vendor pins (by mapID).
                    local avs = item.additionalVendors
                    if fix.removeMapIDs and type(avs) == "table" then
                        for i = #avs, 1, -1 do
                            local av = avs[i]
                            if av and fix.removeMapIDs[av.mapID] then
                                table.remove(avs, i)
                            end
                        end
                        if #avs == 0 then item.additionalVendors = nil end
                    end

                    -- Append extra vendors (e.g. a second zone the NPC sells in).
                    applyAddVendors(item, fix.addVendors)
                end
            end
        end
    end

    -- Zone-table fixups: only against the live catalog, not a test items table.
    if not explicit and NS.CatalogData then
        local cd = NS.CatalogData
        cd.ZoneToMapID = cd.ZoneToMapID or {}
        for name, mid in pairs(ZONE_MAPIDS) do
            if cd.ZoneToMapID[name] == nil then cd.ZoneToMapID[name] = mid end
        end
        cd.TrustedZoneIDs = cd.TrustedZoneIDs or {}
        for mid in pairs(TRUSTED_ZONES) do
            cd.TrustedZoneIDs[mid] = true
        end
    end
end

-- Self-apply on load (CatalogData.lua is listed before this file in the .toc).
CatalogFixups.Apply()

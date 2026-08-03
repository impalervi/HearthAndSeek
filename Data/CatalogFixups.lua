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
--     }
--   Every item whose PRIMARY vendor is that npcID is relocated, and any
--   additionalVendors sitting on a removeMapIDs map are dropped.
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
        removeMapIDs = { [84] = true },   -- drop the bogus Stormwind City vendor
    },
}

--- Apply all curated fixups to an items table (defaults to the live catalog).
--- Pure and idempotent — safe to call more than once. Exposed for unit tests.
function CatalogFixups.Apply(items)
    items = items or (NS.CatalogData and NS.CatalogData.Items)
    if type(items) ~= "table" then return end

    for _, item in pairs(items) do
        if type(item) == "table" then
            local fix = item.npcID and NPC_LOCATION[item.npcID]
            if fix then
                -- Relocate the primary vendor.
                if fix.zone  then item.zone  = fix.zone  end
                if fix.mapID then item.mapID = fix.mapID end
                if fix.npcX  then item.npcX  = fix.npcX  end
                if fix.npcY  then item.npcY  = fix.npcY  end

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
            end
        end
    end
end

-- Self-apply on load (CatalogData.lua is listed before this file in the .toc).
CatalogFixups.Apply()

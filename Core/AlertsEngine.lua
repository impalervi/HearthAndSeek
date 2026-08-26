-------------------------------------------------------------------------------
-- HearthAndSeek: AlertsEngine.lua
--
-- The pure logic behind zone alerts: build a mapID -> decorIDs index that unions
-- EVERY location an item can be obtained from, resolve the player's current map
-- to catalog-zone granularity, and count how many uncollected items matching an
-- alert's filter combination are obtainable in a given zone.
--
-- Everything here is pure / dependency-injected (no WoW API, no direct globals
-- beyond NS.ItemFilter which is itself pure) so it's unit-testable outside the
-- game. The event-driven glue (zone events, chat output, C_Map, ownership
-- priming) lives in Modules/AlertsNotifier.lua.
--
-- Public API:
--   index  = NS.AlertsEngine.BuildZoneIndex(items, opts)
--   mapID  = NS.AlertsEngine.ResolvePlayerZone(playerMapID, index, opts)
--   n, tot = NS.AlertsEngine.CountUncollectedInZone(items, zoneIds, filters, deps)
-------------------------------------------------------------------------------
local _, NS = ...

NS.AlertsEngine = NS.AlertsEngine or {}
local AlertsEngine = NS.AlertsEngine

-- Add decorID `id` under `mapID` once (per-item `seen` set dedupes an item that
-- lists the same map via several location fields).
local function addToIndex(index, mapID, id, seen)
    if type(mapID) ~= "number" or seen[mapID] then return end
    seen[mapID] = true
    local bucket = index[mapID]
    if not bucket then
        bucket = {}
        index[mapID] = bucket
    end
    bucket[#bucket + 1] = id
end

-------------------------------------------------------------------------------
-- BuildZoneIndex(items, opts) -> { [mapID] = { decorID, ... } }
--
-- Unions each item's primary `mapID`, `treasureMapID`, `additionalVendors[].mapID`,
-- `recipe.vendors[].mapID`, the drop hub (`opts.dropMobs[id].hub.mapID`), and its
-- faction vendor: only the player's own faction is counted (both when
-- `opts.playerFaction` is nil / "Neutral"), so an alert doesn't report an item
-- you can only buy from the other faction's vendor here.
--
-- opts = { dropMobs = NS.CatalogData.DropMobs, playerFaction = "Alliance"|"Horde"|nil }
-------------------------------------------------------------------------------
function AlertsEngine.BuildZoneIndex(items, opts)
    opts = opts or {}
    local dropMobs = opts.dropMobs
    local faction = opts.playerFaction
    local index = {}
    if type(items) ~= "table" then return index end

    for id, item in pairs(items) do
        if type(item) == "table" then
            local seen = {}

            -- Faction-gated items encode ONE faction's vendor as the primary
            -- `mapID` and the OTHER faction's vendor as an additionalVendors entry
            -- (usually with no `faction` tag), while `factionVendors` holds the
            -- authoritative per-faction maps. For a chosen faction, exclude the
            -- opposite faction's vendor map from the primary/AV union so we don't
            -- report an item you can only buy from the other faction here.
            -- Neutral (unchosen) players see both, so nothing is excluded.
            local oppFaction, excludeMapID
            if faction == "Alliance" then oppFaction = "Horde"
            elseif faction == "Horde" then oppFaction = "Alliance" end
            if oppFaction and type(item.factionVendors) == "table" then
                local opp = item.factionVendors[oppFaction]
                excludeMapID = opp and opp.mapID or nil
            end

            if item.mapID ~= excludeMapID then
                addToIndex(index, item.mapID, id, seen)
            end
            addToIndex(index, item.treasureMapID, id, seen)  -- faction-neutral

            if type(item.additionalVendors) == "table" then
                for _, v in ipairs(item.additionalVendors) do
                    local vm = v and v.mapID
                    local vOpp = oppFaction and v and v.faction == oppFaction
                    if vm and vm ~= excludeMapID and not vOpp then
                        addToIndex(index, vm, id, seen)
                    end
                end
            end

            if type(item.factionVendors) == "table" then
                if faction == "Alliance" or faction == "Horde" then
                    local fv = item.factionVendors[faction]
                    addToIndex(index, fv and fv.mapID, id, seen)
                else
                    local a = item.factionVendors.Alliance
                    local h = item.factionVendors.Horde
                    addToIndex(index, a and a.mapID, id, seen)
                    addToIndex(index, h and h.mapID, id, seen)
                end
            end

            if type(item.recipe) == "table" and type(item.recipe.vendors) == "table" then
                for _, v in ipairs(item.recipe.vendors) do
                    addToIndex(index, v and v.mapID, id, seen)
                end
            end

            if dropMobs then
                local dm = dropMobs[id]
                if type(dm) == "table" and type(dm.hub) == "table" then
                    addToIndex(index, dm.hub.mapID, id, seen)
                end
            end
        end
    end

    return index
end

-------------------------------------------------------------------------------
-- ResolvePlayerZone(playerMapID, zoneIndex, opts) -> mapID | nil
--
-- Walk the player's current map up its parent chain until reaching a map the
-- catalog recognises as a zone: one that has items (`zoneIndex[mapID]`) OR is a
-- trusted zone id (`opts.trustedZoneIDs[mapID]` — cities/sub-zones the catalog
-- treats as their own zone). Stopping at a trusted-but-empty zone is correct:
-- it means "this exact zone, which happens to have nothing", not "bleed up into
-- the parent zone's items".
--
-- opts = { getParent = fn(mapID)->parentMapID|nil, trustedZoneIDs = set, maxDepth = 12 }
-------------------------------------------------------------------------------
function AlertsEngine.ResolvePlayerZone(playerMapID, zoneIndex, opts)
    opts = opts or {}
    local getParent = opts.getParent
    local trusted = opts.trustedZoneIDs
    local maxDepth = opts.maxDepth or 12

    local mapID = playerMapID
    local depth = 0
    while type(mapID) == "number" and depth < maxDepth do
        if (zoneIndex and zoneIndex[mapID]) or (trusted and trusted[mapID]) then
            return mapID
        end
        if not getParent then break end
        mapID = getParent(mapID)
        depth = depth + 1
    end
    return nil
end

-------------------------------------------------------------------------------
-- Chat "[View]" hyperlink for zone-alert notifications.
--
-- BuildAlertViewLink(mapID, alertName) -> "|Haddon:HearthAndSeekAlert:...|h..."
-- ParseAlertViewLink(link)             -> mapID, alertName | nil
--
-- Payload shape: "addon:HearthAndSeekAlert:<mapID>:<encodedName>". The alert
-- name is percent-encoded (every non-alphanumeric byte) so user-typed names
-- (spaces, punctuation, colons) stay within the safe hyperlink charset.
-- Clicks are dispatched via a SetItemRef posthook in Modules/AlertsNotifier.
-------------------------------------------------------------------------------
local LINK_PREFIX = "addon:HearthAndSeekAlert:"

function AlertsEngine.BuildAlertViewLink(mapID, alertName)
    if type(mapID) ~= "number" or type(alertName) ~= "string" then return nil end
    local encoded = alertName:gsub("[^%w]", function(c)
        return string.format("%%%02X", c:byte())
    end)
    -- 71d5ff = Blizzard's standard spell-link blue (same as HDG's [View]):
    -- addon: links get no automatic color, so we embed the familiar one.
    return string.format("|H%s%d:%s|h|cff71d5ff[View]|r|h", LINK_PREFIX, mapID, encoded)
end

function AlertsEngine.ParseAlertViewLink(link)
    if type(link) ~= "string" then return nil end
    local mapID, encoded = link:match("^addon:HearthAndSeekAlert:(%d+):(.*)$")
    if not mapID then return nil end
    local name = encoded:gsub("%%(%x%x)", function(h)
        return string.char(tonumber(h, 16))
    end)
    return tonumber(mapID), name
end

-------------------------------------------------------------------------------
-- CountUncollectedInZone(items, zoneIds, alertFilters, deps) -> uncollected, total
--
-- For every decorID obtainable in the zone, evaluate the alert's filter combo
-- (via the shared Core/ItemFilter predicate) and tally matches, split by
-- collected state. `deps` is the ItemFilter deps table (must include
-- `isCollected`; otherwise every item reads as uncollected).
-------------------------------------------------------------------------------
function AlertsEngine.CountUncollectedInZone(items, zoneIds, alertFilters, deps)
    if type(zoneIds) ~= "table" or not NS.ItemFilter then return 0, 0 end
    local ctx = NS.ItemFilter.BuildContext(alertFilters, deps)
    local uncollected, total = 0, 0
    for _, id in ipairs(zoneIds) do
        local item = items and items[id]
        if item then
            local r = NS.ItemFilter.Evaluate(item, id, ctx)
            if r.pass then
                total = total + 1
                if not r.isCollected then
                    uncollected = uncollected + 1
                end
            end
        end
    end
    return uncollected, total
end

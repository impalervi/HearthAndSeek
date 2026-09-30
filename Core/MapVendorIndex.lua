-------------------------------------------------------------------------------
-- HearthAndSeek: MapVendorIndex.lua
--
-- Pure aggregation layer for the world-map vendor pins feature: turns the flat
-- catalog into a per-map list of decor-vendor locations. No WoW API calls — it
-- takes the Items table (and a zone->mapID resolver) as arguments so it can be
-- unit-tested under plain Lua, exactly like Core/BlueprintImport.
--
-- BuildVendorMapIndex(items, opts) -> { [mapID] = { pin, pin, ... }, ... }
--   pin = { x, y, name, npcID, faction, decorIDs = { decorID, ... } }
--   opts = {
--     zoneToMapID = <table zoneName -> uiMapID>,  -- resolves item.zone when
--                                                    item.mapID is absent
--     faction     = "Alliance" | "Horde" | nil,   -- keep this faction + neutral
--                                                    (nil = keep all)
--   }
--
-- Rules:
--   * A vendor location is pinnable only if it has BOTH coords and a resolvable
--     mapID. Coordless vendors (rotating neighborhood/garrison vendors) are
--     skipped — they can't be placed on the map.
--   * Every vendor face of an item is considered: the primary vendor, each
--     factionVendors entry, and every additionalVendors entry.
--   * The primary face counts for ANY item that names a seller — not just
--     sourceType "Vendor". Quest / Achievement / Prey items whose purchase is
--     unlocked by a quest or achievement carry that vendor (and its coords) in
--     their primary fields. Drop items never count: their npcID is the boss.
--     An item with only a quest giver (no vendorName) is not a seller.
--   * Pins are deduped per map by rounded coordinate (a single NPC selling many
--     items, or listed under duplicate NPC IDs, collapses to one pin whose
--     decorIDs union every item sold there).
-------------------------------------------------------------------------------
local _, NS = ...

NS.MapVendorIndex = NS.MapVendorIndex or {}
local MapVendorIndex = NS.MapVendorIndex

-- Coordinate dedupe granularity: 0.1 map-percent (~same physical spot).
local COORD_QUANTUM = 10

local function keep_faction(vendor_faction, want)
    -- Neutral vendors (no faction) always show; faction vendors only when they
    -- match the requested faction (or no faction was requested).
    if want == nil then return true end
    if vendor_faction == nil then return true end
    return vendor_faction == want
end

-- Resolve a vendor face to (mapID, x, y) or nil when not pinnable.
local function resolve(map_id, zone, x, y, zone_to_map)
    if x == nil or y == nil then return nil end
    local m = map_id
    if m == nil and zone and zone_to_map then m = zone_to_map[zone] end
    if m == nil then return nil end
    return m, x, y
end

-- Add / merge one pinnable vendor face into the accumulator.
local function add_pin(by_map, map_id, x, y, name, npc_id, faction, decor_id)
    local list = by_map[map_id]
    if not list then list = {}; by_map[map_id] = list end
    local kx = math.floor(x * COORD_QUANTUM + 0.5)
    local ky = math.floor(y * COORD_QUANTUM + 0.5)
    for _, p in ipairs(list) do
        if p._kx == kx and p._ky == ky then
            -- Same spot: union the decor list; fill in a name/npcID if the
            -- earlier face lacked one.
            p.decorIDs[#p.decorIDs + 1] = decor_id
            if not p.name and name then p.name = name end
            if not p.npcID and npc_id then p.npcID = npc_id end
            return
        end
    end
    list[#list + 1] = {
        x = x, y = y, name = name, npcID = npc_id, faction = faction,
        decorIDs = { decor_id },
        _kx = kx, _ky = ky,   -- internal dedupe key; strip before returning
    }
end

function MapVendorIndex.BuildVendorMapIndex(items, opts)
    opts = opts or {}
    local zone_to_map = opts.zoneToMapID
    local want_faction = opts.faction
    local by_map = {}

    if type(items) ~= "table" then return by_map end

    for decor_id, it in pairs(items) do
        if type(it) == "table" then
            -- Primary vendor face. Not only sourceType "Vendor": Quest /
            -- Achievement / Prey items that unlock a purchase carry their
            -- VENDOR here too (vendorName + npcID + the vendor's own coords;
            -- the quest / achievement lives in separate fields) — ~436 items.
            -- Drop items are excluded: their npcID is the boss, not a seller.
            -- A Vendor item without vendorName falls back to sourceDetail.
            local vname = it.vendorName
            if (vname == nil or vname == "") and it.sourceType == "Vendor" then
                vname = it.sourceDetail
            end
            local has_name = vname ~= nil and vname ~= ""
            local is_seller = it.sourceType ~= "Drop"
                and (it.sourceType == "Vendor" or has_name)
            if is_seller and keep_faction(it.faction, want_faction) then
                local m, x, y = resolve(it.mapID, it.zone, it.npcX, it.npcY, zone_to_map)
                if m then
                    add_pin(by_map, m, x, y, has_name and vname or nil,
                        it.npcID, it.faction, decor_id)
                end
            end

            -- Faction-specific vendors (Alliance / Horde).
            local fv = it.factionVendors
            if type(fv) == "table" then
                for _, fac in ipairs({ "Alliance", "Horde" }) do
                    local e = fv[fac]
                    if type(e) == "table" and keep_faction(fac, want_faction) then
                        local m, x, y = resolve(e.mapID, e.zone, e.x, e.y, zone_to_map)
                        if m then
                            add_pin(by_map, m, x, y, e.name, e.npcID, fac, decor_id)
                        end
                    end
                end
            end

            -- Additional vendors (extra NPCs / zones selling the same item).
            local avs = it.additionalVendors
            if type(avs) == "table" then
                for _, av in ipairs(avs) do
                    if type(av) == "table" and keep_faction(av.faction, want_faction) then
                        local m, x, y = resolve(av.mapID, av.zone, av.x, av.y, zone_to_map)
                        if m then
                            add_pin(by_map, m, x, y, av.name, av.npcID, av.faction, decor_id)
                        end
                    end
                end
            end
        end
    end

    -- Strip internal dedupe keys before handing the index out.
    for _, list in pairs(by_map) do
        for _, p in ipairs(list) do
            p._kx, p._ky = nil, nil
        end
    end
    return by_map
end

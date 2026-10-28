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
--     decorIDs union every item sold there). Same-name vendors within
--     SAME_NAME_RADIUS on one map merge too (one NPC, two NPC IDs).
-------------------------------------------------------------------------------
local _, NS = ...

NS.MapVendorIndex = NS.MapVendorIndex or {}
local MapVendorIndex = NS.MapVendorIndex

-- Coordinate dedupe granularity: 0.1 map-percent (~same physical spot).
local COORD_QUANTUM = 10

-- Item-level `faction` is lowercase ("alliance" | "horde" | "neutral", see
-- NS.GetFactionBucket); vendor entries use "Alliance" / "Horde". Normalize
-- to "Alliance" / "Horde" / nil (nil = not faction-locked).
local function norm_faction(f)
    if type(f) ~= "string" then return nil end
    local l = f:lower()
    if l == "alliance" then return "Alliance" end
    if l == "horde" then return "Horde" end
    return nil
end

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

-- Same-name vendors closer than this (map percent) on one map are one NPC
-- listed under two NPC IDs (First Arcanist Thalyssra 97140 / 115736 in
-- Shal'Aran, ~0.9 apart): one pin, not two overlapping ones.
local SAME_NAME_RADIUS = 2.0

-- Add / merge one pinnable vendor face into the accumulator.
local function add_pin(by_map, map_id, x, y, name, npc_id, faction, decor_id)
    local list = by_map[map_id]
    if not list then list = {}; by_map[map_id] = list end
    local kx = math.floor(x * COORD_QUANTUM + 0.5)
    local ky = math.floor(y * COORD_QUANTUM + 0.5)
    for _, p in ipairs(list) do
        local same_spot = p._kx == kx and p._ky == ky
        local same_vendor = name ~= nil and p.name == name
            and math.abs(p.x - x) <= SAME_NAME_RADIUS
            and math.abs(p.y - y) <= SAME_NAME_RADIUS
        if same_spot or same_vendor then
            -- Union the decor list (an item can list both faces of one
            -- vendor); fill in a name/npcID if the earlier face lacked one.
            if not p._ids[decor_id] then
                p._ids[decor_id] = true
                p.decorIDs[#p.decorIDs + 1] = decor_id
            end
            if not p.name and name then p.name = name end
            if not p.npcID and npc_id then p.npcID = npc_id end
            -- A faction tag on only one face isn't a faction-only vendor.
            if p.faction ~= faction then p.faction = nil end
            return
        end
    end
    list[#list + 1] = {
        x = x, y = y, name = name, npcID = npc_id, faction = faction,
        decorIDs = { decor_id },
        -- internal dedupe state; stripped before returning
        _kx = kx, _ky = ky, _ids = { [decor_id] = true },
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
            local it_faction = norm_faction(it.faction)
            if is_seller and keep_faction(it_faction, want_faction) then
                local m, x, y = resolve(it.mapID, it.zone, it.npcX, it.npcY, zone_to_map)
                if m then
                    add_pin(by_map, m, x, y, has_name and vname or nil,
                        it.npcID, it_faction, decor_id)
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
                    local av_faction = type(av) == "table" and norm_faction(av.faction)
                    if type(av) == "table" and keep_faction(av_faction, want_faction) then
                        local m, x, y = resolve(av.mapID, av.zone, av.x, av.y, zone_to_map)
                        if m then
                            add_pin(by_map, m, x, y, av.name, av.npcID, av_faction, decor_id)
                        end
                    end
                end
            end
        end
    end

    -- Strip internal dedupe keys before handing the index out.
    for _, list in pairs(by_map) do
        for _, p in ipairs(list) do
            p._kx, p._ky, p._ids = nil, nil, nil
        end
    end
    return by_map
end

-------------------------------------------------------------------------------
-- PinsForMap(index, mapID, api, vec2) -> { pin, ... }
--
-- Pins to draw while viewing `mapID`: its own pins, plus the pins of its
-- DESCENDANT maps (city sub-maps like Thunder Totem inside Highmountain,
-- floors like Dazar'alor's) PROJECTED into `mapID`'s frame through world
-- coordinates — never copied across (coords are only valid on their own
-- map). Descendants whose points don't project (instanced class halls) keep
-- their pins to themselves; points landing outside [0,1] are dropped.
--
--   index : BuildVendorMapIndex output ({ [mapID] = { pin, ... } })
--   api   : C_Map, or a stub in tests, providing
--             GetMapChildrenInfo(mapID, nil, true) -> { { mapID = n }, ... }
--             GetWorldPosFromMapPos(mapID, vec)    -> continentID, worldVec
--             GetMapPosFromWorldPos(continentID, worldVec, overrideMapID)
--                                                  -> uiMapID, vec
--   vec2  : function(x, y) -> vector with :GetXY() (CreateVector2D in-game)
--
-- Returns NEW pin tables { x, y, name, npcID, faction, decorIDs, sourceMapID }
-- with x/y on the 0-100 scale of `mapID`. One vendor appears once: a vendor
-- present both on this map and on a descendant keeps its DIRECT position,
-- and different vendors landing on one spot (0.1% grid) merge; decorIDs
-- are unioned either way.
-------------------------------------------------------------------------------
local function copy_ids(src)
    local out = {}
    for i, v in ipairs(src or {}) do out[i] = v end
    return out
end

function MapVendorIndex.PinsForMap(index, mapID, api, vec2)
    local out, by_npc, by_key = {}, {}, {}
    if type(index) ~= "table" or mapID == nil then return out end

    local function merge_into(p, ids)
        local have = {}
        for _, d in ipairs(p.decorIDs) do have[d] = true end
        for _, d in ipairs(ids) do
            if not have[d] then
                p.decorIDs[#p.decorIDs + 1] = d
                have[d] = true
            end
        end
    end

    local function add(src, x, y, source_map)
        if src.npcID ~= nil and by_npc[src.npcID] then
            merge_into(by_npc[src.npcID], src.decorIDs)
            return
        end
        local key = math.floor(x * COORD_QUANTUM + 0.5) .. ":"
            .. math.floor(y * COORD_QUANTUM + 0.5)
        local hit = by_key[key]
        if hit then
            merge_into(hit, src.decorIDs)
            if src.npcID ~= nil and hit.npcID == nil then hit.npcID = src.npcID end
            return
        end
        local p = {
            x = x, y = y, name = src.name, npcID = src.npcID,
            faction = src.faction, decorIDs = copy_ids(src.decorIDs),
            sourceMapID = source_map,
        }
        out[#out + 1] = p
        by_key[key] = p
        if p.npcID ~= nil then by_npc[p.npcID] = p end
    end

    -- Direct pins first, so a vendor listed on both keeps its own position.
    for _, p in ipairs(index[mapID] or {}) do
        add(p, p.x, p.y, mapID)
    end

    if not (api and api.GetMapChildrenInfo and api.GetWorldPosFromMapPos
            and api.GetMapPosFromWorldPos and vec2) then
        return out
    end
    for _, child in ipairs(api.GetMapChildrenInfo(mapID, nil, true) or {}) do
        local cid = child and child.mapID
        local list = cid and cid ~= mapID and index[cid]
        if list then
            for _, p in ipairs(list) do
                local cont, world = api.GetWorldPosFromMapPos(cid, vec2(p.x / 100, p.y / 100))
                if cont and world then
                    local _, pos = api.GetMapPosFromWorldPos(cont, world, mapID)
                    if pos then
                        local px, py = pos:GetXY()
                        if px and py and px >= 0 and px <= 1 and py >= 0 and py <= 1 then
                            add(p, px * 100, py * 100, cid)
                        end
                    end
                end
            end
        end
    end
    return out
end

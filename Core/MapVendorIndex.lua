-------------------------------------------------------------------------------
-- HearthAndSeek: MapVendorIndex.lua
--
-- Pure aggregation layer behind the world-map vendor pins AND the catalog
-- detail panel's vendor dropdown: one rule (VendorsForItem) decides which of
-- an item's vendor faces are real sellers, which faction they're for, and
-- which ones are really the same seller. No WoW API calls — it takes the
-- Items table (and a zone->mapID resolver) as arguments so it can be
-- unit-tested under plain Lua, exactly like Core/BlueprintImport.
--
-- VendorsForItem(item, opts) -> { face, face, ... }
--   face = { name, npcID, x, y, zone, mapID, faction, kind, key }
--     kind = "primary" | "faction" | "additional"
--     mapID is nil when the face isn't pinnable (no coords, or no resolvable
--     map) — x/y/zone are still returned as-is for display.
--   opts = {
--     zoneToMapID = <table zoneName -> uiMapID>,  -- resolves a face's zone
--                                                    when it has no mapID
--     faction     = "Alliance" | "Horde" | nil,   -- keep this faction + neutral
--                                                    (nil = keep all)
--   }
--
-- BuildVendorMapIndex(items, opts) -> { [mapID] = { pin, pin, ... }, ... }
--   pin = { x, y, name, npcID, faction, decorIDs = { decorID, ... } }
--   opts: same shape as above. Built from VendorsForItem's pinnable faces,
--   accumulated across every item and deduped again ACROSS items (so one
--   vendor selling 50 items is one pin, not 50).
--
-- Rules (VendorsForItem, inherited by BuildVendorMapIndex):
--   * A face is pinnable only if it has BOTH coords and a resolvable mapID.
--     Coordless vendors (rotating neighborhood/garrison vendors) are never
--     pinned — they can't be placed on the map — but are still returned (the
--     detail panel shows coordless vendors as plain text).
--   * Every vendor face of an item is considered: the primary vendor, each
--     factionVendors entry, and every additionalVendors entry.
--   * The primary face counts for ANY item that names a seller — not just
--     sourceType "Vendor". Quest / Achievement / Prey items whose purchase is
--     unlocked by a quest or achievement carry that vendor (and its coords) in
--     their primary fields. Drop and Treasure items never count: a Drop's
--     npcID is the boss, and a Treasure's vendorName (when it has one, e.g. an
--     NPC that also happens to guard a treasure) isn't who sells the item —
--     it's flavor text on the treasure, with the TREASURE's coords, not a
--     shop. An item with only a quest giver (no vendorName) is not a seller.
--   * Faces are deduped per item by rounded coordinate (a single NPC under
--     two NPC IDs, or listed under both factionVendors and additionalVendors,
--     collapses to one face) or by same name within SAME_NAME_RADIUS on the
--     SAME map (First Arcanist Thalyssra, npcID 97140 / 115736). The same
--     NPC on a DIFFERENT map (Zuronar: Naigtal 2600 / Val 2599) stays
--     separate. A primary with no npcID and no coords is a placeholder label
--     (e.g. "World Vendors") and is dropped once a real seller is also
--     listed.
--   * BuildVendorMapIndex dedupes AGAIN across items on one map (a single NPC
--     selling many items, or listed under duplicate NPC IDs, collapses to
--     one pin whose decorIDs union every item sold there).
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

-- Resolve a mapID from an explicit one or (as a fallback) a zone name, via
-- the optional zoneToMapID resolver. Coordinate presence is checked
-- separately by callers -- a face can have a real mapID but, for display
-- purposes, still be worth returning without being pinnable.
local function resolve_map(map_id, zone, zone_to_map)
    if map_id ~= nil then return map_id end
    if zone and zone_to_map then return zone_to_map[zone] end
    return nil
end

-- Same-name vendors closer than this (map percent) on one map are one NPC
-- listed under two NPC IDs (First Arcanist Thalyssra 97140 / 115736 in
-- Shal'Aran, ~0.9 apart): one pin, not two overlapping ones.
local SAME_NAME_RADIUS = 2.0

--- Identity of one vendor LOCATION, shared by VendorsForItem's per-face
--- `key` and the detail panel's persisted dropdown selection (so picking a
--- vendor survives a re-render of the same item). The same NPC can sell in
--- two zones (Zuronar: Naigtal and Val, one NPC ID), so the NPC ID alone
--- isn't one; an entry without an NPC ID falls back to its name.
function MapVendorIndex.VendorKey(npcID, name, mapID, zone)
    return tostring(npcID or name or "?") .. "@" .. tostring(mapID or zone or "")
end
local vendor_key = MapVendorIndex.VendorKey

-- Raw primary-vendor-face extraction, shared by VendorsForItem. Not only
-- sourceType "Vendor": Quest / Achievement / Prey items that unlock a
-- purchase carry their VENDOR here too (vendorName + npcID + the vendor's
-- own coords; the quest / achievement lives in separate fields) — ~436
-- items. Drop and Treasure items are excluded: a Drop's npcID is the boss,
-- and a Treasure's vendorName (when it has one) isn't a seller — see the
-- module header. A Vendor item without vendorName falls back to
-- sourceDetail. Returns nil when the item has no sellable primary face.
local function primary_face(it)
    local vname = it.vendorName
    if (vname == nil or vname == "") and it.sourceType == "Vendor" then
        vname = it.sourceDetail
    end
    local has_name = vname ~= nil and vname ~= ""
    local is_seller = it.sourceType ~= "Drop" and it.sourceType ~= "Treasure"
        and (it.sourceType == "Vendor" or has_name)
    if not is_seller then return nil end
    return {
        kind = "primary", name = has_name and vname or nil, npcID = it.npcID,
        x = it.npcX, y = it.npcY, zone = it.zone, mapID = it.mapID,
        faction = norm_faction(it.faction),
    }
end

--- VendorsForItem(item, opts) -> { face, face, ... }, primary first, then
--- factionVendors (Alliance, Horde), then additionalVendors in order. See
--- the module header for the full rule set (faction filter, Drop/Treasure
--- exclusion, dedupe, placeholder-primary drop). Used by both
--- BuildVendorMapIndex (the world map) and the catalog detail panel's
--- vendor dropdown, so they always agree on what counts as "a vendor".
--- @param item table  One catalog item (has vendorName/npcID/npcX/npcY/
---   zone/mapID/factionVendors/additionalVendors/sourceType/faction)
--- @param opts table|nil  { faction = "Alliance"|"Horde"|nil, zoneToMapID }
--- @return table faces  Array of { name, npcID, x, y, zone, mapID, faction,
---   kind = "primary"|"faction"|"additional", key }. `mapID` is nil when the
---   face isn't pinnable; x/y/zone are still returned for display.
function MapVendorIndex.VendorsForItem(item, opts)
    opts = opts or {}
    local want_faction = opts.faction
    local zone_to_map = opts.zoneToMapID
    local faces = {}
    if type(item) ~= "table" then return faces end

    -- Add one face, merging it into an existing face of THIS item at the
    -- same spot (0.1 quantum) or same name within SAME_NAME_RADIUS on the
    -- SAME map. A coordless face never merges (there's no spot to compare);
    -- the same vendor repeated on a DIFFERENT map stays separate. `mapID`
    -- is kept whenever it resolves, even without coords: the detail panel's
    -- zone-click navigation uses a face's mapID directly, with no coords
    -- involved at all -- only the caller deciding what's PINNABLE (mapID
    -- AND x AND y; see BuildVendorMapIndex) needs to care about coords too.
    local function push(kind, name, npc_id, x, y, zone, map_id, faction)
        if not keep_faction(faction, want_faction) then return end
        local key = vendor_key(npc_id, name, map_id, zone)
        local face = {
            kind = kind, name = (name ~= nil and name ~= "") and name or nil,
            npcID = npc_id, x = x, y = y, zone = zone,
            mapID = resolve_map(map_id, zone, zone_to_map),
            faction = faction, key = key,
        }

        if face.mapID and face.x and face.y then
            for _, existing in ipairs(faces) do
                if existing.mapID == face.mapID then
                    local same_spot = existing.x and existing.y
                        and math.floor(existing.x * COORD_QUANTUM + 0.5)
                            == math.floor(face.x * COORD_QUANTUM + 0.5)
                        and math.floor(existing.y * COORD_QUANTUM + 0.5)
                            == math.floor(face.y * COORD_QUANTUM + 0.5)
                    local same_name = face.name ~= nil and existing.name == face.name
                        and existing.x and existing.y
                        and math.abs(existing.x - face.x) <= SAME_NAME_RADIUS
                        and math.abs(existing.y - face.y) <= SAME_NAME_RADIUS
                    if same_spot or same_name then
                        if not existing.name and face.name then existing.name = face.name end
                        if not existing.npcID and face.npcID then existing.npcID = face.npcID end
                        return
                    end
                end
            end
        end
        faces[#faces + 1] = face
    end

    local pf = primary_face(item)
    if pf then
        push(pf.kind, pf.name, pf.npcID, pf.x, pf.y, pf.zone, pf.mapID, pf.faction)
    end

    -- Faction-specific vendors (Alliance / Horde).
    local fv = item.factionVendors
    if type(fv) == "table" then
        for _, fac in ipairs({ "Alliance", "Horde" }) do
            local e = fv[fac]
            if type(e) == "table" then
                push("faction", e.name, e.npcID, e.x, e.y, e.zone, e.mapID, fac)
            end
        end
    end

    -- Additional vendors (extra NPCs / zones selling the same item).
    local avs = item.additionalVendors
    if type(avs) == "table" then
        for _, av in ipairs(avs) do
            if type(av) == "table" then
                push("additional", av.name, av.npcID, av.x, av.y, av.zone,
                    av.mapID, norm_faction(av.faction))
            end
        end
    end

    -- A primary with no NPC and no coords is a placeholder label (e.g.
    -- "World Vendors" on profession shop signs), not a real seller: drop it
    -- once a real seller is also listed.
    if faces[1] and faces[1].kind == "primary" and not faces[1].npcID
            and not faces[1].x and #faces >= 2 then
        table.remove(faces, 1)
    end

    return faces
end

--- DetailVendors(item, opts) -> faces for the catalog detail panel's vendor
--- list / dropdown (face 1 = the default "Purchase from" vendor).
--- The detail panel has ALREADY copied the player's factionVendors entry
--- into the item's primary fields (ResolveFactionVendor) before calling
--- this, which is why it can't use VendorsForItem as-is:
---   * the primary comes from the item's primary fields as they are now --
---     never faction-filtered (the item-level tag describes the item, not
---     this resolved vendor);
---   * "faction" faces are left out: the player's one IS the primary, and
---     the other faction's is shown on its own line (opts.excludeKey);
---   * other sellers are VendorsForItem's "additional" faces (faction-
---     filtered, merged), minus any that are the primary again (same key,
---     same spot, or same name within SAME_NAME_RADIUS on the same map --
---     coordless neighborhood vendors only match by key) or opts.excludeKey;
---   * a placeholder primary (no NPC, no coords, e.g. "World Vendors") is
---     dropped when a real seller remains.
--- @param item table  The (faction-resolved) catalog item
--- @param opts table|nil  { faction, zoneToMapID, primaryName, excludeKey }
---   primaryName: the panel's display name for the primary (its own
---   fallbacks); excludeKey: VendorKey of the opposite-faction vendor line.
--- @return table faces  Same shape as VendorsForItem's.
function MapVendorIndex.DetailVendors(item, opts)
    opts = opts or {}
    local out = {}
    if type(item) ~= "table" then return out end

    local pname = opts.primaryName or item.vendorName
    local primary = {
        kind = "primary", name = pname, npcID = item.npcID,
        x = item.npcX, y = item.npcY, zone = item.zone,
        mapID = resolve_map(item.mapID, item.zone, opts.zoneToMapID),
        faction = norm_faction(item.faction),
        key = vendor_key(item.npcID, pname, item.mapID, item.zone),
    }
    out[1] = primary

    local function same_vendor(a, b)
        if a.key == b.key then return true end
        if not (a.mapID and a.mapID == b.mapID and a.x and a.y and b.x and b.y) then
            return false
        end
        if math.floor(a.x * COORD_QUANTUM + 0.5) == math.floor(b.x * COORD_QUANTUM + 0.5)
                and math.floor(a.y * COORD_QUANTUM + 0.5) == math.floor(b.y * COORD_QUANTUM + 0.5) then
            return true
        end
        return a.name ~= nil and a.name == b.name
            and math.abs(a.x - b.x) <= SAME_NAME_RADIUS
            and math.abs(a.y - b.y) <= SAME_NAME_RADIUS
    end

    for _, f in ipairs(MapVendorIndex.VendorsForItem(item, opts)) do
        if f.kind == "additional" and f.name and f.key ~= opts.excludeKey then
            local dup = false
            for _, e in ipairs(out) do
                if same_vendor(e, f) then dup = true break end
            end
            if not dup then out[#out + 1] = f end
        end
    end

    if #out >= 2 and not primary.npcID and not primary.x then
        table.remove(out, 1)
    end
    return out
end

-- Add / merge one pinnable vendor face into the cross-item accumulator.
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
    local by_map = {}
    if type(items) ~= "table" then return by_map end

    for decor_id, it in pairs(items) do
        if type(it) == "table" then
            for _, face in ipairs(MapVendorIndex.VendorsForItem(it, opts)) do
                if face.mapID and face.x and face.y then
                    add_pin(by_map, face.mapID, face.x, face.y, face.name,
                        face.npcID, face.faction, decor_id)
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

--- Pick which vendor should be selected by default when a multi-vendor
--- dropdown item is first shown: the vendor at the player's current map,
--- else one whose mapID is that map's direct parent, else one whose own
--- parent map is the player's map, else the first vendor in the list (the
--- primary face, unless VendorsForItem dropped a placeholder primary).
--- @param vendors table  Array of vendor descriptors ({mapID, ...})
--- @param playerMapID number|nil  C_Map.GetBestMapForUnit("player")
--- @param api table|nil  C_Map, or a stub providing GetMapInfo(mapID) ->
---   { parentMapID = ... }
--- @return number index into `vendors`
function MapVendorIndex.ChooseDefaultVendor(vendors, playerMapID, api)
    if type(vendors) ~= "table" or not vendors[1] then return 1 end
    if not playerMapID then return 1 end

    for i, v in ipairs(vendors) do
        if v.mapID == playerMapID then return i end
    end

    local playerInfo = api and api.GetMapInfo and api.GetMapInfo(playerMapID)
    local playerParentID = playerInfo and playerInfo.parentMapID or nil
    for i, v in ipairs(vendors) do
        if v.mapID and v.mapID == playerParentID then return i end
    end

    if api and api.GetMapInfo then
        for i, v in ipairs(vendors) do
            if v.mapID then
                local vInfo = api.GetMapInfo(v.mapID)
                if vInfo and vInfo.parentMapID == playerMapID then return i end
            end
        end
    end

    return 1
end

--- CardItems(decorIDs, items, isCollected, opts) -> summary for the map
--- hover card: which of a pin's decor items are missing vs. already
--- collected, sorted and capped for display.
--- @param decorIDs table  Array of decorID (pin.decorIDs)
--- @param items table  Catalog items, keyed by decorID (NS.CatalogData.Items)
--- @param isCollected function|nil  isCollected(decorID) -> bool (default:
---   treat everything as missing)
--- @param opts table|nil  { missingOnly = bool, max = number }
--- @return table { list = { {item=, decorID=, collected=}, ... } (missing
---   first, then collected, alphabetical by item.name within each; collected
---   entries are left out entirely when missingOnly), total = #decorIDs that
---   resolve to a known item, missing = count missing, hidden = count left
---   off `list` because of `max` }
function MapVendorIndex.CardItems(decorIDs, items, isCollected, opts)
    opts = opts or {}
    local missing_only = opts.missingOnly
    local max = opts.max
    local out = { list = {}, total = 0, missing = 0, hidden = 0 }
    if type(decorIDs) ~= "table" or type(items) ~= "table" then return out end

    local missing_list, collected_list = {}, {}
    for _, decor_id in ipairs(decorIDs) do
        local it = items[decor_id]
        if it ~= nil then
            out.total = out.total + 1
            local collected = isCollected and isCollected(decor_id) or false
            local entry = { item = it, decorID = decor_id, collected = collected }
            if collected then
                if not missing_only then
                    collected_list[#collected_list + 1] = entry
                end
            else
                out.missing = out.missing + 1
                missing_list[#missing_list + 1] = entry
            end
        end
    end

    local function by_name(a, b)
        return (a.item.name or "") < (b.item.name or "")
    end
    table.sort(missing_list, by_name)
    table.sort(collected_list, by_name)

    local list = out.list
    for _, e in ipairs(missing_list) do list[#list + 1] = e end
    for _, e in ipairs(collected_list) do list[#list + 1] = e end

    if max and max > 0 and #list > max then
        out.hidden = #list - max
        for i = #list, max + 1, -1 do list[i] = nil end
    end

    return out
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
-- are unioned either way. Two DIRECT pins of the same npcID (two separate
-- spots BuildVendorMapIndex kept apart, e.g. a stray second location in the
-- data, as Morta Gage 252873 had before her CatalogFixups correction)
-- stay separate too — the npcID shortcut below only absorbs a PROJECTED
-- descendant pin into a vendor already on this map, never one direct pin
-- into another.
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

    -- is_direct: a pin straight from this map's own list. Only a non-direct
    -- (projected descendant) pin may be absorbed by npcID into a vendor
    -- that's already in `out` — direct-vs-direct never merges that way, so
    -- two genuinely separate spots for one NPC (see above) both survive.
    local function add(src, x, y, source_map, is_direct)
        if not is_direct and src.npcID ~= nil and by_npc[src.npcID] then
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
        if p.npcID ~= nil and not by_npc[p.npcID] then by_npc[p.npcID] = p end
    end

    -- Direct pins first, so a vendor listed on both keeps its own position.
    for _, p in ipairs(index[mapID] or {}) do
        add(p, p.x, p.y, mapID, true)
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
                            add(p, px * 100, py * 100, cid, false)
                        end
                    end
                end
            end
        end
    end
    return out
end

"""Unit tests for Core/MapVendorIndex.lua — the pure per-map vendor
aggregation behind the world-map vendor pins feature.

Runs the shipping Lua under lupa (the module has no WoW API calls).

Run:  pytest Tests/test_map_vendor_index.py -q
"""
import os
import pytest

lupa = pytest.importorskip("lupa")
from lupa import LuaRuntime

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


@pytest.fixture
def env():
    lua = LuaRuntime(unpack_returned_tuples=True)
    ns = lua.table()
    with open(os.path.join(REPO, "Core", "MapVendorIndex.lua"), encoding="utf-8") as fh:
        src = fh.read()
    lua.eval("function(s,n) return assert((loadstring or load)(s,n)) end")(
        src, "@MapVendorIndex.lua")("HearthAndSeek", ns)

    class E:
        pass
    e = E()
    e.lua = lua
    e.MVI = ns.MapVendorIndex
    e.L = lua.eval
    return e


def pins_for(index, map_id):
    """Sorted list of plain-dict pins for a map (order-independent asserts)."""
    lst = index[map_id]
    out = []
    if lst is None:
        return out
    for i in range(1, len(lst) + 1):
        p = lst[i]
        decor = [p.decorIDs[j] for j in range(1, len(p.decorIDs) + 1)]
        out.append({
            "x": p.x, "y": p.y, "name": p.name, "npcID": p.npcID,
            "faction": p.faction, "decorIDs": sorted(decor),
        })
    return sorted(out, key=lambda d: (d["x"], d["y"], d["npcID"] or 0))


def build(env, items_lua, **opts):
    opts_tbl = env.L("{}")
    if "zoneToMapID" in opts:
        opts_tbl.zoneToMapID = opts["zoneToMapID"]
    if "faction" in opts:
        opts_tbl.faction = opts["faction"]
    return env.MVI.BuildVendorMapIndex(env.L(items_lua), opts_tbl)


class TestBasics:
    def test_primary_vendor_pinned(self, env):
        idx = build(env, """{
            [1] = { sourceType="Vendor", vendorName="Ana", npcID=10,
                    mapID=680, npcX=53.6, npcY=54.4 },
        }""")
        pins = pins_for(idx, 680)
        assert len(pins) == 1
        assert pins[0]["name"] == "Ana" and pins[0]["npcID"] == 10
        assert pins[0]["decorIDs"] == [1]

    def test_coordless_vendor_skipped(self, env):
        idx = build(env, """{
            [1] = { sourceType="Vendor", vendorName="Rotating", mapID=590 },
        }""")
        assert idx[590] is None  # no coords -> not pinnable

    def test_zone_resolved_via_zonetomap(self, env):
        z2m = env.L("{ Naigtal = 2600 }")
        idx = build(env, """{
            [1] = { sourceType="Vendor", vendorName="Z", npcID=5,
                    zone="Naigtal", npcX=48, npcY=83 },
        }""", zoneToMapID=z2m)
        assert pins_for(idx, 2600)[0]["npcID"] == 5

    def test_unresolvable_zone_skipped(self, env):
        idx = build(env, """{
            [1] = { sourceType="Vendor", vendorName="Z", npcID=5,
                    zone="Nowhere", npcX=48, npcY=83 },
        }""", zoneToMapID=env.L("{}"))
        # no mapID and zone not in resolver -> nothing pinned anywhere
        assert env.L("function(t) local n=0 for _ in pairs(t) do n=n+1 end return n end")(idx) == 0

    def test_non_vendor_ignored(self, env):
        idx = build(env, """{
            [1] = { sourceType="Drop", vendorName="Boss", mapID=680, npcX=1, npcY=2 },
        }""")
        assert idx[680] is None


class TestUnlockVendors:
    """Quest / Achievement / Prey items that unlock a vendor purchase carry the
    vendor in their primary fields — they must pin; quest givers must not."""

    def test_quest_item_with_vendor_pinned(self, env):
        idx = build(env, """{
            [1] = { sourceType="Quest", vendorName="Trader Caerel", npcID=85950,
                    mapID=622, npcX=41.2, npcY=60.6, questID=34792 },
        }""")
        pins = pins_for(idx, 622)
        assert len(pins) == 1 and pins[0]["name"] == "Trader Caerel"

    def test_achievement_and_prey_items_with_vendor_pinned(self, env):
        idx = build(env, """{
            [1] = { sourceType="Achievement", vendorName="Silvrath", npcID=253067,
                    mapID=2112, npcX=71.4, npcY=49.4 },
            [2] = { sourceType="Prey", vendorName="Construct Ali'a", npcID=258181,
                    mapID=2393, npcX=55.8, npcY=65.8 },
        }""")
        assert pins_for(idx, 2112)[0]["npcID"] == 253067
        assert pins_for(idx, 2393)[0]["npcID"] == 258181

    def test_quest_giver_without_vendor_not_pinned(self, env):
        # A quest item with only its quest giver's location is NOT a seller.
        idx = build(env, """{
            [1] = { sourceType="Quest", npcID=1234, mapID=680, npcX=10, npcY=20, questID=9 },
        }""")
        assert idx[680] is None

    def test_drop_with_vendor_name_still_not_pinned(self, env):
        idx = build(env, """{
            [1] = { sourceType="Drop", vendorName="Boss", npcID=77120,
                    mapID=618, npcX=5, npcY=5 },
        }""")
        assert idx[618] is None

    def test_vendor_item_without_name_falls_back_to_sourcedetail(self, env):
        idx = build(env, """{
            [1] = { sourceType="Vendor", sourceDetail="Morta Gage", npcID=252873,
                    mapID=2395, npcX=42.8, npcY=52.8 },
        }""")
        assert pins_for(idx, 2395)[0]["name"] == "Morta Gage"


class TestDedupe:
    def test_same_spot_unions_decorids(self, env):
        idx = build(env, """{
            [1] = { sourceType="Vendor", vendorName="Ana", npcID=10, mapID=680, npcX=53.6, npcY=54.4 },
            [2] = { sourceType="Vendor", vendorName="Ana", npcID=10, mapID=680, npcX=53.61, npcY=54.44 },
        }""")
        pins = pins_for(idx, 680)
        assert len(pins) == 1                       # merged
        assert pins[0]["decorIDs"] == [1, 2]        # both items

    def test_duplicate_npcids_same_coords_merge(self, env):
        # Thalyssra case: two npcIDs at one spot -> one pin.
        idx = build(env, """{
            [1] = { sourceType="Vendor", vendorName="Thalyssra", npcID=97140, mapID=680, npcX=44, npcY=62 },
            [2] = { sourceType="Vendor", vendorName="Thalyssra", npcID=115736, mapID=680, npcX=44, npcY=62 },
        }""")
        pins = pins_for(idx, 680)
        assert len(pins) == 1 and pins[0]["decorIDs"] == [1, 2]

    def test_same_name_nearby_merges(self, env):
        # One NPC under two NPC IDs ~1% apart (First Arcanist Thalyssra
        # 97140 neutral / 115736 tagged Alliance): one pin, items unioned
        # without duplicates, no faction label.
        idx = build(env, """{
            [1] = { sourceType="Vendor", vendorName="Thal", npcID=97140, mapID=680,
                    npcX=37.1, npcY=46.5, faction="neutral",
                    additionalVendors = {
                        { name="Thal", npcID=115736, mapID=680, x=36.5, y=45.8, faction="Alliance" },
                    } },
            [2] = { sourceType="Vendor", vendorName="Thal", npcID=115736, mapID=680,
                    npcX=36.5, npcY=45.8, faction="Alliance" },
        }""", faction="Alliance")
        pins = pins_for(idx, 680)
        assert len(pins) == 1
        assert pins[0]["decorIDs"] == [1, 2]
        assert pins[0]["faction"] is None

    def test_same_name_far_apart_stays_separate(self, env):
        idx = build(env, """{
            [1] = { sourceType="Vendor", vendorName="Thal", npcID=1, mapID=680, npcX=10, npcY=10 },
            [2] = { sourceType="Vendor", vendorName="Thal", npcID=2, mapID=680, npcX=40, npcY=40 },
        }""")
        assert len(pins_for(idx, 680)) == 2

    def test_different_names_nearby_stay_separate(self, env):
        idx = build(env, """{
            [1] = { sourceType="Vendor", vendorName="Ana", npcID=1, mapID=680, npcX=10, npcY=10 },
            [2] = { sourceType="Vendor", vendorName="Bo",  npcID=2, mapID=680, npcX=10.5, npcY=10.5 },
        }""")
        assert len(pins_for(idx, 680)) == 2

    def test_distinct_spots_stay_separate(self, env):
        idx = build(env, """{
            [1] = { sourceType="Vendor", vendorName="A", npcID=1, mapID=680, npcX=10, npcY=10 },
            [2] = { sourceType="Vendor", vendorName="B", npcID=2, mapID=680, npcX=80, npcY=80 },
        }""")
        assert len(pins_for(idx, 680)) == 2


class TestFactionAndSources:
    def test_faction_vendors_split(self, env):
        idx = build(env, """{
            [1] = { sourceType="Vendor", factionVendors = {
                Alliance = { name="Perry", npcID=100, mapID=2352, x=53.8, y=41.6 },
                Horde    = { name="Agra",  npcID=101, mapID=2351, x=53.6, y=54.4 },
            } },
        }""")
        assert pins_for(idx, 2352)[0]["name"] == "Perry"
        assert pins_for(idx, 2351)[0]["name"] == "Agra"

    def test_faction_filter_keeps_neutral_plus_match(self, env):
        idx = build(env, """{
            [1] = { sourceType="Vendor", vendorName="Neutral", npcID=1, mapID=680, npcX=5, npcY=5 },
            [2] = { sourceType="Vendor", faction="Horde", vendorName="H", npcID=2, mapID=680, npcX=6, npcY=6 },
            [3] = { sourceType="Vendor", faction="Alliance", vendorName="A", npcID=3, mapID=680, npcX=7, npcY=7 },
        }""", faction="Horde")
        names = sorted(p["name"] for p in pins_for(idx, 680))
        assert names == ["H", "Neutral"]   # Alliance filtered out

    def test_item_level_lowercase_factions(self, env):
        # Item-level `faction` is lowercase in the shipped data
        # ("alliance" | "horde" | "neutral"); "neutral" is not faction-locked.
        # Comparing it raw against "Alliance"/"Horde" dropped ~1,400 items'
        # vendors from the in-game (faction-filtered) index.
        idx = build(env, """{
            [1] = { sourceType="Vendor", faction="neutral", vendorName="N", npcID=1, mapID=680, npcX=5, npcY=5 },
            [2] = { sourceType="Vendor", faction="horde", vendorName="H", npcID=2, mapID=680, npcX=6, npcY=6 },
            [3] = { sourceType="Vendor", faction="alliance", vendorName="A", npcID=3, mapID=680, npcX=7, npcY=7 },
        }""", faction="Alliance")
        pins = {p["name"]: p for p in pins_for(idx, 680)}
        assert sorted(pins) == ["A", "N"]
        assert pins["A"]["faction"] == "Alliance"   # normalized for display
        assert pins["N"]["faction"] is None

    def test_faction_filter_on_factionvendors(self, env):
        idx = build(env, """{
            [1] = { sourceType="Vendor", factionVendors = {
                Alliance = { name="Perry", npcID=100, mapID=2352, x=1, y=1 },
                Horde    = { name="Agra",  npcID=101, mapID=2351, x=2, y=2 },
            } },
        }""", faction="Alliance")
        assert pins_for(idx, 2352)[0]["name"] == "Perry"
        assert idx[2351] is None            # Horde face filtered out

    def test_additional_vendors_pinned(self, env):
        idx = build(env, """{
            [1] = { sourceType="Vendor", vendorName="Main", npcID=1, mapID=2600, npcX=48, npcY=83,
                    additionalVendors = {
                        { name="Alt", npcID=2, mapID=2599, x=63.5, y=20.9 },
                    } },
        }""")
        assert pins_for(idx, 2600)[0]["npcID"] == 1
        assert pins_for(idx, 2599)[0]["npcID"] == 2

    def test_no_internal_keys_leak(self, env):
        idx = build(env, """{
            [1] = { sourceType="Vendor", vendorName="Ana", npcID=10, mapID=680, npcX=1, npcY=2 },
        }""")
        p = idx[680][1]
        assert p._kx is None and p._ky is None   # stripped before return


class TestTreasureVendors:
    """Treasure items carry a vendorName + the TREASURE's own coords (not a
    seller's) in their primary fields -- excluded like Drop. Real example:
    decorID 1173 "Gemmed Eversong Lantern" (sourceDetail "Triple-Locked
    Safebox") carries vendorName "Sathren Azuredawn" and the safebox's own
    coords on its primary fields, with the real seller only in
    additionalVendors."""

    def test_treasure_primary_not_pinned(self, env):
        idx = build(env, """{
            [1] = { sourceType="Treasure", vendorName="Sathren Azuredawn",
                    mapID=2395, npcX=38.9, npcY=76.1 },
        }""")
        assert idx[2395] is None

    def test_treasure_additional_vendor_still_pinned(self, env):
        idx = build(env, """{
            [1] = { sourceType="Treasure", vendorName="Sathren Azuredawn",
                    mapID=2395, npcX=38.9, npcY=76.1,
                    additionalVendors = {
                        { name="Sathren Azuredawn", npcID=259864, x=3.1, y=18.7,
                          zone="Zul'Aman", mapID=2437 },
                    } },
        }""")
        assert idx[2395] is None   # the treasure's own spot never pins
        pins = pins_for(idx, 2437)
        assert len(pins) == 1 and pins[0]["npcID"] == 259864

    def test_treasure_faction_vendor_still_pinned(self, env):
        idx = build(env, """{
            [1] = { sourceType="Treasure", vendorName="Firetender Zab'ni",
                    mapID=2512, npcX=58.4, npcY=46,
                    factionVendors = {
                        Alliance = { name="Firetender Zab'ni", npcID=1, mapID=2512, x=70, y=70 },
                    } },
        }""")
        pins = pins_for(idx, 2512)
        assert len(pins) == 1
        assert pins[0]["npcID"] == 1 and pins[0]["x"] == 70


def vendors_for(env, item_lua, **opts):
    opts_tbl = env.L("{}")
    if "zoneToMapID" in opts:
        opts_tbl.zoneToMapID = opts["zoneToMapID"]
    if "faction" in opts:
        opts_tbl.faction = opts["faction"]
    faces = env.MVI.VendorsForItem(env.L(item_lua), opts_tbl)
    out = []
    for i in range(1, len(faces) + 1):
        f = faces[i]
        out.append({
            "name": f.name, "npcID": f.npcID, "x": f.x, "y": f.y,
            "zone": f.zone, "mapID": f.mapID, "faction": f.faction,
            "kind": f.kind, "key": f.key,
        })
    return out


class TestVendorsForItem:
    """MapVendorIndex.VendorsForItem: the ONE vendor-face rule shared by the
    world-map pins (BuildVendorMapIndex) and the catalog detail panel's
    vendor dropdown."""

    def test_order_primary_faction_additional(self, env):
        faces = vendors_for(env, """{
            sourceType="Vendor", vendorName="Prime", npcID=1, mapID=1, npcX=1, npcY=1,
            factionVendors = {
                Alliance = { name="Ally", npcID=2, mapID=2, x=2, y=2 },
                Horde    = { name="Hord", npcID=3, mapID=3, x=3, y=3 },
            },
            additionalVendors = {
                { name="Extra", npcID=4, mapID=4, x=4, y=4 },
            },
        }""")
        assert [f["kind"] for f in faces] == ["primary", "faction", "faction", "additional"]
        assert [f["name"] for f in faces] == ["Prime", "Ally", "Hord", "Extra"]

    def test_drop_excluded(self, env):
        faces = vendors_for(env, """{
            sourceType="Drop", vendorName="Boss", npcID=1, mapID=1, npcX=1, npcY=1,
        }""")
        assert faces == []

    def test_treasure_primary_excluded(self, env):
        faces = vendors_for(env, """{
            sourceType="Treasure", vendorName="Sathren", mapID=2395, npcX=38.9, npcY=76.1,
        }""")
        assert faces == []

    def test_treasure_additional_vendor_kept(self, env):
        faces = vendors_for(env, """{
            sourceType="Treasure", vendorName="Sathren", mapID=2395, npcX=38.9, npcY=76.1,
            additionalVendors = {
                { name="Sathren", npcID=259864, x=3.1, y=18.7, zone="Zul'Aman", mapID=2437 },
            },
        }""")
        assert len(faces) == 1
        assert faces[0]["kind"] == "additional" and faces[0]["npcID"] == 259864

    def test_faction_filter(self, env):
        faces = vendors_for(env, """{
            sourceType="Vendor",
            factionVendors = {
                Alliance = { name="Ally", npcID=2, mapID=2, x=2, y=2 },
                Horde    = { name="Hord", npcID=3, mapID=3, x=3, y=3 },
            },
        }""", faction="Alliance")
        assert len(faces) == 1 and faces[0]["name"] == "Ally"

    def test_thalyssra_merges_to_one_face(self, env):
        # npcID 97140 (primary, neutral) + 115736 (additionalVendors,
        # Alliance) ~0.7 map-percent apart -- one seller, not two.
        faces = vendors_for(env, """{
            sourceType="Vendor", vendorName="First Arcanist Thalyssra", npcID=97140,
            mapID=680, npcX=37.1, npcY=46.5, faction="neutral",
            additionalVendors = {
                { name="First Arcanist Thalyssra", npcID=115736, x=36.5, y=45.8,
                  zone="Suramar", mapID=680, faction="Alliance" },
            },
        }""", faction="Alliance")
        assert len(faces) == 1
        assert faces[0]["npcID"] == 97140   # earlier (primary) face wins

    def test_same_npc_different_map_stays_separate(self, env):
        # Zuronar sells under one NPC ID in two zones/maps -- a second
        # location, not a duplicate.
        faces = vendors_for(env, """{
            sourceType="Vendor", vendorName="Zuronar", npcID=1, mapID=2600, npcX=48, npcY=83,
            additionalVendors = {
                { name="Zuronar", npcID=1, x=10, y=10, zone="Val", mapID=2599 },
            },
        }""")
        assert len(faces) == 2
        assert {f["mapID"] for f in faces} == {2600, 2599}

    def test_coordless_face_returned_but_unpinnable(self, env):
        faces = vendors_for(env, """{
            sourceType="Vendor", vendorName="World Vendors",
        }""")
        assert len(faces) == 1
        assert faces[0]["mapID"] is None and faces[0]["name"] == "World Vendors"

    def test_mapid_kept_even_without_coords(self, env):
        # A known mapID without coords is still useful: the detail panel's
        # zone-click navigation opens by mapID directly, no coords needed
        # (only PINNING -- mapID AND x AND y -- requires all three; see
        # BuildVendorMapIndex). Real example: decorID 8236 "Razorwind
        # Cooking Grill", whose primary fields carry only zone/mapID
        # (its sellers are faction-specific, in factionVendors).
        faces = vendors_for(env, """{
            sourceType="Vendor", sourceDetail="\\"Len\\" Splinthoof",
            zone="Razorwind Shores", mapID=2351,
        }""")
        assert len(faces) == 1
        assert faces[0]["mapID"] == 2351 and faces[0]["x"] is None

    def test_placeholder_primary_dropped_when_real_seller_exists(self, env):
        faces = vendors_for(env, """{
            sourceType="Vendor", vendorName="World Vendors",
            additionalVendors = {
                { name="Real Seller", npcID=5, x=5, y=5, zone="Z", mapID=5 },
            },
        }""")
        assert len(faces) == 1 and faces[0]["name"] == "Real Seller"

    def test_placeholder_primary_kept_when_sole_face(self, env):
        faces = vendors_for(env, """{
            sourceType="Vendor", vendorName="World Vendors",
        }""")
        assert len(faces) == 1 and faces[0]["name"] == "World Vendors"

    def test_key_matches_npcid_and_mapid(self, env):
        faces = vendors_for(env, """{
            sourceType="Vendor", vendorName="Ana", npcID=10, mapID=680, npcX=1, npcY=2,
        }""")
        assert faces[0]["key"] == "10@680"

    def test_key_falls_back_to_name_and_zone(self, env):
        faces = vendors_for(env, """{
            sourceType="Vendor", vendorName="World Vendors",
        }""")
        assert faces[0]["key"] == "World Vendors@"


class TestRealCatalog:
    """Smoke-test against the shipped catalog: index builds, Suramar has pins."""
    @pytest.mark.parametrize("faction", ["Alliance", "Horde"])
    def test_faction_filtered_index_keeps_neutral_vendors(self, env, faction):
        # In-game the index is always built with the player's faction. The
        # Suramar vendors (item faction "neutral") must survive it.
        cd = env.lua.table()
        loader = env.lua.eval("function(s,n) return assert((loadstring or load)(s,n)) end")
        for rel in ("Data/CatalogData.lua", "Data/CatalogFixups.lua"):
            with open(os.path.join(REPO, rel), encoding="utf-8") as fh:
                loader(fh.read(), "@" + rel)("HearthAndSeek", cd)
        opts = env.L("{}")
        opts.zoneToMapID = cd.CatalogData.ZoneToMapID
        opts.faction = faction
        idx = env.MVI.BuildVendorMapIndex(cd.CatalogData.Items, opts)
        names = {p["name"] for p in pins_for(idx, 680)}
        assert {"Jocenna", "Mynde", "Sundries Merchant"} <= names

    def test_builds_from_shipped_catalog(self, env):
        cd = env.lua.table()
        loader = env.lua.eval("function(s,n) return assert((loadstring or load)(s,n)) end")
        for rel in ("Data/CatalogData.lua", "Data/CatalogFixups.lua"):
            with open(os.path.join(REPO, rel), encoding="utf-8") as fh:
                loader(fh.read(), "@" + rel)("HearthAndSeek", cd)
        idx = env.MVI.BuildVendorMapIndex(cd.CatalogData.Items,
                                          env.L("{ }"))
        # count maps + pins
        maps = env.L("function(t) local n=0 for _ in pairs(t) do n=n+1 end return n end")(idx)
        assert maps >= 40
        # Suramar (680) — the user's example — should carry vendor pins.
        assert idx[680] is not None and len(idx[680]) >= 1
        # Unlock vendors from Quest / Achievement items are included: Silvrath
        # (Valdrakken 2112) sells achievement-gated decor.
        npcs = set()
        for lst in idx.values():
            for i in range(1, len(lst) + 1):
                if lst[i].npcID is not None:
                    npcs.add(int(lst[i].npcID))
        assert 253067 in npcs
        assert len(npcs) >= 230   # was ~180 when only sourceType "Vendor" counted


# ---------------------------------------------------------------------------
# PinsForMap: own pins + DESCENDANT-map pins projected through world coords
# (stubbed C_Map). 650 = zone; 750 = a city sub-map covering the zone's
# center quarter (world = 0.25 + v * 0.5); 735 = instanced class hall that
# does NOT project; 760 = a sub-map whose projection lands out of bounds.
# ---------------------------------------------------------------------------
MAP_STUB = r"""
HS_vec2 = function(x, y)
    return { x = x, y = y, GetXY = function(self) return self.x, self.y end }
end
HS_api = {
    GetMapChildrenInfo = function(id)
        if id == 650 then return { {mapID = 750}, {mapID = 735}, {mapID = 760} } end
        return {}
    end,
    GetWorldPosFromMapPos = function(id, v)
        if id == 750 then return 1, HS_vec2(0.25 + v.x * 0.5, 0.25 + v.y * 0.5) end
        if id == 760 then return 1, HS_vec2(v.x + 5, v.y) end   -- off the parent
        return nil                                               -- 735: no projection
    end,
    GetMapPosFromWorldPos = function(cont, w, target) return target, HS_vec2(w.x, w.y) end,
}
"""


def pins_for_map(env, index, map_id):
    env.lua.execute(MAP_STUB)
    res = env.MVI.PinsForMap(index, map_id, env.L("HS_api"), env.L("HS_vec2"))
    out = []
    for i in range(1, len(res) + 1):
        p = res[i]
        out.append({"x": round(p.x, 3), "y": round(p.y, 3), "npcID": p.npcID,
                    "decorIDs": sorted(p.decorIDs[j] for j in range(1, len(p.decorIDs) + 1)),
                    "src": p.sourceMapID})
    return sorted(out, key=lambda d: (d["x"], d["y"]))


def idx(env, lua_tbl):
    return env.L(lua_tbl)


class TestPinsForMap:
    INDEX = """{
        [650] = { { x=10, y=10, name="Zone Vendor", npcID=1, decorIDs={101} } },
        [750] = { { x=40, y=60, name="City Vendor", npcID=2, decorIDs={202} } },
        [735] = { { x=44.8, y=57.9, name="Class Hall", npcID=3, decorIDs={303} } },
        [760] = { { x=50, y=50, name="Off Map", npcID=4, decorIDs={404} } },
    }"""

    def test_own_pins_plus_projected_child(self, env):
        pins = pins_for_map(env, idx(env, self.INDEX), 650)
        assert [(p["npcID"], p["x"], p["y"], p["src"]) for p in pins] == [
            (1, 10.0, 10.0, 650),          # direct
            (2, 45.0, 55.0, 750),          # city (40,60) projected, not copied
        ]

    def test_instance_and_out_of_bounds_children_excluded(self, env):
        npcs = [p["npcID"] for p in pins_for_map(env, idx(env, self.INDEX), 650)]
        assert 3 not in npcs and 4 not in npcs

    def test_child_map_viewed_directly_shows_only_its_own(self, env):
        pins = pins_for_map(env, idx(env, self.INDEX), 750)
        assert [(p["npcID"], p["x"], p["y"]) for p in pins] == [(2, 40, 60)]

    def test_same_vendor_on_parent_and_child_appears_once_at_direct_spot(self, env):
        index = idx(env, """{
            [650] = { { x=12, y=34, name="V", npcID=9, decorIDs={1} } },
            [750] = { { x=40, y=60, name="V", npcID=9, decorIDs={2} } },
        }""")
        pins = pins_for_map(env, index, 650)
        assert len(pins) == 1
        assert (pins[0]["x"], pins[0]["y"], pins[0]["decorIDs"]) == (12.0, 34.0, [1, 2])

    def test_returns_copies_index_untouched(self, env):
        index = idx(env, self.INDEX)
        env.lua.execute(MAP_STUB)
        res = env.MVI.PinsForMap(index, 650, env.L("HS_api"), env.L("HS_vec2"))
        res[1].decorIDs[2] = 999
        assert len(index[650][1].decorIDs) == 1

    def test_no_api_means_direct_pins_only(self, env):
        res = env.MVI.PinsForMap(idx(env, self.INDEX), 650, None, None)
        assert len(res) == 1 and res[1].npcID == 1

    def test_unknown_map_is_empty(self, env):
        assert pins_for_map(env, idx(env, self.INDEX), 12345) == []

    def test_direct_vendors_same_npcid_stay_separate(self, env):
        # Shape taken from Morta Gage (npcID 252873) before her data fixup:
        # two DIRECT pins on one map, a 1-item stray spot and the real
        # 14-item one. BuildVendorMap
        # Index already keeps direct-vs-direct pins apart when they're
        # farther than SAME_NAME_RADIUS (see TestDedupe); PinsForMap's npcID
        # shortcut must not re-collapse them onto whichever came first when
        # drawing this map -- that shortcut is only for absorbing a
        # PROJECTED descendant pin into a vendor already on this map.
        index = idx(env, """{
            [2541] = {
                { x=35.8, y=45.8, name="Morta Gage", npcID=252873, decorIDs={1} },
                { x=41.9, y=49.8, name="Morta Gage", npcID=252873,
                  decorIDs={2,3,4,5,6,7,8,9,10,11,12,13,14,15} },
            },
        }""")
        pins = pins_for_map(env, index, 2541)
        assert len(pins) == 2
        assert sorted(len(p["decorIDs"]) for p in pins) == [1, 14]
        # Both keep their own spot -- neither was dropped or moved onto
        # the other's coordinates.
        coords = sorted((p["x"], p["y"]) for p in pins)
        assert coords == [(35.8, 45.8), (41.9, 49.8)]


# ---------------------------------------------------------------------------
# ChooseDefaultVendor: which vendor a multi-vendor dropdown preselects.
# ---------------------------------------------------------------------------
def choose(env, vendors_lua, player_map_id, api_lua=None):
    api = env.L(api_lua) if api_lua else None
    return env.MVI.ChooseDefaultVendor(env.L(vendors_lua), player_map_id, api)


class TestChooseDefaultVendor:
    VENDORS = """{
        { mapID=100 },
        { mapID=200 },
        { mapID=300 },
    }"""

    def test_exact_map_match(self, env):
        assert choose(env, self.VENDORS, 200) == 2

    def test_no_player_map_falls_back_to_first(self, env):
        assert choose(env, self.VENDORS, None) == 1

    def test_no_match_falls_back_to_first(self, env):
        api = "{ GetMapInfo = function(id) return { parentMapID = 999 } end }"
        assert choose(env, self.VENDORS, 400, api) == 1

    def test_vendor_mapid_is_players_parent(self, env):
        # Player stands on 150, whose parent map is 200 -- one of the
        # vendors' OWN mapIDs.
        api = "{ GetMapInfo = function(id) if id == 150 then return { parentMapID = 200 } end end }"
        assert choose(env, self.VENDORS, 150, api) == 2

    def test_vendors_own_parent_is_players_map(self, env):
        # Player stands directly on 100; no vendor is AT 100, but vendor
        # mapID 300's own parent map is 100.
        vendors = """{
            { mapID=250 },
            { mapID=300 },
        }"""
        api = """{ GetMapInfo = function(id)
            if id == 300 then return { parentMapID = 100 } end
            if id == 250 then return { parentMapID = 999 } end
        end }"""
        assert choose(env, vendors, 100, api) == 2

    def test_empty_vendor_list(self, env):
        assert choose(env, "{}", 100) == 1

    def test_no_api_falls_back_to_first(self, env):
        assert choose(env, self.VENDORS, 400, None) == 1


# ---------------------------------------------------------------------------
# CardItems: the map hover card's missing/collected decor summary.
# ---------------------------------------------------------------------------
def detail(env, item_lua, **opts):
    """MapVendorIndex.DetailVendors -> list of (name, kind) for an item that
    is already faction-resolved the way the detail panel leaves it."""
    opts_tbl = env.L("{}")
    for k, v in opts.items():
        opts_tbl[k] = v
    faces = env.MVI.DetailVendors(env.L(item_lua), opts_tbl)
    return [(faces[i].name, faces[i].kind) for i in range(1, len(faces) + 1)]


class TestDetailVendors:
    """The detail panel's vendor list: primary taken as resolved, no
    duplicate of it, opposite-faction line excluded, placeholder dropped."""

    def test_coordless_faction_vendor_not_listed_twice(self, env):
        # Grummle Kafa Refinery shape: ResolveFactionVendor has copied the
        # coordless neighborhood vendor into the primary fields, and it's
        # still in factionVendors -> must appear once (was twice).
        item = """{
            sourceType="Vendor", vendorName="Brother Dovetail", npcID=500,
            zone="Founder's Point",
            factionVendors = {
                Alliance = { name="Brother Dovetail", npcID=500, zone="Founder's Point" },
                Horde    = { name="Agra", npcID=501, zone="Razorwind Shores" },
            },
        }"""
        got = detail(env, item, faction="Alliance", primaryName="Brother Dovetail",
                     excludeKey="501@Razorwind Shores")
        assert got == [("Brother Dovetail", "primary")]

    def test_item_faction_mismatch_keeps_one_primary(self, env):
        # Item tagged alliance, viewed by a Horde player whose faction vendor
        # was resolved into the primary: one entry, not primary + faction.
        item = """{
            sourceType="Vendor", faction="alliance", vendorName="Den", npcID=600,
            mapID=2393, npcX=50, npcY=50,
            factionVendors = { Horde = { name="Den", npcID=600, mapID=2393, x=50, y=50 } },
        }"""
        got = detail(env, item, faction="Horde", primaryName="Den")
        assert got == [("Den", "primary")]

    def test_additional_same_vendor_as_primary_dropped(self, env):
        # Same NPC on the same map listed again as an additional vendor
        # (coordless, so only the key can match it).
        item = """{
            sourceType="Vendor", vendorName="Ana", npcID=10, mapID=84,
            additionalVendors = {
                { name="Ana", npcID=10, mapID=84 },
                { name="Bo", npcID=11, mapID=85, x=1, y=1 },
            },
        }"""
        got = detail(env, item, faction="Alliance", primaryName="Ana")
        assert got == [("Ana", "primary"), ("Bo", "additional")]

    def test_placeholder_primary_dropped_when_real_sellers_exist(self, env):
        item = """{
            sourceType="Achievement", vendorName="World Vendors",
            additionalVendors = {
                { name="Lyna", npcID=243350, mapID=2393, x=47.9, y=53.4 },
                { name="Nashua", npcID=258503, mapID=2413, x=51.4, y=50.6 },
            },
        }"""
        got = detail(env, item, faction="Horde", primaryName="World Vendors")
        assert got == [("Lyna", "additional"), ("Nashua", "additional")]

    def test_placeholder_primary_kept_when_alone(self, env):
        item = """{ sourceType="Achievement", vendorName="World Vendors" }"""
        got = detail(env, item, faction="Horde", primaryName="World Vendors")
        assert got == [("World Vendors", "primary")]

    def test_opposite_faction_and_exclude_key(self, env):
        item = """{
            sourceType="Vendor", vendorName="Ana", npcID=10, mapID=84, npcX=1, npcY=1,
            additionalVendors = {
                { name="Hordie", npcID=20, mapID=85, x=5, y=5, faction="Horde" },
                { name="Alt",    npcID=30, mapID=86, x=5, y=5 },
                { name="Keep",   npcID=40, mapID=87, x=5, y=5 },
            },
        }"""
        got = detail(env, item, faction="Alliance", primaryName="Ana",
                     excludeKey="30@86")
        assert got == [("Ana", "primary"), ("Keep", "additional")]

    def test_two_npc_ids_one_seller(self, env):
        # Thalyssra: additional face under the other NPC ID ~0.7 away.
        item = """{
            sourceType="Vendor", vendorName="Thal", npcID=97140, mapID=680,
            npcX=37.1, npcY=46.5, faction="neutral",
            additionalVendors = {
                { name="Thal", npcID=115736, mapID=680, x=36.5, y=45.8, faction="Alliance" },
            },
        }"""
        assert detail(env, item, faction="Alliance", primaryName="Thal") == [("Thal", "primary")]


def card(env, decor_ids_lua, items_lua, is_collected_lua, opts=None):
    opts_tbl = env.L("{}")
    if opts:
        if "missingOnly" in opts:
            opts_tbl.missingOnly = opts["missingOnly"]
        if "max" in opts:
            opts_tbl.max = opts["max"]
    decor_ids = env.L(decor_ids_lua)
    items = env.L(items_lua)
    is_collected = env.L(is_collected_lua) if is_collected_lua else None
    return env.MVI.CardItems(decor_ids, items, is_collected, opts_tbl)


class TestCardItems:
    ITEMS = """{
        [1] = { name = "Zed" },
        [2] = { name = "Ana" },
        [3] = { name = "Mid" },
    }"""

    def test_missing_first_then_collected_alphabetical(self, env):
        is_collected = "function(id) return id == 3 end"   # only decorID 3 collected
        res = card(env, "{1,2,3}", self.ITEMS, is_collected)
        names = [res.list[i].item.name for i in range(1, len(res.list) + 1)]
        collected_flags = [res.list[i].collected for i in range(1, len(res.list) + 1)]
        assert names == ["Ana", "Zed", "Mid"]        # missing (alpha), then collected
        assert collected_flags == [False, False, True]
        assert res.total == 3 and res.missing == 2 and res.hidden == 0

    def test_unknown_decorids_skipped(self, env):
        res = card(env, "{1, 999}", self.ITEMS, "function(id) return false end")
        assert res.total == 1 and len(res.list) == 1

    def test_missing_only_excludes_collected(self, env):
        is_collected = "function(id) return id == 1 end"
        res = card(env, "{1,2,3}", self.ITEMS, is_collected, {"missingOnly": True})
        assert len(res.list) == 2
        assert res.total == 3 and res.missing == 2
        for i in range(1, len(res.list) + 1):
            assert res.list[i].collected is False

    def test_max_truncates_and_reports_hidden(self, env):
        res = card(env, "{1,2,3}", self.ITEMS, "function(id) return false end", {"max": 2})
        names = [res.list[i].item.name for i in range(1, len(res.list) + 1)]
        assert names == ["Ana", "Mid"]   # the cap keeps the FIRST in sort order
        assert res.hidden == 1
        assert res.missing == 3   # unaffected by the display cap

    def test_missing_only_with_max(self, env):
        # Collected filtered first, then the cap; hidden counts only what the
        # cap cut from the missing list.
        is_collected = "function(id) return id == 2 end"   # Ana collected
        res = card(env, "{1,2,3}", self.ITEMS, is_collected,
                   {"missingOnly": True, "max": 1})
        names = [res.list[i].item.name for i in range(1, len(res.list) + 1)]
        assert names == ["Mid"]
        assert res.hidden == 1 and res.missing == 2 and res.total == 3

    def test_no_iscollected_treats_everything_as_missing(self, env):
        res = card(env, "{1,2}", self.ITEMS, None)
        assert res.missing == 2
        for i in range(1, len(res.list) + 1):
            assert res.list[i].collected is False

    def test_empty_decorids(self, env):
        res = card(env, "{}", self.ITEMS, None)
        assert res.total == 0 and res.missing == 0 and len(res.list) == 0 and res.hidden == 0

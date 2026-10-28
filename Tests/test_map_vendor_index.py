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

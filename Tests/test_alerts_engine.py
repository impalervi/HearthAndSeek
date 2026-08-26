"""Unit tests for Core/AlertsEngine.lua — the pure zone-index / resolve / count
logic behind zone alerts.

AlertsEngine depends on the (also pure) Core/ItemFilter.lua; we load both into an
embedded Lua runtime (via lupa) and drive them with mock catalog data + injected
deps. No WoW, no other addon files.

Run:  pytest Tests/test_alerts_engine.py -q
Requires:  pip install lupa
"""
import os
import pytest

lupa = pytest.importorskip("lupa")
from lupa import LuaRuntime

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CORE = os.path.join(REPO, "Core")


def _load(lua, ns, rel):
    with open(os.path.join(CORE, rel), "r", encoding="utf-8") as fh:
        src = fh.read()
    loader = lua.eval("function(s,n) return assert((loadstring or load)(s,n)) end")
    loader(src, "@" + rel)("HearthAndSeek", ns)


@pytest.fixture
def env():
    lua = LuaRuntime(unpack_returned_tuples=True)
    ns = lua.table()
    _load(lua, ns, "ItemFilter.lua")
    _load(lua, ns, "AlertsEngine.lua")

    class Env:
        pass

    e = Env()
    e.lua = lua
    e.ns = ns
    e.AE = ns.AlertsEngine
    e.L = lua.eval

    def index_keys(idx):
        return sorted(int(k) for k in dict(idx).keys())
    e.index_keys = index_keys

    def ids_at(idx, mapid):
        b = idx[mapid]
        return sorted(int(x) for x in dict(b).values()) if b is not None else None
    e.ids_at = ids_at
    return e


# ---------------------------------------------------------------------------
# BuildZoneIndex — multi-location union
# ---------------------------------------------------------------------------
class TestBuildZoneIndex:
    def test_primary_mapid(self, env):
        items = env.L("{ [1] = { mapID = 100 } }")
        idx = env.AE.BuildZoneIndex(items, env.L("{}"))
        assert env.ids_at(idx, 100) == [1]

    def test_all_location_fields_union(self, env):
        items = env.L("""{
            [1] = {
                mapID = 100,
                treasureMapID = 101,
                additionalVendors = { { mapID = 102 } },
                recipe = { vendors = { { mapID = 103 }, { mapID = 104 } } },
            }
        }""")
        idx = env.AE.BuildZoneIndex(items, env.L("{ }"))
        assert env.index_keys(idx) == [100, 101, 102, 103, 104]
        for m in (100, 101, 102, 103, 104):
            assert env.ids_at(idx, m) == [1]

    def test_dropmob_hub(self, env):
        items = env.L("{ [7] = { mapID = 200 } }")
        drops = env.L("{ [7] = { hub = { mapID = 201 } } }")
        idx = env.AE.BuildZoneIndex(items, env.lua.eval("function(d) return { dropMobs = d } end")(drops))
        assert env.ids_at(idx, 201) == [7]

    def test_dedup_same_map_via_multiple_fields(self, env):
        items = env.L("""{ [1] = {
            mapID = 100,
            additionalVendors = { { mapID = 100 } },
            recipe = { vendors = { { mapID = 100 } } },
        } }""")
        idx = env.AE.BuildZoneIndex(items, env.L("{}"))
        assert env.ids_at(idx, 100) == [1]  # id listed once, not three times

    def test_faction_respected_alliance(self, env):
        items = env.L("""{ [1] = { factionVendors = {
            Alliance = { mapID = 300 }, Horde = { mapID = 301 } } } }""")
        idx = env.AE.BuildZoneIndex(items, env.L("{ playerFaction = 'Alliance' }"))
        assert env.index_keys(idx) == [300]        # only Alliance vendor's zone
        assert idx[301] is None

    def test_faction_respected_horde(self, env):
        items = env.L("""{ [1] = { factionVendors = {
            Alliance = { mapID = 300 }, Horde = { mapID = 301 } } } }""")
        idx = env.AE.BuildZoneIndex(items, env.L("{ playerFaction = 'Horde' }"))
        assert env.index_keys(idx) == [301]

    def test_faction_unknown_includes_both(self, env):
        items = env.L("""{ [1] = { factionVendors = {
            Alliance = { mapID = 300 }, Horde = { mapID = 301 } } } }""")
        idx = env.AE.BuildZoneIndex(items, env.L("{}"))  # no playerFaction
        assert env.index_keys(idx) == [300, 301]

    def test_faction_gated_dualvendor_real_shape(self, env):
        # Mirrors shipped data (item 80): the primary mapID is the Alliance
        # vendor's zone, the Horde vendor is duplicated into additionalVendors
        # (NO faction tag), and factionVendors holds the authoritative maps.
        # Gating factionVendors alone (the old behaviour) leaked the opposite
        # faction's vendor zone via the primary mapID / AV.
        items = env.L("""{ [1] = {
            mapID = 2352,
            additionalVendors = { { mapID = 2351 } },
            factionVendors = { Alliance = { mapID = 2352 }, Horde = { mapID = 2351 } },
        } }""")
        a = env.AE.BuildZoneIndex(items, env.L("{ playerFaction = 'Alliance' }"))
        assert env.index_keys(a) == [2352]        # Alliance vendor only, NOT Horde's 2351
        h = env.AE.BuildZoneIndex(items, env.L("{ playerFaction = 'Horde' }"))
        assert env.index_keys(h) == [2351]        # Horde vendor only, NOT Alliance's 2352
        n = env.AE.BuildZoneIndex(items, env.L("{}"))
        assert env.index_keys(n) == [2351, 2352]  # neutral sees both

    def test_view_link_roundtrip_plain(self, env):
        link = env.AE.BuildAlertViewLink(613, "MyAlert")
        assert "|Haddon:HearthAndSeekAlert:613:MyAlert|h" in link
        assert "[View]" in link
        payload = link.split("|h")[0][2:]  # strip leading |H
        m, n = env.AE.ParseAlertViewLink(payload)
        assert m == 613 and n == "MyAlert"

    def test_view_link_roundtrip_special_chars(self, env):
        # Spaces, punctuation, and colons in user-typed names must survive.
        for name in ("My First Alert", "a:b:c", "Ula'tek stuff!", "50% off"):
            link = env.AE.BuildAlertViewLink(2606, name)
            payload = link.split("|h")[0][2:]
            m, n = env.AE.ParseAlertViewLink(payload)
            assert m == 2606 and n == name, name

    def test_view_link_parse_rejects_foreign_links(self, env):
        for bad in ("item:12345", "addon:HDGZone", "addon:HearthAndSeekAlert:xx:name", ""):
            assert env.AE.ParseAlertViewLink(bad) is None
        assert env.AE.ParseAlertViewLink(None) is None

    def test_view_link_build_rejects_bad_args(self, env):
        assert env.AE.BuildAlertViewLink(None, "x") is None
        assert env.AE.BuildAlertViewLink(613, None) is None

    def test_faction_gated_by_av_faction_tag(self, env):
        # Rarer shape: no factionVendors, opposite vendor carries a faction tag.
        items = env.L("""{ [1] = {
            mapID = 400,
            additionalVendors = { { mapID = 401, faction = "Horde" } },
        } }""")
        a = env.AE.BuildZoneIndex(items, env.L("{ playerFaction = 'Alliance' }"))
        assert env.index_keys(a) == [400]         # Horde-tagged AV excluded for Alliance
        n = env.AE.BuildZoneIndex(items, env.L("{}"))
        assert env.index_keys(n) == [400, 401]    # neutral sees both

    def test_multiple_items_same_zone(self, env):
        items = env.L("{ [1] = { mapID = 100 }, [2] = { mapID = 100 }, [3] = { mapID = 200 } }")
        idx = env.AE.BuildZoneIndex(items, env.L("{}"))
        assert env.ids_at(idx, 100) == [1, 2]
        assert env.ids_at(idx, 200) == [3]

    def test_non_table_items_safe(self, env):
        idx = env.AE.BuildZoneIndex(env.L("nil"), env.L("{}"))
        assert env.index_keys(idx) == []


# ---------------------------------------------------------------------------
# ResolvePlayerZone — parent-walk to catalog-zone granularity
# ---------------------------------------------------------------------------
class TestResolvePlayerZone:
    # parent chain: 5000 (subarea) -> 2000 (city, trusted) -> 1000 (zone, has items) -> 10 (continent)
    PARENTS = "{ [5000]=2000, [2000]=1000, [1000]=10, [10]=nil }"

    def _opts(self, env, trusted="{}"):
        return env.lua.eval(
            "function(p,t) return { getParent = function(m) return p[m] end, trustedZoneIDs = t } end"
        )(env.L(self.PARENTS), env.L(trusted))

    def test_direct_hit(self, env):
        idx = env.L("{ [1000] = {1} }")
        assert env.AE.ResolvePlayerZone(1000, idx, self._opts(env)) == 1000

    def test_walk_up_to_zone_with_items(self, env):
        idx = env.L("{ [1000] = {1} }")
        # standing in subarea 5000 -> walk 2000 (no items, not trusted) -> 1000 (items)
        assert env.AE.ResolvePlayerZone(5000, idx, self._opts(env)) == 1000

    def test_stops_at_trusted_empty_zone(self, env):
        idx = env.L("{ [1000] = {1} }")  # 2000 has NO items but is trusted
        opts = self._opts(env, trusted="{ [2000]=true }")
        # From 5000: 2000 is trusted -> stop there (don't bleed up to 1000)
        assert env.AE.ResolvePlayerZone(5000, idx, opts) == 2000

    def test_no_known_zone_returns_nil(self, env):
        idx = env.L("{ [9999] = {1} }")  # nothing on the chain matches
        assert env.AE.ResolvePlayerZone(5000, idx, self._opts(env)) is None

    def test_maxdepth_guard(self, env):
        # self-cycle would loop forever without the depth guard
        opts = env.lua.eval(
            "function() return { getParent = function(m) return m end, maxDepth = 5 } end")()
        assert env.AE.ResolvePlayerZone(42, env.L("{}"), opts) is None


# ---------------------------------------------------------------------------
# CountUncollectedInZone — filter + uncollected tally
# ---------------------------------------------------------------------------
class TestCountUncollected:
    ITEMS = """{
        [1] = { sourceType='Vendor', quality=3 },
        [2] = { sourceType='Vendor', quality=4 },
        [3] = { sourceType='Quest',  quality=3 },
    }"""
    # deps: item 1 is collected; faction/theme/category helpers provided.
    def _deps(self, env):
        return env.L("""{
            isCollected = function(id) return id == 1 end,
            factionBucket = function(it) return it.faction or 'neutral' end,
            themeGroupSet = function(g) return {} end,
            categorySubcats = {},
        }""")

    def test_counts_uncollected_matching_filter(self, env):
        items = env.L(self.ITEMS)
        zone_ids = env.L("{1, 2, 3}")
        fs = env.L("{ sources = { Vendor = true } }")  # only items 1 & 2
        unc, tot = env.AE.CountUncollectedInZone(items, zone_ids, fs, self._deps(env))
        assert tot == 2          # items 1 and 2 are Vendor
        assert unc == 1          # of those, item 1 is collected -> only 2 uncollected

    def test_no_filter_counts_all_uncollected(self, env):
        items = env.L(self.ITEMS)
        zone_ids = env.L("{1, 2, 3}")
        unc, tot = env.AE.CountUncollectedInZone(items, zone_ids, env.L("{}"), self._deps(env))
        assert tot == 3 and unc == 2   # item 1 collected

    def test_empty_zone(self, env):
        unc, tot = env.AE.CountUncollectedInZone(env.L(self.ITEMS), env.L("{}"),
                                                 env.L("{}"), self._deps(env))
        assert unc == 0 and tot == 0

    def test_missing_isCollected_treats_all_uncollected(self, env):
        items = env.L(self.ITEMS)
        deps = env.L("""{ factionBucket=function(it) return 'neutral' end,
                          themeGroupSet=function(g) return {} end, categorySubcats={} }""")
        unc, tot = env.AE.CountUncollectedInZone(items, env.L("{1,2,3}"), env.L("{}"), deps)
        assert tot == 3 and unc == 3   # nothing known collected -> all uncollected

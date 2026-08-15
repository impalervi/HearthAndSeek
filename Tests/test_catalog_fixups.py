"""Unit tests for Data/CatalogFixups.lua — curated corrections for known-bad
scraped catalog data (e.g. stale/spurious Wowhead vendor pins).

CatalogFixups.lua self-applies on load, but exposes Apply(items) so we can drive
it against a mock items table in an embedded Lua runtime (via lupa). We also feed
the corrected items into AlertsEngine.BuildZoneIndex to prove the fix removes the
bad zone mapping end-to-end.

Run:  pytest Tests/test_catalog_fixups.py -q
"""
import os
import pytest

lupa = pytest.importorskip("lupa")
from lupa import LuaRuntime

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DATA = os.path.join(REPO, "Data")
CORE = os.path.join(REPO, "Core")


def _load(lua, ns, relpath, chunk):
    with open(os.path.join(REPO, relpath), "r", encoding="utf-8") as fh:
        src = fh.read()
    loader = lua.eval("function(s,n) return assert((loadstring or load)(s,n)) end")
    loader(src, chunk)("HearthAndSeek", ns)


@pytest.fixture
def env():
    lua = LuaRuntime(unpack_returned_tuples=True)
    ns = lua.table()
    # Seed a mock catalog before loading fixups (self-apply is a no-op: the four
    # Lord Candren items don't exist yet in this empty table).
    ns.CatalogData = lua.table()
    ns.CatalogData.Items = lua.table()
    _load(lua, ns, os.path.join("Core", "ItemFilter.lua"), "@ItemFilter.lua")
    _load(lua, ns, os.path.join("Core", "AlertsEngine.lua"), "@AlertsEngine.lua")
    _load(lua, ns, os.path.join("Data", "CatalogFixups.lua"), "@CatalogFixups.lua")

    class Env:
        pass
    e = Env()
    e.lua = lua
    e.ns = ns
    e.FX = ns.CatalogFixups
    e.AE = ns.AlertsEngine
    e.L = lua.eval
    return e


def _candren_item(env):
    # Shape mirrors the real decorID 1794 (Gilnean Noble's Trellis).
    return env.L("""{
        decorID = 1794, name = "Gilnean Noble's Trellis", npcID = 50307,
        zone = "Amirdrassil", mapID = 2239, npcX = 37, npcY = 47.4,
        additionalVendors = {
            { name = "Lord Candren", npcID = 50307, zone = "Stormwind City", mapID = 84, faction = "Alliance" },
        },
    }""")


class TestFixup:
    def test_relocates_primary(self, env):
        items = env.lua.table(); items[1794] = _candren_item(env)
        env.FX.Apply(items)
        it = items[1794]
        assert it.zone == "Ruins of Gilneas"
        assert it.mapID == 217
        assert abs(it.npcX - 56.94) < 1e-6 and abs(it.npcY - 55.91) < 1e-6

    def test_removes_stormwind_vendor(self, env):
        items = env.lua.table(); items[1794] = _candren_item(env)
        env.FX.Apply(items)
        # Only AV was Stormwind -> table cleared to nil.
        assert items[1794].additionalVendors is None

    def test_idempotent(self, env):
        items = env.lua.table(); items[1794] = _candren_item(env)
        env.FX.Apply(items); env.FX.Apply(items)
        assert items[1794].mapID == 217
        assert items[1794].additionalVendors is None

    def test_leaves_other_npcs_untouched(self, env):
        other = env.L("""{ decorID = 1, npcID = 999, zone = "Oribos", mapID = 1670,
            additionalVendors = { { npcID = 999, zone = "Stormwind City", mapID = 84 } } }""")
        items = env.lua.table(); items[1] = other
        env.FX.Apply(items)
        assert items[1].zone == "Oribos"
        assert items[1].additionalVendors is not None  # untouched

    def test_ignores_npc_as_additional_only(self, env):
        # The load-bearing no-collateral invariant: an item whose PRIMARY npcID
        # is NOT 50307, but which lists 50307 as an additional vendor, must be
        # left entirely untouched (fixups scope on primary npcID only).
        it = env.L("""{ decorID = 3, npcID = 111, zone = "Oribos", mapID = 1670,
            additionalVendors = { { npcID = 50307, zone = "Stormwind City", mapID = 84 } } }""")
        items = env.lua.table(); items[3] = it
        env.FX.Apply(items)
        assert items[3].zone == "Oribos" and items[3].mapID == 1670
        assert items[3].additionalVendors is not None
        assert len(items[3].additionalVendors) == 1  # its mapID-84 AV is NOT removed

    def test_removes_only_matching_mapid_among_several(self, env):
        it = env.L("""{ decorID = 4, npcID = 50307, zone = "Amirdrassil", mapID = 2239,
            additionalVendors = {
                { npcID = 50307, zone = "Stormwind City", mapID = 84 },
                { name = "X", npcID = 999, zone = "Oribos", mapID = 1670 },
                { npcID = 50307, zone = "Stormwind City", mapID = 84 },
            } }""")
        items = env.lua.table(); items[4] = it
        env.FX.Apply(items)
        avs = items[4].additionalVendors
        assert avs is not None and len(avs) == 1   # both mapID-84 rows removed
        assert avs[1].mapID == 1670                # the Oribos row survives

    def test_keeps_legit_other_vendor_pins(self, env):
        # An item by 50307 that also (hypothetically) has a real non-84 AV keeps it.
        it = env.L("""{ decorID = 2, npcID = 50307, zone = "Amirdrassil", mapID = 2239,
            additionalVendors = {
                { npcID = 50307, zone = "Stormwind City", mapID = 84 },
                { name = "Marie Allen", npcID = 211065, zone = "Ruins of Gilneas", mapID = 217 },
            } }""")
        items = env.lua.table(); items[2] = it
        env.FX.Apply(items)
        avs = items[2].additionalVendors
        assert avs is not None and len(avs) == 1
        assert avs[1].mapID == 217  # only the Stormwind pin removed


class TestEndToEndZoneIndex:
    def test_item_no_longer_indexed_in_stormwind(self, env):
        items = env.lua.table(); items[1794] = _candren_item(env)
        env.FX.Apply(items)
        idx = env.AE.BuildZoneIndex(items, env.L("{ playerFaction = 'Alliance' }"))
        # 84 = Stormwind City: must NOT contain 1794 anymore.
        sw = idx[84]
        assert sw is None or 1794 not in [sw[i] for i in range(1, len(sw) + 1)]
        # 217 = Ruins of Gilneas: SHOULD contain it now.
        rg = idx[217]
        assert rg is not None and 1794 in [rg[i] for i in range(1, len(rg) + 1)]


def _zuronar_item(env):
    # Shape mirrors the real Zuronar items (no mapID/coords, no AVs).
    return env.L("""{ decorID = 25565, name = "Luminant Soldier's War Banner",
        npcID = 198166, zone = "Naigtal" }""")


class TestAddVendors:
    def test_zuronar_gets_naigtal_coords(self, env):
        items = env.lua.table(); items[25565] = _zuronar_item(env)
        env.FX.Apply(items)
        it = items[25565]
        assert it.mapID == 2600
        assert abs(it.npcX - 48.0) < 1e-6 and abs(it.npcY - 83.0) < 1e-6
        assert it.zone == "Naigtal"

    def test_zuronar_gets_val_additional_vendor(self, env):
        items = env.lua.table(); items[25565] = _zuronar_item(env)
        env.FX.Apply(items)
        avs = items[25565].additionalVendors
        assert avs is not None and len(avs) == 1
        assert avs[1].mapID == 2599 and avs[1].zone == "Val"

    def test_addvendors_idempotent(self, env):
        items = env.lua.table(); items[25565] = _zuronar_item(env)
        env.FX.Apply(items); env.FX.Apply(items)
        assert len(items[25565].additionalVendors) == 1  # Val not duplicated

    def test_zuronar_end_to_end_both_zones_indexed(self, env):
        items = env.lua.table(); items[25565] = _zuronar_item(env)
        env.FX.Apply(items)
        idx = env.AE.BuildZoneIndex(items, env.L("{}"))
        assert idx[2600] is not None  # Naigtal
        assert idx[2599] is not None  # Val


class TestZoneFixups:
    # CatalogFixups self-applies on load; the fixture's mock CatalogData exists,
    # so the zone-table fixups have already run by the time a test starts.
    def test_zone_mapids_added(self, env):
        z2m = env.ns.CatalogData.ZoneToMapID
        assert z2m is not None
        assert z2m["Naigtal"] == 2600 and z2m["Val"] == 2599

    def test_trusted_zones_added(self, env):
        tz = env.ns.CatalogData.TrustedZoneIDs
        assert tz is not None
        assert tz[2600] is True and tz[2599] is True

    def test_does_not_clobber_existing_mapping(self, env):
        env.ns.CatalogData.ZoneToMapID["Naigtal"] = 9999
        env.FX.Apply()  # no-arg -> live/zone path
        assert env.ns.CatalogData.ZoneToMapID["Naigtal"] == 9999

    def test_explicit_items_arg_skips_zone_fixups(self, env):
        # Passing an items table must NOT touch the zone tables (unit-test safety).
        env.ns.CatalogData.ZoneToMapID = env.lua.table()
        items = env.lua.table()
        env.FX.Apply(items)
        assert env.ns.CatalogData.ZoneToMapID["Naigtal"] is None

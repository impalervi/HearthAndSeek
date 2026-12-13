"""Tests for shared-name vendor resolution and the auto-generated
vendor_zones.json flow in output_catalog_lua.py.
"""

import json

import output_catalog_lua as ocl


# ======================================================================
# resolve_vendor_override — zone-first, name-fallback
# ======================================================================

class TestResolveVendorOverride:
    def test_zone_specific_entry_wins(self, monkeypatch):
        """When (name, zone) exists in VENDOR_COORDS_BY_ZONE, it takes
        precedence over the name-only entry in VENDOR_COORDS."""
        monkeypatch.setitem(ocl.VENDOR_COORDS, "TestVendor",
                            {"npcID": 111, "x": 1.0, "y": 2.0, "mapID": 99, "zone": "OldZone"})
        monkeypatch.setitem(ocl.VENDOR_COORDS_BY_ZONE, ("TestVendor", "NewZone"),
                            {"npcID": 222, "x": 3.0, "y": 4.0, "mapID": 88, "zone": "NewZone"})

        result = ocl.resolve_vendor_override("TestVendor", "NewZone")
        assert result["npcID"] == 222
        assert result["zone"] == "NewZone"

    def test_falls_back_to_name_only_when_zone_unknown(self, monkeypatch):
        """If the item's zone has no zone-specific entry, fall back to
        VENDOR_COORDS[name] (preserves old behavior for vendors whose
        zone doesn't match any by-zone entry)."""
        monkeypatch.setitem(ocl.VENDOR_COORDS, "TestVendor",
                            {"npcID": 111, "x": 1.0, "y": 2.0, "mapID": 99, "zone": "OldZone"})
        monkeypatch.setitem(ocl.VENDOR_COORDS_BY_ZONE, ("TestVendor", "NewZone"),
                            {"npcID": 222, "x": 3.0, "y": 4.0, "mapID": 88, "zone": "NewZone"})

        # Item is in "OldZone" — no by-zone entry → falls back to name-only
        result = ocl.resolve_vendor_override("TestVendor", "OldZone")
        assert result["npcID"] == 111

    def test_nil_zone_uses_name_only(self, monkeypatch):
        """When item has no zone, only VENDOR_COORDS is consulted."""
        monkeypatch.setitem(ocl.VENDOR_COORDS, "TestVendor",
                            {"npcID": 111, "x": 1.0, "y": 2.0, "mapID": 99, "zone": "OldZone"})
        result = ocl.resolve_vendor_override("TestVendor", None)
        assert result["npcID"] == 111

    def test_unknown_vendor_returns_none(self):
        """A vendor with no entries anywhere returns None."""
        assert ocl.resolve_vendor_override("VendorThatDoesNotExist", "SomeZone") is None

    def test_raeana_silvermoon_routes_to_silvermoon_npc(self):
        """Regression: 'Rae'ana' exists in The Waking Shores (188265) and
        Silvermoon City (255495). An item with zone='Silvermoon City' must
        route to the Silvermoon NPC, not the Waking Shores one."""
        # These entries come from VENDOR_COORDS (Waking Shores default)
        # plus the auto-loaded vendor_zones.json (Silvermoon by-zone).
        result = ocl.resolve_vendor_override("Rae'ana", "Silvermoon City")
        assert result is not None, "Rae'ana should resolve for Silvermoon City"
        assert result["npcID"] == 255495, (
            f"Expected Silvermoon NPC 255495, got {result['npcID']} "
            "— shared-name vendor not routing by zone"
        )
        assert result["zone"] == "Silvermoon City"

    def test_raeana_waking_shores_preserves_legacy_npc(self):
        """Regression: old items in The Waking Shores must still get
        NPC 188265 — the zone-aware fix must not break existing routing."""
        result = ocl.resolve_vendor_override("Rae'ana", "The Waking Shores")
        assert result is not None
        assert result["npcID"] == 188265, (
            f"Expected Waking Shores NPC 188265, got {result['npcID']}"
        )


# ======================================================================
# _autoload_vendor_zones — JSON loader behavior (via the real file)
# ======================================================================

class TestAutoloadVendorZones:
    def _vendor_zones_path(self):
        return ocl.Path(ocl.__file__).resolve().parent / "data" / "vendor_zones.json"

    def test_autoloader_registers_entries(self):
        """The autoloader populates VENDOR_COORDS_BY_ZONE with a valid
        entry for every (name, zone) pair whose zone is in ZONE_TO_MAPID.

        Uses the real vendor_zones.json produced by enrich_catalog.py. We
        pick one entry from the file and verify it is auto-loaded with
        the expected npcID and mapID."""
        path = self._vendor_zones_path()
        if not path.exists():
            return  # enrichment hasn't been run yet in this environment
        data = json.loads(path.read_text(encoding="utf-8"))
        # Walk the file and check that every loadable entry is present.
        loadable = 0
        for name, zone_map in data.items():
            for zone, info in zone_map.items():
                if zone not in ocl.ZONE_TO_MAPID:
                    continue
                curated = ocl.VENDOR_COORDS.get(name)
                if curated and curated.get("zone") == zone:
                    continue  # curated name entry for this zone wins
                key = (name, zone)
                loaded = ocl.VENDOR_COORDS_BY_ZONE.get(key)
                assert loaded is not None, (
                    f"Autoloader missed {key!r}; vendor_zones.json lists it "
                    f"and ZONE_TO_MAPID has {zone!r}"
                )
                assert loaded["npcID"] == info["npcID"], (
                    f"npcID mismatch for {key!r}: file={info['npcID']}, loaded={loaded['npcID']}"
                )
                assert loaded["mapID"] == ocl.ZONE_TO_MAPID[zone]
                loadable += 1
        assert loadable > 0, "No entries in vendor_zones.json were loadable"

    def test_manual_entries_win_over_autoloaded(self):
        """Manual entries in VENDOR_COORDS_BY_ZONE are preserved when the
        autoloader re-runs."""
        key = ("Manual Wins Vendor", "Stormwind City")
        manual = {"npcID": 1, "x": 0, "y": 0, "mapID": 84, "zone": "Stormwind City"}
        try:
            ocl.VENDOR_COORDS_BY_ZONE[key] = manual
            # Call the autoloader; it should NOT overwrite our manual entry
            # even if vendor_zones.json had a different value for the same key.
            ocl._autoload_vendor_zones()
            assert ocl.VENDOR_COORDS_BY_ZONE[key]["npcID"] == 1
        finally:
            ocl.VENDOR_COORDS_BY_ZONE.pop(key, None)

    def test_curated_name_entry_wins_for_its_zone(self, tmp_path, monkeypatch):
        """A curated VENDOR_COORDS entry beats an auto-loaded one for the same
        zone. Regression: a Wowhead name lookup picked the wrong same-named
        "Telemancer Astrandis" (another expansion's NPC) and the auto-loaded
        zoned entry overrode the curated Silvermoon one."""
        name = "Curated Wins Vendor"
        zones = tmp_path / "data"
        zones.mkdir()
        (zones / "vendor_zones.json").write_text(json.dumps({name: {
            "Stormwind City": {"npcID": 999, "x": 1, "y": 1},
            "Ironforge": {"npcID": 998, "x": 2, "y": 2},
        }}), encoding="utf-8")
        monkeypatch.setattr(ocl, "__file__", str(tmp_path / "output_catalog_lua.py"))
        monkeypatch.setitem(ocl.VENDOR_COORDS, name, {
            "npcID": 5, "x": 50, "y": 50, "mapID": 84, "zone": "Stormwind City"})
        try:
            ocl._autoload_vendor_zones()
            assert (name, "Stormwind City") not in ocl.VENDOR_COORDS_BY_ZONE
            assert ocl.resolve_vendor_override(name, "Stormwind City")["npcID"] == 5
            # Other zones of the same name still auto-load.
            assert ocl.VENDOR_COORDS_BY_ZONE[(name, "Ironforge")]["npcID"] == 998
        finally:
            ocl.VENDOR_COORDS_BY_ZONE.pop((name, "Stormwind City"), None)
            ocl.VENDOR_COORDS_BY_ZONE.pop((name, "Ironforge"), None)


# ======================================================================
# vendor_zones.json shape & integrity (works on the real file if present)
# ======================================================================

class TestVendorZonesJsonIntegrity:
    def test_file_is_valid_json_or_absent(self):
        """vendor_zones.json should be a dict of dicts when present."""
        path = ocl.Path(ocl.__file__).resolve().parent / "data" / "vendor_zones.json"
        if not path.exists():
            return  # skip — no enrichment has run yet
        data = json.loads(path.read_text(encoding="utf-8"))
        assert isinstance(data, dict)
        for name, zone_map in data.items():
            assert isinstance(name, str)
            assert isinstance(zone_map, dict)
            assert len(zone_map) >= 1, f"{name}: empty zone map"
            for zone, info in zone_map.items():
                assert isinstance(zone, str) and zone, f"{name}: invalid zone key"
                assert "npcID" in info and isinstance(info["npcID"], int)

    def test_every_entry_has_at_least_one_zone(self):
        """Every shared-name vendor entry must describe at least one zone."""
        path = ocl.Path(ocl.__file__).resolve().parent / "data" / "vendor_zones.json"
        if not path.exists():
            return
        data = json.loads(path.read_text(encoding="utf-8"))
        for name, zone_map in data.items():
            assert zone_map, f"{name} has no zone entries in vendor_zones.json"


# ======================================================================
# curated_pin_for_offmap_wowdb — WoWDB pins on unknown maps
# ======================================================================

class TestCuratedPinForOffmapWowdb:
    def test_unknown_map_uses_curated_pin_in_same_zone(self):
        """Regression: WoWDB lists Gabbi on map 1535 (not any zone's map);
        the curated Orgrimmar pin is used instead."""
        v = {"name": "Gabbi", "npcID": 261262, "x": 28.6, "y": 14.3, "mapID": 1535}
        fix = ocl.curated_pin_for_offmap_wowdb(v, "Orgrimmar")
        assert fix == {"x": 48.5, "y": 81.2, "mapID": 85}

    def test_known_zone_map_keeps_wowdb_pin(self):
        v = {"name": "Gabbi", "npcID": 261262, "x": 10.0, "y": 10.0, "mapID": 85}
        assert ocl.curated_pin_for_offmap_wowdb(v, "Orgrimmar") is None

    def test_unlisted_sub_map_keeps_wowdb_pin(self, monkeypatch):
        """A real sub-map missing from MAPID_TO_ZONE (e.g. Chamber of Heart
        1473) is not 'off-map': WoWDB stays the source of truth."""
        monkeypatch.setitem(ocl.VENDOR_COORDS, "TestVendor",
                            {"npcID": 1, "x": 1.0, "y": 2.0, "mapID": 1473, "zone": "Chamber of Heart"})
        v = {"name": "TestVendor", "npcID": 1, "x": 50.1, "y": 66.9, "mapID": 1473}
        assert ocl.curated_pin_for_offmap_wowdb(v, "Chamber of Heart") is None

    def test_edge_coords_use_curated_pin(self, monkeypatch):
        monkeypatch.setitem(ocl.VENDOR_COORDS, "TestVendor",
                            {"npcID": 1, "x": 58.5, "y": 50.8, "mapID": 85, "zone": "Orgrimmar"})
        v = {"name": "TestVendor", "npcID": 1, "x": 99.9, "y": 12.1, "mapID": 85}
        assert ocl.curated_pin_for_offmap_wowdb(v, "Orgrimmar") == {"x": 58.5, "y": 50.8, "mapID": 85}

    def test_curated_pin_in_other_zone_is_ignored(self, monkeypatch):
        monkeypatch.setitem(ocl.VENDOR_COORDS, "TestVendor",
                            {"npcID": 1, "x": 1.0, "y": 2.0, "mapID": 85, "zone": "Orgrimmar"})
        v = {"name": "TestVendor", "npcID": 1, "x": 5.0, "y": 5.0, "mapID": 999999}
        assert ocl.curated_pin_for_offmap_wowdb(v, "Stormwind City") is None


# ======================================================================
# apply_wowdb_classification — Vendor (+ Shop) items become Vendor items
# ======================================================================

class TestWowdbShopAndVendor:
    def _run(self, monkeypatch, kinds):
        vendors = [{"name": "Dennia Silvertongue", "npcID": 256828, "mapID": 2393,
                    "x": 51.2, "y": 56.5, "zone": "Silvermoon City"}]
        monkeypatch.setattr(ocl, "wowdb_sources",
                            lambda did: {"kinds": kinds, "vendors": vendors})
        item = {"decorID": 12253, "name": "Sanctuary Chess Dark Queen", "sources": []}
        reclassified, _ = ocl.apply_wowdb_classification([item])
        return item, reclassified

    def test_shop_plus_vendor_becomes_vendor(self, monkeypatch):
        """Sanctuary Chess: WoWDB says Shop AND Vendor, and Wowhead's Sold By
        lists the vendors -> it is a Vendor item."""
        item, n = self._run(monkeypatch, ["Shop", "Vendor"])
        assert n == 1
        assert item["vendor"] == "Dennia Silvertongue"
        assert ocl.get_primary_source_type(item) == "Vendor"

    def test_vendor_with_other_kinds_is_untouched(self, monkeypatch):
        item, n = self._run(monkeypatch, ["Drop", "Vendor"])
        assert n == 0
        assert not item.get("vendor")

    def test_shop_only_is_untouched(self, monkeypatch):
        item, n = self._run(monkeypatch, ["Shop"])
        assert n == 0


# ======================================================================
# WoWDB placeholder vendor names / unfixable off-map pins
# ======================================================================

class TestWowdbPlaceholderNames:
    def test_known_placeholder_npc_gets_its_name(self, monkeypatch):
        monkeypatch.setattr(ocl, "wowdb_sources", lambda did: {"vendors": [
            {"name": "Unknown Vendor", "npcID": 256009, "mapID": 2393, "x": 43.1, "y": 55.4}]})
        assert ocl.wowdb_vendors(1)[0]["name"] == "Rendron"

    def test_unknown_placeholder_npc_is_kept(self, monkeypatch):
        monkeypatch.setattr(ocl, "wowdb_sources", lambda did: {"vendors": [
            {"name": "Unknown Vendor", "npcID": 1, "mapID": 2393, "x": 1.0, "y": 2.0}]})
        assert ocl.wowdb_vendors(1)[0]["name"] == "Unknown Vendor"


def test_no_vendor_pin_on_a_known_bad_map():
    """Generated data: no vendor (primary or alternate) is pinned on a map
    WoWDB is known to misplace vendors on, and none is a placeholder name."""
    import re
    from pathlib import Path
    text = (Path(ocl.__file__).resolve().parents[2] / "Data" / "CatalogData.lua").read_text(encoding="utf-8")
    for m in ocl.WOWDB_OFFMAP_UIMAPS:
        assert not re.search(r"x = [\d.]+, y = [\d.]+, zone = \"[^\"]+\", mapID = %d\b" % m, text), m
    assert "Unknown Vendor" not in text

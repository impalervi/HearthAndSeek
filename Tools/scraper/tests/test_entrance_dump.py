"""Tests for the in-game dungeon entrance dump: parse_entrance_dump.py and
output_catalog_lua.load_dumped_entrances()."""

import json

import output_catalog_lua as ocl
from parse_entrance_dump import normalize_entries


def _e(name, map_id, map_type, x, y, map_name="Somewhere"):
    return {"name": name, "journalInstanceID": 1, "mapID": map_id,
            "mapName": map_name, "mapType": map_type, "x": x, "y": y}


class TestNormalizeEntries:
    def test_lua_array_dict_is_ordered_and_deduped(self):
        raw = {"2": _e("B", 10, 3, 1.0, 2.0), "1": _e("A", 10, 3, 1.0, 2.0),
               "3": _e("B", 10, 3, 1.0, 2.0)}
        out = normalize_entries(raw)
        assert [e["name"] for e in out] == ["A", "B"]

    def test_entries_without_name_are_dropped(self):
        assert normalize_entries([{"mapID": 5, "x": 1, "y": 2}]) == []


class TestLoadDumpedEntrances:
    def _load(self, tmp_path, entries):
        p = tmp_path / "dump.json"
        p.write_text(json.dumps(entries), encoding="utf-8")
        return ocl.load_dumped_entrances(p)

    def test_zone_map_beats_continent_map(self, tmp_path):
        # Auchindoun: pinned on the Draenor continent (mapType 2) and on
        # Talador (zone 535, mapType 3) -> Talador.
        talador = next(m for m, z in ocl.MAPID_TO_ZONE.items() if z == "Talador")
        out = self._load(tmp_path, [
            _e("Auchindoun", 572, 2, 50.0, 60.0, "Draenor"),
            _e("Auchindoun", talador, 3, 46.4, 74.0, "Talador"),
        ])
        assert out["Auchindoun"] == ("Talador", 46.4, 74.0, talador)

    def test_unknown_map_falls_back_to_dump_map_name(self, tmp_path):
        out = self._load(tmp_path, [_e("Some Dungeon", 999999, 3, 10.0, 20.0, "New Zone")])
        assert out["Some Dungeon"] == ("New Zone", 10.0, 20.0, 999999)

    def test_missing_file_is_empty(self, tmp_path):
        assert ocl.load_dumped_entrances(tmp_path / "nope.json") == {}

    def test_curated_entrances_win(self):
        # The merge order used by the generator: curated last, so it wins.
        merged = {**{"Deadmines": ("Elsewhere", 1.0, 1.0, 1)}, **ocl.DUNGEON_ENTRANCES}
        assert merged["Deadmines"] == ocl.DUNGEON_ENTRANCES["Deadmines"]


def test_edge_pin_loses_to_real_pin(tmp_path):
    """Den of Nalorakk: a border marker on Eastern Plaguelands (x=99.8) must
    lose to the Zul'Aman pin."""
    p = tmp_path / "dump.json"
    p.write_text(json.dumps([
        _e("Den of Nalorakk", 23, 3, 99.8, 16.6, "Eastern Plaguelands"),
        _e("Den of Nalorakk", 2437, 3, 29.8, 84.5, "Zul'Aman"),
    ]), encoding="utf-8")
    assert ocl.load_dumped_entrances(p)["Den of Nalorakk"] == ("Zul'Aman", 29.8, 84.5, 2437)


def test_instance_named_like_its_zone_is_skipped(tmp_path):
    """City of Threads is both a dungeon and the outdoor city it's in; an
    entrance under that name would reroute the city's vendors."""
    city = next(m for m, z in ocl.MAPID_TO_ZONE.items() if z == "City of Threads")
    p = tmp_path / "dump.json"
    p.write_text(json.dumps([_e("City of Threads", city, 3, 44.2, 11.9, "City of Threads")]),
                 encoding="utf-8")
    assert "City of Threads" not in ocl.load_dumped_entrances(p)

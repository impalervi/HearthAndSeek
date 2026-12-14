"""Unit tests for the Wowhead NPC-page coordinate parser used to give every
decor vendor seller map coordinates (Tools/scraper/enrich_catalog.py:
parse_mapper_zone_coords / _densest_sighting). Pure Python, no network.

Run:  pytest Tests/test_mapper_coords.py -q
"""
import json
import os
import sys

import pytest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "Tools", "scraper"))

ec = pytest.importorskip("enrich_catalog")


def page(mapper: dict) -> str:
    """Wrap a mapper dict the way Wowhead embeds it in an NPC page."""
    return "<script>var a=1; g_mapperData = %s;var b=2;</script>" % json.dumps(mapper)


def layer(points):
    return {"count": len(points), "coords": [list(p) for p in points]}


class TestParse:
    def test_single_tight_cluster(self):
        pts = [(50.0, 50.0), (50.2, 50.1), (49.9, 50.2), (50.1, 49.8)]
        r = ec.parse_mapper_zone_coords(page({"1519": [layer(pts)]}))
        assert set(r) == {1519}
        assert abs(r[1519]["x"] - 50.0) < 0.5 and abs(r[1519]["y"] - 50.0) < 0.5

    def test_two_clusters_picks_bigger_never_the_gap(self):
        # 3 sightings near (20,20), 6 near (80,80). A per-axis median would land
        # near (80,80)-ish or mid; densest must be a REAL point in the big one,
        # and must never be the empty midpoint (~50,50).
        small = [(20.0, 20.0), (20.5, 20.0), (20.0, 20.5)]
        big = [(80.0, 80.0), (80.4, 80.0), (80.0, 80.4), (79.8, 80.2), (80.2, 79.8), (80.1, 80.1)]
        r = ec.parse_mapper_zone_coords(page({"7": [layer(small + big)]}))
        x, y = r[7]["x"], r[7]["y"]
        assert (x, y) in [tuple(p) for p in big]      # an actual big-cluster sighting
        assert not (40 < x < 60 and 40 < y < 60)       # not the gap

    def test_roaming_blob_lands_inside_not_on_fringe(self):
        # A patrol blob plus one fringe sighting listed FIRST (what a
        # "first point" method would have picked).
        fringe = [(10.0, 10.0)]
        blob = [(40 + dx, 50 + dy) for dx in (0, 1, 2) for dy in (0, 1, 2)]
        r = ec.parse_mapper_zone_coords(page({"99": [layer(fringe + blob)]}))
        assert (r[99]["x"], r[99]["y"]) != (10.0, 10.0)
        assert 39 <= r[99]["x"] <= 43 and 49 <= r[99]["y"] <= 53

    def test_multiple_zones_each_resolved(self):
        r = ec.parse_mapper_zone_coords(page({
            "84": [layer([(60.0, 70.0)])],
            "85": [layer([(30.0, 40.0)])],
        }))
        assert r[84] == {"x": 60.0, "y": 70.0}
        assert r[85] == {"x": 30.0, "y": 40.0}

    def test_layers_unioned_within_zone(self):
        # Two floors of one zone: the denser floor wins.
        r = ec.parse_mapper_zone_coords(page({"12": [
            layer([(10.0, 10.0)]),
            layer([(70.0, 70.0), (70.2, 70.0), (70.0, 70.2)]),
        ]}))
        assert abs(r[12]["x"] - 70.0) < 0.5

    def test_junk_keys_and_empty_layers_skipped(self):
        r = ec.parse_mapper_zone_coords(page({
            "notanint": [layer([(1.0, 2.0)])],
            "5": [{"count": 0, "coords": []}],
            "6": [{"count": 1, "coords": [["x", "y"], [3.0]]}],
        }))
        assert r == {}

    @pytest.mark.parametrize("html", ["", None, "<html>no mapper here</html>",
                                      "g_mapperData = {not json};"])
    def test_absent_or_broken_mapper_is_empty(self, html):
        assert ec.parse_mapper_zone_coords(html) == {}

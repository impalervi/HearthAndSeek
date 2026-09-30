"""Unit tests for the WoWDB decor-page vendor parser
(Tools/scraper/scrape_wowdb.py: parse_item_vendors). Pure, no network.

Run:  pytest Tests/test_wowdb_vendors.py -q
"""
import glob
import os
import sys

import pytest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(REPO, "Tools", "scraper"))
S = pytest.importorskip("scrape_wowdb")


def vendor(npc, name, *, badge=None, zone=None, mapid=None, x=None, y=None):
    """One vendor entry, mirroring housing.wowdb.com markup."""
    b = ""
    if badge:
        # Real badges carry HTML inside the title attribute.
        b = ('<span class="badge bg-success ms-1" data-bs-toggle="tooltip" '
             'data-bs-html="true" title="<strong>Horde:</strong> Friendly<br/>'
             '<em class=\'text-danger\'>Faction data is incomplete.</em>">'
             f'{badge}</span>')
    z = f'<span class="text-light"> ({zone})</span>' if zone else ""
    m = ""
    if mapid is not None:
        m = (f'<div class="mt-3 ms-4 vendor-map-wrapper" data-map-id="{mapid}" '
             f'data-coord-x="{x}" data-coord-y="{y}" data-vendor-name="{name}">')
    return (f'<div class="mb-3"><i class="bi bi-shop me-2"></i>'
            f'<span class="text-light">Vendor: </span>'
            f'<a href="https://beta.wowdb.com/npcs/{npc}" target="_blank" class="text-info">'
            f' {name} <i class="bi bi-box-arrow-up-right"></i></a>{b}{z}{m}</div>')


def page(*vendors, related_card=True):
    card = ""
    if related_card:
        # A RELATED decor card further down the page, with its own vendor.
        card = ('<div class="card-body"><div class="mt-2 ms-1 item-card-sources">'
                '<img alt="Vendor" class="source-icon" title="Vendor">'
                '<a href="https://beta.wowdb.com/npcs/79812">Moz&#x27;def</a>'
                '<span class="text-light">Vendor: </span>'
                '<a href="https://beta.wowdb.com/npcs/99999" target="_blank"> Decoy '
                '<i></i></a></div></div>')
    return ('<html><h5 class="text-primary">Sources</h5>' + "".join(vendors)
            + card + "</html>")


class TestParseItemVendors:
    def test_single_vendor_full_entry(self):
        vs = S.parse_item_vendors(page(vendor(
            87015, "Kil&#x27;rip", badge="H", zone="Frostwall",
            mapid=525, x=48.0, y=66.0)))
        assert vs == [{"npcID": 87015, "name": "Kil'rip", "faction": "Horde",
                       "zone": "Frostwall", "mapID": 525, "x": 48.0, "y": 66.0}]

    def test_related_item_card_vendors_never_attributed(self):
        # Moz'def / Decoy sell a DIFFERENT (related) decor shown as a card.
        vs = S.parse_item_vendors(page(vendor(87015, "Kil'rip", mapid=525, x=48, y=66)))
        assert [v["npcID"] for v in vs] == [87015]

    def test_multiple_vendors_each_keep_their_own_location(self):
        vs = S.parse_item_vendors(page(
            vendor(1, "Alpha", badge="A", zone="Stormwind City", mapid=84, x=10.0, y=20.0),
            vendor(2, "Beta", badge="H", zone="Orgrimmar", mapid=85, x=30.0, y=40.0),
        ))
        assert [(v["npcID"], v["faction"], v["mapID"], v["x"]) for v in vs] == [
            (1, "Alliance", 84, 10.0), (2, "Horde", 85, 30.0)]

    def test_vendor_without_location(self):
        vs = S.parse_item_vendors(page(vendor(5, "Nomad", zone="Somewhere")))
        assert vs[0]["mapID"] is None and vs[0]["x"] is None
        assert vs[0]["faction"] is None

    def test_next_vendors_map_not_borrowed(self):
        # First vendor has no map; the second's map must not leak onto it.
        vs = S.parse_item_vendors(page(
            vendor(1, "NoMap"), vendor(2, "HasMap", mapid=627, x=43.5, y=49.6)))
        assert vs[0]["mapID"] is None and vs[1]["mapID"] == 627

    @pytest.mark.parametrize("html", ["", None, "<html>no sources</html>",
                                      "<!-- 404 -->"])
    def test_no_sources_is_empty(self, html):
        assert S.parse_item_vendors(html) == []


def kind(label, text="x"):
    return f'<div class="mb-3"><span class="text-light">{label}: </span>{text}</div>'


ITEM_INFO = ('<h5 class="card-title mb-0"><i class="bi bi-info-circle me-2"></i>'
             'Item Information</h5>' + kind("Category") + kind("Culture") + kind("Size"))


class TestSourceKinds:
    def test_vendor_only(self):
        html = '<h5 class="text-primary">Sources</h5>' + vendor(1, "A") + ITEM_INFO
        assert S.parse_item_source_kinds(html) == ["Vendor"]

    def test_quest_plus_vendor(self):
        html = ('<h5 class="text-primary">Sources</h5>' + kind("Quest", "The Traitor's True Name")
                + vendor(85950, "Trader Caerel") + ITEM_INFO)
        assert S.parse_item_source_kinds(html) == ["Quest", "Vendor"]

    def test_item_information_labels_never_count(self):
        # Category / Culture / Size live AFTER the Sources block.
        html = '<h5 class="text-primary">Sources</h5>' + kind("Shop") + ITEM_INFO
        assert S.parse_item_source_kinds(html) == ["Shop"]

    def test_unknown_labels_ignored_and_empty_page(self):
        html = '<h5 class="text-primary">Sources</h5>' + kind("Requirement") + ITEM_INFO
        assert S.parse_item_source_kinds(html) == []
        assert S.parse_item_source_kinds("") == []


def test_real_cached_page_if_present():
    """Blackrock Strongbox (decor 1322): sold only by Kil'rip (Frostwall),
    shown on Frostfire Ridge (525). Its page also carries a related-item card
    sold by Moz'def, which must be ignored."""
    hits = glob.glob(os.path.join(REPO, "Tools", "scraper", "data", "wowdb_cache",
                                  "housing_wowdb_com_decor_1322__*.html"))
    if not hits:
        pytest.skip("WoWDB cache not present")
    with open(hits[0], encoding="utf-8", errors="replace") as fh:
        vs = S.parse_item_vendors(fh.read())
    assert [(v["npcID"], v["faction"], v["mapID"]) for v in vs] == [(87015, "Horde", 525)]

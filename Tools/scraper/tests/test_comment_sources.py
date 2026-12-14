"""Tests for comment-derived sources as a FALLBACK to deterministic data:

  * scrape_wowdb parsing of WoWDB Encounter / Drop / Treasure source details
    and its --cache-only (offline) mode
  * output_catalog_lua deterministic fallbacks (WoWDB encounter, Wowhead NPC
    vendor, Wowhead "contained in item", WoWDB drop text), comment_sources
    application (applied vs superseded) and EXPANSION_OVERRIDES as a fallback
  * suggest_comment_sources: comment parsing (saved Wowhead fixtures),
    candidate selection, caching rules (BLOCKED never cached)

All HTTP is mocked; an unpatched request fails the test.
"""

import json
from pathlib import Path

import pytest
import requests

import output_catalog_lua as ocl
import pipeline_http
import scrape_wowdb
import suggest_comment_sources as scs
import wowhead_http

FIXTURES = Path(__file__).resolve().parent / "fixtures" / "wowhead_comments"


@pytest.fixture(autouse=True)
def no_network(monkeypatch):
    def fail(url, *a, **kw):
        raise AssertionError(f"real network request attempted: {url}")

    monkeypatch.setattr(requests, "get", fail)
    monkeypatch.setattr(pipeline_http.time, "sleep", lambda s: None)
    monkeypatch.setattr(scs.time, "sleep", lambda s: None)
    pipeline_http.reset_health()
    wowhead_http.reset_block_counter()
    yield
    pipeline_http.reset_health()
    wowhead_http.reset_block_counter()


@pytest.fixture
def wowdb(monkeypatch):
    """Replace wowdb_vendors.json with an in-memory dict."""
    data: dict = {}
    monkeypatch.setattr(ocl, "_WOWDB", data)
    return data


def _page(lv_statement: str) -> str:
    """A real-looking Wowhead item page around a saved lv_comments0 statement."""
    return ("<html><script>g_items[1] = {};</script>" + " " * 5000
            + "<script>" + lv_statement + "\n</script></html>")


def _fixture(item_id: int) -> str:
    text = (FIXTURES / f"item_{item_id}_lv_comments0.js").read_text(encoding="utf-8")
    return text.split("\n", 1)[1]  # drop the provenance comment line


# ======================================================================
# scrape_wowdb: Encounter / Drop details
# ======================================================================

_SOURCES = ('<h5 class="text-primary">Sources</h5>{body}'
            '<h5 class="text-primary">Item Information</h5>')


def _wowdb_page(*entries: str) -> str:
    return _SOURCES.format(body="".join(
        f'<div class="mb-3"><i class="bi bi-box me-2"></i>{e}</div>' for e in entries))


class TestWowdbDetails:
    def test_encounter_instance_and_boss(self):
        html = _wowdb_page(
            '<span class="text-light">Encounter: </span>\n   '
            '<span class="text-light">Auchindoun - Teron&#x27;gor</span>')
        assert scrape_wowdb.parse_item_encounters(html) == [
            {"instance": "Auchindoun", "boss": "Teron'gor", "zone": None}]
        assert scrape_wowdb.parse_item_drops(html) == []

    def test_encounter_with_zone_span(self):
        html = _wowdb_page(
            '<span class="text-light">Encounter: </span>'
            '<span class="text-light">Neltharus - Warlord Sargha</span> '
            '<span class="text-light"> (Neltharus)</span>')
        assert scrape_wowdb.parse_item_encounters(html) == [
            {"instance": "Neltharus", "boss": "Warlord Sargha", "zone": "Neltharus"}]

    def test_drop_text_kept_verbatim(self):
        html = _wowdb_page(
            '<span class="text-light">Drop: </span>'
            '<span class="text-light">Self-Assembling Homeware Kit (Mechagon)</span>',
            '<span class="text-light">Treasure: </span>'
            '<span class="text-light">Stone Vat</span>'
            '<span class="text-light"> (Eversong Woods)</span>')
        assert scrape_wowdb.parse_item_drops(html) == [
            {"kind": "Drop", "text": "Self-Assembling Homeware Kit (Mechagon)", "zone": None},
            {"kind": "Treasure", "text": "Stone Vat", "zone": "Eversong Woods"}]

    def test_related_cards_ignored(self):
        html = (_wowdb_page('<span class="text-light">Drop: </span>'
                            '<span class="text-light">Mine</span>')
                + '<span class="text-light">Encounter: </span>'
                  '<span class="text-light">Other - Boss</span>')
        assert scrape_wowdb.parse_item_encounters(html) == []

    def test_cache_only_never_fetches(self, monkeypatch, tmp_path):
        monkeypatch.setattr(scrape_wowdb, "CACHE_DIR", tmp_path)
        monkeypatch.setattr(scrape_wowdb, "_cache_only", True)
        monkeypatch.setattr(scrape_wowdb, "_cache_misses", 0)
        monkeypatch.setattr(scrape_wowdb, "_consecutive_failures", 0)
        assert scrape_wowdb.fetch_page("https://housing.wowdb.com/decor/1/") is None
        assert scrape_wowdb._cache_misses == 1
        assert scrape_wowdb._consecutive_failures == 0  # not a "failure"
        url = "https://housing.wowdb.com/decor/2/"
        scrape_wowdb.cache_key(url).write_text("cached", encoding="utf-8")
        assert scrape_wowdb.fetch_page(url) == "cached"

    def test_vendor_phase_writes_details(self, monkeypatch, tmp_path):
        monkeypatch.setattr(scrape_wowdb, "VENDORS_OUTPUT", tmp_path / "v.json")
        cat = tmp_path / "cat.json"
        cat.write_text(json.dumps([{"decorID": 8178}, {"decorID": 1}]), encoding="utf-8")
        monkeypatch.setattr(scrape_wowdb, "CATALOG_PATH", cat)
        pages = {8178: _wowdb_page('<span class="text-light">Encounter: </span>'
                                   '<span class="text-light">Auchindoun - Teron&#x27;gor</span>'),
                 1: _wowdb_page()}
        monkeypatch.setattr(scrape_wowdb, "fetch_page",
                            lambda url: pages[int(url.rstrip("/").rsplit("/", 1)[1])])
        scrape_wowdb.scrape_vendors()
        out = json.loads((tmp_path / "v.json").read_text(encoding="utf-8"))
        assert out["8178"]["encounters"][0]["boss"] == "Teron'gor"
        assert out["8178"]["kinds"] == ["Encounter"]
        assert "encounters" not in out["1"] and "drops" not in out["1"]


# ======================================================================
# output_catalog_lua: real-source detection + deterministic fallbacks
# ======================================================================

class TestHasRealSource:
    @pytest.mark.parametrize("item", [
        {"sources": []},
        {"sources": [{"type": "Unknown", "value": "Promotion"}]},
        {"vendor": "World Vendors", "sources": [{"type": "Vendor", "value": "World Vendors"}]},
        {"vendor": "Eastern Kingdoms World Vendors",
         "sources": [{"type": "Vendor", "value": "Eastern Kingdoms World Vendors"}]},
    ])
    def test_placeholders_are_not_real(self, item):
        assert not ocl.has_real_source(item)

    @pytest.mark.parametrize("item", [
        {"vendor": "Richmond"},
        {"quest": "A Quest"},
        {"sources": [{"type": "Drop", "value": "Boss"}]},
        {"sources": [{"type": "Game Mode", "value": "Talebound"}]},
        {"sources": [{"type": "Category", "value": "Prey"}]},
        {"sourceTextRaw": "|cFFFFD200In-Game Shop|r"},
    ])
    def test_real_sources(self, item):
        assert ocl.has_real_source(item)


class TestDeterministicFallbacks:
    def _run(self, item, extra=None, dennia_verified=()):
        item.setdefault("itemID", 1)
        return ocl.apply_deterministic_source_fallbacks(
            [item], {1: extra or {}}, set(dennia_verified))

    def test_wowdb_encounter_becomes_drop(self, wowdb, monkeypatch):
        monkeypatch.setattr(ocl, "_BOSS_DUMP", [
            {"bossName": "Teron'gor", "instanceName": "Auchindoun"}])
        wowdb["8178"] = {"kinds": ["Encounter"], "vendors": [],
                         "encounters": [{"instance": "Auchindoun", "boss": "teron'gor"}]}
        item = {"decorID": 8178, "sources": []}
        self._run(item)
        assert ocl.get_primary_source_type(item) == "Drop"
        # EJ spelling from boss_dump.json; the instance is the zone
        assert item["sources"][0]["value"] == "Teron'gor"
        assert item["zone"] == "Auchindoun"

    def test_container_becomes_treasure_with_wowdb_zone(self, wowdb):
        wowdb["2324"] = {"kinds": ["Drop"], "vendors": [], "drops": [
            {"kind": "Drop", "text": "Self-Assembling Homeware Kit (Mechagon)", "zone": None}]}
        item = {"decorID": 2324, "sources": []}
        extra = {"additionalSources": [
            {"sourceType": "Unknown(3)", "sourceDetail": "Self-Assembling Homeware Kit"},
            {"sourceType": "Unknown(None)"}]}
        self._run(item, extra)
        assert item["sources"][0] == {"type": "Treasure",
                                      "value": "Self-Assembling Homeware Kit"}
        assert item["zone"] == "Mechagon"

    def test_npc_promoted_over_placeholder_vendor_using_wowdb(self, wowdb):
        wowdb["2241"] = {"kinds": ["Vendor"], "vendors": [
            {"npcID": 13217, "name": "Thanthaldis Snowgleam", "faction": "Alliance",
             "zone": "Hillsbrad Foothills", "mapID": 25, "x": 44.8, "y": 46.4}]}
        item = {"decorID": 2241, "vendor": "Eastern Kingdoms World Vendors",
                "sources": [{"type": "Vendor", "value": "Eastern Kingdoms World Vendors"}]}
        extra = {"additionalSources": [
            {"sourceType": "NPC", "sourceDetail": "Thanthaldis Snowgleam", "sourceID": 13217}]}
        self._run(item, extra)
        assert item["vendor"] == "Thanthaldis Snowgleam"
        assert item["npcID"] == 13217
        assert (item["npcX"], item["npcY"], item["zone"]) == (44.8, 46.4, "Hillsbrad Foothills")
        assert item["faction"] == "alliance"
        assert item["sources"] == [{"type": "Vendor", "value": "Thanthaldis Snowgleam"}]

    def test_npc_needs_vendor_evidence(self, wowdb):
        wowdb["5"] = {"kinds": ["Drop"], "vendors": []}
        item = {"decorID": 5, "sources": [{"type": "Unknown", "value": "Promotion"}]}
        extra = {"additionalSources": [
            {"sourceType": "NPC", "sourceDetail": "Somebody", "sourceID": 9}]}
        assert self._run(item, extra) == {}
        assert not item.get("vendor")

    def test_unverified_dennia_skipped_for_richmond(self, wowdb):
        wowdb["23706"] = {"kinds": ["Vendor"], "vendors": []}
        item = {"decorID": 23706, "sources": [{"type": "Unknown", "value": "Promotion"}]}
        extra = {"additionalSources": [
            {"sourceType": "NPC", "sourceDetail": "Dennia Silvertongue", "sourceID": 256828,
             "zone": "Silvermoon City", "coords": {"x": 51, "y": 56.4}},
            {"sourceType": "NPC", "sourceDetail": "Richmond", "sourceID": 267859,
             "zone": "Silvermoon City", "coords": {"x": 39.4, "y": 59.2}}]}
        self._run(item, extra)
        assert item["vendor"] == "Richmond"
        assert (item["npcX"], item["npcY"]) == (39.4, 59.2)
        item2 = {"decorID": 23706, "sources": []}
        self._run(item2, extra, dennia_verified={23706})
        assert item2["vendor"] == "Dennia Silvertongue"

    def test_items_with_phase7_vendors_untouched(self, wowdb):
        wowdb["9"] = {"kinds": ["Vendor"], "vendors": []}
        item = {"decorID": 9, "vendor": "World Vendors", "_allVendors": [{"name": "A"}],
                "sources": [{"type": "Vendor", "value": "World Vendors"}]}
        extra = {"additionalSources": [
            {"sourceType": "NPC", "sourceDetail": "Echo", "sourceID": 1}]}
        assert self._run(item, extra) == {}
        assert item["vendor"] == "World Vendors"

    def test_real_source_never_touched(self, wowdb):
        wowdb["7"] = {"kinds": ["Encounter"], "vendors": [],
                      "encounters": [{"instance": "X", "boss": "Y"}]}
        item = {"decorID": 7, "vendor": "Real Vendor",
                "sources": [{"type": "Vendor", "value": "Real Vendor"}]}
        assert self._run(item) == {}
        assert item["sources"] == [{"type": "Vendor", "value": "Real Vendor"}]

    def test_wowdb_drop_text(self, wowdb):
        wowdb["11754"] = {"kinds": ["Drop"], "vendors": [], "drops": [
            {"kind": "Drop", "text": "Highmountain Tauren Paragon Chest", "zone": None}]}
        wowdb["1261"] = {"kinds": ["Drop"], "vendors": [], "drops": [
            {"kind": "Drop", "text": "Twitch drop (Feb 26 to Mar 24)", "zone": None}]}
        chest = {"decorID": 11754, "sources": []}
        other = {"decorID": 1261, "sources": []}
        ocl.apply_deterministic_source_fallbacks([chest, other], {}, set())
        assert chest["sources"][0]["type"] == "Treasure"
        assert other["sources"][0] == {"type": "Drop",
                                       "value": "Twitch drop (Feb 26 to Mar 24)"}
        assert not other.get("zone")


class TestCommentSources:
    ENTRY = {"sources": [{"type": "Vendor", "value": "Cravitz Lorent"}],
             "vendor": "Cravitz Lorent", "npcID": 245183, "zone": "Murder Row",
             "evidence": {"url": "u", "ratings": [88], "excerpt": "e",
                          "checked": "2026-12-12"}}

    def test_applied_when_no_deterministic_source(self):
        item = {"decorID": 2523, "name": "Painting", "sources": []}
        applied, superseded = ocl.apply_comment_sources([item], {2523: self.ENTRY})
        assert (applied, superseded) == ([2523], [])
        assert item["vendor"] == "Cravitz Lorent" and item["npcID"] == 245183
        assert item["zone"] == "Murder Row"
        assert "evidence" not in item

    def test_zone_only_when_item_has_none(self):
        item = {"decorID": 2523, "sources": [], "zone": "Somewhere"}
        ocl.apply_comment_sources([item], {2523: self.ENTRY})
        assert item["zone"] == "Somewhere"

    def test_superseded_and_disagreement_warned(self, caplog):
        item = {"decorID": 10887, "name": "Tower", "zone": "Operation: Mechagon",
                "sources": [{"type": "Drop", "value": "King Mechagon"}]}
        entry = {"sources": [{"type": "Drop", "value": "Operation: Mechagon"}],
                 "zone": "Operation: Mechagon"}
        with caplog.at_level("INFO"):
            applied, superseded = ocl.apply_comment_sources([item], {10887: entry})
        assert (applied, superseded) == ([], [10887])
        assert item["sources"] == [{"type": "Drop", "value": "King Mechagon"}]
        assert any("DISAGREES" in r.message and r.levelname == "WARNING"
                   for r in caplog.records)

    def test_superseded_agreeing_entry_fills_missing_zone(self, caplog):
        item = {"decorID": 1, "sources": [{"type": "Treasure", "value": "Kit"}]}
        entry = {"sources": [{"type": "Treasure", "value": "kit"}], "zone": "Mechagon"}
        with caplog.at_level("INFO"):
            ocl.apply_comment_sources([item], {1: entry})
        assert item["zone"] == "Mechagon"
        assert not any(r.levelname == "WARNING" for r in caplog.records)

    def test_shipped_file_is_valid(self):
        entries = ocl.load_comment_sources()
        assert entries, "data/comment_sources.json missing or empty"
        for did, e in entries.items():
            assert e.get("sources") and e["sources"][0].get("type"), did
            ev = e.get("evidence") or {}
            assert ev.get("url", "").startswith("https://www.wowhead.com/item="), did
            assert ev.get("ratings") and max(ev["ratings"]) >= 5, did
            assert ev.get("excerpt") and ev.get("checked"), did
            assert set(e) <= {"name", "itemID", "zone", "evidence",
                              *ocl.COMMENT_SOURCE_FIELDS}, did


class TestExpansionOverrideFallback:
    def test_override_used_only_when_unknown(self, monkeypatch):
        monkeypatch.setitem(ocl.EXPANSION_OVERRIDES, 999999, "Legion")
        assert ocl.get_expansion({"decorID": 999999}) == "Legion"
        assert ocl.get_expansion({"decorID": 999999, "zone": "Stormwind City"}) == "Classic"


# ======================================================================
# suggest_comment_sources
# ======================================================================

class TestCommentParsing:
    def test_kit_page_with_replies(self):
        comments = scs.parse_comments(_page(_fixture(246697)))
        top = comments[0]
        assert top["rating"] == 74 and not top["reply"] and top["replies"] > 0
        assert top["date"] and top["user"] == "Toadiferous"
        assert "Mechagon dailies" in top["body"]
        replies = [c for c in comments if c["reply"]]
        assert replies and all(c["date"] for c in replies)  # creationdate
        assert scs.comment_refs(top["body"])[:1] == ["item=166846"]

    def test_empty_comment_list(self):
        html = _page(_fixture(253481))
        assert scs.is_real_item_page(html)
        assert scs.parse_comments(html) == []

    def test_no_block(self):
        assert scs.parse_comments("<html></html>") == []

    def test_refs_from_urls(self):
        body = "sold by [url=https://www.wowhead.com/npc=236861/cravitz-lorent]x[/url] [npc=13217]"
        assert scs.comment_refs(body) == ["npc=13217", "npc=236861"]

    def test_min_rating_filter_and_order(self):
        comments = scs.parse_comments(_page(_fixture(245320)))
        cand = scs.build_candidate({"name": "Lamp", "itemID": 245320}, comments, 5)
        ratings = [c["rating"] for c in cand["comments"]]
        assert ratings == sorted(ratings, reverse=True) and min(ratings) >= 5
        assert ratings[0] == 87
        assert cand["url"] == "https://www.wowhead.com/item=245320#comments"


class TestCandidateSelection:
    LUA = ('NS.CatalogData.Items = {\n'
           '    [1] = {\n        decorID = 1,\n        name = "A \\"x\\"",\n'
           '        sourceType = "Other",\n        itemID = 11,\n    },\n'
           '    [2] = {\n        decorID = 2,\n        name = "B",\n'
           '        sourceType = "Other",\n        itemID = 12,\n'
           '        sourceDetail = "Talebound",\n        zone = "Talebound",\n    },\n'
           '    [3] = {\n        decorID = 3,\n        name = "C",\n'
           '        sourceType = "Vendor",\n        itemID = 13,\n'
           '        sourceDetail = "V",\n    },\n'
           '    [4] = {\n        decorID = 4,\n        name = "D",\n'
           '        sourceType = "Other",\n        itemID = 14,\n    },\n'
           '}\n')

    def test_select(self):
        items = scs.parse_catalog_items(self.LUA)
        assert items[0]["name"] == 'A "x"' and items[0]["itemID"] == 11
        assert [i["decorID"] for i in scs.select_candidates(items, {4})] == [1]
        assert [i["decorID"] for i in scs.select_candidates(items, set(), True)] == [1, 3, 4]
        assert [i["decorID"] for i in scs.select_candidates(items, set(), ids={2})] == [2]


class TestCommentFetch:
    @pytest.fixture
    def cache(self, monkeypatch, tmp_path):
        monkeypatch.setattr(scs, "CACHE_DIR", tmp_path)
        return tmp_path

    def _fetch_returns(self, monkeypatch, value):
        calls = []

        def fake(url, **kw):
            calls.append(url)
            return value
        monkeypatch.setattr(wowhead_http, "fetch", fake)
        return calls

    def test_real_page_cached(self, monkeypatch, cache):
        calls = self._fetch_returns(monkeypatch, _page(_fixture(274736)))
        comments, status = scs.get_item_comments(274736)
        assert status == "fetched" and comments[0]["rating"] == 5
        assert calls == ["https://www.wowhead.com/item=274736"]
        cached = json.loads((cache / "item_comments_274736.json").read_text(encoding="utf-8"))
        assert cached["comments"] == comments
        # second call is served from the cache
        monkeypatch.setattr(wowhead_http, "fetch", lambda url, **kw: pytest.fail("refetched"))
        assert scs.get_item_comments(274736) == (comments, "cached")

    def test_blocked_never_cached(self, monkeypatch, cache):
        self._fetch_returns(monkeypatch, wowhead_http.BLOCKED)
        assert scs.get_item_comments(1) == (None, "blocked")
        assert not list(cache.iterdir())

    def test_blocked_force_keeps_previous_cache(self, monkeypatch, cache):
        scs.cache_put(2, {"itemID": 2, "comments": [{"rating": 9, "body": "b"}]})
        before = (cache / "item_comments_2.json").read_text(encoding="utf-8")
        self._fetch_returns(monkeypatch, wowhead_http.BLOCKED)
        comments, status = scs.get_item_comments(2, force=True)
        assert status == "blocked" and comments == [{"rating": 9, "body": "b"}]
        assert (cache / "item_comments_2.json").read_text(encoding="utf-8") == before

    def test_hollow_page_not_cached(self, monkeypatch, cache):
        self._fetch_returns(monkeypatch, "<html>tiny</html>")
        assert scs.get_item_comments(3) == (None, "no-page")
        assert not list(cache.iterdir())

    def test_404_cached_empty(self, monkeypatch, cache):
        self._fetch_returns(monkeypatch, None)
        assert scs.get_item_comments(4) == ([], "not-found")
        assert json.loads((cache / "item_comments_4.json").read_text(
            encoding="utf-8"))["notFound"] is True

    def test_main_writes_candidates(self, monkeypatch, cache, tmp_path):
        lua = tmp_path / "CatalogData.lua"
        lua.write_text(TestCandidateSelection.LUA, encoding="utf-8")
        monkeypatch.setattr(scs, "LUA_CATALOG", lua)
        monkeypatch.setattr(scs, "OUTPUT_FILE", tmp_path / "out.json")
        monkeypatch.setattr(scs, "COMMENT_SOURCES_JSON", tmp_path / "none.json")
        monkeypatch.setattr(wowhead_http, "report_health_at_exit", lambda stage: None)
        self._fetch_returns(monkeypatch, _page(_fixture(246697)))
        assert scs.main([]) == 0
        out = json.loads((tmp_path / "out.json").read_text(encoding="utf-8"))
        assert set(out["items"]) == {"1", "4"}
        assert all(c["rating"] >= 5 for c in out["items"]["1"]["comments"])
        assert out["metadata"]["fetch"] == {"fetched": 2}


class TestPipelineWiring:
    @pytest.fixture
    def rp(self):
        try:
            import run_pipeline
        except FileNotFoundError:  # no dev.config.json in this checkout
            pytest.skip("run_pipeline needs dev.config.json")
        return run_pipeline

    def _names(self, rp, *argv):
        import sys
        old = sys.argv
        sys.argv = ["run_pipeline.py", *argv]
        try:
            return [n for n, *_ in rp.get_stages_to_run(rp.parse_args())]
        finally:
            sys.argv = old

    def test_opt_in_only(self, rp):
        assert "suggest_comment_sources" not in self._names(rp)
        assert "suggest_comment_sources" not in self._names(rp, "--generate-only")
        assert self._names(rp, "--generate-only", "--suggest-comment-sources")[-1] == \
            "suggest_comment_sources"
        assert self._names(rp, "--suggest-comment-sources")[-1] == "suggest_comment_sources"
        assert self._names(rp, "--only", "suggest_comment_sources") == ["suggest_comment_sources"]

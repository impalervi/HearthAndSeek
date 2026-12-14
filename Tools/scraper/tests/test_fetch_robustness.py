"""Tests for pipeline fetch robustness (2026-12-12 DNS-outage fixes):

  * bounded transient retries (network error / 5xx) in pipeline_http,
    wowhead_http.fetch and scrape_wowdb.fetch_page
  * BLOCKED / failed fetches fall back to the previously cached value or the
    previous output entry instead of dropping / emptying the item
  * per-stage HEALTH reporting + run_pipeline's PIPELINE HEALTH aggregation

All HTTP is mocked (requests.get is patched; an unpatched call fails the
test) and every cache / output path is redirected into tmp_path.
"""

import json
import subprocess
import sys
from pathlib import Path

import pytest
import requests

import pipeline_http
import wowhead_http
import scrape_wowdb

SCRAPER_DIR = Path(__file__).resolve().parent.parent


# ======================================================================
# Helpers / fixtures
# ======================================================================

class FakeResponse:
    def __init__(self, status_code=200, text="", headers=None, json_data=None):
        self.status_code = status_code
        self.text = text
        self.headers = headers or {}
        self._json = json_data

    def json(self):
        if self._json is None:
            raise ValueError("no json")
        return self._json


def script_get(monkeypatch, outcomes):
    """Patch requests.get to return/raise `outcomes` in order. Returns the
    list of URLs requested."""
    calls = []
    queue = list(outcomes)

    def fake_get(url, headers=None, timeout=None):
        calls.append(url)
        assert queue, f"unexpected extra request to {url}"
        nxt = queue.pop(0)
        if isinstance(nxt, BaseException):
            raise nxt
        return nxt

    monkeypatch.setattr(requests, "get", fake_get)
    return calls


@pytest.fixture(autouse=True)
def isolated(monkeypatch):
    """No real network, no real sleeping, fresh counters, no atexit hooks."""
    def no_network(url, *a, **kw):
        raise AssertionError(f"real network request attempted: {url}")

    monkeypatch.setattr(requests, "get", no_network)
    sleeps = []
    monkeypatch.setattr(pipeline_http.time, "sleep", lambda s: sleeps.append(s))
    monkeypatch.setattr(pipeline_http, "report_health_at_exit", lambda stage: None)
    monkeypatch.setattr(wowhead_http, "report_health_at_exit", lambda stage: None)
    pipeline_http.reset_health()
    wowhead_http.reset_block_counter()
    monkeypatch.setattr(scrape_wowdb, "_consecutive_failures", 0)
    yield sleeps
    pipeline_http.reset_health()
    wowhead_http.reset_block_counter()


def counts():
    return dict(pipeline_http.HEALTH.counts)


# ======================================================================
# pipeline_http.get_with_retries
# ======================================================================

class TestGetWithRetries:
    def test_network_blip_recovers(self, monkeypatch, isolated):
        calls = script_get(monkeypatch, [
            requests.ConnectionError("getaddrinfo failed"),
            requests.Timeout("read timed out"),
            FakeResponse(200, "ok"),
        ])
        resp, err, used = pipeline_http.get_with_retries("https://x/1")
        assert resp.status_code == 200 and err is None and used == 2
        assert len(calls) == 3
        assert isolated == [5, 15]

    def test_persistent_network_error_is_bounded(self, monkeypatch, isolated):
        calls = script_get(monkeypatch, [requests.ConnectionError("dns")] * 4)
        resp, err, used = pipeline_http.get_with_retries("https://x/1")
        assert resp is None and "ConnectionError" in err and used == 3
        assert len(calls) == 4
        assert isolated == list(pipeline_http.TRANSIENT_RETRY_DELAYS) == [5, 15, 45]

    def test_5xx_retried_then_returned(self, monkeypatch, isolated):
        script_get(monkeypatch, [FakeResponse(503)] * 4)
        resp, err, used = pipeline_http.get_with_retries("https://x/1")
        assert resp.status_code == 503 and err is None and used == 3

    def test_non_transient_status_not_retried(self, monkeypatch, isolated):
        for status in (404, 403, 429, 202):
            calls = script_get(monkeypatch, [FakeResponse(status)])
            resp, _err, used = pipeline_http.get_with_retries("https://x/1")
            assert resp.status_code == status and used == 0 and len(calls) == 1
        assert isolated == []


# ======================================================================
# wowhead_http.fetch
# ======================================================================

class TestWowheadFetch:
    def test_dns_blip_then_ok(self, monkeypatch, isolated):
        script_get(monkeypatch, [requests.ConnectionError("dns"), FakeResponse(200, "page")])
        assert wowhead_http.fetch("https://www.wowhead.com/item=1") == "page"
        c = counts()
        assert c["ok"] == 1 and c["retried"] == 1 and c["blocked"] == 0
        assert isolated == [5]

    def test_5xx_now_retried_before_blocked(self, monkeypatch, isolated):
        calls = script_get(monkeypatch, [FakeResponse(502)] * 4)
        assert wowhead_http.fetch("https://www.wowhead.com/item=1") is wowhead_http.BLOCKED
        assert len(calls) == 4 and isolated == [5, 15, 45]
        c = counts()
        assert c["blocked"] == 1 and c["retried"] == 1

    def test_5xx_recovers(self, monkeypatch, isolated):
        script_get(monkeypatch, [FakeResponse(500), FakeResponse(200, json_data={"a": 1})])
        assert wowhead_http.fetch("https://x", expect_json=True) == {"a": 1}

    def test_403_keeps_long_backoff_not_transient(self, monkeypatch, isolated):
        calls = script_get(monkeypatch, [FakeResponse(403), FakeResponse(403)])
        out = wowhead_http.fetch("https://x", retry_delays=(30,))
        assert out is wowhead_http.BLOCKED
        assert len(calls) == 2 and isolated == [30]

    def test_bot_check_then_ok(self, monkeypatch, isolated):
        script_get(monkeypatch, [FakeResponse(202, "gokuProps"), FakeResponse(200, "real")])
        assert wowhead_http.fetch("https://x", retry_delays=(30,)) == "real"
        assert isolated == [30]

    def test_404_is_cacheable_none(self, monkeypatch, isolated):
        script_get(monkeypatch, [FakeResponse(404)])
        assert wowhead_http.fetch("https://x") is None
        assert counts()["not_found"] == 1 and isolated == []

    def test_consecutive_outage_aborts(self, monkeypatch, isolated):
        n = wowhead_http.MAX_CONSECUTIVE_BLOCKS
        script_get(monkeypatch, [requests.ConnectionError("dns")] * (n * 4))
        with pytest.raises(wowhead_http.WowheadBlockedAbort):
            for i in range(n):
                wowhead_http.fetch(f"https://x/{i}")
        assert pipeline_http.HEALTH.aborted
        assert counts()["blocked"] == n
        # bounded: n URLs x (5 + 15 + 45) s of back-off, nothing more
        assert sum(isolated) == n * 65

    def test_does_not_import_bs4(self):
        """wowhead_http must not drag scrape_wowdb's bs4 dependency in."""
        code = ("import sys; sys.modules['bs4'] = None; "
                "import wowhead_http; assert 'scrape_wowdb' not in sys.modules; print('ok')")
        out = subprocess.run([sys.executable, "-c", code], cwd=str(SCRAPER_DIR),
                             capture_output=True, text=True, timeout=60)
        assert out.returncode == 0, out.stderr
        assert "ok" in out.stdout

    def test_headers_single_source(self):
        assert wowhead_http.HEADERS == pipeline_http.HEADERS
        assert scrape_wowdb.HEADERS == pipeline_http.HEADERS
        assert "HearthAndSeek-DataPipeline" in pipeline_http.HEADERS["User-Agent"]


# ======================================================================
# scrape_wowdb.fetch_page
# ======================================================================

@pytest.fixture
def wowdb_tmp(tmp_path, monkeypatch):
    monkeypatch.setattr(scrape_wowdb, "CACHE_DIR", tmp_path / "wowdb_cache")
    monkeypatch.setattr(scrape_wowdb, "ITEMS_OUTPUT", tmp_path / "wowdb_item_tags.json")
    monkeypatch.setattr(scrape_wowdb, "VENDORS_OUTPUT", tmp_path / "wowdb_vendors.json")
    monkeypatch.setattr(scrape_wowdb, "SETS_OUTPUT", tmp_path / "wowdb_sets.json")
    monkeypatch.setattr(scrape_wowdb, "CATALOG_PATH", tmp_path / "enriched_catalog.json")
    monkeypatch.setattr(scrape_wowdb, "_use_cache", True)
    return tmp_path


class TestWowdbFetchPage:
    def test_network_blip_recovers_and_caches(self, monkeypatch, wowdb_tmp, isolated):
        script_get(monkeypatch, [requests.ConnectionError("dns"), FakeResponse(200, "<html/>")])
        url = f"{scrape_wowdb.BASE_URL}/decor/1/"
        assert scrape_wowdb.fetch_page(url) == "<html/>"
        assert scrape_wowdb.cache_key(url).read_text(encoding="utf-8") == "<html/>"
        assert 5 in isolated
        c = counts()
        assert c["ok"] == 1 and c["retried"] == 1

    def test_persistent_failure_returns_none_uncached(self, monkeypatch, wowdb_tmp):
        script_get(monkeypatch, [FakeResponse(503)] * 4)
        url = f"{scrape_wowdb.BASE_URL}/decor/1/"
        assert scrape_wowdb.fetch_page(url) is None
        assert not scrape_wowdb.cache_key(url).exists()
        assert counts()["blocked"] == 1

    def test_404_marker_cached(self, monkeypatch, wowdb_tmp):
        script_get(monkeypatch, [FakeResponse(404)])
        url = f"{scrape_wowdb.BASE_URL}/decor/1/"
        out = scrape_wowdb.fetch_page(url)
        assert scrape_wowdb.is_not_found(out)
        assert scrape_wowdb.is_not_found(scrape_wowdb.cache_key(url).read_text(encoding="utf-8"))
        # cached 404 reads back as the same marker, no network
        assert scrape_wowdb.is_not_found(scrape_wowdb.fetch_page(url))

    def test_429_waits_then_retries(self, monkeypatch, wowdb_tmp, isolated):
        script_get(monkeypatch, [FakeResponse(429), FakeResponse(200, "x")])
        assert scrape_wowdb.fetch_page(f"{scrape_wowdb.BASE_URL}/decor/2/") == "x"
        assert scrape_wowdb.RATE_LIMIT_RETRY_SECONDS in isolated

    def test_403_not_cached(self, monkeypatch, wowdb_tmp):
        script_get(monkeypatch, [FakeResponse(403)])
        url = f"{scrape_wowdb.BASE_URL}/decor/3/"
        assert scrape_wowdb.fetch_page(url) is None
        assert not scrape_wowdb.cache_key(url).exists()

    def test_consecutive_failures_abort(self, monkeypatch, wowdb_tmp):
        n = scrape_wowdb.MAX_CONSECUTIVE_FAILURES
        script_get(monkeypatch, [requests.ConnectionError("dns")] * (n * 4))
        with pytest.raises(scrape_wowdb.WowdbUnavailableAbort):
            for i in range(n):
                scrape_wowdb.fetch_page(f"{scrape_wowdb.BASE_URL}/decor/{i}/")
        assert pipeline_http.HEALTH.aborted


TAGGED_PAGE = '<html><a class="tag tag-culture" href="#">Elven</a></html>'


def _write_catalog(path, decor_ids):
    path.write_text(json.dumps([{"decorID": d} for d in decor_ids]), encoding="utf-8")


class TestWowdbItemPhase:
    def _fake_pages(self, monkeypatch, pages):
        monkeypatch.setattr(scrape_wowdb, "fetch_page",
                            lambda url: pages[int(url.rstrip("/").rsplit("/", 1)[1])])

    def test_failed_fetch_keeps_previous_entry(self, monkeypatch, wowdb_tmp):
        _write_catalog(scrape_wowdb.CATALOG_PATH, [1, 2, 3])
        prev = {"culture": ["Human"], "style": ["Cozy"], "class": [], "theme": []}
        scrape_wowdb.ITEMS_OUTPUT.write_text(json.dumps({"metadata": {}, "items": {
            "1": {"culture": [], "style": [], "class": [], "theme": []},
            "2": prev,
            "3": prev,
        }}), encoding="utf-8")
        self._fake_pages(monkeypatch, {1: TAGGED_PAGE, 2: None, 3: scrape_wowdb.NOT_FOUND_HTML})

        scrape_wowdb.scrape_items(new_only=False)  # the --no-cache / --force path

        out = json.loads(scrape_wowdb.ITEMS_OUTPUT.read_text(encoding="utf-8"))
        assert out["items"]["1"]["culture"] == ["Elven"]
        assert out["items"]["2"] == prev, "fetch failure must not erase real tags"
        assert out["items"]["3"] == {"culture": [], "style": [], "class": [], "theme": []}
        assert out["metadata"]["fetch_failed_ids"] == [2]
        assert out["metadata"]["fetch_failures"] == 1
        assert counts()["fallback"] == 1

    def test_failed_new_item_left_unrecorded_and_retried(self, monkeypatch, wowdb_tmp):
        _write_catalog(scrape_wowdb.CATALOG_PATH, [1, 2])
        scrape_wowdb.ITEMS_OUTPUT.write_text(json.dumps({"metadata": {}, "items": {
            "1": {"culture": ["Human"], "style": [], "class": [], "theme": []},
        }}), encoding="utf-8")
        self._fake_pages(monkeypatch, {2: None})
        scrape_wowdb.scrape_items(new_only=True)
        out = json.loads(scrape_wowdb.ITEMS_OUTPUT.read_text(encoding="utf-8"))
        assert "2" not in out["items"], "never write empty tags for a failed fetch"
        assert out["metadata"]["fetch_failed_ids"] == [2]

        # Next incremental run retries it (and a previously-failed item that
        # still has an older entry is retried too).
        seen = []

        def fetch(url):
            seen.append(int(url.rstrip("/").rsplit("/", 1)[1]))
            return TAGGED_PAGE
        monkeypatch.setattr(scrape_wowdb, "fetch_page", fetch)
        scrape_wowdb.scrape_items(new_only=True)
        out = json.loads(scrape_wowdb.ITEMS_OUTPUT.read_text(encoding="utf-8"))
        assert seen == [2]
        assert out["items"]["2"]["culture"] == ["Elven"]
        assert out["metadata"]["fetch_failed_ids"] == []

    def test_vendor_phase_keeps_previous_entry(self, monkeypatch, wowdb_tmp):
        _write_catalog(scrape_wowdb.CATALOG_PATH, [1, 2])
        prev = {"vendors": [{"npcID": 9, "name": "V"}], "kinds": ["Vendor"]}
        scrape_wowdb.VENDORS_OUTPUT.write_text(json.dumps({"1": prev, "2": prev}),
                                               encoding="utf-8")
        self._fake_pages(monkeypatch, {1: None, 2: "<html></html>"})
        scrape_wowdb.scrape_vendors(new_only=False)
        out = json.loads(scrape_wowdb.VENDORS_OUTPUT.read_text(encoding="utf-8"))
        assert out["1"] == prev
        assert out["2"] == {"vendors": [], "kinds": []}
        assert counts()["fallback"] == 1


LISTING = ('<html><div class="col"><a href="/sets/{sid}/s/"><h5>Set {sid}</h5>'
           '<span>12 items</span><span><i class="bi bi-heart"></i>50</span></a></div></html>')


class TestWowdbSetsPhase:
    def test_failed_detail_keeps_previous_set(self, monkeypatch, wowdb_tmp):
        prev_set = {"set_id": 7, "name": "Set 7", "likes": 50, "item_count": 12,
                    "decorIDs": [11, 12], "tags": ["Cozy"]}
        scrape_wowdb.SETS_OUTPUT.write_text(json.dumps({"metadata": {}, "sets": {
            "7": prev_set}}), encoding="utf-8")

        def fetch(url):
            if "/sets/?page=" in url:
                return LISTING.format(sid=7)
            return None  # set detail fails
        monkeypatch.setattr(scrape_wowdb, "fetch_page", fetch)
        scrape_wowdb.scrape_sets()
        out = json.loads(scrape_wowdb.SETS_OUTPUT.read_text(encoding="utf-8"))
        assert out["sets"]["7"]["decorIDs"] == [11, 12]
        assert counts()["fallback"] == 1

    def test_failed_first_listing_leaves_output_untouched(self, monkeypatch, wowdb_tmp):
        scrape_wowdb.SETS_OUTPUT.write_text('{"sets": {"1": {}}}', encoding="utf-8")
        monkeypatch.setattr(scrape_wowdb, "fetch_page", lambda url: None)
        scrape_wowdb.scrape_sets()
        assert scrape_wowdb.SETS_OUTPUT.read_text(encoding="utf-8") == '{"sets": {"1": {}}}'


# ======================================================================
# Wowhead stages: BLOCKED falls back to cached / previous output
# ======================================================================

def _simulate_block(url="https://www.wowhead.com/x"):
    """What wowhead_http.fetch does on a block: bump the counters."""
    wowhead_http._note_blocked(url, "test block")
    return wowhead_http.BLOCKED


class TestQuestGiversFallback:
    def test_force_refetch_blocked_keeps_cache(self, monkeypatch, tmp_path):
        import enrich_quest_givers as m
        monkeypatch.setattr(m, "CACHE_DIR", tmp_path)
        good = {"quest_id": 5, "npcId": 77, "npcName": "Giver", "x": 1, "y": 2,
                "whZoneID": None, "zoneName": "Z"}
        m.cache_put("quest_giver", "5", good)
        monkeypatch.setattr(m, "_rate_limited_get", lambda url: _simulate_block(url))
        assert m.fetch_quest_giver(5, force=True) == good
        assert m.cache_get("quest_giver", "5") == good
        assert counts()["fallback"] == 1

    def test_blocked_uncached_returns_none(self, monkeypatch, tmp_path):
        import enrich_quest_givers as m
        monkeypatch.setattr(m, "CACHE_DIR", tmp_path)
        monkeypatch.setattr(m, "_rate_limited_get", lambda url: _simulate_block(url))
        assert m.fetch_quest_giver(6, force=True) is None
        assert m.cache_get("quest_giver", "6") is None

    def test_main_keeps_previous_output_entry(self, monkeypatch, tmp_path):
        import enrich_quest_givers as m
        monkeypatch.setattr(m, "CACHE_DIR", tmp_path / "cache")
        monkeypatch.setattr(m, "DATA_DIR", tmp_path)
        monkeypatch.setattr(m, "OUTPUT_FILE", tmp_path / "quest_givers.json")
        monkeypatch.setattr(m, "QUEST_CHAINS_JSON", tmp_path / "quest_chains.json")
        (tmp_path / "quest_chains.json").write_text(json.dumps({"quests": {"5": {}}}),
                                                     encoding="utf-8")
        prev = {"quest_id": 5, "npcId": 77, "npcName": "Giver", "x": 1, "y": 2}
        m.OUTPUT_FILE.write_text(json.dumps({"quest_givers": {"5": prev}}), encoding="utf-8")
        monkeypatch.setattr(m, "_rate_limited_get", lambda url: _simulate_block(url))
        monkeypatch.setattr(sys, "argv", ["enrich_quest_givers.py", "--force"])
        m.main()
        out = json.loads(m.OUTPUT_FILE.read_text(encoding="utf-8"))
        assert out["quest_givers"]["5"] == prev


class TestQuestChainsFallback:
    def test_force_refetch_blocked_keeps_cache(self, monkeypatch, tmp_path):
        import enrich_quest_chains as m
        monkeypatch.setattr(m, "CACHE_DIR", tmp_path)
        good = {"quest_id": 9, "name": "Q", "series": [], "storyline": [], "prereqs": [8]}
        m.cache_put("quest_chain", "9", good)
        monkeypatch.setattr(m, "_rate_limited_get", lambda url: _simulate_block(url))
        assert m.fetch_quest_chain_data(9, force=True) == good
        assert counts()["fallback"] == 1

    def test_build_keeps_previous_output_and_follows_prereqs(self, monkeypatch):
        import enrich_quest_chains as m
        fetched = []

        def fake_fetch(qid, force=False):
            fetched.append(qid)
            return None  # blocked, nothing cached
        monkeypatch.setattr(m, "fetch_quest_chain_data", fake_fetch)
        previous = {
            9: {"quest_id": 9, "name": "Seed", "prereqs": [8], "is_decor_quest": True},
            8: {"quest_id": 8, "name": "Pre", "prereqs": [], "is_decor_quest": False},
        }
        out = m.build_quest_chains([9], previous_quests=previous)
        assert out[9]["name"] == "Seed" and out[8]["name"] == "Pre"
        assert fetched == [9, 8]
        assert counts()["fallback"] == 2


class TestFactionQuestsFallback:
    def test_force_refetch_blocked_keeps_cache(self, monkeypatch, tmp_path):
        import enrich_faction_quests as m
        monkeypatch.setattr(m, "CACHE_DIR", tmp_path)
        good = [{"questID": 1, "faction": "Horde"}, {"questID": 2, "faction": "Alliance"}]
        m.cache_put("decor_sources", "42", good)
        monkeypatch.setattr(m, "_rate_limited_get", lambda url: _simulate_block(url))
        assert m.fetch_decor_sources(42, "Thing", force=True) == good


class TestVendorRequirementsFallback:
    def test_blocked_tooltip_returns_sentinel(self, monkeypatch, tmp_path):
        import scan_vendor_requirements as m
        monkeypatch.setattr(m, "CACHE_DIR", tmp_path)
        monkeypatch.setattr(m, "_rate_limited_get", lambda url: _simulate_block(url))
        assert m.fetch_item_tooltip(123) == m.BLOCKED
        assert m.cache_get("item_tooltip", "123") is None

    def test_main_keeps_previous_requirement(self, monkeypatch, tmp_path, capsys):
        import scan_vendor_requirements as m
        monkeypatch.setattr(m, "OUTPUT_FILE", tmp_path / "vendor_requirements.json")
        prev = {"decorID": 10, "itemID": 100, "name": "Lamp",
                "unlockAchievement": "Glory", "unlockQuest": None}
        m.OUTPUT_FILE.write_text(json.dumps({"requirements": {"10": prev}}), encoding="utf-8")
        monkeypatch.setattr(m, "load_items_from_catalog", lambda: [
            {"itemID": 100, "decorID": 10, "name": "Lamp"},
            {"itemID": 200, "decorID": 20, "name": "Rug"},
        ])
        monkeypatch.setattr(m, "cache_get", lambda prefix, name: None)
        tooltips = {100: m.BLOCKED,
                    200: 'Complete the quest "Rug Quest"'}
        monkeypatch.setattr(m, "fetch_item_tooltip", lambda iid: tooltips[iid])
        m.main()
        out = json.loads(m.OUTPUT_FILE.read_text(encoding="utf-8"))
        assert out["requirements"]["10"] == prev
        assert out["requirements"]["20"]["unlockQuest"] == "Rug Quest"
        assert out["metadata"]["blocked"] == 1
        assert counts()["fallback"] == 1


class TestSilvermoonFallback:
    def test_blocked_npc_page_returns_sentinel(self, monkeypatch, tmp_path):
        import scrape_silvermoon_vendors as m
        monkeypatch.setattr(m, "CACHE_DIR", tmp_path)
        monkeypatch.setattr(m, "_rate_limited_get", lambda url: _simulate_block(url))
        assert m.scrape_npc_sells(1, "V") == m.BLOCKED
        assert m.cache_get("npc_sells", "1") is None


class TestWowheadExtraFallback:
    def test_blocked_uncached_item_keeps_previous_output(self, monkeypatch, tmp_path):
        import enrich_wowhead_extra as m
        monkeypatch.setattr(m, "DATA_DIR", tmp_path)
        monkeypatch.setattr(m, "CACHE_DIR", tmp_path / "cache")
        monkeypatch.setattr(m, "INPUT_FILE", tmp_path / "enriched_catalog.json")
        monkeypatch.setattr(m, "OUTPUT_FILE", tmp_path / "extra.json")
        m.INPUT_FILE.write_text(json.dumps([{"itemID": 100, "decorID": 1, "name": "A"}]),
                                encoding="utf-8")
        prev = {"itemID": 100, "dropRate": 5.0}
        m.OUTPUT_FILE.write_text(json.dumps({"items": {"100": prev}}), encoding="utf-8")

        def blocked_process(item_id, force=False):
            _simulate_block()
            return {"itemID": item_id, "error": "blocked"}
        monkeypatch.setattr(m, "process_item", blocked_process)
        monkeypatch.setattr(sys, "argv", ["enrich_wowhead_extra.py", "--force"])
        m.main()
        out = json.loads(m.OUTPUT_FILE.read_text(encoding="utf-8"))
        assert out["items"]["100"] == prev
        assert counts()["fallback"] == 1


class TestEnrichCatalog:
    def test_npc_zone_coords_404_is_cached(self, monkeypatch, tmp_path):
        import enrich_catalog as m
        monkeypatch.setattr(m, "CACHE_DIR", tmp_path)
        monkeypatch.setattr(m, "_rate_limited_get", lambda url, expect_json=False: None)
        assert m.fetch_npc_zone_coords(55) == {}
        assert m.cache_get("npc_zone_coords", "55") == {}

    def test_npc_zone_coords_blocked_not_cached(self, monkeypatch, tmp_path):
        import enrich_catalog as m
        monkeypatch.setattr(m, "CACHE_DIR", tmp_path)
        monkeypatch.setattr(m, "_rate_limited_get",
                            lambda url, expect_json=False: _simulate_block(url))
        assert m.fetch_npc_zone_coords(56) == {}
        assert m.cache_get("npc_zone_coords", "56") is None

    def _zone(self):
        import enrich_catalog as m
        wh_id, name = next(iter(m.WH_ZONE_ID_TO_NAME.items()))
        return m, wh_id, name

    def test_npc_full_blocked_falls_back_to_cached_same_zone(self, monkeypatch, tmp_path):
        m, wh_id, zone = self._zone()
        monkeypatch.setattr(m, "CACHE_DIR", tmp_path)
        prior = {"npc_id": 1234, "npc_name": "Vendorina", "coords": {"x": 1, "y": 2},
                 "whZoneID": wh_id, "react": [1, 1], "faction": "neutral"}
        m.cache_put("npc_full", "Vendorina", prior)

        def blocked_search(name):
            _simulate_block()
            return []
        monkeypatch.setattr(m, "lookup_npc_id_all", blocked_search)
        assert m.lookup_npc_full("Vendorina", hint_zones={zone}) == prior
        assert counts()["fallback"] == 1

    def test_npc_full_blocked_ignores_cached_other_zone(self, monkeypatch, tmp_path):
        m, wh_id, zone = self._zone()
        monkeypatch.setattr(m, "CACHE_DIR", tmp_path)
        prior = {"npc_id": 1234, "npc_name": "Vendorina", "coords": {"x": 1, "y": 2},
                 "whZoneID": wh_id, "react": [1, 1], "faction": "neutral"}
        m.cache_put("npc_full", "Vendorina", prior)

        def blocked_search(name):
            _simulate_block()
            return []
        monkeypatch.setattr(m, "lookup_npc_id_all", blocked_search)
        assert m.lookup_npc_full("Vendorina", hint_zones={"Some Other Zone"}) is None
        # and the degraded result was not cached over the prior entry
        assert m.cache_get("npc_full", "Vendorina") == prior

    def test_vendor_zones_carry_over(self, tmp_path):
        import enrich_catalog as m
        prev_path = tmp_path / "vendor_zones.json"
        prev_path.write_text(json.dumps({"Rae'ana": {
            "Silvermoon City": {"npcID": 1, "zone": "Silvermoon City"},
            "The Waking Shores": {"npcID": 2, "zone": "The Waking Shores"},
        }}), encoding="utf-8")
        shared = {"Rae'ana": {"The Waking Shores": {"npcID": 2, "zone": "The Waking Shores"}}}
        n = m.carry_over_blocked_vendor_zones(
            shared, {("Rae'ana", "Silvermoon City")},
            {"Rae'ana": {"Silvermoon City", "The Waking Shores"}}, prev_path)
        assert n == 1
        assert shared["Rae'ana"]["Silvermoon City"]["npcID"] == 1

    def test_vendor_zones_no_carry_when_not_shared(self, tmp_path):
        import enrich_catalog as m
        prev_path = tmp_path / "vendor_zones.json"
        prev_path.write_text(json.dumps({"Solo": {"A": {"npcID": 1}}}), encoding="utf-8")
        shared: dict = {}
        assert m.carry_over_blocked_vendor_zones(
            shared, {("Solo", "A")}, {"Solo": {"A"}}, prev_path) == 0
        assert shared == {}


class TestCleanupMissingDependency:
    def test_fetch_without_wowhead_http_fails_loudly(self, monkeypatch):
        import cleanup_quest_chains as m
        monkeypatch.setattr(m, "wowhead_http", None)
        monkeypatch.setattr(m, "_WOWHEAD_IMPORT_ERROR", ImportError("No module named 'requests'"))
        with pytest.raises(m.MissingFetchDependency, match="requirements"):
            m._rate_limited_get("https://www.wowhead.com/quest=1")


# ======================================================================
# Health reporting + run_pipeline aggregation
# ======================================================================

class TestHealthReport:
    def test_emit_and_parse_roundtrip(self, capsys):
        pipeline_http.HEALTH.record("ok", 3)
        pipeline_http.HEALTH.record("blocked")
        pipeline_http.note_fallback(2)
        rec = pipeline_http.emit_health("enrich_x")
        line = [ln for ln in capsys.readouterr().out.splitlines() if ln.startswith("HEALTH ")]
        assert len(line) == 1
        parsed = pipeline_http.parse_health_line("2026 [INFO] " + line[0])
        assert parsed == rec
        assert parsed["stage"] == "enrich_x" and parsed["ok"] == 3 and parsed["fallback"] == 2
        # once per process
        pipeline_http.emit_health("enrich_x")
        assert "HEALTH " not in capsys.readouterr().out

    def test_parse_ignores_other_lines(self):
        assert pipeline_http.parse_health_line("Fetch health [x]: ok=1") is None
        assert pipeline_http.parse_health_line("HEALTH {not json") is None

    def test_report_warns_on_degraded(self):
        lines, degraded = pipeline_http.format_health_report([
            ("parse_catalog_dump", None),
            ("enrich_catalog", {"ok": 10, "not_found": 1, "blocked": 0, "retried": 2,
                                "fallback": 0}),
            ("scrape_wowdb", {"ok": 5, "not_found": 0, "blocked": 9, "retried": 9,
                              "fallback": 9}),
        ])
        text = "\n".join(lines)
        assert degraded
        assert "WARNING" in text and "scrape_wowdb (blocked=9, fell-back-to-cache=9)" in text
        assert "enrich_catalog" in text and "retried=2" in text
        assert "parse_catalog_dump" in text  # listed as no fetches

    def test_report_clean(self):
        lines, degraded = pipeline_http.format_health_report([
            ("enrich_catalog", {"ok": 10, "not_found": 1, "blocked": 0, "retried": 1,
                                "fallback": 0}),
        ])
        assert not degraded
        assert not any("WARNING" in ln for ln in lines)

    def test_aborted_is_degraded(self):
        merged = pipeline_http.merge_health([{"ok": 1, "blocked": 5, "aborted": "5 in a row"}])
        assert pipeline_http.is_degraded(merged) and merged["aborted"]

    def test_health_line_emitted_at_exit_even_on_abort(self):
        code = ("import pipeline_http, sys; pipeline_http.report_health_at_exit('stage_x'); "
                "pipeline_http.HEALTH.record('blocked'); sys.exit(3)")
        out = subprocess.run([sys.executable, "-c", code], cwd=str(SCRAPER_DIR),
                             capture_output=True, text=True, timeout=60)
        assert out.returncode == 3
        recs = [pipeline_http.parse_health_line(ln) for ln in out.stdout.splitlines()]
        recs = [r for r in recs if r]
        assert recs == [{"stage": "stage_x", "ok": 0, "not_found": 0, "blocked": 1,
                         "retried": 0, "fallback": 0}]

    def test_run_streaming_collects_health(self, capfdbinary):
        code = ("import sys; print('hello \\u2192 world'); "
                "sys.stderr.write('log line\\n'); "
                "print('HEALTH {\"stage\": \"s\", \"ok\": 2, \"blocked\": 1}')")
        rc, recs = pipeline_http.run_streaming([sys.executable, "-c", code],
                                               str(SCRAPER_DIR), timeout=60)
        assert rc == 0
        assert recs == [{"stage": "s", "ok": 2, "blocked": 1}]
        echoed = capfdbinary.readouterr().out.decode("utf-8")
        assert "hello" in echoed and "log line" in echoed

    def test_run_streaming_partial_last_line(self, capfdbinary):
        """Output without a trailing newline (e.g. an input() prompt) is
        still echoed and scanned."""
        code = "import sys; sys.stdout.write('HEALTH {\"ok\": 3}'); sys.stdout.flush()"
        rc, recs = pipeline_http.run_streaming([sys.executable, "-c", code],
                                               str(SCRAPER_DIR), timeout=60)
        assert rc == 0 and recs == [{"ok": 3}]
        assert b"HEALTH" in capfdbinary.readouterr().out

    def test_run_streaming_timeout(self):
        code = "import time; print('HEALTH {\"ok\": 1}', flush=True); time.sleep(30)"
        rc, recs = pipeline_http.run_streaming([sys.executable, "-c", code],
                                               str(SCRAPER_DIR), timeout=2)
        assert rc is None
        assert recs == [{"ok": 1}]

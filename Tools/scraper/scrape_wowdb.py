#!/usr/bin/env python3
"""Scrape housing.wowdb.com for themed collection data.

Two modes:
  --sets   Scrape community-curated sets (listing pages + quality set details)
  --items  Scrape per-item culture/style tags for our catalog items

Both modes cache responses in data/wowdb_cache/ and report progress every 10%.

Usage:
  python scrape_wowdb.py --sets          # Scrape community sets (~2 min cached)
  python scrape_wowdb.py --items         # Scrape per-item tags (~55 min uncached)
  python scrape_wowdb.py --all           # Both modes
  python scrape_wowdb.py --items --no-cache  # Force re-fetch
  python scrape_wowdb.py --vendors --cache-only  # Re-parse sources offline

Output:
  data/wowdb_sets.json       — Community set metadata, decorID lists, tags
  data/wowdb_item_tags.json  — Per-item culture/style/class/theme tags
  data/wowdb_vendors.json    — Per-item sources (vendors, kinds, encounters, drops)

See also:
  scrape_wowdb_quests.py — Scrapes quest-sourced decor items (seed data for enrichment).
  compute_item_themes.py — Combines scrape outputs into final theme scores.
"""

import argparse
import hashlib
import html as html_module
import json
import logging
import re
import sys
import time
from pathlib import Path

import requests  # noqa: F401  (tests patch scrape_wowdb.requests.get)
from bs4 import BeautifulSoup

import pipeline_http

logger = logging.getLogger("scrape_wowdb")

DATA_DIR = Path(__file__).parent / "data"
CACHE_DIR = DATA_DIR / "wowdb_cache"
CATALOG_PATH = DATA_DIR / "enriched_catalog.json"

SETS_OUTPUT = DATA_DIR / "wowdb_sets.json"
ITEMS_OUTPUT = DATA_DIR / "wowdb_item_tags.json"
# decorID -> {"vendors": [ {npcID, name, faction, zone, mapID, x, y} ],
#             "kinds": ["Vendor", "Quest", ...],
#             "encounters": [ {instance, boss, zone} ],     (only when present)
#             "drops": [ {kind: Drop|Treasure, text, zone} ]} (only when present)
# parsed from each decor page's
# own "Sources" block. WoWDB is the source of truth for item sources (see
# CLAUDE.md); mapID is a real uiMapID paired with its coords.
VENDORS_OUTPUT = DATA_DIR / "wowdb_vendors.json"

BASE_URL = "https://housing.wowdb.com"
RATE_LIMIT_SECONDS = 2.0
REQUEST_TIMEOUT = 30

# The identified pipeline UA (defined in pipeline_http, shared with
# wowhead_http). Kept importable as scrape_wowdb.HEADERS.
HEADERS = pipeline_http.HEADERS

# Bounded back-off for network errors / 5xx (pipeline_http: 5/15/45 s).
TRANSIENT_RETRY_DELAYS = pipeline_http.TRANSIENT_RETRY_DELAYS
RATE_LIMIT_RETRY_SECONDS = 30
# Circuit breaker: this many failed fetches IN A ROW (after retries) means
# the site / network is down -- abort the stage instead of spending ~1 min of
# retries on every remaining page. Successful pages are cached, so a re-run
# resumes cheaply.
MAX_CONSECUTIVE_FAILURES = 5
# Cached / returned body for a genuine 404 (the decor/set doesn't exist).
NOT_FOUND_HTML = "<!-- 404 -->"

# Minimum thresholds for quality sets
MIN_LIKES = 5
MIN_ITEMS = 5

# Known tag categories for classification
CULTURE_TAGS = {
    "alliance", "blood elf", "bronzebeard dwarf", "dark iron dwarf",
    "dracthyr", "draenei", "dwarven", "earthen-dornish", "earthen",
    "elven", "gilnean", "gnomish", "goblin", "haranir", "horde",
    "human", "kul tiran", "night elf", "nightborne", "orcish",
    "pandaren", "tauren", "troll", "undead", "void elf", "vrykul",
    "vulpera", "wildhammer dwarf", "zandalari troll", "worgen",
}
STYLE_TAGS = {
    "bold", "casual", "cozy", "cute", "elegant", "fae", "fel",
    "lavish", "light", "magical", "mechanical", "nature", "pirate",
    "romantic", "simple", "spooky", "void", "whimsical",
}
CLASS_TAGS = {
    "death knight", "demon hunter", "druid", "evoker", "hunter",
    "mage", "monk", "paladin", "priest", "rogue", "shaman",
    "warlock", "warrior",
}
ROOM_TAGS = {
    "armory", "attic", "basement", "bathroom", "bedroom",
    "breakfast room", "brewery", "chapel", "closet", "conservatory",
    "dining room", "dungeon", "family room", "foyer", "greenhouse",
    "hallway", "kitchen", "library", "living room", "lounge",
    "nursery", "observatory", "pantry", "sitting room", "storage",
    "sunroom", "tavern", "throne room", "trophy room", "vault",
    "wine cellar", "workshop",
}
SEASONAL_TAGS = {"fall", "spring", "summer", "winter"}


def classify_tag(tag_name: str) -> str:
    """Classify a tag into a category."""
    lower = tag_name.lower().strip()
    if lower in CULTURE_TAGS:
        return "culture"
    if lower in STYLE_TAGS:
        return "style"
    if lower in CLASS_TAGS:
        return "class"
    if lower in ROOM_TAGS:
        return "room"
    if lower in SEASONAL_TAGS:
        return "seasonal"
    return "other"


# ---------------------------------------------------------------------------
# Caching & HTTP
# ---------------------------------------------------------------------------

def cache_key(url: str) -> Path:
    """Generate a cache file path for a URL."""
    h = hashlib.md5(url.encode()).hexdigest()[:12]
    slug = re.sub(r"[^a-zA-Z0-9]", "_", url.split("//", 1)[-1])[:80]
    return CACHE_DIR / f"{slug}_{h}.html"


_use_cache = True  # module-level flag
# --cache-only: never touch the network. An uncached page is treated like a
# failed fetch (None -> the caller keeps its previous data) but is not counted
# toward the failure circuit breaker. Used to re-derive outputs offline after
# a parser change (e.g. `scrape_wowdb.py --vendors --cache-only`).
_cache_only = False
_cache_misses = 0
_consecutive_failures = 0


class WowdbUnavailableAbort(SystemExit):
    """Raised after MAX_CONSECUTIVE_FAILURES failed fetches in a row. A
    SystemExit so per-item handlers can't swallow it: the stage exits
    non-zero (run_pipeline stops) and the in-progress output is NOT written,
    so nothing previously scraped is replaced by failure placeholders."""


def is_not_found(html: str | None) -> bool:
    """True for the genuine-404 marker (fresh or cached)."""
    return html is not None and html.strip() == NOT_FOUND_HTML


def _note_failure(url: str, reason: str) -> None:
    global _consecutive_failures
    _consecutive_failures += 1
    pipeline_http.HEALTH.record("blocked")
    logger.warning("WoWDB fetch failed (%s) for %s -- not cached [%d/%d in a row]",
                   reason, url, _consecutive_failures, MAX_CONSECUTIVE_FAILURES)
    if _consecutive_failures >= MAX_CONSECUTIVE_FAILURES:
        pipeline_http.HEALTH.aborted = (
            f"{_consecutive_failures} consecutive failed WoWDB fetches")
        raise WowdbUnavailableAbort(
            f"ABORT: {_consecutive_failures} consecutive WoWDB fetches failed "
            f"(last: {reason} for {url}). The site or network looks down; "
            f"nothing was written for the current phase. Wait and re-run."
        )


def fetch_page(url: str) -> str | None:
    """Fetch a page with caching and rate limiting.

    Returns:
      * the page HTML                    -- genuine 200 (cached)
      * NOT_FOUND_HTML ("<!-- 404 -->")  -- genuine 404 (cached; see is_not_found)
      * None                             -- FAILED: network error / 5xx (after
                                            TRANSIENT_RETRY_DELAYS retries),
                                            429 (after one 30 s wait), 403,
                                            other status. Never cached; callers
                                            must keep their previous data for
                                            this page, not record it as empty.
    """
    global _consecutive_failures, _cache_misses
    cache_path = cache_key(url)

    if _use_cache and cache_path.exists():
        return cache_path.read_text(encoding="utf-8")
    if _cache_only:
        _cache_misses += 1
        logger.debug("cache-only: %s not cached -- skipped", url)
        return None

    time.sleep(RATE_LIMIT_SECONDS)
    resp, error, retries = pipeline_http.get_with_retries(
        url, headers=HEADERS, timeout=REQUEST_TIMEOUT,
        delays=TRANSIENT_RETRY_DELAYS, log=logger)
    if resp is not None and resp.status_code == 429:
        logger.warning("Rate limited on %s, waiting %ds...", url, RATE_LIMIT_RETRY_SECONDS)
        time.sleep(RATE_LIMIT_RETRY_SECONDS)
        # Share one transient budget across both attempts (bounded worst case).
        transient_left = TRANSIENT_RETRY_DELAYS[retries:]
        retries += 1
        resp, error, more = pipeline_http.get_with_retries(
            url, headers=HEADERS, timeout=REQUEST_TIMEOUT,
            delays=transient_left, log=logger)
        retries += more
    if retries:
        pipeline_http.HEALTH.record("retried")

    if resp is None:
        _note_failure(url, error or "request error")
        return None
    if resp.status_code == 404:
        logger.debug("404 for %s (item may not exist on site)", url)
        # Cache 404s too to avoid re-fetching
        CACHE_DIR.mkdir(parents=True, exist_ok=True)
        cache_path.write_text(NOT_FOUND_HTML, encoding="utf-8")
        _consecutive_failures = 0
        pipeline_http.HEALTH.record("not_found")
        return NOT_FOUND_HTML
    if resp.status_code != 200:
        _note_failure(url, f"HTTP {resp.status_code}")
        return None
    html = resp.text
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    cache_path.write_text(html, encoding="utf-8")
    _consecutive_failures = 0
    pipeline_http.HEALTH.record("ok")
    return html


def progress_report(current: int, total: int, label: str,
                    last_pct: list[int]) -> None:
    """Report progress every 10%."""
    if total == 0:
        return
    pct = int(current / total * 100)
    threshold = (pct // 10) * 10
    if threshold > 0 and threshold not in last_pct:
        last_pct.append(threshold)
        logger.info("  [%s] %d%% (%d/%d)", label, pct, current, total)


# ---------------------------------------------------------------------------
# Set listing parsing
# ---------------------------------------------------------------------------

def parse_set_listing_page(html: str) -> list[dict]:
    """Parse a set listing page, extracting set metadata.

    Each set is a Bootstrap card inside a .col div:
      <div class="col">
        <div class="card h-100">
          <a href="/sets/{id}/{slug}/" class="text-decoration-none">
            ...
            <div class="card-body">
              <h5 class="card-title ...">Set Name</h5>
              <p ...>by <span class="text-info">Author</span></p>
              <div class="d-flex ...">
                <span><i class="bi bi-collection me-1"></i>46 items</span>
                <span><i class="bi bi-heart me-1"></i>565</span>
              </div>
            </div>
          </a>
        </div>
      </div>
    """
    soup = BeautifulSoup(html, "lxml")
    sets_found = []
    seen_ids = set()

    for link in soup.find_all("a", href=re.compile(r"/sets/\d+/")):
        href = link.get("href", "")
        m = re.match(r"/sets/(\d+)/", href)
        if not m:
            continue
        set_id = int(m.group(1))
        if set_id in seen_ids:
            continue
        seen_ids.add(set_id)

        # Name from h5.card-title
        h5 = link.find("h5")
        name = h5.get_text(strip=True) if h5 else ""

        # Stats are in spans inside the card-body
        text = link.get_text(" ", strip=True)

        # Item count: "N items"
        items_match = re.search(r"(\d+)\s*items?", text)
        item_count = int(items_match.group(1)) if items_match else 0

        # Likes: number after heart icon — appears as last standalone number
        # in the card text (after "N items")
        likes = 0
        # The heart span contains just the number after the icon
        spans = link.find_all("span")
        for span in spans:
            span_text = span.get_text(strip=True)
            # Heart icon span: just a number (no "items" text)
            if span.find("i", class_=re.compile(r"bi-heart")):
                num_match = re.search(r"(\d+)", span_text)
                if num_match:
                    likes = int(num_match.group(1))
                    break

        # Fallback: last number in text after items count
        if likes == 0:
            all_nums = re.findall(r"(\d+)", text)
            if len(all_nums) >= 2:
                likes = int(all_nums[-1])

        sets_found.append({
            "set_id": set_id,
            "name": name,
            "likes": likes,
            "item_count": item_count,
        })

    return sets_found


def get_total_pages(html: str) -> int:
    """Extract total page count from pagination links."""
    soup = BeautifulSoup(html, "lxml")
    # Links use &page=N or ?page=N — match either
    page_links = soup.find_all("a", href=re.compile(r"page=\d+"))
    max_page = 1
    for link in page_links:
        m = re.search(r"page=(\d+)", link.get("href", ""))
        if m:
            max_page = max(max_page, int(m.group(1)))
    return max_page


# ---------------------------------------------------------------------------
# Set detail parsing
# ---------------------------------------------------------------------------

def parse_set_detail(html: str) -> dict:
    """Parse a set detail page for decorIDs and tags."""
    soup = BeautifulSoup(html, "lxml")
    result = {"decorIDs": [], "tags": [], "likes": 0}

    # Extract decorIDs from /decor/{id}/ links
    seen_ids = set()
    for link in soup.find_all("a", href=re.compile(r"/decor/\d+/")):
        m = re.match(r"/decor/(\d+)/", link.get("href", ""))
        if m:
            did = int(m.group(1))
            if did not in seen_ids:
                seen_ids.add(did)
                result["decorIDs"].append(did)

    # Extract tags from /sets/?tags= links
    for link in soup.find_all("a", href=re.compile(r"/sets/\?tags=")):
        tag_text = link.get_text(strip=True)
        if tag_text and tag_text not in result["tags"]:
            result["tags"].append(tag_text)

    # Also look for tag-like elements (badges, pills, etc.)
    for el in soup.find_all(class_=re.compile(r"tag|badge|pill", re.I)):
        tag_text = el.get_text(strip=True)
        if tag_text and tag_text not in result["tags"] and len(tag_text) < 30:
            result["tags"].append(tag_text)

    # Extract likes count
    text = soup.get_text()
    likes_match = re.search(r"(\d+)\s*likes?", text, re.I)
    if likes_match:
        result["likes"] = int(likes_match.group(1))

    return result


# ---------------------------------------------------------------------------
# Item tag parsing
# ---------------------------------------------------------------------------

def parse_item_tags(html: str) -> dict:
    """Parse an individual decor item page for culture/style tags.

    Tags have CSS classes that identify their type:
      tag-culture, tag-{race}  → Culture
      tag-style                → Style (also includes some culture tags)
      tag-theme                → Additional style/theme
      tag-expansion, tag-size, tag-tertiary_categories → Ignored
    """
    result = {"culture": [], "style": [], "class": [], "theme": []}

    if not html or html.strip() == "<!-- 404 -->":
        return result

    soup = BeautifulSoup(html, "lxml")

    # CSS class approach: each tag <a> has "tag tag-{type} ..." classes
    for a_tag in soup.find_all("a", class_=re.compile(r"\btag\b")):
        tag_text = a_tag.get_text(strip=True)
        if not tag_text or len(tag_text) > 40:
            continue

        classes = set(a_tag.get("class", []))

        # Determine category from CSS class
        if "tag-culture" in classes:
            if tag_text not in result["culture"]:
                result["culture"].append(tag_text)
            continue

        # Race-specific classes (tag-human, tag-elven, tag-orcish, etc.)
        race_classes = classes & {
            "tag-human", "tag-elven", "tag-orcish", "tag-dwarven",
            "tag-gnomish", "tag-goblin", "tag-tauren", "tag-troll",
            "tag-undead", "tag-draenei", "tag-pandaren", "tag-nightborne",
            "tag-night-elf", "tag-blood-elf", "tag-void-elf",
            "tag-dark-iron-dwarf", "tag-gilnean", "tag-vulpera",
            "tag-dracthyr", "tag-earthen", "tag-haranir", "tag-vrykul",
        }
        if race_classes:
            if tag_text not in result["culture"]:
                result["culture"].append(tag_text)
            continue

        if "tag-style" in classes:
            # Style section sometimes includes faction/culture tags
            cat = classify_tag(tag_text)
            if cat == "culture":
                if tag_text not in result["culture"]:
                    result["culture"].append(tag_text)
            elif cat == "class":
                if tag_text not in result["class"]:
                    result["class"].append(tag_text)
            else:
                if tag_text not in result["style"]:
                    result["style"].append(tag_text)
            continue

        if "tag-theme" in classes:
            if tag_text not in result["theme"]:
                result["theme"].append(tag_text)
            continue

        # Skip non-theme tags (expansion, size, tertiary)
        skip_classes = {
            "tag-expansion", "tag-size", "tag-tertiary_categories",
            "tag-midnight", "tag-warlords-of-draenor", "tag-the-war-within",
        }
        if classes & skip_classes:
            continue

        # Fallback: classify by known tag lists
        cat = classify_tag(tag_text)
        if cat == "culture" and tag_text not in result["culture"]:
            result["culture"].append(tag_text)
        elif cat == "style" and tag_text not in result["style"]:
            result["style"].append(tag_text)
        elif cat == "class" and tag_text not in result["class"]:
            result["class"].append(tag_text)

    return result


# ---------------------------------------------------------------------------
# Main scraping flows
# ---------------------------------------------------------------------------

def _load_previous(path: Path, key: str | None = None) -> dict:
    """The previous run's output (or its `key` sub-dict), {} if missing or
    unreadable. Used to keep an entry whose page failed to fetch this run."""
    if not path.exists():
        return {}
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError) as exc:
        logger.warning("Could not read previous %s (%s) -- no fallback data", path.name, exc)
        return {}
    if key is not None:
        data = data.get(key) if isinstance(data, dict) else None
    return data if isinstance(data, dict) else {}


def scrape_sets() -> None:
    """Scrape community sets: listing pages + quality set details.

    A page that fails to fetch never turns into empty data: a failed set
    detail keeps its entry from the previous wowdb_sets.json (or is left out
    if it had none), and sets that may have been on a failed listing page are
    carried over from the previous output.
    """
    logger.info("=== Phase 1: Scraping Set Listings ===")

    previous_sets = _load_previous(SETS_OUTPUT, "sets")

    first_url = f"{BASE_URL}/sets/?page=1&sort=liked"
    first_html = fetch_page(first_url)
    if first_html is None or is_not_found(first_html):
        logger.error("Failed to fetch first listing page -- %s left untouched", SETS_OUTPUT.name)
        return

    total_pages = get_total_pages(first_html)
    logger.info("  Found %d listing pages to scan", total_pages)

    all_sets: dict[int, dict] = {}
    last_pct: list[int] = []
    failed_listings = 0

    for page_num in range(1, total_pages + 1):
        url = f"{BASE_URL}/sets/?page={page_num}&sort=liked"
        html = fetch_page(url)
        if html is None:
            failed_listings += 1
            continue
        if is_not_found(html):
            continue

        page_sets = parse_set_listing_page(html)
        for s in page_sets:
            sid = s["set_id"]
            if sid not in all_sets:
                all_sets[sid] = s

        progress_report(page_num, total_pages, "listings", last_pct)

    logger.info("  Collected %d unique sets from listings", len(all_sets))

    # Filter to quality sets (AND: must have both engagement and content)
    quality_sets = {
        sid: s for sid, s in all_sets.items()
        if s["likes"] >= MIN_LIKES and s["item_count"] >= MIN_ITEMS
    }

    # Fallback if likes parsing failed
    if len(quality_sets) < 30:
        logger.warning(
            "Only %d quality sets found — likes parsing may be incomplete. "
            "Taking top 500 sets by listing order instead.",
            len(quality_sets),
        )
        sorted_sets = list(all_sets.items())[:500]
        quality_sets = dict(sorted_sets)

    logger.info("=== Phase 2: Scraping %d Set Details ===", len(quality_sets))
    last_pct = []
    scraped = 0
    failed_details = 0
    kept_previous = 0
    total_quality = len(quality_sets)

    for sid, meta in list(quality_sets.items()):
        slug = re.sub(r"[^a-z0-9]+", "-", meta["name"].lower()).strip("-")
        url = f"{BASE_URL}/sets/{sid}/{slug}-{sid}/"
        html = fetch_page(url)

        if html is None:
            # Fetch FAILED: keep last run's data for this set (or leave it
            # out); never record an empty decorID/tag list as if it were real.
            failed_details += 1
            prev = previous_sets.get(str(sid))
            if prev:
                quality_sets[sid] = prev
                kept_previous += 1
            else:
                del quality_sets[sid]
        elif is_not_found(html):
            meta["decorIDs"] = []
            meta["tags"] = []
        else:
            detail = parse_set_detail(html)
            meta["decorIDs"] = detail["decorIDs"]
            if detail["tags"]:
                meta["tags"] = detail["tags"]
            else:
                meta["tags"] = []
            if detail["likes"] > meta.get("likes", 0):
                meta["likes"] = detail["likes"]

        scraped += 1
        progress_report(scraped, total_quality, "set details", last_pct)

    if failed_details:
        logger.warning("  %d set detail page(s) failed to fetch: %d kept from the previous "
                       "%s, %d left out (will retry next run)", failed_details,
                       kept_previous, SETS_OUTPUT.name, failed_details - kept_previous)

    carried = 0
    if failed_listings:
        # Sets listed only on a page we could not fetch would silently vanish.
        for sid_str, prev in previous_sets.items():
            try:
                sid = int(sid_str)
            except ValueError:
                continue
            if sid not in all_sets and sid not in quality_sets:
                quality_sets[sid] = prev
                carried += 1
        logger.warning("  %d listing page(s) failed to fetch -- carried over %d set(s) "
                       "from the previous %s", failed_listings, carried, SETS_OUTPUT.name)
    if kept_previous or carried:
        pipeline_http.note_fallback(kept_previous + carried)

    # Save
    output = {
        "metadata": {
            "scraped": time.strftime("%Y-%m-%d"),
            "total_sets_found": len(all_sets),
            "quality_sets_scraped": len(quality_sets),
            "fetch_failures": failed_listings + failed_details,
        },
        "sets": {str(sid): s for sid, s in quality_sets.items()},
    }
    SETS_OUTPUT.write_text(json.dumps(output, indent=2), encoding="utf-8")
    logger.info("Saved %d sets to %s", len(quality_sets), SETS_OUTPUT)

    # Stats
    sets_with_tags = sum(1 for s in quality_sets.values() if s.get("tags"))
    sets_with_items = sum(1 for s in quality_sets.values() if s.get("decorIDs"))
    total_refs = sum(len(s.get("decorIDs", [])) for s in quality_sets.values())
    unique_ids = set()
    for s in quality_sets.values():
        unique_ids.update(s.get("decorIDs", []))

    logger.info("  Sets with tags: %d / %d", sets_with_tags, len(quality_sets))
    logger.info("  Sets with items: %d / %d", sets_with_items, len(quality_sets))
    logger.info("  Total item refs: %d, unique decorIDs: %d", total_refs, len(unique_ids))


def _has_tags(tags: dict) -> bool:
    return bool(tags.get("culture") or tags.get("style")
                or tags.get("class") or tags.get("theme"))


def scrape_items(new_only: bool = False) -> None:
    """Scrape per-item culture/style tags for catalog items.

    If new_only=True, only scrape items not already present in the existing
    wowdb_item_tags.json output file. This is much faster for incremental updates.

    A page that FAILS to fetch (network error / 5xx / 403 / 429, see
    fetch_page) keeps the item's entry from the previous output file, or is
    left unrecorded so the next --new-only run retries it -- it is never
    written as empty tags. Only a genuine 404 records empty tags.
    """
    logger.info("=== Scraping Item Tags ===")

    if not CATALOG_PATH.exists():
        logger.error("enriched_catalog.json not found at %s", CATALOG_PATH)
        return

    with open(CATALOG_PATH, encoding="utf-8") as f:
        catalog = json.load(f)

    all_decor_ids = sorted(set(item["decorID"] for item in catalog if "decorID" in item))

    # Previous output: the skip-list for --new-only AND the fallback for any
    # page that fails to fetch this run (also under --no-cache / --force).
    existing_items = _load_previous(ITEMS_OUTPUT, "items")
    # Items whose fetch failed last run (kept from an older run, or missing)
    # are retried even by an incremental --new-only run.
    retry_ids = {str(d) for d in
                 _load_previous(ITEMS_OUTPUT, "metadata").get("fetch_failed_ids") or []}
    if new_only and existing_items:
        decor_ids = [did for did in all_decor_ids
                     if str(did) not in existing_items or str(did) in retry_ids]
        logger.info("  %d total decorIDs, %d already scraped, %d new/retry to scrape "
                    "(%d failed last run)", len(all_decor_ids), len(existing_items),
                    len(decor_ids), len(retry_ids))
        if not decor_ids:
            logger.info("  No new items to scrape — skipping.")
            return
    else:
        decor_ids = all_decor_ids

    logger.info("  Scanning %d decorIDs from catalog", len(decor_ids))

    items_data: dict[str, dict] = {}
    failed_ids: list[int] = []
    kept_previous = 0
    last_pct: list[int] = []

    for idx, did in enumerate(decor_ids):
        url = f"{BASE_URL}/decor/{did}/"
        html = fetch_page(url)

        if html is None:
            failed_ids.append(did)
            prev = existing_items.get(str(did))
            if prev is not None:
                items_data[str(did)] = prev
                kept_previous += 1
        elif is_not_found(html):
            items_data[str(did)] = {
                "culture": [], "style": [], "class": [], "theme": [],
            }
        else:
            items_data[str(did)] = parse_item_tags(html)

        progress_report(idx + 1, len(decor_ids), "items", last_pct)

    failed = len(failed_ids)
    if kept_previous:
        pipeline_http.note_fallback(kept_previous)
    if failed:
        logger.warning("  %d item page(s) failed to fetch: %d kept from the previous %s, "
                       "%d left unrecorded (will retry next run)",
                       failed, kept_previous, ITEMS_OUTPUT.name, failed - kept_previous)

    # Save — merge into existing data when in --new-only mode
    if new_only and existing_items:
        merged_items = dict(existing_items)
        merged_items.update(items_data)
        logger.info("Merged %d new items into %d existing (%d total)",
                     len(items_data), len(existing_items), len(merged_items))
    else:
        merged_items = items_data
    total_with_tags = sum(1 for v in merged_items.values() if _has_tags(v))
    output = {
        "metadata": {
            "scraped": time.strftime("%Y-%m-%d"),
            "total_items": len(merged_items),
            "items_with_tags": total_with_tags,
            "items_without_tags": len(merged_items) - total_with_tags,
            "fetch_failures": failed,
            # Retried by the next run (even --new-only); see above.
            "fetch_failed_ids": sorted(failed_ids),
        },
        "items": merged_items,
    }
    ITEMS_OUTPUT.write_text(json.dumps(output, indent=2), encoding="utf-8")
    logger.info("Saved %d items to %s", len(output["items"]), ITEMS_OUTPUT)
    logger.info("  With tags: %d, without: %d", output["metadata"]["items_with_tags"],
                output["metadata"]["items_without_tags"])


# --- Vendor sources ----------------------------------------------------------
_SOURCES_HDR = '<h5 class="text-primary">Sources</h5>'
_VENDOR_RE = re.compile(
    r'Vendor:\s*</span>\s*<a href="https://beta\.wowdb\.com/npcs/(\d+)"[^>]*>\s*(.*?)\s*<i',
    re.S)
# The faction badge's title attribute contains HTML (<strong>...), so anchor
# on the attribute list's closing quote rather than scanning [^>]*.
_FACTION_RE = re.compile(r'"\s*>\s*([HA])\s*</span>', re.S)
_ZONE_RE = re.compile(r'<span class="text-light">\s*\(([^)]*)\)\s*</span>', re.S)
_MAP_RE = re.compile(
    r'vendor-map-wrapper"\s*data-map-id="(\d+)"\s*data-coord-x="([\d.]+)"\s*'
    r'data-coord-y="([\d.]+)"', re.S)


def _sources_block(html: str) -> str:
    """Only this decor's OWN Sources section. The page also renders cards for
    related decor, each with its own vendors (e.g. decor 1322's page shows a
    'Horde Requisitions' card sold by Moz'def) — those must never be
    attributed to this item."""
    i = html.find(_SOURCES_HDR)
    if i < 0:
        return ""
    # The Sources block is followed by "Item Information" (Category:, Culture:,
    # Size: ... — labels that look like source kinds) and then related cards.
    ends = [e for e in (html.find('<h5 class="text-primary">', i + len(_SOURCES_HDR)),
                        html.find("Item Information", i),
                        html.find("item-card-sources", i)) if e > 0]
    return html[i:min(ends)] if ends else html[i:]


# Every source kind WoWDB labels in a decor's Sources block (enumerated over
# all cached pages, 2026-09-29).
SOURCE_KINDS = {"Vendor", "Quest", "Achievement", "Profession", "Crafting",
                "Shop", "Encounter", "Drop", "Treasure"}
_KIND_RE = re.compile(r'<span class="text-light">\s*([A-Za-z][A-Za-z \'-]{1,30}):\s*</span>')


def parse_item_source_kinds(html: str) -> list[str]:
    """Sorted unique source kinds in a decor's own Sources block, e.g.
    ["Vendor"] (vendor is the sole source) or ["Quest", "Vendor"]."""
    block = _sources_block(html or "")
    return sorted({m.group(1).strip() for m in _KIND_RE.finditer(block)} & SOURCE_KINDS)


# Non-vendor source details: "<span>Encounter: </span><span>Auchindoun -
# Teron'gor</span>" and "<span>Drop: </span><span>Self-Assembling Homeware Kit
# (Mechagon)</span>", optionally followed by a "(Zone)" span.
_DETAIL_RE = re.compile(
    r'<span class="text-light">\s*(Encounter|Drop|Treasure):\s*</span>\s*'
    r'<span class="text-light">([^<]*)</span>'
    r'(?:\s*<span class="text-light">\s*\(([^)<]*)\)\s*</span>)?', re.S)


def _detail_matches(html: str):
    for m in _DETAIL_RE.finditer(_sources_block(html or "")):
        text = html_module.unescape(re.sub(r"\s+", " ", m.group(2))).strip()
        zone = html_module.unescape(m.group(3)).strip() if m.group(3) else None
        if text:
            yield m.group(1), text, zone


def parse_item_encounters(html: str) -> list[dict]:
    """Encounter sources from a decor page: [{instance, boss, zone}], parsed
    from WoWDB's "Instance - Boss" text (zone = the optional "(Zone)" span).
    Pure (no I/O)."""
    out = []
    for kind, text, zone in _detail_matches(html):
        if kind != "Encounter":
            continue
        instance, sep, boss = text.partition(" - ")
        if not sep:
            instance, boss = "", text
        out.append({"instance": instance.strip() or None,
                    "boss": boss.strip(), "zone": zone})
    return out


def parse_item_drops(html: str) -> list[dict]:
    """Free-text Drop / Treasure sources: [{kind, text, zone}], zone = the
    optional "(Zone)" span. The text is kept verbatim: a trailing "(...)" in
    it may be a zone ("Self-Assembling Homeware Kit (Mechagon)") or not
    ("Twitch drop (Feb 26 to Mar 24)"), which only the consumer can tell
    (it knows the zone names). Pure (no I/O)."""
    return [{"kind": kind, "text": text, "zone": zone}
            for kind, text, zone in _detail_matches(html) if kind != "Encounter"]


def parse_item_vendors(html: str) -> list[dict]:
    """Vendor entries from a decor page: [{npcID, name, faction, zone, mapID,
    x, y}]. mapID/x/y are None when WoWDB shows no location for that vendor.
    Pure (no I/O) so it's unit-testable."""
    block = _sources_block(html or "")
    matches = list(_VENDOR_RE.finditer(block))
    out = []
    for k, m in enumerate(matches):
        seg_end = matches[k + 1].start() if k + 1 < len(matches) else len(block)
        seg = block[m.end():seg_end]
        fac = _FACTION_RE.search(seg[:1500])
        zone = _ZONE_RE.search(seg[:2500])
        mp = _MAP_RE.search(seg)
        out.append({
            "npcID": int(m.group(1)),
            "name": html_module.unescape(re.sub(r"\s+", " ", m.group(2))).strip(),
            "faction": {"H": "Horde", "A": "Alliance"}.get(fac.group(1)) if fac else None,
            "zone": html_module.unescape(zone.group(1)).strip() if zone else None,
            "mapID": int(mp.group(1)) if mp else None,
            "x": float(mp.group(2)) if mp else None,
            "y": float(mp.group(3)) if mp else None,
        })
    return out


def scrape_vendors(new_only: bool = False) -> None:
    """Parse vendor sources for every catalog decor into VENDORS_OUTPUT.

    Pages come through fetch_page, so already-cached decor costs no network;
    only uncached pages are fetched (rate-limited, identified UA). A page whose
    fetch FAILS (None, e.g. a transient 403 / network error) keeps its entry
    from the previous wowdb_vendors.json, or is left unrecorded so the next
    run retries it — recording [] would erase / strand it.
    """
    logger.info("=== Scraping WoWDB vendor sources ===")
    with open(CATALOG_PATH, encoding="utf-8") as f:
        catalog = json.load(f)
    all_ids = sorted({item["decorID"] for item in catalog if "decorID" in item})

    existing: dict = {}
    if VENDORS_OUTPUT.exists():
        with open(VENDORS_OUTPUT, encoding="utf-8") as f:
            existing = json.load(f)
    # Entries in the old list-only format predate "kinds" -> always re-parse.
    todo = [d for d in all_ids
            if not (new_only and isinstance(existing.get(str(d)), dict))]
    logger.info("  %d catalog decorIDs, %d to parse%s", len(all_ids), len(todo),
                " (incremental)" if new_only else "")

    result = dict(existing) if new_only else {}
    failed = 0
    kept_previous = 0
    last_pct: list[int] = []   # progress_report appends reported thresholds
    for idx, did in enumerate(todo):
        page = fetch_page(f"{BASE_URL}/decor/{did}/")
        if page is None:
            failed += 1
            prev = existing.get(str(did))
            if isinstance(prev, dict) and str(did) not in result:
                result[str(did)] = prev  # stale but real; never an empty stub
                kept_previous += 1
        else:
            entry = {"vendors": parse_item_vendors(page),
                     "kinds": parse_item_source_kinds(page)}
            # Non-vendor details, only when present (keeps the file small):
            # Encounter "Instance - Boss" and free-text Drop/Treasure sources.
            encounters = parse_item_encounters(page)
            if encounters:
                entry["encounters"] = encounters
            drops = parse_item_drops(page)
            if drops:
                entry["drops"] = drops
            result[str(did)] = entry
        progress_report(idx + 1, len(todo), "vendor pages", last_pct)

    if kept_previous:
        pipeline_http.note_fallback(kept_previous)

    with open(VENDORS_OUTPUT, "w", encoding="utf-8") as f:
        json.dump(result, f, indent=1, sort_keys=True)
    n_vendor = sum(1 for v in result.values() if v.get("vendors"))
    n_entries = sum(len(v.get("vendors") or []) for v in result.values())
    logger.info("  Wrote %s: %d decor, %d with vendors, %d vendor entries, "
                "%d fetch failures (%d kept from the previous run)",
                VENDORS_OUTPUT.name, len(result), n_vendor, n_entries, failed,
                kept_previous)


def main():
    parser = argparse.ArgumentParser(
        description="Scrape housing.wowdb.com for theme data"
    )
    parser.add_argument("--sets", action="store_true",
                        help="Scrape community-curated sets")
    parser.add_argument("--items", action="store_true",
                        help="Scrape per-item culture/style tags")
    parser.add_argument("--vendors", action="store_true",
                        help="Parse per-item vendor sources into wowdb_vendors.json")
    parser.add_argument("--all", action="store_true",
                        help="Scrape both sets and items")
    parser.add_argument("--no-cache", action="store_true",
                        help="Ignore cached responses")
    parser.add_argument("--cache-only", action="store_true",
                        help="Offline: parse cached pages only, never fetch "
                             "(uncached pages keep their previous output entry)")
    parser.add_argument("--new-only", action="store_true",
                        help="Only scrape items not already in wowdb_item_tags.json (incremental)")
    parser.add_argument("-v", "--verbose", action="store_true",
                        help="Verbose logging")
    args = parser.parse_args()

    level = logging.DEBUG if args.verbose else logging.INFO
    logging.basicConfig(
        level=level,
        format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
    )
    pipeline_http.report_health_at_exit("scrape_wowdb")

    if not args.sets and not args.items and not args.vendors and not args.all:
        parser.print_help()
        sys.exit(1)

    if args.no_cache and args.cache_only:
        parser.error("--no-cache and --cache-only are mutually exclusive")
    if args.no_cache:
        global _use_cache
        _use_cache = False
    if args.cache_only:
        global _cache_only
        _cache_only = True

    if args.sets or args.all:
        scrape_sets()

    if args.items or args.all:
        scrape_items(new_only=args.new_only)

    # Same decor pages as --items (all cached), so the pipeline's `--all`
    # produces vendor sources too.
    if args.vendors or args.all:
        scrape_vendors(new_only=args.new_only)

    if _cache_only and _cache_misses:
        logger.warning("cache-only: %d page(s) were not cached and were skipped "
                       "(previous entries kept)", _cache_misses)

    # Stamp cache metadata (non-fatal if it fails)
    try:
        from pipeline_metadata import stamp_after_scrape
        wdb_files = len([f for f in CACHE_DIR.iterdir() if f.suffix == ".html"])
        stamp_after_scrape(CACHE_DIR, source="wowdb (housing.wowdb.com)", total_files=wdb_files)
        logger.info("Cache metadata updated (%d files in wowdb_cache)", wdb_files)
    except Exception as exc:
        logger.warning("Failed to update cache metadata: %s", exc)

    logger.info("Done!")


if __name__ == "__main__":
    main()

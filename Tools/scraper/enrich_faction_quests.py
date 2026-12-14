"""
enrich_faction_quests.py - Discover cross-faction quest chains for decor items.

Some decor items (e.g. Gnomish Sprocket Table) have different quest chains
depending on the player's faction. This script discovers both faction's quests
by scraping Wowhead decor pages and parsing the structured "sources" data.

The Wowhead decor page contains a JSON sources array:
    "sources": [
        {"sourceType":4, "entityType":5, "entityId":54992, "name":"...", "starter":{...}},
        {"sourceType":4, "entityType":5, "entityId":55651, "name":"...", "starter":{...}}
    ]

sourceType=4 means Quest, entityType=5 means Quest entity.

For items currently marked as "horde" or "alliance" with a questID, if the
Wowhead page has quest sources for BOTH factions, the item should be "neutral"
with factionQuestChains.

Input:  data/enriched_catalog.json
Output: data/faction_quest_overrides.json

Usage:
    python enrich_faction_quests.py [--force]
"""

import argparse
import json
import hashlib
import logging
import re
import sys
import time
from pathlib import Path
from typing import Any, Optional

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

SCRIPT_DIR = Path(__file__).resolve().parent
DATA_DIR = SCRIPT_DIR / "data"
CACHE_DIR = DATA_DIR / "wowhead_cache"
INPUT_FILE = DATA_DIR / "enriched_catalog.json"
OUTPUT_FILE = DATA_DIR / "faction_quest_overrides.json"

REQUEST_DELAY = 2.0

# Identified pipeline UA via plain `requests` (wowhead_http). Browser UAs now
# get an HTTP 202 AWS-WAF bot-check page from Wowhead.
from wowhead_http import BLOCKED, HEADERS  # noqa: F401
import wowhead_http

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
)
logger = logging.getLogger("enrich_faction_quests")


# ---------------------------------------------------------------------------
# Manual overrides for items where Wowhead page parsing doesn't work
# ---------------------------------------------------------------------------

# decorID -> { "Alliance": { "questID": int, "questName": str },
#              "Horde":    { "questID": int, "questName": str } }
MANUAL_OVERRIDES: dict[int, dict] = {
    # Add entries here if automatic discovery fails for specific items
}


# ---------------------------------------------------------------------------
# Known Horde/Alliance zone associations for faction inference
# ---------------------------------------------------------------------------

HORDE_ZONES = {
    "zuldazar", "dazar'alor", "orgrimmar", "thunder bluff", "undercity",
    "silvermoon city", "nazmir", "vol'dun", "frostwall", "frostfire ridge",
}

ALLIANCE_ZONES = {
    "stormwind city", "ironforge", "darnassus", "the exodar", "boralus",
    "tiragarde sound", "stormsong valley", "drustvar", "lunarfall",
    "shadowmoon valley",
}


def _infer_faction_from_zone(zone_name: str) -> Optional[str]:
    """Infer faction from a zone name."""
    if not zone_name:
        return None
    lower = zone_name.lower()
    if lower in HORDE_ZONES:
        return "Horde"
    if lower in ALLIANCE_ZONES:
        return "Alliance"
    return None


# ---------------------------------------------------------------------------
# Cache helpers
# ---------------------------------------------------------------------------

def _cache_key(prefix: str, name: str) -> str:
    safe = hashlib.sha256(name.encode("utf-8")).hexdigest()[:16]
    readable = re.sub(r'[^\w\-]', '_', name)[:40]
    return f"{prefix}_{readable}_{safe}.json"


def cache_get(prefix: str, name: str) -> Optional[Any]:
    path = CACHE_DIR / _cache_key(prefix, name)
    if path.exists():
        try:
            with open(path, "r", encoding="utf-8") as f:
                return json.load(f)
        except (json.JSONDecodeError, OSError):
            return None
    return None


def cache_put(prefix: str, name: str, data: Any) -> None:
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    path = CACHE_DIR / _cache_key(prefix, name)
    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)


# ---------------------------------------------------------------------------
# Rate-limited HTTP
# ---------------------------------------------------------------------------

_last_request_time = 0.0


def _rate_limited_get(url: str) -> Optional[str]:
    """
    Fetch a Wowhead URL with rate limiting (identified UA).
    Returns text for a genuine 200, None for a 404/410 (cacheable "not
    found"), or BLOCKED for a 202 bot check / 403 / 429 / 5xx / network
    error -- callers must log + skip and NOT cache.
    """
    global _last_request_time

    elapsed = time.time() - _last_request_time
    if elapsed < REQUEST_DELAY:
        time.sleep(REQUEST_DELAY - elapsed)

    try:
        return wowhead_http.fetch(url, timeout=30, retry_delays=(30, 60))
    finally:
        _last_request_time = time.time()


# ---------------------------------------------------------------------------
# Wowhead decor page parsing
# ---------------------------------------------------------------------------

def _name_to_slug(name: str) -> str:
    """Convert an item name to a Wowhead URL slug."""
    slug = name.lower()
    slug = re.sub(r"['\"]", "", slug)
    slug = re.sub(r"[^a-z0-9]+", "-", slug)
    slug = slug.strip("-")
    return slug


def _extract_sources(html: str) -> Optional[list]:
    """
    Extract the sources array from a Wowhead decor page.

    The page contains JavaScript like:
        "sources":[{...},{...}]
    within a larger data object.
    """
    # Try to find the sources array in the page data
    match = re.search(r'"sources"\s*:\s*(\[.*?\])\s*[,}]', html, re.DOTALL)
    if not match:
        return None

    try:
        return json.loads(match.group(1))
    except json.JSONDecodeError:
        pass

    # Try a more lenient extraction: find balanced brackets
    start = match.start(1)
    depth = 0
    end = start
    for i in range(start, min(start + 10000, len(html))):
        if html[i] == '[':
            depth += 1
        elif html[i] == ']':
            depth -= 1
            if depth == 0:
                end = i + 1
                break

    if end > start:
        try:
            return json.loads(html[start:end])
        except json.JSONDecodeError:
            pass

    return None


def _get_quest_sources(sources: list) -> list[dict]:
    """Filter sources to quest entries only (sourceType=4, entityType=5)."""
    quests = []
    for src in sources:
        if src.get("sourceType") == 4 and src.get("entityType") == 5:
            quest = {
                "questID": src.get("entityId"),
                "questName": src.get("name"),
            }
            # Try to infer faction from starter zone
            starter = src.get("starter", {})
            area = starter.get("area", {})
            zone_name = area.get("name", "")
            faction = _infer_faction_from_zone(zone_name)
            if faction:
                quest["faction"] = faction
                quest["starterZone"] = zone_name
            quests.append(quest)
    return quests


def fetch_decor_sources(decor_id: int, name: str, force: bool = False) -> Optional[list]:
    """
    Fetch quest sources for a decor item from Wowhead.

    Returns list of quest source dicts, or None when BLOCKED with nothing
    cached (a BLOCKED re-fetch falls back to the cached entry).
    """
    cache_name = str(decor_id)

    if not force:
        cached = cache_get("decor_sources", cache_name)
        if cached is not None:
            return cached

    slug = _name_to_slug(name)
    url = f"https://www.wowhead.com/decor/{slug}-{decor_id}"
    html = _rate_limited_get(url)

    if html == BLOCKED:
        # Never cache. Under --force the cache still holds the last good
        # result -- keep it rather than reclassifying the item as single-faction.
        prior = cache_get("decor_sources", cache_name)
        if prior is not None:
            logger.warning("Wowhead blocked decor %d (%s) — keeping previously cached data",
                           decor_id, name)
            wowhead_http.note_fallback()
            return prior
        logger.warning("Wowhead blocked decor %d (%s) — skipping (not cached)", decor_id, name)
        return None

    if not html:  # genuine 404
        cache_put("decor_sources", cache_name, [])
        return []

    sources = _extract_sources(html)
    if not sources:
        logger.debug("No sources found for decor %d (%s)", decor_id, name)
        cache_put("decor_sources", cache_name, [])
        return []

    quest_sources = _get_quest_sources(sources)
    cache_put("decor_sources", cache_name, quest_sources)
    return quest_sources


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def main() -> None:
    parser = argparse.ArgumentParser(
        description="Discover cross-faction quest chains for HearthAndSeek items.",
    )
    parser.add_argument(
        "--force", action="store_true",
        help="Re-fetch all decor pages, ignoring cache",
    )
    args = parser.parse_args()
    wowhead_http.report_health_at_exit("enrich_faction_quests")

    DATA_DIR.mkdir(parents=True, exist_ok=True)
    CACHE_DIR.mkdir(parents=True, exist_ok=True)

    # Previous output: fallback for items whose page is BLOCKED (uncached).
    previous_overrides: dict = {}
    if OUTPUT_FILE.exists():
        try:
            with open(OUTPUT_FILE, "r", encoding="utf-8") as f:
                previous_overrides = json.load(f) or {}
        except (OSError, ValueError) as exc:
            logger.warning("Could not read previous %s: %s", OUTPUT_FILE.name, exc)

    if not INPUT_FILE.exists():
        logger.error("Input not found: %s", INPUT_FILE)
        sys.exit(1)

    with open(INPUT_FILE, "r", encoding="utf-8") as f:
        catalog = json.load(f)

    # Find items with faction-specific quests
    candidates = []
    for item in catalog:
        faction = item.get("faction")
        quest_id = item.get("questID")
        if faction in ("horde", "alliance") and quest_id:
            candidates.append(item)

    logger.info("Found %d items with faction-specific quests", len(candidates))

    # Process each candidate
    overrides: dict[str, dict] = {}
    fetched = 0
    cross_faction = 0
    single_faction = 0
    manual = 0

    for item in candidates:
        decor_id = item["decorID"]
        name = item["name"]
        known_quest_id = item["questID"]
        known_faction = item["faction"].capitalize()  # "horde" → "Horde"
        other_faction = "Alliance" if known_faction == "Horde" else "Horde"

        # Check manual overrides first
        if decor_id in MANUAL_OVERRIDES:
            overrides[str(decor_id)] = {
                "decorID": decor_id,
                "name": name,
                **MANUAL_OVERRIDES[decor_id],
            }
            manual += 1
            logger.info("  [MANUAL] %s (decorID %d)", name, decor_id)
            continue

        # Fetch decor page
        quest_sources = fetch_decor_sources(decor_id, name, force=args.force)
        fetched += 1

        if quest_sources is None and str(decor_id) in previous_overrides:
            # BLOCKED and uncached: keep last run's cross-faction entry.
            overrides[str(decor_id)] = previous_overrides[str(decor_id)]
            cross_faction += 1
            wowhead_http.note_fallback()
            logger.warning("  [STALE]  %s (decorID %d) — blocked, kept previous entry",
                           name, decor_id)
            continue

        if not quest_sources or len(quest_sources) < 2:
            single_faction += 1
            logger.info("  [SINGLE] %s (decorID %d) — %d quest source(s)",
                         name, decor_id, len(quest_sources) if quest_sources else 0)
            continue

        # Multiple quest sources — find cross-faction quest
        other_quest = None
        for qs in quest_sources:
            if qs["questID"] != known_quest_id:
                # Verify this is actually the other faction
                if qs.get("faction") == other_faction:
                    other_quest = qs
                    break
                elif not qs.get("faction"):
                    # Can't determine faction from zone — assume it's the other one
                    other_quest = qs
                    break

        if other_quest:
            cross_faction += 1
            override_entry = {
                "decorID": decor_id,
                "name": name,
                known_faction: {
                    "questID": known_quest_id,
                    "questName": item.get("quest", ""),
                },
                other_faction: {
                    "questID": other_quest["questID"],
                    "questName": other_quest.get("questName", ""),
                },
            }
            overrides[str(decor_id)] = override_entry
            logger.info(
                "  [CROSS]  %s (decorID %d): %s quest %d, %s quest %d",
                name, decor_id,
                known_faction, known_quest_id,
                other_faction, other_quest["questID"],
            )
        else:
            single_faction += 1
            logger.info("  [SINGLE] %s (decorID %d) — no cross-faction quest found",
                         name, decor_id)

    # Summary
    logger.info("")
    logger.info("=" * 60)
    logger.info("FACTION QUEST DISCOVERY SUMMARY")
    logger.info("=" * 60)
    logger.info("Candidates:         %d", len(candidates))
    logger.info("  Cross-faction:    %d", cross_faction)
    logger.info("  Single-faction:   %d", single_faction)
    logger.info("  Manual overrides: %d", manual)
    logger.info("  Pages fetched:    %d", fetched)

    # Write output
    with open(OUTPUT_FILE, "w", encoding="utf-8") as f:
        json.dump(overrides, f, indent=2, ensure_ascii=False)

    logger.info("")
    logger.info("Output: %s (%d entries)", OUTPUT_FILE, len(overrides))

    if overrides:
        logger.info("")
        logger.info("Cross-faction items found:")
        for entry in overrides.values():
            logger.info("  %s (decorID %d):", entry["name"], entry["decorID"])
            for faction in ("Alliance", "Horde"):
                if faction in entry:
                    fq = entry[faction]
                    logger.info("    %s: quest %d (%s)",
                                faction, fq["questID"], fq.get("questName", ""))


if __name__ == "__main__":
    main()

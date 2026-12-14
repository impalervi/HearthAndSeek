#!/usr/bin/env python3
"""
suggest_comment_sources.py - Collect highly upvoted Wowhead comments for
items that still have NO source after output_catalog_lua.py, as REVIEW
material for data/comment_sources.json. Nothing is applied automatically.

Comment-derived sources are a fallback only (see output_catalog_lua.
apply_comment_sources): the deterministic passes (in-game dump, WoWDB,
Wowhead sourcemore) always run first. This script lists what is left and
gathers the evidence a human (or an AI reviewer) needs to write an entry.

Steps:
  1. Read Data/CatalogData.lua and pick items with sourceType "Other" and no
     sourceDetail (optionally also items with a source but no zone).
     Items already in data/comment_sources.json are skipped (--include-reviewed
     keeps them).
  2. Fetch each item's Wowhead page via wowhead_http.fetch (identified UA).
     The comments ("var lv_comments0 = [...]") are cached as
     data/wowhead_cache/item_comments_<itemID>.json. A BLOCKED fetch is
     logged and skipped, never cached (a previously cached value is kept);
     only a 404 or a real item page without comments is cached as empty.
  3. Keep comments rated >= --min-rating (default 5) and write
     data/comment_source_candidates.json, best-rated first, with the
     [npc=..]/[item=..]/[zone=..] references each comment mentions.

Usage:
    python suggest_comment_sources.py                  # all source-less items
    python suggest_comment_sources.py --ids 764,1261   # specific decorIDs
    python suggest_comment_sources.py --include-zoneless --min-rating 10
    python suggest_comment_sources.py --force          # re-fetch cached pages

Review workflow: docs next to this script (COMMENT_SOURCES.md).
"""

from __future__ import annotations

import argparse
import json
import logging
import re
import sys
import time
from datetime import date
from pathlib import Path
from typing import Any, Optional

import wowhead_http
from wowhead_http import BLOCKED

SCRIPT_DIR = Path(__file__).resolve().parent
DATA_DIR = SCRIPT_DIR / "data"
CACHE_DIR = DATA_DIR / "wowhead_cache"
LUA_CATALOG = SCRIPT_DIR.parent.parent / "Data" / "CatalogData.lua"
COMMENT_SOURCES_JSON = DATA_DIR / "comment_sources.json"
OUTPUT_FILE = DATA_DIR / "comment_source_candidates.json"

ITEM_URL = "https://www.wowhead.com/item={}"
REQUEST_DELAY = 2.0      # seconds between Wowhead requests
DEFAULT_MIN_RATING = 5

logger = logging.getLogger("suggest_comment_sources")


# ---------------------------------------------------------------------------
# Candidates from the generated catalog
# ---------------------------------------------------------------------------

_LUA_ITEM_RE = re.compile(r"\n    \[(\d+)\] = \{\n(.*?)\n    \},", re.S)
_LUA_FIELD_RE = re.compile(r'^\s{8}(\w+) = (?:"((?:[^"\\]|\\.)*)"|(-?[\d.]+)),$', re.M)


def _lua_unescape(s: str) -> str:
    return re.sub(r"\\(.)", lambda m: {"n": "\n", "t": "\t"}.get(m.group(1), m.group(1)), s)


def parse_catalog_items(lua_text: str) -> list[dict]:
    """Top-level scalar fields of each NS.CatalogData.Items entry."""
    start = lua_text.find("NS.CatalogData.Items = {")
    if start < 0:
        return []
    end = lua_text.find("\n}\n", start)
    block = lua_text[start:end + 2 if end >= 0 else len(lua_text)]
    items = []
    for m in _LUA_ITEM_RE.finditer(block):
        fields: dict[str, Any] = {}
        for f in _LUA_FIELD_RE.finditer(m.group(2)):
            if f.group(2) is not None:
                fields[f.group(1)] = _lua_unescape(f.group(2))
            else:
                num = f.group(3)
                fields[f.group(1)] = float(num) if "." in num else int(num)
        fields["decorID"] = int(m.group(1))
        items.append(fields)
    return items


def select_candidates(items: list[dict], reviewed: set[int],
                      include_zoneless: bool = False,
                      include_reviewed: bool = False,
                      ids: Optional[set[int]] = None) -> list[dict]:
    """Items with no source (sourceType "Other" without a detail), plus --
    with include_zoneless -- items that have a source but no zone."""
    out = []
    for it in items:
        did = it["decorID"]
        if ids is not None:
            if did in ids:
                out.append(it)
            continue
        if did in reviewed and not include_reviewed:
            continue
        no_source = it.get("sourceType") == "Other" and not it.get("sourceDetail")
        no_zone = not it.get("zone")
        if no_source or (include_zoneless and no_zone):
            out.append(it)
    return out


# ---------------------------------------------------------------------------
# Comment extraction
# ---------------------------------------------------------------------------

_LV_COMMENTS_RE = re.compile(r"var\s+lv_comments0\s*=\s*")


def has_comment_block(html: str) -> bool:
    return bool(html) and _LV_COMMENTS_RE.search(html) is not None


def is_real_item_page(html: Optional[str]) -> bool:
    """A real Wowhead item page (not a truncated / challenge response). Real
    pages are 30KB+ and embed the item data blobs or the comments listview."""
    if not html or len(html) < 4096:
        return False
    return ("WH.Gatherer.addData" in html or "g_items[" in html
            or '"jsonequip"' in html or has_comment_block(html))


def parse_comments(html: str) -> list[dict]:
    """Flatten `var lv_comments0 = [...]` into
    [{rating, date, user, body, reply, replies, outOfDate}] (top-level
    comments followed by their replies). Deleted comments are skipped."""
    m = _LV_COMMENTS_RE.search(html or "")
    if not m:
        return []
    try:
        data, _ = json.JSONDecoder().raw_decode(html, m.end())
    except ValueError:
        logger.warning("lv_comments0 present but not valid JSON -- ignored")
        return []
    out: list[dict] = []

    def walk(c: dict, reply: bool) -> None:
        if not isinstance(c, dict) or c.get("deleted"):
            return
        replies = [r for r in (c.get("replies") or []) if isinstance(r, dict)]
        out.append({
            "rating": c.get("rating") or 0,
            "date": c.get("date") or c.get("creationdate"),
            "user": c.get("user") or c.get("username"),
            "body": c.get("body") or "",
            "reply": reply,
            "replies": len(replies) if not reply else 0,
            "outOfDate": bool(c.get("outofdate")),
        })
        for r in replies:
            walk(r, True)

    for c in data if isinstance(data, list) else []:
        walk(c, False)
    return out


_REF_RE = re.compile(r"\[(npc|item|object|zone|quest|achievement)=(\d+)\]")
_URL_REF_RE = re.compile(r"wowhead\.com/(npc|item|object|zone|quest|achievement)=(\d+)")


def comment_refs(body: str) -> list[str]:
    """Wowhead references a comment mentions, e.g. ["npc=13217", "item=246697"]."""
    seen: list[str] = []
    for m in list(_REF_RE.finditer(body)) + list(_URL_REF_RE.finditer(body)):
        ref = f"{m.group(1)}={m.group(2)}"
        if ref not in seen:
            seen.append(ref)
    return seen


# ---------------------------------------------------------------------------
# Cached fetch
# ---------------------------------------------------------------------------

def _cache_path(item_id: int) -> Path:
    return CACHE_DIR / f"item_comments_{item_id}.json"


def cache_get(item_id: int) -> Optional[dict]:
    path = _cache_path(item_id)
    if not path.exists():
        return None
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, ValueError):
        return None
    return data if isinstance(data, dict) else None


def cache_put(item_id: int, data: dict) -> None:
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    with open(_cache_path(item_id), "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)


_last_request = 0.0


def _throttled_fetch(url: str) -> Any:
    global _last_request
    wait = REQUEST_DELAY - (time.time() - _last_request)
    if wait > 0:
        time.sleep(wait)
    try:
        return wowhead_http.fetch(url, timeout=30, retry_delays=(30,))
    finally:
        _last_request = time.time()


def get_item_comments(item_id: int, force: bool = False) -> tuple[Optional[list[dict]], str]:
    """(comments, status) for an item. status: "cached", "fetched",
    "not-found", "blocked" (comments = previous cache or None), "no-page"
    (a 200 that isn't a real item page -- treated like blocked)."""
    cached = cache_get(item_id)
    if cached is not None and not force:
        return cached.get("comments") or [], "cached"
    html = _throttled_fetch(ITEM_URL.format(item_id))
    if html is BLOCKED or html == BLOCKED:
        if cached is not None:
            wowhead_http.note_fallback()
        return (cached.get("comments") or []) if cached else None, "blocked"
    today = date.today().isoformat()
    if html is None:  # genuine 404/410
        cache_put(item_id, {"itemID": item_id, "checked": today,
                            "notFound": True, "comments": []})
        return [], "not-found"
    if not is_real_item_page(html):
        logger.warning("itemID=%d: response is not a real item page -- not cached", item_id)
        if cached is not None:
            wowhead_http.note_fallback()
        return (cached.get("comments") or []) if cached else None, "no-page"
    comments = parse_comments(html)
    cache_put(item_id, {"itemID": item_id, "checked": today, "comments": comments})
    return comments, "fetched"


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

def build_candidate(item: dict, comments: list[dict], min_rating: int) -> dict:
    kept = sorted((dict(c) for c in comments if (c.get("rating") or 0) >= min_rating),
                  key=lambda c: -(c.get("rating") or 0))
    for c in kept:
        c["refs"] = comment_refs(c.get("body") or "")
    return {
        "name": item.get("name"),
        "itemID": item.get("itemID"),
        "url": ITEM_URL.format(item.get("itemID")) + "#comments",
        "current": {k: item.get(k) for k in ("sourceType", "sourceDetail", "zone",
                                              "expansion") if item.get(k)},
        "comments": kept,
    }


def load_reviewed() -> set[int]:
    try:
        with open(COMMENT_SOURCES_JSON, encoding="utf-8") as f:
            return {int(k) for k in json.load(f).get("items", {})}
    except (OSError, ValueError):
        return set()


def parse_args(argv=None) -> argparse.Namespace:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--min-rating", type=int, default=DEFAULT_MIN_RATING,
                   help="Keep comments rated at least this (default %(default)s).")
    p.add_argument("--include-zoneless", action="store_true",
                   help="Also include items that have a source but no zone.")
    p.add_argument("--include-reviewed", action="store_true",
                   help="Also include items already in comment_sources.json.")
    p.add_argument("--ids", default=None,
                   help="Comma-separated decorIDs to check (ignores the filters).")
    p.add_argument("--force", action="store_true",
                   help="Re-fetch pages even if their comments are cached.")
    p.add_argument("--limit", type=int, default=None, help="Process at most N items.")
    return p.parse_args(argv)


def main(argv=None) -> int:
    args = parse_args(argv)
    logging.basicConfig(level=logging.INFO,
                        format="%(asctime)s [%(levelname)s] %(message)s")
    wowhead_http.report_health_at_exit("suggest_comment_sources")

    if not LUA_CATALOG.exists():
        logger.error("%s not found -- run output_catalog_lua.py first", LUA_CATALOG)
        return 1
    items = parse_catalog_items(LUA_CATALOG.read_text(encoding="utf-8"))
    ids = ({int(x) for x in args.ids.split(",") if x.strip()} if args.ids else None)
    cands = select_candidates(items, load_reviewed(), args.include_zoneless,
                              args.include_reviewed, ids)
    cands = [c for c in cands if c.get("itemID")]
    if args.limit is not None:
        cands = cands[:args.limit]
    logger.info("%d catalog items, %d candidate(s) to check", len(items), len(cands))

    out: dict[str, dict] = {}
    tally: dict[str, int] = {}
    for it in cands:
        comments, status = get_item_comments(int(it["itemID"]), force=args.force)
        tally[status] = tally.get(status, 0) + 1
        if comments is None:
            logger.warning("decorID=%s itemID=%s: blocked, no cached comments -- skipped",
                           it["decorID"], it["itemID"])
            continue
        entry = build_candidate(it, comments, args.min_rating)
        out[str(it["decorID"])] = entry
        logger.info("decorID=%s '%s': %d comment(s), %d rated >= %d (%s)",
                    it["decorID"], it.get("name"), len(comments),
                    len(entry["comments"]), args.min_rating, status)

    result = {
        "metadata": {
            "generated": date.today().isoformat(),
            "minRating": args.min_rating,
            "candidates": len(cands),
            "withComments": sum(1 for v in out.values() if v["comments"]),
            "fetch": tally,
            "note": ("Review material only -- nothing here is applied. Copy a "
                     "verified source into data/comment_sources.json."),
        },
        "items": out,
    }
    with open(OUTPUT_FILE, "w", encoding="utf-8") as f:
        json.dump(result, f, indent=1, ensure_ascii=False)
    logger.info("Wrote %s: %d item(s), %d with comments rated >= %d (fetch: %s)",
                OUTPUT_FILE.name, len(out), result["metadata"]["withComments"],
                args.min_rating, tally)
    return 0


if __name__ == "__main__":
    sys.exit(main())

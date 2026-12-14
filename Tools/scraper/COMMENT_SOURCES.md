# Comment-Derived Sources (fallback only)

Some decorations have no source in the in-game catalog dump, or only a
placeholder ("Promotion", vendor "World Vendors"). Highly upvoted Wowhead
comments often say where they come from. This document describes how such
comments are used: **only as a fallback** to the deterministic data, and
only after a human (or AI) review.

---

## Order of precedence (output_catalog_lua.py)

For an item without a real source, after the in-game dump, Silvermoon
overrides, `MANUAL_ITEM_FIXUPS` and the WoWDB vendor classification:

1. **WoWDB Encounter** ("Instance - Boss", `encounters` in
   `data/wowdb_vendors.json`) -> `Drop`, boss name matched to the in-game
   Encounter Journal (`data/boss_dump.json`), instance as zone.
2. **Wowhead sourcemore NPC** -> `Vendor`, only with evidence the NPC sells
   it (WoWDB lists the NPC, WoWDB kinds include Vendor, or Wowhead has vendor
   costs). Prefers an NPC WoWDB lists, then one with coordinates. Location
   from WoWDB (map + coords as a unit), else Wowhead. Boss NPCs
   (`PROMOTED_NPC_DROPS`) and unverified Dennia Silvertongue are skipped.
3. **Wowhead "contained in item"** (sourcemore type 3) -> `Treasure` with
   the container name; zone from WoWDB's drop text when it names one
   ("Self-Assembling Homeware Kit (Mechagon)").
4. **WoWDB free-text Drop / Treasure** -> `Treasure` if it names a container
   (chest, cache, kit, ...), else `Drop`.
5. **`data/comment_sources.json`** -- applied only if 1-4 found nothing.
   An entry's zone is used only when the item still has no zone.

The run log says which comment entries were APPLIED or superseded, and
WARNs when deterministic data disagrees with an entry (source or zone).
`EXPANSION_OVERRIDES` work the same way: used only when the zone / vendor
zone / profession tier gives no expansion.

`wowdb_vendors.json` can be re-derived offline from the cached WoWDB pages:

    python scrape_wowdb.py --vendors --cache-only

## Finding new candidates

    python suggest_comment_sources.py            # or: run_pipeline.py --suggest-comment-sources

It reads `Data/CatalogData.lua`, takes items with `sourceType = "Other"` and
no detail (`--include-zoneless` adds items without a zone), skips items
already in `comment_sources.json`, fetches each Wowhead item page through
`wowhead_http.fetch` (identified UA; a BLOCKED fetch is never cached), caches
the comments as `data/wowhead_cache/item_comments_<itemID>.json` and writes
`data/comment_source_candidates.json`: comments rated >= 5 (`--min-rating`),
best first, with the `npc=` / `item=` / `zone=` references they mention.
**Nothing in that file is applied.**

## Review checklist

- Use a comment only if it names a specific vendor, boss, container or zone,
  is rated +5 or more, and is not contradicted by newer comments or
  `outOfDate`.
- Verify named NPCs against Wowhead NPC data; put their pins in
  `VENDOR_COORDS` (NPC facts, not item facts).
- Add the entry to `data/comment_sources.json` (keyed by decorID):
  `sources` (`[{"type": ..., "value": ...}]`), optional `zone`, `vendor`,
  `npcID`, `faction`, and `evidence` = `{url, ratings, excerpt, checked}`.
  Structured fields only, no free-text hints. Plain ASCII.
- Regenerate (`python output_catalog_lua.py`) and check the log: the entry
  must say APPLIED; a DISAGREES warning means the scraped data has caught up
  -- prefer it and consider removing the entry.

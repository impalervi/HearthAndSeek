# Scan & Update Decor Items

Guided workflow for discovering newly added decor items in WoW and updating the HearthAndSeek catalog.

## Skill Definition

- name: scan-decor
- description: Scan for new in-game decor items and run the data pipeline to update the catalog
- user_invocable: true

## Instructions

This skill walks through the full new-item discovery and cataloging workflow. Follow each phase in order, pausing for user action where noted.

### Hard rule: wait for user to test before merging

Any feature branch you work on — once committed — MUST be deployed to
the game folder and tested by the user in-game before it is merged into
any `release/*` branch, merged to `main`, tagged, or pushed. Tests
passing is NOT confirmation. "Deployed" is NOT confirmation. Only the
user saying it works (or equivalent: "merge it", "looks good",
"ship it") counts.

If you're about to switch branches to merge and the user hasn't
confirmed in-game, stop and ask ("Ready to merge?"). On this repo the
user is the only one who can run WoW; visual/behavioral regressions
only surface there. See `feedback_merge_after_testing.md` in the
global memory for the incident log.

### Hard rule: NEVER touch the caches

`Tools/scraper/data/wowhead_cache/` and `Tools/scraper/data/wowdb_cache/`
are sacred. Files in those directories represent **hours of rate-limited
scraping** and are the only reliable copy of community data that can
change or disappear upstream. Before doing ANY cache-modifying operation:

1. **Stop.** Tell the user exactly which files you want to delete and why.
2. **Wait for explicit in-conversation agreement** before proceeding.
   "Re-run enrichment" is NOT agreement to touch the cache.
3. **Never** run `rm`, `find -delete`, `os.remove`, or any pattern-based
   deletion over the cache as part of a larger task.
4. **Never assume** that `null`, `[]`, `{}`, or `{"error": ...}` contents
   mean a cache entry is stale. They can be legitimate "no data" results.
5. If the user agrees to a cache change, **run `scripts/backup_cache.sh`
   first** as a safety net.

The authoritative, binding version of these rules (plus the incident
history that motivated them) lives in `docs/CACHES.md` at the repo root.
Read it before any cache-adjacent work. The short `CLAUDE.md` stubs
inside each cache directory just point back there.

On a fresh clone the cache dirs may not exist yet; the pipeline creates
them on first run. If stubs are missing, run
`scripts/init_cache_readmes.sh` to re-create them.

### Item notes — READ AFTER EVERY SCAN

`Tools/scraper/item_notes/` holds persistent Markdown notes about specific
items (one Markdown file per topic, with a small YAML frontmatter block).
This is durable memory across scans. See `Tools/scraper/item_notes/README.md`
for the schema.

- **Always read every `Tools/scraper/item_notes/*.md` with `status: open`
  during a scan** and surface them to the user in the Phase 8 report, so
  recurring decisions aren't re-litigated each week.
- Notes with `action: exclude` are read automatically by
  `parse_catalog_dump.py`: their `decorIDs` are filtered out of the catalog
  at parse time AND pruned from `catalog_dump.json` if previously merged
  (logged to `filtered_items.json` with the note's title). This is how we
  permanently keep out items that can't ship — e.g. items whose 3D models
  don't exist in our region. A fresh `/hs dump new` re-discovers them
  in-game every time, but the parse step drops them on every run.
- To add a new exclusion: create a note with `action: exclude` and the
  `decorIDs`, then re-run `parse_catalog_dump.py --merge` (the self-heal
  prune removes any already-merged copies). To un-exclude: set the note's
  `status: resolved` (or delete it) and re-scan.

### Version bump — do it immediately when a release branch is created

Whenever a NEW `release/v<X.Y.Z>` branch is created, bump the addon version
to match **right away**, as the first commit on that branch — do not defer
it to packaging time. Set both:
- `HearthAndSeek.toc` → `## Version: <X.Y.Z>`
- `Core/Constants.lua` → `NS.ADDON_VERSION = "<X.Y.Z>"`

(Leave `## Interface:` alone — that tracks the live game build, not the
addon version; it only changes on a new game patch.) Commit as e.g.
`Bump version to <X.Y.Z> (new release branch)`. This keeps the branch
self-describing from commit one; a later release that adds items only
needs the What's New + changelog, not a version bump.

### Phase 1: Prepare for In-Game Dump

1. A scan ALWAYS runs on a feature branch off a release branch — never
   directly on a release branch, and never off main. Before creating
   anything, ask the user which release branch to target:

   > "Is there an existing `release/*` branch you want this scan to land
   > on, or should I cut a new one — and what version (e.g. `v2.0.3`)?"

   Then:
   - If an existing release branch was named, check it out.
   - If a NEW release branch is needed, create it off `main` using
     `release/v<version>` per the user's answer (the user picks the
     version — don't guess it). **Immediately bump the version to match
     the branch** (see the "Version bump" rule above) and commit, before
     anything else. If the scan later finds 0 items and the release branch
     is deleted, the bump is discarded with it — no harm.
   - Off the chosen release branch, create a feature branch named
     `feature/update-item-database-<YYYY-MM-DD>` using today's date.
2. Enable DEV_MODE in `Core/Constants.lua`:
   ```lua
   NS.DEV_MODE = true
   ```
3. Clean deploy to the game folder using `deploy.config.json` includes:
   - `HearthAndSeek.toc`, `Core`, `Data`, `Modules`, `UI`, `Libs`, `Media`
   - Target: `D:/Games/World of Warcraft/_retail_/Interface/AddOns/HearthAndSeek/`
4. Tell the user to do the following in-game:
   - `/reload` to pick up the deploy
   - `/hs dump new` to scan for new items (scans decorIDs 1-40000, skips known items)
   - Wait for "Incremental dump complete: X new items found" message
   - `/reload` again to flush SavedVariables to disk
5. Wait for user confirmation before proceeding.

### Phase 2: Back Up the Database

**CRITICAL: Always create a backup before any data modification.**

1. Back up all pipeline data files:
   ```bash
   cd d:/Programming/WoWAddons/HearthAndSeek/Tools/scraper/data
   tar -czf backups/data_files_$(date +%Y%m%d_%H%M%S).tar.gz \
       catalog_dump.json enriched_catalog.json quest_chains.json \
       quest_givers.json item_themes.json item_versions.json \
       enriched_catalog_extra.json wowdb_item_tags.json 2>/dev/null
   ```
2. Verify the backup was created:
   ```bash
   ls -lh backups/data_files_*.tar.gz | tail -1
   ```
3. Report the backup filename and size to the user.

### Phase 3: Parse and Merge the Dump

**IMPORTANT:** Use `--merge` flag to add new items to the existing catalog, NOT replace it.

1. The SavedVariables file is at: `D:/Games/World of Warcraft/_retail_/WTF/Account/82479387#1/SavedVariables/HearthAndSeek.lua`
2. The parse script prompts for the current WoW patch version interactively. Ask the user what patch version the game is on (e.g., `12.0.1`), then pipe it in:
   ```bash
   cd d:/Programming/WoWAddons/HearthAndSeek/Tools/scraper
   echo "<patch_version>" | python parse_catalog_dump.py --merge
   ```
3. Verify the merge result:
   - The output should show "Merged N new items into M existing (TOTAL total)"
   - TOTAL should equal the previous catalog count + N new items
   - If the count is wrong, restore from the backup and investigate
4. Cross-check against `enriched_catalog.json` to ensure no items were lost:
   ```python
   python -c "
   import json
   enriched = json.load(open('data/enriched_catalog.json'))
   dump = json.load(open('data/catalog_dump.json'))
   e_ids = {i['decorID'] for i in enriched}
   d_ids = {i['decorID'] for i in dump}
   missing = e_ids - d_ids
   if missing:
       print(f'WARNING: {len(missing)} items in enriched but not in dump: {sorted(missing)}')
   else:
       print(f'OK: dump ({len(d_ids)}) contains all enriched items ({len(e_ids)}) + {len(d_ids - e_ids)} new')
   "
   ```

**NEVER run `parse_catalog_dump.py` without `--merge` when doing incremental scans.** Running without `--merge` replaces the entire catalog_dump.json with only the new items from SavedVariables.

### Phase 4: Run the Pipeline

Recommend **full pipeline starting from enrich_catalog** for new items since they need Wowhead enrichment. The cache handles previously-fetched data, so only new items trigger network requests.

**IMPORTANT:** Since Phase 3 already parsed and merged the dump, always start from `enrich_catalog` to avoid the pipeline's `parse_catalog_dump` stage overwriting `catalog_dump.json` without `--merge`.

**ALWAYS run the pipeline in the background** with output redirected to a log file, and poll the log periodically to show the user progress. The pipeline can take 90 seconds to several minutes depending on how many new items need Wowhead/WoWDB enrichment, and a silent foreground wait looks like the agent has frozen.

Pattern:
```bash
# Start the pipeline in the background, tee'ing output to a log
python run_pipeline.py --from enrich_catalog --deploy > /tmp/pipeline.log 2>&1
# ^ launch via the Bash tool with run_in_background: true

# Then poll /tmp/pipeline.log at sensible intervals using BashOutput,
# surfacing the latest [INFO] STAGE lines to the user as progress updates.
# Do NOT block on a long-running foreground Bash call.
```

Show the user each stage transition as it happens (e.g. "enrich_catalog → enrich_quest_chains"), plus the final PIPELINE SUMMARY when the process exits. If polling shows no progress for >60s, investigate — don't assume it's still making progress.

Other modes (only use if user requests):
- **Skip enrichment** (use cached Wowhead data): `python run_pipeline.py --from output_catalog_lua --deploy`
- **Resume from a failed stage**: `python run_pipeline.py --from <stage_name> --deploy`

Pipeline stages in order:
1. `parse_catalog_dump` - Parse SavedVariables dump
2. `parse_boss_dump` - Parse boss floor map dump
3. `enrich_catalog` - Cross-reference with Wowhead
4. `enrich_quest_chains` - Build quest prerequisite chains
5. `cleanup_quest_chains` - Clean up prereqs
6. `enrich_quest_givers` - Extract NPC coordinates
7. `scrape_wowdb` - Scrape WoWDB community tags
8. `compute_item_themes` - Compute theme scores
9. `enrich_wowhead_extra` - Drop rates, vendor costs, profession skills
10. `output_catalog_lua` - Generate `Data/CatalogData.lua`
11. `output_quest_chains_lua` - Generate `Data/QuestChains.lua`

#### Shared-name vendor handling (automatic)

Some NPC names are reused across multiple zones (e.g. "Rae'ana" exists in
both The Waking Shores and Silvermoon City). Without handling, the pipeline
would collapse them to a single NPC and route items to the wrong one.

This is now handled automatically:

- `enrich_catalog.py` collects the set of zones each vendor name appears in
  (counting both primary and alt vendors). When a name appears in more than
  one zone, it resolves a separate NPC per zone via `lookup_npc_full` with a
  zone hint, then writes the full per-zone map to
  `Tools/scraper/data/vendor_zones.json`.
- `output_catalog_lua.py` loads that file at module import and merges it
  into `VENDOR_COORDS_BY_ZONE`. Per-item serialization then calls
  `resolve_vendor_override(name, item_zone)` which prefers the zone-specific
  entry and falls back to the name-only entry in `VENDOR_COORDS`.
- The enrichment log prints each detected shared-name vendor with its
  per-zone npcIDs; surface that summary to the user in the final report
  (Phase 8) so they know which names were split.
- If a shared-name vendor is NOT being auto-detected correctly, add a
  manual entry in `VENDOR_COORDS_BY_ZONE` (inside `output_catalog_lua.py`)
  — manual entries win over auto-loaded ones.

#### "Recently Added" filter (automatic)

The addon's **Collections → Recently Added** filter surfaces items added
by recent pipeline runs. This is computed automatically — no manual step
is needed during a scan.

- `output_catalog_lua.py` calls `compute_recently_added_ids()` against
  `data/item_versions.json` at generation time, groups items by
  `dateAdded`, walks dates newest-first, and accumulates whole date
  batches until it reaches `min_items=5` or `max_batches=3`.
- The resulting decorID set is emitted as
  `NS.CatalogData.RecentlyAdded = { [id] = true, ... }` in
  `Data/CatalogData.lua`; `UI/CatalogGrid.lua` reads it when the
  "Recently Added" checkbox is toggled.
- Contract: if the current scan adds only a handful of items, the
  filter also includes the previous 1–2 batches so users never see
  fewer than ~5 entries (or the cap kicks in at 3 batches total).

No action required during a scan — it updates automatically as
`item_versions.json` grows.

### Phase 5: Theme Assignment (if needed)

#### 5a: Culture Themes
Check for items missing culture themes:
```bash
python categorize_new_items.py
```

If there are unthemed items, inform the user they can annotate interactively:
```bash
python categorize_new_items.py --annotate
```

#### 5b: Aesthetic Themes

**How aesthetics are actually assigned (important — don't reach for the
keyword tool first).** `compute_item_themes.py` treats the two theme groups
very differently:

- **Culture themes** are algorithmic: housing.wowdb.com per-item tags
  (weight 3.0) + community set voting + name patterns. New items get culture
  themes automatically from the WoWDB scrape — no manual step needed.
- **Aesthetic themes are visual-only.** Because `visual_classifications.json`
  exists, `compute_item_themes.py` **strips ALL algorithmic (wowdb/name)
  aesthetic assignments** and uses ONLY: (1) `visual_classifications.json`
  and (2) manual annotations. So a new item that hasn't been visually
  classified gets **zero aesthetic themes**, even though it has WoWDB style
  tags. The WoWDB "style" tags do NOT drive aesthetics while a visual file
  is present.

**Therefore the correct way to give NEW items aesthetics is the visual
montage workflow** (gold standard, ~77% accuracy):
```bash
python download_thumbnails.py                            # thumbnails for new items
# Montage EXACTLY this scan's new items. parse_catalog_dump.py --merge writes
# data/last_scan_new_ids.json (the new decorIDs); feed it to --ids-file.
python build_montages.py --ids-file data/last_scan_new_ids.json --cols 4 --rows 5
# Show the montage PNGs to a vision model (the agent can Read the images),
# classify each item's aesthetic(s), and merge into
# data/montages/visual_classifications.json
```

> Do NOT use `--unthemed` for new items: it only includes items with NO
> theme at all, but new items get CULTURE themes automatically from the
> WoWDB scrape, so `--unthemed` would silently skip them and they'd end up
> with zero aesthetics. Use `--ids-file` (the new batch) instead.

`classify_new_aesthetics.py --auto` / `--classify` is only a **keyword
stopgap** (~55% accuracy) that writes `manual_theme_annotations.json`. Prefer
the visual workflow. Only use the keyword tool if the user explicitly wants a
quick, lower-quality pass and doesn't want to run the montage classification.

#### 5c: Regenerate
After all theme assignment, recompute themes and regenerate the Lua data:
```bash
python compute_item_themes.py
python output_catalog_lua.py
```

### Phase 6: Create Post-Update Backup

**After a successful pipeline run, create a fresh backup of the updated data:**

```bash
cd d:/Programming/WoWAddons/HearthAndSeek/Tools/scraper/data
tar -czf backups/data_files_$(date +%Y%m%d_%H%M%S).tar.gz \
    catalog_dump.json enriched_catalog.json quest_chains.json \
    quest_givers.json item_themes.json item_versions.json \
    enriched_catalog_extra.json wowdb_item_tags.json 2>/dev/null
```

Verify and report the backup filename and size.

### Phase 6b: Manual overrides (when needed)

If the user flags an item whose attribution is wrong (Wowhead got it
wrong, or the in-game dump returned empty `sourceText` and the Wowhead
UI doesn't corroborate the decor-shape JSON), add a manual entry to
`Tools/scraper/data/overrides.json` rather than loosening the
auto-promotion heuristics. The schema is:

```json
"<decorID>": {
  "_note": "one-line description of what's being overridden and why",
  "_reason": "in_game_verified | zone_fixup | achievement_fix | wowhead_wrong",
  "_verified_date": "YYYY-MM-DD",
  "sources": [{"type": "Vendor", "value": "<NPC name>"}],
  "vendor": "<NPC name>",
  "npcID": <npcID>,
  "npcX": <x>, "npcY": <y>,
  "zone": "<zone name>"
}
```

Fields starting with `_` are ignored by the merge; everything else
overwrites the enriched item. After adding entries, re-run
`enrich_catalog` (or just apply the overrides to `enriched_catalog.json`
in-place) and regenerate the Lua with `output_catalog_lua.py`.

See `docs/WOWHEAD_EXTRACTION.md` for the full design of why this is
necessary and when to reach for it.

### Phase 6c: Announce new items — What's New + changelog (REQUIRED when items were added)

Whenever a scan actually adds new items to the catalog, you MUST surface
them to users. This is not optional — a release that adds items without a
"What's New" callout is incomplete. (If 0 items were merged, skip this.)

The version was already bumped when the release branch was created (see
the "Version bump" rule above), so the What's New callout will fire for
upgrading users — the system compares `lastSeenVersion` against
`NS.ADDON_VERSION`. Just confirm `NS.ADDON_VERSION` matches the release
version; don't bump it again here.

1. **What's New callout** — add a new version block at the TOP of the
   `WHATS_NEW` table in `UI/WhatsNew.lua` (newest first). Standard entry
   for a new-items release:
   ```lua
   {
       version = "<release version>",
       entries = {
           {
               text = "|cffffd200What's New|r\n\nAdded <N> new decor items that can be found under the Collections > Recently Added tab.",
               anchorTo = "collectionsBtn",
               targetPoint = "BottomEdgeCenter",
               alignment = "Left",
           },
       },
   },
   ```
   Use plain ASCII `>` (not a Unicode arrow → / U+2192): WoW's default font
   has no arrow glyph and renders it as a tofu square. Replace `<N>` with the
   real new-item count. The `collectionsBtn` anchor (the Collections filter-
   bar button) is registered in `UI/CatalogFrame.lua` — it points the bubble
   right at the tab users need to open.
2. **Changelog** — add `Changelogs/v<version>.txt` with a `New Items`
   section (match the format of prior changelogs), e.g.
   `Added <N> new decor items from patch <patch> (<total> total) ...`.

### Phase 7: Finalize

1. Disable DEV_MODE in `Core/Constants.lua`:
   ```lua
   NS.DEV_MODE = false
   ```
2. Clean deploy the final result to the game folder.
3. Tell the user to `/reload` in-game to verify the new items appear in the catalog.

### Phase 8: Final Report (ALWAYS required)

After all other phases are complete, produce a report to the user containing:

1. **Full list of NEW items added** — print every item's full name
   alongside its `decorID` **and the categories it was labeled with**.
   Do not truncate or summarize into groups. This is the ground-truth
   record of what entered the catalog this run.

   For each item, include:
   - `decorID` and full name
   - **WoW categories** — map `categoryIDs` via `CATEGORY_NAMES` and
     `subcategoryIDs` via `SUBCATEGORY_NAMES` (both live in
     `Tools/scraper/output_catalog_lua.py`). Show as e.g.
     `Lighting → Small Lights`. If there are multiple, join with `, `.
   - **Themes** — for each id in `themeIDs`, look up the name in the
     `Themes` table in `Data/CatalogData.lua` (or the theme groups map
     used by the pipeline). Separate aesthetic vs. culture themes when
     possible, e.g. `Aesthetic: Void Rift · Culture: Void Elf`.
   - If an item has no themes assigned, say `(no themes)` — that's a
     signal the manual annotation step missed it.

   Format as a markdown table or a structured list so the user can scan
   it quickly. Example row:
   `22183  Void Flame Candle — Lighting → Small Lights · Void Rift`

2. **Full list of FILTERED items** — print every item the pipeline dropped,
   with its `decorID`, full name, and the **specific reason** it was
   filtered (e.g. "Blizzard internal [DNT]/[AUTOGEN] placeholder"). Read
   this from `Tools/scraper/data/filtered_items.json` which
   `parse_catalog_dump.py` now writes on every merge. If the file is empty
   or missing, say "No items were filtered".

3. **Open item notes** — read every `Tools/scraper/item_notes/*.md` with
   `status: open` and summarise them for the user (title + why it matters +
   affected decorIDs). This reminds the user of standing decisions (e.g.
   items excluded for missing 3D models) and surfaces anything that needs
   their verification this run.

4. **Any issues or warnings encountered** — e.g. Wowhead rate-limit/Cloudflare
   blocks that prevented filling in drop rates / vendor costs / profession
   skills for some new items. Be explicit about what was left incomplete so
   the user can decide whether to re-run the enrichment later.

5. Ask the user if they want to commit the changes.

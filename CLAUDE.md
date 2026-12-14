# HearthAndSeek — Working Agreement

## Agent operating mode (set by ImpalerV, 2026-08-18)

The main agent (Claude Fable) acts as **project manager** and is the only agent
that collaborates with the user directly:

- The user assigns tasks to the main agent only. The main agent evaluates each
  task and **delegates to sub-agents, choosing the model tier appropriate to
  the work**:
  - **haiku** — cheap mechanical work: bulk verification, list-checking,
    simple lookups, repetitive transforms.
  - **sonnet** — standard implementation and focused code review.
  - **opus / main model** — complex reasoning, architecture, final reviews,
    anything requiring deep context.
- **Optimize token cost.** Do not overspend: keep sub-agent prompts tight and
  scoped; prefer cached/local data over re-fetching; batch and trim command
  output. When a task is small enough that briefing a sub-agent would cost
  more than doing it, the main agent does it directly and says so.
- The main agent stays in charge of synthesis, quality gates, and reporting;
  sub-agents never interact with the user.

## Standing project rules (persist across sessions)

- **Never merge feature → release/main, tag, or push** until the user has
  tested in-game and explicitly confirmed.
- **Always deploy (mirror repo → WoW install) after edits** — the user
  `/reload`s the install copy, not the dev repo. Deploy with a FULL sweep
  (`bash scripts/deploy.sh` or a parity loop over all .lua/.toc), never
  selective per-file copies — a partially-deployed feature nil-guards into
  silent wrong behavior (this exact bug shipped once).
- **Data safety:** back up SavedVariables before DB-schema/dump work; back up
  the scraper caches before pipeline changes (`bash scripts/backup_cache.sh`);
  never overwrite the catalog DB (use `--merge`); never bulk-delete
  Wowhead/WoWDB caches without explicit agreement.
- **No AI-attribution footers** (no `Co-Authored-By`) on commits or PRs.
- Lint: `tools/bin/luacheck.exe <files> --config .luacheckrc`.
  Tests: `python -m pytest Tests/ -q` (lupa runs the real shipping Lua).
- `NS.DEV_MODE` (Core/Constants.lua) must be `false` in every commit intended
  for release.

## Pipeline notes

- **Data-source roles (set by ImpalerV, 2026-09-29):** WoWDB
  (housing.wowdb.com) is the **source of truth for item SOURCES** — vendors,
  vendor maps/coords, costs, requirements. Wowhead is best at **quest data**
  and for **cross-checking / validating against WoWDB**. Vendor-data trust
  order: in-game-verified CatalogFixups > WoWDB > curated VENDOR_COORDS >
  Wowhead-derived. Take WoWDB's (uiMapID, x, y) as a unit — coords are only
  valid on the map they were measured on. WoWDB can be stale (it has Lord
  Candren at old Darnassus); in-game verification always wins.
- Other addons' data (e.g. Home Bound) may be used ONLY as a validation
  checklist — never read as a data source or shipped.
- **Fetch WoWDB with `scrape_wowdb.HEADERS`** (the honest, identified
  `HearthAndSeek-DataPipeline/1.0` UA). A bare/generic browser UA gets a
  Cloudflare "Just a moment…" 403; the identified UA is served normally.
  WoWDB decor pages expose vendor `data-map-id` = a real uiMapID + coords.
- **Wowhead needs the same identified UA** (2026-12): browser UAs and
  curl_cffi Chrome impersonation get HTTP 202 + a ~2KB AWS-WAF bot-check
  page. All Wowhead fetches go through `Tools/scraper/wowhead_http.fetch`
  (plain `requests` + `pipeline_http.HEADERS`, re-exported as
  `scrape_wowdb.HEADERS`). 202/403/429/5xx/bot-check =
  `BLOCKED`: log + skip, **never cache** (only a 404 or a real page lacking
  the data may be cached as empty); 5 blocks in a row abort the stage.
- **Transient errors are retried first** (`pipeline_http.get_with_retries`):
  network errors (DNS/connection/timeout) and 5xx get 3 retries at 5/15/45 s
  (≤65 s sleep per URL) before counting as BLOCKED (Wowhead) / failed
  (WoWDB; 5 failures in a row abort `scrape_wowdb`). Bot-check/403/429 keep
  their own longer back-off.
- **A failed fetch never erases data.** Full-rewrite stages keep the
  previously cached value or the previous output entry for a BLOCKED/failed
  item (`--force`/`--no-cache` included) and count it as a fallback; WoWDB
  item-tag failures are listed in `metadata.fetch_failed_ids` and retried by
  the next `--new-only` run. Each stage prints a `HEALTH {json}` line
  (ok / not-found / blocked / retried / fell-back-to-cache) and
  `run_pipeline.py` ends with a PIPELINE HEALTH section that WARNs when any
  stage was degraded — a green run can still have shipped stale data.

- Wowhead pages embed source data as JS `Listview`s (`id: 'sold-by'`,
  `'dropped-by'`); WebFetch's markdown conversion drops them — use local
  `requests` + regex instead (see `enrich_catalog.fetch_item_sold_by`).
- Wowhead "NPC" item sources are ambiguous (vendor OR boss drop). Verified
  boss drops go in `PROMOTED_NPC_DROPS` in `output_catalog_lua.py` (keyed by
  npcID, value = EJ boss name); the pipeline warns on suspicious promotions.
- **Comment-derived sources are a fallback only (set by ImpalerV, 2026-12-12).**
  For items without a real source, output_catalog_lua first tries WoWDB
  encounters / drop text and Wowhead sourcemore NPCs / "contained in item"
  (type 3); `data/comment_sources.json` (upvoted Wowhead comments + evidence)
  applies only if those find nothing, its zone only if the item has none.
  `EXPANSION_OVERRIDES` likewise only when the derived expansion is Unknown.
  New candidates: `suggest_comment_sources.py` (opt-in pipeline stage
  `--suggest-comment-sources`) writes `data/comment_source_candidates.json`
  for review -- never applied automatically. See
  `Tools/scraper/COMMENT_SOURCES.md`. Re-derive WoWDB sources offline with
  `scrape_wowdb.py --vendors --cache-only`.
- uiMapIDs can't be looked up on WoWDB/Wowhead by URL; get them in-game with
  `/dump C_Map.GetMapInfo(id)` name-scans (no travel needed).
- Dungeon entrances: curated `DUNGEON_ENTRANCES` in output_catalog_lua wins;
  gaps come from the in-game dump (`/hseek dump entrances`, DEV_MODE, then
  `parse_entrance_dump.py` -> tracked `data/dungeon_entrances_dump.json`).
  Wowhead's infobox "Entrance:" field exists only on older instance pages.

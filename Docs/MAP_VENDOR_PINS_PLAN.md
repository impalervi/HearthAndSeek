# Feature Plan: Housing Vendors on the World Map

Branch: `feature/map-vendor-pins` (off `release/v2.2.1`).
Status: Phase 1 (pure index) done; vendor data complete (WoWDB, 92% of the
reference's 234 vendors, 294 pin locations). Next: Phase 2 (map pins).

## Locked decisions (2026-09-28)
1. **Vendor coverage = ALL decor sellers, built ourselves.** Every NPC that
   sells a decor item, including every seller of the same item. **Source of
   truth: WoWDB** (per-decor vendor lists with real uiMapID + coords; set
   2026-09-29, see CLAUDE.md). Wowhead validates / cross-checks WoWDB.
   The comparable addon's table is used ONLY as a validation yardstick after
   we build (gap-finding / count parity) — never read as a data source or
   shipped. Clean-room holds.
2. **Detail panel for multi-vendor items: dropdown + smart default.** A vendor
   dropdown appears only for items with >1 non-faction vendor (~10% of vendor
   items; faction pairs keep auto-resolving to the player's faction). Default
   selection = a vendor in the player's CURRENT zone if one exists (the only
   "nearest" the API can prove — cross-zone distance is not computable),
   else the primary. "Set Waypoint" targets the current selection.

## Multi-vendor analysis (drives decision 2)
- 1,085 vendor items. 504 (46%) have ≥2 vendors shipped; 532 (53%) in the
  full sold-by cache. Max sellers on one item: 5.
- Of the 504: **397 (79%) are Alliance/Horde pairs** — already solved by
  factionVendors. Only **~107 (~10% of vendor items)** are genuinely
  ambiguous; most are 2 NPCs, often in the same zone. 14 span 3–4 zones.
- Map pins have NO "which vendor" conflict: each seller is its own pin.

## Data-completeness root cause + fix
- Phase 7 (enrich_catalog multi-vendor discovery) builds additional-vendor
  entries as {npcID, name, zone, whZoneID, faction} with **no coordinates**.
  They only gained x/y if that NPC was also a PRIMARY vendor somewhere or had
  a curated VENDOR_COORDS override. Result: of 261 decor-seller NPCs in the
  sold-by cache, 199 had coords and 62 never did.
- The existing NPC coord fetchers take ONE location (first pair / one zone)
  and the page parser misses the `g_mapperData = {...}` structure live pages
  use. Fix: parse `g_mapperData` (keys = Wowhead zone IDs → per-zone coord
  lists) so every seller gets correct coords in EVERY zone it sells in
  (multi-city NPCs included). Cached per NPC; additive cache only.
- Validation: after regenerating, compare our pinnable vendor set against the
  comparable addon's vendor list as a yardstick; investigate remaining gaps
  individually and source any real ones independently.

## Learnings from the coordinate work (2026-09-28)
- **Representative point = densest real sighting**, not first/median. Roaming
  vendors (Morta Gage) span a blob; first-sighting sat on its fringe. Median
  breaks on two-cluster NPCs (lands in the gap).
- **The WH zone-ID table is majority-vote and encodes how Wowhead actually
  TAGS locations — validate a relabel by who USES the ID, not the zone page
  title.** Verified + kept: 1537→Ironforge, 7333→Warspear, 8568→Boralus (the
  yardstick agrees on each). Reverted: 10290 — its page says Mechagon, but
  Wowhead tags neighborhood vendors with it; relabeling broke 17 roaming
  Founder's Point/Razorwind Shores faction pairs.
- **Stale locations must be DROPPED, not just de-coordinated**: a coordless
  entry still inflates that zone's alert counts. STALE_VENDOR_WH_ZONES = {1657
  Darnassus}.
- **In-game dump vendor outranks Wowhead ordering for the primary.** Gaining
  coords re-sorted primaries (Lord Candren lost to a tie, silently disabling
  his npcID-keyed fixup). With dump-vendor-first, 30 items' primaries changed —
  all 30 now match what the game client reports (the old sort had overridden
  it, e.g. traveling Second Chair Pawdo shown for Thalyssra's items).
- **The yardstick isn't ground truth**: it has Lord Candren at stale Darnassus;
  ours is in-game-verified Ruins of Gilneas.
- ~~Coordinates were NOT the main coverage gap: 184 of 330 reference vendors
  uncovered; cause = Phase 7 skips factionVendors items.~~ **WRONG — see the
  corrected coverage section below.** (factionVendors items yield 0 extra
  non-neighborhood sellers; the "330" was a mis-parse.)

## Corrected coverage (2026-09-29)
Two measurement errors inflated the gap all through 09-28:
1. **The yardstick was mis-parsed.** A regex over the reference's whole data
   file matched every `{id=, mapID=}` row — sweeping in rares/treasures/POIs
   (e.g. Glimmerspine, Madfeather: BfA rare elites). Its real vendor table
   (bracket-matched) is **234 NPCs**, not 330.
2. **Our side filtered to sourceType "Vendor"**, excluding ~436 Quest /
   Achievement / Prey items that already carry their unlock vendor with the
   vendor's coords. Fixed in the map index (commit 1520a10).
- **True coverage: 195 / 234 (83%).** Remaining 39: 23 recoverable from
  Wowhead NPC "Sells" tabs (22 real — Zuronar 265581 is our 198166 dup),
  10 neighborhood (coordless by design), 5 not backed by Wowhead as decor
  sellers, 1 decor item not in our catalog (Axle's itemID 256554).
- **We pin 35 vendors the reference lacks.**
- Wowhead is internally inconsistent: for the 22, the NPC's Sells tab lists
  the decor, but the item's Sold-By tab doesn't list the NPC — which is why
  item-driven discovery never found them.
- Sells-tab parsing: reuse `_extract_listview_data(html, "sells")`; rows tag
  decor directly with `"namedesc": "Housing Decor"`. (A hand-written regex
  here returned 0 even for known vendors — always validate a probe on a known
  positive first.)

## Open items
- ~~ZONE_TO_MAPID contradictions (Shadowmoon Valley / The Maelstrom /
  Nagrand)~~ FIXED (b3d2e69, verified in-game). Dalaran 41 bug FIXED via the
  explicit-mapID emission + UI waypoint fix (b22aa87, 4824e46).
- Ashran faction towns (Shadow-Sage Brakoss / Ravenspeaker Skeega) should be
  a factionVendors pair, not a single primary.
- Ripley Kiefer (npc 252520): resolved by user rule — trust WoWDB.
- ~15 floor/sub-map variant disagreements with the yardstick (Dazar'alor
  floors, Cleft of Shadow, garrison tiers, class-hall variants).
- ~~Next coverage step: run sold-by discovery for factionVendors items too.~~
  Measured: yields 0. SUPERSEDED by WoWDB (independent, no checklist needed):
  coverage 195 -> 215 / 234. WoWDB-vs-Wowhead conflicts (Provisioner Aristta,
  Ransa Greyfeather) and the Sileas Duskvine 68% move: user said trust WoWDB.
- Axle's decor itemID 256554 is not in our catalog — pick up in a future scan.

## User request
Pins for every housing decor vendor on the currently viewed world map, with a
distinct icon, for opportunistic browsing ("window-shop while flying" — e.g.
Suramar). Confirmed native gap: Blizzard ships the vendor icon art (atlas
`housing-decor-vendor_32`) but no native map POIs for decor vendors.

## Data feasibility (our catalog)
- 147 distinct pinnable vendor locations across 66 maps today, aggregated from
  primary vendors + factionVendors + additionalVendors (all with coords).
- Suramar: 5 vendors. Top maps: Founder's Point 17, Razorwind Shores 13,
  Silvermoon 9, Undermine 9.
- Dedupe needed by (mapID, rounded coords) — some NPCs exist under two npcIDs
  at one spot (e.g. Thalyssra 97140/115736).
- ~490 vendor items carry no coords by design (mostly the two neighborhoods'
  rotating vendors) — those don't pin; skip explicitly, don't silently drop.
- Coverage caveat: a comparable addon hand-curates ~234 vendors; our
  catalog-derived index yields 147. Gap analysis tracked separately; index
  builder should LOG uncovered vendors so gaps close over time via
  CatalogFixups / scraper improvements. Our advantage: the index updates
  itself with every patch scan instead of hand-maintenance.

## Design (final, behavior-informed by comparable addons; clean-room impl)
New module `Modules/MapVendorPins.lua` (~250–350 lines) + pure index builder.

1. **Vendor index (pure, unit-testable)** — `BuildVendorMapIndex(items)` →
   `mapID → [{x, y, name, npcID, decorIDs[]}]`; dedupe by rounded coords;
   faction-filtered (player faction + neutral); skip no-coord vendors.
   Lupa tests: dedupe, faction split, no-coords, multi-zone vendors.
2. **Pin rendering** — Blizzard's sanctioned route: pin template registered
   with the map, `CreateFromMixins(MapCanvasDataProviderMixin)` →
   `WorldMapFrame:AddDataProvider`, pins via `map:AcquirePin(template, data)`,
   cleared via `RemoveAllPinsByTemplate` in `RefreshAllData` (auto-called by
   the mixin's OnMapChanged). Zoom via `OnCanvasScaleChanged` inverse scale
   (`pin:SetScale(1 / canvasScale)`). Event-driven only — no OnUpdate polling.
3. **Icon** — native atlas `housing-decor-vendor_32` (~20px), full color when
   the vendor has uncollected items, desaturated when everything is owned.
   Additive same-atlas hover glow (HIGHLIGHT layer, ADD blend, ~0.4 alpha).
4. **Tooltip** — vendor name, faction line (color-coded when non-neutral),
   "N decor items · M missing", short item preview (~6 names), interaction
   hints.
5. **Interactions** — Left-click: open H&S pre-searched to the vendor (reuse
   the Dashboard-shortcut open helper: ensure-open, close overlays,
   ResetAllFilters, search box = vendor name, ApplyFilters). Ctrl-click:
   deliberately PROPAGATE to Blizzard's native map waypoint
   (`pin:SetPropagateMouseClicks(true)`, ignore ctrl-clicks ourselves).
6. **Toggles** — "Show decor vendors on the world map" (default ON) + child
   "Only vendors with items I'm missing". Surfaced in BOTH our Settings panel
   and Blizzard's map filter dropdown via
   `Menu.ModifyMenu("MENU_WORLD_MAP_TRACKING", ...)`, kept in sync,
   persisted in NS.db.settings. Disabling unregisters events entirely.
7. **Live refresh** — hook our existing collection-refresh event frame
   (HOUSE_DECOR_ADDED_TO_CHEST etc. debounce) → RefreshAllData, so pins
   desaturate/disappear as you collect.

## v1 scope guards
- Zone-level maps only (continent aggregation = v1.1 differentiator).
- No minimap pins.
- No overlap/clustering handling yet (note: stacked capital vendors may
  z-fight; jitter or multi-vendor tooltip is a v1.1 option).
- Neighborhood rotating vendors unpinned.

## Implementation gotchas (from working references)
- Viewed map = `WorldMapFrame:GetMapID()`, NOT `C_Map.GetBestMapForUnit`.
- Canvas geometry can be 0-width right when the map-set event fires — guard
  with a short deferred retry before first render.
- Always release pins via the pool (`RemoveAllPinsByTemplate`), never
  hide-in-place (duplicate-pin bug class).
- Register the pin template before the first Acquire.
- Gate pin creation AND event registration on the toggle.
- Async NPC name resolution not needed (our catalog has names baked).

## Build plan
1. Phase 1 — pure `BuildVendorMapIndex` + tests (main agent).
2. Phase 2 — data provider + pin mixin + tooltip (delegated, tight spec).
3. Phase 3 — settings + map-filter toggles, click-through wiring.
4. Review lanes (data + UI), then in-game Suramar fly-over validation.

## Resolved decisions
- Icon: native housing-vendor atlas (familiar to users of similar addons).
- Left-click opens H&S; Ctrl-click = Blizzard waypoint passthrough.
- Default ON (differentiator: comparable addon defaults off, buried).
- Fully-collected vendors: shown desaturated + hideable via sub-toggle.

## Waypoint / map facts confirmed in-game (2026-09-29)
- Coordinates are only valid on the map they were measured on. Vendor lines now
  carry an explicit mapID; waypoints use Navigation.ResolveWaypoint, which sets
  the pin on the map itself if allowed, else PROJECTS it through world coords
  onto the nearest ancestor that accepts user waypoints.
- Scanned: 627 Dalaran (mapType 4, no waypoints) -> 619 Broken Isles (yes);
  735/734 Hall of the Guardian (type 4, no waypoints), whose parent chain is
  735 -> 627 -> 619 but which does NOT project onto Broken Isles (separate
  instance); 1163/1164 Dazar'alor (yes).
- So instanced class halls can never hold a user waypoint: we open the
  vendor's own map and print the coordinates instead.
- **Phase 2 implication:** our vendor pins are MapCanvas data-provider pins,
  not user waypoints, so they CAN be drawn on instance maps (class halls,
  Dalaran). Sub-map vendors still need projecting onto the parent zone map
  when that parent is being viewed.

## Phase 2 — refined design (2026-09-30, supersedes older notes above)
Branch `feature/map-pins-phase2` (off release/v2.2.1 after the vendor-data merge).
- **Which pins on a map:** `MapVendorIndex.PinsForMap(index, mapID, C_Map,
  CreateVector2D)` = the map's own pins + DESCENDANT maps' pins (city sub-maps,
  floors) projected through world coords. Instance maps that don't project
  (class halls) keep their pins; our pins are drawn by the addon, so unlike
  user waypoints they DO render inside class halls / Dalaran.
- **Map types:** pins on Zone / Dungeon / Micro / Orphan maps; none on
  Continent / World / Cosmic (continent aggregation stays a later idea).
- **Left-click:** opens the catalog restricted to EXACTLY the pin's decorIDs
  (the alerts [View] item-set restriction, labelled with the vendor name) —
  NOT a vendor-name search: search only matches an item's primary vendor, so
  additional / faction vendors would show incomplete lists.
- ~~**Ctrl+Left:** our own waypoint~~ — dropped: it didn't work from a pin
  in-game (see "As built" below). No SetPropagateMouseClicks: a plain click
  reaching the canvas would navigate the map away.
- **Settings (defaults only; UI in Phase 3):** showMapVendorPins = true,
  mapVendorPinsMissingOnly = false.

## As built (2026-11-08, ships in v2.3.0)
- **Core (pure, lupa-tested):** `Core/MapVendorIndex.lua` —
  `VendorsForItem` (one vendor-list rule shared by the map and the detail
  panel: normalized faction filter, Drop/Treasure primaries excluded,
  same spot or same name within 2% on one map = one vendor, same NPC on
  another map = another location, placeholder primary dropped when real
  sellers exist), `DetailVendors` (the detail panel's list: primary as
  ResolveFactionVendor left it, no "faction" faces, other sellers from
  VendorsForItem minus repeats of the primary), `BuildVendorMapIndex`,
  `PinsForMap` (npcID dedupe only for projected descendant pins),
  `ChooseDefaultVendor`, `CardItems`.
- **Pins:** `Modules/MapVendorPins.lua` — housing-decor-vendor atlas, greyed
  when all collected; stacking per the "Stacking" note below. Index cached
  per faction (rebuilt on a faction change). Redraws on the catalog's
  ownership-changed signal; the ownership cache is built before drawing and
  a redraw requested mid-draw runs once afterwards (no nesting). The pin
  XML template wires ONLY OnLoad: MapCanvas AcquirePin asserts templates
  define no OnEnter/OnLeave and wires mouse scripts to the mixin itself.
- **Hover card** (own frame, not GameTooltip): vendor, faction, "N decor
  items · M missing", up to 5 rows x 7 item slots (missing first; only
  missing items when "Show already collected items" is off); beyond 35,
  "Showing N of M - click the pin to see all". Item hover =
  GameTooltip item tooltip + 3D preview + price; item click = catalog on that
  item. Card/pin click = catalog filtered to the vendor's items.
- **Catalog over the map:** `NS.UI.OpenCatalog{itemSet, label, focusItem,
  overFrame}` (CatalogFrame) raises the catalog into the map's strata when
  that is HIGH or below and restores it when either closes; otherwise closes
  the map. Shared with the Housing Dashboard link.
- **Waypoints:** right clicks pass through pins to the map; TomTom's
  Ctrl+Right Click sets a waypoint there. The card shows that hint only when
  TomTom is loaded.
- **Toggles:** world map filter menu ("Hearth & Seek": Decor Vendors / Show
  already collected items -- unticked hides
  completed vendors and trims the card to missing items; stored inverted as
  mapVendorPinsMissingOnly), mirrored in Settings -> World Map.
- **Stacking:** each pin gets its own index in the vignette frame-level
  range (UseFrameLevelType + ApplyFrameLevel) from a fixed order
  (missing-items vendors on top, then south over north, then west to east),
  so overlapping pins keep the same order across redraws and toggles.
- **Detail panel:** vendor dropdown above Navigate for 2+ vendors (from
  `VendorsForItem`), default = vendor on the player's map / its parent /
  child; Navigate follows the selection via the vendor's own map.

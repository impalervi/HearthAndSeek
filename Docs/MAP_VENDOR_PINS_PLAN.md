# Feature Plan: Housing Vendors on the World Map

Branch: `feature/map-vendor-pins` (off `release/v2.2.1`).
Status: investigation complete, implementation not started.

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

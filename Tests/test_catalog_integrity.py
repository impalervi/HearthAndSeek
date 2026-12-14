"""Integrity guardrails for the shipped catalog (Data/CatalogData.lua) plus its
runtime corrections (Data/CatalogFixups.lua).

These exist to catch NAVIGATION-breaking data *before it ships* — the exact class
of bug where a vendor item names a zone the pipeline never mapped to a uiMapID
(so the CTRL+Right-Click waypoint silently can't resolve), which is how the
Naigtal/Zuronar items shipped broken. When a future item update trips one of
these, the fix is to add an entry to Data/CatalogFixups.lua (a new zone in
ZONE_MAPIDS and/or the vendor's npcID in NPC_LOCATION) — the failure message says
so — or to fix it upstream in the scraper.

Run:  pytest Tests/test_catalog_integrity.py -q
Requires:  pip install lupa
"""
import os
import pytest

lupa = pytest.importorskip("lupa")
from lupa import LuaRuntime

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Zones whose vendors legitimately have no fixed world-map coords, so their
# vendor items are exempt from the coords check (the map still names the place,
# but there's no meaningful world pin):
#   - Housing neighborhoods navigate via a capital portal room; in-neighborhood
#     vendor positions rotate.
#   - WoD garrisons (Frostwall/Lunarfall) are per-player instanced hubs.
NEIGHBORHOODS = {"Founder's Point", "Razorwind Shores"}
INSTANCED_HUBS = {"Frostwall", "Lunarfall"}
COORDLESS_ZONES = NEIGHBORHOODS | INSTANCED_HUBS


@pytest.fixture(scope="module")
def catalog():
    lua = LuaRuntime(unpack_returned_tuples=True)
    ns = lua.table()
    loader = lua.eval("function(s,n) return assert((loadstring or load)(s,n)) end")
    # CatalogFixups.lua self-applies on load, patching Items + ZoneToMapID.
    for rel in ("Data/CatalogData.lua", "Data/CatalogFixups.lua"):
        with open(os.path.join(REPO, rel), encoding="utf-8") as fh:
            loader(fh.read(), "@" + rel)("HearthAndSeek", ns)
    return ns.CatalogData


def _resolvable_map(it, z2m):
    if it.mapID is not None:
        return True
    return bool(it.zone and z2m[it.zone] is not None)


def test_every_vendor_item_zone_resolves_to_a_mapid(catalog):
    """A vendor item with a zone MUST resolve to a uiMapID (item.mapID or
    ZoneToMapID[zone]); otherwise its waypoint can't open. This is the Naigtal
    regression guard."""
    z2m = catalog.ZoneToMapID
    broken = []
    for did, it in catalog.Items.items():
        if it.sourceType == "Vendor" and it.zone and not _resolvable_map(it, z2m):
            broken.append((int(did), str(it.name), str(it.zone)))
    assert not broken, (
        "%d vendor item(s) whose zone has no uiMapID (navigation dead). Add the "
        "zone to ZONE_MAPIDS and/or the vendor npcID to NPC_LOCATION in "
        "Data/CatalogFixups.lua:\n" % len(broken)
        + "\n".join("  decorID=%d %r zone=%r" % r for r in sorted(broken)[:30]))


def _faction_vendors_have_coords(it):
    """Items with factionVendors keep no flat coords; the detail panel copies
    the player's faction entry in (CatalogDetail ResolveFactionVendor)."""
    fv = it.factionVendors
    if fv is None:
        return False
    faces = [fv[f] for f in ("Alliance", "Horde") if fv[f] is not None]
    return bool(faces) and all(f.x is not None and f.y is not None for f in faces)


def _inside_instance(catalog, it):
    """A vendor standing inside a dungeon (Cravitz Lorent in Murder Row) has no
    world pin; the map opens on the dungeon entrance's map instead."""
    de = catalog.DungeonEntrances
    return de is not None and de[it.zone] is not None


def test_non_neighborhood_vendor_items_have_coords(catalog):
    """A non-neighborhood vendor item that resolves to a map should also carry
    coords, else the map opens with no waypoint pin (Naigtal also had no coords)."""
    z2m = catalog.ZoneToMapID
    broken = []
    for did, it in catalog.Items.items():
        if (it.sourceType == "Vendor" and it.zone
                and str(it.zone) not in COORDLESS_ZONES
                and _resolvable_map(it, z2m)
                and (it.npcX is None or it.npcY is None)
                and not _faction_vendors_have_coords(it)
                and not _inside_instance(catalog, it)):
            broken.append((int(did), str(it.name), str(it.zone)))
    assert not broken, (
        "%d non-neighborhood vendor item(s) with no coords (map opens, no pin). "
        "Add npcX/npcY via NPC_LOCATION in Data/CatalogFixups.lua:\n" % len(broken)
        + "\n".join("  decorID=%d %r zone=%r" % r for r in sorted(broken)[:30]))


def test_zuronar_items_are_navigable(catalog):
    """Explicit lock-in for the reported fix: every Zuronar (npcID 198166) item
    resolves to Naigtal with coords."""
    z2m = catalog.ZoneToMapID
    zuronar = [it for _, it in catalog.Items.items() if it.npcID == 198166]
    assert zuronar, "expected Zuronar items in the catalog"
    for it in zuronar:
        assert it.mapID == 2600 or z2m[str(it.zone)] == 2600
        assert it.npcX is not None and it.npcY is not None


def test_faction_vendors_with_coords_carry_a_mapid(catalog):
    """ResolveFactionVendor copies fv.mapID onto the item alongside fv.x/fv.y
    (no fallback, by design: a fallback would keep the other faction's map
    under this faction's coords). So any faction vendor with coords MUST ship
    its own mapID, or the pair's waypoint loses its map."""
    broken = []
    for did, it in catalog.Items.items():
        fv = it.factionVendors
        if not fv:
            continue
        for fac in ("Alliance", "Horde"):
            e = fv[fac]
            if e is not None and e.x is not None and e.mapID is None:
                broken.append((int(did), str(it.name), fac, str(e.name)))
    assert not broken, (
        "%d faction vendor(s) with coords but no mapID:\n" % len(broken)
        + "\n".join("  decorID=%d %r %s: %s" % r for r in broken[:30]))


def test_no_unknown_vendor_names(catalog):
    """Placeholder vendor names must not reach players (NPC_NAMES in
    CatalogFixups supplies the real ones, e.g. Rendron / Mimzy Miscellanea)."""
    bad = []
    for decor_id, it in catalog.Items.items():
        names = [it.vendorName]
        if it.factionVendors:
            names += [fv.name for _, fv in it.factionVendors.items()]
        if it.additionalVendors:
            avs = it.additionalVendors
            names += [avs[i].name for i in range(1, len(avs) + 1)]
        if "Unknown Vendor" in names:
            bad.append(decor_id)
    assert bad == []


def test_every_theme_has_a_color_and_one_group(catalog):
    """Each generated theme ID belongs to exactly one theme group and has an
    explicit color in NS.ThemeColors (else it silently renders default grey).
    Theme IDs are append-only (saved filters store them), so a new theme from
    a scan must also get a color in Core/Constants.lua."""
    import re
    with open(os.path.join(REPO, "Core/Constants.lua"), encoding="utf-8") as fh:
        src = fh.read()
    block = src.split("NS.ThemeColors = {", 1)[1].split("\n}", 1)[0]
    colored = {int(m) for m in re.findall(r"^\s*\[(\d+)\]\s*=", block, re.M)}

    names = catalog.ThemeNames
    groups = catalog.ThemeGroupThemes
    membership = {}
    for gid in groups.keys():
        ids = groups[gid]
        for i in range(1, len(ids) + 1):
            membership.setdefault(int(ids[i]), []).append(int(gid))
    theme_ids = {int(t) for t in names.keys()}
    assert {t: g for t, g in membership.items() if len(g) != 1} == {}
    assert sorted(theme_ids - set(membership)) == []
    assert sorted(theme_ids - colored) == []


def test_item_names_have_no_html_entities(catalog):
    """Wowhead <title> names are HTML-escaped; an unescaped one ships as
    '&quot;Gnoma Lisa&quot; Painting' and breaks search."""
    import re
    bad = [(int(d), str(it.name)) for d, it in catalog.Items.items()
           if it.name and re.search(r"&(quot|amp|lt|gt|apos|#\d+);", str(it.name))]
    assert bad == []


def test_every_item_has_a_category(catalog):
    """Items the game leaves uncategorized get one assigned by the pipeline
    (Tools/scraper/data/assigned_categories.json); without it they can't be
    found by browsing categories."""
    bad = [(int(d), str(it.name)) for d, it in catalog.Items.items()
           if it.subcategoryIDs is None or len(it.subcategoryIDs) == 0]
    assert bad == []


def test_every_subcategory_is_named_and_filterable(catalog):
    """Every subcategory an item uses has a name and is listed under the
    item's category, or the subcategory filter can't select it (the game
    added 52 "Vines and Hanging Plants" and 53 "Pet Beds" in 12.1.7)."""
    names = catalog.SubcategoryNames
    lists = {int(c): {int(s) for s in subs.values()}
             for c, subs in catalog.CategorySubcategories.items()}
    bad = []
    for d, it in catalog.Items.items():
        cats = [int(c) for c in (it.categoryIDs or {}).values()]
        for sid in (it.subcategoryIDs or {}).values():
            sid = int(sid)
            if names[sid] is None or not any(sid in lists.get(c, ()) for c in cats):
                bad.append((int(d), str(it.name), sid))
    assert bad == []

"""Unit tests for Core/ItemFilter.lua — the pure, dependency-injected filter
predicate shared by the catalog grid and the Alerts feature.

The module is fully dependency-injected, so we load only ItemFilter.lua into an
embedded Lua runtime (via lupa) and drive it with mock items, filter-sets, and
deps — no WoW, no other addon files needed.

Run:  pytest Tests/test_item_filter.py -q
Requires:  pip install lupa
"""
import os
import pytest

lupa = pytest.importorskip("lupa")
from lupa import LuaRuntime

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CORE = os.path.join(REPO, "Core")


@pytest.fixture
def env():
    lua = LuaRuntime(unpack_returned_tuples=True)
    ns = lua.table()
    with open(os.path.join(CORE, "ItemFilter.lua"), "r", encoding="utf-8") as fh:
        src = fh.read()
    loader = lua.eval("function(s,n) return assert((loadstring or load)(s,n)) end")
    loader(src, "@ItemFilter.lua")("HearthAndSeek", ns)

    # Standard injected deps for most tests: faction from item.faction, theme
    # groups (aesthetic=2 -> {20,21}, culture=1 -> {1,2}), category map.
    deps_lua = """{
        factionBucket = function(it) return it.faction or 'neutral' end,
        themeGroupSet = function(g)
            if g == 2 then return {[20]=true,[21]=true}
            else return {[1]=true,[2]=true} end
        end,
        categorySubcats = { [1] = {7, 10}, [2] = {11, 12} },
    }"""

    class Env:
        pass

    e = Env()
    e.lua = lua
    e.ns = ns
    e.IF = ns.ItemFilter
    e.L = lua.eval
    e.base_deps = lua.eval("function() return " + deps_lua + " end")
    # Merge extra dep fields onto a fresh base deps table.
    def deps(**extra):
        d = e.base_deps()
        for k, v in extra.items():
            d[k] = v
        return d
    e.deps = deps
    def evaluate(item, fs, id=1, **dep_extra):
        ctx = e.IF.BuildContext(fs, e.deps(**dep_extra))
        return e.IF.Evaluate(item, id, ctx)
    e.evaluate = evaluate
    return e


# ---------------------------------------------------------------------------
# No filters -> everything passes
# ---------------------------------------------------------------------------
def test_empty_filterset_passes(env):
    item = env.L("{ sourceType='Vendor', quality=3, zone='Suramar' }")
    r = env.evaluate(item, env.L("{}"))
    assert r["pass"] is True


# ---------------------------------------------------------------------------
# Source (incl. secondary sources)
# ---------------------------------------------------------------------------
class TestSource:
    def test_primary_match(self, env):
        item = env.L("{ sourceType='Quest', questID=5 }")
        assert env.evaluate(item, env.L("{ sources={Quest=true} }"))["pSrc"] is True

    def test_primary_no_match(self, env):
        item = env.L("{ sourceType='Drop' }")
        assert env.evaluate(item, env.L("{ sources={Quest=true} }"))["pSrc"] is False

    def test_secondary_vendor_when_accessible(self, env):
        item = env.L("{ sourceType='Quest', questID=5, vendorName='Bob' }")
        yes = env.evaluate(item, env.L("{ sources={Vendor=true} }"),
                           isVendorAccessible=env.L("function() return true end"))
        no = env.evaluate(item, env.L("{ sources={Vendor=true} }"),
                          isVendorAccessible=env.L("function() return false end"))
        assert yes["pSrc"] is True and no["pSrc"] is False

    def test_secondary_achievement(self, env):
        item = env.L("{ sourceType='Vendor', achievementName='Big Ach' }")
        assert env.evaluate(item, env.L("{ sources={Achievement=true} }"))["pSrc"] is True

    def test_secondary_quest_respects_skipQuestChain(self, env):
        skipped = env.L("{ sourceType='Drop', questID=5, skipQuestChain=true }")
        real = env.L("{ sourceType='Drop', questID=5 }")
        assert env.evaluate(skipped, env.L("{ sources={Quest=true} }"))["pSrc"] is False
        assert env.evaluate(real, env.L("{ sources={Quest=true} }"))["pSrc"] is True


# ---------------------------------------------------------------------------
# Simple dimensions
# ---------------------------------------------------------------------------
class TestSimpleDimensions:
    def test_zone(self, env):
        item = env.L("{ zone='Suramar' }")
        assert env.evaluate(item, env.L("{ zones={Suramar=true} }"))["pZone"] is True
        assert env.evaluate(item, env.L("{ zones={Oribos=true} }"))["pZone"] is False

    def test_quality(self, env):
        item = env.L("{ quality=4 }")
        assert env.evaluate(item, env.L("{ qualities={[4]=true} }"))["pQual"] is True
        assert env.evaluate(item, env.L("{ qualities={[3]=true} }"))["pQual"] is False

    def test_profession(self, env):
        item = env.L("{ professionName='Tailoring' }")
        assert env.evaluate(item, env.L("{ professions={Tailoring=true} }"))["pProf"] is True
        assert env.evaluate(item, env.L("{ professions={Cooking=true} }"))["pProf"] is False

    def test_faction(self, env):
        item = env.L("{ faction='horde' }")
        assert env.evaluate(item, env.L("{ factions={horde=true} }"))["pFaction"] is True
        assert env.evaluate(item, env.L("{ factions={alliance=true} }"))["pFaction"] is False

    def test_faction_default_neutral(self, env):
        item = env.L("{ }")  # no faction -> neutral
        assert env.evaluate(item, env.L("{ factions={neutral=true} }"))["pFaction"] is True


# ---------------------------------------------------------------------------
# Category: OR within a group, AND across groups
# (categorySubcats: cat1={7,10}, cat2={11,12})
# ---------------------------------------------------------------------------
class TestCategory:
    def test_single_group_match(self, env):
        item = env.L("{ subcategoryIDs={7, 11} }")
        assert env.evaluate(item, env.L("{ subcategories={[7]=true} }"))["pCat"] is True

    def test_or_within_group(self, env):
        item = env.L("{ subcategoryIDs={10} }")
        # 7 or 10 selected (same group) -> item with 10 passes
        assert env.evaluate(item, env.L("{ subcategories={[7]=true,[10]=true} }"))["pCat"] is True

    def test_and_across_groups_pass(self, env):
        item = env.L("{ subcategoryIDs={7, 11} }")  # has one from each group
        assert env.evaluate(item, env.L("{ subcategories={[7]=true,[11]=true} }"))["pCat"] is True

    def test_and_across_groups_fail(self, env):
        item = env.L("{ subcategoryIDs={7, 11} }")
        # cat2 filter is [12], item's cat2 subcat is 11 -> misses cat2 group
        assert env.evaluate(item, env.L("{ subcategories={[7]=true,[12]=true} }"))["pCat"] is False

    def test_item_without_subcats_fails_when_filtered(self, env):
        item = env.L("{ }")
        assert env.evaluate(item, env.L("{ subcategories={[7]=true} }"))["pCat"] is False


# ---------------------------------------------------------------------------
# Top-level category: flat OR over item.categoryIDs (like Source)
# ---------------------------------------------------------------------------
class TestTopLevelCategory:
    def test_no_filter_passes(self, env):
        item = env.L("{ categoryIDs={1,4} }")
        assert env.evaluate(item, env.L("{}"))["pCategory"] is True

    def test_match_any_category(self, env):
        item = env.L("{ categoryIDs={1, 4, 3} }")
        assert env.evaluate(item, env.L("{ categories={[4]=true} }"))["pCategory"] is True

    def test_no_match(self, env):
        item = env.L("{ categoryIDs={1, 4, 3} }")
        assert env.evaluate(item, env.L("{ categories={[9]=true} }"))["pCategory"] is False

    def test_or_across_categories(self, env):
        fs = env.L("{ categories={[4]=true, [9]=true} }")
        assert env.evaluate(env.L("{ categoryIDs={1,4} }"), fs)["pCategory"] is True   # has 4
        assert env.evaluate(env.L("{ categoryIDs={9} }"), fs)["pCategory"] is True      # has 9
        assert env.evaluate(env.L("{ categoryIDs={2} }"), fs)["pCategory"] is False     # neither

    def test_item_without_categories_fails_when_filtered(self, env):
        assert env.evaluate(env.L("{}"), env.L("{ categories={[1]=true} }"))["pCategory"] is False

    def test_folds_into_pass(self, env):
        item = env.L("{ sourceType='Vendor', categoryIDs={4} }")
        ok = env.L("{ sources={Vendor=true}, categories={[4]=true} }")
        bad = env.L("{ sources={Vendor=true}, categories={[9]=true} }")
        assert env.evaluate(item, ok)["pass"] is True
        assert env.evaluate(item, bad)["pass"] is False


# ---------------------------------------------------------------------------
# Collected / not-collected (isCollected injected)
# ---------------------------------------------------------------------------
class TestCollected:
    OWNS_1 = "function(id) return id == 1 end"

    def test_only_uncollected(self, env):
        item = env.L("{}")
        fs = env.L("{ collected=false, notCollected=true }")
        owned = env.evaluate(item, fs, id=1, isCollected=env.L(self.OWNS_1))
        unowned = env.evaluate(item, fs, id=2, isCollected=env.L(self.OWNS_1))
        assert owned["pColl"] is False and unowned["pColl"] is True

    def test_only_collected(self, env):
        item = env.L("{}")
        fs = env.L("{ collected=true, notCollected=false }")
        owned = env.evaluate(item, fs, id=1, isCollected=env.L(self.OWNS_1))
        unowned = env.evaluate(item, fs, id=2, isCollected=env.L(self.OWNS_1))
        assert owned["pColl"] is True and unowned["pColl"] is False

    def test_both_checked_no_filter(self, env):
        item = env.L("{}")
        fs = env.L("{ collected=true, notCollected=true }")
        assert env.evaluate(item, fs, id=1, isCollected=env.L(self.OWNS_1))["pColl"] is True

    def test_unset_no_filter(self, env):
        # Alerts leave collected/notCollected unset -> neutral (no coll filter).
        item = env.L("{}")
        assert env.evaluate(item, env.L("{}"), id=1, isCollected=env.L(self.OWNS_1))["pColl"] is True

    def test_isCollected_reported(self, env):
        r = env.evaluate(env.L("{}"), env.L("{}"), id=1, isCollected=env.L(self.OWNS_1))
        assert r["isCollected"] is True and r["isNotColl"] is False


# ---------------------------------------------------------------------------
# Collections-section registry (favorites / user collections)
# ---------------------------------------------------------------------------
class TestCollectionRegistry:
    REG = "{ {key='onlyFavorites', matches=function(id,c) return c.fav[id]==true end} }"
    CCTX = "{ fav = {[5]=true} }"

    def test_active_toggle_filters(self, env):
        fs = env.L("{ onlyFavorites=true }")
        fav = env.evaluate(env.L("{}"), fs, id=5,
                           collectionFilters=env.L(self.REG), collectionCtx=env.L(self.CCTX))
        notfav = env.evaluate(env.L("{}"), fs, id=6,
                              collectionFilters=env.L(self.REG), collectionCtx=env.L(self.CCTX))
        assert fav["pCollection"] is True and notfav["pCollection"] is False

    def test_inactive_toggle_ignored(self, env):
        fs = env.L("{}")  # onlyFavorites not set
        r = env.evaluate(env.L("{}"), fs, id=6,
                         collectionFilters=env.L(self.REG), collectionCtx=env.L(self.CCTX))
        assert r["pCollection"] is True
        assert r["collMatch"]["onlyFavorites"] is False  # still reports membership


# ---------------------------------------------------------------------------
# Themes: UNION within a group, INTERSECTION across groups
# (aesthetic group2 = {20,21}, culture group1 = {1,2})
# ---------------------------------------------------------------------------
class TestThemes:
    def test_aesthetic_only(self, env):
        item = env.L("{ themeIDs={20, 1} }")
        assert env.evaluate(item, env.L("{ themes={[20]=true} }"))["pTheme"] is True

    def test_union_within_group(self, env):
        item = env.L("{ themeIDs={21} }")
        assert env.evaluate(item, env.L("{ themes={[20]=true,[21]=true} }"))["pTheme"] is True

    def test_intersection_across_groups_pass(self, env):
        item = env.L("{ themeIDs={20, 2} }")
        assert env.evaluate(item, env.L("{ themes={[20]=true,[2]=true} }"))["pTheme"] is True

    def test_intersection_across_groups_fail(self, env):
        item = env.L("{ themeIDs={20, 1} }")  # culture theme is 1, filter wants 2
        assert env.evaluate(item, env.L("{ themes={[20]=true,[2]=true} }"))["pTheme"] is False


# ---------------------------------------------------------------------------
# Combined pass + Matches convenience
# ---------------------------------------------------------------------------
class TestCombined:
    def test_all_dimensions_and(self, env):
        item = env.L("""{
            sourceType='Vendor', quality=4, zone='Suramar',
            professionName='Tailoring', faction='alliance',
            subcategoryIDs={7}, themeIDs={20}
        }""")
        fs_ok = env.L("""{
            sources={Vendor=true}, qualities={[4]=true}, zones={Suramar=true},
            professions={Tailoring=true}, factions={alliance=true},
            subcategories={[7]=true}, themes={[20]=true}
        }""")
        assert env.evaluate(item, fs_ok)["pass"] is True
        # Flip one dimension -> whole thing fails
        fs_bad = env.L("{ sources={Vendor=true}, qualities={[3]=true} }")
        assert env.evaluate(item, fs_bad)["pass"] is False

    def test_matches_convenience(self, env):
        item = env.L("{ sourceType='Vendor' }")
        ctx = env.IF.BuildContext(env.L("{ sources={Vendor=true} }"), env.deps())
        assert env.IF.Matches(item, 1, ctx) is True

    def test_matches_false(self, env):
        item = env.L("{ sourceType='Drop' }")
        ctx = env.IF.BuildContext(env.L("{ sources={Vendor=true} }"), env.deps())
        assert env.IF.Matches(item, 1, ctx) is False


# ---------------------------------------------------------------------------
# Source: the branches the first pass missed
# ---------------------------------------------------------------------------
class TestSourceBranches:
    def test_secondary_vendorUnlockAchievement(self, env):
        # Distinct OR branch from achievementName: item has ONLY the unlock ach.
        item = env.L("{ sourceType='Vendor', vendorUnlockAchievement='Unlock X' }")
        assert env.evaluate(item, env.L("{ sources={Achievement=true} }"))["pSrc"] is True

    def test_empty_achievement_strings_dont_match(self, env):
        item = env.L("{ sourceType='Vendor', achievementName='', vendorUnlockAchievement='' }")
        assert env.evaluate(item, env.L("{ sources={Achievement=true} }"))["pSrc"] is False

    def test_questID_zero_does_not_match_quest(self, env):
        item = env.L("{ sourceType='Drop', questID=0 }")
        assert env.evaluate(item, env.L("{ sources={Quest=true} }"))["pSrc"] is False

    def test_missing_vendor_dep_defaults_inaccessible(self, env):
        # No isVendorAccessible dep -> alwaysFalse -> vendor secondary can't pass.
        item = env.L("{ sourceType='Quest', questID=5, vendorName='Bob' }")
        r = env.evaluate(item, env.L("{ sources={Vendor=true} }"))  # no dep override
        assert r["pSrc"] is False and r["vendorReady"] is False


# ---------------------------------------------------------------------------
# Category: orphan subcategory (subcatID absent from categorySubcats)
# categorySubcats = { [1]={7,10}, [2]={11,12} } -> 99 is an orphan (-99 group)
# ---------------------------------------------------------------------------
class TestCategoryOrphan:
    def test_orphan_matches_itself(self, env):
        item = env.L("{ subcategoryIDs={99} }")
        assert env.evaluate(item, env.L("{ subcategories={[99]=true} }"))["pCat"] is True

    def test_orphan_filter_excludes_non_orphan(self, env):
        item = env.L("{ subcategoryIDs={7} }")
        assert env.evaluate(item, env.L("{ subcategories={[99]=true} }"))["pCat"] is False

    def test_orphan_is_its_own_and_group(self, env):
        # Filter wants a cat-1 subcat AND orphan 99 -> item needs both.
        fs = env.L("{ subcategories={[7]=true,[99]=true} }")
        assert env.evaluate(env.L("{ subcategoryIDs={7} }"), fs)["pCat"] is False
        assert env.evaluate(env.L("{ subcategoryIDs={7,99} }"), fs)["pCat"] is True


# ---------------------------------------------------------------------------
# Collection registry: multiple simultaneous active filters must ALL pass
# ---------------------------------------------------------------------------
class TestCollectionMulti:
    REG = ("{ {key='onlyFavorites', matches=function(id,c) return c.fav[id]==true end},"
           "  {key='onlyRecent',    matches=function(id,c) return c.recent[id]==true end} }")
    CCTX = "{ fav={[5]=true,[7]=true}, recent={[6]=true,[7]=true} }"

    def _eval(self, env, fs, id):
        return env.evaluate(env.L("{}"), fs, id=id,
                            collectionFilters=env.L(self.REG), collectionCtx=env.L(self.CCTX))

    def test_must_pass_all_active(self, env):
        fs = env.L("{ onlyFavorites=true, onlyRecent=true }")
        assert self._eval(env, fs, 5)["pCollection"] is False   # fav only
        assert self._eval(env, fs, 6)["pCollection"] is False   # recent only
        both = self._eval(env, fs, 7)                            # both
        assert both["pCollection"] is True
        assert both["collMatch"]["onlyFavorites"] is True
        assert both["collMatch"]["onlyRecent"] is True

    def test_one_active_ignores_other(self, env):
        fs = env.L("{ onlyRecent=true }")  # favorites toggle off
        assert self._eval(env, fs, 6)["pCollection"] is True    # recent match, fav ignored


# ---------------------------------------------------------------------------
# Themes / professions: remaining branches
# ---------------------------------------------------------------------------
class TestMoreDimensions:
    def test_culture_only_theme(self, env):
        assert env.evaluate(env.L("{ themeIDs={1} }"),
                            env.L("{ themes={[1]=true} }"))["pTheme"] is True
        assert env.evaluate(env.L("{ themeIDs={20} }"),
                            env.L("{ themes={[1]=true} }"))["pTheme"] is False

    def test_no_themeIDs_fails_active_theme_filter(self, env):
        assert env.evaluate(env.L("{}"),
                            env.L("{ themes={[20]=true} }"))["pTheme"] is False

    def test_empty_or_nil_profession_excluded(self, env):
        fs = env.L("{ professions={Tailoring=true} }")
        assert env.evaluate(env.L("{ professionName='' }"), fs)["pProf"] is False
        assert env.evaluate(env.L("{}"), fs)["pProf"] is False


# ---------------------------------------------------------------------------
# Breakdown fields are real booleans (nil would break a `== false` caller)
# ---------------------------------------------------------------------------
class TestBooleanContract:
    def test_pzone_pprof_are_booleans_when_field_missing(self, env):
        r = env.evaluate(env.L("{}"), env.L("{ zones={Suramar=true}, professions={Tailoring=true} }"))
        assert r["pZone"] is False   # not nil
        assert r["pProf"] is False   # not nil

    def test_pass_is_real_boolean(self, env):
        r = env.evaluate(env.L("{ sourceType='Vendor' }"), env.L("{ sources={Quest=true} }"))
        assert r["pass"] is False


# ---------------------------------------------------------------------------
# Missing deps default safely
# ---------------------------------------------------------------------------
class TestDefaultDeps:
    def test_missing_isCollected_treats_uncollected(self, env):
        # collected-only filter, no isCollected dep -> item reads uncollected.
        fs = env.L("{ collected=true, notCollected=false }")
        r = env.evaluate(env.L("{}"), fs, id=1)  # no isCollected override
        assert r["isCollected"] is False and r["pColl"] is False


# ---------------------------------------------------------------------------
# _zoneItemSet: explicit item-ID allowlist ("current zone only" alert filters).
# Mirrors exactly how the notifier restricts to a zone's decorIDs, so the
# catalog view's count matches the chat notification.
# ---------------------------------------------------------------------------
class TestZoneItemSet:
    def test_inert_when_unset(self, env):
        r = env.evaluate(env.L("{ sourceType='Vendor' }"), env.L("{}"), id=5)
        assert r["pZoneItem"] is True and r["pass"] is True

    def test_id_in_set_passes(self, env):
        fs = env.L("{ _zoneItemSet={ [5]=true } }")
        r = env.evaluate(env.L("{ sourceType='Vendor' }"), fs, id=5)
        assert r["pZoneItem"] is True and r["pass"] is True

    def test_id_not_in_set_fails(self, env):
        fs = env.L("{ _zoneItemSet={ [5]=true } }")
        r = env.evaluate(env.L("{ sourceType='Vendor' }"), fs, id=9)
        assert r["pZoneItem"] is False and r["pass"] is False

    def test_empty_set_excludes_everything(self, env):
        # An empty (but present) set = "this zone has nothing" -> nothing passes.
        fs = env.L("{ _zoneItemSet={} }")
        r = env.evaluate(env.L("{ sourceType='Vendor' }"), fs, id=5)
        assert r["pZoneItem"] is False and r["pass"] is False

    def test_combines_with_other_filters(self, env):
        # In-zone but wrong source -> still fails (AND with every dimension).
        fs = env.L("{ _zoneItemSet={ [5]=true }, sources={ Vendor=true } }")
        r = env.evaluate(env.L("{ sourceType='Drop' }"), fs, id=5)
        assert r["pZoneItem"] is True and r["pSrc"] is False and r["pass"] is False

    def test_zone_plus_uncollected_matches_notifier_semantics(self, env):
        # id 5 in-zone + uncollected passes; id 5 collected fails; id 9 out-of-zone fails.
        owns5 = env.L("function(id) return id == 5 end")
        fs = env.L("{ _zoneItemSet={ [5]=true, [6]=true }, collected=false, notCollected=true }")
        in_unc = env.evaluate(env.L("{}"), fs, id=6, isCollected=owns5)
        in_coll = env.evaluate(env.L("{}"), fs, id=5, isCollected=owns5)
        out = env.evaluate(env.L("{}"), fs, id=9, isCollected=owns5)
        assert in_unc["pass"] is True
        assert in_coll["pass"] is False   # collected -> filtered by hide-collected
        assert out["pass"] is False       # out of zone

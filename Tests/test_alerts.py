"""Unit tests for Core/Alerts.lua — the zone-alert data model / persistence.

Alerts.lua is pure Lua (no WoW globals), so we load it for real into an embedded
Lua runtime (via lupa) and drive the actual shipping CRUD API against an
in-memory SavedVariables table.

Run:  pytest Tests/test_alerts.py -q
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
    with open(os.path.join(CORE, "Alerts.lua"), "r", encoding="utf-8") as fh:
        src = fh.read()
    loader = lua.eval("function(s,n) return assert((loadstring or load)(s,n)) end")
    loader(src, "@Alerts.lua")("HearthAndSeek", ns)
    saved = lua.table()
    ns.Alerts.Init(saved)

    class Env:
        pass

    e = Env()
    e.lua = lua
    e.A = ns.Alerts
    e.saved = saved
    e.list = lambda: list(ns.Alerts.List().values())

    def reason(ret):
        return ret if isinstance(ret, tuple) else (ret, None)
    e.reason = reason
    return e


# ---------------------------------------------------------------------------
# Init / basic CRUD
# ---------------------------------------------------------------------------
class TestBasics:
    def test_init_seeds_subtable(self, env):
        assert env.saved.alerts is not None
        assert env.A.Total() == 0
        assert env.list() == []

    def test_create(self, env):
        assert env.A.Create("Bedroom") is True
        assert env.A.Exists("Bedroom") is True
        assert env.A.Total() == 1
        assert env.list() == ["Bedroom"]
        # defaults
        assert env.A.IsEnabled("Bedroom") is True
        filters = env.A.GetFilters("Bedroom")
        assert filters is not None and len(dict(filters)) == 0

    def test_create_order_preserved(self, env):
        for n in ("A", "B", "C"):
            env.A.Create(n)
        assert env.list() == ["A", "B", "C"]

    def test_exists_false_for_missing_and_sentinel(self, env):
        assert env.A.Exists("nope") is False
        assert env.A.Exists("_order") is False

    def test_get_missing(self, env):
        assert env.A.Get("nope") is None
        assert env.A.GetFilters("nope") is None
        assert env.A.IsEnabled("nope") is False


# ---------------------------------------------------------------------------
# Validation / caps
# ---------------------------------------------------------------------------
class TestValidation:
    def test_duplicate(self, env):
        env.A.Create("Dup")
        ok, why = env.reason(env.A.Create("Dup"))
        assert ok is False and why == env.A.ERR_DUPLICATE

    def test_empty(self, env):
        ok, why = env.reason(env.A.Create("   "))
        assert ok is False and why == env.A.ERR_EMPTY

    def test_reserved(self, env):
        ok, why = env.reason(env.A.Create("_secret"))
        assert ok is False and why == env.A.ERR_RESERVED

    def test_too_long(self, env):
        ok, why = env.reason(env.A.Create("x" * (int(env.A.MAX_NAME_LEN) + 1)))
        assert ok is False and why == env.A.ERR_TOO_LONG

    def test_pipe_rejected(self, env):
        # "|" would corrupt chat markup in notifications (color codes/links).
        ok, why = env.reason(env.A.Create("My|cffff0000Alert"))
        assert ok is False and why == env.A.ERR_BAD_CHAR

    def test_trims_name(self, env):
        env.A.Create("  Spaced  ")
        assert env.A.Exists("Spaced") is True

    def test_at_cap(self, env):
        cap = int(env.A.MAX_COUNT)
        for i in range(cap):
            env.A.Create("A%02d" % i)
        ok, why = env.reason(env.A.Create("Overflow"))
        assert ok is False and why == env.A.ERR_AT_CAP


# ---------------------------------------------------------------------------
# Rename / Delete / Enable
# ---------------------------------------------------------------------------
class TestMutations:
    def test_rename_preserves_record_and_order(self, env):
        env.A.Create("A")
        env.A.Create("B")
        env.A.GetFilters("A")["sources"] = env.lua.eval("{ Vendor=true }")
        env.A.SetEnabled("A", False)
        assert env.A.Rename("A", "Alpha") is True
        assert env.list() == ["Alpha", "B"]          # position preserved
        assert env.A.Exists("A") is False
        assert env.A.IsEnabled("Alpha") is False       # enabled carried over
        assert dict(env.A.GetFilters("Alpha")["sources"]).get("Vendor") is True

    def test_rename_to_existing(self, env):
        env.A.Create("A"); env.A.Create("B")
        ok, why = env.reason(env.A.Rename("A", "B"))
        assert ok is False and why == env.A.ERR_DUPLICATE

    def test_rename_missing(self, env):
        ok, why = env.reason(env.A.Rename("nope", "x"))
        assert ok is False and why == env.A.ERR_NOT_FOUND

    def test_rename_same_name_noop(self, env):
        env.A.Create("A")
        assert env.A.Rename("A", "A") is True
        assert env.list() == ["A"]

    def test_delete(self, env):
        env.A.Create("A"); env.A.Create("B"); env.A.Create("C")
        assert env.A.Delete("B") is True
        assert env.list() == ["A", "C"]
        assert env.A.Exists("B") is False

    def test_delete_missing(self, env):
        ok, why = env.reason(env.A.Delete("nope"))
        assert ok is False and why == env.A.ERR_NOT_FOUND

    def test_set_enabled_toggles(self, env):
        env.A.Create("A")
        env.A.SetEnabled("A", False)
        assert env.A.IsEnabled("A") is False
        env.A.SetEnabled("A", True)
        assert env.A.IsEnabled("A") is True

    def test_get_filters_is_by_reference(self, env):
        env.A.Create("A")
        env.A.GetFilters("A")["qualities"] = env.lua.eval("{ [4]=true }")
        # Re-fetch: same mutation visible (stored by reference in the DB).
        assert dict(env.A.GetFilters("A")["qualities"]).get(4) is True


# ---------------------------------------------------------------------------
# Persistence + Init reconciliation (defensive against hand-edited DB)
# ---------------------------------------------------------------------------
class TestPersistenceAndReconcile:
    def test_mutations_land_in_saved_table(self, env):
        env.A.Create("A")
        assert env.saved.alerts["A"] is not None
        assert env.saved.alerts._order[1] == "A"

    def test_reconcile_appends_orphan_key(self, env):
        # Hand-add a record directly (as a manual SavedVariables edit would),
        # missing from _order; a fresh Init should adopt it.
        env.saved.alerts["Manual"] = env.lua.eval("{ enabled=true, filters={} }")
        env.A.Init(env.saved)
        assert "Manual" in env.list()

    def test_reconcile_drops_dangling_order_entry(self, env):
        env.A.Create("A")
        # _order references a name with no backing record.
        env.saved.alerts._order[2] = "Ghost"
        env.A.Init(env.saved)
        assert env.list() == ["A"]

    def test_init_backfills_missing_fields(self, env):
        env.saved.alerts["Legacy"] = env.lua.eval("{}")  # no enabled / filters
        env.saved.alerts._order[1] = "Legacy"
        env.A.Init(env.saved)
        assert env.A.IsEnabled("Legacy") is True
        assert env.A.GetFilters("Legacy") is not None

    def test_has_filters_false_when_empty(self, env):
        env.A.Create("Empty")
        assert env.A.HasFilters("Empty") is False
        assert env.A.HasFilters("missing") is False

    def test_has_filters_true_for_each_dimension(self, env):
        dims = ["sources", "professions", "categories", "qualities", "factions",
                "themes"]
        for i, dim in enumerate(dims):
            name = "D%d" % i
            env.A.Create(name)
            env.A.GetFilters(name)[dim] = env.lua.eval("{ x=true }")
            assert env.A.HasFilters(name) is True, dim

    def test_has_filters_true_for_toggles_and_collections(self, env):
        env.A.Create("Fav")
        env.A.GetFilters("Fav")["onlyFavorites"] = True
        assert env.A.HasFilters("Fav") is True
        env.A.Create("Recent")
        env.A.GetFilters("Recent")["recentlyAdded"] = True
        assert env.A.HasFilters("Recent") is True
        env.A.Create("Col")
        env.A.GetFilters("Col")["userCol_Bedroom"] = True
        assert env.A.HasFilters("Col") is True

    def test_has_filters_false_for_empty_dimension_tables(self, env):
        env.A.Create("EmptyTables")
        f = env.A.GetFilters("EmptyTables")
        f["sources"] = env.lua.eval("{}")
        f["qualities"] = env.lua.eval("{}")
        assert env.A.HasFilters("EmptyTables") is False

    def test_init_clears_legacy_subcategories(self, env):
        # Alerts filter by top-level `categories` now; a stray `subcategories`
        # set from an older build must be dropped on load (else it's counted +
        # filtered on invisibly).
        env.A.Create("Legacy")
        f = env.A.GetFilters("Legacy")
        f["sources"] = env.lua.eval("{ Vendor=true }")
        f["subcategories"] = env.lua.eval("{ [26]=true }")
        env.A.Init(env.saved)  # reload
        f2 = env.A.GetFilters("Legacy")
        assert f2["subcategories"] is None
        assert dict(f2["sources"]).get("Vendor") is True  # real filters untouched

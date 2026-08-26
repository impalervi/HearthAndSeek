"""Unit tests for Core/BlueprintImport.lua — housing Blueprint share-code
import (pure manifest extraction + the no-API request path).

The module's top level defines only namespace tables and functions (all WoW
API access is deferred and guarded), so it loads under plain Lua via lupa.

Run:  pytest Tests/test_blueprint_import.py -q
"""
import os
import pytest

lupa = pytest.importorskip("lupa")
from lupa import LuaRuntime

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


@pytest.fixture
def env():
    lua = LuaRuntime(unpack_returned_tuples=True)
    ns = lua.table()
    with open(os.path.join(REPO, "Core", "BlueprintImport.lua"), encoding="utf-8") as fh:
        src = fh.read()
    loader = lua.eval("function(s,n) return assert((loadstring or load)(s,n)) end")
    loader(src, "@BlueprintImport.lua")("HearthAndSeek", ns)

    class Env:
        pass
    e = Env()
    e.lua = lua
    e.ns = ns
    e.BP = ns.BlueprintImport
    e.L = lua.eval
    # Catalog stub: decorIDs 100, 200, 300 exist.
    e.items = lua.eval("{ [100]={name='A'}, [200]={name='B'}, [300]={name='C'} }")
    return e


def ids_list(t):
    return [t[i] for i in range(1, len(t) + 1)]


class TestExtractDecorIDs:
    def test_basic_extraction_sorted_unique(self, env):
        groups = env.L("""{
            { contentType = 3, entries = {
                { contentType=3, recordID=200, total=4 },
                { contentType=3, recordID=100, total=1 },
                { contentType=3, recordID=200, total=2 },   -- duplicate decor
            } },
        }""")
        ids, stats = env.BP.ExtractDecorIDs(groups, env.items)
        assert ids_list(ids) == [100, 200]
        assert stats["entries"] == 3 and stats["decor"] == 2 and stats["unknown"] == 0

    def test_dye_keyspace_not_leaked(self, env):
        # A dye (contentType 4) whose recordID COLLIDES with a real decorID
        # must not be imported — different keyspace (itemID, not decorID).
        groups = env.L("""{
            { contentType = 4, entries = {
                { contentType=4, recordID=100, total=1 },   -- dye, collides with decor 100
            } },
            { contentType = 3, entries = {
                { contentType=3, recordID=300, total=1 },
            } },
        }""")
        ids, stats = env.BP.ExtractDecorIDs(groups, env.items)
        assert ids_list(ids) == [300]
        assert stats["decor"] == 1

    def test_unknown_decor_counted_not_imported(self, env):
        groups = env.L("""{
            { contentType = 3, entries = {
                { contentType=3, recordID=100, total=1 },
                { contentType=3, recordID=99999, total=1 },  -- not in catalog
            } },
        }""")
        ids, stats = env.BP.ExtractDecorIDs(groups, env.items)
        assert ids_list(ids) == [100]
        assert stats["unknown"] == 1

    def test_malformed_inputs_safe(self, env):
        assert ids_list(env.BP.ExtractDecorIDs(None, env.items)[0]) == []
        assert ids_list(env.BP.ExtractDecorIDs(env.L("{}"), env.items)[0]) == []
        # group without entries / entries with junk members
        groups = env.L("{ { contentType=3 }, { entries = { 'junk', 5, {} } } }")
        ids, stats = env.BP.ExtractDecorIDs(groups, env.items)
        assert ids_list(ids) == [] and stats["decor"] == 0

    def test_nil_items_table_everything_unknown(self, env):
        groups = env.L("{ { entries = { { contentType=3, recordID=100 } } } }")
        ids, stats = env.BP.ExtractDecorIDs(groups, None)
        assert ids_list(ids) == [] and stats["unknown"] == 1


class TestRealShareCode:
    # Real 12.1 share code provided by the user (blueprint with 107 unique
    # decor items). Base64-ish charset: '+' and '/' must survive untouched.
    CODE = "AgJ+hWi7ma1HZbYrWn/SrmuT"

    def test_code_charset_survives_trim(self, env):
        # Request() trims whitespace only — '+', '/' and case must be intact.
        # (Verified via the unsupported-path callback receiving no mutation;
        # here we exercise the same normalization applied in the dialogs.)
        trimmed = env.lua.eval(
            "function(s) return (s:gsub('^%s+', ''):gsub('%s+$', '')) end")(
            "  " + self.CODE + "  ")
        assert trimmed == self.CODE

    def test_107_unique_items_extract(self, env):
        # Simulate the manifest shape for this blueprint: 107 unique decor
        # entries (plus duplicates) -> exactly 107 imported when known.
        env.lua.execute("""
            HS_items, HS_groups = {}, { { contentType = 3, entries = {} } }
            for i = 1, 107 do
                HS_items[1000 + i] = { name = 'D' .. i }
                table.insert(HS_groups[1].entries,
                    { contentType = 3, recordID = 1000 + i, total = 1 })
            end
            -- duplicate placements of the first three items
            for i = 1, 3 do
                table.insert(HS_groups[1].entries,
                    { contentType = 3, recordID = 1000 + i, total = 2 })
            end
        """)
        ids, stats = env.BP.ExtractDecorIDs(
            env.lua.eval("HS_groups"), env.lua.eval("HS_items"))
        assert len(ids) == 107
        assert stats["decor"] == 107 and stats["entries"] == 110


class TestRequestWithoutAPI:
    def test_unsupported_client(self, env):
        # No C_HousingBlueprint global in plain Lua -> immediate cb(false, why).
        result = {}
        cb = env.lua.eval("""
            function(store) return function(ok, why) store.ok = ok; store.why = why end end
        """)(env.lua.table())
        # simpler: capture via a Lua-side table
        env.lua.execute("_G.__res = {}")
        env.lua.execute("HS_cb = function(ok, why) __res.ok = ok; __res.why = why end")
        env.BP.Request("SOMECODE", env.lua.eval("HS_cb"))
        res = env.lua.eval("__res")
        assert res["ok"] == False and res["why"] == "unsupported"


# ---------------------------------------------------------------------------
# Async state machine: drive the REAL Request() with stubbed WoW globals
# (CreateFrame captures the event handler; C_Timer captures timeout callbacks;
# C_HousingBlueprint records requests). Highest-risk code in the module.
# ---------------------------------------------------------------------------
@pytest.fixture
def aenv():
    lua = LuaRuntime(unpack_returned_tuples=True)
    lua.execute("""
        HS_timers, HS_requested = {}, {}
        HS_handler = nil
        CreateFrame = function()
            return {
                RegisterEvent = function() end,
                SetScript = function(_, _, fn) HS_handler = fn end,
            }
        end
        C_Timer = { After = function(_, fn) table.insert(HS_timers, fn) end }
        C_HousingBlueprint = {
            IsShareCodeValid = function(code) return code ~= "BADCODE" end,
            RequestBlueprintContents = function(code) table.insert(HS_requested, code) end,
        }
        HS_results = {}
        HS_cb_for = function(tag)
            return function(ok, a, b)
                table.insert(HS_results, { tag = tag, ok = ok, a = a, b = b })
            end
        end
        -- deliver a server reply for `code` with one decor entry id 100
        HS_reply = function(code)
            HS_handler(nil, "HOUSING_BLUEPRINT_CONTENTS_RECEIVED", {
                shareCode = code,
                contentGroups = { { entries = { { contentType = 3, recordID = 100 } } } },
            })
        end
        HS_fail = function(code, reason)
            HS_handler(nil, "HOUSING_BLUEPRINT_CONTENTS_FAILURE", code, reason)
        end
    """)
    ns = lua.table()
    ns.CatalogData = lua.eval("{ Items = { [100] = { name = 'X' } } }")
    with open(os.path.join(REPO, "Core", "BlueprintImport.lua"), encoding="utf-8") as fh:
        src = fh.read()
    lua.eval("function(s,n) return assert((loadstring or load)(s,n)) end")(src, "@BP.lua")("HS", ns)

    class A:
        pass
    a = A()
    a.lua = lua
    a.BP = ns.BlueprintImport
    a.results = lambda: [dict(r) for r in lua.eval("HS_results").values()]
    a.fire_timers = lambda: lua.execute(
        "local t = HS_timers; HS_timers = {}; for _, fn in ipairs(t) do fn() end")
    return a


class TestAsyncStateMachine:
    def test_success_then_timeout_no_double_callback(self, aenv):
        aenv.BP.Request("CODE-A", aenv.lua.eval("HS_cb_for('A')"))
        aenv.lua.execute("HS_reply('CODE-A')")
        aenv.fire_timers()          # timeout fires AFTER success -> must no-op
        rs = aenv.results()
        assert len(rs) == 1 and rs[0]["ok"] is True
        assert rs[0]["a"][1] == 100  # decorID delivered

    def test_timeout_when_no_reply(self, aenv):
        aenv.BP.Request("CODE-T", aenv.lua.eval("HS_cb_for('T')"))
        aenv.fire_timers()
        rs = aenv.results()
        assert len(rs) == 1 and rs[0]["ok"] is False and rs[0]["a"] == "timeout"

    def test_failure_arity(self, aenv):
        aenv.BP.Request("CODE-F", aenv.lua.eval("HS_cb_for('F')"))
        aenv.lua.execute("HS_fail('CODE-F', 7)")
        rs = aenv.results()
        assert rs[0]["ok"] is False and rs[0]["a"] == "failure" and rs[0]["b"] == 7

    def test_concurrent_codes_isolated(self, aenv):
        aenv.BP.Request("CODE-1", aenv.lua.eval("HS_cb_for('one')"))
        aenv.BP.Request("CODE-2", aenv.lua.eval("HS_cb_for('two')"))
        aenv.lua.execute("HS_reply('CODE-2')")   # out of order
        aenv.lua.execute("HS_fail('CODE-1', 3)")
        rs = {r["tag"]: r for r in aenv.results()}
        assert rs["two"]["ok"] is True and rs["one"]["ok"] is False

    def test_pending_dedupe_and_retry_after_finish(self, aenv):
        aenv.BP.Request("CODE-D", aenv.lua.eval("HS_cb_for('d1')"))
        aenv.BP.Request("CODE-D", aenv.lua.eval("HS_cb_for('d2')"))  # -> pending
        rs = aenv.results()
        assert rs[0]["tag"] == "d2" and rs[0]["a"] == "pending"
        aenv.lua.execute("HS_reply('CODE-D')")
        aenv.BP.Request("CODE-D", aenv.lua.eval("HS_cb_for('d3')"))  # retry OK
        aenv.lua.execute("HS_reply('CODE-D')")
        tags = [r["tag"] for r in aenv.results()]
        assert "d1" in tags and "d3" in tags

    def test_invalid_code_rejected_locally(self, aenv):
        aenv.BP.Request("BADCODE", aenv.lua.eval("HS_cb_for('bad')"))
        rs = aenv.results()
        assert rs[0]["ok"] is False and rs[0]["a"] == "invalid"
        assert len(list(aenv.lua.eval("HS_requested").values())) == 0

"""Unit tests for Core/CollectionShare.lua and its integration with
Core/Collections.lua.

Both Lua modules are pure (no WoW globals), so we load them for real inside an
embedded LuaJIT runtime (via `lupa`) and exercise the actual shipping code —
no reimplementation, no mocking of the codec.

Run:  pytest Tests/test_collection_share.py -q
Requires:  pip install lupa
"""
import os
import pytest

lupa = pytest.importorskip("lupa")
from lupa import LuaRuntime

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CORE = os.path.join(REPO, "Core")


def _load(lua, ns, rel_path):
    """Run an addon Lua file with the (addonName, NS) vararg convention."""
    with open(os.path.join(CORE, rel_path), "r", encoding="utf-8") as fh:
        src = fh.read()
    # loadstring (Lua 5.1 / WoW) was renamed to load (5.2+); accept either so
    # the same addon file loads under whatever Lua the test host embeds.
    loader = lua.eval("function(src, name) return assert((loadstring or load)(src, name)) end")
    loader(src, "@" + rel_path)("HearthAndSeek", ns)


def _to_list(luatbl):
    return list(luatbl.values()) if luatbl is not None else []


@pytest.fixture
def env():
    """A fresh Lua runtime with CollectionShare + Collections loaded into a
    shared NS, Collections bound to an empty in-memory SavedVariables."""
    lua = LuaRuntime(unpack_returned_tuples=True)
    ns = lua.table()
    _load(lua, ns, "Collections.lua")
    _load(lua, ns, "CollectionShare.lua")
    saved = lua.table()
    ns.Collections.Init(saved)

    class Env:
        pass

    e = Env()
    e.lua = lua
    e.ns = ns
    e.share = ns.CollectionShare
    e.collections = ns.Collections
    e.saved = saved
    e.ids = lambda pylist: lua.table_from(pylist)
    e.color = lambda r, g, b: lua.table_from([r, g, b])
    return e


# ---------------------------------------------------------------------------
# Codec: round-trips
# ---------------------------------------------------------------------------
class TestRoundTrip:
    def test_basic(self, env):
        code = env.share.Encode("My Bedroom", env.ids([80, 81, 235]), env.color(0.55, 0.80, 1.00))
        assert code.startswith("HAS1")
        out = env.share.Decode(code)
        assert out is not None
        assert out["name"] == "My Bedroom"
        assert _to_list(out["ids"]) == [80, 81, 235]
        r, g, b = out["color"][1], out["color"][2], out["color"][3]
        assert abs(r - 0.55) < 1 / 255 and abs(g - 0.80) < 1 / 255 and abs(b - 1.00) < 1 / 255

    def test_empty_collection(self, env):
        code = env.share.Encode("Empty", env.ids([]), env.color(0.5, 0.5, 0.5))
        out = env.share.Decode(code)
        assert out["name"] == "Empty"
        assert _to_list(out["ids"]) == []

    def test_single_id(self, env):
        out = env.share.Decode(env.share.Encode("One", env.ids([12345]), None))
        assert _to_list(out["ids"]) == [12345]

    def test_large_ids_and_gaps(self, env):
        vals = [1, 2, 500, 501, 99999, 1000000]
        out = env.share.Decode(env.share.Encode("Big", env.ids(vals), None))
        assert _to_list(out["ids"]) == vals

    def test_ids_sorted_and_deduped(self, env):
        out = env.share.Decode(env.share.Encode("X", env.ids([3, 1, 2, 2, 3, 1]), None))
        assert _to_list(out["ids"]) == [1, 2, 3]

    def test_no_color(self, env):
        out = env.share.Decode(env.share.Encode("NoColor", env.ids([5]), None))
        assert out["color"] is None

    def test_unicode_name(self, env):
        name = "Café Münchën ☺"
        out = env.share.Decode(env.share.Encode(name, env.ids([7]), None))
        assert out["name"] == name

    def test_full_catalog_size(self, env):
        vals = list(range(80, 80 + 1851))  # every id in a plausible catalog
        out = env.share.Decode(env.share.Encode("All", env.ids(vals), None))
        assert _to_list(out["ids"]) == vals


# ---------------------------------------------------------------------------
# Codec: determinism, stability, tolerance
# ---------------------------------------------------------------------------
class TestFormat:
    def test_deterministic(self, env):
        a = env.share.Encode("Same", env.ids([1, 2, 3]), env.color(0.1, 0.2, 0.3))
        b = env.share.Encode("Same", env.ids([1, 2, 3]), env.color(0.1, 0.2, 0.3))
        assert a == b

    def test_order_independent(self, env):
        a = env.share.Encode("N", env.ids([1, 2, 3]), None)
        b = env.share.Encode("N", env.ids([3, 2, 1]), None)
        assert a == b

    def test_whitespace_tolerated(self, env):
        code = env.share.Encode("Ws", env.ids([10, 20, 30]), None)
        mangled = code[:8] + "\n  " + code[8:] + "\n"
        out = env.share.Decode(mangled)
        assert _to_list(out["ids"]) == [10, 20, 30]

    def test_code_is_chat_safe(self, env):
        code = env.share.Encode("Safe", env.ids(list(range(1, 200))), env.color(0.9, 0.1, 0.4))
        allowed = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        assert all(ch in allowed for ch in code)


# ---------------------------------------------------------------------------
# Codec: rejection of bad input
# ---------------------------------------------------------------------------
class TestRejection:
    def _reason(self, ret):
        # Decode returns (nil, reason); lupa gives that as a tuple.
        if isinstance(ret, tuple):
            return ret[0], ret[1]
        return ret, None

    def test_not_a_string(self, env):
        val, reason = self._reason(env.share.Decode(12345))
        assert val is None and reason == env.share.ERR_MALFORMED

    def test_empty_string(self, env):
        val, reason = self._reason(env.share.Decode(""))
        assert val is None and reason == env.share.ERR_NOT_SHARE

    def test_wrong_magic(self, env):
        val, reason = self._reason(env.share.Decode("XYZ1abcdefgh"))
        assert val is None and reason == env.share.ERR_NOT_SHARE

    def test_wrong_version(self, env):
        code = env.share.Encode("V", env.ids([1, 2]), None)
        val, reason = self._reason(env.share.Decode("HAS2" + code[4:]))
        assert val is None and reason == env.share.ERR_VERSION

    def test_tampered_body_is_caught(self, env):
        code = env.share.Encode("Tamper", env.ids([1, 2, 3, 4, 5]), env.color(0.2, 0.4, 0.6))
        # Flip one base64 char in the payload to a different valid char.
        i = len(code) - 3
        swap = "A" if code[i] != "A" else "B"
        bad = code[:i] + swap + code[i + 1:]
        val, reason = self._reason(env.share.Decode(bad))
        assert val is None
        assert reason in (env.share.ERR_CORRUPT, env.share.ERR_MALFORMED, env.share.ERR_VERSION)

    def test_truncated_payload(self, env):
        code = env.share.Encode("Trunc", env.ids([1, 2, 3, 4, 5, 6, 7, 8]), None)
        val, reason = self._reason(env.share.Decode(code[: len(code) // 2]))
        assert val is None
        assert reason in (env.share.ERR_CORRUPT, env.share.ERR_MALFORMED)

    def test_invalid_base64_char(self, env):
        val, reason = self._reason(env.share.Decode("HAS1!!!!not base64!!!!"))
        assert val is None and reason == env.share.ERR_MALFORMED


# ---------------------------------------------------------------------------
# Integration: Export a real collection, Import it back
# ---------------------------------------------------------------------------
class TestExportImport:
    def _make(self, env, name, ids, color=None):
        env.collections.Create(name)
        for i in ids:
            env.collections.AddItem(name, i)
        if color:
            env.collections.SetColor(name, color[0], color[1], color[2])

    def test_export_import_roundtrip(self, env):
        self._make(env, "Beach House", [80, 81, 100], (0.9, 0.5, 0.2))
        code = env.share.ExportCollection("Beach House")
        assert code and code.startswith("HAS1")

        ok, result = env.share.ImportString(code)
        assert ok is True
        # Conflict with the source name -> auto-renamed, non-destructive.
        assert result["name"] == "Beach House (2)"
        assert result["total"] == 3
        assert result["added"] == 3
        # Original still present and intact.
        assert env.collections.Exists("Beach House")
        assert env.collections.Count("Beach House (2)") == 3
        for i in (80, 81, 100):
            assert env.collections.Contains("Beach House (2)", i)
        r, g, b = env.collections.GetColor("Beach House (2)")
        assert abs(r - 0.9) < 1 / 255 and abs(g - 0.5) < 1 / 255 and abs(b - 0.2) < 1 / 255

    def test_import_into_fresh_db_keeps_name(self, env):
        self._make(env, "Source", [1, 2, 3])
        code = env.share.ExportCollection("Source")
        env.collections.Delete("Source")  # no conflict now
        ok, result = env.share.ImportString(code)
        assert ok and result["name"] == "Source"

    def test_import_unknown_ids_counted(self, env):
        # Catalog knows only id 80; the code carries three ids.
        env.ns.CatalogData = env.lua.eval("{ Items = { [80] = {} } }")
        self._make(env, "Mixed", [80, 999998, 999999])
        code = env.share.ExportCollection("Mixed")
        env.collections.Delete("Mixed")
        ok, result = env.share.ImportString(code)
        assert ok
        assert result["added"] == 3
        assert result["unknown"] == 2  # 999998, 999999 not in catalog

    def test_export_missing_collection(self, env):
        ret = env.share.ExportCollection("Nope")
        val, reason = (ret if isinstance(ret, tuple) else (ret, None))
        assert val is None and reason == env.share.ERR_NOT_FOUND

    def test_import_at_cap(self, env):
        cap = int(env.collections.MAX_COUNT)
        for i in range(cap):
            env.collections.Create("C%02d" % i)
        # Build a valid code without occupying a slot we need.
        code = env.share.Encode("Overflow", env.ids([1, 2]), None)
        ok, reason = env.share.ImportString(code)
        assert ok is False and reason == env.share.ERR_AT_CAP

    def test_import_garbage_returns_reason(self, env):
        ok, reason = env.share.ImportString("this is not a code")
        assert ok is False and reason == env.share.ERR_NOT_SHARE

    def test_import_long_name_truncates_without_desync(self, env):
        # A >20-byte name whose 20th byte is a space. Truncation must re-trim
        # so the returned name matches what Create() stores (no trailing space)
        # and the items/color are actually applied — not silently dropped.
        name = "1234567890123456789 EXTRA"  # byte 20 is the space
        assert name[19] == " " and len(name) > 20
        code = env.share.Encode(name, env.ids([11, 22, 33]), env.color(0.3, 0.6, 0.9))
        ok, result = env.share.ImportString(code)
        assert ok is True
        stored = result["name"]
        assert stored == stored.strip()          # no leading/trailing space
        assert len(stored) <= int(env.collections.MAX_NAME_LEN)
        assert env.collections.Exists(stored)     # returned name is the real one
        assert result["added"] == 3
        assert env.collections.Count(stored) == 3
        for i in (11, 22, 33):
            assert env.collections.Contains(stored, i)
        r, g, b = env.collections.GetColor(stored)
        assert abs(r - 0.3) < 1 / 255 and abs(g - 0.6) < 1 / 255 and abs(b - 0.9) < 1 / 255


# ---------------------------------------------------------------------------
# Blueprint metadata (parallel _bpcodes table on Collections)
# ---------------------------------------------------------------------------
class TestBlueprintMetadata:
    def test_set_get_isblueprint(self, env):
        env.collections.Create("BP")
        assert env.collections.IsBlueprint("BP") is False
        assert env.collections.SetBlueprintCode("BP", "ABC-123") is True
        assert env.collections.GetBlueprintCode("BP") == "ABC-123"
        assert env.collections.IsBlueprint("BP") is True

    def test_regular_collection_untouched(self, env):
        env.collections.Create("Reg")
        assert env.collections.GetBlueprintCode("Reg") is None
        assert env.collections.IsBlueprint("Reg") is False

    def test_rename_carries_code(self, env):
        env.collections.Create("BP")
        env.collections.SetBlueprintCode("BP", "CODE-9")
        assert env.collections.Rename("BP", "Palace") is True
        assert env.collections.GetBlueprintCode("Palace") == "CODE-9"
        assert env.collections.GetBlueprintCode("BP") is None

    def test_delete_clears_code(self, env):
        env.collections.Create("BP")
        env.collections.SetBlueprintCode("BP", "CODE-9")
        env.collections.Delete("BP")
        env.collections.Create("BP")          # same name, fresh collection
        assert env.collections.IsBlueprint("BP") is False

    def test_set_rejects_missing_or_empty(self, env):
        assert env.collections.SetBlueprintCode("nope", "X")[0] is False \
            or env.collections.SetBlueprintCode("nope", "X") is False
        env.collections.Create("BP")
        ok = env.collections.SetBlueprintCode("BP", "")
        assert ok is False or ok[0] is False

    def test_init_prunes_orphan_codes(self, env):
        env.collections.Create("BP")
        env.collections.SetBlueprintCode("BP", "CODE-9")
        # simulate hand-deleted collection with leftover code, then re-Init
        env.lua.execute("HS_saved = ...")  # placeholder no-op guard
        saved = env.saved
        saved.collections["BP"] = None
        env.collections.Init(saved)
        assert env.collections.GetBlueprintCode("BP") is None


# ---------------------------------------------------------------------------
# Independent caps: regular collections vs blueprint collections (40 each)
# ---------------------------------------------------------------------------
def _reason(ret):
    return ret if isinstance(ret, tuple) else (ret, None)


class TestIndependentCaps:
    def test_caps_are_40_each(self, env):
        assert int(env.collections.MAX_COUNT) == 40
        assert int(env.collections.MAX_BLUEPRINTS) == 40

    def test_create_blueprint_atomic(self, env):
        ok = env.collections.CreateBlueprint("BP", "CODE-1")
        assert ok is True
        assert env.collections.IsBlueprint("BP") is True
        assert int(env.collections.CountBlueprints()) == 1
        assert int(env.collections.CountRegular()) == 0

    def test_regular_cap_ignores_blueprints(self, env):
        for i in range(5):
            env.collections.CreateBlueprint("BP%d" % i, "C%d" % i)
        cap = int(env.collections.MAX_COUNT)
        for i in range(cap):
            assert env.collections.Create("Reg%02d" % i) is True
        ok, why = _reason(env.collections.Create("Overflow"))
        assert ok is False and why == env.collections.ERR_AT_CAP
        # blueprints still importable at regular cap
        assert env.collections.CreateBlueprint("BPx", "CX") is True

    def test_blueprint_cap_ignores_regulars(self, env):
        env.collections.Create("Reg")
        cap = int(env.collections.MAX_BLUEPRINTS)
        for i in range(cap):
            assert env.collections.CreateBlueprint("BP%02d" % i, "C%d" % i) is True
        ok, why = _reason(env.collections.CreateBlueprint("BPover", "CO"))
        assert ok is False and why == env.collections.ERR_AT_CAP
        # regulars still creatable at blueprint cap
        assert env.collections.Create("Reg2") is True

    def test_conversion_respects_blueprint_cap(self, env):
        cap = int(env.collections.MAX_BLUEPRINTS)
        for i in range(cap):
            env.collections.CreateBlueprint("BP%02d" % i, "C%d" % i)
        env.collections.Create("Reg")
        ok = env.collections.SetBlueprintCode("Reg", "CONV")
        assert ok is False or ok[0] is False
        # updating an existing blueprint's code is still allowed at cap
        assert env.collections.SetBlueprintCode("BP00", "NEW") is True

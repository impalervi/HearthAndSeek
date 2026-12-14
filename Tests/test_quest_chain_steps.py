"""Unit tests for Core/QuestChainSteps.lua: quest-chain building and step
completion with VARIANT steps (mutually exclusive faction / race / class
versions of one quest that the pipeline folds into a single step).

C_QuestLog is stubbed; completed / in-log quests are driven from Python.
The last tests run against the real generated Data/QuestChains.lua.

Run:  pytest Tests/test_quest_chain_steps.py -q
"""
import os

import pytest

lupa = pytest.importorskip("lupa")
from lupa import LuaRuntime

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

STUBS = r"""
COMPLETED, ONQUEST = {}, {}
C_QuestLog = {
    IsQuestFlaggedCompleted = function(id) return COMPLETED[id] == true end,
    IsOnQuest = function(id) return ONQUEST[id] == true end,
    GetTitleForQuestID = function(id) return nil end,
}
"""

# Shape mirrors the generator: 10 -> {20|21} -> {30|31} -> 40 (decor).
# 21 / 30 carry giver coords, so the pipeline made them primaries.
FIXTURE = r"""
return {
    [10] = { name = "Start", prereqs = {} },
    [20] = { name = "Signal", prereqs = { 10 }, variants = { 21, 20 } },
    [21] = { name = "Signal", prereqs = { 10 }, variants = { 21, 20 },
             giverX = 43.4, giverY = 57.4, giverZone = "Twilight Highlands" },
    [30] = { name = "Four Heads", prereqs = { 21 }, variants = { 30, 31 },
             giverX = 43.4, giverY = 57.4 },
    [31] = { name = "Four Heads", prereqs = { 21 }, variants = { 30, 31 } },
    [40] = { name = "Citadel", prereqs = { 30 }, isDecorQuest = true,
             decorID = 9, seriesChain = { 30 } },
    -- decor quest anchoring its own variant group (primary = the decor quest)
    [50] = { name = "Bargain", prereqs = { 40 }, variants = { 50, 51 },
             isDecorQuest = true, decorID = 8 },
    [51] = { name = "Bargain", prereqs = { 40 }, variants = { 50, 51 } },
    -- a later decor quest whose chain passes through 50's group
    [70] = { name = "After Bargain", prereqs = { 50 }, isDecorQuest = true, decorID = 6 },
    -- decor quest whose every version is a decor quest
    [60] = { name = "Shelves", prereqs = {}, variants = { 60, 61 },
             isDecorQuest = true, decorID = 7 },
    [61] = { name = "Shelves", prereqs = {}, variants = { 60, 61 },
             isDecorQuest = true, decorID = 7 },
}
"""


def _load_steps(lua, quest_chains):
    ns = lua.table()
    ns.QuestChains = quest_chains
    with open(os.path.join(REPO, "Core", "QuestChainSteps.lua"), encoding="utf-8") as fh:
        src = fh.read()
    lua.eval("function(s,n) return assert((loadstring or load)(s,n)) end")(
        src, "@QuestChainSteps.lua")("HearthAndSeek", ns)
    return ns


@pytest.fixture
def env():
    lua = LuaRuntime(unpack_returned_tuples=True)
    lua.execute(STUBS)
    ns = _load_steps(lua, lua.execute(FIXTURE))
    steps = ns.QuestChainSteps
    g = lua.globals()

    def done(*ids):
        for i in ids:
            g.COMPLETED[i] = True

    def on_quest(*ids):
        for i in ids:
            g.ONQUEST[i] = True

    def chain(qid, fallback=None):
        c = steps.BuildChain(qid, fallback)
        return [c[i] for i in range(1, len(c) + 1)] if c else None

    return steps, done, on_quest, chain


def ids(entries):
    return [e.questID for e in entries]


def variants(entry):
    v = entry.variants
    return [v[i] for i in range(1, len(v) + 1)] if v else None


class TestBuildChain:
    def test_one_entry_per_step_primary_shown(self, env):
        _, _, _, chain = env
        c = chain(40)
        assert ids(c) == [10, 21, 30, 40]
        assert variants(c[1]) == [21, 20]
        assert variants(c[0]) is None

    def test_completed_variant_is_shown(self, env):
        _, done, _, chain = env
        done(10, 20, 31)
        assert ids(chain(40)) == [10, 20, 31, 40]

    def test_in_log_variant_beats_primary(self, env):
        _, done, on_quest, chain = env
        done(10)
        on_quest(20)
        assert ids(chain(40))[1] == 20

    def test_giver_coords_preferred_when_nothing_done(self, env):
        # 31 is listed second but has no coords; 30 (primary) has them.
        _, _, _, chain = env
        assert ids(chain(40))[2] == 30

    def test_walk_from_non_primary_variant(self, env):
        # A chain may start at any version (e.g. the catalog's quest is one).
        _, _, _, chain = env
        assert ids(chain(31)) == [10, 21, 31]

    def test_target_keeps_own_id(self, env):
        # The decor reward quest is never swapped for its variant, so the
        # "this is the reward" checks in the UI still match item.questID.
        steps, done, _, chain = env
        done(51)
        c = chain(50)
        assert c[-1].questID == 50
        assert c[-1].isDecorQuest is True

    def test_decor_quest_ignores_non_decor_variant(self, env):
        # Only quest 50 carries the decor: as the item's OWN reward quest,
        # doing version 51 must not mark the decor unlocked (the game may tie
        # the unlock to one version).
        steps, done, _, chain = env
        done(51)
        assert steps.IsStepComplete(50, True) is False
        c = chain(50)
        assert c[-1].variants is None
        assert c[-1].decorOnly is True
        assert steps.FirstIncomplete(steps.BuildChain(50)) == 10
        done(10, 21, 30, 40)
        assert steps.FirstIncomplete(steps.BuildChain(50)) == 50
        done(50)
        assert steps.IsStepComplete(50, True) is True

    def test_decor_quest_as_earlier_step_counts_any_version(self, env):
        # Regression (pre-merge review): quest 50 is also a prereq of 70; in
        # 70's chain any version of 50 completes the step.
        steps, done, _, chain = env
        done(10, 21, 30, 40, 51)
        assert steps.IsStepComplete(50) is True
        c = chain(70)
        assert [e.questID for e in c][-2:] == [51, 70]
        assert c[-2].decorOnly is None
        assert steps.FirstIncomplete(steps.BuildChain(70)) == 70

    def test_decor_quest_counts_decor_variants(self, env):
        # When every version is itself a decor quest, any one completes it.
        steps, done, _, _ = env
        done(61)
        assert steps.IsStepComplete(60, True) is True

    def test_unknown_quest_synthetic_entry(self, env):
        _, _, _, chain = env
        c = chain(999, "Mystery")
        assert ids(c) == [999]
        assert c[0].name == "Mystery"

    def test_nil_quest(self, env):
        steps, _, _, _ = env
        assert steps.BuildChain(None) is None


class TestCompletion:
    def test_any_variant_completes_step(self, env):
        steps, done, _, _ = env
        done(20)
        assert steps.IsStepComplete(21) is True
        assert steps.IsStepComplete(20) is True
        assert steps.IsStepComplete(30) is False

    def test_plain_step(self, env):
        steps, done, _, _ = env
        assert steps.IsStepComplete(10) is False
        done(10)
        assert steps.IsStepComplete(10) is True
        assert steps.IsStepComplete(None) is False

    def test_progress_counts_collapsed_steps(self, env):
        steps, done, _, _ = env
        done(10, 20)        # non-primary variant of step 2
        c = steps.BuildChain(40)
        completed, first_idx = steps.CountCompleted(c)
        assert (completed, first_idx) == (2, 3)
        assert steps.FirstIncomplete(c) == 30

    def test_chain_reaches_100_percent_via_variants(self, env):
        # Before the fix this could never finish: both 20 and 21 were steps.
        steps, done, _, _ = env
        done(10, 20, 31, 40)
        c = steps.BuildChain(40)
        assert steps.CountCompleted(c) == (4, None)
        assert steps.FirstIncomplete(c) is None
        assert len(c) == 4

    def test_first_incomplete_returns_resolved_version(self, env):
        # Navigation looks up giver data by the returned ID: it must be the
        # version the player is actually on.
        steps, done, on_quest, _ = env
        done(10)
        on_quest(20)
        assert steps.FirstIncomplete(steps.BuildChain(40)) == 20

    def test_untouched_single_step_is_first_incomplete(self, env):
        steps, _, _, _ = env
        lua_chain = steps.BuildChain(10)
        assert steps.CountCompleted(lua_chain) == (0, 1)


class TestSeriesChain:
    def test_series_resolves_variants(self, env):
        steps, done, _, _ = env
        done(31)
        c = steps.BuildSeriesChain(40)
        assert ids([c[i] for i in range(1, len(c) + 1)]) == [31, 40]
        assert steps.FirstIncomplete(c) == 40

    def test_no_series(self, env):
        steps, _, _, _ = env
        assert steps.BuildSeriesChain(10) is None


# ---------------------------------------------------------------------------
# Against the real generated data
# ---------------------------------------------------------------------------

@pytest.fixture(scope="module")
def real():
    lua = LuaRuntime(unpack_returned_tuples=True)
    lua.execute(STUBS)
    data_ns = lua.table()
    with open(os.path.join(REPO, "Data", "QuestChains.lua"), encoding="utf-8") as fh:
        src = fh.read()
    lua.eval("function(s,n) return assert((loadstring or load)(s,n)) end")(
        src, "@QuestChains.lua")("HearthAndSeek", data_ns)
    ns = _load_steps(lua, data_ns.QuestChains)
    return lua, ns.QuestChainSteps, data_ns


def test_real_twilight_highlands_chain(real):
    lua, steps, _ = real
    c = steps.BuildChain(27502)
    tail = [c[i] for i in range(len(c) - 3, len(c) + 1)]
    assert ids(tail) == [27494, 27588, 27608, 27502]
    assert sorted(variants(tail[1])) == [27498, 27588]
    assert sorted(variants(tail[2])) == [27500, 27608]


def test_real_variant_completion(real):
    lua, steps, _ = real
    g = lua.globals()
    try:
        g.COMPLETED[27498] = True   # did the giver-less version
        assert steps.IsStepComplete(27588) is True
        c = steps.BuildChain(27502)
        assert c[len(c) - 2].questID == 27498
    finally:
        g.COMPLETED[27498] = None


def test_real_decor_chains_have_no_same_name_neighbours(real):
    # Walking any decor chain must never show the same quest name twice in a
    # row, except the one genuinely sequential pair kept on purpose.
    _, steps, data_ns = real
    allowed = {(749, 751)}
    bad = []
    for qid in data_ns.DecorQuestIDs.keys():
        c = steps.BuildChain(qid)
        es = [c[i] for i in range(1, len(c) + 1)]
        for a, b in zip(es, es[1:]):
            if a.name == b.name and (a.questID, b.questID) not in allowed:
                bad.append((qid, a.questID, b.questID, a.name))
    assert bad == []

"""Tests for output_quest_chains_lua.py -- folding same-name variant quests
(faction / race / class / breadcrumb versions) into single chain steps."""

import copy
import json
from pathlib import Path

import pytest

from output_quest_chains_lua import (
    SEQUENTIAL_SAME_NAME_LINKS,
    build_successors,
    collapse_variant_steps,
    find_variant_groups,
    serialize_quest_entry,
)

DATA_DIR = Path(__file__).resolve().parent.parent / "data"


def q(name, prereqs=(), **extra):
    return {"name": name, "prereqs": list(prereqs), **extra}


def giver(x=50.0, y=50.0, npc=1):
    return {"npcId": npc, "npcName": "NPC", "x": x, "y": y, "zoneName": "Zone"}


def walk(quests, qid):
    """Follow prereqs[0] back to the root, like the addon does."""
    out, seen = [], set()
    while qid is not None and str(qid) in quests and qid not in seen:
        seen.add(qid)
        out.insert(0, qid)
        pre = quests[str(qid)]["prereqs"]
        qid = pre[0] if pre else None
    return out


@pytest.fixture
def twilight():
    """27494 -> 27498 -> 27588 -> 27500 -> 27608 -> 27502 (real shape)."""
    quests = {
        "27494": q("Move the Mountain"),
        "27498": q("Signal the Attack", [27494], storyline_name="Twilight Highlands"),
        "27588": q("Signal the Attack", [27498]),
        "27500": q("Four Heads are Better than None", [27588]),
        "27608": q("Four Heads are Better than None", [27500]),
        "27502": q("Up to the Citadel", [27608], series_chain=[27608], is_decor_quest=True),
    }
    givers = {"27588": giver(), "27608": giver(), "27494": giver(), "27502": giver()}
    return quests, givers


class TestFindVariantGroups:
    def test_primary_is_the_variant_with_giver(self, twilight):
        quests, givers = twilight
        groups = find_variant_groups(quests, givers, protected_ids={27502})
        assert groups == [[27588, 27498], [27608, 27500]]

    def test_long_linear_run_is_one_group(self):
        # "Safety in Numbers": 8 class versions chained one after another.
        ids = [14291, 14290, 14288, 14289, 14285, 14287, 14286, 75189]
        quests = {"75190": q("Before")}
        prev = 75190
        for i in ids:
            quests[str(i)] = q("Safety in Numbers", [prev])
            prev = i
        quests["14321"] = q("After", [75189])
        givers = {str(i): giver() for i in ids}
        groups = find_variant_groups(quests, givers)
        assert len(groups) == 1
        # all have givers -> earliest in the run wins
        assert groups[0][0] == 14291
        assert sorted(groups[0]) == sorted(ids)

    def test_sequential_allowlist_is_respected(self):
        quests = {
            "20441": q("Before"),
            "749": q("The Ravaged Caravan", [20441]),
            "751": q("The Ravaged Caravan", [749]),
        }
        assert (749, 751) in SEQUENTIAL_SAME_NAME_LINKS
        assert find_variant_groups(quests) == []

    def test_series_adjacency_means_sequential(self):
        quests = {
            "1": q("Part"),
            "2": q("Part", [1]),
            "3": q("Reward", [2], series_chain=[1, 2]),
        }
        assert find_variant_groups(quests) == []

    def test_different_names_not_grouped(self, twilight):
        quests, givers = twilight
        groups = find_variant_groups(quests, givers)
        assert all(27494 not in g and 27502 not in g for g in groups)

    def test_placeholder_and_skipped_names_not_grouped(self):
        quests = {
            "1": q("Quest #1"),
            "2": q("Quest #1", [1]),
            "3": q("Decor Treasure Hunt"),
            "4": q("Decor Treasure Hunt", [3]),
        }
        assert find_variant_groups(quests) == []

    def test_name_match_ignores_case_and_spacing(self):
        quests = {"1": q("Join the  Battle!"), "2": q("join the battle!", [1])}
        assert len(find_variant_groups(quests)) == 1

    def test_decor_quest_anchors_group(self):
        # "The Bargain is Struck": decor quest 47432, variant 48897 has a
        # giver too -- the decor quest stays primary (catalog points at it).
        quests = {
            "47440": q("Before"),
            "47432": q("The Bargain is Struck", [47440]),
            "48897": q("The Bargain is Struck", [47432]),
        }
        givers = {"47432": giver(), "48897": giver()}
        groups = find_variant_groups(quests, givers, protected_ids={47432})
        assert groups == [[47432, 48897]]

    def test_two_decor_quests_never_merged(self):
        quests = {"1": q("Same"), "2": q("Same", [1])}
        assert find_variant_groups(quests, protected_ids={1, 2}) == []


class TestCollapse:
    def test_twilight_highlands_chain(self, twilight):
        quests, givers = twilight
        out, groups = collapse_variant_steps(quests, givers, protected_ids={27502})
        assert walk(out, 27502) == [27494, 27588, 27608, 27502]
        # every version walks back to the same previous step
        assert out["27498"]["prereqs"] == out["27588"]["prereqs"] == [27494]
        assert out["27500"]["prereqs"] == out["27608"]["prereqs"] == [27588]
        assert out["27498"]["variants"] == out["27588"]["variants"] == [27588, 27498]
        assert out["27500"]["variants"] == [27608, 27500]
        assert "variants" not in out["27502"]
        assert out["27502"]["series_chain"] == [27608]

    def test_no_quest_dropped_and_input_untouched(self, twilight):
        quests, givers = twilight
        before = copy.deepcopy(quests)
        out, _ = collapse_variant_steps(quests, givers)
        assert quests == before
        assert set(out) == set(quests)

    def test_successor_reference_mapped_to_primary(self):
        # Successor points at the NON-primary version; it must be redirected.
        quests = {
            "1": q("Root"),
            "2": q("V", [1]),
            "3": q("V", [2]),
            "4": q("Next", [2]),
        }
        out, groups = collapse_variant_steps(quests, {"2": giver()})
        assert groups == [[2, 3]]
        assert out["4"]["prereqs"] == [2]
        out, groups = collapse_variant_steps(quests, {"3": giver()})
        assert groups == [[3, 2]]
        assert out["4"]["prereqs"] == [3]

    def test_series_chain_remapped_and_deduped(self):
        quests = {
            "1": q("V"),
            "2": q("V", [1]),
            "9": q("Reward", [2], series_chain=[1, 2]),
        }
        # (1, 2) are adjacent in the series -> sequential, no collapse.
        out, groups = collapse_variant_steps(quests)
        assert groups == [] and out["9"]["series_chain"] == [1, 2]

        quests["9"]["series_chain"] = [2]
        out, groups = collapse_variant_steps(quests, {"1": giver()})
        assert groups == [[1, 2]]
        assert out["9"]["series_chain"] == [1]

    def test_contraction_that_would_cycle_is_skipped(self):
        # A1 -> X -> A2 and A1 -> A2: folding A1/A2 would make A <-> X.
        quests = {
            "1": q("A"),
            "5": q("X", [1]),
            "2": q("A", [5, 1]),
        }
        out, groups = collapse_variant_steps(quests)
        assert groups == []
        assert out["2"]["prereqs"] == [5, 1]
        assert "variants" not in out["2"]

    def test_external_prereqs_merged_in_run_order(self):
        quests = {
            "10": q("Root A"),
            "11": q("Root B"),
            "1": q("V", [10]),
            "2": q("V", [1, 11]),
        }
        out, _ = collapse_variant_steps(quests)
        assert out["1"]["prereqs"] == out["2"]["prereqs"] == [10, 11]

    def test_chained_groups_link_primary_to_primary(self):
        # "Beating Them Back!" run feeding a "Lions for Lambs" run.
        quests = {
            "28767": q("Beating Them Back!"),
            "28757": q("Beating Them Back!", [28767]),
            "28759": q("Lions for Lambs", [28757]),
            "28769": q("Lions for Lambs", [28759]),
            "28780": q("Join the Battle!", [28769]),
        }
        givers = {k: giver() for k in quests}
        out, groups = collapse_variant_steps(quests, givers)
        assert walk(out, 28780) == [28767, 28759, 28780]


class TestSuccessorsAndLua:
    def test_successors_list_one_entry_per_step(self, twilight):
        quests, givers = twilight
        out, _ = collapse_variant_steps(quests, givers)
        succ = build_successors(out)
        assert succ[27494] == [27588]
        assert succ[27588] == [27608]
        assert succ[27608] == [27502]
        assert 27498 not in succ and 27500 not in succ
        for k, vals in succ.items():
            assert str(k) in out and all(str(v) in out for v in vals)

    def test_successors_skip_names(self):
        quests = {"1": q("Root"), "2": q("Decor Treasure Hunt", [1])}
        assert build_successors(quests) == {}

    def test_variants_serialized(self):
        lua = serialize_quest_entry(
            27498, q("Signal the Attack", [27494], variants=[27588, 27498]))
        assert "        variants = { 27588, 27498 }," in lua
        assert "variants" not in serialize_quest_entry(1, q("Plain"))


@pytest.mark.skipif(not (DATA_DIR / "quest_chains.json").exists(),
                    reason="quest_chains.json not present")
def test_real_data_has_no_same_name_links_left():
    with open(DATA_DIR / "quest_chains.json", encoding="utf-8") as f:
        quests = json.load(f)["quests"]
    givers = {}
    if (DATA_DIR / "quest_givers.json").exists():
        with open(DATA_DIR / "quest_givers.json", encoding="utf-8") as f:
            givers = json.load(f).get("quest_givers", {})
    decor = {int(k) for k, v in quests.items() if v.get("is_decor_quest")}
    out, groups = collapse_variant_steps(quests, givers, protected_ids=decor)
    left = [
        (p, int(k)) for k, v in out.items() for p in v["prereqs"]
        if str(p) in out and out[str(p)]["name"] == v["name"]
        and v["name"] != "Decor Treasure Hunt"
    ]
    assert set(left) <= SEQUENTIAL_SAME_NAME_LINKS
    if "27502" in out:
        assert walk(out, 27502)[-4:] == [27494, 27588, 27608, 27502]

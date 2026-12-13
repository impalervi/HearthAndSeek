"""
output_quest_chains_lua.py - Convert quest_chains.json into a Lua data file
for the HearthAndSeek WoW addon.

Reads from data/quest_chains.json and outputs to ../../Data/QuestChains.lua
(relative to this script's location, which resolves to HearthAndSeek/Data/QuestChains.lua).

The output Lua table is structured so the addon can:
  1. Look up the full prerequisite chain for any decor reward quest
  2. Walk the chain backwards to find the first incomplete quest
  3. Display the chain visually in the UI

Variant steps: Wowhead storylines list mutually exclusive versions of a quest
(per faction / race / class / breadcrumb) back to back under the same name,
and the enrich stage chains them as consecutive prereqs -- steps a player can
never all complete. collapse_variant_steps() folds each such same-name run
into ONE step: every member gets `variants = { primary, ... }` (primary
first), all members share the run's external prereqs, and every reference to
a member from outside the run points at the primary. No quest is dropped, so
each variant stays resolvable by ID. The JSON is not modified.

Output: HearthAndSeek/Data/QuestChains.lua
"""

import json
import logging
import sys
from pathlib import Path

from output_lua import lua_string, lua_number

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

SCRIPT_DIR = Path(__file__).resolve().parent
QUEST_CHAINS_JSON = SCRIPT_DIR / "data" / "quest_chains.json"
QUEST_GIVERS_JSON = SCRIPT_DIR / "data" / "quest_givers.json"
ENRICHED_CATALOG_JSON = SCRIPT_DIR / "data" / "enriched_catalog.json"
FACTION_QUEST_OVERRIDES_JSON = SCRIPT_DIR / "data" / "faction_quest_overrides.json"
LUA_OUTPUT = SCRIPT_DIR.parent.parent / "Data" / "QuestChains.lua"

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
)
logger = logging.getLogger("output_quest_chains_lua")

# Quest names to skip (random dailies with no useful chain info)
SKIP_QUEST_NAMES = {"Decor Treasure Hunt"}

# Same-name prereq links that are genuinely sequential (quest B can only be
# picked up after finishing quest A), so they must NOT be folded into one
# variant step. (prereq, quest) pairs.
#   749 -> 751 "The Ravaged Caravan" (Mulgore): 749 sends you to the caravan;
#       751 starts from the Sealed Supply Crate found there and is turned in
#       back at Morin Cloudstalker.
SEQUENTIAL_SAME_NAME_LINKS: frozenset[tuple[int, int]] = frozenset({
    (749, 751),
})


# ---------------------------------------------------------------------------
# Lua serialization helpers
# ---------------------------------------------------------------------------

def lua_int_list(ids: list[int]) -> str:
    """Serialize a list of integers as a Lua inline table."""
    if not ids:
        return "{}"
    parts = [str(i) for i in ids]
    return f"{{ {', '.join(parts)} }}"


# ---------------------------------------------------------------------------
# Variant-step collapsing
# ---------------------------------------------------------------------------

def _norm_name(name: str | None) -> str | None:
    """Comparable quest name, or None for missing/placeholder names."""
    if not name or name.startswith("Quest #"):
        return None
    return " ".join(name.split()).casefold()


def _giver_rank(giver: dict | None) -> int:
    """0 = giver with coords, 1 = giver NPC only, 2 = no giver data."""
    if not giver:
        return 2
    if giver.get("x") is not None and giver.get("y") is not None:
        return 0
    return 1 if giver.get("npcId") else 2


def _series_links(quests: dict[str, dict]) -> set[tuple[int, int]]:
    """Consecutive (prev, next) pairs from every Wowhead series chain.

    A series is Wowhead's real required order, so two same-named quests that
    sit next to each other in one are sequential, not variants.
    """
    links: set[tuple[int, int]] = set()
    for qid_str, q in quests.items():
        series = list(q.get("series_chain") or []) + [int(qid_str)]
        links.update(zip(series, series[1:]))
    return links


def _internal_depths(group: set[int], quests: dict[str, dict]) -> dict[int, int]:
    """Position of each member along the group's own prereq links (0 = root)."""
    depth: dict[int, int] = {}

    def walk(qid: int, stack: frozenset[int]) -> int:
        if qid in depth:
            return depth[qid]
        inner = [p for p in quests[str(qid)].get("prereqs", [])
                 if p in group and p not in stack]
        d = 1 + max((walk(p, stack | {qid}) for p in inner), default=-1)
        depth[qid] = d
        return d

    for qid in group:
        walk(qid, frozenset())
    return depth


def find_variant_groups(
    quests: dict[str, dict],
    quest_givers: dict[str, dict] | None = None,
    protected_ids: set[int] | frozenset[int] = frozenset(),
    sequential_links: frozenset[tuple[int, int]] | set[tuple[int, int]] = SEQUENTIAL_SAME_NAME_LINKS,
    skip_names: set[str] | frozenset[str] = frozenset(SKIP_QUEST_NAMES),
) -> list[list[int]]:
    """Find runs of same-named quests chained as prereqs of each other.

    Returns one list per group, primary first, then the other variants by
    quest ID. A group is a connected set of quests linked by prereq edges
    whose endpoints share a name. Links listed in `sequential_links`, or
    consecutive in a Wowhead series chain, are genuine sequences and never
    join a group.

    Primary = the variant the addon shows and navigates to by default:
    a protected (decor reward) quest first, since the catalog points at it;
    then giver coords, giver NPC, presence in a series chain, a storyline
    name, earliest position in the run, lowest quest ID.

    A group holding two protected quests is left alone (two decor rewards
    are never one step) and logged.
    """
    quest_givers = quest_givers or {}
    blocked = set(sequential_links) | _series_links(quests)
    in_series = {sid for q in quests.values() for sid in (q.get("series_chain") or [])}

    parent: dict[int, int] = {}

    def find(x: int) -> int:
        while parent.get(x, x) != x:
            parent[x] = parent.get(parent[x], parent[x])
            x = parent[x]
        return x

    for qid_str, q in quests.items():
        qid = int(qid_str)
        name = _norm_name(q.get("name"))
        if not name or q.get("name") in skip_names:
            continue
        for p in q.get("prereqs", []):
            pq = quests.get(str(p))
            if p == qid or not pq or pq.get("name") in skip_names:
                continue
            if _norm_name(pq.get("name")) != name or (p, qid) in blocked:
                continue
            parent.setdefault(p, p)
            parent.setdefault(qid, qid)
            ra, rb = find(p), find(qid)
            if ra != rb:
                parent[max(ra, rb)] = min(ra, rb)

    members: dict[int, set[int]] = {}
    for qid in list(parent):
        members.setdefault(find(qid), set()).add(qid)

    groups: list[list[int]] = []
    for root in sorted(members):
        group = members[root]
        if len(group) < 2:
            continue
        guarded = sorted(group & set(protected_ids))
        if len(guarded) > 1:
            logger.warning(
                "Not collapsing same-name run %s (%s): holds %d decor quests %s",
                sorted(group), quests[str(root)].get("name"), len(guarded), guarded,
            )
            continue
        depth = _internal_depths(group, quests)

        def rank(qid: int) -> tuple:
            q = quests[str(qid)]
            return (
                0 if qid in protected_ids else 1,
                _giver_rank(quest_givers.get(str(qid))),
                0 if qid in in_series else 1,
                0 if q.get("storyline_name") else 1,
                depth[qid],
                qid,
            )

        primary = min(group, key=rank)
        groups.append([primary] + sorted(group - {primary}))
    return groups


def _cyclic_nodes(quests: dict[str, dict]) -> set[int]:
    """Quest IDs on (or wedged between) prereq cycles.

    Peels the prereq graph from both ends (Kahn's algorithm forwards and
    backwards); whatever survives both peels lies on a cycle.
    """
    nodes = {int(k) for k in quests}
    preds = {n: {p for p in quests[str(n)].get("prereqs", []) if p in nodes and p != n}
             for n in nodes}
    self_loops = {n for n in nodes if n in quests[str(n)].get("prereqs", [])}
    succs: dict[int, set[int]] = {n: set() for n in nodes}
    for n, ps in preds.items():
        for p in ps:
            succs[p].add(n)

    def peel(inbound: dict[int, set[int]], outbound: dict[int, set[int]], alive: set[int]) -> set[int]:
        remaining = {n: len(inbound[n] & alive) for n in alive}
        queue = [n for n, c in remaining.items() if c == 0]
        alive = set(alive)
        while queue:
            n = queue.pop()
            alive.discard(n)
            for m in outbound[n]:
                if m in alive:
                    remaining[m] -= 1
                    if remaining[m] == 0:
                        queue.append(m)
        return alive

    alive = peel(preds, succs, nodes)
    alive = peel(succs, preds, alive)
    return alive | self_loops


def _apply_variant_groups(
    quests: dict[str, dict], groups: list[list[int]],
) -> dict[str, dict]:
    """Rewrite prereqs / series chains so each group acts as one step."""
    canon = {m: g[0] for g in groups for m in g}
    out = {k: dict(v) for k, v in quests.items()}

    def dedup(ids) -> list[int]:
        seen: list[int] = []
        for i in ids:
            if i not in seen:
                seen.append(i)
        return seen

    for k, q in out.items():
        qid = int(k)
        if qid not in canon:
            if any(p in canon for p in q.get("prereqs", [])):
                q["prereqs"] = dedup(canon.get(p, p) for p in q["prereqs"])
        if q.get("series_chain"):
            own = canon.get(qid, qid)
            q["series_chain"] = [s for s in dedup(canon.get(s, s) for s in q["series_chain"])
                                 if s != own]

    for g in groups:
        gset = set(g)
        depth = _internal_depths(gset, quests)
        external = dedup(
            canon.get(p, p)
            for m in sorted(g, key=lambda m: (depth[m], m))
            for p in quests[str(m)].get("prereqs", [])
            if p not in gset
        )
        for m in g:
            entry = out[str(m)]
            entry["prereqs"] = list(external)
            entry["variants"] = list(g)
    return out


def collapse_variant_steps(
    quests: dict[str, dict],
    quest_givers: dict[str, dict] | None = None,
    protected_ids: set[int] | frozenset[int] = frozenset(),
    sequential_links: frozenset[tuple[int, int]] | set[tuple[int, int]] = SEQUENTIAL_SAME_NAME_LINKS,
    skip_names: set[str] | frozenset[str] = frozenset(SKIP_QUEST_NAMES),
) -> tuple[dict[str, dict], list[list[int]]]:
    """Fold same-name variant runs into single chain steps.

    Returns (new_quests, groups). `new_quests` is a copy of `quests` (keyed by
    quest-ID string, input untouched) where:
      * every member of a group carries `variants` = the group, primary first,
        and `prereqs` = the run's external prereqs (so walking back from ANY
        variant lands on the same previous step);
      * every other quest's prereqs / series_chain point at the primary
        instead of a member, deduplicated.
    A group whose contraction would create a prereq cycle (another quest sits
    between two of its members) is left uncollapsed and logged.
    """
    groups = find_variant_groups(
        quests, quest_givers, protected_ids, sequential_links, skip_names)
    cyclic_before = _cyclic_nodes(quests)
    while True:
        out = _apply_variant_groups(quests, groups)
        new_cycles = _cyclic_nodes(out) - cyclic_before
        if not new_cycles:
            return out, groups
        bad = [g for g in groups if g[0] in new_cycles]
        if not bad:
            logger.warning("Variant collapse left prereq cycles through %s", sorted(new_cycles))
            return out, groups
        for g in bad:
            logger.warning(
                "Not collapsing same-name run %s (%s): would create a prereq cycle",
                g, quests[str(g[0])].get("name"),
            )
        groups = [g for g in groups if g not in bad]


def serialize_quest_entry(
    quest_id: int,
    quest_data: dict,
    giver_data: dict | None = None,
    decor_id: int | None = None,
    indent: str = "    ",
) -> str:
    """Serialize a single quest chain entry to a Lua table literal."""
    name = quest_data.get("name") or f"Quest #{quest_id}"
    prereqs = quest_data.get("prereqs", [])
    # Use quest_to_decor lookup as the authoritative source for decor status.
    # quest_data["is_decor_quest"] from quest_chains.json may be stale for
    # vendor-unlock items that were demoted from Quest to Vendor source.
    is_decor = decor_id is not None

    lines = [f"{indent}[{quest_id}] = {{"]
    lines.append(f"{indent}    name = {lua_string(name)},")
    lines.append(f"{indent}    prereqs = {lua_int_list(prereqs)},")

    # Mutually exclusive versions of this chain step (primary first); the
    # step counts as done when ANY of them is completed.
    variants = quest_data.get("variants")
    if variants:
        lines.append(f"{indent}    variants = {lua_int_list(variants)},")

    # Only mark decor quests explicitly (saves space: most entries are prereqs)
    if is_decor:
        lines.append(f"{indent}    isDecorQuest = true,")
        if decor_id is not None:
            lines.append(f"{indent}    decorID = {decor_id},")

    # Include storyline name if available (useful for UI grouping)
    storyline = quest_data.get("storyline_name")
    if storyline:
        lines.append(f"{indent}    storyline = {lua_string(storyline)},")

    # Series chain: short alternative prereq path (series vs full storyline)
    series_chain = quest_data.get("series_chain")
    if series_chain:
        lines.append(f"{indent}    seriesChain = {lua_int_list(series_chain)},")

    # Quest-giver NPC data (from enrich_quest_givers.py)
    if giver_data and (giver_data.get("npcId") or giver_data.get("x") is not None):
        lines.append(f"{indent}    giverName = {lua_string(giver_data.get('npcName'))},")
        if giver_data.get("npcId"):
            lines.append(f"{indent}    giverID = {lua_number(giver_data.get('npcId'))},")
        if giver_data.get("x") is not None and giver_data.get("y") is not None:
            lines.append(f"{indent}    giverX = {lua_number(giver_data['x'])},")
            lines.append(f"{indent}    giverY = {lua_number(giver_data['y'])},")
        zone_name = giver_data.get("zoneName")
        if zone_name:
            lines.append(f"{indent}    giverZone = {lua_string(zone_name)},")

    lines.append(f"{indent}}},")
    return "\n".join(lines)


def build_successors(
    quests: dict[str, dict],
    skip_names: set[str] | frozenset[str] = frozenset(SKIP_QUEST_NAMES),
) -> dict[int, list[int]]:
    """Reverse prereq lookup: questID -> sorted quests that require it.

    Variant members all share their step's prereqs, so each successor is
    reported as its step's primary (variants[1]) -- one step, one entry.
    """
    successors: dict[int, set[int]] = {}
    for quest_id_str, quest_data in quests.items():
        if quest_data.get("name") in skip_names:
            continue
        step_id = (quest_data.get("variants") or [int(quest_id_str)])[0]
        for prereq_id in quest_data.get("prereqs", []):
            successors.setdefault(prereq_id, set()).add(step_id)
    return {k: sorted(v) for k, v in successors.items()}


# ---------------------------------------------------------------------------
# Main generation
# ---------------------------------------------------------------------------

def main() -> None:
    if not QUEST_CHAINS_JSON.exists():
        logger.error("Quest chains file not found: %s", QUEST_CHAINS_JSON)
        logger.error("Run enrich_quest_chains.py first.")
        sys.exit(1)

    with open(QUEST_CHAINS_JSON, "r", encoding="utf-8") as f:
        data = json.load(f)

    quests = data.get("quests", {})
    metadata = data.get("metadata", {})

    # Load quest-giver data (optional — may not exist yet)
    quest_givers: dict[str, dict] = {}
    if QUEST_GIVERS_JSON.exists():
        with open(QUEST_GIVERS_JSON, "r", encoding="utf-8") as f:
            givers_data = json.load(f)
        quest_givers = givers_data.get("quest_givers", {})
        giver_meta = givers_data.get("metadata", {})
        logger.info(
            "Loaded quest-giver data: %d with coords, %d NPC-only",
            giver_meta.get("with_coordinates", 0),
            giver_meta.get("with_npc_only", 0),
        )
    else:
        logger.warning("Quest givers file not found: %s (skipping giver data)", QUEST_GIVERS_JSON)

    logger.info(
        "Loaded %d quests (%d decor, %d prereqs)",
        metadata.get("total_quests", len(quests)),
        metadata.get("decor_quests", 0),
        metadata.get("prereq_quests", 0),
    )

    # Build questID → decorID reverse lookup from the enriched catalog
    quest_to_decor: dict[int, int] = {}
    if ENRICHED_CATALOG_JSON.exists():
        with open(ENRICHED_CATALOG_JSON, "r", encoding="utf-8") as f:
            catalog = json.load(f)
        for item in catalog:
            qid = item.get("questID")
            did = item.get("decorID")
            if qid and did:
                quest_to_decor[qid] = did
        logger.info("Built questID -> decorID lookup: %d entries", len(quest_to_decor))

        # Remove vendor-unlock quest items from quest_to_decor — these items
        # have "Complete the quest X" in their Wowhead tooltip but NO
        # "Reward From" section.  The quest unlocks the vendor, not rewards
        # the item.  (Same set as VENDOR_UNLOCK_QUEST_ITEMS in
        # output_catalog_lua.py.)
        # NOTE: 2466 (Gnomish Sprocket Table) excluded — handled by faction_quest_overrides
        VENDOR_UNLOCK_QUEST_ITEMS: set[int] = {
            1277, 1883, 9054, 9186, 11905,
        }
        # Build reverse lookup: questID -> all decorIDs that use it
        qid_to_all_decors: dict[int, list[int]] = {}
        for item in catalog:
            qid = item.get("questID")
            did = item.get("decorID")
            if qid and did:
                qid_to_all_decors.setdefault(qid, []).append(did)
        # Remove or replace entries where the mapped decorID is a vendor-unlock
        removed = 0
        for qid, did in list(quest_to_decor.items()):
            if did not in VENDOR_UNLOCK_QUEST_ITEMS:
                continue
            # Check if another non-demoted item shares this questID
            alternatives = [d for d in qid_to_all_decors.get(qid, [])
                            if d not in VENDOR_UNLOCK_QUEST_ITEMS]
            if alternatives:
                quest_to_decor[qid] = alternatives[0]
            else:
                del quest_to_decor[qid]
                removed += 1
        if removed:
            logger.info("Removed %d vendor-unlock quest entries from quest_to_decor", removed)
    else:
        logger.warning("Enriched catalog not found: %s (skipping decorID lookup)", ENRICHED_CATALOG_JSON)

    # Add faction quest override entries to quest_to_decor
    if FACTION_QUEST_OVERRIDES_JSON.exists():
        with open(FACTION_QUEST_OVERRIDES_JSON, "r", encoding="utf-8") as f:
            faction_overrides = json.load(f)
        added = 0
        for entry in faction_overrides.values():
            did = entry.get("decorID")
            if not did:
                continue
            for faction in ("Alliance", "Horde"):
                if faction in entry and entry[faction].get("questID"):
                    qid = entry[faction]["questID"]
                    if qid not in quest_to_decor:
                        quest_to_decor[qid] = did
                        added += 1
        if added:
            logger.info("Added %d faction quest override entries to questID -> decorID lookup", added)

    # Fold mutually exclusive same-name variants into single chain steps.
    # Decor reward quests are protected: one may anchor a group (as its
    # primary), but two are never merged.
    quests, variant_groups = collapse_variant_steps(
        quests, quest_givers, protected_ids=set(quest_to_decor))
    variant_quests = sum(len(g) for g in variant_groups)
    logger.info(
        "Collapsed %d same-name variant runs (%d quests) into single steps",
        len(variant_groups), variant_quests,
    )

    # Build Lua output
    lines: list[str] = []

    # Header
    lines.append("-- Auto-generated by output_quest_chains_lua.py. DO NOT EDIT MANUALLY.")
    lines.append(f"-- Quest chain data: {len(quests)} quests")
    lines.append(f"-- Decor reward quests: {metadata.get('decor_quests', '?')}")
    lines.append(f"-- Prerequisite quests: {metadata.get('prereq_quests', '?')}")
    lines.append(f"-- Quests with giver coords: {len([g for g in quest_givers.values() if g.get('x') is not None])}")
    lines.append(f"-- Variant steps: {len(variant_groups)} ({variant_quests} quests)")
    lines.append("local _, NS = ...")
    lines.append("")
    lines.append("NS.QuestChains = {")

    skipped_count = 0

    # Sort by quest ID for deterministic output
    givers_used = 0
    for quest_id_str in sorted(quests.keys(), key=lambda x: int(x)):
        quest_data = quests[quest_id_str]
        quest_id = int(quest_id_str)
        if quest_data.get("name") in SKIP_QUEST_NAMES:
            skipped_count += 1
            continue
        giver = quest_givers.get(quest_id_str)
        if giver and (giver.get("npcId") or giver.get("x") is not None):
            givers_used += 1
        decor_id = quest_to_decor.get(quest_id)
        lines.append(serialize_quest_entry(quest_id, quest_data, giver, decor_id))

    lines.append("}")
    lines.append("")

    # Also generate a reverse lookup: quest_id -> list of quest IDs that require it.
    # This lets the addon quickly answer "what quests does completing X unlock?"
    successors = build_successors(quests)

    if successors:
        lines.append("-- Reverse lookup: questID -> quests that require it as a prerequisite")
        lines.append("NS.QuestSuccessors = {")
        for prereq_id in sorted(successors.keys()):
            succ_list = successors[prereq_id]
            lines.append(f"    [{prereq_id}] = {lua_int_list(succ_list)},")
        lines.append("}")
        lines.append("")

    # Generate the list of decor quest IDs for quick lookup.
    # Only use quest_to_decor as authoritative source (not is_decor_quest from
    # quest_chains.json, which may be stale for vendor-unlock demoted items).
    decor_quest_ids = sorted(
        qid for qid in quest_to_decor
        if str(qid) in quests
        and quests[str(qid)].get("name") not in SKIP_QUEST_NAMES
    )
    if decor_quest_ids:
        lines.append("-- Decor reward quest IDs (for quick membership test)")
        lines.append("NS.DecorQuestIDs = {")
        # Output as a set-like table: [questID] = true
        for qid in decor_quest_ids:
            lines.append(f"    [{qid}] = true,")
        lines.append("}")
        lines.append("")

    lua_content = "\n".join(lines)

    # Write output
    LUA_OUTPUT.parent.mkdir(parents=True, exist_ok=True)
    with open(LUA_OUTPUT, "w", encoding="utf-8", newline="\n") as f:
        f.write(lua_content)

    logger.info("Generated: %s", LUA_OUTPUT)
    logger.info("  Total quest entries:  %d", len(quests))
    logger.info("  Skipped (Treasure Hunt): %d", skipped_count)
    logger.info("  With giver data:      %d", givers_used)
    logger.info("  Successor mappings:   %d", len(successors))
    logger.info("  Decor quest IDs:      %d", len(decor_quest_ids))


if __name__ == "__main__":
    main()

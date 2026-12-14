#!/usr/bin/env python3
"""
parse_entrance_dump.py
Reads HearthAndSeekDB.entranceDump (from `/hseek dump entrances` in-game,
DEV_MODE) out of WoW SavedVariables and writes data/dungeon_entrances_dump.json.

Each entry is one entrance pin the game draws on a map:
    {name, journalInstanceID, mapID, mapName, mapType, x, y}
output_catalog_lua.py uses it to fill DungeonEntrances for instances that the
curated DUNGEON_ENTRANCES table doesn't cover.

Usage:
    python parse_entrance_dump.py                    # auto-discover SavedVariables
    python parse_entrance_dump.py -i path/to/file    # specific SavedVariables file
"""

import argparse
import json
import sys
from pathlib import Path

from parse_catalog_dump import find_saved_vars_file, parse_lua_saved_vars

SCRIPT_DIR = Path(__file__).resolve().parent
OUTPUT_FILE = SCRIPT_DIR / "data" / "dungeon_entrances_dump.json"


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Parse HearthAndSeekDB.entranceDump from WoW SavedVariables into JSON.",
    )
    parser.add_argument("--input", "-i", default=None,
                        help="Path to a HearthAndSeek.lua SavedVariables file.")
    parser.add_argument("--output", "-o", default=None,
                        help=f"Output JSON path (default: {OUTPUT_FILE}).")
    return parser.parse_args()


def normalize_entries(raw) -> list[dict]:
    """Lua array (dict with numeric keys, or list) -> sorted, de-duplicated
    list of entrance dicts."""
    if isinstance(raw, dict):
        raw = [raw[k] for k in sorted(raw, key=lambda k: int(k) if str(k).isdigit() else 0)]
    entries: dict[tuple, dict] = {}
    for r in raw or []:
        if not isinstance(r, dict) or not r.get("name"):
            continue
        e = {
            "name": r["name"],
            "journalInstanceID": int(r.get("journalInstanceID") or 0),
            "mapID": int(r.get("mapID") or 0),
            "mapName": r.get("mapName", ""),
            "mapType": int(r.get("mapType", -1)),
            "x": round(float(r.get("x", 0)), 1),
            "y": round(float(r.get("y", 0)), 1),
        }
        entries[(e["name"], e["mapID"], e["x"], e["y"])] = e
    return sorted(entries.values(), key=lambda e: (e["name"].lower(), e["mapID"]))


def main() -> None:
    args = parse_args()
    output_file = Path(args.output) if args.output else OUTPUT_FILE

    sv_path = find_saved_vars_file(args.input)
    print(f"Reading: {sv_path}")
    data = parse_lua_saved_vars(sv_path.read_text(encoding="utf-8", errors="replace"))
    db = data.get("HearthAndSeekDB")
    if not isinstance(db, dict):
        print("ERROR: HearthAndSeekDB not found in SavedVariables.")
        sys.exit(1)
    raw = db.get("entranceDump")
    if not raw:
        print("ERROR: HearthAndSeekDB.entranceDump is empty or missing.")
        print("Run /hseek dump entrances in-game (DEV_MODE), then /reload to save.")
        sys.exit(1)

    entries = normalize_entries(raw)
    output_file.parent.mkdir(parents=True, exist_ok=True)
    with open(output_file, "w", encoding="utf-8") as f:
        json.dump(entries, f, indent=1, ensure_ascii=False)
    print(f"Wrote {len(entries)} entrance pins "
          f"({len({e['name'] for e in entries})} instances) to {output_file}")


if __name__ == "__main__":
    main()

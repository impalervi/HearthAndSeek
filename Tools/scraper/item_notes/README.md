# item_notes

Persistent, human-readable notes about specific decor items that the
**item-scan workflow reads after every scan** (see the `scan-decor` skill).

Each note is a Markdown file with a small YAML frontmatter block. The
prose is for humans (and the agent running a scan); the frontmatter is
machine-read by `parse_catalog_dump.py` to take an action automatically.

## Why this exists

Some items the in-game catalog reports cannot (or should not) be shipped
in our addon — e.g. items whose 3D models don't exist in our game region,
promo placeholders, or anything that needs manual verification before it
reaches users. Without a durable record, every weekly `/hs dump new` would
re-surface them and we'd re-investigate from scratch. A note here is the
permanent memory.

## Frontmatter schema

```yaml
---
title: short human title
date: YYYY-MM-DD            # when the note was created
status: open | resolved    # open = still applies; resolved = handled, kept for history
action: exclude | review   # exclude = drop these decorIDs from the catalog at parse time
                           # review  = keep, but remind the user to check after each scan
decorIDs: [123, 456]       # the items this note applies to
---
```

- `action: exclude` — `parse_catalog_dump.py` filters these decorIDs out of
  the catalog at parse time (logged to `data/filtered_items.json` with the
  note's title as the reason). This is durable: even though the items still
  exist in-game and a fresh `/hs dump new` re-discovers them, the parse step
  drops them every time, so they never reach enrichment or `CatalogData.lua`.
- `action: review` — items are kept in the catalog, but the scan workflow
  surfaces the note to the user so they remember to check something.
- Notes with `status: resolved` are ignored by the parser (kept for history).

## Workflow integration

- **Parse time:** `parse_catalog_dump.py` reads every `*.md` here, collects
  `action: exclude` decorIDs from `status: open` notes, and filters them.
- **After every scan:** the `scan-decor` skill reads all open notes and
  surfaces them to the user in the final report.

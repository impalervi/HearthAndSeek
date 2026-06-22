---
title: Auspicious (Lunar New Year) set — no 3D models in our region
date: 2026-06-21
status: open
action: exclude
decorIDs: [16098, 16099, 16100, 16101, 16102, 17750, 21060, 21061, 21945, 21946]
---

# Auspicious (Lunar New Year) set — excluded pending model verification

These 10 items are the Lunar New Year shop set. For months they appeared in
the catalog only as `[DNT] [AUTOGEN] 12PH_Shop_LunarNewYear_*` placeholders
(auto-filtered). In patch **12.0.7** they were given real names:

| decorID | name |
|---------|------|
| 16098 | Auspicious Curio Display |
| 16099 | Auspicious Inkmaster's Desk |
| 16100 | Auspicious Tree of Fortune |
| 16101 | Auspicious Golden Carp Lantern |
| 16102 | Auspicious Imperial Lion |
| 17750 | Auspicious Wooden Chair |
| 21060 | Auspicious Picnic Basket |
| 21061 | Auspicious Meal Case |
| 21945 | Auspicious Verdant Basin |
| 21946 | Auspicious Stone Lion |

## Why excluded

They **do not render a 3D model** for us — the model files don't appear to
exist in our game region/build. They also have no resolvable in-game source
(reported as `Unknown`). Until the user confirms in-game that a real model
loads, they should NOT be added to the catalog: a catalog entry with a blank
3D preview is a worse user experience than the item simply being absent.

We may never be able to add them if the models genuinely don't exist for us.

## How to resolve

When the user verifies the models in-game:
- **Models load fine** → set `status: resolved` (or delete this note), then
  run a fresh `/hs dump new` + pipeline; they'll be picked up normally.
- **Models confirmed missing for our region** → leave this note `open`
  permanently; the exclusion keeps the catalog clean on every scan.

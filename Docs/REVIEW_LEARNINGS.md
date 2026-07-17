# Review Learnings

A living checklist of **general** patterns that past code reviews have caught —
the recurring bug classes and codebase gotchas in this project. Its goal is to
make each review sharper than the last.

## How to use this file

- **Before a review:** read this file. Treat each gotcha below as a checklist
  item to actively look for in the changed area — especially the ones matching
  the subsystem being touched (addon UI vs. data pipeline).
- **After a review:** if a bug found (or a near-miss the reviewer caught)
  reveals a *reusable* lesson, add a concise entry here.
- **Keep it GENERAL. No specifics.** No item/decor IDs, feature names, function
  names, or one-off details — only the transferable pattern: how the bug hid,
  how to look for its class, and the fix shape. If an entry only makes sense
  with a specific example, it's too specific — generalize it.

## Review methodology (how the sharpest bugs were found)

- **Look at feature *intersections*, not just each feature's happy path.** The
  worst bugs live where two independently-correct features touch the same item,
  frame, flag, or code path. For every new feature, ask "what else can be true
  for the same item at the same time?" and construct that case.
- **Cross-check assumptions against the *actual generated data*.** Don't just
  reason about the code — enumerate the real data to find the items that hit an
  edge case (e.g. which items have combination X *and* Y). A grep over the
  generated output often turns a "latent, probably fine" into a "live on N
  shipping items."
- **Be adversarial: try to *disprove* "looks correct."** Default skeptical.
  Read whole functions and trace how a new block *composes* with existing
  blocks that share state (anchors, flags, pools, counters, priority chains).

## Addon UI (Lua) gotchas

- **Shared "anchor chain" composition.** Optional detail-panel sections anchor
  to a shared "last rendered element" variable. A new optional section must
  (a) anchor *below* any other section that can also render for the same item,
  and (b) correctly update the shared "shown" flag / count that downstream
  elements anchor to. → Check: an item that triggers **two or more optional
  sections at once** — do they overlap? Is the downstream (chain) anchor still
  the lowest element?
- **`if/elseif` priority chains (which button/behavior wins).** Inserting a
  branch *earlier* in a priority chain silently preempts the branches after it.
  → Check: an item that satisfies **multiple** branch conditions — does the new
  branch steal behavior an existing branch used to provide (a regression)? A
  new branch usually belongs *after* the established ones, or must be gated so
  it only fires when nothing higher-priority applies.
- **Set a "shown"/count flag only when something actually rendered.** If a loop
  can render zero lines but the flag is set unconditionally, downstream logic
  keys off a flag that doesn't match reality (e.g. anchors to a hidden frame).
- **Pooled widgets must be reset on every path.** When reusing a shared widget
  pool, confirm it's hidden/reset on **every** branch (including item→item
  navigation and the "nothing to show" path) so no stale widget survives.
- **Frames sized to text don't auto-recompute.** Anything sized from
  `GetStringWidth` / text at build time won't resize when the font or content
  changes at runtime. → Re-run the layout when text metrics can change.
- **Layout-measurement timing.** `GetTop`/`GetBottom` (and word-wrap height)
  read immediately after a font/text change can be a frame stale. → Defer a
  frame when a wrapped height feeds a measurement.
- **A stashed field promising an action must be honored.** If a hover tooltip
  advertises "CTRL+click to do X", the click handler must actually do X (or
  give feedback) for every state that shows the hint — including the state
  where the needed data (e.g. a resolvable map/zone) is missing.

## Data pipeline (Python) gotchas

- **Cache clobber on transient error.** A re-fetch path that caches its result
  will overwrite a *good* cache entry with an error stub on a transient failure
  — silently dropping data on a *later* run even if the current run is fine.
  → On error, preserve **and restore** the prior good data.
- **Subset/targeted runs must not truncate the full output.** When a run
  processes only a subset (filtered/targeted/back-fill), the on-disk output
  must merge into the existing full set, never overwrite it with just the
  subset. → Verify every input item still lands in the written output.
- **Scratch/probe state leakage across a loop.** Reusing a probe or scratch
  object across iterations without resetting it leaks state and makes results
  order-dependent and non-deterministic. → Reset the scratch object at the top
  of each iteration.
- **Heuristic detection is fragile.** "Measure/probe to classify" heuristics
  frequently can't reliably distinguish the cases and rest on API-return
  assumptions that vary by version. → Prefer a deterministic/explicit approach;
  if a probe is unavoidable, verify the API contract and reset probe state.
- **Bound "retry until resolved" work.** A recheck-every-run loop with no cap
  accumulates permanent per-run cost as its backlog grows. → Cap retries (a
  counter / last-checked marker) so it self-limits.
- **Keep the producer↔consumer contract tight.** Emitting a field no consumer
  reads, or a name/shape mismatch between what the pipeline writes and what the
  addon reads, invites future "fix" bugs. → Tests should pin the exact emitted
  shape, and dead fields should be dropped.

## Process

Reviews in this repo fan out parallel subagents (see the `code-review` skill).
Point each reviewer at this file, and update it after synthesizing findings —
that's how the checklist keeps growing.

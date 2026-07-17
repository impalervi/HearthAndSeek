---
name: code-review
description: Review a feature branch / change set with parallel subagents focused on correctness, clarity & modularization, and comment quality.
user_invocable: true
---

# Code Review

Review a body of work (a feature branch, a PR, or a set of pending changes)
by **spawning parallel review subagents**, then synthesizing their findings.
Don't review large changes single-threaded — split by area and fan out.

## Always review for these three aspects

Every reviewer must evaluate all three and report on each:

1. **Correctness** — does it do what it claims? Trace the real logic (read
   whole functions, not just diff hunks). Check edge cases, boundary
   conditions, and regressions to code that consumes the changed parts.
2. **Code clarity & modularization** — is it well-factored? Flag duplication,
   over-clever code, functions doing too much, poor names, and shared logic
   living in the wrong place (or copy-pasted instead of shared).
3. **Comment quality — keep comments concise.** Flag comments that are too
   long, restate the obvious, or narrate the diff. Suggest a shorter version
   or deletion (file:line). Favor comments that explain *why*, not *what*.

## How to run it

1. **Scope the change.** `git diff <base>..HEAD --stat` (base = the branch's
   start point, e.g. the release branch it forked from). List the changed
   files and group them into independent areas/subsystems.
2. **Fan out.** Spawn one general-purpose subagent per area (run them in the
   background when there are several). Scale the number of reviewers to the
   size of the change — a couple for a small change, more for a broad one.
   Give each agent: its file(s), the diff command scoped to those files, the
   intent of the change, the three aspects above, and an instruction to first
   read `Docs/REVIEW_LEARNINGS.md` and use it as a checklist of this repo's
   known bug patterns / gotchas.
3. **Reviewer output contract** (put this in every agent prompt):
   - Lead with **PASS** or **ISSUES FOUND**.
   - Findings ranked **P0 / P1 / P2 / nit**, each with **file:line** and a
     concrete fix/suggestion.
   - Read whole functions for context; do **not** modify files.
   - Be concise; don't restate the brief.
4. **Adversarially verify risky correctness claims.** For engine/logic
   changes, have the reviewer (or a second agent) try to *disprove* a "looks
   correct" finding by checking the actual code/data, defaulting to skeptical.
5. **Synthesize.** Dedupe across agents, drop false positives, and present a
   single ranked list. Then either fix the real issues or report them — P0/P1
   should block; P2/nit are judgment calls.
6. **Update the learnings.** After synthesizing, add any *general* bug pattern
   this review revealed (or a near-miss worth remembering) to
   `Docs/REVIEW_LEARNINGS.md` — **no specifics**, follow that file's rules.
   Each review should make the next one sharper.

## Notes

- This is the same review approach used for feature branches in this repo —
  prefer it over an ad-hoc single-pass read for anything non-trivial.
- For a focused security pass, use `/security-review` instead (or in addition).

---
name: plan-sync
description: >-
  Updates checkboxes and Done/Open notes in docs/plan.md after compiler or language work is done.
  Use when a plan item is finished, after a series of commits, or when asked to sync the plan.
---

# Plan sync

`AGENTS.md`: update the checklist in `docs/plan.md` when a step is done. `Seam Language Design.md` is the source of truth when it differs from `docs/plan.md`.

## Steps

1. Inspect recent changes:
   ```powershell
   $last = git log -1 --format=%h -- docs/plan.md
   git log --oneline "$last..HEAD"
   git diff --stat "$last..HEAD"
   ```
2. Find the matching item in `docs/plan.md` by searching for the feature, package, flag, or file name. Read the item and its parent section.
3. Update the item:
   - Fully implemented and verified: mark `- [x]`.
   - Partially implemented: keep `- [ ]` and write a concise note: `Done: <what works>. Open: <what remains>.` Replace any older note instead of appending history.
   - Mark a parent `- [x]` only when all child items are `- [x]`.
4. Verify every `[x]` you set: confirm the code, CLI flag, or test exists and passes. Never tick an unverified item.
5. Add newly discovered work as `- [ ]` under its phase, in Simplified Technical English, without dates.
6. Check `AGENTS.md`: do not start a later phase before earlier phases are complete, and do not mark open design questions as decided without the user.

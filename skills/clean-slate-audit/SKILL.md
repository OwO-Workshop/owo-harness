---
name: clean-slate-audit
description: "Clean slate audit: bucket authored issues and PRs with evidence and plan the path to zero. Use to audit or triage."
---

# Clean slate audit

**Clean slate** is defined in RULE-018 (`guides/workflow.md`; relative guide paths resolve from the plugin root or `$OWO_HOME/harness/` on a manual clone).

This audit only suggests: the tracker stays untouched until the human says yes to an item (step 4).

Audit the repo the arguments name, or the current one. Scratch goes under `<scratchpad>/clean-slate-audit/`.

The commands are GitHub's; a repo's `docs/agents/issue-tracker.md` and `docs/agents/triage-labels.md` win. On a local markdown tracker, skip blockers, and PRs too if the repo has no remote.

## 1. Gather

Survey authored issues and PRs:

Run `tools/ticket/ticket.sh survey` from the plugin root with `--repo owner/repo`. It returns the authenticated login and paginated authored issues and PRs. Use `--include-others` only on explicit instruction to widen scope. Keep the same login and scope through wrap-up. Stop on failed reads. Use `gh issue view` and `gh pr view` for details on the returned numbers. Linked work outside scope is read-only dependency evidence.

Report reassigned items and other runs' claims as blocked. Do not dispatch, merge, close or change them. Recheck before acting.

Read each issue's blockers:

```sh
gh api repos/{owner}/{repo}/issues/<n>/dependencies/blocked_by
```

For each item, note:

- age and last activity
- labels - the `runbook:NN-name` step label and `ready-for-agent` / `ready-for-human` above all
- assignee
- linked PRs - match `Refs #<n>` in PR bodies too, which the `References` fields miss
- open blockers

When checking repo rules for prose-to-code graduation, read `## Ratchet queue` in `guides/audits.md` and gather its three local/git inputs (repo prose, `$OWO_HOME/audits/<project>.md`, and recent `Revert` commits on `main`) plus the repo's active linters, CI workflows, and hooks.

Record rolling 30-day metrics and Quality Gate status from `guides/audits.md` `## Revert-rate & repeat-finding tracking`: revert rate, repeat-finding count, and whether the gate is open or tripped. Sweep `shortcut:` / `ponytail:` markers with `git grep` or `templates/repo/comment-ratchet.py --check-shortcuts` (do not duplicate `ponytail-debt`). Note distrusted or flaky checkers named in `$OWO_HOME/audits/<project>.md`. When auditing `owo-harness`, also scan `$OWO_HOME/audits/*.md` for mistake classes that recur across repos.

Done when every in-scope item has a scratch row with those fields, the graduation inputs are gathered, and the 30-day metrics plus Quality Gate status are recorded.

## 2. Bucket

Put every item in exactly one bucket, with the evidence that puts it there. An item that fits two takes the one that comes first in step 3's Order. Read the code and `git log` on `main` before calling anything fixed or stale.

**Issues:**

- **Finish** - in flight: it has a step label, an assignee or a linked PR. Name its runbook step and what blocks it (an open blocker, a pending sign-off, a failing check).
- **Implement** - still valid, not started. Give its `ticket-runbook` tier with a one-line reason.
- **Merge into #N** - duplicates or overlaps another open item. Name which, and why.
- **Close** - stale, already fixed, or superseded. Cite the commit, PR or ticket that proves it.
- **Needs human** - only a human can decide: intent, priority, spend, or a call no code or data settles.

**PRs:**

- **Ready for human review** - not a draft, checks green, no conflicts, no open change requests.
- **Needs changes** - a draft, failing checks, conflicts or unanswered change requests. Name them.
- **Stale** - no activity in weeks, or its issue is closed or superseded. Say which.

**Graduation:** apply the `## Ratchet queue` rubric (`guides/audits.md`) to cross-check the gathered inputs against existing linters, CI workflows, and hooks, and select the top 1-3 ticket suggestions (keeping them separate from open issue/PR buckets). Before nominating a tooling or rule ticket, apply two gates: (a) break-even ROI — skip when build plus maintenance cost exceeds minutes saved times frequency, including rare tasks a short human procedure would handle cheaper; (b) silent case — every proposed rule or lint names one case where it stays inactive. Rank distrusted-checker repairs (prove the concrete fault is caught) and workaround-ablation candidates (retire the hack after isolated failure replay and keep the regression check) alongside prose graduation. Keep rationale-preserving checks: the non-obvious why must survive in the remediation hint, docstring, or guide. When a Quality Gate is tripped, audit spec direction and Proof Artifact or checker weaknesses (`guides/audits.md`) before proposing extra human gates.

Done when every item from step 1 has one bucket and linkable evidence, and the graduation pass yields 0-3 ranked suggestions.

## 3. Report

Add the report as a new tab in the project's audit artifact (RULE-046 in `guides/audits.md`), in four parts:

1. **Distance:** login, scope, in-scope open issues, in-scope open PRs, the oldest item and its age, rolling 30-day revert rate, repeat-finding count, and Quality Gate status. Add a one-line leading-friction note: human missing-context rescues, unrelated components touched, and zero-denominator live verifications left open.
2. **Items:** one line each - `#N <title> - <bucket> - <evidence>`.
3. **Order:** the sequence that shrinks the count fastest, noting what unblocks what. It runs: closes, merge-intos, stale PRs and needs-human calls (one human yes or answer each); then PRs ready for review; then finishes and PRs that need changes; then implements - Small, then Standard, then Operational and Research.
4. **Graduation:** top 1-3 prose-to-code or already-enforced prose deletion suggestions (`RULE-023`, separate from `1. Distance` / `2. Items` so the item count stays exact; write `none` if no candidate qualifies). Every suggestion names all four fields:
   - **Evidence:** `file:line`, commit SHA, or queue repetition count
   - **Check:** `PROG-100`-ranked Layer 1/2 check and target file (or existing check for deletion suggestions)
   - **Prose to delete:** exact `file:Lstart-Lend` lines (or `none` for queue/revert-only items)
   - **Why preserved / Silent case:** for prose deletion, confirm the non-obvious rationale survives in a remediation hint, docstring, or guide; for a new check, state the silent case and break-even payback

Then log the run (RULE-022, RULE-046 in `guides/audits.md`): append a dated entry to the project's log in `$OWO_HOME/audits/` (named per RULE-020 in `guides/audits.md`). The headline is the distance. The entry names the run's tab and the 30-day metrics.

Done when the report's item count matches step 1's, each item has a place in the order, every `4. Graduation` suggestion carries all four required fields (or `none`), the 30-day metrics and Quality Gate status are in Distance, the run's tab is in the project's audit artifact, and the log entry is appended.

## 4. Act on a yes

As a subagent, stop after step 3 - the driver runs this step. Wait for the human, then do exactly what they approve for each item - close, comment, label, or hand to `ticket-runbook`.

Repeat the same survey before acting and at wrap-up. Report the scoped counts, any reassigned work and other claims. For a direct issue action claim and verify first, then release after the last write. Workers receiving a ticket claim it themselves.

Merging a PR follows the repo's merge level (RULE-013 in `guides/workflow.md`). Opening a new issue needs its own yes. Then delete the scratch folder (RULE-044).

Done when every approved action is taken, reported back one line each, and listed in the run's log entry.

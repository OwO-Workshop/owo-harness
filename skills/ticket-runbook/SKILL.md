---
name: ticket-runbook
description: "Ticket runbook: 13-step lifecycle (tiered) and golden rules for working any GitHub or local ticket end to end."
---

# Ticket runbook

Every ticket runs these 13 steps in order. After each step, tick it in `## Rollout`, advance its `runbook:` label, and post its dated log line.

- **Project settings** live in the repo's agent rules file under `## Ticket runbook`: deploy method (or "no deploy"), merge-deploys (`yes`/`no`), autonomous deploy (`yes`/`no`, default `no` per `guides/workflow.md`), deploy window/freeze, shared/critical-path code (`PROG-099` in `guides/programming.md`), merge level (`RULE-013` in `guides/workflow.md`), confirmed expected outages, and any step 13 review override. Write `none` for missing items; if the section is absent, settle and add it before step 1 names the tier.
- **Branches:** `<prefix>/<NN-slug>` (`<prefix>` = handle per `RULE-033`, `<NN>` = issue number). Relative paths resolve from the plugin root (or `$OWO_HOME/harness/`).

## The ticket

A ticket is a GitHub issue or a local markdown tracker file (issue number, URL, or path). Handed anything else, ask for a ticket or go-ahead to open one.

Read with `gh issue view <n> --comments`. Run mechanical `gh` updates through `tools/ticket/ticket.sh` (see `tools/ticket/README.md` for flags and exit codes):

- **File:** use `tools/ticket/ticket.sh file --title "..." --body "..."`. Confirm the verified assignee. If creation is uncertain inspect GitHub before retrying.
- **Claim:** follow `RULE-018`. Run `tools/ticket/ticket.sh claim <n>` (add `--driver <id>` under a driver) before any other write — actor identity auto-resolves from `OWO_ACTOR` / `<handle>@<host>/<sess8>` and acquires an atomic Git ref lease at `refs/owo/claims/<n>` (default 60m agent TTL; `--human` is indefinite and rejected when `OWO_ACTOR_TYPE=agent`). Pre-flight refuses `ready-for-human`, foreign assignees, and existing open PRs or unmerged remote branches (`^[^/]+/0*<n>(-|$)`) unless `--adopt-existing`.
- **Verify, renew & handoff:** `step` and `tick` verify ownership and auto-renew the lease automatically; run `ticket.sh verify <n>` before outside writes (PR edits, merge). Stop immediately on exit `3` (conflict) or `5` (claim lost/fenced). Use `ticket.sh handoff <n> --driver <id> --to <actor> --reason "<why>"` for Mode 2 merge-train transfer. Post-force audit comments happen only on `--force --reason`.
- **Local markdown single-actor boundary:** local markdown trackers (`docs/agents/issue-tracker.md`) stay single-actor with zero lockfiles, `git` refs, or `gh` calls; `ticket.sh` refuses file paths and local-markdown repos with exit `2` unless `--repo <owner/repo>` explicitly targets GitHub.
- **Plan & Rollout:** one comment starting `## Plan` and ending with `## Rollout` (steps 1–13). Edit it in place as the plan evolves.
- **Tick, log & advance:** `tools/ticket/ticket.sh tick <n> <step> --log "<what happened>" --next <next-step>` (add `--na "<reason>"` for `- [-]` steps; use `step <n> <step>` to swap labels alone; run `ensure-labels` if any `runbook:*` or triage label is missing).
- **Open questions:** separate comment starting `**Open question:**`.
- **Needs human:** `tools/ticket/ticket.sh needs-human <n> "<plain-English ask>"` (swaps labels, posts comment, and auto-releases `refs/owo/claims/<n>`) and stop with the step unticked.
- **Research before asking:** try up to three logged rounds from code, data, docs, and prior logs before flagging **Needs human**. Still open after three, `RULE-011` wins: decide, log evidence, continue. Flag a human only for system-wide design changes, approvals, deploys, prod writes, spend, human-gated merges (`RULE-013`), unprovable requester intent, or step 6 still failing after three rounds.
- **Blocked:** start only once every blocker is closed. Link with `tools/ticket/ticket.sh block <n> <blocker>`.
- **Closing:** PR body says `Refs #<n>`; step 13 closes via `tools/ticket-close/ticket-close.sh <n>`.
- **Scratch:** keep local scripts, data, reviews, and notes in `<scratchpad>/<NN-slug>/` (`guides/workflow.md`). Step 11 deletes it.
- **Local tracker overrides:** if `docs/agents/issue-tracker.md` or `docs/agents/triage-labels.md` exists, its commands, file conventions, and label names win.

## Tiers

Step 1 names the tier with a one-line reason; the PR body (or Research `## Findings`) repeats it.

- **Small:** clear cause, ~1 file, or single-concern CI/workflow/docs/config change touching no shared production code.
- **Standard:** everything else with a diff; touching project-settings shared/critical code always requires Standard.
- **Operational:** no code change (config, DB write, one-off job, restart, backfill). If code becomes needed, switch to Small/Standard at step 2.
- **Research:** read-only question answering; no prod writes. Follow-up tickets open only on go-ahead (golden rule 1). Step 4 reviewer tries to disprove the conclusion.

Cells below override the default step and its done-line; `n/a` marks `- [-]`. For any ticket changing prod, steps 8–10 never mark `n/a`.

| Step | Small | Standard | Operational | Research |
|------|-------|----------|-------------|----------|
| 1 Plan | as written | as written | include exact command/SQL/diff, dry-run, expected output, undo (or "irreversible") | question, hypotheses, falsifiable proof/disproof criteria |
| 2 Workspace | as written | as written | n/a unless committing a script | n/a unless repro needs a throwaway worktree |
| 3 Implement | strongest model, low effort | strongest model, medium effort | write + dry-run (`BEGIN…ROLLBACK`, `--dry-run`, staging) | one agent (strongest, high effort) gathers evidence and tests each hypothesis |
| 4 Reviews | one agent: correctness, smallest fix, blast radius | all four in parallel | one agent: plan-only scope and side effects | one independent agent tries to disprove conclusion and audits evidence |
| 5 Cleanup | step 4 agent | separate pass | docs and context only | context only (drop dead-end notes/scripts) |
| 6 Test | skip re-run if unchanged since step 3; Proof Artifact if UI/state/security | Proof Artifact; skip re-run if unchanged since step 3 | dry-run matches plan | re-run hypothesis test from scratch with same result |
| 7 PR | as written | as written | n/a unless repo script/config | n/a; post `## Findings` (answer, evidence, inferred, follow-ups) |
| 8 Sign-off | as written | as written | human yes on command + dry-run | human reads findings and picks follow-ups |
| 9 Deploy | as written | as written | run on step 8 yes: baseline first, in window, alone | n/a |
| 10 Monitor | as written | as written | also verify intended live state/rows/config | n/a |
| 11 Teardown | as written | as written | also delete one-off scripts | findings comment stands in for "live" |
| 12 Comments | as written | as written | n/a unless script committed | n/a |
| 13 Review | as written | as written | as written | no review (step 8 was it); close via `ticket-close.sh` |

## Steps

### 1. Research and plan - `runbook:01-plan`

Claim the ticket and find the root cause with evidence from code, data, and live systems. Post `## Plan` covering: problem, proven cause, what's still inferred, smallest fix, blast radius, test plan, deploy/monitoring plan, open-question links, and tier + reason. For user-facing flows, state transitions, or security boundaries, add **Intent & Invariants** (`## Invariants` in `guides/programming.md`) and the target step 6 **Proof Artifact**.

Done when every plan section is filled, cause is proven or marked inferred, tier is named, and affected flows/states/security tickets record Intent & Invariants + target Proof Artifact.

### 2. Workspace - `runbook:02-workspace`

Create a fresh worktree on `<prefix>/<NN-slug>` off freshly fetched `origin/main`, outside tracked files. For parallel Rust worktrees, prefer `sccache` (`SCCACHE_DIR` on scratch) over a shared `CARGO_TARGET_DIR`.

Done when the log names the worktree.

### 3. Implement - `runbook:03-implement`

Brief an implementor on the strongest available model at the tier's reasoning effort: work test-first (`RULE-030`, regression test first) and commit to the ticket branch under the golden rules.

Done when the fix is committed and the regression test, full suite, and linter pass.

### 4. Reviews - `runbook:04-reviews`

Run independent diff reviews and save raw output to `<scratchpad>/<NN-slug>/reviews/` (only findings/answers go to the issue log):

- **Correctness:** bugs, edge cases, rule violations (use built-in code review if available).
- **Spec & standards:** `code-review` against ticket and plan.
- **Smallest fix:** `ponytail-review`.
- **Blast radius:** callers, real data, live state.

Every catch gets its own log line: `ratchet-candidate: <mistake class> -> <proposed lint/hook/API check>` (or `ratchet: none (<reason>)`).

Done when every finding is fixed or answered in one line, and every catch carries a `ratchet-candidate:` or `ratchet: none` line.

### 5. Cleanup - `runbook:05-cleanup`

Sweep stale comments, docs, and ticket context inside the ticket's scope (log out-of-scope staleness as findings per golden rule 1).

**Write back (`PROG-100` in `guides/programming.md`):** ratchet each lesson at the highest applicable rung (inside scope, else log `ratchet-candidate:`): (1) API/type/boundary makes invalid state unrepresentable, (2) lint/hook with positive remediation hint, (3) regression/property test, (4) prose with a checkable criterion in its existing home (or one log line).

Done when comments, docs, and context are swept, every lesson is ratcheted or logged as `ratchet-candidate:`, and the log notes what went or "nothing stale".

### 6. Test - `runbook:06-test`

Prove on the final diff:

- **Fixes the issue:** regression test passes and fails with the fix reverted (plus real fixture/prod check where possible).
- **Breaks nothing else:** repo's documented CI checks/linter pass for every touched package/crate; log golden rule 3's blast-radius check.
- **Tier 5 — Control Plane (`PROG-104`)** applies only to systems using a control plane, including OwO v2. Check every new or changed product, feature or action, even on Small tickets. For other systems, record why Tier 5 is inapplicable and keep tiers 1–4. Attach the revision, fixtures, commands, transcripts and per-entry-point results to the ticket and PR. Keep sign-off pending for missing or unverified actions. Explain any inapplicable surface.
- **Proof Artifact (`RULE-042`):** on Standard, UI, state-machine, or security tickets, package and open a Proof Artifact via `tools/proof/proof.py` (`tools/proof/README.md`): user-POV SVG/recording + `docs/feature-map.md` for UI; `PROG-010` JSON transcript / `PROG-007` sim summary / formal check for CLIs/daemons/sims; `--expect-fail` negative transcript for security/trust boundaries.

On failure, bounce to step 3 and log `step 6: back to step 3, round <n>` with a `ratchet-candidate:` (or `ratchet: none`) line. After round 3, flag **Needs human** (human reset logs `step 6: rounds reset`).

Done when every check holds and required Proof Artifacts are generated, opened, and logged.

### 7. PR - `runbook:07-pr`

Push `<prefix>/<NN-slug>` and open a PR against `main` using `pr`: `Refs #<n>`, issue, fix, tests, blast radius, deploy/monitoring plan, tier, and (when required) Proof Artifact summary as primary review evidence.

Done when the PR is open with `Refs #<n>` and any required Proof Artifact summary.

### 8. Sign-off and merge - `runbook:08-sign-off`

Once step 4 reviews, step 6 tests, and PR checks pass, land the PR per the repo's merge level (`RULE-013`; flag **Needs human** if human-gated; send change requests back to step 3). Use the highest applicable merge-train mode to avoid `O(N^2)` parallel rebase churn:

1. **GitHub Merge Queue (preferred):** enqueue the PR (`gh pr merge --auto` or host merge queue) so the host serializes rebases and CI.
2. **Driver-serialized merge train (parallel dispatch without Merge Queue):** during parallel dispatch (`drive-to-clean-slate`, `RULE-053`), implementor subagents stop at PR-ready (step 7 green + reviews complete) and hand off to the driver, which rebases/updates and merges PRs serially; conflicts return to the owning branch.
3. **Single-ticket fallback (no Merge Queue, no parallel run):** rebase onto current `origin/main`, rerun step 6 checks, and merge only if `main` hasn't moved (repeat if it moved).

If merge deploys, take step 9's rollback target and baseline before merging, and get a human deploy yes unless repo settings explicitly opt into `Autonomous deploy: yes` (`guides/workflow.md`).

Done when the PR is on `main` (Operational: human yes logged; Research: follow-up choices logged).

### 9. Deploy - `runbook:09-deploy`

Deploy under golden rules 4–7 and `Merge vs. deploy authority` in `guides/workflow.md`: human yes first (step 8 yes counts; exempt only when repo settings explicitly set `Autonomous deploy: yes`; else flag **Needs human**), rollback target and baseline recorded, alone, inside the window.

Done when the deploy finishes.

### 10. Monitor - `runbook:10-monitor`

Verify health against step 9's baseline under golden rule 6.

Done when every changed system is verified healthy.

### 11. Teardown - `runbook:11-teardown`

Comment on the issue that it is live, then delete the worktree, local branch, and `<scratchpad>/<NN-slug>/`. Keep the issue open for step 13.

Done when the requester is notified and zero ticket files remain on disk.

### 12. Comment cleanup - `runbook:12-comment-cleanup`

- **CI-ratcheted repo (comment + suppression ceilings enforced in CI):** run `cleanup-comments` inside the primary PR before merge so CI verifies the ratchet in one PR — no second worktree or second PR; mark step 12 `- [-] (n/a: enforced in primary PR by CI ratchet)` or log the primary PR's green ratchet check.
- **Non-ratcheted repo:** run `cleanup-comments` on the files the ticket's PR touched in a fresh worktree on `<prefix>/<NN-slug>-comments` off `origin/main` as its own PR, then delete its worktree and local branch.

Done when the primary PR's CI comment/suppression ratchet passed, the log links the cleanup PR, or the log says the scope needed no change.

### 13. Human review - `runbook:13-human-review`

Review proof, not code: direct the human to step 6's **Proof Artifact** first, plus any cleanup PR, issue plan/log, and clean disk.

Merge any cleanup PR per `RULE-013` once checks pass. Close the issue via `tools/ticket-close/ticket-close.sh <n>` (never by hand): it verifies steps 1–12 are ticked and logged, harvests `ratchet-candidate:` and step-6 bounce lines into `$OWO_HOME/audits/<project>.md`, and removes `runbook:` labels. Unless project settings override it, flag **Needs human** pointing to the Proof Artifact (`ready-for-human` on the closed issue marks review owed). Any human catch opens a new ticket with a `PROG-100` `ratchet-candidate:` line.

Done when any cleanup PR is merged/closed, the issue is closed with no `runbook:` label, and human review is logged or flagged owed.

## Golden rules for code

Exceptions require explicit human say-so.

1. **One ticket, one fix.** Change only what the ticket needs; log secondary findings instead of bundling refactors, and open new issues only on go-ahead.
2. **Smallest possible fix.** Enforced by step 4's `ponytail-review`.
3. **Prove it breaks nothing.** Grep callers of every touched function, run tests/linters for every touched package, and log why other services/integrations/stored rows stay safe. Critical-path PRs prefix `[critical]` and wait for human diff review under Restrictive/Branch dominion (under Free rein, agents merge once reviews and checks pass).
4. **Deploy one at a time.** Start the next deploy only after the last is verified healthy.
5. **Deploy inside the window.** Clear of freezes and never late Friday.
6. **Monitor after every deploy.** Record rollback target and baseline beforehand; any regression below baseline (except confirmed expected outages) blocks step 10 until restored.
7. **Prod writes are human-approved.** DB writes, prod config, deploys, and prod one-off jobs need explicit human yes and dry-run first wherever supported; deploys are autonomous only when repo `## Ticket runbook` settings explicitly opt into `Autonomous deploy: yes` (`guides/workflow.md`).

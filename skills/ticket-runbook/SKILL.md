---
name: ticket-runbook
description: "Ticket runbook: 13-step lifecycle (tiered) and golden rules for working any GitHub or local ticket end to end."
---

# Ticket runbook

Every ticket runs these 13 steps in order. After each step, tick it in the Rollout checklist, advance its step label, and post its log comment.

**Project settings** live in the project's agent rules file, under "Ticket runbook": what deploys and how (or "no deploy"), whether merging to `main` deploys on its own ("merge deploys"), its deploy window and freeze, shared code that needs extra care and the critical path (PROG-099 in `guides/programming.md`), its merge level (RULE-013 in `guides/workflow.md`), outages confirmed as expected, and any change to step 13's human review. Write "none" for any the project lacks. If that section is missing, settle it with the user and add it before step 1 names the tier.

**Merging** follows the repo's merge level (RULE-013 in `guides/workflow.md`).

**Branches** are `<prefix>/<NN-slug>`. `<prefix>` is your `<handle>` (RULE-033 in `rules/AGENTS.md`) and `<NN>` is the issue number. Relative paths like `guides/workflow.md` resolve from the installed plugin root (or `$OWO_HOME/harness/` on a manual clone).

## The ticket

A ticket is a GitHub issue, or a file in the repo's local markdown tracker. It arrives as an issue number, a URL or a ticket file. Handed anything else, such as a pasted description, ask for the ticket or for a go-ahead to open one.

Everything about the ticket lives in one place, read with `gh issue view <n> --comments`. On a local markdown tracker the ticket file stands in for the issue - the plan, Rollout checklist and log live in it, and the PR body names its path in place of `Refs #<n>` - and `docs/agents/issue-tracker.md` gives the command for each `gh` call.

- **Claim:** before any other write, run `gh issue edit <n> --add-assignee @me --add-label runbook:01-plan`.
- **Plan:** one comment that starts `## Plan` and ends with the `## Rollout` checklist. Edit that comment as the plan changes, so there's always one plan: `gh api -X PATCH repos/{owner}/{repo}/issues/comments/<comment-id> -f body=…`.
- **Rollout:** the checklist of the 13 steps. Tick a step `- [x]` once its done-line (the step's "Done when") holds. Mark one that can't apply `- [-] … (n/a: why)`, such as no PR for a config change.
- **Log:** one dated comment per step: `YYYY-MM-DD step N: <what happened>`.
- **Open questions:** each is its own comment starting `**Open question:**`, so anyone can answer it in a reply.
- **Needs human:** when a step needs a human, comment `**Needs human:** <what, in plain words>`, swap `ready-for-agent` for `ready-for-human`, and stop with the step unticked. Swap back once it's handled; the next agent resumes at the step label.
- **Research before asking a human.** Before flagging **Needs human** or posting an open question, try to answer it from the code, data, docs and earlier logs - up to three rounds, each logged on the issue. Still open after three, RULE-011 wins: make the call, log it with its evidence, and move on. Flag a human only for a design decision that changes the overall system, or something inherently human: approvals, deploys, prod writes, spend, a merge the merge level leaves to a human, a requester's intent no data shows, or a fix still failing step 6 after three rounds.
- **Blocked:** use GitHub's native dependencies. Start a ticket only once every blocker is closed. To add an edge, get the blocker's database id with `gh api repos/{owner}/{repo}/issues/<blocker> --jq .id`, then link it with `gh api -X POST repos/{owner}/{repo}/issues/<n>/dependencies/blocked_by -F issue_id=<id>`.
- **Closing:** the issue closes in step 13. The PR body says `Refs #<n>`, so merging the fix leaves the ticket open through deploy and monitoring.
- **Local files are scratch.** Every agent briefed on the ticket keeps its scripts, data, reviews and notes under `<scratchpad>/<NN-slug>/` (`<scratchpad>`: see `guides/workflow.md`), so parallel agents keep their files apart. Name that path in every brief; step 11 deletes it.

### Step labels

The issue wears one `runbook:<NN>-<step>` label: the first unticked Rollout step.

To advance, swap the label for the next step that applies, skipping `- [-]` steps: `gh issue edit <n> --remove-label runbook:03-implement --add-label runbook:04-reviews`. Remove the last label once step 13 is done. A closed issue still wearing one has work left.

Create any missing label with `gh label create <name> --force`: the step labels and the `ready-for-agent` / `ready-for-human` pair.

If the repo has `docs/agents/issue-tracker.md` or `docs/agents/triage-labels.md`, its commands and label names win.

## Tiers

Step 1 names the tier with a one-line reason. The PR body (for Research, the findings comment) repeats it.

- **Small:** clear cause, about one file, or a single-concern CI/workflow/docs/config-only change with no shared production code.
- **Standard:** everything else with a diff. Touching the shared code the project settings name always makes it Standard.
- **Operational:** no code change: a config change, DB write, one-off job, restart or backfill. If it turns out to need code, it becomes Small or Standard and restarts at step 2.
- **Research:** the ticket answers a question and changes nothing. It is read-only on prod; a hypothesis test that needs a prod write or one-off job is its own Operational ticket. It ends at findings, and the follow-up tickets they suggest open only on my go-ahead (golden rule 1). The step 4 reviewer is briefed to break the conclusion, since a research agent handed a hypothesis tends to confirm it.

Where a cell differs from the step, the cell replaces that part of the step and its done-line. An n/a cell marks the step `- [-]`.

| Step | Small | Standard | Operational | Research |
|------|-------|----------|-------------|----------|
| 1 Research and plan | as written | as written | the plan also holds the exact command, SQL or config diff, its dry-run, its expected result, and its undo (or says "irreversible") | the plan holds the question, the hypotheses, and for each one what evidence would prove or disprove it and how it gets tested |
| 2 Workspace | as written | as written | n/a, unless a script gets committed | n/a, unless a repro or prototype needs a throwaway worktree |
| 3 Implement | strongest model, low reasoning effort | strongest model, medium reasoning effort | write the script or SQL, then dry-run it (`BEGIN … ROLLBACK`, `--dry-run`, staging) | one research agent (strongest model, high reasoning effort) gathers evidence, then tests each hypothesis for real: a repro, a query, a replay or a prototype |
| 4 Reviews | one agent: correctness, smallest fix, blast radius | all four, in parallel | one agent: does it do only what the plan says, and what else does it touch | one independent agent tries to disprove the conclusion and checks every claim against its evidence |
| 5 Cleanup | the step 4 agent does it | a separate pass | docs and context only | context only: dead-end notes and throwaway scripts go |
| 6 Test | skip re-run if diff is unchanged since step 3; build Proof Artifact when UI, state-machine, or security | build Proof Artifact; skip re-run if diff is unchanged since step 3 | the dry-run output matches the plan's expected result | the hypothesis test is re-run from scratch and gives the same result |
| 7 PR | as written | as written | n/a, unless a script or config lives in a repo | n/a. Post a `## Findings` comment on the issue: the answer, the evidence, what is still inferred, and suggested follow-up tickets |
| 8 Sign-off and merge | as written | as written | a human yes on the exact command and its dry-run output | a human reads the findings and decides which follow-ups get opened |
| 9 Deploy | as written | as written | run it on step 8's yes: baseline first, inside the window, alone | n/a |
| 10 Monitor | as written | as written | also verify the intended effect: rows, state, config live | n/a |
| 11 Teardown | as written | as written | teardown also deletes the one-off scripts | the findings comment stands in for "it's live" |
| 12 Comment cleanup | as written | as written | n/a, unless a script got committed | n/a |
| 13 Human review | as written | as written | as written | no review - step 8's read of the findings is it. Close the issue with step 13's script |

For any ticket that changes prod, steps 8 to 10 run in full, never n/a.

## Steps

### 1. Research and plan - `runbook:01-plan`

Read and claim the ticket. Research it: read the code, the data and the live systems, and find the root cause with evidence.

Post the plan comment: the problem, the proven cause, what's still inferred, the smallest fix, the blast radius, the test plan, the deploy and monitoring plan, links to its open-question comments, and the tier with its reason. For tickets changing user-facing flows, state transitions, or security boundaries, include an **Intent & Invariants** section naming the affected `## Invariants` predicates (`guides/programming.md`) and the exact **Proof Artifact** to produce in step 6.

What the next agent needs from your research notes goes in the log.

Done when every plan section is filled, the cause is proven by evidence or marked inferred, the tier is named, and every user-flow, state-transition, or security ticket records its **Intent & Invariants** check and target Proof Artifact.

### 2. Workspace - `runbook:02-workspace`

Make a fresh worktree on `<prefix>/<NN-slug>` off a freshly fetched `origin/main` of the repo the fix lands in. Keep its folder out of the repo's tracked files. For Rust repos running parallel worktrees, prefer `sccache` (`rustc-wrapper = "sccache"` with `SCCACHE_DIR` on scratch storage) over a shared `CARGO_TARGET_DIR` so concurrent builds share compiled crate caches without serializing on Cargo's global build-directory lock.

Done when a log comment names the new worktree.

### 3. Implement - `runbook:03-implement`

Brief an implementor subagent on the strongest available model, at the tier's reasoning effort. It:

- works test-first (TDD in `guides/programming.md`), regression test first
- commits to the ticket branch, under the golden rules

Done when the fix is committed and the regression test, the full suite and the linter pass.

### 4. Reviews - `runbook:04-reviews`

Run independent agent reviews of the diff and save each to `<scratchpad>/<NN-slug>/reviews/`. The raw reviews stay local; only the answers to their findings reach the log.

- **Correctness:** a bug hunt over the diff - logic errors, unhandled and edge cases, and breaks of the repo's agent rules. Use the harness's built-in code review where it has one.
- **Spec and standards:** `code-review` against the ticket and plan.
- **Smallest fix:** `ponytail-review`.
- **Blast radius:** what else does the fix touch, and does it hold against real data and live state where the project has them?

For each catch logged here, add a structured line on its own line: `ratchet-candidate: <mistake class> -> <proposed lint/hook/API check>` (or `ratchet: none (<reason>)` when no recurring mistake class applies).

Done when every finding is fixed or answered with a one-line reason in the log, and every catch carries a `ratchet-candidate:` or `ratchet: none` line.

### 5. Cleanup - `runbook:05-cleanup`

Sweep what this ticket made stale:

- **Comments:** ones describing the old behaviour, leftover TODOs and debug notes, and commented-out code from this diff.
- **Docs:** README, ADRs, `CONTEXT.md` and agent rules file sections the change made wrong.
- **Context:** plan sections now false, superseded open questions, and dead-end scratch notes.

The sweep stays inside the ticket (golden rule 1): anything stale beyond its reach goes in the log as a finding.

**Write back.** For each lesson this ticket surfaced, ratchet it in `PROG-100` (`guides/programming.md`) inverse-pyramid order, stopping at the highest rung that eliminates the failure class (implement inside the ticket's reach; otherwise log a `ratchet-candidate: <mistake class> -> <proposed lint/hook/API check>` finding per golden rule 1):

1. **API, type, or boundary:** make the invalid state unrepresentable.
2. **Lint or hook:** add a deterministic check with a positive remediation hint naming the safe abstraction.
3. **Regression or property test:** add a test that fails on the mistake and passes on the fix.
4. **Prose (judgment only):** only when rungs 1-3 cannot express the rule, document it with a checkable criterion in the existing home (code comment, unit README, ADR, glossary), or log one line if no home holds it.

Done when comments, docs, and context are swept and every lesson is ratcheted at its highest applicable `PROG-100` rung or logged as a `ratchet-candidate:` line, with a log line naming what went or "nothing stale".

### 6. Test - `runbook:06-test`

On the final diff, prove:

- **It fixes the issue.** The regression test passes, and fails with the fix reverted, which proves it tests the bug. Where possible, also check against real prod data or a real fixture.
- **It breaks nothing else.** The repo's documented checks (named in its CI config or agent rules file: the full test suite and the linter) pass for every crate or package touched, and golden rule 3's blast-radius check is written up in the log.
- **Proof Artifact** (`RULE-042`): on every Standard-tier, UI, state-machine, or security ticket, package and open a domain-matched Proof Artifact with `tools/proof/proof.py` (see `tools/proof/README.md` for invocation and flags):
  - **UI / user flows:** user-POV state chart (inline SVG/FigJam via `artifact`), screenshot or short recording, and `docs/feature-map.md` check (`guides/programming.md`).
  - **CLIs / daemons / sims:** `PROG-010` live JSON transcript, `PROG-007` seeded-sim invariant summary, and property-based or formal check output.
  - **Security / trust boundaries:** `--expect-fail` negative-test transcript proving forbidden paths fail closed.

If any check fails, go back to step 3 and log it as `step 6: back to step 3, round <n>` followed by `ratchet-candidate: <mistake class> -> <proposed lint/hook/API check>` (or `ratchet: none (<reason>)`) on its own line. After the third round, flag **Needs human** with the three failures. When a human swaps the ticket back to `ready-for-agent`, log `step 6: rounds reset` and count rounds from that line. When the tier skips re-running tests, step 3's runs stand in, and step 4's blast-radius review is the log's write-up.

Done when every check holds and, for Standard-tier, UI, state-machine, or security tickets, the domain-matched Proof Artifact is generated, opened, and recorded in the log.

### 7. PR - `runbook:07-pr`

Push `<prefix>/<NN-slug>` and open a PR against `main`. Write the body with `pr`: `Refs #<n>`, the issue, the fix, how it was tested, the blast radius, the deploy and monitoring plan, the tier, and any other notes. On Standard-tier, UI, state-machine, or security PRs, link or summarize step 6's Proof Artifact (intent, invariants verified, and fail-closed proof) as the primary review evidence.

Done when the PR is open, its body says `Refs #<n>`, and every Standard-tier, UI, state-machine, or security PR includes its Proof Artifact summary.

### 8. Sign-off and merge - `runbook:08-sign-off`

Once step 4's reviews, step 6's tests and the PR's checks have passed, merge your PR as far as the merge level allows (RULE-013); where it leaves the merge to a human, flag **Needs human**. Change requests go back to step 3.

Merge one at a time: rebase onto the current `origin/main`, rerun step 6's checks, and merge only if `main` hasn't moved; if it has, repeat. You resolve your own PR's conflicts. Where the host has a merge queue, use it.

Where merge deploys, the merge is step 9's deploy: take its rollback target and baseline first, and get my deploy yes before merging.

This sign-off covers the fix alone; step 13 reviews the rest.

Done when the PR is on `main`. For Operational, when the human yes is in the log. For Research, when the human's choice of follow-ups is in the log.

### 9. Deploy - `runbook:09-deploy`

Deploy under golden rules 4 to 7. Get my yes first: a yes at step 8 counts; without one, flag **Needs human** and wait. Then rollback target and baseline first, alone, inside the window.

Done when the deploy finished.

### 10. Monitor - `runbook:10-monitor`

Monitor under golden rule 6, against the baseline.

Done when what the ticket changed is verified healthy.

### 11. Teardown - `runbook:11-teardown`

Tell the requester it's live, in a comment on the issue. Then remove the worktree, the local branch and `<scratchpad>/<NN-slug>/`. The issue stays open for step 13.

Done when the requester is told and none of the ticket's files are left on disk.

### 12. Comment cleanup - `runbook:12-comment-cleanup`

Run `cleanup-comments` on the files the ticket's PR touched, in a fresh worktree on `<prefix>/<NN-slug>-comments` off `origin/main`.

It ships as its own PR, so the ticket's fix stays one fix (golden rule 1). Remove its worktree and local branch once the PR is open or the scope needs no change.

Done when the log links that PR, or says the scope needed no change.

### 13. Human review - `runbook:13-human-review`

Review proof, not code: direct the human reviewer to the **Proof Artifact** first (intent, invariants, and fail-closed proof), relying on step 4 automated reviews and CI for line-by-line code checks. The review also covers any comment-cleanup PR, the issue's log and plan, and a clean disk.

Merge any comment-cleanup PR as far as the merge level allows (RULE-013) once the repo's checks pass. Close the issue with `ticket-close.sh <n>` (at `tools/ticket-close/ticket-close.sh` under the plugin root, or `"$OWO_HOME/harness/tools/ticket-close/ticket-close.sh"` on a manual clone), never by hand: it refuses while a step from 1 to 12 is unticked or ticked with no log comment, harvests `ratchet-candidate:` and Step-6 bounce lines into `## Ratchet queue` in `$OWO_HOME/audits/<project>.md`, and removes the step label. Finish what it lists, then run it again. Then, unless the project settings say otherwise, flag **Needs human** pointing to the Proof Artifact (when produced) for the review: `ready-for-human` on the closed issue marks it still owed. When the human catches a mistake, open a new ticket and ratchet the failure class along `PROG-100` (`guides/programming.md`) with a `ratchet-candidate:` line.

Done when any comment-cleanup PR is merged or closed, the issue is closed with no step label, and the human's proof-first review is in the log or flagged as owed.

## Golden rules for code

Every ticket ships under these rules. Exceptions need my say-so.

1. **One ticket, one fix.** A fix changes only what its ticket needs - no drive-by refactors, renames, formatting sweeps or bundled tickets. Note a second problem in the ticket's log as a finding, and open an issue for it only on my go-ahead.

2. **Smallest possible fix.** The step 4 smallest-fix review holds every diff to it.

3. **Prove it breaks nothing.** Before deploy, check the blast radius: grep every caller of each function you touched, run the tests and linter for every crate or package you touched, and write down what else could change (other services, integrations, stored rows) and why it won't. Shared code and the critical path named in the project settings get extra care: the PR title starts with `[critical]`, and under Restrictive or Branch dominion it merges only after I read its diff (under Free rein, agents may merge once reviews and checks pass).

4. **Deploy one at a time.** One ticket per deploy. Start the next deploy only once the last is verified healthy.

5. **Deploy inside the window.** Prod deploys run inside the project's deploy window, clear of its freeze, and never late on a Friday.

6. **Monitor after every deploy.** A finished deploy isn't healthy yet. Before deploying, note the rollback target (the previous deploy) and snapshot a baseline: what's running, how well it performs, and what it depends on. After, watch the logs and the ticket's own check until it's verified. Every system runs as well as before, or better. Anything below baseline or down blocks step 10 until it's restored (restart, rollback or fix). Old problems count too - only the outages the project settings list as confirmed expected are exempt.

7. **Prod writes are human-approved.** DB writes, prod config, deploys and prod one-off jobs need my yes. Dry-run them first wherever the system allows (`BEGIN … ROLLBACK`, `--dry-run`, staging).

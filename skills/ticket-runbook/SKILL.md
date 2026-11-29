---
name: ticket-runbook
description: "Ticket runbook: the 13 steps every ticket (a GitHub issue or a local ticket file) runs, sized by tier, under the golden rules for code. Use whenever you work a ticket, or need to know how cleanup is done."
---

# Ticket runbook

Every ticket runs these 13 steps in order. After each step, tick it in the Rollout checklist, advance its step label, post its log comment, and sync the project's living doc if it keeps one.

**Project settings** live in the project's agent rules file, under "Ticket runbook": the service, deploy window, freeze, shared code that needs extra care, outages confirmed as expected, and any change to step 13's human review. If that section is missing, settle it with the user and add it before step 9.

**Merge policy:** the repo's rules file carries `Merge: human` or `Merge: agent`. What each means, and how to set a missing line, lives under Merge policy in `~/context/harness/rules/AGENTS.md`, the single source of truth. Steps 8 and 13 branch on it.

**Branches** are `<prefix>/<NN-slug>`. `<prefix>` is your `<handle>`, by Git in `~/context/harness/rules/AGENTS.md`, and `<NN>` is the issue number.

## The ticket

A ticket is a GitHub issue, or a file in the repo's local markdown tracker. It arrives as an issue number, a URL or a ticket file. Handed anything else, such as a pasted description, ask for the ticket or for a go-ahead to open one.

Everything about the ticket lives in one place, so one read gives the next agent all of it: `gh issue view <n> --comments`. The commands here are GitHub's. On a local markdown tracker the ticket file stands in for the issue - the plan, Rollout checklist and log live in it - and `docs/agents/issue-tracker.md` gives the command for each `gh` call.

- **Claim:** before any other write, run `gh issue edit <n> --add-assignee @me` and add `runbook:01-plan`.
- **Plan:** one comment that starts `## Plan` and ends with the `## Rollout` checklist. Edit that comment as the plan changes, so there's always one plan: `gh api -X PATCH repos/{owner}/{repo}/issues/comments/<comment-id> -f body=…`.
- **Rollout:** the checklist of the 13 steps. Tick a step `- [x]` once its done-line (the step's "Done when") holds. Mark one that can't apply `- [-] … (n/a: why)`, such as no PR for a config change.
- **Log:** one dated comment per step: `YYYY-MM-DD step N: <what happened>`.
- **Open questions:** each is its own comment starting `**Open question:**`, so anyone can answer it in a reply.
- **Needs human:** when a step needs a human, comment `**Needs human:** <what, in plain words>` and swap `ready-for-agent` for `ready-for-human`. Swap back once it's handled.
- **Research before asking a human.** Before flagging **Needs human** or posting an open question, try to answer it from the code, data, docs and earlier logs - up to three rounds, each logged on the issue. Flag a human if it's still open after three rounds, or if it's inherently human: approvals, deploys, prod writes, spend, a merge the merge policy gives a human, or a requester's intent no data shows. Otherwise, **bias to doing**: log the call with its evidence, and move on.
- **Blocked:** use GitHub's native dependencies. Start a ticket only once every blocker is closed. To add an edge, get the blocker's database id with `gh api repos/{owner}/{repo}/issues/<blocker> --jq .id`, then link it with `gh api -X POST repos/{owner}/{repo}/issues/<n>/dependencies/blocked_by -F issue_id=<id>`.
- **Closing:** the issue closes in step 13, under either merge policy. The PR body says `Refs #<n>`, so merging the fix leaves the ticket open through deploy and monitoring.
- **Local files are scratch.** Every agent briefed on the ticket keeps its scripts, data, reviews and notes under `<scratchpad>/<NN-slug>/`, so parallel agents keep their files apart. Name that path in every brief; step 11 deletes it.

### Step labels

The issue wears one `runbook:<NN>-<step>` label: the first unticked Rollout step, so the issue list shows where every ticket stands. The checklist stays the record; the label mirrors it.

To advance, swap the label for the next step that applies, skipping `- [-]` steps: `gh issue edit <n> --remove-label runbook:03-implement --add-label runbook:04-reviews`. Remove the last label once step 13 is done. A closed issue still wearing one has work left.

Create the labels once per repo, before its first ticket - the step labels, plus the `ready-for-agent` and `ready-for-human` pair that Needs human swaps. If `gh label list --search runbook:` comes back empty, run:

```sh
for step in 01-plan 02-workspace 03-implement 04-reviews 05-cleanup 06-test 07-pr \
            08-sign-off 09-deploy 10-monitor 11-teardown 12-comment-cleanup 13-human-review; do
  gh label create "runbook:$step" --color ededed --force
done
gh label create ready-for-agent --force && gh label create ready-for-human --force
```

If the repo has `docs/agents/issue-tracker.md` or `docs/agents/triage-labels.md`, its commands and label names win.

## Tiers

Step 1 names the tier with a one-line reason. The PR body (for Research, the findings comment) repeats it, so the human sees it.

- **Small:** clear cause, about one file, no shared code.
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
| 6 Test | skip if the diff is unchanged since step 3 | skip if the diff is unchanged since step 3 | the dry-run output matches the plan's expected result | the hypothesis test is re-run from scratch and gives the same result |
| 7 PR | as written | as written | n/a, unless a script or config lives in a repo | n/a. Post a `## Findings` comment on the issue: the answer, the evidence, what is still inferred, and suggested follow-up tickets |
| 8 Sign-off and merge | as written | as written | a human yes on the exact command and its dry-run output | a human reads the findings and decides which follow-ups get opened |
| 9 Deploy | as written | as written | run it: baseline first, inside the window, alone | n/a |
| 10 Monitor | as written | as written | also verify the intended effect: rows, state, config live | n/a |
| 11 Teardown | as written | as written | teardown also deletes the one-off scripts | as written |
| 12 Comment cleanup | as written | as written | n/a, unless a script got committed | n/a |
| 13 Human review | as written | as written | as written | n/a: step 8's read of the findings is the review |

For any ticket that changes prod, steps 8 to 10 run in full: the human yes, the baseline, the window and the monitoring always happen.

## Steps

### 1. Research and plan - `runbook:01-plan`

Read and claim the ticket. Research it: read the code, the data and the live systems, and find the root cause with evidence.

Post the plan comment: the problem, the proven cause, what's still inferred, the smallest fix, the blast radius, the test plan, the release and monitoring plan, open questions, and the tier with its reason.

Research notes are scratch. What the next agent needs from them goes in the log.

Done when every plan section is filled, the cause is proven by evidence or marked inferred, and the tier is named.

### 2. Workspace - `runbook:02-workspace`

Make a fresh worktree on `<prefix>/<NN-slug>` off `origin/main` of the repo the fix lands in. From the repo root, after adding `.worktrees/` to `.git/info/exclude` if it's missing:

```sh
git fetch origin && git worktree add .worktrees/<NN-slug> -b <prefix>/<NN-slug> origin/main
```

Done when a log comment names the new worktree.

### 3. Implement - `runbook:03-implement`

Brief an implementor subagent on the strongest available model, at the tier's reasoning effort. It:

- works test-first by TDD - test-driven development in `~/context/harness/guides/programming.md`, regression test first
- runs the typechecker and single test files as it goes, and the full suite once at the end
- commits to the ticket branch, under the golden rules

Done when the fix is committed and the regression test and the full suite pass.

### 4. Reviews - `runbook:04-reviews`

Run independent agent reviews of the diff and save each to `<scratchpad>/<NN-slug>/reviews/`. The raw reviews stay local; only the answers to their findings reach the log.

- **Correctness:** a bug hunt over the diff - logic errors, unhandled and edge cases, and breaks of the repo's agent rules. Use the harness's built-in code review where it has one.
- **Spec and standards:** `/mattpocock-skills:code-review` against the ticket and plan.
- **Smallest fix:** `/ponytail:ponytail-review`.
- **Live data and blast radius:** does the fix hold against prod data and live state, and what else does it touch?

Done when every finding is fixed, or answered with a one-line reason in the log.

### 5. Cleanup - `runbook:05-cleanup`

Sweep what this ticket made stale:

- **Comments:** ones describing the old behaviour, leftover TODOs and debug notes, and commented-out code from this diff.
- **Docs:** README, ADRs, `CONTEXT.md` and agent rules file sections the change made wrong.
- **Context:** plan sections now false, superseded open questions, and dead-end scratch notes.

The sweep stays inside the ticket (golden rule 1): anything stale beyond its reach goes in the log as a finding.

**Write back.** For each thing the ticket taught you that the repo didn't say, ask in order:

1. **Can a change remove it?** A clearer error, a check that fails loudly, a fix. Make it if the ticket covers it; otherwise log it as a finding (golden rule 1).
2. **Does a home already hold this kind of thing?** A comment at the code, the unit's README, an ADR, the glossary. Put it there.
3. **Only then is it a leftover:** one line in the log.

Done when comments, docs and context have each been swept and every lesson is fixed, homed or logged, with a log line saying what went or "nothing stale".

### 6. Test - `runbook:06-test`

On the final diff, prove both:

- **It fixes the issue.** The regression test passes, and fails with the fix reverted, which proves it tests the bug. Where possible, also check against real prod data or a real fixture.
- **It breaks nothing else.** The repo's documented checks (named in its CI config or agent rules file: the full test suite and the linter) pass for every crate or package touched, and golden rule 3's blast-radius check is written up in the log.

If either fails, go back to step 3. When the tier skips this step, step 3's runs and step 4's blast-radius review stand in.

Done when both hold.

### 7. PR - `runbook:07-pr`

Push `<prefix>/<NN-slug>` and open a PR against `main`. Write the body with `/mattpocock-skills:pr`: `Refs #<n>`, the issue, the fix, how it was tested, the blast radius, the release and monitoring plan, the tier, and any other notes.

Done when the PR is open and its body says `Refs #<n>`.

### 8. Sign-off and merge - `runbook:08-sign-off`

- **`Merge: human`:** flag **Needs human**. The review is due within 2 working days of the PR opening, and never past 3 - chase the reviewer on day 2. A human approves and merges the PR. Change requests go back to step 3.
- **`Merge: agent`:** merge your own PR, now that step 4's reviews and step 6's tests have passed.

Either way, this sign-off covers the fix alone; step 13 reviews the rest.

Done when the PR is on `main`. For Operational, when the human yes is in the log. For Research, when the human's choice of follow-ups is in the log.

### 9. Deploy - `runbook:09-deploy`

Deploy under golden rules 4 to 6: rollback target and baseline first, then alone, inside the window.

Done when the deploy has finished.

### 10. Monitor - `runbook:10-monitor`

Monitor under golden rule 6, against the baseline. Check the service's heartbeat is still flowing - heartbeats under Logging in `~/context/harness/guides/programming.md`.

Done when the service is verified healthy with the change in it.

### 11. Teardown - `runbook:11-teardown`

Tell the requester it's live, in a comment on the issue. Then remove the worktree, the local branch and `<scratchpad>/<NN-slug>/`, reviews and research notes included. The issue, its comments and the PR stay as the record, and the issue stays open for step 13.

Done when the requester is told and none of the ticket's files are left on disk.

### 12. Comment cleanup - `runbook:12-comment-cleanup`

Run `/cleanup-comments` on the files the ticket's diff touched, in a fresh worktree on `<prefix>/<NN-slug>-comments` off `origin/main`.

It ships as its own PR, so the ticket's fix stays one fix (golden rule 1). Remove the worktree once the PR is open.

Done when the log links that PR, or says the scope needed no change.

### 13. Human review - `runbook:13-human-review`

A human reviews everything the ticket left behind: the comment-cleanup PR, the issue's log and plan, and a clean disk. The merge policy decides whether that review comes before the close or after it.

- **`Merge: human`:** unless the project settings say otherwise, flag **Needs human** for that review. The human merges the comment-cleanup PR, and fixes anything else in their own PR or a new ticket. Then close the issue with `gh issue close <n>` and remove the step label.
- **`Merge: agent`:** merge the comment-cleanup PR once the repo's checks pass, close the issue with `gh issue close <n>`, remove the step label, then flag **Needs human**. The human reviews the landed code after, and anything they find becomes a new ticket. `ready-for-human` on the closed issue marks the review still owed.

Done when the comment-cleanup PR is merged or closed, the issue is closed with no step label, and the human's review is in the log (`Merge: human`) or flagged as owed (`Merge: agent`).

## Golden rules for code

Every ticket ships under these rules. Exceptions need my say-so.

1. **One ticket, one fix.** A fix changes only what its ticket needs - no drive-by refactors, renames, formatting sweeps or bundled tickets. Note a second problem in the ticket's log as a finding, and open an issue for it only on my go-ahead.

2. **Smallest possible fix.** The step 4 smallest-fix review holds every diff to it.

3. **Prove it breaks nothing.** Before release, check the blast radius: grep every caller of each function you touched, run the tests and linter for every crate or package you touched, and write down what else could change (other services, integrations, stored rows) and why it won't. Shared code named in the project settings gets extra care.

4. **Release one at a time.** One ticket per deploy. Start the next deploy only once the last is verified healthy.

5. **Deploy inside the window.** Prod deploys run inside the project's deploy window, clear of its freeze, and never late on a Friday.

6. **Monitor after every release.** A finished dispatch isn't healthy yet. Watch logs, restarts and the ticket's own check, such as rows written or a key metric, until it's verified. Before dispatching, note the rollback target (the previous release) and snapshot a baseline: service state, throughput against the same hours the day before, one busy record spot-checked against its source, upstream dependencies, and background jobs. After the deploy, every system runs as well as before, or better. Anything below baseline or down blocks step 10 until it's restored (restart, rollback or fix). Old problems count too; only the outages the project settings list as confirmed expected are exempt.

7. **Prod writes are human-approved.** DB writes are dry-run in `BEGIN … ROLLBACK` first and need my yes. So do prod config, deploys and prod one-off jobs.

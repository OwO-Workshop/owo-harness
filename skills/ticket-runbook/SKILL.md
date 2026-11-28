---
name: ticket-runbook
description: "Ticket runbook: the 13 steps every ticket (a GitHub issue) runs, sized by tier (Small, Standard, Operational, Research), under the golden rules for code. Use whenever you work a ticket, or need to know how cleanup is done."
---

# Ticket runbook

Every ticket is a GitHub issue, and runs these 13 steps in order. The `## Rollout` checklist in its plan comment tracks them: tick a step `- [x]` once its done-line holds, and mark one that can't apply `- [-] … (n/a: why)`, such as no PR for a config change. Every step also gets a log comment on the issue. If the project keeps a living doc, sync it after every step.

**Project settings** are in the project's agent rules file, under "Ticket runbook": the service, deploy window, freeze, shared code that needs extra care, outages confirmed as expected, and any change to step 13's human review. If that section is missing, settle it with the user and add it before step 9.

**Branches** are `<prefix>/<NN-slug>`, where `<prefix>` is the user's `<username>` from `~/context/harness/rules/AGENTS.md`, and `<NN>` is the issue number. If it names no prefix, ask once.

## The ticket

The ticket is a GitHub issue among the repo's GitHub issues, handed over as a number or a URL. Handed anything else, such as a file or a pasted description, ask for the issue or for a go-ahead to open one. Everything about the ticket lives on GitHub, so one read gives the next agent all of it: `gh issue view <n> --comments`.

- **Plan:** one comment on the issue that starts `## Plan` and ends with the `## Rollout` checklist of the 13 steps. As the plan changes, edit that comment (`gh api -X PATCH repos/{owner}/{repo}/issues/comments/<comment-id> -f body=…`), so there is always one plan.
- **Log:** one dated comment on the issue per step: `YYYY-MM-DD step N: <what happened>`.
- **Open questions:** each is its own comment starting `**Open question:**`, so anyone can answer it in a reply.
- **Status:** the issue's assignee, labels and state. Claim the ticket before any other write: `gh issue edit <n> --add-assignee @me`. Open means in progress; closed means resolved.
- **Step label:** the issue carries one `runbook:<NN>-<step>` label, the step it's on, so the issue list shows where every ticket stands. Add `runbook:01-plan` when you claim it. Each time a step's done-line holds, swap its label for the next step's that applies (`gh issue edit <n> --remove-label runbook:03-implement --add-label runbook:04-reviews`), skipping steps marked `- [-]`. Remove the last label once step 13 is done, so a closed issue still wearing one has work left. The label only points at the first unticked Rollout step; the checklist stays the record, and `ready-for-agent` / `ready-for-human` say whose turn it is.
- **Needs human:** whenever a step needs a human, comment `**Needs human:** <what, in plain words>` and swap the `ready-for-agent` label for `ready-for-human`. Swap the labels back once it's handled.
- **Blocked:** GitHub's native dependencies. Add an edge with `gh api -X POST repos/{owner}/{repo}/issues/<n>/dependencies/blocked_by -F issue_id=<id>`, where `<id>` is the blocker's database id (`gh api repos/{owner}/{repo}/issues/<blocker> --jq .id`). Start a ticket only once every blocker is closed.
- **Closing:** the issue closes in step 13, after the human's final review - never earlier. The PR body says `Refs #<n>`, not `Closes #<n>`, so merging the fix doesn't close the ticket early.
- **Local files are scratch.** They live under `<scratchpad>/<NN-slug>/` and teardown deletes them.

**Labels are created once per repo**, before its first ticket. If `gh label list --search runbook:` comes back empty, run:

```sh
for step in 01-plan 02-workspace 03-implement 04-reviews 05-cleanup 06-test 07-pr \
            08-sign-off 09-deploy 10-monitor 11-teardown 12-comment-cleanup 13-human-review; do
  gh label create "runbook:$step" --color ededed --force
done
```

If the repo has `docs/agents/issue-tracker.md` or `docs/agents/triage-labels.md`, its commands and label names win.

## Tiers

Step 1 names the tier with a one-line reason, and the PR body (for Research, the findings comment) repeats it so the human sees it. Where a tier's cell differs from the step, the cell replaces that part of the step and its done-line; an n/a cell marks the step `- [-]`.

- **Small:** clear cause, about one file, no shared code.
- **Standard:** everything else with a diff. Touching the shared code the project settings name always makes it Standard.
- **Operational:** no code change: a config change, DB write, one-off job, restart or backfill. If it turns out to need code, it becomes Small or Standard and restarts at step 2.
- **Research:** the ticket answers a question and changes nothing.
  - Research is read-only on prod. If testing a hypothesis needs a prod write or a one-off job, that part is its own Operational ticket.
  - Research ends at findings. The follow-up tickets they suggest open only on my go-ahead (golden rule 1).
  - The step 4 reviewer is briefed to break the conclusion, because a research agent handed a hypothesis tends to confirm it.

| Step | Small | Standard | Operational | Research |
|------|-------|----------|-------------|----------|
| 1 Research and plan | as written | as written | the plan also holds the exact command, SQL or config diff, its dry-run, its expected result, and its undo (or says "irreversible") | the plan holds the question, the hypotheses, and for each one what evidence would prove or disprove it and how it gets tested |
| 2 Workspace | as written | as written | n/a, unless a script gets committed | n/a, unless a repro or prototype needs a throwaway worktree |
| 3 Implement | strongest model, low reasoning effort | strongest model, medium reasoning effort | write the script or SQL, then dry-run it (`BEGIN … ROLLBACK`, `--dry-run`, staging) | one research agent (strongest model, high reasoning effort) gathers evidence, then tests each hypothesis for real: a repro, a query, a replay or a prototype |
| 4 Reviews | one agent: correctness, smallest fix, blast radius | all four, in parallel | one agent: does it do only what the plan says, and what else does it touch | one independent agent tries to disprove the conclusion and checks every claim against its evidence |
| 5 Cleanup | the step 4 agent does it | a separate pass | docs and context only | context only: dead-end notes and throwaway scripts go |
| 6 Test | skip if the diff is unchanged since step 3 | skip if the diff is unchanged since step 3 | the dry-run output matches the plan's expected result | the hypothesis test is re-run from scratch and gives the same result |
| 7 PR | as written | as written | n/a, unless a script or config lives in a repo | n/a. Post a `## Findings` comment on the issue: the answer, the evidence, what is still inferred, and suggested follow-up tickets |
| 8 Human sign-off | as written | as written | a human yes on the exact command and its dry-run output | a human reads the findings and decides which follow-ups get opened |
| 9 Deploy | as written | as written | run it: baseline first, inside the window, alone | n/a |
| 10 Monitor | as written | as written | also verify the intended effect: rows, state, config live | n/a |
| 11 Teardown | as written | as written | teardown also deletes the one-off scripts | as written |
| 12 Comment cleanup | as written | as written | n/a, unless a script got committed | n/a |
| 13 Human review | as written | as written | as written | n/a: step 8's read of the findings is the review |

For any ticket that changes prod, steps 8 to 10 never shrink: the human yes, the baseline, the window and the monitoring always happen.

## Steps

1. **Research and plan.** Read the ticket with `gh issue view <n> --comments` and claim it. Research the issue: read the code, the data and the live systems, and find the root cause with evidence. Post the plan comment, covering the problem, the proven cause, what is still inferred, the smallest fix, the blast radius, the test plan, the release and monitoring plan, open questions, and the tier with its reason. Research notes are scratch; what the next agent needs from them goes in the log. Done when every section of the plan is filled, the cause is proven by evidence or marked inferred, and the tier is named.
2. **Workspace.** Make a fresh worktree on `<prefix>/<NN-slug>` off `origin/main` of the repo the fix lands in. From the repo's root, that's `git fetch origin && git worktree add .worktrees/<NN-slug> -b <prefix>/<NN-slug> origin/main`, with `.worktrees/` listed in `.git/info/exclude`. Done when a log comment names the new worktree.
3. **Implement.** Brief an implementor subagent on the strongest available model, at the tier's reasoning effort. It works test-first with `/mattpocock-skills:tdd`: a regression test that fails on `main` and passes with the fix. It runs the typechecker and single test files as it goes, the full suite once at the end, commits to the ticket branch, and follows the golden rules. Done when the regression test and the full suite pass.
4. **Reviews.** Run independent agent reviews of the diff and save each to `<scratchpad>/<NN-slug>/reviews/`. The raw reviews stay local; only the answers to their findings reach the log.
   - Correctness: a bug hunt over the diff - logic errors, unhandled cases and edge cases, and breaks of the repo's agent rules. Use the harness's built-in code review where it has one.
   - Spec and standards: `/mattpocock-skills:code-review` against the ticket and plan.
   - Smallest fix: `/ponytail:ponytail-review`.
   - Live data and blast radius: does the fix hold against prod data and live state, and what else does it touch?

   Done when every finding is fixed, or answered with a one-line reason in the ticket's log.
5. **Cleanup.** Run the cleanup pass below. Done when comments, docs and context have each been swept, with a log line saying what went or "nothing stale".
6. **Test.** On the final diff, prove both things:
   - **It fixes the issue.** The regression test passes, and it fails with the fix reverted, which proves it tests the bug. Where possible, also check against real prod data or a real fixture.
   - **It breaks nothing else.** The repo's documented checks (its CI config or agent rules file names them: the full test suite and the linter) pass for every crate or package touched, and the blast-radius check from golden rule 3 is written up.

   If either fails, go back to step 3. When the tier skips this step, step 3's runs and step 4's blast-radius review stand in. Done when both hold.
7. **PR.** Push `<prefix>/<NN-slug>` and open a PR against `main`. Write the body with `/mattpocock-skills:pr`. The body says `Refs #<n>` and covers the issue, the fix, how it was tested, the blast radius, the release and monitoring plan, the tier, and any other notes. Done when the PR is open and its body says `Refs #<n>`.
8. **Human sign-off and merge.** Flag **Needs human** on the ticket. The review is due within 2 working days of the PR opening and never past 3; chase the reviewer on day 2. A human approves and merges the PR; agents never merge. This sign-off is on the fix alone; step 13 reviews the rest. Change requests go back to step 3. Done when the PR is on `main`, for Operational, when the human yes is in the log, or for Research, when the human's choice of follow-ups is in the log.
9. **Deploy.** Deploy under golden rules 4 to 6: rollback target and baseline first, then alone, inside the window. Done when the deploy has finished.
10. **Monitor.** Monitor under golden rule 6, against the baseline. Done when the service is verified healthy with the change in it.
11. **Teardown.** Tell the requester in a comment on the issue, then run the teardown below. The issue stays open for step 13. Done when the requester is told and none of the ticket's files are left on disk.
12. **Comment cleanup.** Run `/cleanup-comments` on the files the ticket's diff touched, in a fresh worktree on `<prefix>/<NN-slug>-comments` off `origin/main`: it clears the comments and brings every docstring up to date. It ships as its own PR, which keeps the ticket's fix one fix (golden rule 1). Remove the worktree once the PR is open. Done when the ticket's log links that PR, or says the scope needed no change.
13. **Human review.** Unless the project settings say otherwise, flag **Needs human** for the final review of everything the ticket left behind: the comment-cleanup PR, the issue's log and plan, and nothing left on disk. The human merges the comment-cleanup PR, and fixes anything else they want changed in their own PR or a new ticket. Then close the issue with `gh issue close <n>` and remove the step label. Done when the comment-cleanup PR is merged or closed, the human's review is in the log, and the issue is closed with no step label.

## Cleanup

Step 5 sweeps what this ticket made stale or unneeded. It stays inside the ticket, per golden rule 1: anything stale outside its reach goes in Findings, not in the diff.

- **Comments:** ones that describe the old behavior, leftover TODOs and debug notes, and commented-out code from this diff.
- **Docs:** README, ADRs, `CONTEXT.md` and agent rules file sections the change made wrong.
- **Context:** plan comment sections that are now false, open questions that got superseded, and scratch notes that were dead ends.

## Teardown

Step 11 removes the worktree, the local branch and the ticket's scratch files, reviews and research notes included. The issue, its comments and the PR stay as the record.

## Every step

- **Scratch files are per ticket.** Every agent briefed on a ticket keeps its scripts and data under `<scratchpad>/<NN-slug>/`. Agents running in parallel otherwise overwrite each other's files. Name it in every brief.
- **Research before asking a human.** Before flagging **Needs human** or posting an open question, try to answer it yourself from the code, data, docs and earlier logs. Allow up to three research rounds. Log each round on the issue. Flag a human only if it's still unanswered after three rounds, or if it's inherently human: approvals, merges, deploys, prod writes, spend, or a requester's intent that no data shows. Otherwise use your best judgment, log the call and its evidence, and move on.

## Golden rules for code

Every ticket ships under these rules. No exceptions without my say-so.

1. **One ticket, one fix.** A fix changes only what its ticket needs. No drive-by refactors, renames, formatting sweeps or bundled tickets. If you find a second problem, note it in the current ticket's log and Findings, and open an issue only on my go-ahead.
2. **Smallest possible fix.** The step 4 smallest-fix review holds every diff to it.
3. **Prove it breaks nothing.** Before release, also check the blast radius: grep every caller of each function you touched, and run the tests plus the linter for every crate or package you touched. Write down what else could change, such as other services, integrations or stored rows, and why it won't. A change to the shared code the project settings name gets extra care.
4. **Release one at a time.** One ticket per deploy. Don't start the next deploy until the last one is verified healthy.
5. **Deploy inside the window.** Prod deploys run only inside the project's deploy window and stay clear of its freeze. No deploys late on Fridays.
6. **Monitor after every release.** A finished dispatch doesn't mean healthy. Watch logs, restarts and the ticket's own check, such as rows written or a key metric, until it's verified. Before deploying, note the rollback target: the previous release.
   - **Every deploy ends with every system running, as well as before or better.** Before dispatching, snapshot a baseline: service state, throughput against the same hours the day before, one busy record spot-checked against its source, upstream dependencies, and background jobs. After the deploy, compare against it. Anything below baseline or down blocks step 10. Restore it (restart, rollback or fix) before the deploy counts as done. A problem that predates the deploy still counts; only the outages the project settings list as confirmed expected are exempt.
7. **Prod writes and merges are human-approved.** Agents commit and push only their own `<prefix>/<NN-slug>` branch, and never merge. DB writes are dry-run in `BEGIN … ROLLBACK` first and need my yes. The same goes for prod config, deploys and prod one-off jobs.

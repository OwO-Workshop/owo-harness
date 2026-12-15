---
name: drive-to-clean-slate
description: "Drive to clean slate: run authored tickets and PRs in parallel subagent waves to zero. Use to work a backlog or open queue."
---

# Drive to clean slate

The push behind RULE-018 (`guides/workflow.md`): a **clean slate**, no open issues or PRs authored by the current GitHub user, is the standing goal. This skill drives the repo there and keeps driving. Work the repo the arguments name, or the current one.

You are the **driver** (RULE-009, RULE-052): you survey, dispatch non-colliding ready tickets continuously, serialize merges when needed, and re-survey as each slot clears. Subagents execute every ticket. Stop only at a clean slate or when the user says stop.

**A ticket is a go-ahead.** Humans shape tickets before they are filed; after that, agents finish them with no further input (RULE-010). Open questions are answered by research, then by making the call and logging it (RULE-011, `ticket-runbook`'s research-before-asking rule).

**Merge & deploy authority.** Follow `RULE-013` and `Merge vs. deploy authority` in `guides/workflow.md`: under **Free rein**, land PRs continuously once reviews and checks pass; deploys remain human-gated (golden rule 7) unless repo `## Ticket runbook` settings explicitly opt in with `- Autonomous deploy: yes`. Park a ticket only when the user, `RULE-013`, or deploy authority reserves its next step for a human; the drive continues around parked items.

## 1. Survey

Run `tools/ticket/ticket.sh survey` from the plugin root with `--repo owner/repo`. It returns the authenticated login and paginated authored issues and PRs. Use `--include-others` only on explicit instruction to widen scope. Keep the same login and scope through wrap-up. Stop on failed reads. Use `gh issue view` and `gh pr view` for details on the returned numbers. Linked work outside scope is read-only dependency evidence.

Report reassigned items and other runs' claims as blocked. Do not dispatch, merge, close or change them. Recheck before acting.

Classify each in-scope issue and PR:

- **Ready:** every blocker closed and not currently assigned to an active subagent.
- **Active:** currently running in a subagent worktree (track its branch and owned file set).
- **Blocked:** waiting on an open blocker.
- **Parked:** a step is reserved for a human by user instruction, `RULE-013`, or deploy authority (`guides/workflow.md`).

An eligible PR with no ticket gets one filed via `ticket.sh file` first (`RULE-006`), then enters the survey.

## 2. Select dispatchable tickets

Select every **Ready** ticket whose owned file set has zero overlap with any **Active** worktree or any lower-numbered ticket already selected in this pass (`RULE-053`). On a file collision, keep the lower issue number and hold the higher one until the colliding worktree closes.

## 3. Dispatch

In one message, start one subagent per newly selected ticket in parallel (`RULE-007`). Each brief holds:

- the ticket number, requiring exclusive `ticket.sh claim <n> --driver <driver-actor>` before writes (actor identity auto-resolves; `step`/`tick` auto-renew the lease), with instructions to run `ticket-runbook` end to end, resolve open questions itself (`RULE-011`), and follow the repo's merge and deploy authority (`RULE-013` in `guides/workflow.md`);
- its own worktree and scratch path `<scratchpad>/<NN-slug>/` (`RULE-034`);
- every other **Active** agent, its branch, and its owned files;
- the step 8 merge-train handoff (`skills/ticket-runbook/SKILL.md`): on repos with a GitHub Merge Queue, enqueue directly; on parallel repos without a Merge Queue (Mode 2), stop at PR-ready (step 7 open + checks green + step 4 reviews complete) and hand off to the driver for serialized merge;
- what to report back: **PR-ready** (Mode 2 handoff), **closed**, or **parked** with the exact gate.

## 4. Continuous DAG loop

Process each subagent completion immediately — keep dispatching around slow tickets instead of waiting for a full wave barrier (`RULE-053`):

1. **PR-ready handoff (Mode 2):** recheck PR author and assignees, transfer ownership via `ticket.sh handoff <n> --driver <driver-actor> --to <driver-actor> --reason "merge train"` (incrementing `lease_epoch` to fence the subagent), rebase/update and merge the PR serially per `RULE-013` (hand back to the subagent on merge conflicts), then complete teardown/close (`ticket-close.sh` auto-releases `refs/owo/claims/<n>`).
2. **Release slot:** once a ticket is merged/closed or parked, remove its worktree and owned file set from **Active**.
3. **Re-survey & refill:** immediately re-run steps 1–3 so newly unblocked or non-colliding tickets (including any tickets filed mid-run) dispatch as soon as their slot opens.

## Done when

Repeat the same survey. Cite the login, scope and both zero counts for a clean slate. Report blocked or claimed items separately with reasons. Never count those as resolved.

If only blocked or parked items remain, report them in an artifact (RULE-041): each item, its gate, and the one action that clears it. Resume from step 1 as each gate clears.

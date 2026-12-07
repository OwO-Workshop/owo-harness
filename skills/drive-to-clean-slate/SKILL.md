---
name: drive-to-clean-slate
description: "Drive to clean slate: work every open ticket and PR in parallel waves, one subagent per ticket running ticket-runbook, until no open issues or PRs remain. Use when there are open tickets to work, when asked to work through the backlog or tickets, or to get a repo to a clean slate."
---

# Drive to clean slate

The push behind RULE-018 (`guides/workflow.md`): a **clean slate**, no open issues and no open PRs, is the standing goal. This skill drives the repo there and keeps driving. Work the repo the arguments name, or the current one.

You are the **driver** (RULE-009, RULE-052): you survey, cut waves, dispatch and re-survey. Subagents do every ticket. You stop only at a clean slate or when the user says stop.

**A ticket is a go-ahead.** Humans shape tickets before they are filed; after that, agents finish them with no further input (RULE-010). Open questions are answered by research, then by making the call and logging it (RULE-011, `ticket-runbook`'s research-before-asking rule).

**Full dominion.** The drive and its subagents merge and deploy without asking. Only two things hold that back: an explicit instruction from the user, or the repo's merge rules (RULE-013, the repo's "Ticket runbook" settings, such as a critical-path file under Restrictive or Branch dominion that needs a human to read the diff).

## 1. Survey

```sh
gh issue list --state open --limit 500 --json number,title,labels
gh pr list --state open --limit 500 --json number,title,headRefName,closingIssuesReferences
```

Every open issue and PR is in scope:

- **Ready:** every blocker closed. It joins this wave.
- **Blocked:** waiting on an open ticket. It joins a later wave.
- **Parked:** the user or the repo's merge rules reserve a step for a human (see Full dominion). It waits for the human; the drive goes on around it.

An open PR with no ticket gets one: file it (RULE-006), then it is ready.

## 2. Cut the wave

The wave is every ready item (RULE-053). Two that touch the same files go in different waves: keep the lower number, and the other joins the next wave.

## 3. Dispatch

In one message, start one subagent per ticket in the wave, so they run in parallel (RULE-007). Each brief holds:

- the ticket number, and the instruction to run `ticket-runbook` on it end to end, deciding open questions itself (RULE-011) and merging and deploying under Full dominion;
- its own worktree and scratch path `<scratchpad>/<NN-slug>/` (RULE-034);
- the other agents in this wave, with their branches and the files they own;
- what to report back: closed, or parked with the gate that stopped it.

## 4. Land the wave

Wait for every subagent in the wave to report, then go back to step 1. Tickets filed during the wave are part of the next survey.

## Done when

Both step 1 lists are empty: a clean slate. Cite the two empty command outputs.

If only parked items remain, report them in an artifact (RULE-041): each item, its gate, and the one action that clears it. Then go back to step 1 as each gate clears.

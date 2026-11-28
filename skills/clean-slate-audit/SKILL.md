---
name: clean-slate-audit
description: "Clean slate audit: measure how far a repo is from a clean slate (no open PRs, no open issues), sort every open issue and PR into one bucket with evidence, and propose the shortest way back. Use for a clean slate audit, when asked how far a repo is from a clean slate, or to triage open issues and PRs."
---

# Clean slate audit

A **clean slate** is a repo with no open PRs and no open issues. We always work toward it: finishing, implementing or closing what's open comes before opening anything new, because open work piles up into a messy, convoluted codebase.

This audit measures the distance and proposes the shortest way back. It's a report of suggestions - the human uses or ignores each one. It changes nothing on GitHub until the human says yes to a specific item (step 4).

**The repo** is the one the arguments name, or the current one. Keep scratch files under `<scratchpad>/clean-slate-audit/`.

## 1. Gather

Pull every open issue and PR:

```sh
gh issue list --state open --limit 1000 \
  --json number,title,labels,assignees,createdAt,updatedAt,closedByPullRequestsReferences,body,comments
gh pr list --state open --limit 1000 \
  --json number,title,labels,isDraft,createdAt,updatedAt,headRefName,closingIssuesReferences,reviewDecision,mergeable,statusCheckRollup,latestReviews
```

For each issue, also read its blockers: `gh api repos/{owner}/{repo}/issues/<n>/dependencies/blocked_by`. Note each item's age, last activity, labels (the `runbook:NN-*` step label and `ready-for-agent` / `ready-for-human` most of all), assignee, and linked PRs.

Done when every open issue and PR has a row in your scratch notes with those fields filled.

## 2. Bucket

Put every item in exactly one bucket, with the evidence that puts it there. Read the code and `git log` on `main` before calling anything fixed or stale.

**Issues:**

- **Finish** - in flight: it has a step label, an assignee or a linked PR. Name its runbook step and what's blocking it (an open blocker, a pending human sign-off, a failing check).
- **Implement** - still valid and not started. Give its `/ticket-runbook` tier (Small, Standard, Operational, Research) with a one-line reason.
- **Merge into #N** - a duplicate of, or overlaps, another open item. Name which and why.
- **Close** - stale, already fixed, or superseded. Cite the commit, PR or ticket that proves it.
- **Needs human** - only a human can decide: intent, priority, spend, or a call no code or data settles.

**PRs:**

- **Ready for human review** - checks green, no conflicts, no open change requests.
- **Needs changes** - failing checks, conflicts or unanswered change requests. Name them.
- **Stale** - no activity in weeks, or its issue is closed or superseded. Say which.

Done when every item from step 1 has one bucket and a piece of evidence you could link to.

## 3. Report

Post nothing - hand the report back. Three parts:

1. **Distance:** open issues, open PRs, and the oldest open item with its age.
2. **Items:** one line each - `#N <title> - <bucket> - <evidence>`.
3. **Order:** the sequence that shrinks the count fastest. Closes and merges first (one human yes each), then PRs ready for review, then finishes, then implements smallest tier first. Note which items unblock others.

Done when the count of items in the report matches the count from step 1, and each has a place in the order.

## 4. Act on a yes

Wait for the human. For each item they approve, do exactly what was approved - close, comment, label or hand to `/ticket-runbook` - and nothing beyond it. A PR merge stays with the human, as `/ticket-runbook`'s golden rule 7 says. Opening a new issue needs its own yes.

Done when every approved action is taken and reported back, one line each.

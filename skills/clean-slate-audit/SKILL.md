---
name: clean-slate-audit
description: "Clean slate audit: measure how far a repo is from a clean slate (no open PRs, no open issues), sort every open issue and PR into one bucket with evidence, and propose the shortest way back. Use for a clean slate audit, when asked how far a repo is from a clean slate, or to triage open issues and PRs."
---

# Clean slate audit

A **clean slate** is a repo with no open PRs and no open issues. We always work toward it - finishing or closing what's open comes before opening anything new, because open work piles up into a messy codebase.

This audit measures the distance and proposes the shortest way back. It's a report of suggestions, and GitHub stays untouched until the human says yes to a specific item (step 4).

**The repo** is the one the arguments name, or the current one.

**Scratch files** go under `<scratchpad>/clean-slate-audit/`.

## 1. Gather

Pull every open issue and PR:

```sh
gh issue list --state open --limit 1000 \
  --json number,title,labels,assignees,createdAt,updatedAt,closedByPullRequestsReferences,body,comments
gh pr list --state open --limit 1000 \
  --json number,title,labels,isDraft,createdAt,updatedAt,headRefName,closingIssuesReferences,reviewDecision,mergeable,statusCheckRollup,latestReviews
```

Read each issue's blockers:

```sh
gh api repos/{owner}/{repo}/issues/<n>/dependencies/blocked_by
```

For each item, note:

- age and last activity
- labels - the `runbook:NN-name` step label and `ready-for-agent` / `ready-for-human` most of all
- assignee
- linked PRs

Done when every open issue and PR has a row in your scratch notes with those fields filled.

## 2. Bucket

Put every item in exactly one bucket, with the evidence that puts it there.

Read the code and `git log` on `main` before calling anything fixed or stale.

**Issues:**

- **Finish** - in flight: it has a step label, an assignee or a linked PR. Name its runbook step and its blocker (an open blocker, a pending human sign-off, a failing check).
- **Implement** - still valid, not started. Give its `/ticket-runbook` tier with a one-line reason.
- **Merge into #N** - duplicates or overlaps another open item. Name which, and why.
- **Close** - stale, already fixed, or superseded. Cite the commit, PR or ticket that proves it.
- **Needs human** - only a human can decide: intent, priority, spend, or a call no code or data settles.

**PRs:**

- **Ready for human review** - checks green, no conflicts, no open change requests.
- **Needs changes** - failing checks, conflicts or unanswered change requests. Name them.
- **Stale** - no activity in weeks, or its issue is closed or superseded. Say which.

Done when every item from step 1 has one bucket and a piece of evidence you could link to.

## 3. Report

Hand the report back in three parts:

1. **Distance:** open issues, open PRs, and the oldest open item with its age.
2. **Items:** one line each - `#N <title> - <bucket> - <evidence>`.
3. **Order:** the sequence that shrinks the count fastest. Note which items unblock others.

The order runs:

1. Closes and merges - one human yes each.
2. PRs ready for review.
3. Finishes.
4. Implements, smallest tier first.

Then log the run. Append a dated entry to `~/context/audits/<project>.md` - one log per project, meaning one per distinct ticketing system. Create the file if it's missing. The entry holds:

- the date and `clean-slate-audit`
- daily or manual
- the distance: open issues, open PRs, oldest item
- the suggestions the human acted on - filled in at step 4

Done when the item count in the report matches step 1's, each item has a place in the order, and the log entry is appended.

## 4. Act on a yes

Wait for the human. For each item they approve, do exactly what was approved - close, comment, label, or hand to `/ticket-runbook`.

A PR merge stays with the human (`/ticket-runbook` golden rule 7). Opening a new issue needs its own yes.

Done when every approved action is taken, reported back one line each, and listed in the run's log entry.

---
name: drive-to-clean-slate
description: "Drive to clean slate: run authored tickets and PRs in parallel subagent waves to zero. Use to work a backlog or open queue."
---

# Drive to clean slate

The push behind RULE-018 (`guides/workflow.md`): a **clean slate**, no open issues or PRs authored by the current GitHub user, is the standing goal. This skill drives the repo there and keeps driving. Work the repo the arguments name, or the current one.

You are the **driver** (RULE-009, RULE-052): you survey, dispatch non-colliding ready tickets continuously, serialize merges when needed, and re-survey as each slot clears. Subagents execute every ticket. Stop only at a clean slate or when the user says stop.

**A ticket is a go-ahead.** Humans shape tickets before they are filed; after that, agents finish them with no further input (RULE-010). Open questions are answered by research, then by making the call and logging it (RULE-011, `ticket-runbook`'s research-before-asking rule).

**Merge & deploy authority.** Follow `RULE-013` and `Merge vs. deploy authority` in `guides/workflow.md`. Under **Free rein**, land reversible PRs continuously once reviews and checks pass; `VOICE-025` `One-way door` PRs still require human approval. Deploys remain human-gated (golden rule 7) unless repo `## Ticket runbook` settings opt in with `- Autonomous deploy: yes`. Park a ticket only when the user, `RULE-013`, or deploy authority reserves its next step for a human; the drive continues around parked items.

## 1. Survey

Run `tools/ticket/ticket.sh survey` from the plugin root with `--repo owner/repo`. It returns the authenticated login and paginated authored issues and PRs. Use `--include-others` only on explicit instruction to widen scope. Keep the same login and scope through wrap-up. Stop on failed reads. Use `gh issue view` and `gh pr view` for details on the returned numbers. Linked work outside scope is read-only dependency evidence.

Report reassigned items and other runs' claims as blocked. Do not dispatch, merge, close or change them. Recheck before acting.

Classify each in-scope issue and PR:

- **Ready:** every blocker closed and not currently assigned to an active subagent.
- **Active:** currently running in a subagent worktree (track its branch and owned file set).
- **Blocked:** waiting on an open blocker.
- **Parked:** a step is reserved for a human by user instruction, `RULE-013`, or deploy authority (`guides/workflow.md`).

An eligible PR with no ticket gets one filed via `ticket.sh file` first (`RULE-006`), then enters the survey.

After the survey, and again after every dispatch batch, completion, park, and status check, update the Clean Slate Tracker HTML artifact and print one wrap-safe (~50-col) top/bottom ruled tracker block. `N = closed_this_run + open_in_scope`. Never count foreign claims or reassigned items as closed.

```text
━━━━━━━━━━━━━━ Clean Slate Progress ━━━━━━━━━━━━━━
[🟩🟩🟩🟩🟩🟩🟩🟩🟦🟦🟦🟨🟨🟨🟨⬜⬜⬜⬜⬜] 8/20
🟩 8 closed · 🟦 3 active · 🟨 4 attn · ⬜ 5 hopper
Est Time: ~32m + human review

📄 <repo> Clean Slate Tracker
   open ~/.owo/artifacts/<repo>-clean-slate-tracker.html
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
```

- **Layout rules:** Keep the bar, count-only legend, `Est Time:`, one blank line, and `📄` artifact lines inside the top/bottom `━` divider lines. Use zero side borders (`│`), zero right-padding spaces, and zero `%` characters anywhere in the block.
- `🟩` Closed: merged or closed in this drive.
- `🟦` Active: currently worked in a subagent worktree (cite the current `runbook:*` step in the tracker artifact).
- `🟨` Needs Attention: waiting on the user (`ready-for-human`, `RULE-013` merge gate, deploy approval, or a user decision).
- `⬜` Hopper: queued for a file slot, or blocked on an open ticket.
- Keep any non-zero Active or Needs Attention bucket visible with at least one cell (always 20 cells total).
- **`Est Time:` rules (honest per `VOICE-026`, never fabricated):** show `0m (done)` when `active + needsAttention + hopper === 0`; show computed pace (`~Xm`, `~Xhr`, or `~X.Yhr`) from observed completions applied to remaining automated work (`active + hopper`), appending `+ human review` when `needsAttention > 0`; show `waiting on human (<n>)` when only `needsAttention > 0` remains; show `unknown` when no timing signal exists.
- **No inline Needs Attention dumps in chat (`VOICE-027`):** When the Clean Slate Tracker artifact is open, do not list Needs Attention PRs, tickets, or open questions inline as chat bullets. Keep chat to the single ruled progress block (pointing to the updated tracker artifact) plus a short 1-2 sentence status note.

### Clean Slate Tracker artifact

Maintain one continuously updated, self-contained strict-CSP HTML artifact (`PROG-025`: inline CSS and inline JS only, zero external network fetches, scripts, styles, fonts, or images). Treat all external GitHub titles, bodies, and branches as untrusted data (`RULE-038`): HTML-escape every rendered string, allow `https://` links only, and update DOM nodes via `textContent`/`.value` (never `innerHTML`). Update the same file in place on every **survey**, **dispatch**, **park**, and **completion** and open/refresh it with:

```sh
tools/artifact/artifact.sh open "<repo> Clean Slate Tracker" <file>
```

Reusing `"<repo> Clean Slate Tracker"` overwrites the same stored path and respects `artifact.sh`'s 30-second quiet-repeat window. Place `📄 <repo> Clean Slate Tracker` and the open command returned by `artifact.sh` inside the ruled progress block, preceded by one blank line after `Est Time:` and strictly before the closing `━` rule.

The tracker HTML must include:

1. **Live progress block:** current 20-cell `🟩🟦🟨⬜` bar, counts (`closed`, `active`, `attn`, `hopper`), `Est Time:`, and revision/timestamp anchor.
2. **Closed / Active / Needs Attention / Hopper tracker table:** ticket/PR links, current `runbook:*` step, branch, owned files or collision hold, blockers, and exact gate + decision owner.
3. **Interactive Open Questions cards** for every Needs Attention item: concise gate context, selectable radio options (marking the recommendation and reversibility when relevant), an optional free-text note input, and a one-click **Copy Answers for Chat** button (inline JS formatting all selected answers + notes for direct paste back into chat, with `navigator.clipboard.writeText` and a visible fallback textarea).

## 2. Select dispatchable tickets

Select every **Ready** ticket whose owned file set has zero overlap with any **Active** worktree or any lower-numbered ticket already selected in this pass (`RULE-053`). On a file collision, keep the lower issue number and hold the higher one until the colliding worktree closes.

Parallelize two Ready tickets only when landing them in reverse order still holds. If ticket B relies on a guarantee introduced by ticket A, including across disjoint files, encode `ticket.sh block <B> <A>` and hold B.

## 3. Dispatch

In one message, start one subagent per newly selected ticket in parallel (`RULE-007`). Each brief holds:

- the ticket number, requiring exclusive `ticket.sh claim <n> --driver <driver-actor>` before writes (actor identity auto-resolves; `step`/`tick` auto-renew the lease), with instructions to run `ticket-runbook` end to end, resolve open questions itself (`RULE-011`), and follow the repo's merge and deploy authority (`RULE-013` in `guides/workflow.md`);
- its own worktree and scratch path `<scratchpad>/<NN-slug>/` (`RULE-034`);
- every other **Active** agent, its branch, and its owned files;
- the step 8 merge-train handoff (`skills/ticket-runbook/SKILL.md`): on repos with a GitHub Merge Queue, enqueue directly; on parallel repos without a Merge Queue (Mode 2), stop at PR-ready (step 7 open + checks green + step 4 reviews complete) and hand off to the driver for serialized merge;
- a conversation-free handoff note on every PR-ready or parked exit: outcome, remaining gate, and the check that proves it;
- a thrashing trigger: if a worker repeatedly rediscovers the same constraint or loses the target outcome, spawn a fresh worker on a narrower sub-question instead of watching raw context percent;
- what to report back: **PR-ready** (Mode 2 handoff), **closed**, or **parked** with the exact gate.

Update the Clean Slate Tracker artifact and print the ruled progress block after the dispatch batch.

## 4. Continuous DAG loop

Process each subagent completion immediately — keep dispatching around slow tickets instead of waiting for a full wave barrier (`RULE-053`):

1. **PR-ready handoff (Mode 2):** recheck PR author and assignees, transfer ownership via `ticket.sh handoff <n> --driver <driver-actor> --to <driver-actor> --reason "merge train"` (incrementing `lease_epoch` to fence the subagent), rebase/update and merge the PR serially per `RULE-013` (hand back to the subagent on merge conflicts), then complete teardown/close (`tools/ticket/ticket.sh close` auto-releases `refs/owo/claims/<n>`).
2. **Release slot:** once a ticket is merged/closed or parked, remove its worktree and owned file set from **Active**.
3. **Re-survey & refill:** immediately re-run steps 1–3 so newly unblocked or non-colliding tickets (including any tickets filed mid-run) dispatch as soon as their slot opens.
4. **Assembled-system check:** after a wave lands, run an integration check on the combined state before declaring the wave clear. Do this whenever parallel tickets implemented opposite sides of an interface behind test doubles.
5. **Quality gate:** follow `guides/audits.md`. Pause new feature dispatch when revert rate exceeds 10%, or when there are `>= 2` reverts in 7 days, or `>= 3` unratcheted repeat findings. Audit spec direction and accepted evidence before tightening human merge gates.
6. **Thrashing recovery:** if a worker hits repeated retries or CI failures without narrowing the root cause, pause dispatch on that ticket, capture a conversation-free handoff note, and surface it under Needs Attention in the Clean Slate Tracker artifact with the one action that unblocks it.

Update the Clean Slate Tracker artifact and print the ruled progress block after every completion or park event.

## Done when

Repeat the same survey. Cite the login, scope and both zero counts for a clean slate. Report blocked or claimed items separately with reasons. Never count those as resolved.

If only blocked or parked items remain, update the Clean Slate Tracker artifact (`RULE-041`) with each item's gate, named decision owner, interactive Open Questions card, and one clearing action - do not list those Needs Attention items or open questions inline in chat. Keep dispatching branch-invariant sibling tickets around unresolved questions. Resume from step 1 as each gate clears.

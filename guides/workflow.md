# Workflow guide

Workflow, coordination, clean-slate, and merge-level rules for `rules/AGENTS.md`.

Rule IDs: see `rules/AGENTS.md` (`RULE-001`). Skill names use canonical `agentskills.io` bare names; translate each to your harness's Skill call syntax per `$OWO_HOME/harnesses.md` when needed.

If a named skill is unavailable, follow the matching procedure here or in `guides/programming.md` and record the missing capability.

## Decision-to-procedure router

| Situation | Procedure | Stop when |
| --- | --- | --- |
| New repo | `RULE-004` Greenfield | Vertical test + brief is usable |
| Existing repo | `RULE-004` Existing | Owner trace names the gap |
| Replace a design | `RULE-004` Reseed / `PROG-106` | Each intended difference has a check |
| Cut tickets | `RULE-010` spec bar | Fresh agent can reject a wrong result |
| Parallel tickets | `RULE-053` | Reverse-order landing holds |
| Merge vs deploy | `RULE-013` + release eval | Merge/deploy/pause/reverse owners named |
| Take over a claim | `## Handoff & takeover` | History checked; packet is conversation-free |

## Repo setup and ticket shaping

**RULE-004 - 0. Setup**

Once per repo, by step 8 (Each repo) of `INSTALL.md`. Done when the repo has a tracker, on GitHub or local markdown.

**Repo entry router.** Pick one mode and fill `templates/repo/project-brief.md`:

- **Greenfield:** one vertical test a person can use, plus the brief. First ticket is that slice.
- **Existing:** trace one action from requester to owner; preserve what works. If an agent cannot observe or control the running component, ticket 1 is that missing capability.
- **Reseed:** parallel isolated rehearsal per `PROG-106`. Keep a live legacy oracle, rule each quirk keep-or-change, check each intended difference, and name recovery. Only one version writes real effects.

**RULE-010 - Humans shape tickets**

Humans shape tickets; agents finish them. Agree on each ticket before filing so an agent runs every step alone until human review.

**Stage-0 brief check.** Before cutting or starting a non-trivial ticket, check ranked tradeoff principles and measurable subsystem goals/guardrails in `project-brief.md`. If a change conflicts with a higher-ranked principle or guardrail, get an owner decision before coding.

**Pre-ticket spec bar.** Before non-trivial tickets, write `templates/repo/spec.md` (`to-spec`): example, fool-a-reviewer counterexample, and lost-reply contract (inspect the source of truth, retry only with proof of non-execution, else stop `unresolved`). A fresh agent names one rejected result and why. Record `Preserve X; leave Y to its owner`. Keep open questions beside their decision, with a named resolver. A superseding decision records what changed and why.

**Vertical-slice first ticket.** Ask "what can another agent demonstrate?" Recut horizontal layer-only tickets. Size to the smart zone with room for a retry. Bug tickets attach the first failing observation and a full-record retrieval handle.

## Driver & subagent delegation

**RULE-052 - Split large prompts**

Protect the driver's context. Split large or multi-part prompts into scoped subagents (`RULE-009`).

- Brief each subagent with owned files or questions, constraints, and expected output.
- Main chat stays thin to coordinate, synthesize, decide, and report (`RULE-041`).
- Code changes still follow `RULE-003` (Plan -> Ticket -> Work) and `RULE-034`.
- If a worker repeatedly rediscovers the same constraint or loses the outcome, dispatch a narrower sub-question. Do not use raw context-window percent as the trigger.

**RULE-053 - Plan in waves**

Plan and ticket in waves, then work them in parallel. When cutting tickets (`RULE-006`), sort them by what each one depends on:

- **Wave 1**: tickets with no open dependencies. Waves 2, 3, ... each depend only on earlier waves.
- Tickets running concurrently must not touch the same files; if two collide, merge them or keep the lower number active and hold the other until the colliding worktree closes.
- **Reverse-order commutativity:** parallelize only when landing in reverse order still holds. If the second needs a new guarantee from the first, make that dependency explicit.
- After a wave lands, run an assembled-system check. Two test doubles can agree on an interface neither working component provides.
- Write the waves into the plan and label each ticket with its wave, so any driver can resume.
- **Continuous DAG dispatch:** dispatch every ready, unblocked, non-colliding ticket (`RULE-007`, `RULE-034`). When a subagent finishes and releases its slot, re-survey and dispatch newly ready tickets.
- Planning parallelizes too: split independent research or grilling questions into parallel subagents (`RULE-052`).

## Clean slate

**RULE-018 - Clean slate**

A **clean slate** is the standing goal of every session. By default it means zero open issues and PRs authored by the authenticated GitHub user. Use `tools/ticket/ticket.sh survey` for audit, dispatch, refill and final counts. Expand only on explicit user instruction. Assignment, a link, a dependency or a review request never expands scope. A reassigned item still counts but is blocked. Report the identity, scope, remaining counts and blockers. Failed reads are unknown, never zero.

Use `tools/ticket/ticket.sh file` to assign new issues to that identity and verify the result. For GitHub issues (and in `drive-to-clean-slate`), each worker claims its ticket exclusively. Follow `tools/ticket/README.md` for Git Ref CAS, renewal, handoff, and `--force --reason` recovery. Local markdown trackers stay strictly single-actor with zero lockfiles or `git`/`gh` claims. Never mutate another actor's work. Merge only under RULE-013.

## Multi-agent worktrees

**RULE-034 - One agent per worktree**

One agent per worktree. Each agent's brief names concurrent agents in the same repo, their branches, and owned files. Stay CWD-safe across worktree teardown: use `git -C` or subshells; never bare `cd` into a worktree.

## Merge levels

**RULE-013 - Merge level**

Merge level sets how far you merge reviewed, green PRs:

- **Restrictive** - push branches and open PRs; a human merges every PR.
- **Branch dominion** - merge/rebase non-`main` (or `master`) branches; `main` PRs need a human merge or explicit session approval.
- **Free rein** - merge into any branch, `main` included.

Check the repo rules file (`## Ticket runbook`: `- Merge level: Branch dominion`) and `$OWO_HOME/extensions/rules.md` (which may name a repo group); the stricter holds. If neither names one, ask, echo to confirm, and write it to the repo rules file (Restrictive until answered). Host branch protection outranks every level. Every level keeps `RULE-037` and `ticket-runbook` golden rules 3 and 7. Under **Free rein**, reversible `[critical]` PRs keep golden rule 3's title and blast-radius checks without human diff review.

- **One-way door gate (`VOICE-025`):** Under **Free rein**, irreversible changes require human approval before merge. This covers breaking public contracts, irreversible schema migrations, weaker trust boundaries, or data-loss paths. Audit the two-way vs `One-way door` tag in review. Two-way changes merge autonomously under Free rein.

### Merge vs. deploy authority

Merging and deploying are decoupled (single source of truth for `drive-to-clean-slate` and `ticket-runbook`):

- **Merging** follows `RULE-013`. Under **Free rein**, agents merge reversible PRs continuously once reviews and checks pass.
- **Deploying** defaults to human approval (golden rule 7 in `skills/ticket-runbook/SKILL.md`): batch or schedule deploys and flag **Needs human** at step 8/9 unless `## Ticket runbook` sets `- Autonomous deploy: yes` (still enforcing rollback target, baseline, deploy window, and monitoring).
- When `Merge deploys: yes` and `Autonomous deploy` is not `yes`, merging itself deploys and therefore requires a human deploy yes before merge (step 8). When `Merge deploys: no` (or `no deploy`), **Free rein** lands reversible PRs continuously while deploys remain batched for human approval.

### Release authority & evaluation

Name who can merge, deploy, pause, or reverse, and who owns the next check. Before rollout, agree on the target signal, a related end-to-end guardrail, and the stop/recovery action.

- **Verified/Expand** when the agreed evidence supports expansion.
- **Inconclusive/Hold** when the trigger denominator is 0; keep exposure bounded and arrange a more informative check.
- **Stop/Reverse** when the stop condition is met: pause, recover, re-verify, and keep a minimal replay.

Return-trip (`PROG-106`): write A v1, upgrade, read A and write B v2, rollback, then read and update A and B on v1. A write the old version cannot represent is a point-of-no-return human gate.

## Handoff & takeover

Before reclaiming an expired or forced claim, check merged PRs and recent deploys or releases; the previous worker may have finished without recording it.

Every `handoff` or `Needs human` stop leaves a conversation-free packet: decision record, assumptions vs source links, and a repeatable check (revision, safe input, command, expected destination observation, fixture reset). On blocked or parked items, name the gate-clearer.

## Scratchpad

`<scratchpad>` in a skill is your harness's session scratch folder, or `$TMPDIR/<repo>` where it has none. Delete ticket and audit scratch folders when done (RULE-044).

## Machine-local paths (`$OWO_HOME`)

`$OWO_HOME` defaults to `~/.owo` (fallback `~/context`):

- `$OWO_HOME/credentials/` - service index (`README.md`) and box access (`boxes/connection-guide.md`); never read secret values directly (`RULE-036`, enforced by `scripts/secret-guard.sh`).
- `$OWO_HOME/secret-access/` - scoped credential wrapper scripts (see `tools/secret-access/README.md`).
- `$OWO_HOME/repos/` - read-only reference repos (`RULE-039`, enforced by `scripts/secret-guard.sh`); pull first with `git -C "$OWO_HOME/repos/<repo>" pull -q --ff-only`.
- `$OWO_HOME/audits/` - per-project audit logs (`RULE-020`, see `guides/audits.md`).
- `$OWO_HOME/extensions/` - machine-local overrides (`rules.md`, `secret-deny.txt`, `voice.md`).

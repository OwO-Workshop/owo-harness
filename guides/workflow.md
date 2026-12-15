# Workflow guide

Situational workflow, multi-agent coordination, clean-slate, and merge-level rules that accompany `rules/AGENTS.md`.

Rule IDs: see `rules/AGENTS.md` (`RULE-001`). Skill names use canonical `agentskills.io` bare names; translate each to your harness's Skill call syntax per `$OWO_HOME/harnesses.md` when needed.

## Repo setup and ticket shaping

**RULE-004 - 0. Setup**

Once per repo, by step 8 (Each repo) of `INSTALL.md`. Done when the repo has a tracker, on GitHub or local markdown.

**RULE-010 - Humans shape tickets**

Humans shape tickets; agents finish them. The human agrees on what each ticket is before it's filed, and each one is small enough that an agent can run every step alone. After that, agents take tickets with no further input until code lands, which a human reviews.

## Driver & subagent delegation

**RULE-052 - Split large prompts**

Protect the driver's context at all costs. Keep the driver's (main chat's) context window clean and thin: whenever the user sends a large or multi-part prompt or ask, automatically decompose it into scoped subagents instead of doing heavy reading, research, or coding in main chat (`RULE-009`).

- Give each subagent a clear brief naming its owned files or questions, constraints, and expected output.
- Main chat stays thin to coordinate, synthesize subagent results, make decisions, and report back (`RULE-041`).
- Code changes still follow `RULE-003` (Plan -> Ticket -> Work) and `RULE-034` (one agent per worktree).

**RULE-053 - Plan in waves**

Plan and ticket in waves, then work them in parallel. When cutting tickets (`RULE-006`), sort them by what each one depends on:

- **Wave 1**: tickets with no open dependencies. Waves 2, 3, ... each depend only on earlier waves.
- Tickets running concurrently must not touch the same files; if two collide, merge them or keep the lower number active and hold the other until the colliding worktree closes.
- Write the waves into the plan and label each ticket with its wave, so any driver can resume.
- **Continuous DAG dispatch:** dispatch every ready ticket whose blockers are closed and whose owned file set does not collide with any active worktree (`RULE-007`, `RULE-034`). Whenever a subagent finishes (merged, or parked and reported) and releases its slot and file set, immediately re-survey and dispatch newly unblocked, non-colliding tickets instead of waiting for the slowest active ticket.
- Planning parallelizes too: split independent research or grilling questions into parallel subagents (`RULE-052`).

## Clean slate

**RULE-018 - Clean slate**

A **clean slate** is the standing goal of every session. By default it means zero open issues and PRs authored by the authenticated GitHub user. Use `tools/ticket/ticket.sh survey` for audit, dispatch, refill and final counts. Expand only on explicit user instruction. Assignment, a link, a dependency or a review request never expands scope. A reassigned item still counts but is blocked. Report the identity, scope, remaining counts and blockers. Failed reads are unknown, never zero.

Use `tools/ticket/ticket.sh file` to assign new issues to that identity and verify the result. For GitHub issues (and in `drive-to-clean-slate`), each worker claims its ticket exclusively via Git Ref CAS (`refs/owo/claims/<N>`, auto-resolved actor identity, 60m agent TTL, indefinite `--human` claims, and Mode 2 driver `handoff`). Follow `tools/ticket/README.md` for renewal, handoff, and `--force --reason` recovery. Local markdown trackers stay strictly single-actor with zero lockfiles or `git`/`gh` claims. Never mutate another actor's work. Merge only under RULE-013.

## Multi-agent worktrees

**RULE-034 - One agent per worktree**

One agent per worktree. Each agent's brief names the other agents in the same repo, with their branches and the files they own.

## Merge levels

**RULE-013 - Merge level**

Each repo has a merge level: how far you merge your own PRs once their reviews and checks pass.

- **Restrictive** - push your own branches and open PRs; a human presses merge on every PR.
- **Branch dominion** - merge and rebase on any branch except `main` (or `master`). A PR into `main` merges when a human presses merge, or when I tell you in this session to merge it.
- **Free rein** - merge into any branch, `main` included.

Look for the level in two places: the repo's agent rules file, under Ticket runbook (`- Merge level: Branch dominion`), and my machine rules in `$OWO_HOME/extensions/rules.md`, which may name one for a group of repos. Where both name one, the stricter holds. Where neither does, ask me which level, say it back to me to confirm, and write it into the repo's agent rules file. Until I answer, it's Restrictive. The host's branch protection outranks every level. Every level keeps RULE-037 and golden rules 3 and 7 of `ticket-runbook`, except Free rein: under Free rein, `[critical]` PRs still keep golden rule 3's `[critical]` title and blast-radius checks, but do not need a human to read the diff before merging.

### Merge vs. deploy authority

Merging and deploying are decoupled (single source of truth for `drive-to-clean-slate` and `ticket-runbook`):

- **Merging** follows `RULE-013`. Under **Free rein**, agents merge PRs continuously once reviews and checks pass.
- **Deploying** defaults to human approval (golden rule 7 in `skills/ticket-runbook/SKILL.md`): batch or schedule deploys and flag **Needs human** at step 8/9 unless the repo's `## Ticket runbook` settings explicitly opt in with `- Autonomous deploy: yes` (still enforcing rollback target, baseline, deploy window, and monitoring).
- When `Merge deploys: yes` and `Autonomous deploy` is not `yes`, merging itself deploys and therefore requires a human deploy yes before merge (step 8). When `Merge deploys: no` (or `no deploy`), **Free rein** lands PRs continuously while deploys remain batched for human approval.

## Scratchpad

`<scratchpad>` in a skill is your harness's session scratch folder, or `$TMPDIR/<repo>` where it has none. Delete ticket and audit scratch folders when done (RULE-044).

## Machine-local paths (`$OWO_HOME`)

`$OWO_HOME` defaults to `~/.owo` (fallback `~/context`):

- `$OWO_HOME/credentials/` - service index (`README.md`) and box access (`boxes/connection-guide.md`); never read secret values directly (`RULE-036`, enforced by `scripts/secret-guard.sh`).
- `$OWO_HOME/secret-access/` - scoped credential wrapper scripts (see `tools/secret-access/README.md`).
- `$OWO_HOME/repos/` - read-only reference repos (`RULE-039`, enforced by `scripts/secret-guard.sh`); pull first with `git -C "$OWO_HOME/repos/<repo>" pull -q --ff-only`.
- `$OWO_HOME/audits/` - per-project audit logs (`RULE-020`, see `guides/audits.md`).
- `$OWO_HOME/extensions/` - machine-local overrides (`rules.md`, `secret-deny.txt`, `voice.md`).

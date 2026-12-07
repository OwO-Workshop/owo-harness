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
- Tickets in a wave must not touch the same files; if two do, merge them or move one to a later wave.
- Write the waves into the plan and label each ticket with its wave, so any driver can resume.
- Dispatch every ticket in the current wave at once: one subagent per ticket (`RULE-007`), each in its own worktree (`RULE-034`). Start the next wave when the current one lands (merged, or blocked and reported).
- Planning parallelizes too: split independent research or grilling questions into parallel subagents (`RULE-052`).

## Clean slate

**RULE-018 - Clean slate**

A **clean slate** is a repo with no open PRs and no open issues. It is the standing goal of every session: always work toward it - open work piles up into messy code. `drive-to-clean-slate` drives a repo there. Triage, work or close old tickets before you open new ones. Merge each PR once its reviews and checks pass, as far as the merge level allows (RULE-013).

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

## Scratchpad

`<scratchpad>` in a skill is your harness's session scratch folder, or `$TMPDIR/<repo>` where it has none. Delete ticket and audit scratch folders when done (RULE-044).

## Machine-local paths (`$OWO_HOME`)

`$OWO_HOME` defaults to `~/.owo` (fallback `~/context`):

- `$OWO_HOME/credentials/` - service index (`README.md`) and box access (`boxes/connection-guide.md`); never read secret values directly (`RULE-036`, enforced by `scripts/secret-guard.sh`).
- `$OWO_HOME/secret-access/` - scoped credential wrapper scripts (see `tools/secret-access/README.md`).
- `$OWO_HOME/repos/` - read-only reference repos (`RULE-039`, enforced by `scripts/secret-guard.sh`); pull first with `git -C "$OWO_HOME/repos/<repo>" pull -q --ff-only`.
- `$OWO_HOME/audits/` - per-project audit logs (`RULE-020`, see `guides/audits.md`).
- `$OWO_HOME/extensions/` - machine-local overrides (`rules.md`, `secret-deny.txt`, `voice.md`).

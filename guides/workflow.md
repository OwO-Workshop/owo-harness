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

## Clean slate

**RULE-018 - Clean slate**

A **clean slate** is a repo with no open PRs and no open issues. Work toward it - open work piles up into messy code. Triage, work or close old tickets before you open new ones. Merge each PR once its reviews and checks pass, as far as the merge level allows (RULE-013).

## Multi-agent worktrees

**RULE-034 - One agent per worktree**

One agent per worktree. Each agent's brief names the other agents in the same repo, with their branches and the files they own.

## Merge levels

**RULE-013 - Merge level**

Each repo has a merge level: how far you merge your own PRs once their reviews and checks pass.

- **Restrictive** - push your own branches and open PRs; a human presses merge on every PR.
- **Branch dominion** - merge and rebase on any branch except `main` (or `master`). A PR into `main` merges when a human presses merge, or when I tell you in this session to merge it.
- **Free rein** - merge into any branch, `main` included.

Look for the level in two places: the repo's agent rules file, under Ticket runbook (`- Merge level: Branch dominion`), and my machine rules in `$OWO_HOME/extensions/rules.md`, which may name one for a group of repos. Where both name one, the stricter holds. Where neither does, ask me which level, say it back to me to confirm, and write it into the repo's agent rules file. Until I answer, it's Restrictive. The host's branch protection outranks every level. Every level keeps RULE-037 and golden rules 3 and 7 of `ticket-runbook`.

## Scratchpad

`<scratchpad>` in a skill is your harness's session scratch folder, or `$TMPDIR/<repo>` where it has none. Delete ticket and audit scratch folders when done (RULE-044).

# Audits guide

How recurring and manual repo audits are scheduled, logged, reported, and acted on.

Rule IDs: see `rules/AGENTS.md` (`RULE-001`).

## Audits

- `clean-slate-audit` - how far the repo is from a clean slate, and the shortest way back.
- `improve-codebase-architecture` - where the architecture could be deeper or simpler.
- `ponytail-audit` - what's over-engineered and can go.
- `agent-fuzzing` - what breaks when a team of agents tries to break it.

## Daily audit scheduling (`RULE-021`)

`RULE-021` (Daily audit) is enforced automatically by the driver-only `SessionStart` hook, spending zero tokens when an audit has already run today or when running inside a subagent.

When the hook triggers on the day's first session in a project (no entry dated today in its log), audit only the project you're working in and run the audit that ran longest ago there - one never run counts as oldest. Run it in a subagent, or in the driver for an audit that dispatches subagents of its own (`agent-fuzzing`). If the chosen audit is a `disable-model-invocation: true` skill (such as `improve-codebase-architecture`), read its `SKILL.md` from the installed `mattpocock-skills` pack and follow it by hand so the unattended daily audit still runs.

## Logging, artifacts, and findings

**RULE-020 - One log per project**

`$OWO_HOME/audits/` holds one markdown log per project - one per ticketing system. Name it `<owner>-<repo>.md` for a GitHub repo, or `<folder>.md` after the folder of a project with its own local tracker, so every agent finds the same log.

**RULE-022 - Log every run**

Log every run, daily or manual. Append an entry to that project's log: the date, the audit, daily or manual, the headline (distance to a clean slate, top findings) and what I chose to act on.

**RULE-046 - One audit artifact per project**

Each project has one audit artifact (RULE-045 in `skills/artifact/SKILL.md`), and every audit run adds its report as a new tab - never a new artifact per run. It lives with the project's log (RULE-020): the log names its link or path once, at the top. If the log names none, create the artifact and write its link there before adding your tab, so a second agent finds it. A tab, titled with the date and the audit, holds the run's findings and suggestions, each with its evidence. The run's log entry (RULE-022) names its tab.

**RULE-023 - Findings are suggestions**

Findings are suggestions. I pick which become tickets. The code stays as it is until a ticket changes it. Suggest only what breaks something, is wrong, or doesn't match its own docs; a finding that hurts nothing is dropped, with one line why.

## Ratchet queue

`tools/ticket-close/ticket-close.sh` appends unique `ratchet-candidate:` and `step 6: back to step 3` lines from closed issues under `## Ratchet queue` in `$OWO_HOME/audits/<project>.md` at zero LLM token cost (omitting date prefixes so `RULE-021` daily checks never false-match).

### Prose-to-code graduation

During `clean-slate-audit` (or the daily audit rotation), run a graduation pass using `PROG-100` and `PROG-096` (`guides/programming.md`) as the single sources of truth for guardrail ranking and anti-contagion:

1. **Inputs:** inspect three local/git sources:
   - repo prose: `AGENTS.md`, `CLAUDE.md`, `**/AGENTS.md`, and `docs/agents/*.md`
   - `## Ratchet queue` in `$OWO_HOME/audits/<project>.md` (grouped by repeated mistake class; drop one-offs with a one-line reason)
   - recent `Revert` commits on `main` (reusing the 30-day revert query in `## Revert-rate & repeat-finding tracking` below)
2. **Cross-check existing enforcement:** check each candidate against the repo's linters, CI workflows, and hooks. Flag prose already enforced by an active check as a high-priority deletion ticket suggestion (`RULE-023`).
3. **Rank and cap:** surface the top 1-3 ticket suggestions (`RULE-023`), ordered by `PROG-100` (Layer 1 type/boundary, then Layer 2 deterministic check, prioritizing deletion of already-enforced prose). Keep irreducible-judgment rules in prose, and open tickets only on human go-ahead.

## Revert-rate & repeat-finding tracking

Gate autonomous throughput on quality rather than PR count. During `clean-slate-audit` (or the daily audit rotation), record two rolling 30-day metrics in the audit log (`RULE-022`) and artifact tab (`RULE-046`):

- **Revert rate:** count revert commits (`git log --since="30 days ago" --grep="^Revert" --oneline`) divided by merged PRs in the same window.
- **Repeat-finding count:** count mistake classes appearing `>= 2` times in `## Ratchet queue` (`ratchet-candidate:` or `step 6: back to step 3` lines) without a landed guardrail.

**Quality gate:** when revert rate exceeds 10% (or `>= 2` reverts in 7 days) or any mistake class repeats `>= 3` times without a `PROG-100` guardrail, pause new feature dispatch in `drive-to-clean-slate` until a deterministic guardrail ticket lands (or tighten merge/deploy autonomy per `RULE-013` in `guides/workflow.md`).

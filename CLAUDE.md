# owo-harness agent rules

Repo-local rules for agents working on this repo. The rules the plugin ships to every user live in `rules/AGENTS.md`; keep this file out of them.

## Project brief

- **Users and callers:** Maintainers and coding agents developing `OwO-Workshop/owo-harness`, plus downstream hosts loading the shipped plugin and hooks (Claude Code, Codex, Antigravity, OpenCode, Pi, and manual harnesses synced by `owo harness sync`).
- **Preserved guarantees:**
  - `rules/AGENTS.md` stays strictly `< 4,200 B` raw and `< 9,800` chars expanded on `SessionStart` and `SubagentStart`, with `# Master context` on line 1.
  - Layer-0 hooks and runtime guards (`scripts/inject-rules.sh`, `scripts/secret-guard.sh`, `scripts/git-guard.sh`, `scripts/session-checks.sh`) make zero network calls and fail closed on invalid input, symlinks, or guard errors.
  - Sync and uninstall preserve user-owned `$OWO_HOME/extensions/rules.md` and never leak personal paths or secrets (`ADR-0002`).
  - Rule IDs (`RULE-`, `PROG-`, `VOICE-`, `EXT-`) are permanent and never reused (`RULE-001`).
- **Non-goals:** No personal paths, private hostnames, or secrets in tracked files; no unpinned external pack executable fetches; no runtime network dependencies in Layer-0 hooks.
- **Authority boundary:**
  - **Autonomous:** Implement, review, and merge under Free rein once `scripts/ci.sh` passes and Step 4 reviews complete.
  - **Human approval required:** Bumping executable upstream pack SHAs (`EXT-017`), retiring or minting `RULE-NNN` IDs, or raising context-diet / ratchet ceilings.

## Ticket runbook

- Deploy: no deploy. Merging to `main` ships nothing on its own; users pick changes up through `owo harness sync` (`libexec/owo-sync`) or a plugin update.
- Merge deploys: no.
- Autonomous deploy: no.
- Deploy window and freeze: none.
- Merge level: Free rein. Agents may merge after reviews and checks pass.
- Shared code and critical path: `rules/AGENTS.md`, `tools/lib/owo-mux.sh` (fail-closed OwO Mux control socket trust check), `scripts/secret-guard.sh` (`RULE-036`/`RULE-039` PreToolUse guard), `scripts/git-guard.sh` (`RULE-033`/`RULE-035` git guard), `scripts/inject-rules.sh` (SessionStart/SubagentStart rules injector), `.pi/extensions/owo-guard.ts`, `.opencode/plugins/owo-harness.mjs`, and `tools/mcp/src/security.rs`. PRs touching any of these get a `[critical]` title and Standard-tier blast-radius checks (golden rule 3); under Free rein, agents may merge once reviews and checks pass without a human diff review.
- Expected outages: none.
- Step 13 human review: unchanged.

## Rule & harness change gate

Every PR editing `rules/AGENTS.md` or `guides/*.md` ("Grow the next edition") must record in the PR body:

1. **Failure case:** concrete example exposing the gap the edit fixes.
2. **Negative-control case:** scenario where the new/edited rule must stay silent (no false trigger or bloat).
3. **Byte deltas:** raw `wc -c` delta and expanded `SessionStart` + `SubagentStart` character deltas.
4. **2-task fresh-session replay check:** results of replaying (a) the previously failing task and (b) a baseline task / cold-start canary in a fresh session (or explicit unverified note with the missing observation per `RULE-042`).

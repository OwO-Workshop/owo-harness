# owo-harness agent rules

Repo-local rules for agents working on this repo. The rules the plugin ships to every user live in `rules/AGENTS.md`; keep this file out of them.

## Ticket runbook

- Deploy: no deploy. Merging to `main` ships nothing on its own; users pick changes up through `owo harness sync` (`libexec/owo-sync`) or a plugin update.
- Merge deploys: no.
- Deploy window and freeze: none.
- Merge level: Free rein. Agents may merge after reviews and checks pass.
- Shared code and critical path: `tools/lib/owo-mux.sh` (fail-closed OwO Mux control socket trust check) and `scripts/secret-guard.sh` (the `RULE-036`/`RULE-039` PreToolUse guard hook). PRs touching either get a `[critical]` title and Standard-tier blast-radius checks (golden rule 3); under Free rein, agents may merge once reviews and checks pass without a human diff review.
- Expected outages: none.
- Step 13 human review: unchanged.

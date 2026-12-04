# OwO Harness

A base harness for any coding agent, part of **The OwO Line**: a ~4.6 KB always-on core rule set, zero-token guard hooks, on-demand programming/voice/workflow/audit guides, skills, SHA-pinned upstream packs, and companion tools.

```mermaid
%%{init: {"flowchart": {"curve": "basis"}}}%%
flowchart TB
    extensions("<b>your extensions</b><br/>skills, hooks, rules, voice<br/>$OWO_HOME/extensions/")
    harness("<b>this harness</b><br/>native plugin, rules, guides, skills, SHA-pinned packs<br/>$OWO_HOME/harness/")
    coding("<b>your coding harness</b><br/>Antigravity, Claude Code, Codex, OpenCode, ...")
    extensions -- "sits on" --> harness
    harness -- "sits on" --> coding
    classDef yellowSticky fill:#FFF1A8,stroke:#E0C200,stroke-width:1px,color:#1F1F1F
    classDef blueSticky fill:#CFE8FF,stroke:#6AA8E0,stroke-width:1px,color:#1F1F1F
    classDef greenSticky fill:#D4F5D0,stroke:#7CC47A,stroke-width:1px,color:#1F1F1F
    class extensions yellowSticky
    class harness blueSticky
    class coding greenSticky
```

Each layer sits on the one below it: this harness is a native plugin layer over your coding harness, and your machine-local data (`$OWO_HOME/extensions/`, `credentials/`, `audits/`, `artifacts/`) sits beside it outside this repo. `$OWO_HOME` defaults to `~/.owo` and automatically falls back to `~/context` on existing installs when unset and `~/.owo` is absent.

## Quick Install: Native Plugin + `owo-sync`

One repo ships native plugin adapters for **Antigravity (`agy`)**, **Claude Code (`claude`)**, **Codex (`codex`)**, and **OpenCode (`opencode`)** with zero file collisions, backed by a single SHA-pinned `.claude-plugin/marketplace.json`:

- **Antigravity (`agy`) + cross-harness sync:**
  ```bash
  git clone https://github.com/OwO-Workshop/owo-harness.git ~/.owo/harness
  ~/.owo/harness/bin/owo-sync
  ```
- **Claude Code (`claude`):**
  ```bash
  claude plugin marketplace add OwO-Workshop/owo-harness
  claude plugin install owo-harness@owo-harness
  ```
  Claude Code resolves `"dependencies": ["mattpocock-skills", "ponytail"]` natively from the same SHA-pinned marketplace.
- **Codex (`codex`):** install from `.agents/plugins/marketplace.json` (`.codex-plugin/plugin.json` shares `hooks/claude-codex-hooks.json`).
- **OpenCode (`opencode`):** load `.opencode/plugins/owo-harness.mjs` (or `.opencode/plugins/index.js`; zero external dependencies — loads rules + skills without shell hooks).

### Why This Architecture

- **~4.6 KB always-on core (`rules/AGENTS.md`):** 20 turn-1 behavioral invariants (`4,645` bytes / `~1,160` tokens, `~62%` cut from `12.3 KB`, hard CI ceiling `<= 5,000` bytes), keeping `~5 KB` permanent safety headroom below Claude Code's 10,000-char hook truncation limit.
- **Zero-token hooks (`scripts/`):** deterministic enforcement of secret-path guards (`RULE-036`), read-only reference repos (`RULE-039`), local drift & driver-only daily audit nudges (`RULE-021`), and native artifact auto-open (`RULE-047`) at 0 idle prompt tokens.
- **Required SHA-pinned upstream packs:** `.claude-plugin/marketplace.json` pins exact `ref` + 40-char commit `sha` for `mattpocock/skills` and `DietrichGebert/ponytail`. `bin/owo-sync` verifies every checked-out SHA against the manifest and applies the Antigravity `ponytail` `rules/AGENTS.md` compatibility shim automatically.
- **Explicit operational CLI (`bin/owo-sync`):**
  - `owo-sync` (`--offline`, `--dry-run`) — pull harness, fetch & verify pinned 40-char SHAs, stage Antigravity plugins + `agy plugin validate` (`--strict` on `owo-harness`; non-strict fallback with warning on upstream packs), update Claude Code when installed, and mirror ONLY `$OWO_HOME/extensions/rules.md` to global rules files (no harness concatenation).
  - `owo-sync --migrate` — safe one-time migration for existing machines (`0700` backups, custom-line safety gate, harness-only skill symlink pruning, duplicate standalone Claude plugin cleanup, preserves `~/context`).
  - `owo-sync bump` (`--auto-markdown`) — fetch upstream refs, print exact `git diff` of `hooks/`, `plugin.json`, and `.claude-plugin/` (`EXT-017` audit gate), and atomically update `.claude-plugin/marketplace.json`.
  - `owo-sync --doctor` — read-only health check (plugin validation, duplicate rules/plugins, `ponytail` `webhookUrl`, `secret-deny.txt` `0600`, opt-in `permissions.deny` advice).
  - `owo-sync --uninstall` — restore latest migration backup and remove staged `owo-harness` while preserving all `$OWO_HOME` personal data.
- **Companion tools (`tools/`):** `owo-monitor`, `control-panel`, `statusline`, `macros`, `artifact`, and `ticket-close` stay untouched in-place for now (candidates for future OwO Mux integration).

For full machine setup (or agent-driven installation across all 7 harnesses), see [`INSTALL.md`](INSTALL.md) or tell your agent:

    Install the harness from https://github.com/OwO-Workshop/owo-harness

For architectural rationale and contracts, see [`docs/DESIGN-PLUGIN.md`](docs/DESIGN-PLUGIN.md).

## What's here

- `bin/owo-sync` — explicit one-shot sync, migration, audited bump, doctor, and uninstall CLI.
- `plugin.json`, `hooks.json`, `.claude-plugin/`, `.codex-plugin/`, `.agents/`, `.opencode/`, `hooks/` — native plugin manifests and hook wiring.
- `scripts/` — zero-token hook scripts and offline CI test suites (`test-sync.sh`, `test-plugin.sh`, `test-context-diet.sh`).
- `rules/AGENTS.md` — the ~4.6 KB core rules every agent loads.
- `guides/` — on-demand programming (incl. 4 test tiers & agent entry points), voice, workflow, and audits guides.
- `skills/` — standard `agentskills.io` skills shipped with the harness.
- `assets/logo.svg` — clean-room OwO Buddy vector icon for the plugin manifest.
- `docs/DESIGN-PLUGIN.md` — plugin encapsulation architecture, retired rule IDs, and security design doc.
- `INSTALL.md` — quickstart + full machine setup guide for all 7 harnesses.
- `templates/` — minimal machine-local blanks (`credentials/`, `extensions/{rules,voice}.md`).
- `tools/` — companion tools kept untouched in-place for now.

## License and governance

Licensed under the [MIT License](LICENSE). See [CONTRIBUTING.md](CONTRIBUTING.md) for how to contribute (No CLA, Inbound = Outbound), [SECURITY.md](SECURITY.md) for reporting vulnerabilities, and [TRADEMARK.md](TRADEMARK.md) for naming and brand guidelines.

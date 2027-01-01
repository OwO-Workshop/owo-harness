# OwO Harness

[![Apple Silicon M-Series](https://img.shields.io/badge/Apple_Silicon-M--Series_(arm64)-C8A86B?style=flat-square&labelColor=17191D)](.owo-spec/policies/apple-silicon-performance.md)
[![100% FOSS — MIT](https://img.shields.io/badge/100%25_FOSS-MIT-56D364?style=flat-square&labelColor=17191D)](LICENSE)
[![Zero-Network Core](https://img.shields.io/badge/Zero--Network-Core-39C5CF?style=flat-square&labelColor=17191D)](.owo-spec/CHARTER.md)
[![Security-to-a-Fault](https://img.shields.io/badge/Security-Fail_Closed-7C5CFF?style=flat-square&labelColor=17191D)](.owo-spec/policies/security.md)

Agent-agnostic native plugin harness (< 4.2 KB always-on core rules, zero-token guard hooks, on-demand programming/voice/workflow/audit guides, skills, SHA-pinned upstream packs), status line, and the native Apple Silicon Rust TUI dashboard (**OwO Monitor**) - Layer 0 of **[The OwO Line](https://owoworkshop.dev)**.

> Works with any CLI or MCP coding agent - Claude Code, Codex, Antigravity, OpenCode, Pi, Goose, Cursor, Aider, or your own shell scripts. Free and open source forever, zero telemetry, zero vendor lock-in.

We dogfood **OwO Harness** to build every repository in `OwO-Workshop`. Host binaries (`libexec/owo-monitor`, `libexec/owo-harness-mcp`, invoked via `owo monitor` and `owo harness`) target **Apple Silicon M-series Macs (`aarch64-apple-darwin`)** with zero network calls and fail-closed defaults, while the rules, guides, skills, and shell tools stay portable and pull-only.

## Ticket ownership

The [ticket helper](tools/ticket/README.md) assigns and verifies new GitHub issues. Clean-slate work defaults to issues and PRs authored by the signed-in user. Each worker claims a ticket on GitHub before work, even when two machines share an account. Update every worker together. Finish or hand off legacy runs first because older clients do not check claims.

## The OwO Line

Every tool in **[The OwO Line](https://owoworkshop.dev)** works standalone with zero lock-in and shares one visual language, charter, and security contract.

| Layer | Product(s) | Repository | What it does |
|---|---|---|---|
| **Layer 0** | **OwO Harness & OwO Monitor** *(this repo)* | **[`OwO-Workshop/owo-harness`](https://github.com/OwO-Workshop/owo-harness)** | **Agent-agnostic native plugin rules, skills, guides, status line, native setup skill, and native Apple Silicon Rust TUI keep-awake dashboard** |
| **Layer 1 (Core & Cockpit)** | **OwO Core, OwO Mux & OwO Buddy** | [`OwO-Workshop/owo-core`](https://github.com/OwO-Workshop/owo-core) | Unified Rust workspace: `owod` `AF_UNIX` microkernel, `owo` CLI & `owo mcp` bridge, `owo-ptyd`, `owo-hw-broker`, 120Hz Apple Silicon Metal cockpit (**OwO Mux**), and optional local Metal LLM companion (**OwO Buddy**) |
| **Layer 1 (Voice)** | **OwO Speak** | [`OwO-Workshop/owo-speak`](https://github.com/OwO-Workshop/owo-speak) | Native Swift / CoreML / ANE zero-network local dictation, floating pill, encrypted `.owoe` meeting transcription, and sandboxed virtual camera overlay (`OwO Speak.app`) |
| **Layer 2 (Input)** | **OwO Macros** | [`OwO-Workshop/owo-macros`](https://github.com/OwO-Workshop/owo-macros) | Native macOS global-hotkey (`CGEventTap`) & USB HID keypad macro router (`OwO Macros.app`) and shared `OwoCtlSwift` library |
| **Distribution** | **Homebrew Tap** | [`OwO-Workshop/homebrew-owo`](https://github.com/OwO-Workshop/homebrew-owo) | Official Apple Silicon Homebrew tap (`brew tap OwO-Workshop/owo`) for formulas and signed desktop casks |
| **Web** | **OwO Workshop Site** | [`OwO-Workshop/owo-site`](https://github.com/OwO-Workshop/owo-site) | Zero-build static landing page and documentation home for **[owoworkshop.dev](https://owoworkshop.dev)** |
| **Hardware** | **OwO Hardware — coming later** | — | Planned open-source hardware stack; the host `owo-hw-broker` simulator and lease stack already ship in `owo-core` |

## Works with Any Agent

One repository installs natively as a plugin across **Claude Code**, **Antigravity (`agy`)**, **Codex**, **OpenCode**, and **Pi (`pi`)** — and falls back cleanly via `INSTALL.md` for **Goose**, **Cursor**, **Aider**, or plain shell workflows.

| Agent | Rules & Skills Integration | Adapters & Telemetry |
|---|---|---|
| **Claude Code** | Native `.claude-plugin/{plugin,marketplace}.json` + `"dependencies"` (`mattpocock-skills`, `ponytail`) + `SessionStart`/`SubagentStart` hooks | `PreToolUse` secret/repo guard, optional `tools/statusline/statusline.py`, native artifact hook |
| **Antigravity (`agy`)** | Native `plugin.json` + always-on `rules/AGENTS.md` + `hooks.json` staged via `owo harness sync` (`libexec/owo-sync`) | `PreToolUse` secret/repo guard, local-only `SessionStart` drift/audit check, `ponytail` `rules/AGENTS.md` shim, **OwO Monitor** |
| **Codex** | Native `.codex-plugin/plugin.json` + `.agents/plugins/marketplace.json` sharing `hooks/claude-codex-hooks.json` | `tools/macros/`, `tools/artifact/`, `tools/ticket-close/`, and **OwO Monitor** session tracking |
| **OpenCode** | Native `.opencode/plugins/index.js` + `owo-harness.mjs` (V2 + V1, zero external deps) | Deterministic `PreToolUse` guard hooks, full CLI tools (`artifact`, `ticket-close`, `macros`), and **OwO Monitor** |
| **Pi (`pi`)** | Native `package.json` (`"pi"` package, zero npm deps) + `.pi/extensions/owo-guard.ts` (`before_agent_start`, `session_start`, `OWO_PI_SUBAGENT=1` workflow strip) registered via `owo harness sync` | Fail-closed `tool_call` YOLO guard (`RULE-036`/`039`/`033`/`035`), `.pi/extensions/owo-telemetry.ts` (`owo-guard` badge, `/owo-doctor`, `/owo-sync`, `ptyd.session_telemetry` bridge, zero duplicate OSC), and **OwO Monitor** Pi v3 JSONL scanning |
| **Goose / Cursor / Aider** | Manual `INSTALL.md` wiring (`rules/AGENTS.md` + `skills/`) | Full CLI tools (`ticket-close`, `artifact`, `owo monitor`) |
| **Any CLI / MCP / Shell** | Load `rules/AGENTS.md` directly; run `owo harness` / `owo mcp --service harness` | Zero-dependency shell & Rust CLIs (`owo monitor`, `owo harness info`, `artifact`, `new-ticket`, `new-chat`, `ticket-close`) |

## How It Sits on Your Machine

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

## Quick Install: Native Plugin + `owo harness sync`

One repo ships native plugin adapters for **Antigravity (`agy`)**, **Claude Code (`claude`)**, **Codex (`codex`)**, **OpenCode (`opencode`)**, and **Pi (`pi`)** with zero file collisions, backed by a single SHA-pinned `.claude-plugin/marketplace.json`:

- **Antigravity (`agy`) + cross-harness sync:**
  ```bash
  git clone https://github.com/OwO-Workshop/owo-harness.git ~/.owo/harness
  owo harness sync
  # or without `owo` installed yet: ~/.owo/harness/libexec/owo-sync
  ```
- **Claude Code (`claude`):**
  ```bash
  claude plugin marketplace add OwO-Workshop/owo-harness
  claude plugin install owo-harness@owo-harness
  ```
  Claude Code resolves `"dependencies": ["mattpocock-skills", "ponytail"]` natively from the same SHA-pinned marketplace.
- **Codex (`codex`):** install from `.agents/plugins/marketplace.json` (`.codex-plugin/plugin.json` shares `hooks/claude-codex-hooks.json`).
- **OpenCode (`opencode`):** load `.opencode/plugins/owo-harness.mjs` (or `.opencode/plugins/index.js`; zero external dependencies — loads rules + skills + deterministic `PreToolUse` guard hooks).
- **Pi (`pi`):** `owo harness sync` registers `~/.owo/harness` and the SHA-pinned skill packs in `~/.pi/agent/settings.json` (and writes `~/.pi/agent/mcp.json` for `owo mcp`), loading `.pi/extensions/owo-guard.ts` and `.pi/extensions/owo-telemetry.ts` with zero npm dependencies.

### Why This Architecture

- **< 4.2 KB always-on core (`rules/AGENTS.md`):** 22 turn-1 behavioral invariants (`4,181` bytes / `~1,050` tokens, `~66%` cut from `12.3 KB`, hard CI ceiling `< 4,200` bytes enforced by `scripts/test-context-diet.sh`), keeping `> 5 KB` permanent safety headroom below Claude Code's 10,000-char hook truncation limit.
- **Zero-token hooks (`scripts/`):** deterministic enforcement of secret-path guards (`RULE-036`), read-only reference repos (`RULE-039`), local drift & driver-only daily audit nudges (`RULE-021`), and native artifact auto-open (`RULE-047`) at 0 idle prompt tokens.
- **Required SHA-pinned upstream packs:** `.claude-plugin/marketplace.json` pins exact `ref` + 40-char commit `sha` for `mattpocock/skills` and `DietrichGebert/ponytail`. `owo harness sync` (`libexec/owo-sync`) verifies every checked-out SHA against the manifest and applies the Antigravity `ponytail` `rules/AGENTS.md` compatibility shim automatically.
- **Explicit operational CLI (`owo harness` / `libexec/owo-sync`):**
  - `owo harness sync` (`--offline`, `--dry-run`) — pull harness, fetch & verify pinned 40-char SHAs, stage Antigravity plugins + `agy plugin validate` (`--strict` on `owo-harness`; non-strict fallback with warning on upstream packs), update Claude Code when installed, and mirror ONLY `$OWO_HOME/extensions/rules.md` to global rules files (no harness concatenation).
  - `owo harness sync --migrate` — safe one-time migration for existing machines (`0700` backups, custom-line safety gate, harness-only skill symlink pruning, duplicate standalone Claude plugin cleanup, preserves `~/context`).
  - `owo harness sync bump` — fetch upstream refs, print exact `EXT-017` `git diff` across hooks, manifests (`plugin.json`, `gemini-extension.json`, `.claude-plugin/`, `.codex-plugin/`, `.antigravity-plugin/`, `.gemini-plugin/`, `.opencode/`, `package.json`, `opencode.json`), `commands/`, `.agents/`, `scripts/`, `skills/` scripts (`.sh`/`.py`/`.js`/`.mjs`/`.cjs`/`.ts`), `SKILL.md`/`AGENTS.md`, `rules/`, `.pi/`, and `pi-extension/`, and atomically update `.claude-plugin/marketplace.json` after explicit approval.
  - `owo harness doctor` (`libexec/owo-sync --doctor`) — read-only health check (plugin validation, duplicate rules/plugins, `ponytail` `webhookUrl`, `secret-deny.txt` `0600`, opt-in `permissions.deny` advice).
  - `owo harness sync --uninstall` — restore latest migration backup and remove staged `owo-harness` while preserving all `$OWO_HOME` personal data.
- **One-CLI companion tools (`tools/`):** `libexec/owo-monitor` (`owo monitor`), `owo-harness-mcp` (`owo mcp --service harness`), `statusline`, `macros`, `artifact`, and `ticket-close`.

For full machine setup (or agent-driven installation across all 8 harnesses), see [`INSTALL.md`](INSTALL.md) or tell your agent:

```text
Install the harness from https://github.com/OwO-Workshop/owo-harness
```

For architectural rationale and contracts, see [`docs/DESIGN-PLUGIN.md`](docs/DESIGN-PLUGIN.md).

## What's Here

- `libexec/owo-sync` — explicit one-shot sync, migration, audited bump, doctor, and uninstall engine (invoked via `owo harness sync` / `owo harness doctor`).
- `plugin.json`, `package.json`, `hooks.json`, `.claude-plugin/`, `.codex-plugin/`, `.agents/`, `.opencode/`, `.pi/extensions/`, `hooks/` — native plugin manifests, Pi extensions (`owo-guard.ts`, `owo-telemetry.ts`), and hook wiring.
- `scripts/` — zero-token hook scripts and offline CI test suites (`test-sync.sh`, `test-plugin.sh`, `test-context-diet.sh`).
- `rules/AGENTS.md` — the core rules (under 4,200 bytes) every agent loads.
- `guides/` — on-demand programming (4 baseline test tiers, [Tier 5 — Control Plane](guides/programming.md#test-tiers) for systems using the [control-plane pattern](https://owoworkshop.dev/control-design), and agent entry points), voice, workflow, and audits guides.
- `skills/` — standard `agentskills.io` skills (`artifact`, `owo`, `ticket-runbook`, `clean-slate-audit`, `cleanup-comments`, `agent-fuzzing`, [`harness-setup`](skills/harness-setup/SKILL.md), `wipe-agent-context`, `drive-to-clean-slate`, `explainer-video`, `research-leaders`).
- `assets/logo.svg` — canonical Figma OwO Harness product icon (synced from `.owo-spec/assets/product-icons/svg/owo-harness.svg`) for the plugin manifest.
- `docs/DESIGN-PLUGIN.md` — plugin encapsulation architecture, retired rule IDs, and security design doc.
- `INSTALL.md` — quickstart + full machine setup guide for all 8 harnesses.
- `templates/` — minimal machine-local blanks (`credentials/`, `extensions/{rules,voice}.md`) and starter repo templates (`repo/{project-brief,spec}.md` and stack guardrails).
- `tools/` — companion tools kept untouched in-place for now:
  - `tools/monitor/` — **OwO Monitor**, the native Apple Silicon Rust TUI dashboard.
  - `tools/statusline/` — stdlib Python status-line writer feeding `$OWO_HOME/cache/usage.txt`.
  - `tools/artifact/`, `tools/macros/`, `tools/ticket-close/`, `tools/aliases/`, `tools/lib/` — shell tools with opt-in `owo-mux` bridge support.
- `.owo-spec/` — bundled charter, policies, schemas, and product design docs. See [`.owo-spec/products/owo-harness.md`](.owo-spec/products/owo-harness.md) for the full product design doc.

## License, Governance & Non-Affiliation

- **License:** [MIT License](LICENSE) (No CLA - Inbound = Outbound).
- **Governance:** [Master Charter](.owo-spec/CHARTER.md) · [Contributing](CONTRIBUTING.md) · [Security Policy](SECURITY.md) · [Trademark Policy](TRADEMARK.md)
- **Non-Affiliation:** **The OwO Line** (`OwO Core`, `OwO Mux`, `OwO Buddy`, `OwO Speak`, `OwO Macros`, `OwO Harness`, `OwO Monitor`, `OwO Hardware`) is an independent open-source project by [`constdecimalserrno`](https://owoworkshop.dev) (`@const_errno`). It is **not affiliated with, endorsed by, or sponsored by OWO / OWO Game (Boreal Technology S.L.)**, maker of wearable haptic gaming vests. `Claude` (Anthropic), `Codex` (OpenAI), `Antigravity` (Google), `Cursor`, and other third-party names are trademarks of their respective owners and are used strictly for nominative compatibility.

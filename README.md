# OwO Harness

[![Apple Silicon M-Series](https://img.shields.io/badge/Apple_Silicon-M--Series_(arm64)-C8A86B?style=flat-square&labelColor=17191D)](.owo-spec/policies/apple-silicon-performance.md)
[![100% FOSS — MIT](https://img.shields.io/badge/100%25_FOSS-MIT-56D364?style=flat-square&labelColor=17191D)](LICENSE)
[![Zero-Network Core](https://img.shields.io/badge/Zero--Network-Core-39C5CF?style=flat-square&labelColor=17191D)](.owo-spec/CHARTER.md)
[![Security-to-a-Fault](https://img.shields.io/badge/Security-Fail_Closed-7C5CFF?style=flat-square&labelColor=17191D)](.owo-spec/policies/security.md)

Agent-agnostic workflow rules, guides, skills, status line, and the native Apple Silicon Rust TUI dashboard (**OwO Monitor**) - Layer 0 of **[The OwO Line](https://constdecimalserrno.dev/owo/)**.

> Works with any CLI or MCP coding agent - Claude Code, Codex, Antigravity, OpenCode, Goose, Cursor, Aider, or your own shell scripts. Free and open source forever, zero telemetry, zero vendor lock-in.

We dogfood **OwO Harness** to build every repository in `OwO-Workshop`. Host binaries (`owo-monitor`, `control-panel`) target **Apple Silicon M-series Macs (`aarch64-apple-darwin`)** with zero network calls and fail-closed defaults, while the rules, guides, skills, and shell tools stay portable and pull-only.

## The OwO Line

Every tool in **[The OwO Line](https://constdecimalserrno.dev/owo/)** works standalone with zero lock-in and shares one visual language, charter, and security contract.

| Layer | Product(s) | Repository | What it does |
|---|---|---|---|
| **Common Hub** | **OwO Spec** | [`OwO-Workshop/owo-spec`](https://github.com/OwO-Workshop/owo-spec) | Master charter, security & Apple Silicon policies, product design docs, JSON Schemas (`schemas/v1/`), Brand Kit, tokens |
| **Layer 0** | **OwO Harness & OwO Monitor** *(this repo)* | **[`OwO-Workshop/owo-harness`](https://github.com/OwO-Workshop/owo-harness)** | **Agent-agnostic rules, skills, guides, status line, browser control panel, and native Apple Silicon Rust TUI keep-awake dashboard** |
| **Layer 1 (Control)** | **OwO Control**, `owo` CLI/TUI & `owo mcp` | [`OwO-Workshop/owo-control`](https://github.com/OwO-Workshop/owo-control) | Optional native SwiftUI/AppKit/Metal configuration hub & Hardware Studio, `owo-config-core`, standalone zero-network `owo mcp` router, `owo-hw-broker`, 3-zone verified installer |
| **Layer 1 (Cockpit)** | **OwO Mux & OwO Buddy** | [`OwO-Workshop/owo-mux`](https://github.com/OwO-Workshop/owo-mux) | Native Apple Silicon Rust/GPUI Metal multiplexer for parallel local & remote SSH agent sessions with clean-room 2-color pixel companions |
| **Layer 1 (Voice)** | **OwO Speak** | [`OwO-Workshop/owo-speak`](https://github.com/OwO-Workshop/owo-speak) | Native Apple Silicon zero-network local dictation and encrypted `.owoe` raw meeting transcription |
| **Layer 2 (Hardware)** | **OwO Terminal, OwO Pad, OwO Studio & OwO Helper** | [`OwO-Workshop/owo-hardware`](https://github.com/OwO-Workshop/owo-hardware) | 100% FOSS (`build123d` + `KiCad 10` + `Blender 5.2.1 LTS`) CNC aluminum/brass AMOLED/audio companion (`ESP32-S3`), snap-on 3-key hot-swap keypad (`RP2040`/QMK), static web configurator, and macOS menu-bar hotkey helper |

## Works with Any Agent

`INSTALL.md` installs the same rulebook (`rules/AGENTS.md`), skills (`agentskills.io` layout), and local tools across every supported agent harness without lock-in. Agent-specific hooks are strictly optional adapters.

| Agent | Rules & Skills Integration | Optional Adapters & Telemetry |
|---|---|---|
| **Claude Code** | Installed via `INSTALL.md` + `$OWO_HOME/harnesses.md` | Optional `tools/statusline/statusline.py` adapter feeds `$OWO_HOME/cache/usage.txt` for **OwO Monitor**; optional artifact hook |
| **Codex** | Native `AGENTS.md` + `$OWO_HOME` skills via `INSTALL.md` | Compatible with `tools/macros/`, `tools/artifact/`, `tools/ticket-close/`, and **OwO Monitor** session tracking |
| **Antigravity (`agy`)** | Native rules + skills discovery via `INSTALL.md` | Native artifact opener bridge, `tools/macros/`, and **OwO Monitor** |
| **OpenCode** | Rules + skills mapping via `INSTALL.md` | Full CLI tools (`artifact`, `ticket-close`, `macros`) and **OwO Monitor** |
| **Goose** | Rules + skills mapping via `INSTALL.md` | Full CLI tools and **OwO Monitor** |
| **Cursor** | Workspace/user rules + skills via `INSTALL.md` | Full CLI tools and **OwO Monitor** |
| **Aider** | Conventions + workflow rules via `INSTALL.md` | Full CLI tools (`ticket-close`, `artifact`, `owo-monitor`) |
| **Any CLI / MCP / Shell** | Load `rules/AGENTS.md` directly; run `tools/` from any shell | Zero-dependency shell & Rust CLIs (`owo-monitor`, `artifact`, `new-ticket`, `new-chat`, `ticket-close`) |

## How It Sits on Your Machine

```mermaid
%%{init: {"flowchart": {"curve": "basis"}}}%%
flowchart TB
    extensions("<b>your extensions</b><br/>skills, hooks, rules, voice<br/>$OWO_HOME/extensions/")
    harness("<b>this harness</b><br/>rules, guides, skills, tools, packs<br/>$OWO_HOME/harness/")
    coding("<b>your coding harness</b><br/>the agent that runs the work")
    extensions -- "sits on" --> harness
    harness -- "sits on" --> coding
    classDef yellowSticky fill:#FFF1A8,stroke:#E0C200,stroke-width:1px,color:#1F1F1F
    classDef blueSticky fill:#CFE8FF,stroke:#6AA8E0,stroke-width:1px,color:#1F1F1F
    classDef greenSticky fill:#D4F5D0,stroke:#7CC47A,stroke-width:1px,color:#1F1F1F
    class extensions yellowSticky
    class harness blueSticky
    class coding greenSticky
```

Each layer sits on the one below it: this harness is a soft layer over your coding harness, and your own extensions sit on top.

It's cloned pull-only to `$OWO_HOME/harness/` (`$OWO_HOME` defaults to `~/.owo`, and automatically falls back to `~/context` on existing installs when unset and `~/.owo` is absent). This machine's own data (`credentials/`, `secret-access/`, `extensions/`, `audits/`, `artifacts/`, `machine.env`) sits beside it in `$OWO_HOME/`, outside git - `INSTALL.md` maps the layout.

## Install

Tell your agent:

```text
Install the harness from https://github.com/OwO-Workshop/owo-harness
```

It clones the repo and follows `INSTALL.md`. It asks you one thing up front: back up and wipe your old agent context first, or install over it.

## What's Here

- `INSTALL.md` - single-pass 7-harness installer. The only file that names specific agent harnesses.
- `rules/AGENTS.md` - the numbered global rules (`RULE-*`) every agent loads, plus a map of everything else.
- `guides/` - programming (`PROG-*`), voice (`VOICE-*`), and extensions (`EXT-*`): the skill packs this harness installs, and your own skills, hooks, and rules.
- `skills/` - repeatable skills (`ticket-runbook`, `clean-slate-audit`, `cleanup-comments`, `agent-fuzzing`, `control-panel`, `wipe-agent-context`).
- `extensions/suggested/` - apps worth having beside the harness. Suggestions only; nothing installs them. Not `$OWO_HOME/extensions/`, the machine's own.
- `templates/` - blanks a machine fills in: the credentials index and the extensions folder.
- `tools/` - small local tools every machine gets:
  - `tools/monitor/` - **OwO Monitor**, the native Apple Silicon Rust TUI dashboard (CPU, RAM, disks, project sizes, active agent sessions, per-process network, usage gauges, keep-awake).
  - `tools/control-panel/` - zero-dependency local-only (`127.0.0.1`) Rust browser control panel.
  - `tools/statusline/` - stdlib Python status-line writer feeding `$OWO_HOME/cache/usage.txt`.
  - `tools/artifact/`, `tools/macros/`, `tools/ticket-close/`, `tools/aliases/`, `tools/lib/` - shell tools with opt-in `owo-mux` bridge support.
- `.owo-spec/` - read-only synced mirror of [`OwO-Workshop/owo-spec`](https://github.com/OwO-Workshop/owo-spec) verified in CI (`check-owo-spec.yml`). See [`.owo-spec/products/owo-harness.md`](.owo-spec/products/owo-harness.md) for the full product design doc.

## License, Governance & Non-Affiliation

- **License:** [MIT License](LICENSE) (No CLA - Inbound = Outbound).
- **Governance:** [Master Charter](.owo-spec/CHARTER.md) · [Contributing](CONTRIBUTING.md) · [Security Policy](SECURITY.md) · [Trademark Policy](TRADEMARK.md)
- **Non-Affiliation:** **The OwO Line** (`OwO Harness`, `OwO Monitor`, `OwO Control`, `OwO Mux`, `OwO Speak`, `OwO Terminal`, `OwO Pad`, `OwO Studio`, `OwO Helper`) is an independent open-source project by [`constdecimalserrno`](https://constdecimalserrno.dev/owo/) (`@const_errno`). It is **not affiliated with, endorsed by, or sponsored by OWO / OWO Game (Boreal Technology S.L.)**, maker of wearable haptic gaming vests. `Claude` (Anthropic), `Codex` (OpenAI), `Antigravity` (Google), `Cursor`, and other third-party names are trademarks of their respective owners and are used strictly for nominative compatibility.

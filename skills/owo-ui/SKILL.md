---
name: owo-ui
description: "OwO UI and Control Plane: inspect or edit OwO product configs via owo config and owo mcp, open local product WebViews (owo ui <product>) in OwO Mux or a hardened loopback browser tab, and honor Pillar 5 1-click Micro-Approval Cards for trust-boundary actions."
---

# OwO UI

Drive any OwO Line product's config, local WebView, or trust-boundary approval flow from any coding agent (Claude Code, Codex, Antigravity, OpenCode, Goose, Cursor, Aider, or plain shell). Canonical contracts live in `.owo-spec/CHARTER.md`, `.owo-spec/products/owo-control.md`, and `.owo-spec/ui-kit/README.md`.

## 1. Pillar 5 Security Rule (Always Apply First)

Per `.owo-spec/CHARTER.md` Pillar 5 (**100% Agent-User Action Parity**), every product action is agent-invocable via `owo mcp` / `owo`, split cleanly at the trust boundary:

- **Direct execution (`allow` / `read-only`):** non-destructive reads, status queries, `owo config export-env`, and policy-allowed everyday controls (e.g., `owo_hardware_*` LED/AMOLED/Foley controls) execute directly per `~/.config/owo/mcp-policy.toml`.
- **Trust-boundary actions (`prompt-user` Micro-Approval Card):** call the product's `owo` / `owo mcp` command normally — the service resolves it to `prompt-user`, stages its own verified diff/action into a 1-click human **Micro-Approval Card** (`owo ui` / `owo ui approve` / `OwO Mux` `WKWebView`, rendered via `OwOUI.confirmApproval`) or macOS Touch ID prompt, and fails closed on `Deny` or `Escape`. Never fabricate approval summaries, silently auto-apply, or bypass a `prompt-user` gate by hand-editing config files:
  - **Config & policy writes:** every agent-invoked `~/.config/owo/*.toml` write (`services.config.allow_writes: false`) and any `~/.config/owo/mcp-policy.toml` proposal.
  - **Software installs & purges:** `owo install` and `owo uninstall` / `--purge-data` (3-zone B1/B2/B3 verified pipeline).
  - **Mux orchestration:** enabling `allow_orchestrate` or cross-pane `send_keys` / `read_terminal` / `orchestrate` from PTY descendants.
  - **Encrypted `OwO Speak` vaults:** unlocking `.owoe` transcripts (`16 KiB` cap, `10-min` TTL RAM lease), personal dictionary/snippet vault writes, and model installs (raw audio and Keychain keys are never exported).
  - **Destructive hardware / firmware:** `system.factory_wipe`, `espflash`, and Vial EEPROM keymap writes.
  - **Zone A harness actions:** privileged mutations or script executions from Zone B.

## 2. Config & MCP (`owo config` / `owo mcp`)

Non-secret declarative config lives in `~/.config/owo/{owo,mux,speak,hardware,harness,mcp-policy}.toml` (`0700` dir, `0600` files, validated against `.owo-spec/schemas/v1/*.schema.json`; shell consumers read `owo config export-env`).

Prefer the standalone zero-network `owo mcp` stdio router (all allowed services) or single-service mode `owo mcp --service control|config|mux|speak|hardware|harness` with canonical underscore wire names:

| Service | Wire prefix | Default tier & `prompt-user` gate |
|---|---|---|
| OwO Control & Config | `owo_control_*`, `owo_config_*` | `read-only` — TOML writes, `mcp-policy.toml`, `install`/`uninstall` -> `prompt-user` |
| OwO Mux | `owo_mux_*` | `read-only` — `allow_orchestrate` & PTY cross-pane actions -> `prompt-user` |
| OwO Speak | `owo_speak_*` | `off` — opt-in Touch ID / Micro-Approval Card for `.owoe` vaults & models |
| OwO Hardware | `owo_hardware_*` | `allow` — `system.factory_wipe`, `espflash`, Vial EEPROM writes -> `prompt-user` |
| OwO Harness & Monitor | `owo_harness_*` | `read-only` — Zone A mutations/executors -> `prompt-user` |

Never silently mutate external agent configs (`~/.claude.json`, `~/.codex`, `~/.gemini`, Cursor); use `owo mcp print`, `owo mcp doctor`, or interactive / approval-gated `owo mcp register --apply`.

## 3. Open Local Product WebViews (`owo ui <product>`)

Launch any product's on-demand local WebView styled by `.owo-spec/ui-kit/` and `.owo-spec/themes/` (9 shared presets, default `owo_brass`):

```sh
owo ui <product>
```

- **Canonical product surfaces:** `control` (hub & `owo.toml` / `config` view), `mux`, `speak`, `hardware` (Hardware Studio via `owo-hw-broker`), `harness`, `mcp` (policy viewer), and `install` (3-zone add-on installer).
- **Dual zero-lock-in transport:**
  1. **Inside `OwO Mux.app` (primary):** renders in `OwO Mux`'s terminal-space `WKWebView` via `owo-ui://` -> `0600` `AF_UNIX` (`getpeereid()` + `LOCAL_PEERTOKEN`), **0 TCP ports**.
  2. **Outside `OwO Mux` (browser fallback):** binds ephemeral `127.0.0.1` loopback hardened by `guard.rs` (`Origin`/`Host` loopback allowlist + 32-hex `X-OwO-Token`), opens a browser tab, and auto-exits on close.
- **Security & CSP:** Every WebView enforces the strict zero-network CSP in `.owo-spec/ui-kit/README.md` (`default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; font-src 'self'; connect-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'`). Never log or echo the loopback `X-OwO-Token` (`RULE-036`), and treat a denied/closed approval card as final — never retry silently.

## 4. When `owo` Is Not Installed

Check `command -v owo`. If absent, do not bypass Pillar 5 gates by hand-editing `~/.config/owo/` — report that `owo` (`OwO-Workshop/owo-control` / `Formula/owo.rb`) is not installed, keep inspection read-only against `.owo-spec/schemas/v1/`, or use the `control-panel` skill for `OwO Harness` machine setup.

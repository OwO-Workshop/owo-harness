---
name: owo-ui
description: "OwO UI and Control Plane: inspect or edit OwO configs via owo config and owo mcp, open any product's local WebView (owo ui config|mux|speak|hardware|harness|install) in OwO Mux or a hardened loopback browser tab, and stage 1-click human Micro-Approval Cards (owo ui approve) for Pillar 5 trust-boundary actions."
---

# OwO UI

Drive any OwO Line product's config, local WebView inspector, or human approval card from any coding agent (Claude Code, Codex, Antigravity, OpenCode, Goose, Cursor, Aider, or plain shell). Everything routes through the same zero-network core (`owo`, `owo ui`, `owo mcp`) styled by `.owo-spec/ui-kit/` and `.owo-spec/themes/`.

## 1. Pillar 5 Security Rule (Always Apply First)

Per `.owo-spec/CHARTER.md` Pillar 5 (**100% Agent-User Action Parity**), every product capability is invokable by an agent, split cleanly at the trust boundary:

- **Everyday actions -> run directly via `owo config` / `owo mcp`:** non-destructive reads, status checks, theme/view switches, and policy-allowed `owo_<service>_<action>` calls governed by `~/.config/owo/mcp-policy.toml`.
- **Trust-boundary actions -> stage a 1-click Micro-Approval Card (`owo ui approve`):** NEVER silently auto-apply, bypass, or hand-edit around a trust boundary. Stage the exact diff/scope and let the human approve or deny (failing closed on `Deny` or `Escape`):
  - **Software installs & purges:** `owo install`, `owo uninstall` / `--purge-data` (3-zone B1/B2/B3 verified pipeline).
  - **MCP policy edits:** any change to `~/.config/owo/mcp-policy.toml` (human-only, immutable via silent MCP writes).
  - **Mux orchestration:** enabling `allow_orchestrate` or cross-pane `send_keys` / `read_terminal` / `orchestrate` from PTY descendants.
  - **Encrypted `OwO Speak` transcripts & vaults:** unlocking `.owoe` transcripts requires Touch ID or a Micro-Approval Card (PID-scoped RAM lease, `16 KiB` cap, `10-min` TTL; raw audio and Keychain keys are never exported).
  - **Destructive hardware / firmware actions:** `system.factory_wipe`, `espflash`, and Vial EEPROM keymap writes on `OwO Terminal` / `OwO Pad`.
  - **Privileged Zone A harness mutations:** modifying harness scripts or invoking Zone A executors from Zone B.

## 2. Inspect & Edit Config (`owo config` / `owo mcp`)

Non-secret declarative config lives in `~/.config/owo/` (`0700` dir, `0600` files: `owo.toml`, `mux.toml`, `speak.toml`, `hardware.toml`, `harness.toml`, `mcp-policy.toml`), validated against `.owo-spec/schemas/v1/*.schema.json` with `< 5 ms` `kqueue` hot reload:

```sh
owo config get <key>
owo config set <key> <value>
owo config validate
owo config export-env
```

For MCP-capable agents, prefer the local zero-network `owo mcp` stdio router (or single-service mode `owo mcp --service control|config|mux|speak|hardware|harness`) using canonical underscore wire names:

| Service | Wire prefix | Default policy |
|---|---|---|
| OwO Control & Config | `owo_control_*`, `owo_config_*` | `read-only` (writes `prompt-user`) |
| OwO Mux | `owo_mux_*` | `read-only` (orchestration `prompt-user`) |
| OwO Speak | `owo_speak_*` | `off` (opt-in `prompt-user` + Touch ID) |
| OwO Hardware | `owo_hardware_*` | `allow` (destructive/EEPROM `prompt-user`) |
| OwO Harness & Monitor | `owo_harness_*` | `read-only` (Zone A actions `prompt-user`) |

Never silently edit external agent config files (`~/.claude.json`, `~/.codex`, `~/.gemini`, Cursor); use `owo mcp print`, `owo mcp doctor`, or interactive / approval-gated `owo mcp register --apply`.

## 3. Open Local Product WebViews (`owo ui <surface>`)

Open a product's on-demand local WebView whenever the user asks to configure a product visually, inspect hardware/themes, or review a staged change:

```sh
owo ui <surface>
```

| Surface | What it opens |
|---|---|
| `config` | Shared hub (`~/.config/owo/owo.toml`, 9 theme presets, profiles, MCP policy viewer) |
| `mux` | `OwO Mux` cockpit & `OwO Buddy` settings (`mux.toml`) |
| `speak` | `OwO Speak` ASR, cleanup, pill & meeting settings (`speak.toml`; never exposes plaintext vaults) |
| `hardware` | Hardware Studio via `owo-hw-broker` (`OwO Terminal` AMOLED/RGB/Foley, `OwO Pad` 4-layer keymaps, `OwO Helper` macros, 3D Digital Twin) |
| `harness` | `OwO Harness` & `OwO Monitor` settings (`harness.toml`) |
| `install` | 3-zone verified package installer & add-on manager (`owo-fetch` + offline verifier / `.owo-pkg`) |

### Dual Zero-Lock-In Transport

`owo ui` automatically picks the tightest local transport with zero user setup:

1. **Inside `OwO Mux.app` (primary):** renders directly inside `OwO Mux`'s terminal-space `WKWebView` over custom scheme `owo-ui://` bridged to a `0600` `AF_UNIX` socket (`getpeereid()` + `LOCAL_PEERTOKEN`) — **0 TCP ports**.
2. **Outside `OwO Mux` (browser fallback):** starts an ephemeral `127.0.0.1` loopback server hardened by `guard.rs` (`Origin`/`Host` loopback allowlist, 32-hex `X-OwO-Token` header, `64 KiB` body / `64` JSON depth caps), opens a browser tab, and auto-exits on tab close or idle timeout.

## 4. Stage Micro-Approval Cards (`owo ui approve`)

When an action crosses a Pillar 5 trust boundary (or an MCP tool returns `prompt-user`), open a 1-click Micro-Approval Card showing the exact scope and diff:

```sh
owo ui approve --action <id> --scope "<target>" --summary "<plain-english-impact>"
```

- Renders via `OwOUI.confirmApproval({ title, badge, summary, scope, diffLines, danger })` in `.owo-spec/ui-kit/owo-ui.js`.
- Never log, echo, or forward the loopback `X-OwO-Token` or any secret value in chat output (`RULE-036`).
- Treat a denied, closed, or timed-out card as final (`false`) — never retry silently.

## 5. Shared UI Kit & Fallback

- **Single design system:** Every `owo ui` surface loads only local `.owo-spec/` assets (`tokens/tokens.css`, `themes/themes.css` with 9 presets defaulting to `owo_brass`, `ui-kit/owo-ui.css`, `ui-kit/owo-ui.js`, `< 30 KiB` self-hosted OFL fonts) under strict CSP (`default-src 'self'; connect-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'`) — zero CDNs, zero `eval`, zero untrusted `innerHTML`.
- **If `owo` is not installed:** check `command -v owo`. Do not fake or bypass `owo ui approve` — report that `owo` (`OwO-Workshop/owo-control` / `Formula/owo.rb`) is missing, use read-only inspection against `.owo-spec/schemas/v1/`, or use the `control-panel` skill for local `OwO Harness` setup.

---
name: owo-ui
description: "OwO UI and Control Plane: inspect or edit OwO product configs via owo config and owo mcp, open headless product WebViews (owo ui <surface>[/<path>]) as OwO Mux webview sessions or hardened loopback browser tabs, and honor Pillar 5 1-click Micro-Approval Cards for trust-boundary actions."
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
  - **Physical safety (`OwO Print`):** slicing, telemetry, `.3mf` inspection, and camera snapshots run directly; starting prints, FTPS uploads, heating and motion, plate-clear confirmation, and printer config writes always go through a 1-click Micro-Approval Card. Never echo Keychain access codes.
  - **Zone A harness actions:** privileged mutations or script executions from Zone B.

## 2. Config & MCP (`owo config` / `owo mcp`)

Non-secret declarative config lives in `~/.config/owo/{owo,mux,speak,hardware,macros,maker,print,harness,mcp-policy}.toml` (`0700` dir, `0600` files, validated against `.owo-spec/schemas/v1/*.schema.json`; shell consumers read `owo config export-env`).

Prefer the standalone zero-network `owo mcp` stdio router (all allowed services), single-service mode `owo mcp --service control|config|mux|speak|hardware|macros|maker|print|harness`, or one of the 3 canonical Persona Suite profiles `owo mcp --profile dev|maker|hardware` (`dev`: `owo-control`, `owo-harness`, `owo-mux`, `owo-speak`, `owo-macros`; `maker`: `owo-maker`, `owo-print`, paired alongside official Figma MCP; `hardware`: `owo-hardware-terminal`, `owo-hardware-pad`) with canonical underscore wire names:

| Service | Wire prefix | Default tier & `prompt-user` gate |
|---|---|---|
| OwO Control & Config | `owo_control_*`, `owo_config_*` | `read-only` — TOML writes, `mcp-policy.toml`, `install`/`uninstall` -> `prompt-user` |
| OwO Mux | `owo_mux_*` | `read-only` — `allow_orchestrate` & PTY cross-pane actions -> `prompt-user` |
| OwO Speak | `owo_speak_*` | `off` — opt-in Touch ID / Micro-Approval Card for `.owoe` vaults & models |
| OwO Hardware | `owo_hardware_*` | `allow` — `system.factory_wipe`, `espflash`, Vial EEPROM writes -> `prompt-user` |
| OwO Macros | `owo_macros_*` | `read-only` — `macros.toml` writes (actions, keypad profile, hop hotkey) & macro execution -> `prompt-user` |
| OwO Maker | `owo_maker_*` | `read-only` — zero cloud uploads (`ADR-0014`); baseline CAD/ECAD & `maker.toml` writes -> `prompt-user` |
| OwO Print | `owo_print_*` | `read-only` — starting prints, FTPS uploads, heating/motion, plate-clear confirmation & `print.toml` writes -> `prompt-user` |
| OwO Harness & Monitor | `owo_harness_*` | `read-only` — Zone A mutations/executors -> `prompt-user` |

Never silently mutate external agent configs (`~/.claude.json`, `~/.codex`, `~/.gemini`, Cursor); use `owo mcp print`, `owo mcp doctor`, or interactive / approval-gated `owo mcp register --apply`.

## 3. Headless `owo ui` Launcher Contract (`owo ui <surface>[/<path>]`)

The OwO Line is **headless**: no product ships a native settings window or a menu-bar status item/menu (`OwO Mux.app` keeps its standard macOS app menu bar and serves its own settings at `owo ui mux`; `OwO Speak`'s dictation pill is a runtime overlay, never settings), and product-private UI transports are forbidden. Every product's settings, inspector, and approval UI opens through one trusted launcher styled by `.owo-spec/ui-kit/` and `.owo-spec/themes/` (9 shared presets, default `owo_brass`):

```sh
owo ui <surface>[/<path>] [--detach] [--json] [--browser] [--no-open] [--idle-timeout-secs <n>]
owo ui hardware/setup --detach --json
owo ui print/jobs --detach --json
```

- **Canonical surfaces:** `config` (shared `owo.toml`, themes, profiles, MCP policy view), `mux`, `speak`, `hardware` (Terminal & Pad configurator via `owo-hw-broker`), `macros` (OwO Macros hotkeys, keypad profiles, actions, permissions), `maker` (OwO Maker local CAD/ECAD/Blender/DFM), `harness`, `install` (3-zone add-on installer), `approve` (Micro-Approval Cards), and `print` (OwO Print). Unknown surfaces and invalid subpaths (`..`, control chars, segments starting with `-`, > 128 bytes) fail closed.
- **Launcher flags:**
  - `--detach`: return as soon as the surface is open (Mux handoff complete or loopback server up and browser tab launched); daemons always pass `--detach`.
  - `--json`: print one JSON object `{"opened_in": "mux" | "browser" | "none", "url"?: "<loopback url>"}` (`"none"` when `--no-open` is passed; `url` is present for `"browser"` and `"none"`).
  - `--browser`, `--no-open`, `--idle-timeout-secs <n>`: force loopback browser mode, print the loopback URL without launching a browser, or tune idle exit.
- **Dual zero-lock-in transport:**
  1. **Inside `OwO Mux.app` (primary):** opens as a **webview session** (a persisted sidebar session/tab — several surfaces can be open at once, never replacing the terminal) in `OwO Mux`'s `WKWebView` via `owo-ui://` -> `0600` `AF_UNIX` (`getpeereid()` + `LOCAL_PEERTOKEN`), **0 TCP ports**.
  2. **Outside `OwO Mux` (browser fallback):** binds ephemeral `127.0.0.1` loopback hardened by `ui_guard.rs` (`Origin`/`Host` loopback allowlist + 32-hex `X-OwO-Token`), opens a browser tab, and auto-exits on close or idle.
- **Security & CSP:** Every WebView enforces the strict zero-network CSP in `.owo-spec/ui-kit/README.md` (`default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; font-src 'self'; connect-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'`). Never log or echo the loopback `X-OwO-Token` (`RULE-036`), and treat a denied/closed approval card as final — never retry silently.

## 4. OwO Mux Sessions, Sidebar States & `[mux.apps.*]` Presets

`OwO Mux` hosts three generic session kinds in the sidebar (plus right-panel `owo-artifact://` `WKWebView` artifact panes):

1. **Terminal / Agent PTY:** native local PTYs and remote `tmux -CC` panes.
2. **WebView Sessions (`owo-ui://`):** persisted sidebar sessions for `owo ui <surface>[/<path>]` over `0600` `AF_UNIX` (**0 TCP ports**); several can stay open at once and re-opening `(surface, path)` focuses the existing session.
3. **Docked External App Sessions:** local macOS apps pixel-locked to the cockpit pane rect via `stage-rect` / `watch-stage` over `0600` `AF_UNIX` `control.sock` — zero Screen Recording TCC, zero synthetic input, and full Non-Native **Borderless Full Screen (`⇧⌘F`)** support. Per `ADR-0002`, external app bridges live in their own repositories and speak strictly over `0600` `AF_UNIX` `control.sock`.

- **4-state sidebar attention vocabulary:**
  - `running` — green
  - `needs_attention` — breathing yellow
  - `error` — breathing red
  - `stopped` — dimmed
- **In-place PTY adoption (`OWO_MUX_SESSION_ID`):** Every local `OwO Mux` PTY exports `OWO_MUX_SESSION_ID`. Pass `--adopt-session "$OWO_MUX_SESSION_ID"` to `register-app` to promote the current terminal tab in-place (verified fail-closed via `LOCAL_PEERPID`), and call `release-app` (or let the tracked `pid` exit) to restore the original PTY tab cleanly.
- **Argv-safe shell helpers (`tools/lib/owo-mux.sh`):** Source `tools/lib/owo-mux.sh` for Bash/Zsh wrappers: `owo_ui_open` (validates `<surface>[/<path>]` and flags before calling `owo ui`, failing closed if `owo` is missing) and the Mux session helpers (`owo_mux_register_app`, `owo_mux_set_status`, `owo_mux_stage_rect`, `owo_mux_release_app`) that fail open cleanly (exit `0`, silent) when `OwO Mux` is absent, stopped, or over SSH, while failing closed on unsafe/tampered sockets.
- **Declarative `[mux.apps.*]` presets:** Open `owo ui mux` to manage `[mux.apps.*]` presets in `~/.config/owo/mux.toml`, or use read-only `owo_control_list_mux_apps` and Pillar 5 Micro-Approval-gated `owo_control_set_mux_app` / `owo_control_remove_mux_app` without hand-editing `~/.config/owo/mux.toml`.

## 5. When `owo` Is Not Installed

Check `command -v owo`. If absent, do not bypass Pillar 5 gates by hand-editing `~/.config/owo/` — report that `owo` (`OwO-Workshop/owo-control` / `Formula/owo.rb`) is not installed, keep inspection read-only against `.owo-spec/schemas/v1/`, or use the `control-panel` skill for `OwO Harness` machine setup.

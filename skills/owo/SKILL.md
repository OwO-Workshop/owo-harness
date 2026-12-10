---
name: owo
description: "OwO Helper (/owo): drive installed OwO MCP services — Mux, config, themes, MCP policy, builds, owo ui WebViews, Pillar 5 approvals."
---

# OwO Helper (`/owo`)

Interactive helper for The OwO Line. Canonical specs live in `.owo-spec/CHARTER.md`, `.owo-spec/products/owo-control.md`, and `.owo-spec/ui-kit/README.md`.

## 1. Bootstrap (Run First on Activation)

Before acting on the user's request, build a live picture of the suite:

1. Call `owo_control_get_status`, `owo_control_list_services`, and `owo_config_status`.
2. Inspect the `owo_*` MCP tools currently available in your session.
3. **CLI fallback:** If those bootstrap MCP tools are absent or disabled (e.g., under `--profile maker|hardware`), check `command -v owo` and run `owo status --json` and `owo mcp doctor --json` via shell.
4. **When `owo` is not installed:** Report that `owo` (`OwO-Workshop/owo-control` / `Formula/owo.rb`) is missing, keep inspection read-only against `.owo-spec/schemas/v1/`, or use the `control-panel` skill for `OwO Harness` setup.

**Done when** you know every installed/running OwO service, its `mcp-policy.toml` tier (`allow` / `read-only` / `prompt-user` / `deny` / `off`), and which `owo_*` tools are live.

## 2. Suite Routing, Config & Build Verification

Route natural-language requests (e.g., *"spin up 3 sessions in mux and rename them"*, *"report on all sessions"*, *"open speak settings"*, *"change the color scheme to dark"*, *"verify my installed OwO builds"*) directly across the canonical underscore MCP prefixes:

| Service | Wire prefix | Default tier & opt-in `prompt-user` / `deny` overrides |
|---|---|---|
| OwO Control & Config | `owo_control_*`, `owo_config_*` | `allow` — opt-in `prompt-user`/`deny` for TOML writes, `mcp-policy.toml`, `install`/`uninstall` |
| OwO Mux | `owo_mux_*` | `allow` — opt-in `prompt-user`/`deny` for `allow_orchestrate` & PTY cross-pane actions |
| OwO Speak | `owo_speak_*` | `allow` — opt-in `prompt-user` / Touch ID for `.owoe` vaults & models |
| OwO Hardware | `owo_hardware_*` | `allow` — opt-in `prompt-user`/`deny` for `system.factory_wipe`, `espflash`, Vial EEPROM writes |
| OwO Macros | `owo_macros_*` | `allow` — opt-in `prompt-user`/`deny` for `macros.toml` writes & macro execution |
| OwO Room | `owo_room_*` | `allow` — zero idle ports, zero cloud relay; opt-in `prompt-user`/`deny` for `start`, `admit_peer`, `share_terminal`, `grant_terminal_input` & `room.toml` writes (kill-switches `AllowSafety`) |
| OwO Maker | `owo_maker_*` | `allow` — zero cloud uploads (`ADR-0014`); opt-in `prompt-user`/`deny` for baseline CAD/ECAD & `maker.toml` writes |
| OwO Print | `owo_print_*` | `allow` — opt-in `prompt-user`/`deny` for starting prints, FTPS uploads, heating/motion, plate-clear confirmation & `print.toml` writes |
| OwO Harness & Monitor | `owo_harness_*` | `allow` — opt-in `prompt-user`/`deny` for Zone A mutations/executors (`RULE-036` secret boundaries always enforced) |

- **Authoritative ecosystem specs:** Call `owo_control_read_spec` whenever you need canonical OwO Line details (`CHARTER.md`, `products/*.md`, `schemas/v1/*.schema.json`) instead of guessing or requiring a local `owo-spec` checkout:
  - Omit `doc` to list available spec keys, or pass a doc key such as `CHARTER.md`, `products/owo-mux.md`, or `schemas/v1/mux.schema.json`.
- **Build verification (Zone B3):**
  - Call `owo_control_verify_installed` to verify all installed OwO builds on demand (SHA-256 + `codesign` / `stapler` + offline `.sigstore.json` verification).
  - Call `owo_control_verify_build` to verify any downloaded release artifact on demand against `SHA256SUMS.txt` and its `.sigstore.json` bundle.
- **Declarative config:** Non-secret config lives in `~/.config/owo/{owo,mux,speak,hardware,macros,room,maker,print,harness,mcp-policy}.toml` (`0700` dir, `0600` files, validated against `.owo-spec/schemas/v1/*.schema.json`; shell consumers read `owo config export-env`).
- **MCP router modes:** Prefer the standalone zero-network `owo mcp` stdio router (all allowed services), single-service `owo mcp --service control|config|mux|speak|hardware|macros|room|maker|print|harness`, or one of the 3 canonical Persona Suite profiles `owo mcp --profile dev|maker|hardware` (`dev`: `owo-control`, `owo-harness`, `owo-mux`, `owo-speak`, `owo-macros`, `owo-room`; `maker`: `owo-maker`, `owo-print`, alongside official Figma MCP; `hardware`: `owo-hardware-terminal`, `owo-hardware-pad`).
- **External agent configs:** Manage `~/.claude.json`, `~/.codex`, `~/.gemini`, and Cursor via `owo mcp print`, `owo mcp doctor`, or interactive / approval-gated `owo mcp register --apply` instead of mutating them directly.

## 3. Missing, Stopped, or Restricted (`off` / `deny`) Services

When a requested service is stopped, missing, or restricted (`off` / `deny` / `read-only`) in `~/.config/owo/mcp-policy.toml`:

1. Report its exact status and policy tier from bootstrap.
2. Offer to start the service or open `owo ui config` (MCP policy view) or `owo ui <surface>` so the user can adjust `mcp-policy.toml` or launch it.

## 4. Pillar 5 Default-Open Parity, Opt-In Micro-Approval Cards & Physical Safety

Per `.owo-spec/CHARTER.md` Pillar 5 (**100% Agent-User Action Parity**), every product action is agent-invocable via `owo mcp` / `owo` under the **Start-Free Default** (`allow` when `~/.config/owo/mcp-policy.toml` is absent or minimal), with opt-in `prompt-user` / `deny` / `read-only` rules:

- **Direct execution (`allow`, default):** When no stricter rule applies in `~/.config/owo/mcp-policy.toml`, reads and actions execute directly with zero approval prompts while preserving Pillar 2 host-security invariants (`RULE-036` secret boundaries, `0700`/`0600` permissions, fail-closed on tampered/malformed `mcp-policy.toml`).
- **Opt-in trust-boundary gates (`prompt-user` Micro-Approval Card / `deny`):** When the user opts into `prompt-user` (per-service, per-action, or `allow_execution = false`) in `~/.config/owo/mcp-policy.toml`, the service stages its verified diff/action into a 1-click human **Micro-Approval Card** (`owo ui` / `owo ui approve` / `OwO Mux` `WKWebView`, rendered via `OwOUI.confirmApproval`) or macOS Touch ID prompt, and fails closed on `Deny` or `Escape`. Always surface approval cards cleanly, treat denials as final, and never bypass an opt-in `prompt-user` or `deny` rule by hand-editing `~/.config/owo/mcp-policy.toml`:
  - **Config & policy writes:** `~/.config/owo/*.toml` writes and `~/.config/owo/mcp-policy.toml` updates (opt-in `immutable_via_mcp = true` or `prompt-user`).
  - **Software installs & purges:** `owo install` and `owo uninstall` / `--purge-data` (3-zone B1/B2/B3 verified pipeline).
  - **Mux orchestration:** `allow_orchestrate` and cross-pane `send_keys` / `read_terminal` / `orchestrate` (opt-in `deny_pty_descendants = true` blocks PTY descendants).
  - **Encrypted `OwO Speak` vaults:** unlocking `.owoe` transcripts (`16 KiB` cap, `10-min` TTL RAM lease), personal dictionary/snippet vault writes, and model installs (raw audio and Keychain keys are never exported).
  - **Destructive hardware / firmware:** `system.factory_wipe`, `espflash`, and Vial EEPROM keymap writes.
  - **Physical safety (`OwO Print`):** slicing, telemetry, `.3mf` inspection, and camera snapshots run directly; starting prints, FTPS uploads, heating and motion, plate-clear confirmation, and printer config writes can be gated behind a 1-click Micro-Approval Card via `mcp-policy.toml`. Keep Keychain access codes secret (never echo them).
  - **Direct P2P rooms (`OwO Room`):** status, peer/knock inspection, join link, and `AllowSafety` kill-switches (`owo_room_stop`, `owo_room_kick_peer`, `owo_room_reject_knock`, `owo_room_revoke_terminal_share`, `owo_room_mute_local`) run directly; starting a room (`owo_room_start`), admitting knocking guests (`owo_room_admit_peer`), Phase 3 terminal sharing and remote PTY input (`owo_room_share_terminal`, `owo_room_grant_terminal_input`), and `room.toml` writes (`owo_room_config_write`) can be gated behind a 1-click Micro-Approval Card via `mcp-policy.toml`. Keep optional BYO TURN credentials in Keychain (never in `room.toml`).
  - **Zone A harness actions:** privileged mutations or script executions obey `~/.config/owo/mcp-policy.toml` (`allow` by default; opt-in `prompt-user`/`deny`/`read-only`) while always enforcing `RULE-036` secret boundaries.

## 5. Headless `owo ui` Launcher Contract (`owo ui <surface>[/<path>]`)

The OwO Line is **headless**: no product ships a native settings window or menu-bar status item (`OwO Mux.app` keeps its standard macOS app menu bar and serves settings at `owo ui mux`; `OwO Speak`'s dictation pill is a runtime overlay, never settings), and product-private UI transports are forbidden. Every settings, inspector, and approval surface opens through one trusted launcher styled by `.owo-spec/ui-kit/` and `.owo-spec/themes/` (9 shared presets, default `owo_brass`):

```sh
owo ui <surface>[/<path>] [--detach] [--json] [--browser] [--no-open] [--idle-timeout-secs <n>]
owo ui hardware/setup --detach --json
owo ui print/jobs --detach --json
```

- **Canonical surfaces:** `config` (shared `owo.toml`, themes, profiles, MCP policy view), `mux`, `speak`, `hardware` (Terminal & Pad configurator via `owo-hw-broker`), `macros` (OwO Macros hotkeys, keypad profiles, actions, permissions), `room` (OwO Room host control plane, knocking room & co-working), `maker` (OwO Maker local CAD/ECAD/Blender/DFM), `harness`, `install` (3-zone add-on installer), `approve` (Micro-Approval Cards), and `print` (OwO Print). Unknown surfaces and invalid subpaths (`..`, control chars, segments starting with `-`, > 128 bytes) fail closed.
- **Launcher flags:**
  - `--detach`: return once the surface is open (Mux handoff complete or loopback server up and browser tab launched); daemons always pass `--detach`.
  - `--json`: print one JSON object `{"opened_in": "mux" | "browser" | "none", "url"?: "<loopback url>"}` (`"none"` with `--no-open`; `url` is present for `"browser"` and `"none"`).
  - `--browser`, `--no-open`, `--idle-timeout-secs <n>`: force loopback browser mode, print the loopback URL without launching a browser, or tune idle exit.
- **Dual zero-lock-in transport:**
  1. **Inside `OwO Mux.app` (primary):** opens as a **webview session** (a persisted sidebar session/tab — several surfaces can stay open at once) in `OwO Mux`'s `WKWebView` via `owo-ui://` -> `0600` `AF_UNIX` (`getpeereid()` + `LOCAL_PEERTOKEN`), **0 TCP ports**.
  2. **Outside `OwO Mux` (browser fallback):** binds ephemeral `127.0.0.1` loopback hardened by `ui_guard.rs` (`Origin`/`Host` loopback allowlist + 32-hex `X-OwO-Token`), opens a browser tab, and auto-exits on close or idle.
- **Security & CSP:** Every WebView enforces `.owo-spec/ui-kit/README.md`'s zero-network CSP (`default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data:; font-src 'self'; connect-src 'self'; object-src 'none'; base-uri 'none'; frame-ancestors 'none'`). Keep the loopback `X-OwO-Token` secret (`RULE-036`).

## 6. OwO Mux Sessions, Sidebar States & Shell Helpers

`OwO Mux` hosts three sidebar session kinds (plus right-panel `owo-artifact://` `WKWebView` artifact panes):

1. **Terminal / Agent PTY:** native local PTYs and remote `tmux -CC` panes.
2. **WebView Sessions (`owo-ui://`):** persisted sidebar sessions for `owo ui <surface>[/<path>]` over `0600` `AF_UNIX` (**0 TCP ports**); re-opening `(surface, path)` focuses the existing session.
3. **Docked External App Sessions:** local macOS apps pixel-locked to the cockpit pane rect via `stage-rect` / `watch-stage` over `0600` `AF_UNIX` `control.sock` — zero Screen Recording TCC, zero synthetic input, and Non-Native **Borderless Full Screen (`⇧⌘F`)** support. Per `ADR-0002`, external app bridges live in their own repositories and speak strictly over `0600` `AF_UNIX` `control.sock`.

- **4-state sidebar attention vocabulary:** `running` (green), `needs_attention` (breathing yellow), `error` (breathing red), `stopped` (dimmed).
- **In-place PTY adoption (`OWO_MUX_SESSION_ID`):** Every local `OwO Mux` PTY exports `OWO_MUX_SESSION_ID`. Pass `--adopt-session "$OWO_MUX_SESSION_ID"` to `register-app` to promote the current terminal tab in-place (verified fail-closed via `LOCAL_PEERPID`), and call `release-app` (or let the tracked `pid` exit) to restore the original PTY tab.
- **Argv-safe shell helpers (`tools/lib/owo-mux.sh`):** Source `tools/lib/owo-mux.sh` for Bash/Zsh wrappers: `owo_ui_open` (validates `<surface>[/<path>]` and flags before calling `owo ui`, failing closed if `owo` is missing) and the Mux session helpers (`owo_mux_register_app`, `owo_mux_set_status`, `owo_mux_stage_rect`, `owo_mux_release_app`) that fail open cleanly (exit `0`, silent) when `OwO Mux` is absent, stopped, or over SSH, while failing closed on unsafe/tampered sockets.
- **Declarative `[mux.apps.*]` presets:** Open `owo ui mux` to manage `[mux.apps.*]` presets in `~/.config/owo/mux.toml`, or use `owo_control_list_mux_apps` and `owo_control_set_mux_app` / `owo_control_remove_mux_app` (gated by a Micro-Approval Card when opted into `prompt-user`).

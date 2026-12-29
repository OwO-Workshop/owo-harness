---
name: owo
description: "OwO Helper (/owo): drive installed OwO v2 services over owod.sock — Mux, PTYd, config, doctor, daemon, capture, and MCP."
---

# OwO Helper (`/owo`)

Interactive helper for **The OwO Line v2** (`OwO-Workshop/owo-core`, single root `~/.owo/`, outbound-only `AF_UNIX` `owod.sock` at `$OWO_HOME/global/run/owod.sock`).

## 1. Bootstrap (Run First on Activation)

Before acting on the user's request, build a live picture of the suite against the **live running manifest**, even when local repo code is newer:

1. **MCP tools (preferred):** 2-step progressive discovery — call `owo_discover` with no `service_id` for the catalog summary, then `owo_discover(service_id)` for that service's exact action, argument/result schemas, and owner-declared state keys. Call `owo_state` (`service_id`, optional `key`) to inspect live `StateTable` projections.
2. **CLI routes:** When calling `owo` from shell, resolve the binary via `owo_bin()` (`tools/lib/owo-home.sh`: `$OWO_HOME/global/releases/current/bin/owo`, `$OWO_HOME/global/releases/current/owo`, `~/.local/bin/owo`, `PATH`) and run:
   - `owo --discover [service_id]` — live services, actions, and schemas
   - `owo --state <service_id> [key]` — published read-only state projections
   - `owo config get [key]` / `owo config set key=value [key=value ...]` — versioned config (`owo.db` `config_kv` + `config_history`)
   - `owo doctor [--fix] [--strict]` — offline-safe layout, permission, socket, and manifest health checks
   - `owo daemon <install|start|stop|restart|status>` — macOS LaunchAgent lifecycle
   - `owo mcp [--list-tools]` — sanitized stdio MCP server and tool catalog
3. **When `owo` is not installed:** Report that `owo` (`OwO-Workshop/owo-core` / `OwO-Workshop/homebrew-owo`) is missing, keep inspection read-only, or run `harness-setup` for OwO Harness setup.

**Done when** you know which services are live via `owod.sock`, their advertised actions, and whether `owo doctor` reports any issues.

## 2. Suite Routing, Frozen 5-Primitive Kernel & Config

`owod` is frozen at 5 kernel verb families (`service.*`, `config.*`, `state.*`/`events.*`, `log.*`, `stream.open`) over a single `0600` `AF_UNIX` socket (`$OWO_HOME/global/run/owod.sock`; zero side sockets, zero `direct_socket_path`). Every service exposes `owo_<service>_<action>` in `owo mcp` and `owo <service> <action>` in the thin `owo` CLI:

| Service | MCP prefix | Role |
|---|---|---|
| OwO Control (read-only) | `owo_discover`, `owo_state` | Live `AbilityManifest` discovery and `StateTable` inspection |
| OwO PTY Host (`ptyd`) | `owo_ptyd_*` | Independent LaunchAgent PTY sessions (`session_create`, `session_list`, `session_send`, `artifact_open`, `artifact_pull`) |
| OwO Mux (`mux`) | `owo_mux_*` | Native Apple Silicon Metal viewer (`status`, `caffeine`, `capture`, `inject`, `session_select`) |
| OwO Fleet Auth (`auth`) | `owo_auth_*` | Fleet-wide auth metadata with macOS Keychain secret isolation |
| OwO Buddy (`buddy`) | `owo_buddy_*` | Optional Buddy plugin under `~/.owo/buddy/` (absent in minimal installs; default `buddy.enabled = false`) |
| OwO Hardware (`hw`) | `owo_hw_*` | Display-blind USB broker for OwO Pad (`VID 0x1209`) & OwO Terminal (`VID 0x303A`) |
| OwO Speak (`speak`) | `owo_speak_*` | Native CoreML/ANE dictation daemon and encrypted `.owoe` vaults |
| OwO Macros (`macros`) | `owo_macros_*` | Global hotkeys and `hw.input.key` macro router |
| OwO Harness (`harness`) | `owo_harness_*` | Layer 0 rules, skills, audits, artifacts, sync, and Monitor telemetry (`monitor_snapshot`) |

- **Display-blind config:** Display preferences (`display.biome` default `minimal` Biome #1 or pixel/custom biome slugs; `display.color_scheme` default `slate-dark`, built-in presets `slate-dark` | `graphite` | `paper-light` | `nord-clean` | `high-contrast`, saved preset slug, or `custom`; `display.custom_palette` `null` or WCAG-AA validated JSON palette object; `buddy.enabled`; `display.audio`) live in versioned `config_kv` via `owo config get` / `owo config set` (never hand-edit `owo.db`). Harness local fallback config lives in `~/.config/owo/harness.toml` (`0700` dir, `0600` file).
- **Logs, replay, capture & plugins:**
  - `owo log <query|search|tail|export|emit>` — query or tail `owo-log.db` FTS5 records
  - `owo capture <service|surface|all>` — headless offscreen PNG capture to `~/.owo/global/captures/`
  - `owo plugin <list|enable|disable>` — explicit opt-in for third-party plugins in `owo mcp`
  - `owo backup` / `owo restore` / `owo update` / `owo rollback` / `owo replay` — atomic backup, upgrade, and deterministic wire replay

## 2.5 Operational Discipline (Mutations, Timeouts, Config & Snapshots)

Every mutation uses the Operate tuple `(authorized target, authorized action, current state via owo_state, independent post-action evidence)`.

- **Explicit target-state commands:** pass explicit target IDs and state (`session_id`, `enabled: true|false`). Treat already-in-state as a no-op. Do not send toggles or untargeted stops.
- **Lost-reply / timeout quarantine:** never fall back to direct execution or blindly retry. Inspect `owo_state`, `owo log query`, and the pre-send operation ID. Retry only when the call is idempotent with the original key or prior non-execution is proven. Otherwise mark the operation `unresolved`, pause dependent steps, and return `(request/operation ID, target, last confirmed observation + timestamp)`.
- **Saved vs applied config & rollback-forward:** a successful `owo config set` does not prove running services applied it. Verify running state via `owo_state` and mark unreachable instances `unknown`. Test both sides of a threshold change. Reverse a bad edit with a forward `owo config set` that preserves intervening edits.
- **Snapshots vs history:** consult `owo log query` / `owo replay` for gaps between `owo_state` snapshots, report missing sequence ranges explicitly, and include `last_confirmed_at` when the current state is uncertain.

## 3. Coordinator-Offline Safe Response & Resume Evidence

When `owod` or a target service is stopped, missing, degraded, or a reply is lost, diagnose with `owo daemon status` and `owo doctor` (or `owo doctor --fix`) for socket permissions, missing LaunchAgents, or stale component manifests (`schema_version: 2` under `~/.owo/global/components/` or `share/owo/components/`). Offer `owo daemon start` (or `owo daemon restart`) only after that diagnosis, then re-verify with `owo --discover`.

| Failure | Safe response | Evidence for resuming |
|---|---|---|
| `owod` unavailable | Pause operations that require coordination. Keep local stop controls available. Do not bypass `owod.sock`. | Refresh the catalog with `owo --discover` and reconcile outstanding operations. |
| Target service unreachable | Treat the last `owo_state` report as stale. Avoid starting duplicate work. | Reconcile pending requests with actual effects at the owning service. |
| Delivery / reply interrupted | Hold retries until the previous attempt is accounted for by operation ID. | Check the destination for evidence of delivery. |
| Config/state store damaged (`owo.db`) | Pause preference changes. Restore a copy in isolation (`owo backup` / `owo restore`) and replay recoverable writes (`owo replay`). | Compare the restored revision and the behavior of the running service. |

Rehearse `owo backup` / `owo restore` / `owo replay` only in isolation. Keep external delivery disabled during reconstruction. Classify each recovered operation as `safe_to_resume`, `already_finished`, or `needs_human`.

## 4. Security Boundaries, Functional State Ownership & Parity

- **Pillar 2 (Fail-Closed Host Security, Zone B1 Zero-Network):** Core binaries carry zero HTTP/network crates. Local IPC uses `0600` `AF_UNIX` `owod.sock` inside a `0700` directory with `getpeereid` + `LOCAL_PEERPID` + `LOCAL_PEERTOKEN` verification. Always enforce `RULE-036` secret boundaries (never read or echo credentials, `.env*`, Keychain keys, or `machine.env` secret values).
- **Functional State Ownership:** Published `StateTable` entries (`owo --state` / `owo_state`) are strictly read-only projections. Mutations happen only through actions declared in a service's `AbilityManifest` via `service.call` (`owo <service> <action>` or `owo_<service>_<action>`).
- **Pillar 5 (100% Agent-User Action Parity):** UI (`OwO Mux`), CLI (`owo`), and agents (`owo mcp`) drive the exact same owning service through `owod.sock`.
- **4-plane decision scoping:** keep status and lifecycle stops separate from user payloads (`.owoe` vaults, audio, transcripts) and from admin actions. Inspecting timing does not grant stop, payload, or admin rights.
- **Bound approval previews:** show `(what changes, what remains cancellable, persisting effects)` bound to `(inputs, target, revision)`. If any of those drift, re-ask.

## 5. Shell Helpers & Session Integration

- **`tools/lib/owo-home.sh`:** Provides `resolve_owo_home`, `owo_home_rel_to_home`, and shared `owo_bin()` (`$OWO_HOME/global/releases/current/bin/owo`, `$OWO_HOME/global/releases/current/owo`, `~/.local/bin/owo`, `PATH`).
- **`tools/lib/owo-mux.sh`:** Provides fail-closed `owod.sock` validation (`owo_ctl_socket_path`, `owo_ctl_socket_is_safe`, `can_use_owo_ctl`) and argv-safe v2 CLI wrappers (`owo_ctl_discover`, `owo_ctl_state`, `owo_ctl_config_get`, `owo_ctl_config_set`, `owo_ctl_doctor`, `owo_ctl_daemon`, `owo_ptyd_session_create`). `can_use_owo_ctl` and `owo_ptyd_session_create` skip local GUI sockets over SSH.
- **Terminal identity & artifacts:** `owo-ptyd` exports `TERM_PROGRAM="OwO-Mux"`. `tools/artifact/artifact.sh` routes local HTML through `owo ptyd artifact_open`, falling back cleanly to OS `open`/`xdg-open` when `owod`/`ptyd` is offline while keeping uncertain timeouts or security failures fail-closed.

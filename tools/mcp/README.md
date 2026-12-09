# OwO Harness MCP (`owo-harness-mcp`)

Pillar 5 standalone MCP server, `0600` `AF_UNIX` **Service RPC v1** endpoint (`control.sock`), and opportunistic **`owo-ctl/v1`** (`owod.sock`) client exposing `owo_harness_*` / `harness.*` abilities (including `owo-monitor` telemetry snapshots) for standalone invocation and `owo mcp --service harness` / `owo mcp --profile dev`.

## Tools

| Tool | Mode | What it does |
|---|---|---|
| `owo_harness_info` | read-only | Inspects `$OWO_HOME` layout, non-secret `harness.toml` status (`workspace.auto_execute_in_zone_b: false`), and non-secret `machine.env` key names |
| `owo_harness_list_skills` | read-only | Lists installed skills under `$OWO_HOME/harness/skills` and `$OWO_HOME/extensions/skills` |
| `owo_harness_list_docs` | read-only | Lists rules, guides, and audit markdown files under `$OWO_HOME` |
| `owo_harness_read_doc` | read-only | Reads a safe, non-symlink relative file inside `$OWO_HOME` (max 64 KiB; enforces `RULE-036` secret-path refusal) |
| `owo_harness_list_audits` | read-only | Lists `$OWO_HOME/audits/` files with size and mtime metadata |
| `owo_harness_list_artifacts` | read-only | Lists recent `$OWO_HOME/artifacts/log.tsv` entries and `latest.html` status |
| `owo_harness_monitor_snapshot` | read-only | Captures a live `owo-monitor --snapshot` telemetry snapshot (CPU, memory, Apple Silicon `IOReport` metrics, disks, plan usage, active sessions) with fallback to `$OWO_HOME/cache/usage.txt` |
| `owo_harness_propose_config_edit` | `prompt-user` | Stages a Pillar 5 Micro-Approval Card (`owo ui approve`) for non-secret `harness.toml` edits; rejects `workspace.auto_execute_in_zone_b = true` |
| `owo_harness_request_script_action` | `prompt-user` | Stages a Pillar 5 Micro-Approval Card (`owo ui approve`) for allowlisted Zone A actions (`sync`, `artifact_open`, `ticket_close`, `new_ticket`, `new_chat`); never auto-executes from Zone B |

## Build & Run

```bash
cargo build --manifest-path tools/mcp/Cargo.toml --release --locked
```

- Standalone MCP over stdio (JSON-RPC 2.0 NDJSON):
  ```bash
  tools/mcp/target/release/owo-harness-mcp --stdio
  ```
- Service RPC v1 over canonical `0600` `AF_UNIX` `control.sock` (`~/Library/Application Support/owo/harness/control.sock`, peer-authenticated via `.owo-spec/crates/owo-ctl`) plus opportunistic outbound `owod.sock` (`owo-ctl/v1`) registration (set `OWO_DISABLE_HUB=1` to skip hub dialing):
  ```bash
  tools/mcp/target/release/owo-harness-mcp --serve-socket
  ```
- Print tool definitions:
  ```bash
  tools/mcp/target/release/owo-harness-mcp --print-tools
  ```

## Security Invariants

- **Pillar 5 Trust Boundary:** Zone A mutations and script actions always enforce fail-closed `~/.config/owo/mcp-policy.toml` (`[services.harness] mode`, `allow_execution = false`), single-use Pillar 5 `approval_token` verification, and `auto_execute_in_zone_b: false` — never executing silently from Zone B.
- **Socket Hardening & Fail-Closed Hub Fallback:** Parent directory enforced `0700`, socket enforced `0600` (non-symlink), peer auth via `.owo-spec/crates/owo-ctl` (`getpeereid` + `LOCAL_PEERTOKEN` + `LOCAL_PEERPID` on macOS; `SO_PEERCRED` on Linux). Standalone `control.sock` serves traffic when `owod.sock` is absent/stopped/`Unavailable`, while security errors halt immediately (`SecurityHalted`) without fallback.
- **`RULE-036` Secret Guard:** Unconditionally refuses `credentials/`, `secret-access/`, `.env*`, `*.pem`, `*.key`, `*.owoe`, `machine.env`, SSH keys, symlinks, and `..` traversal.
- **`RULE-025` Error Safety:** `[lints.clippy]` denies `unwrap_used`, `expect_used`, and `panic`.

## Check

```bash
cargo test --manifest-path tools/mcp/Cargo.toml --locked
cargo clippy --manifest-path tools/mcp/Cargo.toml --locked --all-targets -- -D warnings
```

# OwO Harness MCP (`owo-harness-mcp`)

Pillar 5 `0600` `AF_UNIX` **Service RPC v1** endpoint (`control.sock`) and opportunistic **`owo-ctl/v1`** (`owod.sock`) client exposing `owo_harness_*` / `harness.*` abilities (including OwO Monitor telemetry snapshots) via `owo mcp --service harness` / `owo mcp --profile dev`.

## Tools

| Tool | Mode | What it does |
|---|---|---|
| `owo_harness_info` | read-only | Inspects `$OWO_HOME` layout, non-secret `harness.toml` status, and non-secret `machine.env` key names |
| `owo_harness_list_skills` | read-only | Lists installed skills under `$OWO_HOME/harness/skills` and `$OWO_HOME/extensions/skills` |
| `owo_harness_list_docs` | read-only | Lists rules, guides, and audit markdown files under `$OWO_HOME` |
| `owo_harness_read_doc` | read-only | Reads a safe, non-symlink relative file inside `$OWO_HOME` (max 64 KiB; enforces `RULE-036` secret-path refusal) |
| `owo_harness_list_audits` | read-only | Lists `$OWO_HOME/audits/` files with size and mtime metadata |
| `owo_harness_list_artifacts` | read-only | Lists recent `$OWO_HOME/artifacts/log.tsv` entries and `latest.html` status |
| `owo_harness_monitor_snapshot` | read-only | Captures a live `owo-monitor --snapshot` telemetry snapshot (CPU, memory, Apple Silicon `IOReport` metrics, disks, plan usage, active sessions) with fallback to `$OWO_HOME/cache/usage.txt` |
| `owo_harness_propose_config_edit` | `allow` (opt-in `prompt-user`/`deny`) | Proposes non-secret `harness.toml` edits; stages a Pillar 5 Micro-Approval Card (`owo ui approve`) when opted into `prompt-user` |
| `owo_harness_request_script_action` | `allow` (opt-in `prompt-user`/`deny`) | Requests allowlisted Zone A actions (`sync`, `artifact_open`, `ticket_close`, `new_ticket`, `new_chat`); gated by `approval_token` when opted into `prompt-user` |

## Build & Run

```bash
cargo build --manifest-path tools/mcp/Cargo.toml --release --locked
```

- MCP stdio entry point (via the unified One-CLI `owo mcp` facade over `owod.sock` / standalone `control.sock`):
  ```bash
  owo mcp --service harness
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

- **Pillar 5 Default-Open Policy & Fail-Closed Integrity:** Missing `~/.config/owo/mcp-policy.toml` defaults open to `allow` (zero approval prompts). Opt-in `prompt-user` (service-level, per-action, or `allow_execution = false`) enforces single-use Pillar 5 `approval_token` verification; opt-in `deny` / `off` / `read-only` blocks actions with `PolicyDenied` on both `owod.sock` and `control.sock`. Any existing tampered/malformed `mcp-policy.toml` (`0644`, symlink, invalid TOML/schema) fails closed to `off`.
- **Socket Hardening & Fail-Closed Hub Fallback:** Parent directory enforced `0700`, socket enforced `0600` (non-symlink), peer auth via `.owo-spec/crates/owo-ctl` (`getpeereid` + `LOCAL_PEERTOKEN` + `LOCAL_PEERPID` on macOS; `SO_PEERCRED` on Linux). Standalone `control.sock` serves traffic when `owod.sock` is absent/stopped/`Unavailable`, while security errors halt immediately (`SecurityHalted`) without fallback.
- **`RULE-036` Secret Guard:** Unconditionally refuses `credentials/`, `secret-access/`, `.env*`, `*.pem`, `*.key`, `*.owoe`, `machine.env`, SSH keys, symlinks, and `..` traversal.
- **`RULE-025` Error Safety:** `[lints.clippy]` denies `unwrap_used`, `expect_used`, and `panic`.

## Check

```bash
cargo test --manifest-path tools/mcp/Cargo.toml --locked
cargo clippy --manifest-path tools/mcp/Cargo.toml --locked --all-targets -- -D warnings
```

# OwO Harness MCP (`owo-harness-mcp`)

OwO Harness registers its tools and Monitor telemetry with OwO Control through a single outbound connection to `owod.sock`.

## Tools

| Tool | Ability Command | Mode | What it does |
|---|---|---|---|
| `owo_harness_info` | `harness.info` | read-only | Inspects `$OWO_HOME` layout, non-secret `harness.toml` status, and non-secret `machine.env` key names |
| `owo_harness_list_skills` | `harness.list_skills` | read-only | Lists installed skills under `$OWO_HOME/harness/skills` and `$OWO_HOME/extensions/skills` |
| `owo_harness_list_docs` | `harness.list_docs` | read-only | Lists rules, guides, and audit markdown files under `$OWO_HOME` |
| `owo_harness_read_doc` | `harness.read_doc` | read-only | Reads a safe, non-symlink relative file inside `$OWO_HOME` (max 64 KiB; enforces `RULE-036` secret-path refusal) |
| `owo_harness_monitor_snapshot` | `harness.monitor_snapshot` | read-only | Captures a live `owo-monitor --snapshot` telemetry snapshot (per-core CPU, memory + memory by process, Apple Silicon `IOReport` metrics, disks + disk by project, per-process network with AI flags, keep-awake state, plan usage, active sessions, and `sources` liveness) with fallback to `$OWO_HOME/cache/usage.txt` |
| `owo_harness_propose_config_edit` | `harness.propose_config_edit` | `allow` (opt-in `prompt-user`/`deny`) | Atomically writes validated non-secret keys (including `monitor.project_markers`) to `~/.config/owo/harness.toml` (`0600`) under `allow` or a bound `approval_token`; optional `expected_rev` CAS; returns `saved_on_disk` / `applied_running` / `reload_required` |
| `owo_harness_sync` | `harness.sync` | `--doctor` read-only; mutating modes `allow` (opt-in `prompt-user`/`deny`) | Runs `libexec/owo-sync` across all modes (`sync`, `doctor`, `migrate`, `bump`, `uninstall`, `--offline`, `--dry-run`, `--auto-markdown`, `--accept-personal`, `--yes`, `--repo <path>`) |
| `owo_harness_keep_awake` | `harness.keep_awake` | `status` read-only; `enable`/`disable` `allow` (opt-in `prompt-user`/`deny`) | Queries effective keep-awake state (`Native`/`Mux`/`Inactive`) or sets `[monitor].keep_awake`. `toggle` is rejected. Already-in-target-state skips the rewrite. |
| `owo_harness_ticket` | `harness.ticket` | `allow` (opt-in `prompt-user`/`deny`; read-only for `survey`, `verify`, `who` without `gc`) | Runs `tools/ticket/ticket.sh` (`file`, `survey`, `claim`, `handoff`, `renew`, `release`, `verify`, `who`, `step`, `tick`, `block`, `needs-human`, `close`, `ensure-labels`) |
| `owo_harness_proof` | `harness.proof` | `allow` (opt-in `prompt-user`/`deny`) | Generates strict-CSP HTML Proof Artifacts via `tools/proof/proof.py` (`--title`, `--summary`, `--run`, `--expect-fail`, `--expect-fail-status`, `--expect-match`, `--allow-zero-tests`, `--attach`, `--out`, `--no-open`) |
| `owo_harness_artifact` | `harness.artifact` | `list` read-only; `open`/`latest`/`number`/`pull` `allow` (opt-in `prompt-user`/`deny`) | Runs `tools/artifact/artifact.sh` (`list`, `open`, `latest`, `<number>`, `pull <host>`) |
| `owo_harness_new_ticket` | `harness.new_ticket` | `allow` (opt-in `prompt-user`/`deny`) | Creates or opens a ticket workspace headlessly via `tools/macros/new-ticket.sh` |
| `owo_harness_new_chat` | `harness.new_chat` | `allow` (opt-in `prompt-user`/`deny`) | Creates a chat workspace headlessly via `tools/macros/new-chat.sh` |

## Build & Run

```bash
cargo build --manifest-path tools/mcp/Cargo.toml --release --locked
```

- MCP stdio entry point (via the unified One-CLI `owo mcp` facade over `owod.sock`):
  ```bash
  owo mcp --service harness
  ```
- Start the outbound service. Remove any legacy `--serve-socket`, `--socket`, `OWO_HARNESS_SOCKET` or `OWO_DISABLE_HUB=1` overrides. The old path flags and disabled broker setting now fail at startup.
  ```bash
  target/release/owo-harness-mcp
  ```
- Print tool definitions:
  ```bash
  target/release/owo-harness-mcp --print-tools
  ```

## Security Invariants

- **Pillar 5 Default-Open Policy & Fail-Closed Integrity:** Missing `~/.config/owo/mcp-policy.toml` defaults open to `allow` (zero approval prompts). One `authorize_and_dispatch` gate serves Control `command.invoke` and the direct `HarnessContext` API. Opt-in `prompt-user` (service-level, per-action, or `allow_execution = false`) returns `ApprovalRequired` with a single-use `apr_*` id; opt-in `deny` / `off` / `read-only` blocks privileged actions with `PolicyDenied`. Read-only `ticket` (`survey`, `verify`, `who` without `gc`) still runs under `read-only`. Any existing tampered/malformed `mcp-policy.toml` (`0644`, symlink, invalid TOML/schema) fails closed to `off`.
- **Bound approval tokens:** A standalone token must match `service_id`, `command`, canonical arguments, target, and current `harness.toml` revision. Substituted args or a stale revision fail closed and leave `harness.toml` unchanged. Approval prompts include `cancelable` and `persists_across_restart`.
- **Saved vs applied config:** A successful `harness.toml` write reports `saved_on_disk: true`, `applied_running: false`, and `reload_required: true`. `monitor.*` keys also report `applied_state: "restart_required"`. Optional `expected_rev` fails closed with `CONFIG_CONFLICT` on concurrent modification.
- **Zone B edit lock:** `workspace.auto_execute_in_zone_b` is not MCP-editable; the schema pins it to `false`.
- **Monitor source health:** A background worker caches `owo-monitor --snapshot`. The `owod.sock` loop publishes from that cache. A missing, failing, timed-out, invalid, or stale (`45` s) snapshot marks `health.report.monitor_snapshot` `Degraded` with `last_error` and publishes `degraded: true` / `SummaryState::Alert`. Snapshot JSON names `sources.usage.status` (`ok`/`stale`/`missing`/`unreadable`), `sources.sessions.status` (`ok`/`unconfigured`), and `sources.disk_by_project.status` (`ok`/`timed_out`/`unavailable`) instead of substituting healthy zeros. `state.publish` includes compact `usage_status`, `sessions_status`, `last_confirmed_usage_epoch`, and `config_revision`, with a strictly increasing notify `seq`.
- **Idempotency and drain:** `service.call` honors `idempotency_key` with a Layer-0 cache keyed by `(action, idempotency_key)` for 600 s / 256 entries. Identical retries return the cached success; reused keys with different canonical args fail closed with `CONFLICT`. After `update.drain`, privileged calls fail closed with `UNAVAILABLE` and `retry_after_ms`; read-only health/status/info still run. Policy is evaluated before cache replay; cache lookup runs before Pillar 5 token consumption so a dropped-reply `prompt-user` retry can succeed.
- **Broker trust and availability.** The vendored `owo-ctl` client checks peer identity and socket permissions. Unavailable brokers trigger a reconnect with backoff. Trust failures and incompatible versions stop the daemon. Local `owo-monitor --snapshot` remains available independently.
- **`RULE-036` Secret Guard:** Unconditionally refuses `credentials/`, `secret-access/`, `.env*`, `*.pem`, `*.key`, `*.owoe`, `machine.env`, SSH keys, symlinks, and `..` traversal.
- **`RULE-025` Error Safety:** `[lints.clippy]` denies `unwrap_used`, `expect_used`, and `panic`.

## Check

```bash
cargo test --manifest-path tools/mcp/Cargo.toml --locked
cargo clippy --manifest-path tools/mcp/Cargo.toml --locked --all-targets -- -D warnings
```

### Tier 5 broker replay

Build Core's `owo` and `owod` first. Then run these commands from the Harness checkout, substituting the directory containing both Core binaries.

```bash
cargo build --manifest-path tools/mcp/Cargo.toml --locked
cargo build --manifest-path tools/monitor/Cargo.toml --locked
python3 tools/mcp/tests/broker_replay.py /path/to/core/target/debug
```

The replay runs an isolated broker twice against one daemon. It verifies the tool inventory, compares stable Monitor fields, source liveness, and a seeded usage counter across the product, CLI, MCP and broker state, and counts writes by a temporary sync fixture. An expired deadline must cause no write. A timeout after dispatch can leave work running. Check the outcome before retrying. Reconnection must never replay the write. A repeated `idempotency_key` must return the cached reply without a second write; reused keys with different args must fail `CONFLICT`. Client `owod.sock` rejects `update.drain` (`METHOD_NOT_FOUND`) because drain is hub-to-product. A second isolated mock-hub pass sends `update.drain` on the product connection and asserts a later mutation fails `UNAVAILABLE` with zero writes, while `harness.info` still answers.

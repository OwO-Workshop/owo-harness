# `harness-core`

Shared fail-closed configuration, path resolution, usage TSV parsing, structured logging, and concurrency-safe `harness.toml` editing library for `owo-monitor` and `owo-harness-mcp`.

## Modules & Seams

| Module | Job | External Seams |
|---|---|---|
| `fs_guard` | Private-file reader (`O_NOFOLLOW`, `0600` / `0700` checks, `(dev, ino, uid)` TOCTOU verification, 64 KiB cap) | Filesystem, `libc::geteuid` |
| `paths` | Canonical `$OWO_HOME`, `~/.config/owo` (`OWO_CONFIG_DIR`), `usage_tsv_path`, `projects_dir`, `owo` CLI resolution, safe doc reads, and `RULE-036` secret-path/payload refusal | Env vars (passed explicitly to pure helpers), filesystem |
| `config` | Typed `toml`-backed loaders for `harness.toml`, `owo.toml`, `mcp-policy.toml`, and `machine.env` | `fs_guard`, `owo_ctl` types |
| `config_edit` | Advisory `flock(2)` + SHA-256 content-hash CAS + `toml_edit` comment-preserving atomic writes to `harness.toml` | Filesystem, `libc::flock` |
| `usage` | Single `USAGE_STALE_SECS` (`1800`), fail-closed `read_usage_summary`, and strict 6-column `parse_usage_summary` | `fs_guard`, `paths`, caller-supplied `now_epoch` |
| `logging` | Shared `owo_ctl::logging::OwoLogger` setup and live `(mtime, ino, mode)` `owo.toml` reloader | `config::inspect_owo_toml`, `owo_ctl::logging` |

## Invariants

1. **Private config files fail closed on insecure permissions, symlinks, foreign owners, or oversized bodies:** `read_private_toml` rejects non-`0600` files, group/world-writable parent directories, symlinks, TOCTOU `(dev, ino, uid)` mismatches, and files `> 64 KiB`. Enforced by `fs_guard::tests::read_private_toml_enforces_0600_parent_dir_symlinks_and_size` and `owo-monitor` `config::tests::load_harness_config_enforces_0600_permissions_symlinks_and_size`.
2. **Cross-binary config, `$OWO_HOME`, and `auto_execute_in_zone_b` parity:** `load_harness_config` (`owo-monitor`) and `inspect_harness_toml` (`owo-harness-mcp`) share `decode_harness_toml` and `resolve_owo_home_from_config`, accepting boolean `workspace.auto_execute_in_zone_b` (default `true`) and failing closed identically on non-boolean values or `0644` permissions. Enforced by `config::tests::cross_binary_config_permission_and_owo_home_parity`.
3. **Strict usage TSV parsing, shared staleness, and `RULE-036` path refusal:** `parse_usage_summary` rejects `< 6`-column rows and invalid epochs with `None`; both binaries share `USAGE_STALE_SECS = 1800`; `resolve_usage_tsv_path` and `read_usage_summary` refuse `..` traversal and `RULE-036` secret paths (including canonicalized symlink targets). Enforced by `usage::tests::rejects_truncated_rows_and_unifies_staleness_and_secret_paths`.
4. **Commit-time CAS and serialized `flock` updates on `harness.toml`:** `mutate_harness_toml_atomic` and `update_harness_toml_atomic_checked` hold an exclusive `flock` on `0600` `.harness.toml.lock`, reject stale `expected_hash` revisions with `ConfigEditError::Conflict` without clobbering concurrent writes, reject schema-invalid existing files before writing, and leave zero `.harness.toml.tmp.*` files on error or success. Enforced by `config_edit::tests::commit_time_cas_rejects_stale_hash_and_serializes_concurrent_toggles` and `config_edit::tests::mutate_fails_closed_on_schema_invalid_existing_harness_toml`.
5. **One-way dependency graph (`PROG-037`) and panic-free builds (`RULE-025`):** `harness-core` depends on neither `owo-monitor` nor `owo-harness-mcp` (enforced in `scripts/ci.sh` via `templates/repo/check-unit-graph.py`), and `[lints.clippy]` denies `unwrap_used`, `expect_used`, and `panic`.

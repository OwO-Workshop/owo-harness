//! Fail-closed path validation, `$OWO_HOME` resolution, `RULE-036` secret-path refusal,
//! non-secret `harness.toml` / `owo.toml` / `mcp-policy.toml` / `machine.env` inspection,
//! and standalone Pillar 5 approval-token verification.
//!
//! Shared config, path, and concurrency-safe TOML logic lives in `harness_core`.

use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use owo_ctl::{is_valid_approval_id, verify_socket_dir};
use serde_json::Value;

pub use harness_core::config::{
    HarnessConfig, HarnessMcpPolicy, HarnessTomlSummary, McpPolicyTier, OwoTomlSummary,
    inspect_harness_toml, inspect_owo_toml, list_non_secret_machine_env_keys,
    load_harness_mcp_policy, parse_theme_preset, resolve_fallback_theme,
};
pub use harness_core::config_edit::{
    ConfigEditError, apply_toml_key_update, content_hash, current_harness_toml_hash,
    mutate_harness_toml_atomic, update_harness_toml_atomic, update_harness_toml_atomic_checked,
};
pub use harness_core::fs_guard::MAX_DOC_BYTES;
pub use harness_core::paths::{
    contains_secret_payload, default_approvals_dir, is_secret_path, read_safe_doc,
    resolve_config_dir, resolve_owo_home_from_config, resolve_owo_home_from_home,
    validate_safe_read_path,
};

/// Resolves `$OWO_HOME` honoring `OWO_HOME` env -> `harness.toml [workspace].owo_home` ->
/// `~/.owo` -> `~/context` -> `~/.owo` (matching `owo-monitor` via `harness_core`).
#[must_use]
pub fn resolve_owo_home() -> Option<PathBuf> {
    let config_owo_home = resolve_config_dir()
        .map(|dir| inspect_harness_toml(&dir))
        .filter(|summary| summary.valid)
        .and_then(|summary| summary.owo_home);
    harness_core::paths::resolve_owo_home(config_owo_home.as_deref())
}

/// Verifies and consumes a single-use on-disk Pillar 5 Micro-Approval Card
/// (`<approvals_dir>/<token>.json`) for the local approval check.
pub fn verify_standalone_approval_token(
    approvals_dir: &Path,
    token: &str,
    expected_command: &str,
) -> Result<(), String> {
    if !is_valid_approval_id(token) {
        return Err(format!("invalid approval_token format '{token}'"));
    }
    verify_socket_dir(approvals_dir)
        .map_err(|e| format!("insecure approvals directory: {e}"))?;
    let dir_meta = fs::symlink_metadata(approvals_dir)
        .map_err(|e| format!("failed to stat approvals directory: {e}"))?;

    let path = approvals_dir.join(format!("{token}.json"));
    let meta = fs::symlink_metadata(&path)
        .map_err(|_| format!("approval token '{token}' not found"))?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err("approval record must be a regular non-symlink file".to_string());
    }
    if meta.uid() != dir_meta.uid() {
        return Err("approval record is not owned by current user".to_string());
    }
    let mode = meta.permissions().mode() & 0o777;
    if mode & 0o077 != 0 {
        return Err(format!(
            "approval record has insecure mode {mode:04o}; expected 0600"
        ));
    }
    if meta.len() > MAX_DOC_BYTES as u64 {
        return Err("approval record exceeds size cap".to_string());
    }
    let raw = fs::read_to_string(&path)
        .map_err(|e| format!("failed to read approval record: {e}"))?;
    let parsed: Value =
        serde_json::from_str(&raw).map_err(|e| format!("malformed approval record: {e}"))?;

    let approved = parsed
        .get("approved")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    if !approved {
        return Err("approval record is not approved".to_string());
    }
    let service_id = parsed
        .get("service_id")
        .and_then(Value::as_str)
        .unwrap_or("");
    if service_id != "harness" {
        return Err(format!(
            "approval record service_id '{service_id}' does not match 'harness'"
        ));
    }
    let command = parsed.get("command").and_then(Value::as_str).unwrap_or("");
    if command != expected_command {
        return Err(format!(
            "approval record command '{command}' does not match '{expected_command}'"
        ));
    }
    let expires_at_ms = parsed
        .get("expires_at_unix_ms")
        .and_then(Value::as_u64)
        .ok_or_else(|| "approval record missing required expires_at_unix_ms".to_string())?;
    let now_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    if now_ms > expires_at_ms {
        let _ = fs::remove_file(&path);
        return Err("approval token has expired".to_string());
    }

    // Consume single-use token atomically so it cannot be replayed.
    fs::remove_file(&path)
        .map_err(|e| format!("failed to consume single-use approval token: {e}"))?;
    Ok(())
}

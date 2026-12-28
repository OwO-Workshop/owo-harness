//! Fail-closed path validation, `$OWO_HOME` resolution, `RULE-036` secret-path refusal,
//! non-secret `harness.toml` / `owo.toml` / `mcp-policy.toml` / `machine.env` inspection,
//! and standalone Pillar 5 approval-token verification.
//!
//! Shared config, path, and concurrency-safe TOML logic lives in `harness_core`.

use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use harness_core::fs_guard::{
    MAX_CONFIG_BYTES, MODE_STRICT_PRIVATE_FORBIDDEN, read_bounded_regular_file,
};
use owo_ctl::{is_valid_approval_id, verify_socket_dir};
use serde_json::{Map, Value};

pub use harness_core::config::{
    HarnessTomlSummary, McpPolicyTier, OwoTomlSummary, inspect_harness_toml, inspect_owo_toml,
    list_non_secret_machine_env_keys, load_harness_mcp_policy, resolve_fallback_theme,
};
pub use harness_core::config_edit::{
    apply_toml_key_update, content_hash, current_harness_toml_hash, mutate_harness_toml_atomic,
    update_harness_toml_atomic, update_harness_toml_atomic_checked,
};
pub use harness_core::fs_guard::MAX_DOC_BYTES;
pub use harness_core::paths::{
    contains_secret_payload, default_approvals_dir, is_secret_path, read_safe_doc,
    resolve_config_dir,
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

/// Serializes `val` with object keys sorted recursively so approval binding is order-independent.
#[must_use]
pub fn canonical_json(val: &Value) -> String {
    canonical_value(val).to_string()
}

fn canonical_value(val: &Value) -> Value {
    match val {
        Value::Object(map) => {
            let sorted: BTreeMap<&String, Value> = map
                .iter()
                .map(|(key, child)| (key, canonical_value(child)))
                .collect();
            let mut out = Map::new();
            for (key, child) in sorted {
                out.insert(key.clone(), child);
            }
            Value::Object(out)
        }
        Value::Array(items) => Value::Array(items.iter().map(canonical_value).collect()),
        other => other.clone(),
    }
}

/// Returns the current `harness.toml` content hash, or the empty-file hash when the file is absent.
pub fn current_config_revision(config_dir: &Path) -> Result<String, String> {
    Ok(current_harness_toml_hash(config_dir)?.unwrap_or_else(|| content_hash(b"")))
}

/// Expected binding for a standalone Pillar 5 approval token.
pub struct ApprovalBinding<'a> {
    /// Fully qualified Control command, such as `harness.propose_config_edit`.
    pub command: &'a str,
    /// Exact call arguments that the approver saw.
    pub arguments: &'a Value,
    /// Target path or key the mutation will touch.
    pub target: &'a str,
    /// `harness.toml` content hash at approval time.
    pub revision: &'a str,
}

/// Verifies and consumes a single-use on-disk Pillar 5 Micro-Approval Card
/// (`<approvals_dir>/<token>.json`) for the local approval check.
///
/// The token is bound to `service_id`, `command`, canonical arguments, target, and
/// config revision. A substituted argument, target, or stale revision fails closed
/// and leaves the token unconsumed so a mismatched replay cannot burn a live grant
/// without matching the approved call. Successful verification consumes the token.
pub fn verify_standalone_approval_token(
    approvals_dir: &Path,
    token: &str,
    expected: &ApprovalBinding<'_>,
) -> Result<(), String> {
    if !is_valid_approval_id(token) {
        return Err(format!("invalid approval_token format '{token}'"));
    }
    verify_socket_dir(approvals_dir).map_err(|e| format!("insecure approvals directory: {e}"))?;
    let dir_meta = fs::symlink_metadata(approvals_dir)
        .map_err(|e| format!("failed to stat approvals directory: {e}"))?;

    let path = approvals_dir.join(format!("{token}.json"));
    if fs::symlink_metadata(&path).is_err() {
        return Err(format!("approval token '{token}' not found"));
    }
    let Some((raw, meta)) =
        read_bounded_regular_file(&path, MAX_CONFIG_BYTES, MODE_STRICT_PRIVATE_FORBIDDEN)
    else {
        return Err(
            "approval record failed security, permission (0600), or size checks".to_string(),
        );
    };
    if meta.uid() != dir_meta.uid() {
        return Err("approval record is not owned by current user".to_string());
    }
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
    if command != expected.command {
        return Err(format!(
            "approval record command '{command}' does not match '{}'",
            expected.command
        ));
    }
    let recorded_args = parsed
        .get("arguments")
        .ok_or_else(|| "approval record missing required arguments binding".to_string())?;
    if canonical_json(recorded_args) != canonical_json(expected.arguments) {
        return Err("approval record arguments do not match the requested call".to_string());
    }
    let recorded_target = parsed
        .get("target")
        .and_then(Value::as_str)
        .ok_or_else(|| "approval record missing required target binding".to_string())?;
    if recorded_target != expected.target {
        return Err(format!(
            "approval record target '{recorded_target}' does not match '{}'",
            expected.target
        ));
    }
    let recorded_revision = parsed
        .get("revision")
        .and_then(Value::as_str)
        .ok_or_else(|| "approval record missing required revision binding".to_string())?;
    if recorded_revision != expected.revision {
        return Err("approval record revision is stale or substituted".to_string());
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

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn canonical_json_sorts_object_keys_recursively() {
        let left = json!({"b": 1, "a": {"d": 2, "c": 3}});
        let right = json!({"a": {"c": 3, "d": 2}, "b": 1});
        assert_eq!(canonical_json(&left), canonical_json(&right));
        assert_eq!(canonical_json(&left), r#"{"a":{"c":3,"d":2},"b":1}"#);
    }
}

//! Canonical live `harness` state summary, deterministic 6-state `SummaryState` derivation,
//! `RULE-036` payload sanitization, and `state.publish` payload builder for `owod` `StateTable`.

use std::fs;
use std::path::{Component, Path, PathBuf};
use std::time::UNIX_EPOCH;

use owo_ctl::{
    CtlError, ErrorCode, ErrorObject, MAX_STATE_PAYLOAD_BYTES, StatePublishParams, SummaryState,
    is_valid_approval_id, verify_socket_dir,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::security::{contains_secret_payload, is_secret_path};
use crate::tools::SERVICE_NAME;

/// Retained `StateTable` key published by `owo-harness` (`^[a-z0-9][a-z0-9_.-]{0,63}$`).
pub const STATE_KEY_SUMMARY: &str = "summary";

/// Maximum active coding-agent session summaries included in a single `state.publish` payload.
pub const MAX_PUBLISHED_SESSIONS: usize = 8;

/// Maximum Unicode scalar values retained for a published session label.
const MAX_SESSION_LABEL_CHARS: usize = 80;

/// Maximum Unicode scalar values retained for a published session working directory.
const MAX_SESSION_CWD_CHARS: usize = 160;

/// Maximum Unicode scalar values retained for usage reset countdown strings (`"6d8h"`, `"3h36m"`).
const MAX_RESET_LABEL_CHARS: usize = 32;

/// Age threshold (seconds) below which an active session is considered actively `Working`.
pub const ACTIVE_WORKING_AGE_SECS: i64 = 120;

/// Age threshold (seconds) at or above which an active session is counted as stalled/awaiting input.
pub const STALLED_SESSION_AGE_SECS: i64 = 600;

/// Age threshold (seconds) beyond which cached plan-usage telemetry is marked stale (`Sleeping`).
pub const USAGE_STALE_SECS: i64 = 1800;

/// Maximum accepted size for the 6-column usage TSV file (`RULE-025`).
const MAX_USAGE_TSV_BYTES: u64 = 4096;

/// Maximum accepted size for an on-disk Pillar 5 approval JSON file.
const MAX_APPROVAL_FILE_BYTES: u64 = 8192;

/// Maximum approval files inspected per scan to bound filesystem work.
const MAX_APPROVAL_SCAN_FILES: usize = 256;

/// Default Pillar 5 approval card TTL in seconds (`OWOD.md` §3.3).
const APPROVAL_TTL_SECS: u64 = 600;

/// Sanitized, bounded summary of one active coding-agent session.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionSummary {
    pub age_secs: i64,
    pub tokens: u64,
    pub cwd: String,
    pub label: String,
}

/// Canonical plan-usage summary parsed from `$OWO_HOME/cache/usage.txt` (or configured `usage_tsv_path`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct UsageSummary {
    pub epoch: Option<i64>,
    pub five_hour_pct: Option<f32>,
    pub five_hour_reset: Option<String>,
    pub seven_day_pct: Option<f32>,
    pub seven_day_reset: Option<String>,
    pub pace: Option<i32>,
    pub stale: bool,
}

/// Counts of harness flows awaiting human attention or blocked/stalled.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AttentionCounts {
    pub pending_approvals: u32,
    pub stalled_sessions: u32,
    pub total: u32,
}

impl AttentionCounts {
    /// Constructs an `AttentionCounts` with `total = pending_approvals.saturating_add(stalled_sessions)`.
    #[must_use]
    pub const fn new(pending_approvals: u32, stalled_sessions: u32) -> Self {
        Self {
            pending_approvals,
            stalled_sessions,
            total: pending_approvals.saturating_add(stalled_sessions),
        }
    }
}

/// Canonical `harness` telemetry summary shared between `state.publish` and snapshot fallbacks.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct HarnessStateSnapshot {
    pub timestamp_epoch: u64,
    pub degraded: bool,
    pub active_session_count: usize,
    pub sessions: Vec<SessionSummary>,
    pub attention: AttentionCounts,
    pub usage: Option<UsageSummary>,
}

/// Deterministically derives the canonical 6-state [`SummaryState`] for `owod`'s `StateTable`.
///
/// Priority order:
/// 1. `Alert` — degraded health, any pending attention/blocked count > 0, or fresh critical quota (`>= 90%`).
/// 2. `Working` — at least one active session modified within `ACTIVE_WORKING_AGE_SECS` (2 min).
/// 3. `Thinking` — active session(s) present, all at or above `ACTIVE_WORKING_AGE_SECS`.
/// 4. `Sleeping` — no active sessions and usage telemetry is absent or stale (`> USAGE_STALE_SECS`).
/// 5. `Happy` — no active sessions, fresh usage telemetry, quota `< 80%`, and pace `>= -5` (or unset).
/// 6. `Idle` — no active sessions and fresh usage telemetry outside the `Happy` band.
#[must_use]
pub fn derive_summary_state(snapshot: &HarnessStateSnapshot) -> SummaryState {
    if snapshot.degraded
        || snapshot.attention.total > 0
        || is_quota_critical(snapshot.usage.as_ref())
    {
        return SummaryState::Alert;
    }

    if snapshot
        .sessions
        .iter()
        .any(|s| s.age_secs < ACTIVE_WORKING_AGE_SECS)
    {
        return SummaryState::Working;
    }

    if snapshot.active_session_count > 0 || !snapshot.sessions.is_empty() {
        return SummaryState::Thinking;
    }

    let Some(ref usage) = snapshot.usage else {
        return SummaryState::Sleeping;
    };
    if usage.stale {
        return SummaryState::Sleeping;
    }

    if is_quota_healthy(usage) {
        return SummaryState::Happy;
    }

    SummaryState::Idle
}

fn is_quota_critical(usage: Option<&UsageSummary>) -> bool {
    let Some(u) = usage else {
        return false;
    };
    if u.stale {
        return false;
    }
    u.five_hour_pct.is_some_and(|p| p >= 90.0) || u.seven_day_pct.is_some_and(|p| p >= 90.0)
}

fn is_quota_healthy(usage: &UsageSummary) -> bool {
    let has_pct = usage.five_hour_pct.is_some() || usage.seven_day_pct.is_some();
    if !has_pct {
        return false;
    }
    let five_ok = usage.five_hour_pct.is_none_or(|p| p < 80.0);
    let seven_ok = usage.seven_day_pct.is_none_or(|p| p < 80.0);
    let pace_ok = usage.pace.is_none_or(|p| p >= -5);
    five_ok && seven_ok && pace_ok
}

/// Sanitizes a session summary so no secret values, secret paths, control characters,
/// or unbounded transcript fragments are ever published (`RULE-036`).
#[must_use]
pub fn sanitize_session_summary(raw: &SessionSummary) -> SessionSummary {
    let cwd_clean = collapse_single_line(&raw.cwd);
    let cwd = if is_secret_path(Path::new(&cwd_clean))
        || contains_secret_payload(&Value::String(cwd_clean.clone()))
    {
        "[redacted]".to_string()
    } else {
        truncate_chars(&cwd_clean, MAX_SESSION_CWD_CHARS)
    };

    let label_clean = collapse_single_line(&raw.label);
    let label = if label_contains_secret(&label_clean) {
        "[redacted]".to_string()
    } else {
        truncate_chars(&label_clean, MAX_SESSION_LABEL_CHARS)
    };

    SessionSummary {
        age_secs: raw.age_secs.max(0),
        tokens: raw.tokens,
        cwd,
        label,
    }
}

fn sanitize_reset_label(raw: &str) -> Option<String> {
    let clean = collapse_single_line(raw);
    if clean.is_empty() || clean == "--" {
        return None;
    }
    Some(truncate_chars(&clean, MAX_RESET_LABEL_CHARS))
}

fn label_contains_secret(label: &str) -> bool {
    if contains_secret_payload(&Value::String(label.to_string())) {
        return true;
    }
    label.split_whitespace().any(|tok| {
        let trimmed =
            tok.trim_matches(|c: char| matches!(c, '"' | '\'' | '`' | ',' | ';' | '(' | ')'));
        !trimmed.is_empty() && is_secret_path(Path::new(trimmed))
    })
}

fn collapse_single_line(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len().min(MAX_SESSION_CWD_CHARS));
    let mut prev_space = true;
    for ch in raw.chars() {
        if ch.is_control() || ch.is_whitespace() {
            if !prev_space {
                out.push(' ');
                prev_space = true;
            }
        } else {
            out.push(ch);
            prev_space = false;
        }
    }
    if out.ends_with(' ') {
        out.pop();
    }
    out
}

fn truncate_chars(s: &str, max_chars: usize) -> String {
    s.chars().take(max_chars).collect()
}

/// Builds a validated, `RULE-036`-scanned [`StatePublishParams`] for `service_id: "harness"`,
/// `key: "summary"`, guaranteeing the serialized payload fits within `MAX_STATE_PAYLOAD_BYTES` (4 KiB).
pub fn build_state_publish_params(
    snapshot: &HarnessStateSnapshot,
) -> Result<StatePublishParams, CtlError> {
    let summary_state = derive_summary_state(snapshot);
    let mut sessions: Vec<SessionSummary> = snapshot
        .sessions
        .iter()
        .take(MAX_PUBLISHED_SESSIONS)
        .map(sanitize_session_summary)
        .collect();

    loop {
        let payload_val = json!({
            "timestamp_epoch": snapshot.timestamp_epoch,
            "degraded": snapshot.degraded,
            "active_session_count": snapshot.active_session_count,
            "sessions": sessions,
            "attention": snapshot.attention,
            "usage": snapshot.usage,
        });
        if contains_secret_payload(&payload_val) {
            return Err(CtlError::Remote(ErrorObject::new(
                ErrorCode::SecretRejected,
                "refused to publish harness state containing secret pattern (RULE-036)",
            )));
        }

        let serialized_len = serde_json::to_vec(&payload_val)
            .map(|buf| buf.len())
            .map_err(|err| CtlError::InvalidFrame(format!("serialize state.publish: {err}")))?;

        if serialized_len <= MAX_STATE_PAYLOAD_BYTES || sessions.is_empty() {
            let Value::Object(payload) = payload_val else {
                return Err(CtlError::InvalidFrame(
                    "state.publish payload did not serialize to object".into(),
                ));
            };
            let params = StatePublishParams {
                service_id: SERVICE_NAME.to_string(),
                key: STATE_KEY_SUMMARY.to_string(),
                summary_state: Some(summary_state),
                payload,
            };
            params.validate()?;
            return Ok(params);
        }

        sessions.pop();
    }
}

/// Reads a regular, non-symlink file bounded by `max_bytes` whose Unix permissions have none of
/// `forbidden_mode_bits` set (e.g. `0o022` for group/world-writable, `0o077` for private `0600`).
fn read_private_file(
    path: &Path,
    max_bytes: u64,
    forbidden_mode_bits: u32,
) -> Option<(String, fs::Metadata)> {
    let meta = fs::symlink_metadata(path).ok()?;
    if meta.file_type().is_symlink() || !meta.is_file() || meta.len() > max_bytes {
        return None;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if meta.permissions().mode() & forbidden_mode_bits != 0 {
            return None;
        }
    }
    let body = fs::read_to_string(path).ok()?;
    Some((body, meta))
}

fn has_unsafe_path_component(path: &Path) -> bool {
    path.as_os_str().to_string_lossy().contains('\0')
        || path
            .components()
            .any(|c| matches!(c, Component::ParentDir))
}

/// Resolves the agent usage TSV path from `[monitor].usage_tsv_path`, expanding `${OWO_HOME}`,
/// `$OWO_HOME`, and leading `~/` (matching `owo-monitor`), defaulting to `<owo_home>/cache/usage.txt`.
/// Rejects NUL bytes, `..` traversal components, and `RULE-036` secret paths by falling back.
#[must_use]
pub fn resolve_usage_tsv_path(
    configured: Option<&str>,
    owo_home: &Path,
    home: Option<&Path>,
) -> PathBuf {
    let default_path = owo_home.join("cache").join("usage.txt");
    let Some(raw) = configured.map(str::trim).filter(|s| !s.is_empty()) else {
        return default_path;
    };
    if raw.contains('\0') {
        return default_path;
    }
    let owo_str = owo_home.to_string_lossy();
    let expanded = expand_owo_home_var(raw, &owo_str);
    let candidate = if expanded == "~" {
        home.map(Path::to_path_buf).unwrap_or(default_path.clone())
    } else if let Some(rest) = expanded.strip_prefix("~/") {
        match home {
            Some(h) => h.join(rest),
            None => return default_path,
        }
    } else {
        let path = PathBuf::from(&expanded);
        if path.is_absolute() {
            path
        } else if let Some(h) = home {
            h.join(path)
        } else {
            owo_home.join(path)
        }
    };
    if has_unsafe_path_component(&candidate) || is_secret_path(&candidate) {
        default_path
    } else {
        candidate
    }
}

fn expand_owo_home_var(raw: &str, owo_home_str: &str) -> String {
    let step1 = raw.replace("${OWO_HOME}", owo_home_str);
    let mut out = String::with_capacity(step1.len());
    let mut rest = step1.as_str();
    while let Some(idx) = rest.find("$OWO_HOME") {
        out.push_str(&rest[..idx]);
        let after = &rest[idx + "$OWO_HOME".len()..];
        let is_boundary = after
            .as_bytes()
            .first()
            .is_none_or(|&b| !(b.is_ascii_alphanumeric() || b == b'_'));
        if is_boundary {
            out.push_str(owo_home_str);
        } else {
            out.push_str("$OWO_HOME");
        }
        rest = after;
    }
    out.push_str(rest);
    out
}

/// Reads and parses a 6-column usage TSV file fail-closed (refusing secret paths, `..` traversal,
/// symlinks, non-regular files, oversized files `> 4096` B, and group/world-writable files).
#[must_use]
pub fn read_usage_summary(path: &Path, now_epoch: i64) -> Option<UsageSummary> {
    if has_unsafe_path_component(path) || is_secret_path(path) {
        return None;
    }
    let (raw, _) = read_private_file(path, MAX_USAGE_TSV_BYTES, 0o022)?;
    parse_usage_summary(&raw, now_epoch)
}

/// Parses one 6-column TSV row (`<epoch>\t<5h %>\t<5h reset>\t<7d %>\t<7d reset>\t<pace>`).
#[must_use]
pub fn parse_usage_summary(raw: &str, now_epoch: i64) -> Option<UsageSummary> {
    let line = raw.lines().find(|l| !l.trim().is_empty())?;
    let cols: Vec<&str> = line.trim_end_matches(['\r', '\n']).split('\t').collect();
    let epoch = cols.first().and_then(|s| s.trim().parse::<i64>().ok());
    let five_hour_pct = cols
        .get(1)
        .and_then(|s| s.trim().parse::<f32>().ok())
        .filter(|v| v.is_finite());
    let five_hour_reset = cols.get(2).and_then(|s| sanitize_reset_label(s));
    let seven_day_pct = cols
        .get(3)
        .and_then(|s| s.trim().parse::<f32>().ok())
        .filter(|v| v.is_finite());
    let seven_day_reset = cols.get(4).and_then(|s| sanitize_reset_label(s));
    let pace = cols.get(5).and_then(|s| s.trim().parse::<i32>().ok());
    let stale = epoch.is_none_or(|ts| now_epoch.saturating_sub(ts) > USAGE_STALE_SECS);
    Some(UsageSummary {
        epoch,
        five_hour_pct,
        five_hour_reset,
        seven_day_pct,
        seven_day_reset,
        pace,
        stale,
    })
}

/// Counts pending, unexpired, unconsumed Pillar 5 approval cards for `harness` in `approvals_dir`.
/// Fails closed to `0` if `approvals_dir` is absent, symlinked, or insecure (`0700` dir, `0600` files).
#[must_use]
pub fn count_pending_approvals(approvals_dir: &Path, now_epoch: u64) -> u32 {
    if verify_socket_dir(approvals_dir).is_err() {
        return 0;
    }
    let Ok(dir_meta) = fs::symlink_metadata(approvals_dir) else {
        return 0;
    };
    let Ok(entries) = fs::read_dir(approvals_dir) else {
        return 0;
    };
    let now_ms = now_epoch.saturating_mul(1000);
    let mut pending: u32 = 0;
    for entry in entries.flatten().take(MAX_APPROVAL_SCAN_FILES) {
        let path = entry.path();
        let Some(stem) = path
            .file_name()
            .and_then(|n| n.to_str())
            .and_then(|n| n.strip_suffix(".json"))
        else {
            continue;
        };
        if !is_valid_approval_id(stem) {
            continue;
        }
        let Some((raw, meta)) = read_private_file(&path, MAX_APPROVAL_FILE_BYTES, 0o077) else {
            continue;
        };
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            if meta.uid() != dir_meta.uid() {
                continue;
            }
        }
        let Ok(val) = serde_json::from_str::<Value>(&raw) else {
            continue;
        };
        if val.get("consumed").and_then(Value::as_bool) == Some(true) {
            continue;
        }
        let is_harness = val.get("service_id").and_then(Value::as_str) == Some(SERVICE_NAME)
            || val.get("service").and_then(Value::as_str) == Some(SERVICE_NAME)
            || val
                .get("command")
                .and_then(Value::as_str)
                .is_some_and(|c| c.starts_with("harness."));
        if !is_harness {
            continue;
        }
        let expired = if let Some(exp_ms) = val.get("expires_at_unix_ms").and_then(Value::as_u64) {
            now_ms >= exp_ms
        } else if let Some(exp_s) = val.get("expires_at_epoch").and_then(Value::as_u64) {
            now_epoch >= exp_s
        } else if let Some(created) = val.get("created_at_epoch").and_then(Value::as_u64) {
            now_epoch >= created.saturating_add(APPROVAL_TTL_SECS)
        } else {
            meta.modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .is_some_and(|d| now_epoch >= d.as_secs().saturating_add(APPROVAL_TTL_SECS))
        };
        if !expired {
            pending = pending.saturating_add(1);
        }
    }
    pending
}

/// Converts a canonical `owo-monitor --snapshot` (or fallback) JSON object into a [`HarnessStateSnapshot`].
#[must_use]
pub fn snapshot_from_monitor_json(
    val: &Value,
    degraded: bool,
    pending_approvals: u32,
    now_epoch: u64,
) -> HarnessStateSnapshot {
    let sessions: Vec<SessionSummary> = val
        .get("active_sessions")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|item| {
                    let obj = item.as_object()?;
                    Some(SessionSummary {
                        age_secs: obj.get("age_secs").and_then(Value::as_i64).unwrap_or(0),
                        tokens: obj.get("tokens").and_then(Value::as_u64).unwrap_or(0),
                        cwd: obj
                            .get("cwd")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_string(),
                        label: obj
                            .get("label")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                            .to_string(),
                    })
                })
                .collect()
        })
        .unwrap_or_default();

    let active_session_count = sessions.len();
    let stalled_sessions = sessions
        .iter()
        .filter(|s| s.age_secs >= STALLED_SESSION_AGE_SECS)
        .count()
        .min(u32::MAX as usize) as u32;

    let now_i64 = i64::try_from(now_epoch).unwrap_or(i64::MAX);
    let usage = val
        .get("agent_usage")
        .and_then(Value::as_object)
        .map(|obj| {
            let epoch = obj.get("epoch").and_then(Value::as_i64);
            let stale = obj
                .get("stale")
                .and_then(Value::as_bool)
                .unwrap_or_else(|| {
                    epoch.is_none_or(|ts| now_i64.saturating_sub(ts) > USAGE_STALE_SECS)
                });
            UsageSummary {
                epoch,
                five_hour_pct: obj
                    .get("five_hour_pct")
                    .and_then(Value::as_f64)
                    .map(|v| v as f32)
                    .filter(|v| v.is_finite()),
                five_hour_reset: obj
                    .get("five_hour_reset")
                    .and_then(Value::as_str)
                    .and_then(sanitize_reset_label),
                seven_day_pct: obj
                    .get("seven_day_pct")
                    .and_then(Value::as_f64)
                    .map(|v| v as f32)
                    .filter(|v| v.is_finite()),
                seven_day_reset: obj
                    .get("seven_day_reset")
                    .and_then(Value::as_str)
                    .and_then(sanitize_reset_label),
                pace: obj
                    .get("pace")
                    .and_then(Value::as_i64)
                    .and_then(|v| i32::try_from(v).ok()),
                stale,
            }
        });

    let timestamp_epoch = val
        .get("timestamp_epoch")
        .and_then(Value::as_u64)
        .unwrap_or(now_epoch);

    HarnessStateSnapshot {
        timestamp_epoch,
        degraded,
        active_session_count,
        sessions,
        attention: AttentionCounts::new(pending_approvals, stalled_sessions),
        usage,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::security::inspect_harness_toml;
    use std::error::Error;
    use std::os::unix::fs::{PermissionsExt, symlink};
    use std::sync::atomic::{AtomicU64, Ordering};

    static NEXT_TMP_ID: AtomicU64 = AtomicU64::new(1);

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(label: &str) -> Result<Self, Box<dyn Error>> {
            let base = std::env::var_os("OWO_TEST_TMP")
                .map(PathBuf::from)
                .unwrap_or_else(std::env::temp_dir);
            let id = NEXT_TMP_ID.fetch_add(1, Ordering::Relaxed);
            let path = base.join(format!("os-{label}-{}-{id}", std::process::id()));
            fs::create_dir_all(&path)?;
            Ok(Self(path))
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn base_snapshot() -> HarnessStateSnapshot {
        HarnessStateSnapshot {
            timestamp_epoch: 1_700_000_000,
            degraded: false,
            active_session_count: 0,
            sessions: Vec::new(),
            attention: AttentionCounts::default(),
            usage: Some(UsageSummary {
                epoch: Some(1_699_999_950),
                five_hour_pct: Some(25.0),
                five_hour_reset: Some("3h10m".to_string()),
                seven_day_pct: Some(12.0),
                seven_day_reset: Some("5d2h".to_string()),
                pace: Some(4),
                stale: false,
            }),
        }
    }

    #[test]
    fn derives_all_six_summary_states_deterministically() {
        // 1. Happy: no active sessions, fresh usage, healthy quota + pace.
        let happy = base_snapshot();
        assert_eq!(derive_summary_state(&happy), SummaryState::Happy);

        // 2. Idle: no active sessions, fresh usage, elevated quota (80..90%) or negative pace < -5.
        let mut idle_elevated = base_snapshot();
        if let Some(ref mut u) = idle_elevated.usage {
            u.five_hour_pct = Some(84.0);
        }
        assert_eq!(derive_summary_state(&idle_elevated), SummaryState::Idle);

        let mut idle_pace = base_snapshot();
        if let Some(ref mut u) = idle_pace.usage {
            u.pace = Some(-10);
        }
        assert_eq!(derive_summary_state(&idle_pace), SummaryState::Idle);

        // 3. Sleeping: no active sessions and stale or missing usage (even if stale quota was >= 90%).
        let mut sleeping_stale = base_snapshot();
        if let Some(ref mut u) = sleeping_stale.usage {
            u.stale = true;
            u.five_hour_pct = Some(95.0);
        }
        assert_eq!(derive_summary_state(&sleeping_stale), SummaryState::Sleeping);

        let mut sleeping_none = base_snapshot();
        sleeping_none.usage = None;
        assert_eq!(derive_summary_state(&sleeping_none), SummaryState::Sleeping);

        // 4. Working: fresh active session (< 120s).
        let mut working = base_snapshot();
        working.active_session_count = 1;
        working.sessions.push(SessionSummary {
            age_secs: 15,
            tokens: 42_000,
            cwd: "/workspace/owo-harness".to_string(),
            label: "implement state.publish".to_string(),
        });
        assert_eq!(derive_summary_state(&working), SummaryState::Working);

        // 5. Thinking: active session(s) all >= 120s (and below stalled threshold).
        let mut thinking = base_snapshot();
        thinking.active_session_count = 1;
        thinking.sessions.push(SessionSummary {
            age_secs: 240,
            tokens: 90_000,
            cwd: "/workspace/owo-harness".to_string(),
            label: "running review".to_string(),
        });
        assert_eq!(derive_summary_state(&thinking), SummaryState::Thinking);

        // 6. Alert: pending approvals > 0, stalled sessions > 0, degraded, or fresh critical quota (>= 90%).
        let mut alert_approval = working.clone();
        alert_approval.attention = AttentionCounts::new(1, 0);
        assert_eq!(derive_summary_state(&alert_approval), SummaryState::Alert);

        let mut alert_stalled = thinking.clone();
        alert_stalled.attention = AttentionCounts::new(0, 1);
        assert_eq!(derive_summary_state(&alert_stalled), SummaryState::Alert);

        let mut alert_degraded = happy.clone();
        alert_degraded.degraded = true;
        assert_eq!(derive_summary_state(&alert_degraded), SummaryState::Alert);

        let mut alert_quota = happy.clone();
        if let Some(ref mut u) = alert_quota.usage {
            u.five_hour_pct = Some(92.0);
        }
        assert_eq!(derive_summary_state(&alert_quota), SummaryState::Alert);
    }

    #[test]
    fn sanitizes_secrets_and_enforces_4kib_payload_cap() -> Result<(), Box<dyn Error>> {
        let mut snap = base_snapshot();
        let fake_tok = format!("{}{}1234567890abcdef", "sk-", "ant-");
        snap.active_session_count = 20;
        for i in 0..20 {
            snap.sessions.push(SessionSummary {
                age_secs: i * 10,
                tokens: 1000,
                cwd: if i == 0 {
                    "/home/user/.owo/credentials/key.pem".to_string()
                } else {
                    format!("/workspace/project-{i}/{}", "a".repeat(200))
                },
                label: if i == 0 {
                    format!("debug token {fake_tok} in .env")
                } else {
                    format!("session {i} {}", "b".repeat(200))
                },
            });
        }

        let params = build_state_publish_params(&snap)?;
        assert_eq!(params.service_id, "harness");
        assert_eq!(params.key, STATE_KEY_SUMMARY);
        assert_eq!(params.summary_state, Some(SummaryState::Working));
        params.validate()?;

        let bytes = serde_json::to_vec(&params.payload)?;
        assert!(bytes.len() <= MAX_STATE_PAYLOAD_BYTES);

        let json_str = serde_json::to_string(&params.payload)?;
        assert!(!json_str.contains(&fake_tok));
        assert!(!json_str.contains("credentials/key.pem"));
        assert!(json_str.contains("[redacted]"));
        Ok(())
    }

    #[test]
    fn usage_tsv_path_resolution_and_fail_closed_reads() -> Result<(), Box<dyn Error>> {
        let tmp = TempDir::new("usage")?;
        let owo_home = tmp.0.join("owo");
        let config_dir = tmp.0.join("cfg");
        fs::create_dir_all(owo_home.join("custom"))?;
        fs::create_dir_all(&config_dir)?;
        fs::set_permissions(&config_dir, fs::Permissions::from_mode(0o700))?;

        let toml_path = config_dir.join("harness.toml");
        fs::write(
            &toml_path,
            "schema_version = 1\n[monitor]\nusage_tsv_path = \"${OWO_HOME}/custom/usage.tsv\"\n",
        )?;
        fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o600))?;

        let summary = inspect_harness_toml(&config_dir);
        assert!(summary.valid);
        assert_eq!(
            summary.usage_tsv_path.as_deref(),
            Some("${OWO_HOME}/custom/usage.tsv")
        );

        let resolved =
            resolve_usage_tsv_path(summary.usage_tsv_path.as_deref(), &owo_home, Some(&tmp.0));
        assert_eq!(resolved, owo_home.join("custom/usage.tsv"));

        // Secret paths and parent-dir traversals fall back to default path and are refused on read.
        let default_usage = owo_home.join("cache/usage.txt");
        assert_eq!(
            resolve_usage_tsv_path(Some("${OWO_HOME}/../etc/passwd"), &owo_home, Some(&tmp.0)),
            default_usage
        );
        assert_eq!(
            resolve_usage_tsv_path(Some("${OWO_HOME}/credentials/foo.tsv"), &owo_home, Some(&tmp.0)),
            default_usage
        );
        assert_eq!(
            read_usage_summary(&owo_home.join("credentials/secret.tsv"), 1_700_000_100),
            None
        );

        // Oversized reset string in TSV is sanitized and capped to MAX_RESET_LABEL_CHARS.
        let long_reset = "x".repeat(500);
        fs::write(
            &resolved,
            format!("1700000000\t32\t{long_reset}\t5\t6d\t+4\n"),
        )?;
        fs::set_permissions(&resolved, fs::Permissions::from_mode(0o600))?;
        let parsed = read_usage_summary(&resolved, 1_700_000_100).ok_or("expected usage")?;
        assert_eq!(parsed.five_hour_pct, Some(32.0));
        assert_eq!(
            parsed.five_hour_reset.as_deref().map(str::len),
            Some(MAX_RESET_LABEL_CHARS)
        );
        assert!(!parsed.stale);

        // Stale when > 1800s old.
        let stale = read_usage_summary(&resolved, 1_700_002_000).ok_or("expected stale usage")?;
        assert!(stale.stale);

        // Symlink refused fail-closed.
        let link = owo_home.join("custom/link.tsv");
        symlink(&resolved, &link)?;
        assert_eq!(read_usage_summary(&link, 1_700_000_100), None);

        // Group/world-writable refused fail-closed.
        let world = owo_home.join("custom/world.tsv");
        fs::write(&world, "1700000000\t32\t3h\t5\t6d\t+4\n")?;
        fs::set_permissions(&world, fs::Permissions::from_mode(0o666))?;
        assert_eq!(read_usage_summary(&world, 1_700_000_100), None);

        Ok(())
    }

    #[test]
    fn counts_only_unexpired_unconsumed_harness_approvals() -> Result<(), Box<dyn Error>> {
        let tmp = TempDir::new("aprs")?;
        let dir = tmp.0.join("approvals");
        fs::create_dir_all(&dir)?;
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700))?;

        let now = 1_700_000_000u64;
        let now_ms = now * 1000;

        // Active canonical harness approval (`service_id` + `expires_at_unix_ms`) -> counted.
        let a1 = dir.join("apr_11111111111111111111111111111111.json");
        fs::write(
            &a1,
            json!({
                "service_id": "harness",
                "command": "harness.sync",
                "consumed": false,
                "expires_at_unix_ms": now_ms + 60_000
            })
            .to_string(),
        )?;
        fs::set_permissions(&a1, fs::Permissions::from_mode(0o600))?;

        // Consumed harness approval -> ignored.
        let a2 = dir.join("apr_22222222222222222222222222222222.json");
        fs::write(
            &a2,
            json!({
                "service_id": "harness",
                "command": "harness.sync",
                "consumed": true,
                "expires_at_unix_ms": now_ms + 60_000
            })
            .to_string(),
        )?;
        fs::set_permissions(&a2, fs::Permissions::from_mode(0o600))?;

        // Expired canonical harness approval (`expires_at_unix_ms` in past) -> ignored.
        let a3 = dir.join("apr_33333333333333333333333333333333.json");
        fs::write(
            &a3,
            json!({
                "service_id": "harness",
                "command": "harness.sync",
                "consumed": false,
                "expires_at_unix_ms": now_ms - 1_000
            })
            .to_string(),
        )?;
        fs::set_permissions(&a3, fs::Permissions::from_mode(0o600))?;

        // Other service approval -> ignored.
        let a4 = dir.join("apr_44444444444444444444444444444444.json");
        fs::write(
            &a4,
            json!({
                "service_id": "mux",
                "command": "mux.spawn",
                "consumed": false,
                "expires_at_unix_ms": now_ms + 60_000
            })
            .to_string(),
        )?;
        fs::set_permissions(&a4, fs::Permissions::from_mode(0o600))?;

        // Group-readable approval file (0640) -> ignored fail-closed (`mode & 0o077 != 0`).
        let a5 = dir.join("apr_55555555555555555555555555555555.json");
        fs::write(
            &a5,
            json!({
                "service_id": "harness",
                "command": "harness.sync",
                "consumed": false,
                "expires_at_unix_ms": now_ms + 60_000
            })
            .to_string(),
        )?;
        fs::set_permissions(&a5, fs::Permissions::from_mode(0o640))?;

        assert_eq!(count_pending_approvals(&dir, now), 1);
        assert_eq!(count_pending_approvals(&tmp.0.join("missing"), now), 0);
        Ok(())
    }
}

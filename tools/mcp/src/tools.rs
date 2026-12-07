//! Canonical `owo_harness_*` tool definitions and execution layer.
//!
//! - Read-only inspection tools execute directly against `$OWO_HOME`, `~/.config/owo/harness.toml`,
//!   and `owo-monitor --snapshot` while enforcing `RULE-036` secret-path refusal.
//! - Privileged Zone A mutations and script actions never auto-execute from Zone B
//!   (`workspace.auto_execute_in_zone_b: false`): they stage Pillar 5 `prompt-user`
//!   Micro-Approval Cards for explicit human confirmation (`owo ui approve`).

use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use serde_json::{Map, Value, json};

use crate::ipc::{
    HealthResult, HealthStatus, PeerCredentials, PingResult, SERVICE_RPC_VERSION,
    ServiceDescribeResult, ServiceHandler, ServiceToolDef, ToolCallParams, ToolCallResult,
    ToolContent,
};
use crate::security::{
    MAX_DOC_BYTES, inspect_harness_toml, is_secret_path, list_non_secret_machine_env_keys,
    read_safe_doc,
};

/// Canonical service identifier advertised over Service RPC v1.
pub const SERVICE_NAME: &str = "harness";

/// Allowlisted Zone A harness actions that may be staged via `prompt-user` Micro-Approval Cards.
const ALLOWED_SCRIPT_ACTIONS: &[&str] = &[
    "sync",
    "artifact_open",
    "ticket_close",
    "new_ticket",
    "new_chat",
];

/// Allowlisted non-secret `harness.toml` dotted keys for `owo_harness_propose_config_edit`.
const ALLOWED_CONFIG_KEYS: &[&str] = &[
    "workspace.owo_home",
    "workspace.projects_dir",
    "workspace.branch_handle",
    "workspace.default_merge_level",
    "workspace.pull_only_harness",
    "workspace.auto_execute_in_zone_b",
    "monitor.refresh_interval_ms",
    "monitor.disk_scan_interval_mins",
    "monitor.session_scan_interval_secs",
    "monitor.keep_awake",
    "monitor.skip_keep_awake_in_mux",
    "monitor.no_color",
    "monitor.usage_tsv_path",
    "artifact.opener",
    "artifact.history_dir",
    "artifact.dedup_window_secs",
    "artifact.strict_csp",
];

/// Shell metacharacters forbidden in staged script arguments.
const FORBIDDEN_ARG_CHARS: &[char] = &['\0', '\n', '\r', ';', '|', '&', '$', '`', '>', '<'];

static NEXT_APPROVAL_SEQ: AtomicU64 = AtomicU64::new(1);

/// Runtime context for `owo_harness_*` tool execution.
#[derive(Debug, Clone)]
pub struct HarnessContext {
    pub owo_home: PathBuf,
    pub config_dir: PathBuf,
    pub monitor_bin: Option<PathBuf>,
    pub started_at: Instant,
}

impl HarnessContext {
    /// Creates a new `HarnessContext` with explicit directories and optional `owo-monitor` binary.
    #[must_use]
    pub fn new(owo_home: PathBuf, config_dir: PathBuf, monitor_bin: Option<PathBuf>) -> Self {
        Self {
            owo_home,
            config_dir,
            monitor_bin,
            started_at: Instant::now(),
        }
    }

    /// Returns the canonical `owo_harness_*` tool definitions.
    #[must_use]
    pub fn tool_definitions() -> Vec<ServiceToolDef> {
        vec![
            ServiceToolDef {
                name: "owo_harness_info".to_string(),
                description: "Inspect $OWO_HOME layout, non-secret harness.toml status (auto_execute_in_zone_b: false), and non-secret machine.env key names (read-only).".to_string(),
                input_schema: json!({
                    "type": "object",
                    "properties": {},
                    "additionalProperties": false
                }),
                read_only: true,
                destructive: false,
            },
            ServiceToolDef {
                name: "owo_harness_list_skills".to_string(),
                description: "List installed OwO Harness and extension skills under $OWO_HOME (read-only).".to_string(),
                input_schema: json!({
                    "type": "object",
                    "properties": {},
                    "additionalProperties": false
                }),
                read_only: true,
                destructive: false,
            },
            ServiceToolDef {
                name: "owo_harness_list_docs".to_string(),
                description: "List OwO Harness rules, guides, and audit markdown files under $OWO_HOME (read-only).".to_string(),
                input_schema: json!({
                    "type": "object",
                    "properties": {},
                    "additionalProperties": false
                }),
                read_only: true,
                destructive: false,
            },
            ServiceToolDef {
                name: "owo_harness_read_doc".to_string(),
                description: "Read a safe, non-symlink, relative document inside $OWO_HOME (max 64 KiB; refuses RULE-036 secret/credential paths; read-only).".to_string(),
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "path": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 512,
                            "description": "Relative path inside $OWO_HOME (e.g. 'harness/rules/AGENTS.md')."
                        }
                    },
                    "required": ["path"],
                    "additionalProperties": false
                }),
                read_only: true,
                destructive: false,
            },
            ServiceToolDef {
                name: "owo_harness_list_audits".to_string(),
                description: "List audit log files in $OWO_HOME/audits/ with size and modified timestamp metadata (read-only).".to_string(),
                input_schema: json!({
                    "type": "object",
                    "properties": {},
                    "additionalProperties": false
                }),
                read_only: true,
                destructive: false,
            },
            ServiceToolDef {
                name: "owo_harness_list_artifacts".to_string(),
                description: "List recorded local artifact metadata from $OWO_HOME/artifacts/log.tsv and latest.html status (read-only).".to_string(),
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "limit": {
                            "type": "integer",
                            "minimum": 1,
                            "maximum": 200,
                            "description": "Optional max number of recent artifact entries to return (default 50)."
                        }
                    },
                    "additionalProperties": false
                }),
                read_only: true,
                destructive: false,
            },
            ServiceToolDef {
                name: "owo_harness_monitor_snapshot".to_string(),
                description: "Capture a read-only OwO Monitor telemetry snapshot (CPU, memory, Apple Silicon IOReport metrics, disks, agent usage cache, active sessions).".to_string(),
                input_schema: json!({
                    "type": "object",
                    "properties": {},
                    "additionalProperties": false
                }),
                read_only: true,
                destructive: false,
            },
            ServiceToolDef {
                name: "owo_harness_propose_config_edit".to_string(),
                description: "Stage a Pillar 5 prompt-user Micro-Approval Card to edit a non-secret key in ~/.config/owo/harness.toml (never writes silently; rejects workspace.auto_execute_in_zone_b=true).".to_string(),
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "key": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 128,
                            "description": "Dotted harness.toml key (e.g. 'monitor.refresh_interval_ms')."
                        },
                        "value": {
                            "description": "Proposed non-secret scalar value for the key."
                        },
                        "reason": {
                            "type": "string",
                            "maxLength": 256,
                            "description": "Short human-readable rationale shown on the Micro-Approval Card."
                        }
                    },
                    "required": ["key", "value"],
                    "additionalProperties": false
                }),
                read_only: false,
                destructive: true,
            },
            ServiceToolDef {
                name: "owo_harness_request_script_action".to_string(),
                description: "Stage a Pillar 5 prompt-user Micro-Approval Card for an allowlisted Zone A harness action (never auto-executed from Zone B; workspace.auto_execute_in_zone_b=false).".to_string(),
                input_schema: json!({
                    "type": "object",
                    "properties": {
                        "action": {
                            "type": "string",
                            "enum": ["sync", "artifact_open", "ticket_close", "new_ticket", "new_chat"],
                            "description": "Allowlisted Zone A harness action name."
                        },
                        "args": {
                            "type": "array",
                            "items": { "type": "string", "maxLength": 256 },
                            "maxItems": 16,
                            "description": "Optional validated arguments for the staged action."
                        },
                        "reason": {
                            "type": "string",
                            "maxLength": 256,
                            "description": "Short rationale displayed on the Micro-Approval Card."
                        }
                    },
                    "required": ["action"],
                    "additionalProperties": false
                }),
                read_only: false,
                destructive: true,
            },
        ]
    }

    /// Dispatches a tool call by either full wire name (`owo_harness_<action>`) or short `<action>`.
    pub fn execute_tool(&self, name: &str, arguments: &Value) -> Result<ToolCallResult, String> {
        let action = name.strip_prefix("owo_harness_").unwrap_or(name);
        let args_obj = expect_object_args(arguments)?;

        match action {
            "info" => {
                reject_extra_keys(args_obj, &[])?;
                self.tool_info()
            }
            "list_skills" => {
                reject_extra_keys(args_obj, &[])?;
                self.tool_list_skills()
            }
            "list_docs" => {
                reject_extra_keys(args_obj, &[])?;
                self.tool_list_docs()
            }
            "read_doc" => {
                reject_extra_keys(args_obj, &["path"])?;
                let rel = args_obj
                    .get("path")
                    .and_then(Value::as_str)
                    .ok_or_else(|| "missing required string argument 'path'".to_string())?;
                self.tool_read_doc(rel)
            }
            "list_audits" => {
                reject_extra_keys(args_obj, &[])?;
                self.tool_list_audits()
            }
            "list_artifacts" => {
                reject_extra_keys(args_obj, &["limit"])?;
                let limit = match args_obj.get("limit") {
                    None => 50usize,
                    Some(v) => {
                        let n = v
                            .as_u64()
                            .ok_or_else(|| "'limit' must be a positive integer".to_string())?;
                        if !(1..=200).contains(&n) {
                            return Err("'limit' must be between 1 and 200".to_string());
                        }
                        n as usize
                    }
                };
                self.tool_list_artifacts(limit)
            }
            "monitor_snapshot" => {
                reject_extra_keys(args_obj, &[])?;
                self.tool_monitor_snapshot()
            }
            "propose_config_edit" => {
                reject_extra_keys(args_obj, &["key", "value", "reason"])?;
                self.tool_propose_config_edit(args_obj)
            }
            "request_script_action" => {
                reject_extra_keys(args_obj, &["action", "args", "reason"])?;
                self.tool_request_script_action(args_obj)
            }
            other => Err(format!("unknown owo_harness tool '{other}'")),
        }
    }

    fn tool_info(&self) -> Result<ToolCallResult, String> {
        let harness_toml = inspect_harness_toml(&self.config_dir);
        let machine_env_keys = list_non_secret_machine_env_keys(&self.owo_home);
        let payload = json!({
            "service": SERVICE_NAME,
            "version": env!("CARGO_PKG_VERSION"),
            "owo_home": self.owo_home,
            "exists": self.owo_home.is_dir(),
            "directories": {
                "harness": self.owo_home.join("harness").is_dir(),
                "extensions": self.owo_home.join("extensions").is_dir(),
                "audits": self.owo_home.join("audits").is_dir(),
                "artifacts": self.owo_home.join("artifacts").is_dir(),
                "cache": self.owo_home.join("cache").is_dir(),
            },
            "harness_toml": harness_toml,
            "machine_env_non_secret_keys": machine_env_keys,
            "auto_execute_in_zone_b": false,
        });
        json_ok(&payload)
    }

    fn tool_list_skills(&self) -> Result<ToolCallResult, String> {
        let mut skills = Vec::new();
        for rel in ["harness/skills", "extensions/skills"] {
            let dir = self.owo_home.join(rel);
            let Ok(meta) = fs::symlink_metadata(&dir) else {
                continue;
            };
            if meta.file_type().is_symlink() || !meta.is_dir() {
                continue;
            }
            let Ok(entries) = fs::read_dir(&dir) else {
                continue;
            };
            for entry in entries.flatten() {
                if let Some(name) = entry.file_name().to_str()
                    && !name.starts_with('.')
                {
                    skills.push(format!("{rel}/{name}"));
                }
            }
        }
        skills.sort();
        json_ok(&json!({ "skills": skills }))
    }

    fn tool_list_docs(&self) -> Result<ToolCallResult, String> {
        let rules = list_dir_files(&self.owo_home, "harness/rules");
        let guides = list_dir_files(&self.owo_home, "harness/guides");
        let audits = list_dir_files(&self.owo_home, "audits");
        json_ok(&json!({
            "rules": rules,
            "guides": guides,
            "audits": audits,
        }))
    }

    fn tool_read_doc(&self, rel: &str) -> Result<ToolCallResult, String> {
        let body = read_safe_doc(&self.owo_home, rel)?;
        Ok(ToolCallResult {
            content: vec![ToolContent::text(body)],
            is_error: false,
        })
    }

    fn tool_list_audits(&self) -> Result<ToolCallResult, String> {
        let dir = self.owo_home.join("audits");
        let mut audits = Vec::new();
        if let Ok(meta) = fs::symlink_metadata(&dir)
            && !meta.file_type().is_symlink()
            && meta.is_dir()
            && let Ok(entries) = fs::read_dir(&dir)
        {
            for entry in entries.flatten() {
                let path = entry.path();
                let Ok(file_meta) = fs::symlink_metadata(&path) else {
                    continue;
                };
                if file_meta.file_type().is_symlink() || !file_meta.is_file() {
                    continue;
                }
                let Some(name) = entry.file_name().to_str().map(str::to_string) else {
                    continue;
                };
                if is_secret_path(Path::new(&name)) {
                    continue;
                }
                let modified_epoch = file_meta
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_secs());
                audits.push(json!({
                    "name": name,
                    "path": format!("audits/{name}"),
                    "size_bytes": file_meta.len(),
                    "modified_epoch": modified_epoch,
                }));
            }
        }
        audits.sort_by(|a, b| {
            a.get("name")
                .and_then(Value::as_str)
                .cmp(&b.get("name").and_then(Value::as_str))
        });
        json_ok(&json!({ "audits": audits }))
    }

    fn tool_list_artifacts(&self, limit: usize) -> Result<ToolCallResult, String> {
        let artifacts_dir = self.owo_home.join("artifacts");
        let latest_exists = fs::symlink_metadata(artifacts_dir.join("latest.html"))
            .map(|m| !m.file_type().is_symlink() && m.is_file())
            .unwrap_or(false);

        let mut entries = Vec::new();
        let log_path = artifacts_dir.join("log.tsv");
        if let Ok(meta) = fs::symlink_metadata(&log_path)
            && !meta.file_type().is_symlink()
            && meta.is_file()
            && meta.len() <= MAX_DOC_BYTES as u64
            && let Ok(raw) = fs::read_to_string(&log_path)
        {
            for line in raw.lines().rev() {
                let trimmed = line.trim();
                if trimmed.is_empty() {
                    continue;
                }
                let cols: Vec<&str> = trimmed.split('\t').collect();
                entries.push(json!({
                    "timestamp": cols.first().copied().unwrap_or(""),
                    "title": cols.get(1).copied().unwrap_or(""),
                    "target": cols.get(2).copied().unwrap_or(""),
                }));
                if entries.len() >= limit {
                    break;
                }
            }
        }

        json_ok(&json!({
            "artifacts_dir_exists": artifacts_dir.is_dir(),
            "latest_html_exists": latest_exists,
            "entries": entries,
        }))
    }

    fn tool_monitor_snapshot(&self) -> Result<ToolCallResult, String> {
        let monitor_bin = self.resolve_monitor_bin();
        let bin_found = monitor_bin.is_some();
        if let Some(bin) = monitor_bin
            && let Ok(output) = Command::new(&bin)
                .arg("--snapshot")
                .env("OWO_HOME", &self.owo_home)
                .stdin(Stdio::null())
                .stderr(Stdio::null())
                .output()
            && output.status.success()
            && output.stdout.len() <= MAX_DOC_BYTES
            && let Ok(parsed) = serde_json::from_slice::<Value>(&output.stdout)
        {
            return json_ok(&parsed);
        }

        // Fallback when `owo-monitor` binary is not installed or snapshot failed: return cached usage TSV + host info.
        let usage = read_usage_tsv(&self.owo_home.join("cache").join("usage.txt"));
        let now_epoch = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let fallback = json!({
            "source": "owo-harness-mcp-fallback",
            "monitor_binary_found": bin_found,
            "timestamp_epoch": now_epoch,
            "os": std::env::consts::OS,
            "arch": std::env::consts::ARCH,
            "agent_usage": usage,
        });
        json_ok(&fallback)
    }

    fn tool_propose_config_edit(&self, args: &Map<String, Value>) -> Result<ToolCallResult, String> {
        let key = args
            .get("key")
            .and_then(Value::as_str)
            .ok_or_else(|| "missing required string argument 'key'".to_string())?;
        let value = args
            .get("value")
            .ok_or_else(|| "missing required argument 'value'".to_string())?;
        if !matches!(value, Value::Bool(_) | Value::Number(_) | Value::String(_)) {
            return Err("'value' must be a non-null JSON scalar (boolean, number, or string)".to_string());
        }
        let reason = validate_optional_reason(
            args,
            "Agent proposed harness.toml configuration update",
        )?;

        if !ALLOWED_CONFIG_KEYS.contains(&key) {
            return Err(format!(
                "key '{key}' is not in the allowlisted non-secret harness.toml schema"
            ));
        }

        if key == "workspace.auto_execute_in_zone_b" && value != &Value::Bool(false) {
            return Err(
                "forbidden: workspace.auto_execute_in_zone_b must remain false (Pillar 5 invariant)"
                    .to_string(),
            );
        }

        if let Some(s) = value.as_str()
            && is_secret_path(Path::new(s))
        {
            return Err("refusing secret-like path in harness.toml proposal (RULE-036)".to_string());
        }

        let approval_id = next_approval_id("harness-cfg");
        let card = json!({
            "id": approval_id,
            "service": SERVICE_NAME,
            "kind": "config_edit",
            "target_file": self.config_dir.join("harness.toml"),
            "key": key,
            "proposed_value": value,
            "reason": reason,
            "auto_execute_in_zone_b": false,
            "applied": false,
        });

        stage_prompt_user_reply(&approval_id, card)
    }

    fn tool_request_script_action(
        &self,
        args: &Map<String, Value>,
    ) -> Result<ToolCallResult, String> {
        let action = args
            .get("action")
            .and_then(Value::as_str)
            .ok_or_else(|| "missing required string argument 'action'".to_string())?;
        if !ALLOWED_SCRIPT_ACTIONS.contains(&action) {
            return Err(format!(
                "action '{action}' is not in the allowlisted Zone A harness actions"
            ));
        }

        let mut validated_args = Vec::new();
        if let Some(raw_args) = args.get("args") {
            let arr = raw_args
                .as_array()
                .ok_or_else(|| "'args' must be an array of strings".to_string())?;
            if arr.len() > 16 {
                return Err("'args' exceeds maximum of 16 items".to_string());
            }
            for item in arr {
                let s = item
                    .as_str()
                    .ok_or_else(|| "every entry in 'args' must be a string".to_string())?;
                if s.len() > 256 || s.chars().any(|c| FORBIDDEN_ARG_CHARS.contains(&c)) {
                    return Err("argument contains forbidden shell control characters or exceeds length cap".to_string());
                }
                if s.contains("..") || is_secret_path(Path::new(s)) {
                    return Err("argument rejected by traversal/RULE-036 secret-path guard".to_string());
                }
                validated_args.push(s.to_string());
            }
        }

        let reason = validate_optional_reason(
            args,
            "Agent requested Zone A harness script execution",
        )?;

        let approval_id = next_approval_id("harness-act");
        let card = json!({
            "id": approval_id,
            "service": SERVICE_NAME,
            "kind": "zone_a_script_action",
            "action": action,
            "args": validated_args,
            "reason": reason,
            "auto_execute_in_zone_b": false,
            "executed": false,
        });

        stage_prompt_user_reply(&approval_id, card)
    }

    fn resolve_monitor_bin(&self) -> Option<PathBuf> {
        if let Some(ref bin) = self.monitor_bin
            && bin.is_file()
        {
            return Some(bin.clone());
        }
        if let Some(env_bin) = std::env::var_os("OWO_MONITOR_BIN").filter(|v| !v.is_empty()) {
            let p = PathBuf::from(env_bin);
            if p.is_file() {
                return Some(p);
            }
        }
        find_on_path("owo-monitor")
    }
}

impl ServiceHandler for HarnessContext {
    fn ping(&self, _peer: &PeerCredentials) -> Result<PingResult, String> {
        Ok(PingResult {
            ok: true,
            service: SERVICE_NAME.to_string(),
            version: env!("CARGO_PKG_VERSION").to_string(),
            pid: std::process::id(),
        })
    }

    fn health(&self, _peer: &PeerCredentials) -> Result<HealthResult, String> {
        let toml_summary = inspect_harness_toml(&self.config_dir);
        let status = if self.owo_home.is_dir() && toml_summary.valid {
            HealthStatus::Ok
        } else {
            HealthStatus::Degraded
        };
        Ok(HealthResult {
            status,
            service: SERVICE_NAME.to_string(),
            version: env!("CARGO_PKG_VERSION").to_string(),
            uptime_secs: self.started_at.elapsed().as_secs(),
            details: json!({
                "owo_home_exists": self.owo_home.is_dir(),
                "harness_toml_valid": toml_summary.valid,
                "auto_execute_in_zone_b": false,
            }),
        })
    }

    fn describe(&self, _peer: &PeerCredentials) -> Result<ServiceDescribeResult, String> {
        Ok(ServiceDescribeResult {
            service: SERVICE_NAME.to_string(),
            version: env!("CARGO_PKG_VERSION").to_string(),
            protocol_version: SERVICE_RPC_VERSION,
            tools: Self::tool_definitions(),
        })
    }

    fn call_tool(
        &self,
        _peer: &PeerCredentials,
        params: ToolCallParams,
    ) -> Result<ToolCallResult, String> {
        self.execute_tool(&params.name, &params.arguments)
    }
}

fn expect_object_args(val: &Value) -> Result<&Map<String, Value>, String> {
    match val {
        Value::Object(map) => Ok(map),
        Value::Null => {
            static EMPTY: std::sync::OnceLock<Map<String, Value>> = std::sync::OnceLock::new();
            Ok(EMPTY.get_or_init(Map::new))
        }
        _ => Err("tool arguments must be a JSON object".to_string()),
    }
}

fn reject_extra_keys(args: &Map<String, Value>, allowed: &[&str]) -> Result<(), String> {
    for key in args.keys() {
        if !allowed.contains(&key.as_str()) {
            return Err(format!("unexpected argument '{key}'"));
        }
    }
    Ok(())
}

fn validate_optional_reason<'a>(
    args: &'a Map<String, Value>,
    default: &'a str,
) -> Result<&'a str, String> {
    match args.get("reason") {
        None => Ok(default),
        Some(v) => {
            let s = v
                .as_str()
                .ok_or_else(|| "'reason' must be a string".to_string())?;
            if s.len() > 256 {
                return Err("'reason' exceeds 256-byte limit".to_string());
            }
            Ok(s)
        }
    }
}

fn json_ok(payload: &Value) -> Result<ToolCallResult, String> {
    let text = serde_json::to_string_pretty(payload)
        .map_err(|e| format!("failed to serialize tool response: {e}"))?;
    Ok(ToolCallResult {
        content: vec![ToolContent::text(text)],
        is_error: false,
    })
}

fn stage_prompt_user_reply(approval_id: &str, card: Value) -> Result<ToolCallResult, String> {
    let payload = json!({
        "status": "prompt_user_required",
        "approval_id": approval_id,
        "ui_surface": "approve",
        "ui_command": "owo ui approve",
        "auto_execute_in_zone_b": false,
        "card": card,
    });
    json_ok(&payload)
}

fn next_approval_id(prefix: &str) -> String {
    let seq = NEXT_APPROVAL_SEQ.fetch_add(1, Ordering::Relaxed);
    let ts = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    format!("{prefix}-{ts}-{seq}")
}

fn list_dir_files(owo_home: &Path, rel_dir: &str) -> Vec<String> {
    let dir = owo_home.join(rel_dir);
    let Ok(meta) = fs::symlink_metadata(&dir) else {
        return Vec::new();
    };
    if meta.file_type().is_symlink() || !meta.is_dir() {
        return Vec::new();
    }
    let Ok(entries) = fs::read_dir(&dir) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        let Ok(file_meta) = fs::symlink_metadata(&path) else {
            continue;
        };
        if file_meta.file_type().is_symlink() || !file_meta.is_file() {
            continue;
        }
        if let Some(name) = entry.file_name().to_str()
            && !name.starts_with('.')
            && !is_secret_path(Path::new(name))
        {
            out.push(format!("{rel_dir}/{name}"));
        }
    }
    out.sort();
    out
}

fn read_usage_tsv(path: &Path) -> Value {
    let Ok(meta) = fs::symlink_metadata(path) else {
        return Value::Null;
    };
    if meta.file_type().is_symlink() || !meta.is_file() || meta.len() > 4096 {
        return Value::Null;
    }
    let Ok(raw) = fs::read_to_string(path) else {
        return Value::Null;
    };
    let Some(line) = raw.lines().find(|l| !l.trim().is_empty()) else {
        return Value::Null;
    };
    let cols: Vec<&str> = line.split('\t').collect();
    let epoch = cols.first().and_then(|s| s.trim().parse::<i64>().ok());
    let five_pct = cols.get(1).and_then(|s| s.trim().parse::<f32>().ok());
    let five_reset = cols
        .get(2)
        .map(|s| s.trim())
        .filter(|s| !s.is_empty() && *s != "--");
    let seven_pct = cols.get(3).and_then(|s| s.trim().parse::<f32>().ok());
    let seven_reset = cols
        .get(4)
        .map(|s| s.trim())
        .filter(|s| !s.is_empty() && *s != "--");
    let pace = cols.get(5).and_then(|s| s.trim().parse::<i32>().ok());
    json!({
        "epoch": epoch,
        "five_hour_pct": five_pct,
        "five_hour_reset": five_reset,
        "seven_day_pct": seven_pct,
        "seven_day_reset": seven_reset,
        "pace": pace,
    })
}

fn find_on_path(binary: &str) -> Option<PathBuf> {
    let path_var = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path_var) {
        let candidate = dir.join(binary);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

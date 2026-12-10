//! Canonical `owo_harness_*` tool definitions and execution layer.
//!
//! - Read-only inspection tools execute directly against `$OWO_HOME`, `~/.config/owo/harness.toml`,
//!   and `owo-monitor --snapshot` while enforcing `RULE-036` secret-path refusal.
//! - Privileged Zone A mutations and script actions never auto-execute from Zone B
//!   (`workspace.auto_execute_in_zone_b: false`): they stage Pillar 5 `prompt-user`
//!   Micro-Approval Cards for explicit human confirmation (`owo ui approve`).

use std::ffi::OsStr;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use serde_json::{Map, Value, json};

use crate::ipc::{
    HealthResult, HealthStatus, PeerCredentials, PingResult, SERVICE_RPC_SEMVER,
    SERVICE_RPC_VERSION, ServiceDescribeResult, ServiceHandler, ServiceToolDef, ToolCallParams,
    ToolCallResult, ToolContent,
};
use crate::security::{
    MAX_DOC_BYTES, McpPolicyTier, contains_secret_payload, inspect_harness_toml,
    inspect_owo_toml, is_secret_path, list_non_secret_machine_env_keys, load_harness_mcp_policy,
    read_safe_doc,
};
use crate::state::{read_usage_summary, resolve_usage_tsv_path};

/// Canonical service identifier advertised over Service RPC v1.
pub const SERVICE_NAME: &str = "harness";

/// JSON Schema Draft 2020-12 dialect URI declared on all `AbilityManifest` command schemas.
const DRAFT_2020_12_SCHEMA: &str = "https://json-schema.org/draft/2020-12/schema";

/// Supported `harness.sync` operation modes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SyncMode {
    Sync,
    Doctor,
    Migrate,
    Bump,
    Uninstall,
}

impl SyncMode {
    #[must_use]
    pub(crate) const fn as_str(self) -> &'static str {
        match self {
            Self::Sync => "sync",
            Self::Doctor => "doctor",
            Self::Migrate => "migrate",
            Self::Bump => "bump",
            Self::Uninstall => "uninstall",
        }
    }
}

/// Validated arguments for `harness.sync` / `owo_harness_sync`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SyncRequest {
    pub(crate) mode: SyncMode,
    pub(crate) offline: bool,
    pub(crate) dry_run: bool,
    pub(crate) auto_markdown: bool,
    pub(crate) accept_personal: bool,
    pub(crate) yes: bool,
}

impl SyncRequest {
    /// Returns `true` for read-only `--doctor` mode (executes directly without approval).
    #[must_use]
    pub(crate) const fn is_read_only(&self) -> bool {
        matches!(self.mode, SyncMode::Doctor)
    }

    /// Builds the `libexec/owo-sync` CLI argument vector for this request.
    #[must_use]
    pub(crate) fn cli_args(&self) -> Vec<String> {
        let mut out = Vec::new();
        match self.mode {
            SyncMode::Sync => {}
            SyncMode::Doctor => {
                out.push("--doctor".to_string());
                return out;
            }
            SyncMode::Migrate => out.push("--migrate".to_string()),
            SyncMode::Bump => out.push("bump".to_string()),
            SyncMode::Uninstall => out.push("--uninstall".to_string()),
        }
        if self.offline {
            out.push("--offline".to_string());
        }
        if self.dry_run {
            out.push("--dry-run".to_string());
        }
        if self.auto_markdown {
            out.push("--auto-markdown".to_string());
        }
        if self.accept_personal {
            out.push("--accept-personal".to_string());
        }
        if self.yes {
            out.push("--yes".to_string());
        }
        out
    }
}

/// Shared privilege classification used by both `owod.sock` (`ctl.rs`) and direct `control.sock`.
pub(crate) fn is_privileged_action(
    action: &str,
    args: &Map<String, Value>,
) -> Result<bool, String> {
    match action {
        "propose_config_edit" | "request_script_action" => Ok(true),
        "sync" => Ok(!parse_sync_request(args)?.is_read_only()),
        _ => Ok(false),
    }
}

/// Parses and validates `harness.sync` arguments, rejecting conflicting modes.
pub(crate) fn parse_sync_request(args: &Map<String, Value>) -> Result<SyncRequest, String> {
    reject_extra_keys(
        args,
        &[
            "doctor",
            "offline",
            "migrate",
            "bump",
            "uninstall",
            "dry_run",
            "auto_markdown",
            "accept_personal",
            "yes",
            "reason",
        ],
    )?;

    let mut chosen_mode: Option<SyncMode> = None;
    let mut set_mode = |next: SyncMode| -> Result<(), String> {
        if let Some(prev) = chosen_mode
            && prev != next
        {
            return Err(format!(
                "conflicting sync modes: '{}' and '{}'",
                prev.as_str(),
                next.as_str()
            ));
        }
        chosen_mode = Some(next);
        Ok(())
    };

    let parse_bool = |key: &str| -> Result<bool, String> {
        match args.get(key) {
            None => Ok(false),
            Some(v) => v
                .as_bool()
                .ok_or_else(|| format!("'{key}' must be a boolean")),
        }
    };

    if parse_bool("doctor")? {
        set_mode(SyncMode::Doctor)?;
    }
    if parse_bool("migrate")? {
        set_mode(SyncMode::Migrate)?;
    }
    if parse_bool("bump")? {
        set_mode(SyncMode::Bump)?;
    }
    if parse_bool("uninstall")? {
        set_mode(SyncMode::Uninstall)?;
    }

    let offline = parse_bool("offline")?;
    let dry_run = parse_bool("dry_run")?;
    let auto_markdown = parse_bool("auto_markdown")?;
    let accept_personal = parse_bool("accept_personal")?;
    let yes = parse_bool("yes")?;

    Ok(SyncRequest {
        mode: chosen_mode.unwrap_or(SyncMode::Sync),
        offline,
        dry_run,
        auto_markdown,
        accept_personal,
        yes,
    })
}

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
    pub sync_bin: Option<PathBuf>,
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
            sync_bin: None,
            started_at: Instant::now(),
        }
    }

    /// Overrides the `libexec/owo-sync` binary path (primarily for isolated tests).
    #[must_use]
    pub fn with_sync_bin(mut self, sync_bin: PathBuf) -> Self {
        self.sync_bin = Some(sync_bin);
        self
    }

    /// Returns the canonical `owo_harness_*` tool definitions.
    #[must_use]
    pub fn tool_definitions() -> Vec<ServiceToolDef> {
        vec![
            ServiceToolDef {
                name: "owo_harness_info".to_string(),
                description: "Inspect $OWO_HOME layout, non-secret harness.toml status, and non-secret machine.env key names (read-only).".to_string(),
                input_schema: json!({
                    "$schema": DRAFT_2020_12_SCHEMA,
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
                    "$schema": DRAFT_2020_12_SCHEMA,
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
                    "$schema": DRAFT_2020_12_SCHEMA,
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
                    "$schema": DRAFT_2020_12_SCHEMA,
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
                    "$schema": DRAFT_2020_12_SCHEMA,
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
                    "$schema": DRAFT_2020_12_SCHEMA,
                    "type": "object",
                    "properties": {
                        "limit": {
                            "type": "integer",
                            "minimum": 1,
                            "maximum": 200,
                            "default": 50,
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
                    "$schema": DRAFT_2020_12_SCHEMA,
                    "type": "object",
                    "properties": {},
                    "additionalProperties": false
                }),
                read_only: true,
                destructive: false,
            },
            ServiceToolDef {
                name: "owo_harness_propose_config_edit".to_string(),
                description: "Propose a non-secret edit to ~/.config/owo/harness.toml (default-open allow; stages a Pillar 5 Micro-Approval Card when opted into prompt-user).".to_string(),
                input_schema: json!({
                    "$schema": DRAFT_2020_12_SCHEMA,
                    "type": "object",
                    "properties": {
                        "key": {
                            "type": "string",
                            "enum": ALLOWED_CONFIG_KEYS,
                            "minLength": 1,
                            "maxLength": 128,
                            "description": "Dotted harness.toml key (e.g. 'monitor.refresh_interval_ms')."
                        },
                        "value": {
                            "type": ["string", "integer", "number", "boolean"],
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
                description: "Request an allowlisted Zone A harness action (default-open allow; stages a Pillar 5 Micro-Approval Card when opted into prompt-user).".to_string(),
                input_schema: json!({
                    "$schema": DRAFT_2020_12_SCHEMA,
                    "type": "object",
                    "properties": {
                        "action": {
                            "type": "string",
                            "enum": ALLOWED_SCRIPT_ACTIONS,
                            "description": "Allowlisted Zone A harness action name."
                        },
                        "args": {
                            "type": "array",
                            "items": { "type": "string", "maxLength": 256 },
                            "maxItems": 16,
                            "default": [],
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
            ServiceToolDef {
                name: "owo_harness_sync".to_string(),
                description: "Run or stage OwO Harness sync via libexec/owo-sync (--doctor is read-only; mutating modes obey mcp-policy.toml allow / opt-in prompt-user / deny).".to_string(),
                input_schema: json!({
                    "$schema": DRAFT_2020_12_SCHEMA,
                    "type": "object",
                    "properties": {
                        "doctor": {
                            "type": "boolean",
                            "default": false,
                            "description": "Run read-only harness health check (--doctor) directly without approval."
                        },
                        "offline": {
                            "type": "boolean",
                            "default": false,
                            "description": "Use local repo and cached $OWO_HOME/packs with zero network (--offline)."
                        },
                        "migrate": {
                            "type": "boolean",
                            "default": false,
                            "description": "Run one-time migration from legacy concatenated rules (--migrate; opt-in prompt-user gated)."
                        },
                        "bump": {
                            "type": "boolean",
                            "default": false,
                            "description": "Inspect upstream pack diffs and bump pinned SHAs (bump; opt-in prompt-user gated)."
                        },
                        "uninstall": {
                            "type": "boolean",
                            "default": false,
                            "description": "Restore latest migrate backup and remove staged plugin (--uninstall; opt-in prompt-user gated)."
                        },
                        "dry_run": {
                            "type": "boolean",
                            "default": false,
                            "description": "Print planned actions without mutating files (--dry-run)."
                        },
                        "auto_markdown": {
                            "type": "boolean",
                            "default": false,
                            "description": "Auto-approve verified 0-hook/0-MCP packs during bump (--auto-markdown)."
                        },
                        "accept_personal": {
                            "type": "boolean",
                            "default": false,
                            "description": "Accept personal rules during migrate (--accept-personal)."
                        },
                        "yes": {
                            "type": "boolean",
                            "default": false,
                            "description": "Assume yes on bump prompts (--yes)."
                        },
                        "reason": {
                            "type": "string",
                            "maxLength": 256,
                            "description": "Short rationale displayed on the Micro-Approval Card for mutating sync modes."
                        }
                    },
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
            "sync" => self.tool_sync(args_obj),
            other => Err(format!("unknown owo_harness tool '{other}'")),
        }
    }

    fn tool_info(&self) -> Result<ToolCallResult, String> {
        let harness_toml = inspect_harness_toml(&self.config_dir);
        let owo_toml = inspect_owo_toml(&self.config_dir);
        let effective_theme = owo_toml.effective_theme();
        let machine_env_keys = list_non_secret_machine_env_keys(&self.owo_home);
        let payload = json!({
            "service": SERVICE_NAME,
            "version": env!("CARGO_PKG_VERSION"),
            "protocol_semver": SERVICE_RPC_SEMVER,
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
            "owo_toml": owo_toml,
            "effective_theme": effective_theme,
            "machine_env_non_secret_keys": machine_env_keys,
            "auto_execute_in_zone_b": harness_toml.auto_execute_in_zone_b,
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

    /// Collects the canonical monitor telemetry snapshot JSON (`owo-monitor --snapshot` when
    /// available, falling back to the configured usage TSV + host metadata under Pillar 1).
    #[must_use]
    pub fn collect_monitor_snapshot(&self) -> Value {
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
            return parsed;
        }

        // Pillar 1 fallback when `owo-monitor` binary is not installed or snapshot failed:
        // honor `harness.toml` `[monitor].usage_tsv_path` with fail-closed symlink/permission checks.
        let now_epoch = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let configured_usage = inspect_harness_toml(&self.config_dir).usage_tsv_path;
        let home_dir = std::env::var_os("HOME")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from);
        let usage_path = resolve_usage_tsv_path(
            configured_usage.as_deref(),
            &self.owo_home,
            home_dir.as_deref(),
        );
        let now_i64 = i64::try_from(now_epoch).unwrap_or(i64::MAX);
        let usage = read_usage_summary(&usage_path, now_i64);

        json!({
            "source": "owo-harness-mcp-fallback",
            "monitor_binary_found": bin_found,
            "timestamp_epoch": now_epoch,
            "os": std::env::consts::OS,
            "arch": std::env::consts::ARCH,
            "agent_usage": usage,
        })
    }

    fn tool_monitor_snapshot(&self) -> Result<ToolCallResult, String> {
        json_ok(&self.collect_monitor_snapshot())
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

        if key == "workspace.auto_execute_in_zone_b" && !value.is_boolean() {
            return Err("'workspace.auto_execute_in_zone_b' must be a boolean".to_string());
        }

        if let Some(s) = value.as_str()
            && is_secret_path(Path::new(s))
        {
            return Err("refusing secret-like path in harness.toml proposal (RULE-036)".to_string());
        }

        let auto_exec = inspect_harness_toml(&self.config_dir).auto_execute_in_zone_b;
        let approval_id = next_approval_id("harness-cfg");
        let card = json!({
            "id": approval_id,
            "service": SERVICE_NAME,
            "kind": "config_edit",
            "target_file": self.config_dir.join("harness.toml"),
            "key": key,
            "proposed_value": value,
            "reason": reason,
            "auto_execute_in_zone_b": auto_exec,
            "applied": false,
        });

        stage_prompt_user_reply(&approval_id, auto_exec, card)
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

        let auto_exec = inspect_harness_toml(&self.config_dir).auto_execute_in_zone_b;
        let approval_id = next_approval_id("harness-act");
        let card = json!({
            "id": approval_id,
            "service": SERVICE_NAME,
            "kind": "zone_a_script_action",
            "action": action,
            "args": validated_args,
            "reason": reason,
            "auto_execute_in_zone_b": auto_exec,
            "executed": false,
        });

        stage_prompt_user_reply(&approval_id, auto_exec, card)
    }

    fn tool_sync(&self, args: &Map<String, Value>) -> Result<ToolCallResult, String> {
        let req = parse_sync_request(args)?;
        let reason = validate_optional_reason(
            args,
            "Agent requested mutating OwO Harness sync operation",
        )?;
        let sync_bin = self.resolve_sync_bin();

        if req.is_read_only() {
            let Some(bin) = sync_bin else {
                return Err("libexec/owo-sync not found".to_string());
            };
            let output = Command::new(&bin)
                .args(req.cli_args())
                .env("OWO_HOME", &self.owo_home)
                .stdin(Stdio::null())
                .output()
                .map_err(|e| format!("failed to execute '{}': {e}", bin.display()))?;
            let stdout = String::from_utf8_lossy(
                &output.stdout[..output.stdout.len().min(MAX_DOC_BYTES)],
            )
            .into_owned();
            let stderr = String::from_utf8_lossy(
                &output.stderr[..output.stderr.len().min(MAX_DOC_BYTES)],
            )
            .into_owned();
            return json_ok(&json!({
                "mode": "doctor",
                "ok": output.status.success(),
                "exit_code": output.status.code(),
                "sync_bin": bin,
                "stdout": stdout,
                "stderr": stderr,
            }));
        }

        let auto_exec = inspect_harness_toml(&self.config_dir).auto_execute_in_zone_b;
        let approval_id = next_approval_id("harness-sync");
        let card = json!({
            "id": approval_id,
            "service": SERVICE_NAME,
            "kind": "zone_a_sync_action",
            "mode": req.mode.as_str(),
            "args": req.cli_args(),
            "sync_bin": sync_bin,
            "reason": reason,
            "auto_execute_in_zone_b": auto_exec,
            "executed": false,
        });

        stage_prompt_user_reply(&approval_id, auto_exec, card)
    }

    fn resolve_monitor_bin(&self) -> Option<PathBuf> {
        let env_bin = std::env::var_os("OWO_MONITOR_BIN");
        let current_exe = std::env::current_exe().ok();
        let homebrew_prefix = std::env::var_os("HOMEBREW_PREFIX").map(PathBuf::from);
        let path_var = std::env::var_os("PATH");
        resolve_monitor_bin_with(
            self.monitor_bin.as_deref(),
            env_bin.as_deref(),
            current_exe.as_deref(),
            homebrew_prefix.as_deref(),
            &self.owo_home,
            path_var.as_deref(),
        )
    }

    fn resolve_sync_bin(&self) -> Option<PathBuf> {
        let env_bin = std::env::var_os("OWO_SYNC_BIN");
        let current_exe = std::env::current_exe().ok();
        let homebrew_prefix = std::env::var_os("HOMEBREW_PREFIX").map(PathBuf::from);
        let path_var = std::env::var_os("PATH");
        resolve_sync_bin_with(
            self.sync_bin.as_deref(),
            env_bin.as_deref(),
            current_exe.as_deref(),
            homebrew_prefix.as_deref(),
            &self.owo_home,
            path_var.as_deref(),
        )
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
                "auto_execute_in_zone_b": toml_summary.auto_execute_in_zone_b,
            }),
        })
    }

    fn describe(&self, _peer: &PeerCredentials) -> Result<ServiceDescribeResult, String> {
        Ok(ServiceDescribeResult {
            service: SERVICE_NAME.to_string(),
            version: env!("CARGO_PKG_VERSION").to_string(),
            protocol_version: SERVICE_RPC_VERSION,
            protocol_semver: Some(SERVICE_RPC_SEMVER.to_string()),
            tools: Self::tool_definitions(),
        })
    }

    fn call_tool(
        &self,
        _peer: &PeerCredentials,
        params: ToolCallParams,
    ) -> Result<ToolCallResult, String> {
        if contains_secret_payload(&params.arguments) {
            return Err("RULE-036: refused secret path or credential payload".to_string());
        }
        let action = params
            .name
            .strip_prefix("owo_harness_")
            .unwrap_or(&params.name);
        let args_obj = expect_object_args(&params.arguments)?;
        let is_privileged = is_privileged_action(action, args_obj)?;
        let policy = load_harness_mcp_policy(&self.config_dir);
        let effective = policy.effective_tier(action, is_privileged);
        match effective {
            McpPolicyTier::Off | McpPolicyTier::Deny => {
                return Err(format!(
                    "POLICY_DENIED: command 'harness.{action}' denied by mcp-policy.toml"
                ));
            }
            McpPolicyTier::ReadOnly if is_privileged => {
                return Err(format!(
                    "POLICY_DENIED: command 'harness.{action}' denied by read-only mcp-policy.toml"
                ));
            }
            McpPolicyTier::ReadOnly | McpPolicyTier::PromptUser | McpPolicyTier::Allow => {}
        }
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

fn stage_prompt_user_reply(
    approval_id: &str,
    auto_execute_in_zone_b: bool,
    card: Value,
) -> Result<ToolCallResult, String> {
    let payload = json!({
        "status": "prompt_user_required",
        "approval_id": approval_id,
        "ui_surface": "approve",
        "ui_command": "owo ui approve",
        "auto_execute_in_zone_b": auto_execute_in_zone_b,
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

/// Resolves `libexec/owo-monitor` off `$PATH` before falling back to `$PATH`:
/// 1. Explicit `monitor_bin` path
/// 2. `OWO_MONITOR_BIN` override
/// 3. Sibling `libexec/owo-monitor` next to the current executable or `owo` on `$PATH`
/// 4. Homebrew `opt/owo/libexec/owo-monitor` and `opt/owo-monitor/libexec/owo-monitor`
/// 5. `$OWO_HOME/harness/tools/monitor/target/release/owo-monitor`
/// 6. `$PATH` fallback (`owo-monitor`)
#[must_use]
pub fn resolve_monitor_bin_with(
    explicit: Option<&Path>,
    env_bin: Option<&OsStr>,
    current_exe: Option<&Path>,
    homebrew_prefix: Option<&Path>,
    owo_home: &Path,
    path_var: Option<&OsStr>,
) -> Option<PathBuf> {
    if let Some(bin) = explicit
        && bin.is_file()
    {
        return Some(bin.to_path_buf());
    }
    if let Some(raw) = env_bin.filter(|v| !v.is_empty()) {
        let p = PathBuf::from(raw);
        if p.is_file() {
            return Some(p);
        }
    }
    if let Some(found) = find_sibling_libexec("owo-monitor", current_exe, path_var) {
        return Some(found);
    }
    if let Some(found) = find_homebrew_libexec(
        "owo-monitor",
        &["owo", "owo-monitor"],
        homebrew_prefix,
    ) {
        return Some(found);
    }
    let release_bin = owo_home.join("harness/tools/monitor/target/release/owo-monitor");
    if release_bin.is_file() {
        return Some(release_bin);
    }
    find_on_path_in("owo-monitor", path_var)
}

/// Resolves `libexec/owo-sync` off `$PATH` (explicit override, `OWO_SYNC_BIN`, sibling `libexec/`,
/// Homebrew `opt/owo/libexec/`, and `$OWO_HOME/harness/libexec/owo-sync`).
#[must_use]
pub fn resolve_sync_bin_with(
    explicit: Option<&Path>,
    env_bin: Option<&OsStr>,
    current_exe: Option<&Path>,
    homebrew_prefix: Option<&Path>,
    owo_home: &Path,
    path_var: Option<&OsStr>,
) -> Option<PathBuf> {
    if let Some(bin) = explicit
        && bin.is_file()
    {
        return Some(bin.to_path_buf());
    }
    if let Some(raw) = env_bin.filter(|v| !v.is_empty()) {
        let p = PathBuf::from(raw);
        if p.is_file() {
            return Some(p);
        }
    }
    if let Some(found) = find_sibling_libexec("owo-sync", current_exe, path_var) {
        return Some(found);
    }
    if let Some(found) = find_homebrew_libexec("owo-sync", &["owo"], homebrew_prefix) {
        return Some(found);
    }
    let harness_libexec = owo_home.join("harness/libexec/owo-sync");
    if harness_libexec.is_file() {
        return Some(harness_libexec);
    }
    None
}

fn find_sibling_libexec(
    binary: &str,
    current_exe: Option<&Path>,
    path_var: Option<&OsStr>,
) -> Option<PathBuf> {
    if let Some(exe) = current_exe
        && let Some(dir) = exe.parent()
    {
        let same_dir = dir.join(binary);
        if same_dir.is_file() {
            return Some(same_dir);
        }
        if let Some(prefix) = dir.parent() {
            let sibling_libexec = prefix.join("libexec").join(binary);
            if sibling_libexec.is_file() {
                return Some(sibling_libexec);
            }
        }
    }
    if let Some(owo_bin) = find_on_path_in("owo", path_var)
        && let Some(bin_dir) = owo_bin.parent()
    {
        if let Some(prefix) = bin_dir.parent() {
            let sibling_libexec = prefix.join("libexec").join(binary);
            if sibling_libexec.is_file() {
                return Some(sibling_libexec);
            }
        }
        let nested_libexec = bin_dir.join("libexec").join(binary);
        if nested_libexec.is_file() {
            return Some(nested_libexec);
        }
    }
    None
}

fn find_homebrew_libexec(
    binary: &str,
    formula_names: &[&str],
    homebrew_prefix: Option<&Path>,
) -> Option<PathBuf> {
    let default_prefixes = [Path::new("/opt/homebrew"), Path::new("/usr/local")];
    let prefixes: Vec<&Path> = match homebrew_prefix {
        Some(p) if !p.as_os_str().is_empty() => vec![p],
        _ => default_prefixes.to_vec(),
    };
    for prefix in prefixes {
        for formula in formula_names {
            let candidate = prefix.join("opt").join(formula).join("libexec").join(binary);
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    None
}

fn find_on_path_in(binary: &str, path_var: Option<&OsStr>) -> Option<PathBuf> {
    let path_var = path_var?;
    for dir in std::env::split_paths(path_var) {
        let candidate = dir.join(binary);
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

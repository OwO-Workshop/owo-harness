//! Canonical `owo_harness_*` tool definitions and execution layer.
//!
//! - Read-only inspection tools execute directly against `$OWO_HOME`, `~/.config/owo/harness.toml`,
//!   and `owo-monitor --snapshot` while enforcing `RULE-036` secret-path refusal.
//! - Privileged Zone A mutations go through `authorize_and_dispatch`. Under opt-in
//!   `prompt-user` the gate returns `ApprovalRequired` with an `apr_*` id until a
//!   verified `approval_token` bound to canonical arguments, target, and revision is supplied.

use std::ffi::OsStr;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use serde_json::{Map, Value, json};

use serde::{Deserialize, Serialize};

use crate::error::HarnessError;
use crate::runner::{
    COMMAND_TIMEOUT, Clock, CommandOutput, CommandRunner, MONITOR_SNAPSHOT_TIMEOUT,
    MonitorSnapshotRecord, OsCommandRunner, SystemClock, command_request,
};
use crate::security::{
    ApprovalBinding, MAX_DOC_BYTES, McpPolicyTier, canonical_json, contains_secret_payload,
    current_config_revision, inspect_harness_toml, inspect_owo_toml, is_secret_path,
    list_non_secret_machine_env_keys, load_harness_mcp_policy, mutate_harness_toml_atomic,
    read_safe_doc, update_harness_toml_atomic_checked, verify_standalone_approval_token,
};
use crate::state::{read_usage_summary, resolve_usage_tsv_path};

/// OwO Control protocol version string advertised with harness tools.
pub const SERVICE_RPC_SEMVER: &str = owo_ctl::PROTOCOL_VERSION_STR;

/// Tool definition advertised by `--print-tools` and the ability manifest.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ServiceToolDef {
    pub name: String,
    pub description: String,
    #[serde(rename = "inputSchema")]
    pub input_schema: Value,
    #[serde(default)]
    pub read_only: bool,
    #[serde(default)]
    pub destructive: bool,
}

/// JSON object returned by a successful harness action.
pub type ActionOutput = Map<String, Value>;

/// Canonical service identifier advertised over OwO Control.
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
    pub(crate) repo: Option<String>,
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
                if let Some(ref repo) = self.repo {
                    out.push("--repo".to_string());
                    out.push(repo.clone());
                }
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
        if let Some(ref repo) = self.repo {
            out.push("--repo".to_string());
            out.push(repo.clone());
        }
        out
    }
}

/// Shared privilege classification used by Control and the tool handler.
pub(crate) fn is_privileged_action(
    action: &str,
    args: &Map<String, Value>,
) -> Result<bool, String> {
    match action {
        "propose_config_edit" | "request_script_action" | "proof" | "new_ticket" | "new_chat" => {
            Ok(true)
        }
        "ticket" => {
            let sub = args.get("subcommand").and_then(Value::as_str).unwrap_or("");
            match sub {
                "survey" | "verify" => Ok(false),
                "who" => Ok(args.get("gc").and_then(Value::as_bool).unwrap_or(false)),
                _ => Ok(true),
            }
        }
        "sync" => Ok(!parse_sync_request(args)?.is_read_only()),
        "artifact" => {
            let sub = args
                .get("subcommand")
                .and_then(Value::as_str)
                .unwrap_or("list");
            Ok(sub != "list")
        }
        "keep_awake" => {
            let act = args
                .get("action")
                .and_then(Value::as_str)
                .unwrap_or("status");
            Ok(act != "status")
        }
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
            "repo",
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
    let repo = match args.get("repo") {
        None => None,
        Some(v) => {
            let s = v
                .as_str()
                .ok_or_else(|| "'repo' must be a string".to_string())?;
            validate_safe_path_arg("repo", s)?;
            Some(s.to_string())
        }
    };

    Ok(SyncRequest {
        mode: chosen_mode.unwrap_or(SyncMode::Sync),
        offline,
        dry_run,
        auto_markdown,
        accept_personal,
        yes,
        repo,
    })
}

/// Allowlisted Zone A harness actions executed after the unified authorization gate.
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
    "monitor.refresh_interval_ms",
    "monitor.disk_scan_interval_mins",
    "monitor.session_scan_interval_secs",
    "monitor.keep_awake",
    "monitor.skip_keep_awake_in_mux",
    "monitor.no_color",
    "monitor.usage_tsv_path",
    "monitor.project_markers",
    "artifact.opener",
    "artifact.history_dir",
    "artifact.dedup_window_secs",
    "artifact.strict_csp",
];

/// Shell metacharacters forbidden in staged script arguments.
const FORBIDDEN_ARG_CHARS: &[char] = &['\0', '\n', '\r', ';', '|', '&', '$', '`', '>', '<'];

static NEXT_APPROVAL_SEQ: AtomicU64 = AtomicU64::new(1);

/// Runtime context for `owo_harness_*` tool execution.
#[derive(Clone)]
pub struct HarnessContext {
    pub owo_home: PathBuf,
    pub config_dir: PathBuf,
    pub monitor_bin: Option<PathBuf>,
    pub sync_bin: Option<PathBuf>,
    pub started_at: Instant,
    runner: Arc<dyn CommandRunner>,
    clock: Arc<dyn Clock>,
    snapshot_cache: Arc<Mutex<Option<MonitorSnapshotRecord>>>,
}

impl std::fmt::Debug for HarnessContext {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("HarnessContext")
            .field("owo_home", &self.owo_home)
            .field("config_dir", &self.config_dir)
            .field("monitor_bin", &self.monitor_bin)
            .field("sync_bin", &self.sync_bin)
            .finish()
    }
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
            runner: Arc::new(OsCommandRunner),
            clock: Arc::new(SystemClock),
            snapshot_cache: Arc::new(Mutex::new(None)),
        }
    }

    /// Overrides the `libexec/owo-sync` binary path (primarily for isolated tests).
    #[must_use]
    pub fn with_sync_bin(mut self, sync_bin: PathBuf) -> Self {
        self.sync_bin = Some(sync_bin);
        self
    }

    /// Injects a [`CommandRunner`] (OS runner by default).
    #[must_use]
    pub fn with_command_runner(mut self, runner: Arc<dyn CommandRunner>) -> Self {
        self.runner = runner;
        self
    }

    /// Injects a [`Clock`] (system clock by default).
    #[must_use]
    pub fn with_clock(mut self, clock: Arc<dyn Clock>) -> Self {
        self.clock = clock;
        self
    }

    /// Current epoch seconds from the injected clock.
    #[must_use]
    pub fn now_epoch_secs(&self) -> u64 {
        self.clock.now_epoch_secs()
    }

    /// Returns the cached monitor snapshot record, if the background worker has stored one.
    #[must_use]
    pub fn cached_snapshot_record(&self) -> Option<MonitorSnapshotRecord> {
        self.snapshot_cache
            .lock()
            .ok()
            .and_then(|guard| guard.clone())
    }

    /// Stores a collected snapshot for non-blocking hub publishes.
    pub fn store_snapshot_record(&self, record: MonitorSnapshotRecord) {
        if let Ok(mut guard) = self.snapshot_cache.lock() {
            *guard = Some(record);
        }
    }

    /// Collects a snapshot and updates the cache.
    pub fn refresh_snapshot_cache(&self) -> MonitorSnapshotRecord {
        let record = self.collect_monitor_snapshot_record();
        self.store_snapshot_record(record.clone());
        record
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
                            "type": ["string", "integer", "number", "boolean", "array"],
                            "items": { "type": "string", "maxLength": 64 },
                            "maxItems": 16,
                            "description": "Proposed non-secret scalar value (or string array for monitor.project_markers)."
                        },
                        "reason": {
                            "type": "string",
                            "maxLength": 256,
                            "description": "Short human-readable rationale shown on the Micro-Approval Card."
                        },
                        "expected_rev": {
                            "type": "string",
                            "minLength": 64,
                            "maxLength": 64,
                            "description": "Optional SHA-256 revision of harness.toml for optimistic CAS."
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
                        "repo": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 512,
                            "description": "Optional harness repository path override (--repo <path>)."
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
            ServiceToolDef {
                name: "owo_harness_keep_awake".to_string(),
                description: "Query or set OwO Monitor keep-awake (status is read-only; enable/disable updates harness.toml).".to_string(),
                input_schema: json!({
                    "$schema": DRAFT_2020_12_SCHEMA,
                    "type": "object",
                    "properties": {
                        "action": {
                            "type": "string",
                            "enum": ["status", "enable", "disable"],
                            "default": "status",
                            "description": "Keep-awake action: status (read-only), enable, or disable."
                        },
                        "reason": {
                            "type": "string",
                            "maxLength": 256,
                            "description": "Optional rationale for mutating keep-awake actions."
                        },
                        "expected_rev": {
                            "type": "string",
                            "minLength": 64,
                            "maxLength": 64,
                            "description": "Optional SHA-256 revision of harness.toml for optimistic CAS."
                        }
                    },
                    "additionalProperties": false
                }),
                read_only: false,
                destructive: false,
            },
            ServiceToolDef {
                name: "owo_harness_ticket".to_string(),
                description: "Run ticket.sh operations (survey, claim, handoff, renew, release, verify, who, step, tick, block, needs-human, ensure-labels).".to_string(),
                input_schema: json!({
                    "$schema": DRAFT_2020_12_SCHEMA,
                    "type": "object",
                    "properties": {
                        "subcommand": {
                            "type": "string",
                            "enum": ["survey", "claim", "handoff", "renew", "release", "verify", "who", "step", "tick", "block", "needs-human", "ensure-labels"],
                            "description": "ticket.sh subcommand to execute."
                        },
                        "issue": {
                            "type": "integer",
                            "minimum": 1,
                            "description": "GitHub issue number (required for claim, handoff, renew, release, verify, step, tick, block, needs-human; optional for who)."
                        },
                        "step": {
                            "type": "integer",
                            "minimum": 1,
                            "maximum": 13,
                            "description": "Runbook step number 1..13 (required for step and tick)."
                        },
                        "blocker": {
                            "type": "integer",
                            "minimum": 1,
                            "description": "Blocking issue number (required for block)."
                        },
                        "message": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 512,
                            "description": "Plain-English human ask (required for needs-human)."
                        },
                        "na": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 256,
                            "description": "Optional single-line N/A reason for tick (--na)."
                        },
                        "log": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 512,
                            "description": "Optional log entry for tick (--log)."
                        },
                        "next": {
                            "type": "integer",
                            "minimum": 1,
                            "maximum": 13,
                            "description": "Optional next runbook step 1..13 for tick (--next)."
                        },
                        "ttl": {
                            "type": "integer",
                            "minimum": 5,
                            "maximum": 480,
                            "description": "Optional agent lease TTL in minutes 5..480 (--ttl)."
                        },
                        "human": {
                            "type": "boolean",
                            "default": false,
                            "description": "Claim as an indefinite human owner (--human; rejected when OWO_ACTOR_TYPE=agent)."
                        },
                        "actor": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 96,
                            "description": "Optional explicit actor identity matching [a-z0-9._@/-] (--actor)."
                        },
                        "driver": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 96,
                            "description": "Driver identity for claim or handoff (--driver)."
                        },
                        "to": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 96,
                            "description": "Target actor identity for handoff (--to)."
                        },
                        "force": {
                            "type": "boolean",
                            "default": false,
                            "description": "Force takeover on claim or forced release on release (--force; requires force_reason or reason)."
                        },
                        "force_reason": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 256,
                            "description": "Single-line rationale for --force claim/release or handoff (--reason)."
                        },
                        "adopt_existing": {
                            "type": "boolean",
                            "default": false,
                            "description": "Allow claim when an open PR or unmerged remote branch exists (--adopt-existing)."
                        },
                        "include_others": {
                            "type": "boolean",
                            "default": false,
                            "description": "Include non-authored issues/PRs in survey (--include-others)."
                        },
                        "gc": {
                            "type": "boolean",
                            "default": false,
                            "description": "Prune closed-issue claim refs during who (--gc)."
                        },
                        "json": {
                            "type": "boolean",
                            "default": false,
                            "description": "Return machine-readable JSON from who (--json)."
                        },
                        "repo": {
                            "type": "string",
                            "minLength": 3,
                            "maxLength": 128,
                            "description": "Optional GitHub repository slug owner/repo (--repo)."
                        },
                        "reason": {
                            "type": "string",
                            "maxLength": 256,
                            "description": "Optional rationale for Micro-Approval Card (also accepted as --reason for handoff/--force)."
                        }
                    },
                    "required": ["subcommand"],
                    "additionalProperties": false
                }),
                read_only: false,
                destructive: true,
            },
            ServiceToolDef {
                name: "owo_harness_proof".to_string(),
                description: "Generate a strict-CSP HTML Proof Artifact via tools/proof/proof.py.".to_string(),
                input_schema: json!({
                    "$schema": DRAFT_2020_12_SCHEMA,
                    "type": "object",
                    "properties": {
                        "title": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 256,
                            "description": "Proof artifact title (--title)."
                        },
                        "summary": {
                            "type": "string",
                            "maxLength": 2048,
                            "description": "Optional summary text (--summary)."
                        },
                        "run": {
                            "type": "array",
                            "items": { "type": "string", "minLength": 3, "maxLength": 512 },
                            "maxItems": 16,
                            "default": [],
                            "description": "Commands expected to exit 0 as LABEL=CMD (--run)."
                        },
                        "expect_fail": {
                            "type": "array",
                            "items": { "type": "string", "minLength": 3, "maxLength": 512 },
                            "maxItems": 16,
                            "default": [],
                            "description": "Commands expected to exit non-zero as LABEL=CMD (--expect-fail)."
                        },
                        "expect_fail_status": {
                            "type": "array",
                            "items": { "type": "string", "minLength": 3, "maxLength": 512 },
                            "maxItems": 16,
                            "default": [],
                            "description": "Expected --expect-fail exit codes as LABEL=CODE (--expect-fail-status)."
                        },
                        "expect_match": {
                            "type": "array",
                            "items": { "type": "string", "minLength": 3, "maxLength": 512 },
                            "maxItems": 16,
                            "default": [],
                            "description": "Output regexes as LABEL=REGEX (--expect-match)."
                        },
                        "allow_zero_tests": {
                            "type": "array",
                            "items": { "type": "string", "minLength": 1, "maxLength": 128 },
                            "maxItems": 16,
                            "default": [],
                            "description": "Check labels allowed to run zero tests (--allow-zero-tests)."
                        },
                        "attach": {
                            "type": "array",
                            "items": { "type": "string", "minLength": 3, "maxLength": 512 },
                            "maxItems": 16,
                            "default": [],
                            "description": "Files to embed as LABEL=PATH (--attach)."
                        },
                        "out": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 512,
                            "description": "Optional output HTML path (--out)."
                        },
                        "no_open": {
                            "type": "boolean",
                            "default": false,
                            "description": "Write HTML only without invoking artifact.sh (--no-open)."
                        },
                        "reason": {
                            "type": "string",
                            "maxLength": 256,
                            "description": "Optional rationale for Micro-Approval Card when prompt-user is active."
                        }
                    },
                    "required": ["title"],
                    "additionalProperties": false
                }),
                read_only: false,
                destructive: true,
            },
            ServiceToolDef {
                name: "owo_harness_artifact".to_string(),
                description: "Manage local and remote artifacts via tools/artifact/artifact.sh (list, open, latest, number, pull).".to_string(),
                input_schema: json!({
                    "$schema": DRAFT_2020_12_SCHEMA,
                    "type": "object",
                    "properties": {
                        "subcommand": {
                            "type": "string",
                            "enum": ["list", "open", "latest", "number", "pull"],
                            "default": "list",
                            "description": "artifact.sh action: list (read-only), open, latest, number, or pull."
                        },
                        "title": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 256,
                            "description": "Artifact title (required for open)."
                        },
                        "target": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 512,
                            "description": "Artifact URL or HTML file path (required for open)."
                        },
                        "number": {
                            "type": "integer",
                            "minimum": 1,
                            "description": "1-based artifact index from list (required for number)."
                        },
                        "host": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 128,
                            "description": "SSH host name to pull latest artifact from (required for pull)."
                        },
                        "reason": {
                            "type": "string",
                            "maxLength": 256,
                            "description": "Optional rationale for Micro-Approval Card when prompt-user is active."
                        }
                    },
                    "additionalProperties": false
                }),
                read_only: false,
                destructive: true,
            },
            ServiceToolDef {
                name: "owo_harness_new_ticket".to_string(),
                description: "Create or open a ticket workspace headlessly via tools/macros/new-ticket.sh.".to_string(),
                input_schema: json!({
                    "$schema": DRAFT_2020_12_SCHEMA,
                    "type": "object",
                    "properties": {
                        "request": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 512,
                            "description": "Ticket description or existing ticket folder name."
                        },
                        "name": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 64,
                            "description": "Optional explicit ticket folder name."
                        },
                        "repos": {
                            "type": "array",
                            "items": { "type": "string", "minLength": 1, "maxLength": 64 },
                            "maxItems": 16,
                            "default": [],
                            "description": "Optional list of reference repo names to clone into context/."
                        },
                        "no_launch": {
                            "type": "boolean",
                            "default": true,
                            "description": "Create workspace and return its path without exec-ing the interactive agent."
                        },
                        "reason": {
                            "type": "string",
                            "maxLength": 256,
                            "description": "Optional rationale for Micro-Approval Card when prompt-user is active."
                        }
                    },
                    "required": ["request"],
                    "additionalProperties": false
                }),
                read_only: false,
                destructive: true,
            },
            ServiceToolDef {
                name: "owo_harness_new_chat".to_string(),
                description: "Create a chat workspace headlessly via tools/macros/new-chat.sh.".to_string(),
                input_schema: json!({
                    "$schema": DRAFT_2020_12_SCHEMA,
                    "type": "object",
                    "properties": {
                        "description": {
                            "type": "string",
                            "maxLength": 512,
                            "default": "",
                            "description": "Optional chat topic description."
                        },
                        "name": {
                            "type": "string",
                            "minLength": 1,
                            "maxLength": 64,
                            "description": "Optional explicit chat folder name."
                        },
                        "no_launch": {
                            "type": "boolean",
                            "default": true,
                            "description": "Create workspace and return its path without exec-ing the interactive agent."
                        },
                        "reason": {
                            "type": "string",
                            "maxLength": 256,
                            "description": "Optional rationale for Micro-Approval Card when prompt-user is active."
                        }
                    },
                    "additionalProperties": false
                }),
                read_only: false,
                destructive: true,
            },
        ]
    }

    /// Dispatches a tool call by either full wire name (`owo_harness_<action>`) or short `<action>`,
    /// deriving execution authorization from the local `mcp-policy.toml`.
    pub fn execute_tool(
        &self,
        name: &str,
        arguments: &Value,
    ) -> Result<ActionOutput, HarnessError> {
        self.authorize_and_dispatch(name, arguments, None, None)
    }

    /// Single authorization + dispatch gate shared by Control and the direct Rust API.
    pub fn authorize_and_dispatch(
        &self,
        name: &str,
        arguments: &Value,
        approval_token: Option<&str>,
        approvals_dir: Option<&Path>,
    ) -> Result<ActionOutput, HarnessError> {
        if contains_secret_payload(arguments) {
            return Err(HarnessError::secret_rejected(
                "refused secret path or credential payload under RULE-036",
            ));
        }
        let action = name.strip_prefix("owo_harness_").unwrap_or(name);
        let args_obj = expect_object_args(arguments).map_err(HarnessError::from)?;
        let spec = action_spec(action).ok_or_else(|| {
            HarnessError::method_not_found(format!("unknown owo_harness tool '{action}'"))
        })?;
        reject_extra_keys(args_obj, spec.allowed_keys).map_err(HarnessError::from)?;
        let is_privileged = is_privileged_action(action, args_obj).map_err(HarnessError::from)?;
        let policy = load_harness_mcp_policy(&self.config_dir);
        let effective = policy.effective_tier(action, is_privileged);
        match effective {
            McpPolicyTier::Off | McpPolicyTier::Deny => {
                return Err(HarnessError::policy_denied(format!(
                    "command 'harness.{action}' denied by mcp-policy.toml"
                )));
            }
            McpPolicyTier::ReadOnly if is_privileged => {
                return Err(HarnessError::policy_denied(format!(
                    "command 'harness.{action}' denied by read-only mcp-policy.toml"
                )));
            }
            McpPolicyTier::ReadOnly | McpPolicyTier::PromptUser | McpPolicyTier::Allow => {}
        }

        if effective == McpPolicyTier::PromptUser {
            let command = format!("{SERVICE_NAME}.{action}");
            let preview = approval_preview(action, args_obj, &self.config_dir)?;
            match approval_token {
                None => {
                    return Err(preview.into_required(
                        "Pillar 5 Micro-Approval Card required before privileged harness action",
                        mint_approval_id(),
                        command,
                    ));
                }
                Some(token) => {
                    if !owo_ctl::is_valid_approval_id(token) {
                        return Err(HarnessError::invalid_params(format!(
                            "invalid approval_token '{token}'"
                        )));
                    }
                    let Some(dir) = approvals_dir else {
                        return Err(preview.into_required(
                            "approval verification unavailable (approvals directory not configured)",
                            mint_approval_id(),
                            command,
                        ));
                    };
                    let binding = ApprovalBinding {
                        command: &command,
                        arguments,
                        target: &preview.target,
                        revision: &preview.revision,
                    };
                    verify_standalone_approval_token(dir, token, &binding).map_err(|reason| {
                        preview.into_required(&reason, token.to_string(), command.clone())
                    })?;
                }
            }
        }

        self.execute_tool_with_auth(name, arguments, true)
            .map_err(HarnessError::from)
    }

    /// Dispatches a tool call with explicit execution authorization (`true` when permitted by
    /// `McpPolicyTier::Allow` or a verified Pillar 5 `approval_token`; `false` stages a card).
    pub fn execute_tool_with_auth(
        &self,
        name: &str,
        arguments: &Value,
        authorized: bool,
    ) -> Result<ActionOutput, String> {
        let action = name.strip_prefix("owo_harness_").unwrap_or(name);
        let args_obj = expect_object_args(arguments)?;
        let spec =
            action_spec(action).ok_or_else(|| format!("unknown owo_harness tool '{action}'"))?;
        reject_extra_keys(args_obj, spec.allowed_keys)?;

        match action {
            "info" => self.tool_info(),
            "list_skills" => self.tool_list_skills(),
            "list_docs" => self.tool_list_docs(),
            "read_doc" => {
                let rel = args_obj
                    .get("path")
                    .and_then(Value::as_str)
                    .ok_or_else(|| "missing required string argument 'path'".to_string())?;
                self.tool_read_doc(rel)
            }
            "list_audits" => self.tool_list_audits(),
            "list_artifacts" => {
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
            "monitor_snapshot" => self.tool_monitor_snapshot(),
            "propose_config_edit" => self.tool_propose_config_edit(args_obj, authorized),
            "request_script_action" => self.tool_request_script_action(args_obj, authorized),
            "sync" => self.tool_sync(args_obj, authorized),
            "keep_awake" => self.tool_keep_awake(args_obj, authorized),
            "ticket" => self.tool_ticket(args_obj, authorized),
            "proof" => self.tool_proof(args_obj, authorized),
            "artifact" => self.tool_artifact(args_obj, authorized),
            "new_ticket" => self.tool_new_ticket(args_obj, authorized),
            "new_chat" => self.tool_new_chat(args_obj, authorized),
            other => Err(format!("unknown owo_harness tool '{other}'")),
        }
    }

    fn tool_info(&self) -> Result<ActionOutput, String> {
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
            "revision": current_config_revision(&self.config_dir).ok(),
        });
        json_ok(&payload)
    }

    fn tool_list_skills(&self) -> Result<ActionOutput, String> {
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

    fn tool_list_docs(&self) -> Result<ActionOutput, String> {
        let rules = list_dir_files(&self.owo_home, "harness/rules");
        let guides = list_dir_files(&self.owo_home, "harness/guides");
        let audits = list_dir_files(&self.owo_home, "audits");
        json_ok(&json!({
            "rules": rules,
            "guides": guides,
            "audits": audits,
        }))
    }

    fn tool_read_doc(&self, rel: &str) -> Result<ActionOutput, String> {
        let body = read_safe_doc(&self.owo_home, rel)?;
        json_ok(&json!({ "content": body }))
    }

    fn tool_list_audits(&self) -> Result<ActionOutput, String> {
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

    fn tool_list_artifacts(&self, limit: usize) -> Result<ActionOutput, String> {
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
        self.collect_monitor_snapshot_record().snapshot
    }

    /// Collects a snapshot record, capturing source health, timeout, and fallback reason.
    #[must_use]
    pub fn collect_monitor_snapshot_record(&self) -> MonitorSnapshotRecord {
        let now_epoch = self.clock.now_epoch_secs();
        let monitor_bin = self.resolve_monitor_bin();
        let bin_found = monitor_bin.is_some();
        if let Some(bin) = monitor_bin {
            let req = command_request(
                &bin,
                &["--snapshot".to_string()],
                &self.owo_home,
                &self.config_dir,
                MONITOR_SNAPSHOT_TIMEOUT,
            );
            match self.runner.run(&req) {
                Ok(output)
                    if output.ok
                        && output.stdout.len() <= MAX_DOC_BYTES
                        && serde_json::from_str::<Value>(&output.stdout).is_ok() =>
                {
                    if let Ok(parsed) = serde_json::from_str::<Value>(&output.stdout) {
                        return MonitorSnapshotRecord {
                            snapshot: parsed,
                            source_ok: true,
                            collected_at_epoch: now_epoch,
                            last_error: None,
                            fallback_reason: None,
                        };
                    }
                }
                Ok(output) => {
                    let reason = if !output.ok {
                        let stderr = output.stderr.trim();
                        if stderr.is_empty() {
                            format!("owo-monitor exited {:?}", output.exit_code)
                        } else {
                            stderr.to_string()
                        }
                    } else {
                        "owo-monitor returned invalid JSON".to_string()
                    };
                    return self.fallback_snapshot_record(now_epoch, bin_found, Some(reason));
                }
                Err(err) => {
                    return self.fallback_snapshot_record(
                        now_epoch,
                        bin_found,
                        Some(err.message().to_string()),
                    );
                }
            }
        }

        self.fallback_snapshot_record(
            now_epoch,
            bin_found,
            Some("owo-monitor binary not found".to_string()),
        )
    }

    fn fallback_snapshot_record(
        &self,
        now_epoch: u64,
        bin_found: bool,
        last_error: Option<String>,
    ) -> MonitorSnapshotRecord {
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
        let snapshot = json!({
            "source": "owo-harness-mcp-fallback",
            "monitor_binary_found": bin_found,
            "timestamp_epoch": now_epoch,
            "os": std::env::consts::OS,
            "arch": std::env::consts::ARCH,
            "agent_usage": usage,
        });
        MonitorSnapshotRecord {
            snapshot,
            source_ok: false,
            collected_at_epoch: now_epoch,
            last_error,
            fallback_reason: Some("owo-harness-mcp-fallback".to_string()),
        }
    }

    fn tool_monitor_snapshot(&self) -> Result<ActionOutput, String> {
        json_ok(&self.collect_monitor_snapshot())
    }

    fn tool_propose_config_edit(
        &self,
        args: &Map<String, Value>,
        authorized: bool,
    ) -> Result<ActionOutput, String> {
        let key = args
            .get("key")
            .and_then(Value::as_str)
            .ok_or_else(|| "missing required string argument 'key'".to_string())?;
        let value = args
            .get("value")
            .ok_or_else(|| "missing required argument 'value'".to_string())?;
        let reason =
            validate_optional_reason(args, "Agent proposed harness.toml configuration update")?;
        let expected_rev = parse_optional_expected_rev(args)?;

        if !ALLOWED_CONFIG_KEYS.contains(&key) {
            return Err(format!(
                "key '{key}' is not in the allowlisted non-secret harness.toml schema"
            ));
        }

        validate_config_edit_value(key, value)?;

        if authorized {
            let (target_file, new_rev) = update_harness_toml_atomic_checked(
                &self.config_dir,
                key,
                value,
                expected_rev.as_deref(),
            )
            .map_err(config_edit_error_message)?;
            return json_ok(&saved_config_payload(
                key,
                value,
                reason,
                &target_file,
                &new_rev,
            ));
        }

        let auto_exec = inspect_harness_toml(&self.config_dir).auto_execute_in_zone_b;
        let approval_id = next_approval_id("harness-cfg");
        let revision = current_config_revision(&self.config_dir)?;
        let card = json!({
            "id": approval_id,
            "service": SERVICE_NAME,
            "kind": "config_edit",
            "target_file": self.config_dir.join("harness.toml"),
            "key": key,
            "proposed_value": value,
            "reason": reason,
            "auto_execute_in_zone_b": auto_exec,
            "saved_on_disk": false,
            "applied_running": false,
            "reload_required": true,
            "cancelable": true,
            "persists_across_restart": true,
            "canonical_args": canonical_json(&Value::Object(args.clone())),
            "target": key,
            "target_revision": revision,
        });

        stage_prompt_user_reply(&approval_id, auto_exec, card)
    }

    fn tool_request_script_action(
        &self,
        args: &Map<String, Value>,
        authorized: bool,
    ) -> Result<ActionOutput, String> {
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
                    return Err(
                        "argument rejected by traversal/RULE-036 secret-path guard".to_string()
                    );
                }
                validated_args.push(s.to_string());
            }
        }

        let reason =
            validate_optional_reason(args, "Agent requested Zone A harness script execution")?;

        if authorized {
            let (program, argv) = self.resolve_script_action_command(action, &validated_args)?;
            let run = self.run_bounded_command(&program, &argv)?;
            return json_ok(&json!({
                "status": "executed",
                "executed": true,
                "action": action,
                "args": validated_args,
                "program": program,
                "ok": run.ok,
                "exit_code": run.exit_code,
                "stdout": run.stdout,
                "stderr": run.stderr,
                "reason": reason,
            }));
        }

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

    fn tool_sync(
        &self,
        args: &Map<String, Value>,
        authorized: bool,
    ) -> Result<ActionOutput, String> {
        let req = parse_sync_request(args)?;
        let reason =
            validate_optional_reason(args, "Agent requested mutating OwO Harness sync operation")?;
        let sync_bin = self.resolve_sync_bin();

        if req.is_read_only() || authorized {
            let Some(bin) = sync_bin else {
                return Err("libexec/owo-sync not found".to_string());
            };
            let cli_args = req.cli_args();
            let run = self.run_bounded_command(&bin, &cli_args)?;
            return json_ok(&json!({
                "status": "executed",
                "executed": true,
                "mode": req.mode.as_str(),
                "args": cli_args,
                "ok": run.ok,
                "exit_code": run.exit_code,
                "sync_bin": bin,
                "stdout": run.stdout,
                "stderr": run.stderr,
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

    fn tool_keep_awake(
        &self,
        args: &Map<String, Value>,
        authorized: bool,
    ) -> Result<ActionOutput, String> {
        let action = match args.get("action") {
            None => "status",
            Some(v) => v
                .as_str()
                .ok_or_else(|| "'action' must be a string".to_string())?,
        };
        if !matches!(action, "status" | "enable" | "disable") {
            return Err(format!(
                "invalid keep_awake action '{action}' (expected status, enable, or disable)"
            ));
        }
        let reason = validate_optional_reason(args, "Agent updated monitor.keep_awake")?;
        let expected_rev = parse_optional_expected_rev(args)?;
        let summary = inspect_harness_toml(&self.config_dir);
        let current_enabled = summary.keep_awake.unwrap_or(true);
        let skip_in_mux = summary.skip_keep_awake_in_mux.unwrap_or(true);

        if action == "status" {
            let state = effective_keep_awake_label(current_enabled, skip_in_mux);
            return json_ok(&json!({
                "action": "status",
                "keep_awake": state,
                "configured_enabled": current_enabled,
                "skip_keep_awake_in_mux": skip_in_mux,
            }));
        }

        let next_enabled = action == "enable";
        if authorized {
            // Re-read under the mutating path so a no-op cannot honor a stale expected_rev.
            let summary = inspect_harness_toml(&self.config_dir);
            let current_enabled = summary.keep_awake.unwrap_or(true);
            if let Some(expected) = expected_rev.as_deref() {
                let actual = current_config_revision(&self.config_dir)?;
                if expected != actual {
                    return Err(format!(
                        "CONFIG_CONFLICT: harness.toml conflict: expected hash {expected}, found {actual}"
                    ));
                }
            }
            if current_enabled == next_enabled {
                if let Some(expected) = expected_rev.as_deref() {
                    let actual = current_config_revision(&self.config_dir)?;
                    if expected != actual {
                        return Err(format!(
                            "CONFIG_CONFLICT: harness.toml conflict: expected hash {expected}, found {actual}"
                        ));
                    }
                }
                let latest = inspect_harness_toml(&self.config_dir);
                let latest_enabled = latest.keep_awake.unwrap_or(true);
                if latest_enabled == next_enabled {
                    let skip_in_mux = latest.skip_keep_awake_in_mux.unwrap_or(true);
                    let state = effective_keep_awake_label(latest_enabled, skip_in_mux);
                    return json_ok(&json!({
                        "status": "already_in_target_state",
                        "changed": false,
                        "configured_enabled": latest_enabled,
                        "keep_awake": state,
                        "skip_keep_awake_in_mux": skip_in_mux,
                        "saved_on_disk": false,
                        "action": action,
                        "reason": reason,
                    }));
                }
            }
            let (target_file, new_hash, (written_enabled, skip_in_mux)) =
                mutate_harness_toml_atomic(&self.config_dir, expected_rev.as_deref(), |cfg| {
                    let next = action == "enable";
                    Ok((
                        "monitor.keep_awake".to_string(),
                        Value::Bool(next),
                        (next, cfg.monitor.skip_keep_awake_in_mux),
                    ))
                })
                .map_err(config_edit_error_message)?;
            let state = effective_keep_awake_label(written_enabled, skip_in_mux);
            return json_ok(&json!({
                "status": "saved",
                "saved_on_disk": true,
                "applied_running": false,
                "reload_required": true,
                "applied_state": "restart_required",
                "changed": true,
                "action": action,
                "keep_awake": state,
                "configured_enabled": written_enabled,
                "skip_keep_awake_in_mux": skip_in_mux,
                "target_file": target_file,
                "revision": new_hash,
                "reason": reason,
            }));
        }

        let auto_exec = summary.auto_execute_in_zone_b;
        let approval_id = next_approval_id("harness-awake");
        let revision = current_config_revision(&self.config_dir)?;
        let card = json!({
            "id": approval_id,
            "service": SERVICE_NAME,
            "kind": "keep_awake_set",
            "action": action,
            "proposed_enabled": next_enabled,
            "reason": reason,
            "auto_execute_in_zone_b": auto_exec,
            "saved_on_disk": false,
            "applied_running": false,
            "reload_required": true,
            "cancelable": true,
            "persists_across_restart": true,
            "canonical_args": canonical_json(&Value::Object(args.clone())),
            "target": "monitor.keep_awake",
            "target_revision": revision,
        });
        stage_prompt_user_reply(&approval_id, auto_exec, card)
    }

    fn tool_ticket(
        &self,
        args: &Map<String, Value>,
        authorized: bool,
    ) -> Result<ActionOutput, String> {
        let subcommand = args
            .get("subcommand")
            .and_then(Value::as_str)
            .ok_or_else(|| "missing required string argument 'subcommand'".to_string())?;
        let reason = validate_optional_reason(args, "Agent invoked ticket.sh")?;

        let mut cli_args = Vec::new();
        cli_args.push(subcommand.to_string());

        let parse_pos_u64 = |key: &str| -> Result<Option<u64>, String> {
            match args.get(key) {
                None => Ok(None),
                Some(v) => {
                    let n = v
                        .as_u64()
                        .ok_or_else(|| format!("'{key}' must be a positive integer"))?;
                    if n == 0 {
                        return Err(format!("'{key}' must be >= 1"));
                    }
                    Ok(Some(n))
                }
            }
        };
        let parse_step = |key: &str| -> Result<Option<u64>, String> {
            match parse_pos_u64(key)? {
                None => Ok(None),
                Some(n) if (1..=13).contains(&n) => Ok(Some(n)),
                Some(_) => Err(format!("'{key}' must be between 1 and 13")),
            }
        };
        let parse_ttl = |key: &str| -> Result<Option<u64>, String> {
            match parse_pos_u64(key)? {
                None => Ok(None),
                Some(n) if (5..=480).contains(&n) => Ok(Some(n)),
                Some(_) => Err(format!("'{key}' must be between 5 and 480")),
            }
        };
        let parse_bool = |key: &str| -> Result<bool, String> {
            match args.get(key) {
                None => Ok(false),
                Some(v) => v
                    .as_bool()
                    .ok_or_else(|| format!("'{key}' must be a boolean")),
            }
        };
        let parse_actor_opt = |key: &str| -> Result<Option<String>, String> {
            match args.get(key) {
                None => Ok(None),
                Some(v) => {
                    let s = v
                        .as_str()
                        .ok_or_else(|| format!("'{key}' must be a string"))?;
                    validate_actor_id(key, s)?;
                    Ok(Some(s.to_string()))
                }
            }
        };
        let parse_cli_reason = || -> Result<Option<String>, String> {
            let raw = args.get("force_reason").or_else(|| args.get("reason"));
            match raw {
                None => Ok(None),
                Some(v) => {
                    let s = v
                        .as_str()
                        .ok_or_else(|| "'force_reason' must be a string".to_string())?;
                    validate_safe_text_arg("reason", s, 256)?;
                    Ok(Some(s.to_string()))
                }
            }
        };

        match subcommand {
            "survey" => {
                if parse_bool("include_others")? {
                    cli_args.push("--include-others".to_string());
                }
            }
            "claim" => {
                let issue = parse_pos_u64("issue")?
                    .ok_or_else(|| "'issue' is required for ticket claim".to_string())?;
                cli_args.push(issue.to_string());
                if let Some(ttl) = parse_ttl("ttl")? {
                    cli_args.push("--ttl".to_string());
                    cli_args.push(ttl.to_string());
                }
                if parse_bool("human")? {
                    cli_args.push("--human".to_string());
                }
                if let Some(actor) = parse_actor_opt("actor")? {
                    cli_args.push("--actor".to_string());
                    cli_args.push(actor);
                }
                if let Some(driver) = parse_actor_opt("driver")? {
                    cli_args.push("--driver".to_string());
                    cli_args.push(driver);
                }
                if parse_bool("force")? {
                    let why = parse_cli_reason()?.ok_or_else(|| {
                        "'force_reason' or 'reason' is required with 'force'".to_string()
                    })?;
                    cli_args.push("--force".to_string());
                    cli_args.push("--reason".to_string());
                    cli_args.push(why);
                }
                if parse_bool("adopt_existing")? {
                    cli_args.push("--adopt-existing".to_string());
                }
                if parse_bool("include_others")? {
                    cli_args.push("--include-others".to_string());
                }
            }
            "handoff" => {
                let issue = parse_pos_u64("issue")?
                    .ok_or_else(|| "'issue' is required for ticket handoff".to_string())?;
                let driver = parse_actor_opt("driver")?
                    .ok_or_else(|| "'driver' is required for ticket handoff".to_string())?;
                let to = parse_actor_opt("to")?
                    .ok_or_else(|| "'to' is required for ticket handoff".to_string())?;
                let why = parse_cli_reason()?.ok_or_else(|| {
                    "'force_reason' or 'reason' is required for ticket handoff".to_string()
                })?;
                cli_args.push(issue.to_string());
                cli_args.push("--driver".to_string());
                cli_args.push(driver);
                cli_args.push("--to".to_string());
                cli_args.push(to);
                cli_args.push("--reason".to_string());
                cli_args.push(why);
                if let Some(ttl) = parse_ttl("ttl")? {
                    cli_args.push("--ttl".to_string());
                    cli_args.push(ttl.to_string());
                }
            }
            "renew" => {
                let issue = parse_pos_u64("issue")?
                    .ok_or_else(|| "'issue' is required for ticket renew".to_string())?;
                cli_args.push(issue.to_string());
                if let Some(ttl) = parse_ttl("ttl")? {
                    cli_args.push("--ttl".to_string());
                    cli_args.push(ttl.to_string());
                }
                if let Some(actor) = parse_actor_opt("actor")? {
                    cli_args.push("--actor".to_string());
                    cli_args.push(actor);
                }
            }
            "release" => {
                let issue = parse_pos_u64("issue")?
                    .ok_or_else(|| "'issue' is required for ticket release".to_string())?;
                cli_args.push(issue.to_string());
                if let Some(actor) = parse_actor_opt("actor")? {
                    cli_args.push("--actor".to_string());
                    cli_args.push(actor);
                }
                if parse_bool("force")? {
                    let why = parse_cli_reason()?.ok_or_else(|| {
                        "'force_reason' or 'reason' is required with 'force'".to_string()
                    })?;
                    cli_args.push("--force".to_string());
                    cli_args.push("--reason".to_string());
                    cli_args.push(why);
                }
            }
            "verify" => {
                let issue = parse_pos_u64("issue")?
                    .ok_or_else(|| "'issue' is required for ticket verify".to_string())?;
                cli_args.push(issue.to_string());
                if let Some(actor) = parse_actor_opt("actor")? {
                    cli_args.push("--actor".to_string());
                    cli_args.push(actor);
                }
            }
            "who" => {
                if let Some(issue) = parse_pos_u64("issue")? {
                    cli_args.push(issue.to_string());
                }
                if parse_bool("gc")? {
                    cli_args.push("--gc".to_string());
                }
                if parse_bool("json")? {
                    cli_args.push("--json".to_string());
                }
            }
            "step" => {
                let issue = parse_pos_u64("issue")?
                    .ok_or_else(|| "'issue' is required for ticket step".to_string())?;
                let step = parse_step("step")?
                    .ok_or_else(|| "'step' is required for ticket step".to_string())?;
                cli_args.push(issue.to_string());
                cli_args.push(step.to_string());
                if let Some(actor) = parse_actor_opt("actor")? {
                    cli_args.push("--actor".to_string());
                    cli_args.push(actor);
                }
                if let Some(ttl) = parse_ttl("ttl")? {
                    cli_args.push("--ttl".to_string());
                    cli_args.push(ttl.to_string());
                }
            }
            "tick" => {
                let issue = parse_pos_u64("issue")?
                    .ok_or_else(|| "'issue' is required for ticket tick".to_string())?;
                let step = parse_step("step")?
                    .ok_or_else(|| "'step' is required for ticket tick".to_string())?;
                cli_args.push(issue.to_string());
                cli_args.push(step.to_string());
                if let Some(na) = args.get("na") {
                    let s = na
                        .as_str()
                        .ok_or_else(|| "'na' must be a string".to_string())?;
                    validate_safe_text_arg("na", s, 256)?;
                    cli_args.push("--na".to_string());
                    cli_args.push(s.to_string());
                }
                if let Some(log) = args.get("log") {
                    let s = log
                        .as_str()
                        .ok_or_else(|| "'log' must be a string".to_string())?;
                    validate_safe_text_arg("log", s, 512)?;
                    cli_args.push("--log".to_string());
                    cli_args.push(s.to_string());
                }
                if let Some(next) = parse_step("next")? {
                    cli_args.push("--next".to_string());
                    cli_args.push(next.to_string());
                }
                if let Some(actor) = parse_actor_opt("actor")? {
                    cli_args.push("--actor".to_string());
                    cli_args.push(actor);
                }
                if let Some(ttl) = parse_ttl("ttl")? {
                    cli_args.push("--ttl".to_string());
                    cli_args.push(ttl.to_string());
                }
            }
            "block" => {
                let issue = parse_pos_u64("issue")?
                    .ok_or_else(|| "'issue' is required for ticket block".to_string())?;
                let blocker = parse_pos_u64("blocker")?
                    .ok_or_else(|| "'blocker' is required for ticket block".to_string())?;
                cli_args.push(issue.to_string());
                cli_args.push(blocker.to_string());
                if let Some(actor) = parse_actor_opt("actor")? {
                    cli_args.push("--actor".to_string());
                    cli_args.push(actor);
                }
            }
            "needs-human" => {
                let issue = parse_pos_u64("issue")?
                    .ok_or_else(|| "'issue' is required for ticket needs-human".to_string())?;
                let msg = args
                    .get("message")
                    .and_then(Value::as_str)
                    .ok_or_else(|| "'message' is required for ticket needs-human".to_string())?;
                validate_safe_text_arg("message", msg, 512)?;
                cli_args.push(issue.to_string());
                cli_args.push(msg.to_string());
                if let Some(actor) = parse_actor_opt("actor")? {
                    cli_args.push("--actor".to_string());
                    cli_args.push(actor);
                }
            }
            "ensure-labels" => {}
            other => {
                return Err(format!("unknown ticket subcommand '{other}'"));
            }
        }

        if let Some(repo) = args.get("repo") {
            let s = repo
                .as_str()
                .ok_or_else(|| "'repo' must be a string".to_string())?;
            validate_repo_slug(s)?;
            cli_args.push("--repo".to_string());
            cli_args.push(s.to_string());
        }

        if authorized {
            let script = self
                .resolve_harness_tool("tools/ticket/ticket.sh")
                .ok_or_else(|| "tools/ticket/ticket.sh not found".to_string())?;
            let mut argv = vec![script.to_string_lossy().into_owned()];
            argv.extend(cli_args.iter().cloned());
            let run = self.run_bounded_command(Path::new("bash"), &argv)?;
            return json_ok(&json!({
                "status": "executed",
                "executed": true,
                "subcommand": subcommand,
                "args": cli_args,
                "ok": run.ok,
                "exit_code": run.exit_code,
                "stdout": run.stdout,
                "stderr": run.stderr,
            }));
        }

        let auto_exec = inspect_harness_toml(&self.config_dir).auto_execute_in_zone_b;
        let approval_id = next_approval_id("harness-ticket");
        let card = json!({
            "id": approval_id,
            "service": SERVICE_NAME,
            "kind": "zone_a_ticket_action",
            "subcommand": subcommand,
            "args": cli_args,
            "reason": reason,
            "auto_execute_in_zone_b": auto_exec,
            "executed": false,
        });
        stage_prompt_user_reply(&approval_id, auto_exec, card)
    }

    fn tool_proof(
        &self,
        args: &Map<String, Value>,
        authorized: bool,
    ) -> Result<ActionOutput, String> {
        let title = args
            .get("title")
            .and_then(Value::as_str)
            .ok_or_else(|| "missing required string argument 'title'".to_string())?;
        validate_safe_text_arg("title", title, 256)?;
        let reason = validate_optional_reason(args, "Agent generated HTML proof artifact")?;

        let mut cli_args = vec!["--title".to_string(), title.to_string()];

        if let Some(summary) = args.get("summary") {
            let s = summary
                .as_str()
                .ok_or_else(|| "'summary' must be a string".to_string())?;
            if s.len() > 2048 || s.contains('\0') {
                return Err("'summary' exceeds 2048-byte limit or contains NUL".to_string());
            }
            if s.contains("..") || is_secret_path(Path::new(s)) {
                return Err("RULE-036: refused traversal or secret path in 'summary'".to_string());
            }
            let summary_path = Path::new(s);
            if let Ok(meta) = fs::symlink_metadata(summary_path) {
                if meta.file_type().is_symlink() {
                    return Err("RULE-036: refused symlink path in 'summary'".to_string());
                }
                if let Ok(canon) = fs::canonicalize(summary_path)
                    && is_secret_path(&canon)
                {
                    return Err("RULE-036: refused secret path in 'summary'".to_string());
                }
            }
            cli_args.push("--summary".to_string());
            cli_args.push(s.to_string());
        }

        for (field, flag, is_attach) in [
            ("run", "--run", false),
            ("expect_fail", "--expect-fail", false),
            ("expect_fail_status", "--expect-fail-status", false),
            ("expect_match", "--expect-match", false),
            ("attach", "--attach", true),
        ] {
            if let Some(raw_arr) = args.get(field) {
                let arr = raw_arr
                    .as_array()
                    .ok_or_else(|| format!("'{field}' must be an array of strings"))?;
                if arr.len() > 16 {
                    return Err(format!("'{field}' exceeds maximum of 16 items"));
                }
                for item in arr {
                    let s = item
                        .as_str()
                        .ok_or_else(|| format!("every entry in '{field}' must be a string"))?;
                    validate_label_pair(field, s, is_attach)?;
                    cli_args.push(flag.to_string());
                    cli_args.push(s.to_string());
                }
            }
        }

        if let Some(raw_arr) = args.get("allow_zero_tests") {
            let arr = raw_arr
                .as_array()
                .ok_or_else(|| "'allow_zero_tests' must be an array of strings".to_string())?;
            if arr.len() > 16 {
                return Err("'allow_zero_tests' exceeds maximum of 16 items".to_string());
            }
            for item in arr {
                let s = item.as_str().ok_or_else(|| {
                    "every entry in 'allow_zero_tests' must be a string".to_string()
                })?;
                if s.is_empty() || s.len() > 128 || s.contains('\0') {
                    return Err("'allow_zero_tests' labels must be 1..=128 bytes".to_string());
                }
                cli_args.push("--allow-zero-tests".to_string());
                cli_args.push(s.to_string());
            }
        }

        if let Some(out) = args.get("out") {
            let s = out
                .as_str()
                .ok_or_else(|| "'out' must be a string".to_string())?;
            validate_safe_path_arg("out", s)?;
            cli_args.push("--out".to_string());
            cli_args.push(s.to_string());
        }

        let no_open = match args.get("no_open") {
            None => false,
            Some(v) => v
                .as_bool()
                .ok_or_else(|| "'no_open' must be a boolean".to_string())?,
        };
        if no_open {
            cli_args.push("--no-open".to_string());
        }

        if authorized {
            let script = self
                .resolve_harness_tool("tools/proof/proof.py")
                .ok_or_else(|| "tools/proof/proof.py not found".to_string())?;
            let mut argv = vec![script.to_string_lossy().into_owned()];
            argv.extend(cli_args.iter().cloned());
            let run = self.run_bounded_command(Path::new("python3"), &argv)?;
            return json_ok(&json!({
                "status": "executed",
                "executed": true,
                "args": cli_args,
                "ok": run.ok,
                "exit_code": run.exit_code,
                "stdout": run.stdout,
                "stderr": run.stderr,
            }));
        }

        let auto_exec = inspect_harness_toml(&self.config_dir).auto_execute_in_zone_b;
        let approval_id = next_approval_id("harness-proof");
        let card = json!({
            "id": approval_id,
            "service": SERVICE_NAME,
            "kind": "zone_a_proof_action",
            "args": cli_args,
            "reason": reason,
            "auto_execute_in_zone_b": auto_exec,
            "executed": false,
        });
        stage_prompt_user_reply(&approval_id, auto_exec, card)
    }

    fn tool_artifact(
        &self,
        args: &Map<String, Value>,
        authorized: bool,
    ) -> Result<ActionOutput, String> {
        let subcommand = match args.get("subcommand") {
            None => "list",
            Some(v) => v
                .as_str()
                .ok_or_else(|| "'subcommand' must be a string".to_string())?,
        };
        let reason = validate_optional_reason(args, "Agent invoked artifact.sh")?;

        let mut cli_args = Vec::new();
        match subcommand {
            "list" => cli_args.push("list".to_string()),
            "latest" => cli_args.push("latest".to_string()),
            "open" => {
                let title = args
                    .get("title")
                    .and_then(Value::as_str)
                    .ok_or_else(|| "'title' is required for artifact open".to_string())?;
                let target = args
                    .get("target")
                    .and_then(Value::as_str)
                    .ok_or_else(|| "'target' is required for artifact open".to_string())?;
                validate_safe_text_arg("title", title, 256)?;
                validate_safe_path_arg("target", target)?;
                cli_args.push("open".to_string());
                cli_args.push(title.to_string());
                cli_args.push(target.to_string());
            }
            "number" => {
                let n = args
                    .get("number")
                    .and_then(Value::as_u64)
                    .filter(|&v| v >= 1)
                    .ok_or_else(|| "'number' (>= 1) is required for artifact number".to_string())?;
                cli_args.push(n.to_string());
            }
            "pull" => {
                let host = args
                    .get("host")
                    .and_then(Value::as_str)
                    .ok_or_else(|| "'host' is required for artifact pull".to_string())?;
                validate_hostname(host)?;
                cli_args.push("pull".to_string());
                cli_args.push(host.to_string());
            }
            other => {
                return Err(format!("unknown artifact subcommand '{other}'"));
            }
        }

        let is_read_only = subcommand == "list";
        if is_read_only || authorized {
            let script = self
                .resolve_harness_tool("tools/artifact/artifact.sh")
                .ok_or_else(|| "tools/artifact/artifact.sh not found".to_string())?;
            let mut argv = vec![script.to_string_lossy().into_owned()];
            argv.extend(cli_args.iter().cloned());
            let run = self.run_bounded_command(Path::new("bash"), &argv)?;
            return json_ok(&json!({
                "status": "executed",
                "executed": true,
                "subcommand": subcommand,
                "args": cli_args,
                "ok": run.ok,
                "exit_code": run.exit_code,
                "stdout": run.stdout,
                "stderr": run.stderr,
            }));
        }

        let auto_exec = inspect_harness_toml(&self.config_dir).auto_execute_in_zone_b;
        let approval_id = next_approval_id("harness-artifact");
        let card = json!({
            "id": approval_id,
            "service": SERVICE_NAME,
            "kind": "zone_a_artifact_action",
            "subcommand": subcommand,
            "args": cli_args,
            "reason": reason,
            "auto_execute_in_zone_b": auto_exec,
            "executed": false,
        });
        stage_prompt_user_reply(&approval_id, auto_exec, card)
    }

    fn tool_new_ticket(
        &self,
        args: &Map<String, Value>,
        authorized: bool,
    ) -> Result<ActionOutput, String> {
        let request = args
            .get("request")
            .and_then(Value::as_str)
            .ok_or_else(|| "missing required string argument 'request'".to_string())?;
        validate_safe_text_arg("request", request, 512)?;
        let reason = validate_optional_reason(args, "Agent created ticket workspace")?;

        let mut cli_args = vec![
            "--yes".to_string(),
            "--request".to_string(),
            request.to_string(),
        ];
        if let Some(name) = args.get("name") {
            let s = name
                .as_str()
                .ok_or_else(|| "'name' must be a string".to_string())?;
            validate_safe_text_arg("name", s, 64)?;
            cli_args.push("--name".to_string());
            cli_args.push(s.to_string());
        }
        if let Some(repos) = args.get("repos") {
            let arr = repos
                .as_array()
                .ok_or_else(|| "'repos' must be an array of strings".to_string())?;
            if arr.len() > 16 {
                return Err("'repos' exceeds maximum of 16 items".to_string());
            }
            let mut joined = Vec::with_capacity(arr.len());
            for item in arr {
                let s = item
                    .as_str()
                    .ok_or_else(|| "every entry in 'repos' must be a string".to_string())?;
                validate_safe_text_arg("repos", s, 64)?;
                if s.contains('/') || s.contains("..") {
                    return Err("repo name must not contain path separators or '..'".to_string());
                }
                joined.push(s);
            }
            if !joined.is_empty() {
                cli_args.push("--repos".to_string());
                cli_args.push(joined.join(","));
            }
        }
        let no_launch = match args.get("no_launch") {
            None => true,
            Some(v) => v
                .as_bool()
                .ok_or_else(|| "'no_launch' must be a boolean".to_string())?,
        };
        if no_launch {
            cli_args.push("--no-launch".to_string());
        }

        if authorized {
            let script = self
                .resolve_harness_tool("tools/macros/new-ticket.sh")
                .ok_or_else(|| "tools/macros/new-ticket.sh not found".to_string())?;
            let mut argv = vec![script.to_string_lossy().into_owned()];
            argv.extend(cli_args.iter().cloned());
            let run = self.run_bounded_command(Path::new("bash"), &argv)?;
            return json_ok(&json!({
                "status": "executed",
                "executed": true,
                "args": cli_args,
                "ok": run.ok,
                "exit_code": run.exit_code,
                "stdout": run.stdout,
                "stderr": run.stderr,
            }));
        }

        let auto_exec = inspect_harness_toml(&self.config_dir).auto_execute_in_zone_b;
        let approval_id = next_approval_id("harness-new-ticket");
        let card = json!({
            "id": approval_id,
            "service": SERVICE_NAME,
            "kind": "zone_a_new_ticket",
            "args": cli_args,
            "reason": reason,
            "auto_execute_in_zone_b": auto_exec,
            "executed": false,
        });
        stage_prompt_user_reply(&approval_id, auto_exec, card)
    }

    fn tool_new_chat(
        &self,
        args: &Map<String, Value>,
        authorized: bool,
    ) -> Result<ActionOutput, String> {
        let description = match args.get("description") {
            None => "",
            Some(v) => v
                .as_str()
                .ok_or_else(|| "'description' must be a string".to_string())?,
        };
        if !description.is_empty() {
            validate_safe_text_arg("description", description, 512)?;
        }
        let reason = validate_optional_reason(args, "Agent created chat workspace")?;

        let mut cli_args = vec!["--yes".to_string()];
        if !description.is_empty() {
            cli_args.push("--description".to_string());
            cli_args.push(description.to_string());
        }
        if let Some(name) = args.get("name") {
            let s = name
                .as_str()
                .ok_or_else(|| "'name' must be a string".to_string())?;
            validate_safe_text_arg("name", s, 64)?;
            cli_args.push("--name".to_string());
            cli_args.push(s.to_string());
        }
        let no_launch = match args.get("no_launch") {
            None => true,
            Some(v) => v
                .as_bool()
                .ok_or_else(|| "'no_launch' must be a boolean".to_string())?,
        };
        if no_launch {
            cli_args.push("--no-launch".to_string());
        }

        if authorized {
            let script = self
                .resolve_harness_tool("tools/macros/new-chat.sh")
                .ok_or_else(|| "tools/macros/new-chat.sh not found".to_string())?;
            let mut argv = vec![script.to_string_lossy().into_owned()];
            argv.extend(cli_args.iter().cloned());
            let run = self.run_bounded_command(Path::new("bash"), &argv)?;
            return json_ok(&json!({
                "status": "executed",
                "executed": true,
                "args": cli_args,
                "ok": run.ok,
                "exit_code": run.exit_code,
                "stdout": run.stdout,
                "stderr": run.stderr,
            }));
        }

        let auto_exec = inspect_harness_toml(&self.config_dir).auto_execute_in_zone_b;
        let approval_id = next_approval_id("harness-new-chat");
        let card = json!({
            "id": approval_id,
            "service": SERVICE_NAME,
            "kind": "zone_a_new_chat",
            "args": cli_args,
            "reason": reason,
            "auto_execute_in_zone_b": auto_exec,
            "executed": false,
        });
        stage_prompt_user_reply(&approval_id, auto_exec, card)
    }

    fn resolve_script_action_command(
        &self,
        action: &str,
        validated_args: &[String],
    ) -> Result<(PathBuf, Vec<String>), String> {
        match action {
            "sync" => {
                let bin = self
                    .resolve_sync_bin()
                    .ok_or_else(|| "libexec/owo-sync not found".to_string())?;
                Ok((bin, validated_args.to_vec()))
            }
            "artifact_open" => {
                let script = self
                    .resolve_harness_tool("tools/artifact/artifact.sh")
                    .ok_or_else(|| "tools/artifact/artifact.sh not found".to_string())?;
                let mut argv = vec![script.to_string_lossy().into_owned(), "open".to_string()];
                argv.extend(validated_args.iter().cloned());
                Ok((PathBuf::from("bash"), argv))
            }
            "ticket_close" => {
                let script = self
                    .resolve_harness_tool("tools/ticket-close/ticket-close.sh")
                    .ok_or_else(|| "tools/ticket-close/ticket-close.sh not found".to_string())?;
                let mut argv = vec![script.to_string_lossy().into_owned()];
                argv.extend(validated_args.iter().cloned());
                Ok((PathBuf::from("bash"), argv))
            }
            "new_ticket" => {
                let script = self
                    .resolve_harness_tool("tools/macros/new-ticket.sh")
                    .ok_or_else(|| "tools/macros/new-ticket.sh not found".to_string())?;
                let mut argv = vec![script.to_string_lossy().into_owned()];
                if !validated_args
                    .iter()
                    .any(|a| a == "--yes" || a == "-y" || a == "--non-interactive")
                {
                    argv.push("--yes".to_string());
                }
                if !validated_args.iter().any(|a| a == "--no-launch") {
                    argv.push("--no-launch".to_string());
                }
                argv.extend(validated_args.iter().cloned());
                Ok((PathBuf::from("bash"), argv))
            }
            "new_chat" => {
                let script = self
                    .resolve_harness_tool("tools/macros/new-chat.sh")
                    .ok_or_else(|| "tools/macros/new-chat.sh not found".to_string())?;
                let mut argv = vec![script.to_string_lossy().into_owned()];
                if !validated_args
                    .iter()
                    .any(|a| a == "--yes" || a == "-y" || a == "--non-interactive")
                {
                    argv.push("--yes".to_string());
                }
                if !validated_args.iter().any(|a| a == "--no-launch") {
                    argv.push("--no-launch".to_string());
                }
                argv.extend(validated_args.iter().cloned());
                Ok((PathBuf::from("bash"), argv))
            }
            other => Err(format!(
                "action '{other}' is not in the allowlisted Zone A harness actions"
            )),
        }
    }

    fn resolve_harness_tool(&self, rel: &str) -> Option<PathBuf> {
        let under_home = self.owo_home.join("harness").join(rel);
        if under_home.is_file() {
            return Some(under_home);
        }
        if let Ok(exe) = std::env::current_exe() {
            for ancestor in exe.ancestors().skip(1).take(6) {
                let candidate = ancestor.join(rel);
                if candidate.is_file() {
                    return Some(candidate);
                }
            }
        }
        None
    }

    fn run_bounded_command(&self, program: &Path, argv: &[String]) -> Result<BoundedRun, String> {
        let req = command_request(
            program,
            argv,
            &self.owo_home,
            &self.config_dir,
            COMMAND_TIMEOUT,
        );
        let output: CommandOutput = self.runner.run(&req).map_err(|e| e.message().to_string())?;
        Ok(BoundedRun {
            ok: output.ok,
            exit_code: output.exit_code,
            stdout: output.stdout,
            stderr: output.stderr,
        })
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

struct BoundedRun {
    ok: bool,
    exit_code: Option<i32>,
    stdout: String,
    stderr: String,
}

fn effective_keep_awake_label(enabled: bool, skip_in_mux: bool) -> &'static str {
    if !enabled {
        return "Inactive";
    }
    let is_ssh = ["SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY"]
        .iter()
        .any(|k| std::env::var_os(k).is_some_and(|v| !v.is_empty()));
    let in_mux = std::env::var("TERM_PROGRAM").ok().as_deref() == Some("OwO-Mux");
    if skip_in_mux && !is_ssh && in_mux {
        return "Mux";
    }
    if cfg!(target_os = "macos") {
        "Native"
    } else {
        "Inactive"
    }
}

fn validate_config_edit_value(key: &str, value: &Value) -> Result<(), String> {
    use harness_core::config::{
        MAX_DISK_SCAN_INTERVAL_MINS, MAX_MARKER_LEN, MAX_PROJECT_MARKERS, MAX_REFRESH_INTERVAL_MS,
        MAX_SESSION_SCAN_INTERVAL_SECS, MIN_DISK_SCAN_INTERVAL_MINS, MIN_REFRESH_INTERVAL_MS,
        MIN_SESSION_SCAN_INTERVAL_SECS,
    };
    use harness_core::paths::MAX_CONFIG_PATH_LEN;

    if key == "monitor.project_markers" {
        let arr = value
            .as_array()
            .ok_or_else(|| "'monitor.project_markers' must be an array of strings".to_string())?;
        if arr.is_empty() || arr.len() > MAX_PROJECT_MARKERS {
            return Err(format!(
                "'monitor.project_markers' must contain between 1 and {MAX_PROJECT_MARKERS} items"
            ));
        }
        for item in arr {
            let s = item.as_str().ok_or_else(|| {
                "every entry in 'monitor.project_markers' must be a string".to_string()
            })?;
            if s.is_empty() || s.len() > MAX_MARKER_LEN {
                return Err(format!(
                    "each 'monitor.project_markers' entry must be 1..={MAX_MARKER_LEN} bytes"
                ));
            }
            if s == "."
                || s == ".."
                || s.contains('/')
                || s.contains('\\')
                || s.contains("..")
                || s.chars().any(|c| FORBIDDEN_ARG_CHARS.contains(&c))
            {
                return Err("invalid marker in 'monitor.project_markers'".to_string());
            }
            if s != ".git" && is_secret_path(Path::new(s)) {
                return Err(
                    "refusing secret-like marker in 'monitor.project_markers' (RULE-036)"
                        .to_string(),
                );
            }
        }
        return Ok(());
    }

    if !matches!(value, Value::Bool(_) | Value::Number(_) | Value::String(_)) {
        return Err(
            "'value' must be a non-null JSON scalar (boolean, number, or string)".to_string(),
        );
    }

    match key {
        "workspace.pull_only_harness"
        | "monitor.keep_awake"
        | "monitor.skip_keep_awake_in_mux"
        | "monitor.no_color"
        | "artifact.strict_csp" => {
            if !value.is_boolean() {
                return Err(format!("'{key}' must be a boolean"));
            }
        }
        "monitor.refresh_interval_ms" => {
            let n = value
                .as_u64()
                .ok_or_else(|| format!("'{key}' must be an integer"))?;
            if !(MIN_REFRESH_INTERVAL_MS..=MAX_REFRESH_INTERVAL_MS).contains(&n) {
                return Err(format!(
                    "'{key}' must be between {MIN_REFRESH_INTERVAL_MS} and {MAX_REFRESH_INTERVAL_MS}"
                ));
            }
        }
        "monitor.disk_scan_interval_mins" => {
            let n = value
                .as_u64()
                .ok_or_else(|| format!("'{key}' must be an integer"))?;
            if !(MIN_DISK_SCAN_INTERVAL_MINS..=MAX_DISK_SCAN_INTERVAL_MINS).contains(&n) {
                return Err(format!(
                    "'{key}' must be between {MIN_DISK_SCAN_INTERVAL_MINS} and {MAX_DISK_SCAN_INTERVAL_MINS}"
                ));
            }
        }
        "monitor.session_scan_interval_secs" => {
            let n = value
                .as_u64()
                .ok_or_else(|| format!("'{key}' must be an integer"))?;
            if !(MIN_SESSION_SCAN_INTERVAL_SECS..=MAX_SESSION_SCAN_INTERVAL_SECS).contains(&n) {
                return Err(format!(
                    "'{key}' must be between {MIN_SESSION_SCAN_INTERVAL_SECS} and {MAX_SESSION_SCAN_INTERVAL_SECS}"
                ));
            }
        }
        "artifact.dedup_window_secs" => {
            let n = value
                .as_u64()
                .ok_or_else(|| format!("'{key}' must be an integer"))?;
            if n > 300 {
                return Err(format!("'{key}' must be <= 300"));
            }
        }
        _ => {
            let s = value
                .as_str()
                .ok_or_else(|| format!("'{key}' must be a string"))?;
            if s.len() > MAX_CONFIG_PATH_LEN || s.chars().any(|c| matches!(c, '\0' | '\n' | '\r')) {
                return Err(format!(
                    "'{key}' exceeds length cap or contains control characters"
                ));
            }
            if key == "workspace.default_merge_level"
                && !matches!(s, "restrictive" | "branch-dominion" | "free-rein")
            {
                return Err(
                    "'workspace.default_merge_level' must be restrictive, branch-dominion, or free-rein"
                        .to_string(),
                );
            }
            if is_secret_path(Path::new(s)) {
                return Err(
                    "refusing secret-like path in harness.toml proposal (RULE-036)".to_string(),
                );
            }
        }
    }
    Ok(())
}

fn validate_safe_text_arg(field: &str, value: &str, max_len: usize) -> Result<(), String> {
    if value.is_empty() || value.len() > max_len {
        return Err(format!("'{field}' must be 1..={max_len} bytes"));
    }
    if value.chars().any(|c| FORBIDDEN_ARG_CHARS.contains(&c)) {
        return Err(format!(
            "'{field}' contains forbidden shell control characters"
        ));
    }
    if is_secret_path(Path::new(value)) {
        return Err(format!("'{field}' rejected by RULE-036 secret-path guard"));
    }
    Ok(())
}

fn validate_safe_path_arg(field: &str, value: &str) -> Result<(), String> {
    if value.is_empty() || value.len() > 512 {
        return Err(format!("'{field}' must be 1..=512 bytes"));
    }
    if value.chars().any(|c| FORBIDDEN_ARG_CHARS.contains(&c)) {
        return Err(format!(
            "'{field}' contains forbidden shell control characters"
        ));
    }
    if value.contains("..") {
        return Err(format!("'{field}' rejected by path traversal guard"));
    }
    let path = Path::new(value);
    if is_secret_path(path) {
        return Err(format!("'{field}' rejected by RULE-036 secret-path guard"));
    }
    if !value.starts_with("http://") && !value.starts_with("https://") {
        if let Ok(meta) = fs::symlink_metadata(path) {
            if meta.file_type().is_symlink() {
                return Err(format!(
                    "'{field}' rejected: symlink paths are forbidden under RULE-036"
                ));
            }
            if let Ok(canon) = fs::canonicalize(path)
                && is_secret_path(&canon)
            {
                return Err(format!("'{field}' rejected by RULE-036 secret-path guard"));
            }
        } else if let Some(parent) = path.parent()
            && !parent.as_os_str().is_empty()
            && let Ok(pmeta) = fs::symlink_metadata(parent)
        {
            if pmeta.file_type().is_symlink() {
                return Err(format!(
                    "'{field}' rejected: symlink parent directory is forbidden under RULE-036"
                ));
            }
            if let Ok(canon) = fs::canonicalize(parent)
                && is_secret_path(&canon)
            {
                return Err(format!("'{field}' rejected by RULE-036 secret-path guard"));
            }
        }
    }
    Ok(())
}

fn validate_repo_slug(slug: &str) -> Result<(), String> {
    if slug.len() < 3 || slug.len() > 128 || slug.contains("..") {
        return Err("invalid 'repo' slug (expected owner/repo)".to_string());
    }
    let Some((owner, repo)) = slug.split_once('/') else {
        return Err("invalid 'repo' slug (expected owner/repo)".to_string());
    };
    let valid_part = |p: &str| {
        !p.is_empty()
            && !p.contains('/')
            && p.bytes()
                .next()
                .is_some_and(|b| b.is_ascii_alphanumeric() || b == b'_')
            && p.bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
    };
    if !valid_part(owner) || !valid_part(repo) {
        return Err("invalid 'repo' slug (expected owner/repo)".to_string());
    }
    Ok(())
}

fn validate_actor_id(field: &str, actor: &str) -> Result<(), String> {
    if actor.is_empty() || actor.len() > 96 {
        return Err(format!("'{field}' must be 1..96 characters"));
    }
    let lower = actor.to_ascii_lowercase();
    if lower.starts_with('/')
        || lower.contains("..")
        || lower.contains("//")
        || lower.contains("users/")
        || lower.contains("home/")
        || lower.contains("volumes/")
    {
        return Err(format!("'{field}' contains forbidden path or traversal"));
    }
    let valid = lower
        .bytes()
        .next()
        .is_some_and(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
        && lower.bytes().all(|b| {
            b.is_ascii_lowercase()
                || b.is_ascii_digit()
                || matches!(b, b'.' | b'_' | b'@' | b'/' | b'-')
        });
    if !valid {
        return Err(format!(
            "'{field}' must match [a-z0-9._@/-] starting with alphanumeric"
        ));
    }
    Ok(())
}

fn validate_hostname(host: &str) -> Result<(), String> {
    if host.is_empty() || host.len() > 128 || host.starts_with('-') || host.contains("..") {
        return Err("invalid 'host' name".to_string());
    }
    if !host
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
    {
        return Err("invalid 'host' name".to_string());
    }
    Ok(())
}

fn validate_label_pair(field: &str, raw: &str, check_path: bool) -> Result<(), String> {
    if raw.len() > 512 || raw.chars().any(|c| matches!(c, '\0' | '\n' | '\r')) {
        return Err(format!(
            "'{field}' entry exceeds length cap or contains control characters"
        ));
    }
    let Some((label, rhs)) = raw.split_once('=') else {
        return Err(format!("'{field}' entry must be in 'LABEL=VALUE' format"));
    };
    if label.trim().is_empty() || rhs.trim().is_empty() {
        return Err(format!(
            "'{field}' entry must have non-empty label and value"
        ));
    }
    if check_path {
        validate_safe_path_arg(field, rhs.trim())?;
    } else if matches!(field, "expect_match" | "expect_fail_status") {
        // Regex and exit-code values are not filesystem paths.
    } else if rhs.contains("..") || is_secret_path(Path::new(rhs.trim())) {
        return Err(format!(
            "'{field}' entry rejected by traversal/RULE-036 guard"
        ));
    }
    Ok(())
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

fn json_ok(payload: &Value) -> Result<ActionOutput, String> {
    match payload {
        Value::Object(map) => Ok(map.clone()),
        _ => Err("tool response was not a JSON object".to_string()),
    }
}

fn stage_prompt_user_reply(
    approval_id: &str,
    auto_execute_in_zone_b: bool,
    card: Value,
) -> Result<ActionOutput, String> {
    let cancelable = card
        .get("cancelable")
        .and_then(Value::as_bool)
        .unwrap_or(true);
    let persists = card
        .get("persists_across_restart")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let payload = json!({
        "status": "prompt_user_required",
        "approval_id": approval_id,
        "ui_surface": "approve",
        "ui_command": "owo ui approve",
        "auto_execute_in_zone_b": auto_execute_in_zone_b,
        "cancelable": cancelable,
        "persists_across_restart": persists,
        "card": card,
    });
    json_ok(&payload)
}

struct ApprovalPreview {
    auto_execute_in_zone_b: bool,
    cancelable: bool,
    persists_across_restart: bool,
    canonical_args: String,
    target: String,
    revision: String,
}

impl ApprovalPreview {
    fn into_required(self, message: &str, approval_id: String, command: String) -> HarnessError {
        HarnessError::ApprovalRequired {
            message: message.to_string(),
            approval_id,
            command,
            auto_execute_in_zone_b: self.auto_execute_in_zone_b,
            preview: Box::new(crate::error::ApprovalRequiredPreview {
                cancelable: self.cancelable,
                persists_across_restart: self.persists_across_restart,
                canonical_args: self.canonical_args,
                target: self.target,
                revision: self.revision,
            }),
        }
    }
}

fn approval_target(action: &str, args: &Map<String, Value>) -> String {
    match action {
        "propose_config_edit" => args
            .get("key")
            .and_then(Value::as_str)
            .unwrap_or("harness.toml")
            .to_string(),
        "keep_awake" => "monitor.keep_awake".to_string(),
        "request_script_action" => args
            .get("action")
            .and_then(Value::as_str)
            .unwrap_or("request_script_action")
            .to_string(),
        "read_doc" => args
            .get("path")
            .and_then(Value::as_str)
            .unwrap_or("read_doc")
            .to_string(),
        "ticket" => args
            .get("subcommand")
            .and_then(Value::as_str)
            .unwrap_or("ticket")
            .to_string(),
        "sync" => "sync".to_string(),
        "proof" => args
            .get("title")
            .and_then(Value::as_str)
            .unwrap_or("proof")
            .to_string(),
        "artifact" => args
            .get("subcommand")
            .and_then(Value::as_str)
            .unwrap_or("artifact")
            .to_string(),
        other => other.to_string(),
    }
}

fn approval_preview(
    action: &str,
    args: &Map<String, Value>,
    config_dir: &Path,
) -> Result<ApprovalPreview, HarnessError> {
    let persists = matches!(action, "propose_config_edit" | "keep_awake");
    Ok(ApprovalPreview {
        auto_execute_in_zone_b: inspect_harness_toml(config_dir).auto_execute_in_zone_b,
        cancelable: true,
        persists_across_restart: persists,
        canonical_args: canonical_json(&Value::Object(args.clone())),
        target: approval_target(action, args),
        revision: current_config_revision(config_dir).map_err(HarnessError::from)?,
    })
}

fn parse_optional_expected_rev(args: &Map<String, Value>) -> Result<Option<String>, String> {
    match args.get("expected_rev") {
        None => Ok(None),
        Some(v) => {
            let s = v
                .as_str()
                .ok_or_else(|| "'expected_rev' must be a string".to_string())?;
            if s.len() != 64 || !s.bytes().all(|b| b.is_ascii_hexdigit()) {
                return Err(
                    "'expected_rev' must be a 64-character hex SHA-256 revision".to_string()
                );
            }
            Ok(Some(s.to_ascii_lowercase()))
        }
    }
}

fn config_edit_error_message(err: harness_core::config_edit::ConfigEditError) -> String {
    match err {
        harness_core::config_edit::ConfigEditError::Conflict { expected, actual } => {
            format!(
                "CONFIG_CONFLICT: harness.toml conflict: expected hash {expected}, found {actual}"
            )
        }
        other => other.to_string(),
    }
}

fn saved_config_payload(
    key: &str,
    value: &Value,
    reason: &str,
    target_file: &Path,
    revision: &str,
) -> Value {
    let mut payload = json!({
        "status": "saved",
        "saved_on_disk": true,
        "applied_running": false,
        "reload_required": true,
        "target_file": target_file,
        "key": key,
        "value": value,
        "reason": reason,
        "revision": revision,
    });
    if key.starts_with("monitor.")
        && let Some(obj) = payload.as_object_mut()
    {
        obj.insert(
            "applied_state".to_string(),
            Value::String("restart_required".to_string()),
        );
    }
    payload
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
/// 5. `$OWO_HOME/harness/target/release/owo-monitor` (or legacy `harness/tools/monitor/target/release/owo-monitor`)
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
    if let Some(bin) = explicit {
        return bin.is_file().then(|| bin.to_path_buf());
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
    if let Some(found) =
        find_homebrew_libexec("owo-monitor", &["owo", "owo-monitor"], homebrew_prefix)
    {
        return Some(found);
    }
    for rel in [
        "harness/target/release/owo-monitor",
        "harness/tools/monitor/target/release/owo-monitor",
    ] {
        let release_bin = owo_home.join(rel);
        if release_bin.is_file() {
            return Some(release_bin);
        }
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
    if let Some(bin) = explicit {
        return bin.is_file().then(|| bin.to_path_buf());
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
            let candidate = prefix
                .join("opt")
                .join(formula)
                .join("libexec")
                .join(binary);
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

/// Table-driven action metadata. Allowed keys are the single source for unknown-key rejection.
#[derive(Debug, Clone, Copy)]
pub struct ActionSpec {
    pub action: &'static str,
    pub allowed_keys: &'static [&'static str],
}

const ACTION_SPECS: &[ActionSpec] = &[
    ActionSpec {
        action: "info",
        allowed_keys: &[],
    },
    ActionSpec {
        action: "list_skills",
        allowed_keys: &[],
    },
    ActionSpec {
        action: "list_docs",
        allowed_keys: &[],
    },
    ActionSpec {
        action: "read_doc",
        allowed_keys: &["path"],
    },
    ActionSpec {
        action: "list_audits",
        allowed_keys: &[],
    },
    ActionSpec {
        action: "list_artifacts",
        allowed_keys: &["limit"],
    },
    ActionSpec {
        action: "monitor_snapshot",
        allowed_keys: &[],
    },
    ActionSpec {
        action: "propose_config_edit",
        allowed_keys: &["key", "value", "reason", "expected_rev"],
    },
    ActionSpec {
        action: "request_script_action",
        allowed_keys: &["action", "args", "reason"],
    },
    ActionSpec {
        action: "sync",
        allowed_keys: &[
            "doctor",
            "offline",
            "migrate",
            "bump",
            "uninstall",
            "dry_run",
            "auto_markdown",
            "accept_personal",
            "yes",
            "repo",
            "reason",
        ],
    },
    ActionSpec {
        action: "keep_awake",
        allowed_keys: &["action", "reason", "expected_rev"],
    },
    ActionSpec {
        action: "ticket",
        allowed_keys: &[
            "subcommand",
            "issue",
            "step",
            "blocker",
            "message",
            "na",
            "log",
            "next",
            "ttl",
            "human",
            "actor",
            "driver",
            "to",
            "force",
            "force_reason",
            "adopt_existing",
            "include_others",
            "gc",
            "json",
            "repo",
            "reason",
        ],
    },
    ActionSpec {
        action: "proof",
        allowed_keys: &[
            "title",
            "summary",
            "run",
            "expect_fail",
            "expect_fail_status",
            "expect_match",
            "allow_zero_tests",
            "attach",
            "out",
            "no_open",
            "reason",
        ],
    },
    ActionSpec {
        action: "artifact",
        allowed_keys: &["subcommand", "title", "target", "number", "host", "reason"],
    },
    ActionSpec {
        action: "new_ticket",
        allowed_keys: &["request", "name", "repos", "no_launch", "reason"],
    },
    ActionSpec {
        action: "new_chat",
        allowed_keys: &["description", "name", "no_launch", "reason"],
    },
];

pub(crate) fn action_spec(action: &str) -> Option<&'static ActionSpec> {
    ACTION_SPECS.iter().find(|spec| spec.action == action)
}

/// Returns the registered action specs (16 canonical harness actions).
#[must_use]
pub fn action_specs() -> &'static [ActionSpec] {
    ACTION_SPECS
}

fn mint_approval_id() -> String {
    let seq = NEXT_APPROVAL_SEQ.fetch_add(1, Ordering::Relaxed);
    let ts = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    format!("apr_{ts:012x}{seq:08x}")
}

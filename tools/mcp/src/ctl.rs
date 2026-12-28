//! Outbound `owod.sock` (`owo-ctl/v1`) client, `AbilityManifest` builder, inbound
//! request/notification dispatcher, and broker reconnect state machine.

use std::collections::{HashMap, VecDeque};
use std::io::{Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use owo_ctl::logging::{LogLevel, OwoLogger};
use owo_ctl::{
    AbilityManifest, BackoffConfig, CallerOrigin, ClientIdentity, CommandInvokeParams,
    CommandInvokeResult, CommandSpec, ConfigChangedParams, CtlClient, CtlError,
    DirWatcher, Envelope, ErrorCode, ErrorObject, EventEmitParams, EventSpec, EventSubscribeParams,
    FleetHealthEntry, FleetHealthStatus, HANDSHAKE_TIMEOUT_MS, HealthGetParams, HealthGetResult,
    HealthReportParams, HelloParams, HelloResult, HubDrainingParams, LastError, MAX_FRAME_BYTES,
    MIN_PROTOCOL_VERSION_STR, PING_INTERVAL_MS, PROTOCOL_NAME,
    PROTOCOL_VERSION, PROTOCOL_VERSION_STR, PeerAuthPolicy, PeerRole, PollInterest,
    ProtocolVersion, ReconnectMachine, RegisterParams, RegisterResult, RiskTier,
    ServiceHealthStatus, StatePublishParams, SubsystemHealth, SurfaceSpec, ThemePreset,
    ThemeSetParams, ThemeSetResult, UnsupportedVersionData, UpdateDrainParams, UpdateDrainResult,
    UpdatePrepareParams, UpdatePrepareResult, VerifiedPeer,
    resolve_socket_path, wait_ready,
};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

use crate::logging::emit_log;
use crate::runner::MonitorSnapshotRecord;
use crate::security::{
    HarnessTomlSummary, McpPolicyTier, OwoTomlSummary, contains_secret_payload, inspect_harness_toml,
    inspect_owo_toml,
};
use crate::state::{
    build_state_publish_params, count_pending_approvals, snapshot_from_monitor_json,
};
use crate::tools::{HarnessContext, SERVICE_NAME};

/// Capabilities advertised by `owo-harness` in `hello` and `register`.
const HARNESS_CAPABILITIES: &[&str] = &[
    "service.call",
    "command.invoke",
    "health.report",
    "state.publish",
    "config.changed",
    "theme.set",
    "update.prepare",
    "update.drain",
    "lifecycle",
];

/// The v2 broker validates the call and appends its destination before forwarding.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ForwardedCall {
    service_id: String,
    action: String,
    arguments: Map<String, Value>,
    timeout_ms: u64,
    call_stack: Vec<String>,
    deadline_unix_ms: u64,
    approval_token: Option<String>,
    idempotency_key: Option<String>,
    #[serde(rename = "target_host")]
    _target_host: Option<String>,
}

impl ForwardedCall {
    fn validate(&self) -> Result<(), CtlError> {
        if self.service_id != SERVICE_NAME
            || self.call_stack.last() != Some(&self.service_id)
            || self.timeout_ms == 0
        {
            return Err(CtlError::InvalidParams(
                "invalid Harness service route".into(),
            ));
        }
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|e| CtlError::Timeout(format!("cannot verify deadline: {e}")))?;
        if now.as_millis() >= u128::from(self.deadline_unix_ms) {
            return Err(CtlError::Timeout("Harness request deadline expired".into()));
        }
        Ok(())
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LifecycleCloseWindowsParams {
    surface: Option<String>,
    #[serde(rename = "all")]
    _all: Option<bool>,
}

impl LifecycleCloseWindowsParams {
    fn validate(&self) -> Result<(), CtlError> {
        if let Some(surface) = &self.surface
            && surface.trim().is_empty()
        {
            return Err(CtlError::InvalidParams(
                "lifecycle.close_windows surface must be non-empty".into(),
            ));
        }
        Ok(())
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct LifecycleQuitParams {
    reason: Option<String>,
    deadline_ms: Option<u64>,
}

impl LifecycleQuitParams {
    fn validate(&self) -> Result<(), CtlError> {
        if let Some(reason) = &self.reason
            && reason.trim().is_empty()
        {
            return Err(CtlError::InvalidParams(
                "lifecycle.quit reason must be non-empty".into(),
            ));
        }
        Ok(())
    }
}

/// Default interval between periodic `health.report` notifications to `owod`.
const DEFAULT_HEALTH_REPORT_INTERVAL: Duration = Duration::from_millis(PING_INTERVAL_MS);

/// Default interval between periodic `state.publish` notifications to `owod` `StateTable`.
const DEFAULT_STATE_PUBLISH_INTERVAL: Duration = Duration::from_secs(15);

/// Maximum Layer-0 idempotency cache entries retained in memory.
const MAX_IDEMPOTENCY_ENTRIES: usize = 256;

/// Layer-0 idempotency cache TTL in seconds.
const IDEMPOTENCY_TTL_SECS: u64 = 600;

/// Suggested retry delay when a mutating call is refused during drain.
const DRAIN_RETRY_AFTER_MS: u64 = 250;

#[derive(Clone)]
struct IdempotencyEntry {
    canonical_args: String,
    reply: Envelope,
    stored_at: Instant,
}

/// Terminal lifecycle status returned by [`run_hub_client_loop`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HubClientStatus {
    /// Shutdown requested, or no valid broker socket path could be resolved.
    Disconnected,
    /// Product was marked draining via `update.drain` before loop exit.
    Draining,
    /// Halted without reconnect spinning after an `owo-ctl` SemVer mismatch.
    UnsupportedVersion,
    /// Halted fail-closed after a security, peer-auth, permission, or policy violation (never falls back).
    SecurityHalted,
}

/// Configuration for the outbound `owod.sock` client loop.
#[derive(Debug, Clone)]
pub struct HubClientConfig {
    /// Explicit `owod.sock` path; when `None`, resolves via `owo_ctl::resolve_socket_path()` (`SPEC.md` §2.1).
    pub socket_path: Option<PathBuf>,
    /// Optional on-disk approvals directory (`approvals/apr_*.json`) for standalone token verification.
    pub approvals_dir: Option<PathBuf>,
    /// Peer authentication policy applied to the `owod.sock` connection.
    pub peer_policy: PeerAuthPolicy,
    /// Reconnect backoff configuration (defaults to `250 ms`..`10 s` jittered backoff).
    pub backoff: BackoffConfig,
    /// Deterministic PRNG seed for reconnect jitter.
    pub backoff_seed: u64,
    /// Periodic `health.report` emit interval.
    pub health_report_interval: Duration,
    /// Periodic `state.publish` emit interval for `owod` `StateTable`.
    pub state_publish_interval: Duration,
    /// Read poll interval so the loop notices shutdown flags promptly.
    pub io_timeout: Duration,
}

impl Default for HubClientConfig {
    fn default() -> Self {
        let seed = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos() as u64 ^ u64::from(std::process::id()))
            .unwrap_or_else(|_| u64::from(std::process::id()));
        Self {
            socket_path: None,
            approvals_dir: None,
            peer_policy: PeerAuthPolicy::default(),
            backoff: BackoffConfig::default(),
            backoff_seed: seed,
            health_report_interval: DEFAULT_HEALTH_REPORT_INTERVAL,
            state_publish_interval: DEFAULT_STATE_PUBLISH_INTERVAL,
            io_timeout: Duration::from_millis(HANDSHAKE_TIMEOUT_MS),
        }
    }
}

/// Returns `true` if `err` is a fail-closed security error that MUST halt (`SecurityHalted`)
/// and MUST NEVER trigger standalone fallback (`MIGRATION.md` §1.4).
#[must_use]
pub fn is_security_error(err: &CtlError) -> bool {
    match err {
        CtlError::SymlinkRefused(_)
        | CtlError::InsecurePermissions { .. }
        | CtlError::PeerAuth(_)
        | CtlError::PeerUidMismatch { .. }
        | CtlError::PtyAncestryDenied(_) => true,
        CtlError::Remote(obj) => matches!(
            obj.code,
            ErrorCode::Unauthorized
                | ErrorCode::PolicyDenied
                | ErrorCode::ApprovalRequired
                | ErrorCode::PtyAncestryDenied
                | ErrorCode::SecretRejected
        ),
        _ => false,
    }
}

/// Formats a client-vs-hub SemVer mismatch diagnostic when `err` is an `UnsupportedVersion` error.
#[must_use]
pub fn format_unsupported_version_diagnostic(err: &CtlError) -> Option<String> {
    match err {
        CtlError::UnsupportedVersion(data) => Some(format!(
            "owo-ctl protocol SemVer mismatch: client supports {} (min {}), hub advertised {} (min {}); upgrade via `{}`; halting owod reconnect loop",
            data.client_version,
            MIN_PROTOCOL_VERSION_STR,
            data.server_version,
            data.server_min_version,
            data.upgrade_cmd,
        )),
        CtlError::Remote(obj) if obj.code == ErrorCode::UnsupportedVersion => {
            let hub_ver = obj
                .data
                .as_ref()
                .and_then(|d| d.get("server_version"))
                .and_then(Value::as_str);
            let hub_min = obj
                .data
                .as_ref()
                .and_then(|d| d.get("server_min_version"))
                .and_then(Value::as_str);
            let hub_detail = match (hub_ver, hub_min) {
                (Some(v), Some(min)) => format!("hub advertised {v} (min {min}): {}", obj.message),
                (Some(v), None) => format!("hub advertised {v}: {}", obj.message),
                _ => obj.message.clone(),
            };
            Some(format!(
                "owo-ctl protocol SemVer mismatch: client supports {PROTOCOL_VERSION_STR} (min {MIN_PROTOCOL_VERSION_STR}), {hub_detail}; halting owod reconnect loop"
            ))
        }
        _ => None,
    }
}

/// Validates a `hello` response against the client's offered SemVer range, failing closed with
/// [`CtlError::UnsupportedVersion`] on major mismatch or floor/ceiling violation.
pub fn validate_negotiated_hello(
    hello: &HelloParams,
    res: &HelloResult,
) -> Result<ProtocolVersion, CtlError> {
    res.validate()?;
    let negotiated = res.negotiated_protocol_version;
    if negotiated.major != hello.protocol_version.major
        || negotiated < hello.min_protocol_version
        || negotiated > hello.protocol_version
    {
        return Err(CtlError::UnsupportedVersion(UnsupportedVersionData::new(
            res.server_protocol_version.to_string(),
            res.server_min_protocol_version.to_string(),
            hello.protocol_version.to_string(),
        )));
    }
    Ok(negotiated)
}

/// Builds the full `owo-ctl/v1` [`AbilityManifest`] for `service_id: "harness"`.
#[must_use]
pub fn build_ability_manifest() -> AbilityManifest {
    let commands = HarnessContext::tool_definitions()
        .into_iter()
        .map(|def| {
            let action = def
                .name
                .strip_prefix("owo_harness_")
                .unwrap_or(&def.name);
            let input_schema = json_object(def.input_schema);
            let output_schema = output_schema_for_action(action);
            let risk_tier = if def.read_only {
                RiskTier::ReadOnly
            } else {
                RiskTier::Privileged
            };
            let requires_approval = false;
            CommandSpec {
                name: format!("{SERVICE_NAME}.{action}"),
                description: def.description,
                input_schema,
                output_schema,
                risk_tier,
                requires_approval,
                async_job: false,
                idempotent: def.read_only || action == "keep_awake",
                deprecated: false,
                since_version: None,
            }
        })
        .collect();

    let events = vec![
        EventSpec {
            topic: "harness.config.reloaded".to_string(),
            description: "Metadata-only notification emitted when harness.toml or mcp-policy.toml is reloaded."
                .to_string(),
            payload_schema: Some(json_object(json!({
                "type": "object",
                "properties": {
                    "file": { "type": "string" },
                    "generation": { "type": "integer", "minimum": 0 }
                },
                "required": ["file", "generation"],
                "additionalProperties": false
            }))),
        },
        EventSpec {
            topic: "harness.health.changed".to_string(),
            description: "Metadata-only notification emitted when OwO Harness health transitions."
                .to_string(),
            payload_schema: Some(json_object(json!({
                "type": "object",
                "properties": {
                    "status": { "type": "string" }
                },
                "required": ["status"],
                "additionalProperties": false
            }))),
        },
    ];

    let surfaces = vec![SurfaceSpec {
        surface: SERVICE_NAME.to_string(),
        path: None,
        title: "OwO Harness".to_string(),
        description: "Inspect $OWO_HOME skills, rules, audits, artifacts, and monitor telemetry."
            .to_string(),
        route_params: Vec::new(),
    }];

    AbilityManifest {
        commands,
        events,
        surfaces,
    }
}

/// Builds the mandatory frame #1 `hello` request params (`role: "product"`, `service_id: "harness"`).
#[must_use]
pub fn build_hello_params(instance_id: impl Into<String>) -> HelloParams {
    HelloParams {
        protocol: PROTOCOL_NAME.to_string(),
        protocol_version: PROTOCOL_VERSION,
        min_protocol_version: owo_ctl::MIN_PROTOCOL_VERSION,
        spec_version: None,
        max_frame_bytes: MAX_FRAME_BYTES as u32,
        role: PeerRole::Product,
        client: ClientIdentity {
            service_id: Some(SERVICE_NAME.to_string()),
            version: env!("CARGO_PKG_VERSION").to_string(),
            pid: std::process::id(),
            instance_id: instance_id.into(),
        },
        capabilities: HARNESS_CAPABILITIES
            .iter()
            .map(|cap| (*cap).to_string())
            .collect(),
    }
}

/// Builds the `register` request params advertising the full `harness` [`AbilityManifest`].
#[must_use]
pub fn build_register_params() -> RegisterParams {
    RegisterParams {
        service_id: SERVICE_NAME.to_string(),
        version: env!("CARGO_PKG_VERSION").to_string(),
        pid: std::process::id(),
        direct_socket_path: None,
        capabilities: HARNESS_CAPABILITIES
            .iter()
            .map(|cap| (*cap).to_string())
            .collect(),
        abilities: build_ability_manifest(),
    }
}

/// Stateful `owo-ctl/v1` session handler for inbound hub requests and notifications.
pub struct HarnessCtlState {
    ctx: Arc<HarnessContext>,
    approvals_dir: Option<PathBuf>,
    logger: Option<Arc<OwoLogger>>,
    current_theme: Option<ThemePreset>,
    negotiated_protocol_semver: Option<String>,
    last_config: Option<(String, u64, String)>,
    cached_harness_toml: HarnessTomlSummary,
    cached_owo_toml: OwoTomlSummary,
    draining: bool,
    quit_requested: bool,
    hub_reconnect_after_ms: Option<u64>,
    publish_from_cache_only: bool,
    in_flight_ops: AtomicU64,
    state_seq: AtomicU64,
    last_published_seq: u64,
    idempotency: HashMap<(String, String), IdempotencyEntry>,
    idempotency_order: VecDeque<(String, String)>,
    idempotency_ttl: Duration,
}

impl std::fmt::Debug for HarnessCtlState {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("HarnessCtlState")
            .field("approvals_dir", &self.approvals_dir)
            .field("has_logger", &self.logger.is_some())
            .field("current_theme", &self.current_theme)
            .field("negotiated_protocol_semver", &self.negotiated_protocol_semver)
            .field("last_config", &self.last_config)
            .field("draining", &self.draining)
            .field("quit_requested", &self.quit_requested)
            .finish()
    }
}

impl HarnessCtlState {
    /// Creates a new `HarnessCtlState` backed by `ctx` and preloads fail-closed local config fallbacks.
    #[must_use]
    pub fn new(ctx: Arc<HarnessContext>, approvals_dir: Option<PathBuf>) -> Self {
        let cached_harness_toml = inspect_harness_toml(&ctx.config_dir);
        let cached_owo_toml = inspect_owo_toml(&ctx.config_dir);
        Self {
            ctx,
            approvals_dir,
            logger: None,
            current_theme: None,
            negotiated_protocol_semver: None,
            last_config: None,
            cached_harness_toml,
            cached_owo_toml,
            draining: false,
            quit_requested: false,
            hub_reconnect_after_ms: None,
            publish_from_cache_only: false,
            in_flight_ops: AtomicU64::new(0),
            state_seq: AtomicU64::new(0),
            last_published_seq: 0,
            idempotency: HashMap::new(),
            idempotency_order: VecDeque::new(),
            idempotency_ttl: Duration::from_secs(IDEMPOTENCY_TTL_SECS),
        }
    }

    /// Returns the last `state.publish` sequence assigned by [`Self::build_state_publish`].
    #[must_use]
    pub const fn last_published_seq(&self) -> u64 {
        self.last_published_seq
    }

    /// Overrides the Layer-0 idempotency TTL. Used by isolated tests.
    pub fn set_idempotency_ttl(&mut self, ttl: Duration) {
        self.idempotency_ttl = ttl;
    }

    /// Sets the in-flight mutation counter. Used by isolated readiness tests.
    pub fn set_in_flight_ops(&self, count: u64) {
        self.in_flight_ops.store(count, Ordering::SeqCst);
    }

    /// Hub-loop publishes must not collect snapshots on the socket thread.
    pub fn set_publish_from_cache_only(&mut self, enabled: bool) {
        self.publish_from_cache_only = enabled;
    }

    /// Attaches an explicit [`OwoLogger`] (e.g. for isolated tests) and applies the current
    /// `[logging]` level immediately.
    #[must_use]
    pub fn with_logger(mut self, logger: Arc<OwoLogger>) -> Self {
        logger.set_level(self.cached_owo_toml.effective_logging_level());
        self.logger = Some(logger);
        self
    }

    /// Returns the last theme preset received via `theme.set`, `theme.changed`, or `hello.snapshot`.
    #[must_use]
    pub const fn current_theme(&self) -> Option<ThemePreset> {
        self.current_theme
    }

    /// Returns the active theme preset: `owod` theme when connected, falling back to local `owo.toml`
    /// (or `ThemePreset::OwoBrass`) when the broker omits the theme.
    #[must_use]
    pub const fn effective_theme(&self) -> ThemePreset {
        match self.current_theme {
            Some(preset) => preset,
            None => self.cached_owo_toml.effective_theme(),
        }
    }

    /// Returns the latest fail-closed `harness.toml` summary (refreshed on `config.harness.changed`).
    #[must_use]
    pub const fn harness_config(&self) -> &HarnessTomlSummary {
        &self.cached_harness_toml
    }

    /// Returns the latest fail-closed `owo.toml` summary (used for offline fallback).
    #[must_use]
    pub const fn owo_config(&self) -> &OwoTomlSummary {
        &self.cached_owo_toml
    }

    /// Re-inspects local `~/.config/owo/harness.toml` and `~/.config/owo/owo.toml` fail-closed
    /// and updates the active [`OwoLogger`] level live.
    pub fn reload_local_configs(&mut self) {
        self.cached_harness_toml = inspect_harness_toml(&self.ctx.config_dir);
        self.cached_owo_toml = inspect_owo_toml(&self.ctx.config_dir);
        let next_level = self.cached_owo_toml.effective_logging_level();
        if let Some(ref logger) = self.logger {
            logger.set_level(next_level);
        }
        if let Some(global) = OwoLogger::global() {
            global.set_level(next_level);
        }
        let mut fields = Map::new();
        fields.insert("level".into(), Value::String(next_level.as_str().into()));
        fields.insert("owo_toml_valid".into(), Value::Bool(self.cached_owo_toml.valid));
        fields.insert(
            "harness_toml_valid".into(),
            Value::Bool(self.cached_harness_toml.valid),
        );
        emit_log(
            self.logger.as_deref(),
            LogLevel::Info,
            "harness::ctl",
            "config.reloaded",
            fields,
        );
    }

    /// Returns the last `(file, generation, blake3)` applied via `config.changed` / `config.harness.changed`.
    #[must_use]
    pub fn last_config(&self) -> Option<&(String, u64, String)> {
        self.last_config.as_ref()
    }

    /// Returns whether `update.drain` has marked this service as draining.
    #[must_use]
    pub const fn is_draining(&self) -> bool {
        self.draining
    }

    /// Returns whether `lifecycle.quit` has requested a clean daemon exit.
    #[must_use]
    pub const fn quit_requested(&self) -> bool {
        self.quit_requested
    }

    /// Consumes a pending `hub.draining` reconnect delay if received.
    pub fn take_hub_reconnect_after_ms(&mut self) -> Option<u64> {
        self.hub_reconnect_after_ms.take()
    }

    /// Returns the negotiated `owo-ctl` SemVer string recorded from the latest `hello` handshake.
    #[must_use]
    pub fn negotiated_protocol_semver(&self) -> Option<&str> {
        self.negotiated_protocol_semver.as_deref()
    }

    /// Applies initial snapshot state returned by `owod` in `hello`.
    pub fn apply_hello_snapshot(&mut self, hello: &HelloResult) {
        self.current_theme = hello.snapshot.theme_preset;
        self.negotiated_protocol_semver = Some(hello.negotiated_protocol_version.to_string());
    }

    /// Builds a `health.report` notification payload reflecting current `$OWO_HOME` & `harness.toml` state.
    #[must_use]
    pub fn build_health_report(&self) -> HealthReportParams {
        let toml_summary = inspect_harness_toml(&self.ctx.config_dir);
        let status = if self.draining {
            ServiceHealthStatus::Stopping
        } else if self.ctx.owo_home.is_dir() && toml_summary.valid {
            ServiceHealthStatus::Healthy
        } else {
            ServiceHealthStatus::Degraded
        };
        let toml_status = if toml_summary.valid {
            ServiceHealthStatus::Healthy
        } else {
            ServiceHealthStatus::Degraded
        };
        let home_status = if self.ctx.owo_home.is_dir() {
            ServiceHealthStatus::Healthy
        } else {
            ServiceHealthStatus::Degraded
        };

        let record = self.snapshot_record_for_publish();
        let now_epoch = self.ctx.now_epoch_secs();
        let monitor_failed = record.source_failed_or_stale(now_epoch);
        let monitor_status = if monitor_failed {
            ServiceHealthStatus::Degraded
        } else {
            ServiceHealthStatus::Healthy
        };
        let heartbeat_age_ms = Some(
            now_epoch
                .saturating_sub(record.collected_at_epoch)
                .saturating_mul(1000),
        );
        let overall = if self.draining {
            ServiceHealthStatus::Stopping
        } else if status == ServiceHealthStatus::Healthy && !monitor_failed {
            ServiceHealthStatus::Healthy
        } else {
            ServiceHealthStatus::Degraded
        };

        HealthReportParams {
            service_id: SERVICE_NAME.to_string(),
            status: overall,
            version: env!("CARGO_PKG_VERSION").to_string(),
            uptime_secs: self.ctx.started_at.elapsed().as_secs(),
            heartbeat_age_ms,
            ui_hang_count: None,
            subsystems: vec![
                SubsystemHealth {
                    name: "owo_home".to_string(),
                    status: home_status,
                    detail: None,
                },
                SubsystemHealth {
                    name: "harness_toml".to_string(),
                    status: toml_status,
                    detail: toml_summary.error,
                },
                SubsystemHealth {
                    name: "monitor_snapshot".to_string(),
                    status: monitor_status,
                    detail: record.last_error.clone(),
                },
            ],
            last_error: record.last_error.as_ref().map(|message| LastError {
                code: "MONITOR_SNAPSHOT".to_string(),
                message: message.clone(),
                at_unix_ms: record.collected_at_epoch.saturating_mul(1000),
            }),
        }
    }

    fn snapshot_record_for_publish(&self) -> MonitorSnapshotRecord {
        if let Some(record) = self.ctx.cached_snapshot_record() {
            return record;
        }
        if self.publish_from_cache_only {
            return MonitorSnapshotRecord {
                snapshot: serde_json::json!({
                    "source": "owo-harness-mcp-fallback",
                    "monitor_binary_found": false,
                }),
                source_ok: false,
                collected_at_epoch: 0,
                last_error: Some("monitor snapshot pending".to_string()),
                fallback_reason: Some("cache-empty".to_string()),
            };
        }
        // Direct unit-test callers may publish before the background worker starts.
        self.ctx.refresh_snapshot_cache()
    }

    /// Builds a validated, `RULE-036`-scanned `state.publish` payload for `owod`'s `StateTable`.
    pub fn build_state_publish(&mut self) -> Result<StatePublishParams, CtlError> {
        let now_epoch = self.ctx.now_epoch_secs();
        let toml_summary = inspect_harness_toml(&self.ctx.config_dir);
        let record = self.snapshot_record_for_publish();
        let degraded = !self.ctx.owo_home.is_dir()
            || !toml_summary.valid
            || record.source_failed_or_stale(now_epoch);
        let pending_approvals = self
            .approvals_dir
            .as_deref()
            .map_or(0, |dir| count_pending_approvals(dir, now_epoch));
        let snapshot =
            snapshot_from_monitor_json(&record.snapshot, degraded, pending_approvals, now_epoch);
        let seq = self.state_seq.fetch_add(1, Ordering::Relaxed).saturating_add(1);
        self.last_published_seq = seq;
        build_state_publish_params(&snapshot)
    }

    /// Dispatches a single inbound `owo-ctl/v1` [`Envelope`], returning an optional reply envelope.
    pub fn handle_envelope(&mut self, env: Envelope, peer: &VerifiedPeer) -> Option<Envelope> {
        match env {
            Envelope::Ping { ts_ms } => Some(Envelope::Pong { ts_ms }),
            Envelope::Pong { .. } | Envelope::ResOk { .. } | Envelope::ResErr { .. } => None,
            Envelope::Req { id, method, params } => {
                Some(self.handle_request(id, &method, params, peer))
            }
            Envelope::Notify { method, params, .. } => {
                self.handle_notify(&method, params);
                None
            }
            _ => None,
        }
    }

    fn handle_request(
        &mut self,
        id: u64,
        method: &str,
        params: Map<String, Value>,
        peer: &VerifiedPeer,
    ) -> Envelope {
        match method {
            "command.invoke" | "service.call" => self.handle_command_invoke(id, method, params, peer),
            "health.get" => self.handle_health_get(id, params),
            "theme.set" => self.handle_theme_set_req(id, params),
            "update.prepare" => self.handle_update_prepare(id, params),
            "update.drain" => self.handle_update_drain(id, params),
            "lifecycle.close_windows" => self.handle_lifecycle_close_windows(id, params),
            "lifecycle.quit" => self.handle_lifecycle_quit(id, params),
            other => Envelope::ResErr {
                id,
                error: ErrorObject::new(
                    ErrorCode::MethodNotFound,
                    format!("unsupported method '{other}'"),
                ),
            },
        }
    }

    fn apply_config_changed(&mut self, cfg: ConfigChangedParams) {
        if cfg.validate().is_err() {
            return;
        }
        let is_dup = self
            .last_config
            .as_ref()
            .is_some_and(|(f, _, h)| *f == cfg.file && *h == cfg.blake3);
        if !is_dup {
            self.last_config = Some((cfg.file, cfg.generation, cfg.blake3));
            self.reload_local_configs();
        }
    }

    fn handle_notify(&mut self, method: &str, params: Map<String, Value>) {
        match method {
            "config.changed" | "config.harness.changed" => {
                if let Ok(cfg) = serde_json::from_value::<ConfigChangedParams>(Value::Object(params))
                {
                    self.apply_config_changed(cfg);
                }
            }
            "theme.set" => {
                if let Ok(theme) = serde_json::from_value::<ThemeSetParams>(Value::Object(params))
                    && theme.validate().is_ok()
                {
                    self.current_theme = Some(theme.preset);
                }
            }
            "event.emit" => {
                if let Ok(ev) = serde_json::from_value::<EventEmitParams>(Value::Object(params))
                    && ev.validate().is_ok()
                {
                    match ev.topic.as_str() {
                        "config.harness.changed" | "config.changed" => {
                            if let Ok(cfg) = serde_json::from_value::<ConfigChangedParams>(
                                Value::Object(ev.payload),
                            ) {
                                self.apply_config_changed(cfg);
                            }
                        }
                        "theme.changed" | "theme.set" => {
                            let payload_val = Value::Object(ev.payload);
                            if let Ok(theme) =
                                serde_json::from_value::<ThemeSetParams>(payload_val.clone())
                                && theme.validate().is_ok()
                            {
                                self.current_theme = Some(theme.preset);
                            } else if let Ok(cfg) =
                                serde_json::from_value::<ConfigChangedParams>(payload_val)
                                && cfg.validate().is_ok()
                            {
                                self.reload_local_configs();
                                self.current_theme = self
                                    .cached_owo_toml
                                    .valid
                                    .then_some(self.cached_owo_toml.theme_preset)
                                    .flatten();
                            }
                        }
                        _ => {}
                    }
                }
            }
            "hub.draining" => {
                if let Ok(drain) = serde_json::from_value::<HubDrainingParams>(Value::Object(params))
                    && drain.validate().is_ok()
                {
                    self.hub_reconnect_after_ms = Some(drain.reconnect_after_ms);
                }
            }
            _ => {}
        }
    }

    fn handle_command_invoke(
        &mut self,
        id: u64,
        method: &str,
        params: Map<String, Value>,
        peer: &VerifiedPeer,
    ) -> Envelope {
        let started = Instant::now();
        // 1. Fail-closed PTY ancestry isolation (`LOCAL_PEERPID`).
        if peer.origin == CallerOrigin::PtyDescendant {
            let reply = Envelope::ResErr {
                id,
                error: ErrorObject::new(
                    ErrorCode::PtyAncestryDenied,
                    "PTY descendant processes are denied harness command.invoke",
                ),
            };
            self.audit_invoke(
                peer,
                "unknown",
                None,
                false,
                false,
                "unknown",
                "pty_denied",
                started,
            );
            return reply;
        }

        // Both wire formats use the same approval checks and tool handler.
        let (req, idempotency_key) = if method == "service.call" {
            let call = match parse_params(id, method, params, ForwardedCall::validate) {
                Ok(call) => call,
                Err(env) => {
                    self.audit_invoke(
                        peer, "unknown", None, false, false, "unknown", "invalid", started,
                    );
                    return env;
                }
            };
            let request = CommandInvokeParams {
                command: format!("{SERVICE_NAME}.{}", call.action),
                arguments: call.arguments,
                approval_token: call.approval_token,
                // The broker can clamp timeouts below the legacy 100 ms minimum.
                timeout_ms: None,
            };
            if let Err(err) = request.validate() {
                self.audit_invoke(
                    peer, "unknown", None, false, false, "unknown", "invalid", started,
                );
                return Envelope::ResErr { id, error: err.to_error_object() };
            }
            (request, call.idempotency_key)
        } else {
            match parse_params(id, method, params, CommandInvokeParams::validate) {
                Ok(p) => (p, None),
                Err(env) => {
                    self.audit_invoke(
                        peer, "unknown", None, false, false, "unknown", "invalid", started,
                    );
                    return env;
                }
            }
        };

        let Some(action) = req.command.strip_prefix("harness.") else {
            self.audit_invoke(
                peer, "unknown", None, false, false, "unknown", "unknown_command", started,
            );
            return Envelope::ResErr {
                id,
                error: ErrorObject::new(
                    ErrorCode::MethodNotFound,
                    format!("unknown command '{}' for service '{SERVICE_NAME}'", req.command),
                ),
            };
        };

        let args_val = Value::Object(req.arguments.clone());
        let preflight = match self.ctx.preflight_invoke(action, &args_val) {
            Ok(preflight) => preflight,
            Err(err) => {
                let reply = Envelope::ResErr {
                    id,
                    error: err.to_error_object(),
                };
                self.audit_invoke(
                    peer,
                    action,
                    idempotency_key.as_deref(),
                    false,
                    false,
                    "unknown",
                    "denied",
                    started,
                );
                return reply;
            }
        };

        if self.draining && preflight.is_privileged {
            let mut data = Map::new();
            data.insert("retry_after_ms".into(), Value::from(DRAIN_RETRY_AFTER_MS));
            data.insert("busy_reason".into(), Value::String("draining".into()));
            let reply = Envelope::ResErr {
                id,
                error: ErrorObject::new(
                    ErrorCode::Unavailable,
                    "harness is draining; mutating calls are refused",
                )
                .with_retryable(true)
                .with_data(data),
            };
            self.audit_invoke(
                peer,
                action,
                idempotency_key.as_deref(),
                true,
                false,
                policy_tier_label(preflight.policy_tier),
                "draining",
                started,
            );
            return reply;
        }

        if let Some(key) = idempotency_key.as_deref() {
            match self.lookup_idempotency(action, key, &args_val) {
                IdempotencyLookup::Hit(cached) => {
                    let reply = rewrite_reply_id(cached, id);
                    self.audit_invoke(
                        peer,
                        action,
                        Some(key),
                        preflight.is_privileged,
                        true,
                        policy_tier_label(preflight.policy_tier),
                        "replay",
                        started,
                    );
                    return reply;
                }
                IdempotencyLookup::Conflict => {
                    let reply = Envelope::ResErr {
                        id,
                        error: ErrorObject::new(
                            ErrorCode::Conflict,
                            "idempotency_key reused with different canonical arguments",
                        ),
                    };
                    self.audit_invoke(
                        peer,
                        action,
                        Some(key),
                        preflight.is_privileged,
                        false,
                        policy_tier_label(preflight.policy_tier),
                        "conflict",
                        started,
                    );
                    return reply;
                }
                IdempotencyLookup::Miss => {}
            }
        }

        self.in_flight_ops.fetch_add(1, Ordering::SeqCst);
        let dispatch = self.ctx.authorize_and_dispatch(
            action,
            &args_val,
            req.approval_token.as_deref(),
            self.approvals_dir.as_deref(),
        );
        self.in_flight_ops.fetch_sub(1, Ordering::SeqCst);

        let reply = match dispatch {
            Ok(output) => {
                if method == "service.call" {
                    Envelope::ResOk { id, result: output }
                } else {
                    let result = CommandInvokeResult {
                        command: req.command.clone(),
                        service_id: SERVICE_NAME.to_string(),
                        duration_ms: Some(started.elapsed().as_millis() as u64),
                        output,
                    };
                    serialize_res_ok(id, &result)
                }
            }
            Err(err) => Envelope::ResErr {
                id,
                error: err.to_error_object(),
            },
        };

        if matches!(reply, Envelope::ResOk { .. })
            && let Some(key) = idempotency_key.as_deref()
        {
            self.store_idempotency(action, key, &args_val, reply.clone());
        }

        let outcome = match &reply {
            Envelope::ResOk { .. } => "ok",
            Envelope::ResErr { .. } => "error",
            _ => "error",
        };
        self.audit_invoke(
            peer,
            action,
            idempotency_key.as_deref(),
            preflight.is_privileged,
            false,
            policy_tier_label(preflight.policy_tier),
            outcome,
            started,
        );
        reply
    }

    fn lookup_idempotency(
        &mut self,
        action: &str,
        key: &str,
        args: &Value,
    ) -> IdempotencyLookup {
        self.prune_idempotency();
        let cache_key = (action.to_string(), key.to_string());
        let Some(entry) = self.idempotency.get(&cache_key) else {
            return IdempotencyLookup::Miss;
        };
        if entry.canonical_args != crate::security::canonical_json(args) {
            return IdempotencyLookup::Conflict;
        }
        IdempotencyLookup::Hit(entry.reply.clone())
    }

    fn store_idempotency(&mut self, action: &str, key: &str, args: &Value, reply: Envelope) {
        self.prune_idempotency();
        let cache_key = (action.to_string(), key.to_string());
        if !self.idempotency.contains_key(&cache_key) {
            self.idempotency_order.push_back(cache_key.clone());
        }
        self.idempotency.insert(
            cache_key,
            IdempotencyEntry {
                canonical_args: crate::security::canonical_json(args),
                reply,
                stored_at: Instant::now(),
            },
        );
        while self.idempotency.len() > MAX_IDEMPOTENCY_ENTRIES {
            if let Some(oldest) = self.idempotency_order.pop_front() {
                self.idempotency.remove(&oldest);
            } else {
                break;
            }
        }
    }

    fn prune_idempotency(&mut self) {
        let ttl = self.idempotency_ttl;
        let now = Instant::now();
        self.idempotency.retain(|_, entry| now.duration_since(entry.stored_at) < ttl);
        self.idempotency_order
            .retain(|key| self.idempotency.contains_key(key));
    }

    #[allow(clippy::too_many_arguments)]
    fn audit_invoke(
        &self,
        peer: &VerifiedPeer,
        action: &str,
        idempotency_key: Option<&str>,
        privileged: bool,
        idempotent_replay: bool,
        policy_tier: &str,
        outcome: &str,
        started: Instant,
    ) {
        let mut fields = Map::new();
        fields.insert("action".into(), Value::String(action.to_string()));
        fields.insert("peer_pid".into(), Value::from(peer.pid));
        fields.insert("peer_uid".into(), Value::from(peer.euid));
        fields.insert(
            "caller_origin".into(),
            Value::String(format!("{:?}", peer.origin)),
        );
        fields.insert("policy_tier".into(), Value::String(policy_tier.to_string()));
        fields.insert("privileged".into(), Value::Bool(privileged));
        fields.insert(
            "has_idempotency_key".into(),
            Value::Bool(idempotency_key.is_some()),
        );
        fields.insert("idempotent_replay".into(), Value::Bool(idempotent_replay));
        fields.insert("outcome".into(), Value::String(outcome.to_string()));
        fields.insert(
            "duration_ms".into(),
            Value::from(started.elapsed().as_millis() as u64),
        );
        emit_log(
            self.logger.as_deref(),
            LogLevel::Info,
            "harness::ctl",
            "command.invoke",
            fields,
        );
    }

    fn handle_health_get(&self, id: u64, params: Map<String, Value>) -> Envelope {
        let req = match parse_params(id, "health.get", params, HealthGetParams::validate) {
            Ok(p) => p,
            Err(env) => return env,
        };

        let report = self.build_health_report();
        let fleet_status = match report.status {
            ServiceHealthStatus::Starting => FleetHealthStatus::Starting,
            ServiceHealthStatus::Healthy => FleetHealthStatus::Healthy,
            ServiceHealthStatus::Degraded => FleetHealthStatus::Degraded,
            ServiceHealthStatus::Error => FleetHealthStatus::Error,
            ServiceHealthStatus::Stopping => FleetHealthStatus::Stopping,
            _ => FleetHealthStatus::Degraded,
        };
        let services = if req.service_id.as_deref().is_none_or(|s| s == SERVICE_NAME) {
            vec![FleetHealthEntry {
                service_id: report.service_id,
                status: fleet_status,
                version: report.version,
                protocol_version: Some(PROTOCOL_VERSION.to_string()),
                negotiated_protocol_version: self.negotiated_protocol_semver.clone(),
                transport: None,
                protocol_compat: None,
                uptime_secs: report.uptime_secs,
                heartbeat_age_ms: report.heartbeat_age_ms,
                ui_hang_count: report.ui_hang_count,
                subsystems: report.subsystems,
                last_error: report.last_error,
            }]
        } else {
            Vec::new()
        };
        let result = HealthGetResult {
            daemon_status: report.status,
            daemon_uptime_secs: report.uptime_secs,
            daemon_version: None,
            daemon_protocol_version: None,
            daemon_min_protocol_version: None,
            services,
        };
        serialize_res_ok(id, &result)
    }

    fn handle_theme_set_req(&mut self, id: u64, params: Map<String, Value>) -> Envelope {
        let req = match parse_params(id, "theme.set", params, ThemeSetParams::validate) {
            Ok(p) => p,
            Err(env) => return env,
        };
        self.current_theme = Some(req.preset);
        let result = ThemeSetResult {
            preset: req.preset,
            generation: req.generation.unwrap_or(1).max(1),
            blake3: req.blake3,
            notified_services: vec![SERVICE_NAME.to_string()],
        };
        serialize_res_ok(id, &result)
    }

    fn handle_update_prepare(&self, id: u64, params: Map<String, Value>) -> Envelope {
        if let Err(env) = parse_params(id, "update.prepare", params, UpdatePrepareParams::validate)
        {
            return env;
        }
        let busy = self.in_flight_ops.load(Ordering::SeqCst) > 0;
        let result = UpdatePrepareResult {
            ready: !busy,
            busy_reason: busy.then(|| "in_flight_ops".to_string()),
            retry_after_ms: busy.then_some(DRAIN_RETRY_AFTER_MS),
        };
        serialize_res_ok(id, &result)
    }

    fn handle_update_drain(&mut self, id: u64, params: Map<String, Value>) -> Envelope {
        if let Err(env) = parse_params(id, "update.drain", params, UpdateDrainParams::validate) {
            return env;
        }
        let busy = self.in_flight_ops.load(Ordering::SeqCst) > 0;
        if !busy {
            self.draining = true;
        }
        let result = UpdateDrainResult {
            ready: !busy,
            flushed: Some(!busy),
            exiting: Some(false),
            busy_reason: busy.then(|| "in_flight_ops".to_string()),
        };
        serialize_res_ok(id, &result)
    }

    fn handle_lifecycle_close_windows(&self, id: u64, params: Map<String, Value>) -> Envelope {
        if let Err(env) = parse_params(
            id,
            "lifecycle.close_windows",
            params,
            LifecycleCloseWindowsParams::validate,
        ) {
            return env;
        }
        Envelope::ResOk {
            id,
            result: json_object(json!({ "closed_count": 0 })),
        }
    }

    fn handle_lifecycle_quit(&mut self, id: u64, params: Map<String, Value>) -> Envelope {
        let req = match parse_params(id, "lifecycle.quit", params, LifecycleQuitParams::validate) {
            Ok(p) => p,
            Err(env) => return env,
        };
        self.quit_requested = true;
        let mut fields = Map::new();
        if let Some(reason) = req.reason {
            fields.insert("reason".into(), Value::String(reason));
        }
        if let Some(deadline_ms) = req.deadline_ms {
            fields.insert("deadline_ms".into(), Value::from(deadline_ms));
        }
        emit_log(
            self.logger.as_deref(),
            LogLevel::Info,
            "harness::ctl",
            "lifecycle.quit",
            fields,
        );
        Envelope::ResOk {
            id,
            result: json_object(json!({ "accepted": true, "exiting": true })),
        }
    }
}

/// Completes `hello` + `register` over an already-connected [`CtlClient`].
pub fn perform_hello_and_register<S: Read + Write>(
    client: &mut CtlClient<S>,
    instance_id: impl Into<String>,
) -> Result<(HelloResult, RegisterResult), CtlError> {
    let hello_params = build_hello_params(instance_id);
    let hello_res = client.handshake(&hello_params)?;
    let _ = validate_negotiated_hello(&hello_params, &hello_res)?;

    let reg_params = build_register_params();
    reg_params.validate()?;
    let reg_val = serde_json::to_value(&reg_params)
        .map_err(|err| CtlError::InvalidFrame(format!("serialize register: {err}")))?;
    let Value::Object(reg_map) = reg_val else {
        return Err(CtlError::InvalidFrame(
            "register params did not serialize to object".into(),
        ));
    };
    let res_map = client.call("service.register", reg_map)?;
    let reg_res: RegisterResult = serde_json::from_value(Value::Object(res_map))
        .map_err(|err| CtlError::InvalidFrame(format!("invalid register result: {err}")))?;
    Ok((hello_res, reg_res))
}

fn encode_notify_params<T: Serialize>(
    method: &str,
    payload: &T,
    scan_secrets: bool,
) -> Result<(Option<u64>, Map<String, Value>), CtlError> {
    let val = serde_json::to_value(payload)
        .map_err(|err| CtlError::InvalidFrame(format!("serialize {method}: {err}")))?;
    if scan_secrets && contains_secret_payload(&val) {
        return Err(CtlError::Remote(ErrorObject::new(
            ErrorCode::SecretRejected,
            format!("refused {method} containing secret pattern (RULE-036)"),
        )));
    }
    let Value::Object(params) = val else {
        return Err(CtlError::InvalidFrame(format!(
            "{method} params did not serialize to object"
        )));
    };
    let ts_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .ok();
    Ok((ts_ms, params))
}

fn write_notify_frame<W: Write>(
    writer: &mut W,
    method: &str,
    ts_ms: Option<u64>,
    params: Map<String, Value>,
    max_frame_bytes: usize,
) -> Result<(), CtlError> {
    write_notify_frame_seq(writer, method, None, ts_ms, params, max_frame_bytes)
}

fn write_notify_frame_seq<W: Write>(
    writer: &mut W,
    method: &str,
    seq: Option<u64>,
    ts_ms: Option<u64>,
    params: Map<String, Value>,
    max_frame_bytes: usize,
) -> Result<(), CtlError> {
    owo_ctl::write_frame(
        writer,
        &Envelope::Notify {
            method: method.to_string(),
            seq,
            ts_ms,
            params,
        },
        max_frame_bytes,
    )
}

/// Sends one `health.report` notification over `client`.
pub fn send_health_report<S: Read + Write>(
    client: &mut CtlClient<S>,
    report: &HealthReportParams,
) -> Result<(), CtlError> {
    report.validate()?;
    let (ts_ms, params) = encode_notify_params("health.report", report, false)?;
    client.send_notify("health.report", None, ts_ms, params)
}

fn send_health_report_frame<W: Write>(
    writer: &mut W,
    report: &HealthReportParams,
    max_frame_bytes: usize,
) -> Result<(), CtlError> {
    report.validate()?;
    let (ts_ms, params) = encode_notify_params("health.report", report, false)?;
    write_notify_frame(writer, "health.report", ts_ms, params, max_frame_bytes)
}

/// Sends one `state.publish` notification over `client`.
pub fn send_state_publish<S: Read + Write>(
    client: &mut CtlClient<S>,
    state_params: &StatePublishParams,
    seq: u64,
) -> Result<(), CtlError> {
    state_params.validate()?;
    let (ts_ms, params) = encode_notify_params("state.publish", state_params, true)?;
    client.send_notify("state.publish", Some(seq), ts_ms, params)
}

fn send_state_publish_frame<W: Write>(
    writer: &mut W,
    state_params: &StatePublishParams,
    seq: u64,
    max_frame_bytes: usize,
) -> Result<(), CtlError> {
    state_params.validate()?;
    let (ts_ms, params) = encode_notify_params("state.publish", state_params, true)?;
    write_notify_frame_seq(
        writer,
        "state.publish",
        Some(seq),
        ts_ms,
        params,
        max_frame_bytes,
    )
}

/// Subscribes to `owod` `config.harness.changed` and `theme.changed` topics via `event.subscribe`.
/// Tolerates `MethodNotFound` for minimal hubs that only broadcast `config.changed` / `theme.set`.
pub fn subscribe_config_and_theme_events<S: Read + Write>(
    client: &mut CtlClient<S>,
) -> Result<(), CtlError> {
    let params = EventSubscribeParams {
        topics: vec![
            "config.harness.changed".to_string(),
            "theme.changed".to_string(),
        ],
    };
    params.validate()?;
    let val = serde_json::to_value(&params)
        .map_err(|err| CtlError::InvalidFrame(format!("serialize event.subscribe: {err}")))?;
    let Value::Object(map) = val else {
        return Err(CtlError::InvalidFrame(
            "event.subscribe params did not serialize to object".into(),
        ));
    };
    match client.call("event.subscribe", map) {
        Ok(_) => Ok(()),
        Err(CtlError::Remote(obj)) if obj.code == ErrorCode::MethodNotFound => Ok(()),
        Err(err) => Err(err),
    }
}

fn connect_and_register_session(
    sock_path: &Path,
    config: &HubClientConfig,
    instance_id: &str,
    reconnect: &mut ReconnectMachine,
) -> Result<(CtlClient<UnixStream>, HelloResult), CtlError> {
    reconnect.on_connect_start();
    let mut client =
        CtlClient::connect_with_policy(sock_path, config.io_timeout, &config.peer_policy)?;
    reconnect.on_transport_connected();
    let (hello_res, _reg_res) =
        perform_hello_and_register(&mut client, instance_id)?;
    if hello_res.capabilities.iter().any(|cap| cap == "event.subscribe") {
        subscribe_config_and_theme_events(&mut client)?;
    }
    Ok((client, hello_res))
}

/// Runs the outbound `owod.sock` (`owo-ctl/v1`) client loop until `shutdown` is set
/// or a fail-closed security error halts the loop into [`HubClientStatus::SecurityHalted`].
pub fn run_hub_client_loop(
    ctx: Arc<HarnessContext>,
    config: HubClientConfig,
    shutdown: Arc<AtomicBool>,
) -> HubClientStatus {
    let sock_path = match config.socket_path.clone() {
        Some(p) => p,
        None => match resolve_socket_path() {
            Ok(p) => p,
            Err(_) => return HubClientStatus::Disconnected,
        },
    };

    let mut reconnect = ReconnectMachine::new(config.backoff, config.backoff_seed);
    let mut watcher = sock_path.parent().and_then(|dir| DirWatcher::new(dir).ok());
    let worker_shutdown = Arc::clone(&shutdown);
    let worker_ctx = Arc::clone(&ctx);
    let worker_interval = config.state_publish_interval;
    let _worker = std::thread::spawn(move || {
        while !worker_shutdown.load(Ordering::Acquire) {
            let _ = worker_ctx.refresh_snapshot_cache();
            let slice = Duration::from_millis(50);
            let mut waited = Duration::ZERO;
            while waited < worker_interval && !worker_shutdown.load(Ordering::Acquire) {
                std::thread::sleep(slice);
                waited += slice;
            }
        }
    });
    let mut state = HarnessCtlState::new(ctx, config.approvals_dir.clone());
    state.set_publish_from_cache_only(true);
    let instance_id = format!("harness-{}", std::process::id());
    let poll_timeout = config.io_timeout.min(Duration::from_millis(250));
    let wait_started = Instant::now();
    while state.ctx.cached_snapshot_record().is_none()
        && wait_started.elapsed() < Duration::from_secs(6)
        && !shutdown.load(Ordering::Acquire)
    {
        std::thread::sleep(Duration::from_millis(10));
    }

    while !shutdown.load(Ordering::Acquire) {
        state.negotiated_protocol_semver = None;
        let (mut client, hello_res) =
            match connect_and_register_session(&sock_path, &config, &instance_id, &mut reconnect) {
                Ok(pair) => pair,
                Err(err) => {
                    if is_security_error(&err) {
                        return HubClientStatus::SecurityHalted;
                    }
                    if let Some(diag) = format_unsupported_version_diagnostic(&err) {
                        eprintln!("owo-harness-mcp: {diag}");
                        return HubClientStatus::UnsupportedVersion;
                    }
                    let _ = reconnect.on_failure();
                    if shutdown.load(Ordering::Acquire) {
                        break;
                    }
                    reconnect.wait_or_dir_event(watcher.as_mut());
                    continue;
                }
            };

        reconnect.on_handshake_complete();
        state.apply_hello_snapshot(&hello_res);
        if let Err(err) = send_health_report(&mut client, &state.build_health_report()) {
            if is_security_error(&err) {
                return HubClientStatus::SecurityHalted;
            }
            let _ = reconnect.on_failure();
            reconnect.wait_or_dir_event(watcher.as_mut());
            continue;
        }
        let initial_publish = state.build_state_publish().and_then(|params| {
            send_state_publish(&mut client, &params, state.last_published_seq())
        });
        if let Err(err) = initial_publish {
            if is_security_error(&err) {
                return HubClientStatus::SecurityHalted;
            }
            let _ = reconnect.on_failure();
            reconnect.wait_or_dir_event(watcher.as_mut());
            continue;
        }

        let mut last_health = Instant::now();
        let mut last_state_publish = Instant::now();
        let peer = client.peer().clone();
        let max_frame_bytes = client.max_frame_bytes();
        let mut stream = client.into_inner();
        let mut drained_by_hub = false;

        while !shutdown.load(Ordering::Acquire) {
            if last_health.elapsed() >= config.health_report_interval {
                if let Err(err) = send_health_report_frame(
                    &mut stream,
                    &state.build_health_report(),
                    max_frame_bytes,
                ) {
                    if is_security_error(&err) {
                        return HubClientStatus::SecurityHalted;
                    }
                    break;
                }
                last_health = Instant::now();
            }

            if last_state_publish.elapsed() >= config.state_publish_interval {
                let publish_res = state.build_state_publish().and_then(|params| {
                    send_state_publish_frame(
                        &mut stream,
                        &params,
                        state.last_published_seq(),
                        max_frame_bytes,
                    )
                });
                if let Err(err) = publish_res {
                    if is_security_error(&err) {
                        return HubClientStatus::SecurityHalted;
                    }
                    break;
                }
                last_state_publish = Instant::now();
            }

            let ready = match wait_ready(stream.as_raw_fd(), PollInterest::Readable, poll_timeout) {
                Ok(r) => r,
                Err(err) => {
                    if is_security_error(&err) {
                        return HubClientStatus::SecurityHalted;
                    }
                    if let Some(diag) = format_unsupported_version_diagnostic(&err) {
                        eprintln!("owo-harness-mcp: {diag}");
                        return HubClientStatus::UnsupportedVersion;
                    }
                    break;
                }
            };
            if !ready.readable && !ready.hangup {
                continue;
            }

            match owo_ctl::read_frame(&mut stream, max_frame_bytes) {
                Ok(Envelope::ResErr { ref error, .. })
                    if is_security_error(&CtlError::Remote(error.clone())) =>
                {
                    return HubClientStatus::SecurityHalted;
                }
                Ok(Envelope::ResErr { ref error, .. })
                    if error.code == ErrorCode::UnsupportedVersion =>
                {
                    if let Some(diag) =
                        format_unsupported_version_diagnostic(&CtlError::Remote(error.clone()))
                    {
                        eprintln!("owo-harness-mcp: {diag}");
                    }
                    return HubClientStatus::UnsupportedVersion;
                }
                Ok(env) => {
                    if let Some(reply) = state.handle_envelope(env, &peer)
                        && let Err(err) = owo_ctl::write_frame(&mut stream, &reply, max_frame_bytes)
                    {
                        if is_security_error(&err) {
                            return HubClientStatus::SecurityHalted;
                        }
                        if state.quit_requested() {
                            shutdown.store(true, Ordering::Release);
                        }
                        break;
                    }
                    if state.quit_requested() {
                        // ACK-before-exit: write_frame already flushed the reply onto owod.sock.
                        shutdown.store(true, Ordering::Release);
                        break;
                    }
                    if let Some(delay_ms) = state.take_hub_reconnect_after_ms() {
                        std::thread::sleep(Duration::from_millis(delay_ms));
                        drained_by_hub = true;
                        break;
                    }
                }
                Err(err) => {
                    if is_security_error(&err) {
                        return HubClientStatus::SecurityHalted;
                    }
                    if let Some(diag) = format_unsupported_version_diagnostic(&err) {
                        eprintln!("owo-harness-mcp: {diag}");
                        return HubClientStatus::UnsupportedVersion;
                    }
                    break;
                }
            }
        }

        if shutdown.load(Ordering::Acquire) {
            return if state.is_draining() {
                HubClientStatus::Draining
            } else {
                HubClientStatus::Disconnected
            };
        }
        if !drained_by_hub {
            let _ = reconnect.on_failure();
            reconnect.wait_or_dir_event(watcher.as_mut());
        }
    }

    HubClientStatus::Disconnected
}

fn parse_params<T: DeserializeOwned>(
    id: u64,
    method: &str,
    params: Map<String, Value>,
    validate: impl FnOnce(&T) -> Result<(), CtlError>,
) -> Result<T, Envelope> {
    let parsed: T = serde_json::from_value(Value::Object(params)).map_err(|err| {
        Envelope::ResErr {
            id,
            error: ErrorObject::new(
                ErrorCode::InvalidParams,
                format!("invalid {method} params: {err}"),
            ),
        }
    })?;
    validate(&parsed).map_err(|err| Envelope::ResErr {
        id,
        error: err.to_error_object(),
    })?;
    Ok(parsed)
}

enum IdempotencyLookup {
    Hit(Envelope),
    Conflict,
    Miss,
}

fn policy_tier_label(tier: McpPolicyTier) -> &'static str {
    match tier {
        McpPolicyTier::Allow => "allow",
        McpPolicyTier::PromptUser => "prompt-user",
        McpPolicyTier::ReadOnly => "read-only",
        McpPolicyTier::Deny => "deny",
        McpPolicyTier::Off => "off",
    }
}

fn rewrite_reply_id(reply: Envelope, id: u64) -> Envelope {
    match reply {
        Envelope::ResOk { result, .. } => Envelope::ResOk { id, result },
        Envelope::ResErr { error, .. } => Envelope::ResErr { id, error },
        other => other,
    }
}

fn serialize_res_ok<T: Serialize>(id: u64, payload: &T) -> Envelope {
    match serde_json::to_value(payload) {
        Ok(Value::Object(result)) => Envelope::ResOk { id, result },
        Ok(_) => Envelope::ResErr {
            id,
            error: ErrorObject::new(
                ErrorCode::InternalError,
                "serialized result was not a JSON object",
            ),
        },
        Err(err) => Envelope::ResErr {
            id,
            error: ErrorObject::new(
                ErrorCode::InternalError,
                format!("failed to serialize response: {err}"),
            ),
        },
    }
}

fn json_object(value: Value) -> Map<String, Value> {
    match value {
        Value::Object(map) => map,
        _ => Map::new(),
    }
}

fn output_schema_for_action(action: &str) -> Map<String, Value> {
    match action {
        "read_doc" => json_object(json!({
            "type": "object",
            "properties": {
                "content": { "type": "string" }
            },
            "required": ["content"],
            "additionalProperties": false
        })),
        "propose_config_edit" => json_object(json!({
            "type": "object",
            "properties": {
                "status": { "type": "string" },
                "saved_on_disk": { "type": "boolean" },
                "applied_running": { "type": "boolean" },
                "reload_required": { "type": "boolean" },
                "applied_state": { "type": "string" },
                "revision": { "type": "string" },
                "target_file": { "type": "string" },
                "key": { "type": "string" },
                "value": {},
                "approval_id": { "type": "string" },
                "ui_surface": { "type": "string" },
                "ui_command": { "type": "string" },
                "auto_execute_in_zone_b": { "type": "boolean" },
                "card": { "type": "object" }
            },
            "required": ["status"],
            "additionalProperties": true
        })),
        "sync" => json_object(json!({
            "type": "object",
            "properties": {
                "status": { "type": "string" },
                "approval_id": { "type": "string" },
                "ui_surface": { "type": "string" },
                "ui_command": { "type": "string" },
                "auto_execute_in_zone_b": { "type": "boolean" },
                "card": { "type": "object" },
                "mode": { "type": "string" },
                "ok": { "type": "boolean" },
                "exit_code": { "type": ["integer", "null"] },
                "sync_bin": { "type": "string" },
                "stdout": { "type": "string" },
                "stderr": { "type": "string" }
            },
            "additionalProperties": true
        })),
        _ => json_object(json!({
            "type": "object",
            "additionalProperties": true
        })),
    }
}

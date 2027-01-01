//! End-to-end tests for `owo-ctl/v1` (`owod.sock`) adoption in `owo-harness-mcp`:
//! 1. `hello` + `register` AbilityManifest conformance to `hello.schema.json`
//! 2. `command.invoke` routing, fail-closed `mcp-policy.toml`, `RULE-036` secret rejection,
//!    `LOCAL_PEERPID` PTY ancestry denial, and Pillar 5 `prompt-user` `approval_token` gate
//! 3. `health.get` / `health.report`, `config.changed`, `theme.set`, `update.prepare`,
//!    `update.drain`, and `hub.draining` over a real `0600` `AF_UNIX` mock `owod.sock`
//! 4. Broker reconnect, lifecycle shutdown and fail-closed security behavior

use std::error::Error;
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use owo_ctl::{
    BackoffConfig, CallerOrigin, CtlClient, CtlError, CtlServerSession, CtlUnixListener, Envelope,
    ErrorCode, ErrorObject, HealthGetResult, HealthReportParams, HelloResult, HelloSnapshot,
    HubDrainingReason, HubHandoffMode, MIN_PROTOCOL_VERSION, PROTOCOL_NAME, PROTOCOL_VERSION,
    PROTOCOL_VERSION_STR, PeerRole, ProtocolVersion, RegisterParams, RegisterResult, RiskTier,
    ServerConfig, ServiceHealthStatus, StatePublishParams, SummaryState, ThemePreset,
    ThemeSetResult, UnsupportedVersionData, UpdateDrainResult, UpdatePrepareResult, VerifiedPeer,
    is_valid_approval_id, read_frame, write_frame,
};
use owo_harness_mcp::ctl::{
    HarnessCtlState, HubClientConfig, HubClientStatus, build_ability_manifest, build_hello_params,
    build_register_params, format_unsupported_version_diagnostic, is_security_error,
    perform_hello_and_register, run_hub_client_loop, send_health_report,
    validate_negotiated_hello,
};
use owo_harness_mcp::error::HarnessError;
use owo_harness_mcp::runner::{CommandOutput, CommandRequest, CommandRunner};
use owo_harness_mcp::security::{
    McpPolicyTier, load_harness_mcp_policy,
};
use owo_harness_mcp::state::STATE_KEY_SUMMARY;
use owo_harness_mcp::tools::{HarnessContext, resolve_monitor_bin_with, resolve_sync_bin_with};
use serde_json::{Map, Value, json};

static NEXT_CTL_TMP_ID: AtomicU64 = AtomicU64::new(1);

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(label: &str) -> Result<Self, Box<dyn Error>> {
        let base = std::env::var_os("OWO_TEST_TMP")
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);
        let id = NEXT_CTL_TMP_ID.fetch_add(1, Ordering::Relaxed);
        let pid = std::process::id();
        let path = base.join(format!("oc-{label}-{pid}-{id}"));
        fs::create_dir_all(&path)?;
        Ok(Self { path })
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

fn setup_harness_fixture(
    root: &Path,
    policy_toml: Option<&str>,
) -> Result<(PathBuf, PathBuf, PathBuf), Box<dyn Error>> {
    let owo_home = root.join("owo_home");
    let config_dir = root.join("config");
    let approvals_dir = root.join("approvals");

    fs::create_dir_all(owo_home.join("harness/rules"))?;
    fs::create_dir_all(owo_home.join("harness/skills/ticket-runbook"))?;
    fs::create_dir_all(owo_home.join("harness/libexec"))?;
    fs::create_dir_all(owo_home.join("audits"))?;
    fs::create_dir_all(owo_home.join("artifacts"))?;
    fs::create_dir_all(owo_home.join("cache"))?;
    fs::create_dir_all(owo_home.join("credentials"))?;
    fs::create_dir_all(&config_dir)?;
    fs::create_dir_all(&approvals_dir)?;
    fs::set_permissions(&config_dir, fs::Permissions::from_mode(0o700))?;
    fs::set_permissions(&approvals_dir, fs::Permissions::from_mode(0o700))?;

    fs::write(owo_home.join("harness/rules/AGENTS.md"), "# Master\nRULE-036\n")?;
    let fake_sync = owo_home.join("harness/libexec/owo-sync");
    fs::write(&fake_sync, "#!/bin/sh\necho \"fake-sync $*\"\nexit 0\n")?;
    fs::set_permissions(&fake_sync, fs::Permissions::from_mode(0o700))?;
    let fake_monitor = owo_home.join("harness/tools/monitor/target/release/owo-monitor");
    fs::create_dir_all(fake_monitor.parent().ok_or("missing monitor parent")?)?;
    fs::write(
        &fake_monitor,
        "#!/bin/sh\necho '{\"source\":\"owo-monitor\",\"cpu\":{\"global_pct\":1.0},\"active_sessions\":[]}'\n",
    )?;
    fs::set_permissions(&fake_monitor, fs::Permissions::from_mode(0o700))?;
    fs::write(owo_home.join("credentials/README.md"), "SECRET\n")?;

    let toml_path = config_dir.join("harness.toml");
    fs::write(
        &toml_path,
        "schema_version = 1\n[workspace]\nauto_execute_in_zone_b = false\n",
    )?;
    fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o600))?;

    if let Some(policy) = policy_toml {
        let policy_path = config_dir.join("mcp-policy.toml");
        fs::write(&policy_path, policy)?;
        fs::set_permissions(&policy_path, fs::Permissions::from_mode(0o600))?;
    }

    Ok((owo_home, config_dir, approvals_dir))
}

fn write_bound_approval(
    approvals_dir: &Path,
    config_dir: &Path,
    token: &str,
    command: &str,
    arguments: Value,
    target: &str,
) -> Result<(), Box<dyn Error>> {
    let revision = owo_harness_mcp::security::current_config_revision(config_dir)?;
    let path = approvals_dir.join(format!("{token}.json"));
    let now_ms = SystemTime::now().duration_since(UNIX_EPOCH)?.as_millis() as u64;
    fs::write(
        &path,
        serde_json::to_string(&json!({
            "approved": true,
            "service_id": "harness",
            "command": command,
            "arguments": arguments,
            "target": target,
            "revision": revision,
            "expires_at_unix_ms": now_ms + 60_000
        }))?,
    )?;
    fs::set_permissions(&path, fs::Permissions::from_mode(0o600))?;
    Ok(())
}

fn mock_peer(origin: CallerOrigin) -> VerifiedPeer {
    VerifiedPeer {
        euid: 501,
        egid: 20,
        pid: std::process::id() as i32,
        pidversion: 1,
        audit_token: [1, 501, 20, 501, 20, std::process::id(), 1, 1],
        code_signing: None,
        origin,
    }
}

fn json_map(v: Value) -> Map<String, Value> {
    match v {
        Value::Object(m) => m,
        _ => Map::new(),
    }
}

/// Boundary adapter: bind a disposable mock `owod` hub under the test temp directory.
/// Never binds the user's live session socket.
fn bind_mock_owod_hub(sock_path: &Path) -> Result<CtlUnixListener, Box<dyn Error>> {
    let tmp = std::env::temp_dir();
    let owo_test_tmp = std::env::var_os("OWO_TEST_TMP").map(PathBuf::from);
    let under_test_tmp = sock_path.starts_with(&tmp)
        || owo_test_tmp
            .as_ref()
            .is_some_and(|base| sock_path.starts_with(base));
    if !under_test_tmp {
        return Err(format!(
            "mock hub socket must live under the test temp dir, got {}",
            sock_path.display()
        )
        .into());
    }
    if let Some(parent) = sock_path.parent() {
        fs::create_dir_all(parent)?;
        fs::set_permissions(parent, fs::Permissions::from_mode(0o700))?;
    }
    CtlUnixListener::bind(sock_path).map_err(|err| err.into())
}

#[test]
fn hello_and_register_conform_to_hello_schema_and_ability_manifest() -> Result<(), Box<dyn Error>> {
    // Verify the synced schema file exists in .owo-spec/
    let schema_path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../.owo-spec/protocols/owo-ctl/v1/schemas/hello.schema.json");
    let schema_raw = fs::read_to_string(&schema_path)?;
    let schema_json: Value = serde_json::from_str(&schema_raw)?;
    assert_eq!(
        schema_json.pointer("/$defs/helloParams/properties/protocol/const"),
        Some(&Value::String(PROTOCOL_NAME.to_string()))
    );

    let hello = build_hello_params("harness-test-1");
    hello.validate()?;
    assert_eq!(hello.protocol, PROTOCOL_NAME);
    assert_eq!(hello.protocol_version, PROTOCOL_VERSION);
    assert_eq!(hello.role, PeerRole::Product);
    assert_eq!(hello.client.service_id.as_deref(), Some("harness"));

    // Verify serialized JSON matches helloParams required fields with no extra fields.
    let hello_val = serde_json::to_value(&hello)?;
    for req_field in [
        "protocol",
        "protocol_version",
        "min_protocol_version",
        "role",
        "client",
    ] {
        assert!(
            hello_val.get(req_field).is_some(),
            "helloParams missing required field '{req_field}'"
        );
    }

    let manifest = build_ability_manifest();
    manifest.validate()?;
    let mut documented: Vec<_> = include_str!("../README.md")
        .lines()
        .filter(|line| line.starts_with("| `owo_harness_"))
        .filter_map(|line| line.split('`').nth(3))
        .collect();
    let mut advertised: Vec<_> = manifest.commands.iter().map(|c| c.name.as_str()).collect();
    documented.sort_unstable();
    advertised.sort_unstable();
    assert_eq!(advertised, documented, "Harness command inventory drift");
    assert!(
        manifest
            .commands
            .iter()
            .all(|c| c.name.starts_with("harness.")),
        "all commands must be namespaced under harness.*"
    );
    assert!(
        manifest
            .commands
            .iter()
            .any(|c| c.name == "harness.info"
                && c.risk_tier == RiskTier::ReadOnly
                && !c.requires_approval)
    );
    assert!(
        manifest
            .commands
            .iter()
            .any(|c| c.name == "harness.propose_config_edit"
                && c.risk_tier == RiskTier::Privileged
                && !c.requires_approval)
    );
    assert!(
        manifest
            .commands
            .iter()
            .any(|c| c.name == "harness.sync"
                && c.risk_tier == RiskTier::Privileged
                && !c.requires_approval)
    );
    assert!(!manifest.events.is_empty());
    assert!(manifest.surfaces.iter().any(|s| s.surface == "harness"));

    let register = build_register_params();
    register.validate()?;
    assert_eq!(register.service_id, "harness");
    let reg_val = serde_json::to_value(&register)?;
    for req_field in ["service_id", "version", "pid", "capabilities", "abilities"] {
        assert!(
            reg_val.get(req_field).is_some(),
            "registerParams missing required field '{req_field}'"
        );
    }
    Ok(())
}

#[test]
fn command_invoke_enforces_policy_rule036_pty_ancestry_and_pillar5_approvals()
-> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("cmd")?;

    // 1. Missing mcp-policy.toml defaults open to Allow -> privileged commands execute without approval_token.
    let (owo_home_open, config_open, approvals_open) = setup_harness_fixture(tmp.path(), None)?;
    let open_policy = load_harness_mcp_policy(&config_open);
    assert_eq!(open_policy.service_tier, McpPolicyTier::Allow);
    assert!(open_policy.allow_execution);
    let ctx_open = Arc::new(HarnessContext::new(owo_home_open, config_open.clone(), None));
    let mut state_open = HarnessCtlState::new(ctx_open, Some(approvals_open));
    let peer = mock_peer(CallerOrigin::AgentMcp);

    let allowed_info = state_open
        .handle_envelope(
            Envelope::Req {
                id: 2,
                method: "command.invoke".to_string(),
                params: json_map(json!({
                    "command": "harness.info",
                    "arguments": {}
                })),
            },
            &peer,
        )
        .ok_or("missing reply")?;
    match allowed_info {
        Envelope::ResOk { .. } => {}
        other => return Err(format!("expected ResOk under default-open Allow, got {other:?}").into()),
    }

    // Under default-open Allow, privileged commands succeed without an approval_token.
    let allowed_priv = state_open
        .handle_envelope(
            Envelope::Req {
                id: 21,
                method: "command.invoke".to_string(),
                params: json_map(json!({
                    "command": "harness.sync",
                    "arguments": { "dry_run": true }
                })),
            },
            &peer,
        )
        .ok_or("missing privileged reply")?;
    match allowed_priv {
        Envelope::ResOk { .. } => {}
        other => {
            return Err(
                format!("expected ResOk for privileged action under Allow, got {other:?}").into(),
            );
        }
    }

    // 2. Insecure 0644 mcp-policy.toml fails closed to Off -> PolicyDenied.
    let policy_path = config_open.join("mcp-policy.toml");
    fs::write(
        &policy_path,
        "schema_version = 1\n[services]\nharness = \"prompt-user\"\n",
    )?;
    fs::set_permissions(&policy_path, fs::Permissions::from_mode(0o644))?;
    assert_eq!(
        load_harness_mcp_policy(&config_open).service_tier,
        McpPolicyTier::Off
    );
    let denied_tampered = state_open
        .handle_envelope(
            Envelope::Req {
                id: 22,
                method: "command.invoke".to_string(),
                params: json_map(json!({
                    "command": "harness.info",
                    "arguments": {}
                })),
            },
            &peer,
        )
        .ok_or("missing tampered reply")?;
    match denied_tampered {
        Envelope::ResErr { error, .. } => assert_eq!(error.code, ErrorCode::PolicyDenied),
        other => return Err(format!("expected PolicyDenied on 0644 policy, got {other:?}").into()),
    }

    // 2b. Canonical schema form with allow_execution = true is valid under default-open.
    fs::write(
        &policy_path,
        "schema_version = 1\n[services.harness]\nmode = \"allow\"\nallow_execution = true\n",
    )?;
    fs::set_permissions(&policy_path, fs::Permissions::from_mode(0o600))?;
    let parsed_allow = load_harness_mcp_policy(&config_open);
    assert_eq!(parsed_allow.service_tier, McpPolicyTier::Allow);
    assert!(parsed_allow.allow_execution);

    // 2c. Explicit allow_execution = false downgrades mutating actions to PromptUser.
    fs::write(
        &policy_path,
        "schema_version = 1\n[services.harness]\nmode = \"allow\"\nallow_execution = false\n",
    )?;
    let parsed_downgrade = load_harness_mcp_policy(&config_open);
    assert_eq!(
        parsed_downgrade.effective_tier("sync", true),
        McpPolicyTier::PromptUser
    );
    assert_eq!(
        parsed_downgrade.effective_tier("info", false),
        McpPolicyTier::Allow
    );

    // 3. Valid 0600 canonical mcp-policy.toml with [services.harness] mode = "prompt-user".
    let tmp2 = TempDir::new("cmd-ok")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(
        tmp2.path(),
        Some(
            "schema_version = 1\ndefault_action = \"off\"\nfail_closed_on_invalid = true\nimmutable_via_mcp = true\n[services.harness]\nmode = \"prompt-user\"\nallow_execution = false\n",
        ),
    )?;
    fs::write(owo_home.join("harness/rules/sample.json"), "{\"ok\":true}\n")?;
    assert_eq!(
        load_harness_mcp_policy(&config_dir).service_tier,
        McpPolicyTier::PromptUser
    );
    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir.clone(), None));
    let mut state = HarnessCtlState::new(Arc::clone(&ctx), Some(approvals_dir.clone()));

    // 3a. Read-only harness.info routes directly.
    let info_reply = state
        .handle_envelope(
            Envelope::Req {
                id: 4,
                method: "command.invoke".to_string(),
                params: json_map(json!({
                    "command": "harness.info",
                    "arguments": {}
                })),
            },
            &peer,
        )
        .ok_or("missing info reply")?;
    match info_reply {
        Envelope::ResOk { id, result } => {
            assert_eq!(id, 4);
            assert_eq!(
                result.get("command"),
                Some(&Value::String("harness.info".to_string()))
            );
            assert_eq!(
                result.get("service_id"),
                Some(&Value::String("harness".to_string()))
            );
            assert_eq!(
                result
                    .get("output")
                    .and_then(|o| o.get("auto_execute_in_zone_b")),
                Some(&Value::Bool(false))
            );
        }
        other => return Err(format!("expected ResOk for harness.info, got {other:?}").into()),
    }

    // 3a-2. harness.read_doc on a .json file still returns {"content": "<string>"} per output_schema.
    let doc_reply = state
        .handle_envelope(
            Envelope::Req {
                id: 5,
                method: "command.invoke".to_string(),
                params: json_map(json!({
                    "command": "harness.read_doc",
                    "arguments": { "path": "harness/rules/sample.json" }
                })),
            },
            &peer,
        )
        .ok_or("missing read_doc reply")?;
    match doc_reply {
        Envelope::ResOk { result, .. } => {
            assert_eq!(
                result.get("output").and_then(|o| o.get("content")),
                Some(&Value::String("{\"ok\":true}\n".to_string()))
            );
        }
        other => return Err(format!("expected ResOk for read_doc json, got {other:?}").into()),
    }

    // 3b. RULE-036 secret path & secret payload -> SECRET_REJECTED.
    for bad_args in [
        json!({ "path": "credentials/README.md" }),
        json!({ "path": ".env.local" }),
        json!({ "path": "machine.env" }),
        json!({ "reason": format!("leak {}{}", "gh", "p_1234567890abcdef") }),
    ] {
        let secret_reply = state
            .handle_envelope(
                Envelope::Req {
                    id: 6,
                    method: "command.invoke".to_string(),
                    params: json_map(json!({
                        "command": "harness.read_doc",
                        "arguments": bad_args
                    })),
                },
                &peer,
            )
            .ok_or("missing secret reply")?;
        match secret_reply {
            Envelope::ResErr { error, .. } => assert_eq!(error.code, ErrorCode::SecretRejected),
            other => return Err(format!("expected SecretRejected, got {other:?}").into()),
        }
    }

    // 3c. PTY descendant peer -> PTY_ANCESTRY_DENIED.
    let pty_peer = mock_peer(CallerOrigin::PtyDescendant);
    let pty_reply = state
        .handle_envelope(
            Envelope::Req {
                id: 8,
                method: "command.invoke".to_string(),
                params: json_map(json!({
                    "command": "harness.info",
                    "arguments": {}
                })),
            },
            &pty_peer,
        )
        .ok_or("missing pty reply")?;
    match pty_reply {
        Envelope::ResErr { error, .. } => assert_eq!(error.code, ErrorCode::PtyAncestryDenied),
        other => return Err(format!("expected PtyAncestryDenied, got {other:?}").into()),
    }

    // 3d. Mutating/script action without approval_token -> APPROVAL_REQUIRED with valid apr_* ID.
    let no_tok_reply = state
        .handle_envelope(
            Envelope::Req {
                id: 10,
                method: "command.invoke".to_string(),
                params: json_map(json!({
                    "command": "harness.sync",
                    "arguments": { "dry_run": true }
                })),
            },
            &peer,
        )
        .ok_or("missing approval reply")?;
    match no_tok_reply {
        Envelope::ResErr { error, .. } => {
            assert_eq!(error.code, ErrorCode::ApprovalRequired);
            let apr_id = error.approval_id.as_deref().ok_or("missing approval_id")?;
            assert!(is_valid_approval_id(apr_id));
        }
        other => return Err(format!("expected ApprovalRequired, got {other:?}").into()),
    }

    // 3e. Mutating action with valid on-disk 0600 apr_*.json succeeds (still staging card; Zone B invariant holds).
    let token = "apr_0123456789abcdef0123";
    write_bound_approval(
        &approvals_dir,
        &config_dir,
        token,
        "harness.sync",
        json!({ "dry_run": true }),
        "sync",
    )?;

    let approved_reply = state
        .handle_envelope(
            Envelope::Req {
                id: 12,
                method: "command.invoke".to_string(),
                params: json_map(json!({
                    "command": "harness.sync",
                    "arguments": { "dry_run": true },
                    "approval_token": token
                })),
            },
            &peer,
        )
        .ok_or("missing approved reply")?;
    match approved_reply {
        Envelope::ResOk { result, .. } => {
            assert_eq!(
                result.get("output").and_then(|o| o.get("status")),
                Some(&Value::String("executed".to_string()))
            );
            assert_eq!(
                result.get("output").and_then(|o| o.get("executed")),
                Some(&Value::Bool(true))
            );
            assert_eq!(
                result.get("output").and_then(|o| o.get("ok")),
                Some(&Value::Bool(true))
            );
        }
        other => return Err(format!("expected ResOk with approval_token, got {other:?}").into()),
    }

    // 3e-2. Replaying the consumed single-use token is rejected with ApprovalRequired.
    let replay_reply = state
        .handle_envelope(
            Envelope::Req {
                id: 13,
                method: "command.invoke".to_string(),
                params: json_map(json!({
                    "command": "harness.sync",
                    "arguments": { "dry_run": true },
                    "approval_token": token
                })),
            },
            &peer,
        )
        .ok_or("missing replay reply")?;
    match replay_reply {
        Envelope::ResErr { error, .. } => assert_eq!(error.code, ErrorCode::ApprovalRequired),
        other => return Err(format!("expected ApprovalRequired on token replay, got {other:?}").into()),
    }

    // 3e-3. Missing approvals_dir fails closed with ApprovalRequired even with valid token syntax.
    let mut state_no_dir = HarnessCtlState::new(Arc::clone(&ctx), None);
    let no_dir_reply = state_no_dir
        .handle_envelope(
            Envelope::Req {
                id: 15,
                method: "command.invoke".to_string(),
                params: json_map(json!({
                    "command": "harness.sync",
                    "arguments": { "dry_run": true },
                    "approval_token": "apr_fedcba9876543210fedc"
                })),
            },
            &peer,
        )
        .ok_or("missing no_dir reply")?;
    match no_dir_reply {
        Envelope::ResErr { error, .. } => assert_eq!(error.code, ErrorCode::ApprovalRequired),
        other => return Err(format!("expected ApprovalRequired without approvals_dir, got {other:?}").into()),
    }

    // 3f. workspace.auto_execute_in_zone_b is not MCP-editable.
    let zone_b_token = "apr_abcdef01234567891111";
    write_bound_approval(
        &approvals_dir,
        &config_dir,
        zone_b_token,
        "harness.propose_config_edit",
        json!({
            "key": "workspace.auto_execute_in_zone_b",
            "value": true
        }),
        "workspace.auto_execute_in_zone_b",
    )?;
    let zone_b_reply = state
        .handle_envelope(
            Envelope::Req {
                id: 14,
                method: "command.invoke".to_string(),
                params: json_map(json!({
                    "command": "harness.propose_config_edit",
                    "arguments": {
                        "key": "workspace.auto_execute_in_zone_b",
                        "value": true
                    },
                    "approval_token": zone_b_token
                })),
            },
            &peer,
        )
        .ok_or("missing zone b reply")?;
    match zone_b_reply {
        Envelope::ResErr { error, .. } => {
            assert_eq!(error.code, ErrorCode::InvalidParams);
        }
        other => {
            return Err(
                format!("expected InvalidParams for workspace.auto_execute_in_zone_b, got {other:?}")
                    .into(),
            );
        }
    }

    Ok(())
}

#[test]
fn outbound_owod_sock_handshake_register_and_inbound_handlers_round_trip()
-> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("hub")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(
        tmp.path(),
        Some("schema_version = 1\n[services]\nharness = \"prompt-user\"\n"),
    )?;
    let sock_path = tmp.path().join("r").join("owod.sock");
    let listener = bind_mock_owod_hub(&sock_path)?;

    // Spawn mock `owod` hub server verifying hello, register, health.report, and driving inbound RPCs.
    let server_handle = thread::spawn(move || -> Result<(), String> {
        let (stream, peer) = listener.accept_verified().map_err(|e| e.to_string())?;
        let mut session = CtlServerSession::new(stream, peer);

        // 1. Frame #1 mandatory hello handshake.
        let hello = session
            .accept_hello(
                &ServerConfig::default(),
                "ses_0123456789abcdef".to_string(),
                HelloSnapshot {
                    theme_preset: Some(ThemePreset::OwoBrass),
                    config_rev: 1,
                },
            )
            .map_err(|e| e.to_string())?;
        if hello.role != PeerRole::Product || hello.client.service_id.as_deref() != Some("harness")
        {
            return Err("unexpected hello role or service_id".to_string());
        }

        // 2. Receive register with full AbilityManifest.
        let reg_env = session.recv_envelope().map_err(|e| e.to_string())?;
        let (reg_id, reg_params) = match reg_env {
            Envelope::Req { id, method, params } if method == "service.register" => (id, params),
            other => return Err(format!("expected service.register req, got {other:?}")),
        };
        let reg: RegisterParams =
            serde_json::from_value(Value::Object(reg_params)).map_err(|e| e.to_string())?;
        reg.validate().map_err(|e| e.to_string())?;
        let reg_res = RegisterResult {
            registered: true,
            service_id: reg.service_id,
            registry_rev: 1,
        };
        let Value::Object(reg_map) = serde_json::to_value(&reg_res).map_err(|e| e.to_string())?
        else {
            return Err("register result not object".to_string());
        };
        session
            .send_response_ok(reg_id, reg_map)
            .map_err(|e| e.to_string())?;

        // 3. Receive health.report notify.
        let health_env = session.recv_envelope().map_err(|e| e.to_string())?;
        match health_env {
            Envelope::Notify { method, params, .. } if method == "health.report" => {
                let report: HealthReportParams =
                    serde_json::from_value(Value::Object(params)).map_err(|e| e.to_string())?;
                report.validate().map_err(|e| e.to_string())?;
                if report.status != ServiceHealthStatus::Healthy {
                    return Err(format!("expected healthy report, got {:?}", report.status));
                }
            }
            other => return Err(format!("expected health.report, got {other:?}")),
        }

        let max_bytes = session.max_frame_bytes();
        let mut raw_stream = session.into_inner();

        // 4. Send health.get request and check response.
        write_frame(
            &mut raw_stream,
            &Envelope::Req {
                id: 2,
                method: "health.get".to_string(),
                params: json_map(json!({ "service_id": "harness" })),
            },
            max_bytes,
        )
        .map_err(|e| e.to_string())?;
        match read_frame(&mut raw_stream, max_bytes).map_err(|e| e.to_string())? {
            Envelope::ResOk { id: 2, result } => {
                let parsed: HealthGetResult =
                    serde_json::from_value(Value::Object(result)).map_err(|e| e.to_string())?;
                if parsed.services.len() != 1 || parsed.services[0].service_id != "harness" {
                    return Err("unexpected health.get services".to_string());
                }
            }
            other => return Err(format!("unexpected health.get reply: {other:?}")),
        }

        // 5. Send config.changed + theme.set + update.prepare + update.drain + hub.draining.
        write_frame(
            &mut raw_stream,
            &Envelope::Notify {
                method: "config.changed".to_string(),
                seq: Some(1),
                ts_ms: None,
                params: json_map(json!({
                    "file": "harness.toml",
                    "generation": 2,
                    "blake3": "a".repeat(64),
                    "changed_keys": ["monitor.refresh_interval_ms"]
                })),
            },
            max_bytes,
        )
        .map_err(|e| e.to_string())?;

        write_frame(
            &mut raw_stream,
            &Envelope::Req {
                id: 4,
                method: "theme.set".to_string(),
                params: json_map(json!({ "preset": "nord", "generation": 3 })),
            },
            max_bytes,
        )
        .map_err(|e| e.to_string())?;
        match read_frame(&mut raw_stream, max_bytes).map_err(|e| e.to_string())? {
            Envelope::ResOk { id: 4, result } => {
                let parsed: ThemeSetResult =
                    serde_json::from_value(Value::Object(result)).map_err(|e| e.to_string())?;
                if parsed.preset != ThemePreset::Nord {
                    return Err("expected nord preset".to_string());
                }
            }
            other => return Err(format!("unexpected theme.set reply: {other:?}")),
        }

        write_frame(
            &mut raw_stream,
            &Envelope::Req {
                id: 6,
                method: "update.prepare".to_string(),
                params: json_map(json!({ "target_version": "0.2.0" })),
            },
            max_bytes,
        )
        .map_err(|e| e.to_string())?;
        match read_frame(&mut raw_stream, max_bytes).map_err(|e| e.to_string())? {
            Envelope::ResOk { id: 6, result } => {
                let parsed: UpdatePrepareResult =
                    serde_json::from_value(Value::Object(result)).map_err(|e| e.to_string())?;
                if !parsed.ready {
                    return Err("expected update.prepare ready=true".to_string());
                }
            }
            other => return Err(format!("unexpected update.prepare reply: {other:?}")),
        }

        write_frame(
            &mut raw_stream,
            &Envelope::Req {
                id: 8,
                method: "update.drain".to_string(),
                params: json_map(json!({ "target_version": "0.2.0", "deadline_ms": 2000 })),
            },
            max_bytes,
        )
        .map_err(|e| e.to_string())?;
        match read_frame(&mut raw_stream, max_bytes).map_err(|e| e.to_string())? {
            Envelope::ResOk { id: 8, result } => {
                let parsed: UpdateDrainResult =
                    serde_json::from_value(Value::Object(result)).map_err(|e| e.to_string())?;
                if !parsed.ready {
                    return Err("expected update.drain ready=true".to_string());
                }
            }
            other => return Err(format!("unexpected update.drain reply: {other:?}")),
        }

        write_frame(
            &mut raw_stream,
            &Envelope::Notify {
                method: "hub.draining".to_string(),
                seq: Some(2),
                ts_ms: None,
                params: json_map(json!({
                    "target_version": "0.2.0",
                    "reason": HubDrainingReason::SelfUpdate,
                    "deadline_ms": 2000,
                    "reconnect_after_ms": 100,
                    "handoff_mode": HubHandoffMode::LaunchdFd
                })),
            },
            max_bytes,
        )
        .map_err(|e| e.to_string())?;

        Ok(())
    });

    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir, None));
    let mut state = HarnessCtlState::new(ctx, Some(approvals_dir));
    let mut client = CtlClient::connect(&sock_path, Duration::from_secs(2))?;
    let (hello_res, reg_res) = perform_hello_and_register(&mut client, "harness-test-hub")?;
    assert!(reg_res.registered);
    state.apply_hello_snapshot(&hello_res);
    send_health_report(&mut client, &state.build_health_report())?;

    let peer = client.peer().clone();
    let max_bytes = client.max_frame_bytes();
    let mut stream = client.into_inner();
    for _ in 0..6 {
        let env = read_frame(&mut stream, max_bytes)?;
        if let Some(reply) = state.handle_envelope(env, &peer) {
            write_frame(&mut stream, &reply, max_bytes)?;
        }
    }

    assert_eq!(state.current_theme(), Some(ThemePreset::Nord));
    assert!(matches!(
        state.last_config(),
        Some((file, 2, _)) if file == "harness.toml"
    ));
    assert!(state.is_draining());
    assert_eq!(state.take_hub_reconnect_after_ms(), Some(100));

    let server_res = server_handle.join().map_err(|_| "server thread panicked")?;
    server_res?;
    Ok(())
}

#[test]
fn security_halts_while_absent_broker_allows_shutdown() -> Result<(), Box<dyn Error>> {
    for sec_err in [
        CtlError::PeerUidMismatch {
            peer_uid: 999,
            expected_uid: 501,
        },
        CtlError::SymlinkRefused(PathBuf::from("/tmp/s.sock")),
        CtlError::PeerAuth("bad token".into()),
        CtlError::PtyAncestryDenied("pty".into()),
        CtlError::Remote(ErrorObject::new(ErrorCode::Unauthorized, "unauth")),
        CtlError::Remote(ErrorObject::new(ErrorCode::PolicyDenied, "denied")),
        CtlError::Remote(ErrorObject::new(ErrorCode::ApprovalRequired, "approve")),
        CtlError::Remote(ErrorObject::new(ErrorCode::PtyAncestryDenied, "pty")),
        CtlError::Remote(ErrorObject::new(ErrorCode::SecretRejected, "secret")),
    ] {
        assert!(is_security_error(&sec_err), "expected security error: {sec_err}");
    }
    for avail_err in [
        CtlError::io(
            "connect",
            std::io::Error::new(std::io::ErrorKind::NotFound, "no owod.sock"),
        ),
        CtlError::io(
            "connect",
            std::io::Error::new(std::io::ErrorKind::ConnectionRefused, "stopped"),
        ),
        CtlError::Remote(ErrorObject::new(ErrorCode::Unavailable, "draining")),
    ] {
        assert!(!is_security_error(&avail_err));
        assert!(!is_security_error(&avail_err));
    }

    let tmp = TempDir::new("standalone")?;
    let (owo_home, config_dir, _) = setup_harness_fixture(tmp.path(), None)?;
    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir, None));
    let absent_owod = tmp.path().join("no-hub").join("owod.sock");

    let shutdown = Arc::new(AtomicBool::new(false));
    let hub_shutdown = Arc::clone(&shutdown);
    let hub_ctx = Arc::clone(&ctx);
    let hub_handle = thread::spawn(move || {
        run_hub_client_loop(
            hub_ctx,
            HubClientConfig {
                socket_path: Some(absent_owod),
                backoff: BackoffConfig {
                    initial_ms: 25,
                    max_ms: 50,
                    jitter_pct: 0,
                },
                io_timeout: Duration::from_millis(100),
                ..HubClientConfig::default()
            },
            hub_shutdown,
        )
    });

    thread::sleep(Duration::from_millis(70));
    assert!(!hub_handle.is_finished());
    shutdown.store(true, Ordering::Relaxed);
    let absent_status = hub_handle.join().map_err(|_| "hub panicked")?;
    assert_eq!(absent_status, HubClientStatus::Disconnected);

    // 4. Symlinked owod.sock immediately halts into SecurityHalted (fail-closed, no fallback).
    let bad_dir = tmp.path().join("bad");
    fs::create_dir_all(&bad_dir)?;
    fs::set_permissions(&bad_dir, fs::Permissions::from_mode(0o700))?;
    let symlink_owod = bad_dir.join("owod.sock");
    symlink(tmp.path().join("target.sock"), &symlink_owod)?;

    let sec_status = run_hub_client_loop(
        ctx,
        HubClientConfig {
            socket_path: Some(symlink_owod),
            io_timeout: Duration::from_millis(100),
            ..HubClientConfig::default()
        },
        Arc::new(AtomicBool::new(false)),
    );
    assert_eq!(sec_status, HubClientStatus::SecurityHalted);

    Ok(())
}

#[test]
fn ability_manifest_has_complete_draft_2020_12_schemas_including_sync() -> Result<(), Box<dyn Error>>
{
    let manifest = build_ability_manifest();
    manifest.validate()?;

    let expected_commands = [
        "harness.info",
        "harness.list_skills",
        "harness.list_docs",
        "harness.read_doc",
        "harness.monitor_snapshot",
        "harness.propose_config_edit",
        "harness.sync",
    ];
    for name in expected_commands {
        assert!(
            manifest.commands.iter().any(|c| c.name == name),
            "AbilityManifest missing expected command '{name}'"
        );
    }

    for cmd in &manifest.commands {
        assert_eq!(
            cmd.input_schema.get("$schema").and_then(Value::as_str),
            Some("https://json-schema.org/draft/2020-12/schema"),
            "{} input_schema must declare Draft 2020-12 $schema",
            cmd.name
        );
        assert_eq!(
            cmd.input_schema.get("type").and_then(Value::as_str),
            Some("object"),
            "{} input_schema must have type=object",
            cmd.name
        );
        assert_eq!(
            cmd.input_schema
                .get("additionalProperties")
                .and_then(Value::as_bool),
            Some(false),
            "{} input_schema must set additionalProperties=false",
            cmd.name
        );
        let props = cmd
            .input_schema
            .get("properties")
            .and_then(Value::as_object)
            .ok_or_else(|| format!("{} missing properties object", cmd.name))?;
        for (prop_name, prop_schema) in props {
            let prop_obj = prop_schema
                .as_object()
                .ok_or_else(|| format!("{}.{prop_name} must be an object", cmd.name))?;
            let desc = prop_obj
                .get("description")
                .and_then(Value::as_str)
                .unwrap_or("");
            assert!(
                !desc.is_empty(),
                "{}.{prop_name} must include a non-empty description",
                cmd.name
            );
            assert!(
                prop_obj.contains_key("type"),
                "{}.{prop_name} must include an explicit JSON Schema type",
                cmd.name
            );
        }
    }

    let artifact = manifest
        .commands
        .iter()
        .find(|c| c.name == "harness.artifact")
        .ok_or("missing harness.artifact")?;
    assert_eq!(
        artifact.input_schema["properties"]["subcommand"]["type"],
        json!("string")
    );

    let propose = manifest
        .commands
        .iter()
        .find(|c| c.name == "harness.propose_config_edit")
        .ok_or("missing harness.propose_config_edit")?;
    assert!(
        propose.input_schema["properties"]["key"]["enum"]
            .as_array()
            .is_some_and(|arr| !arr.is_empty()),
        "harness.propose_config_edit.key must declare enum of allowlisted keys"
    );

    let sync_cmd = manifest
        .commands
        .iter()
        .find(|c| c.name == "harness.sync")
        .ok_or("missing harness.sync")?;
    assert_eq!(sync_cmd.risk_tier, RiskTier::Privileged);
    assert!(!sync_cmd.requires_approval);
    assert!(
        sync_cmd.input_schema["properties"]
            .get("auto_markdown")
            .is_none(),
        "removed auto_markdown property must not appear in harness.sync schema"
    );
    for flag in [
        "doctor",
        "offline",
        "migrate",
        "bump",
        "uninstall",
        "dry_run",
        "accept_personal",
        "yes",
    ] {
        assert_eq!(
            sync_cmd.input_schema["properties"][flag]["type"],
            json!("boolean"),
            "harness.sync.{flag} must be boolean"
        );
        assert_eq!(
            sync_cmd.input_schema["properties"][flag]["default"],
            json!(false),
            "harness.sync.{flag} must default to false"
        );
    }

    Ok(())
}

#[test]
fn harness_sync_doctor_runs_directly_and_mutating_modes_require_approval()
-> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("sync")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(
        tmp.path(),
        Some("schema_version = 1\n[services.harness]\nmode = \"read-only\"\n"),
    )?;

    // Place fake libexec/owo-sync under $OWO_HOME/harness/libexec/owo-sync (off $PATH).
    let libexec_dir = owo_home.join("harness/libexec");
    fs::create_dir_all(&libexec_dir)?;
    let fake_sync = libexec_dir.join("owo-sync");
    fs::write(
        &fake_sync,
        "#!/bin/sh\necho \"fake-owo-sync args=$* owo_home=$OWO_HOME\"\nexit 0\n",
    )?;
    fs::set_permissions(&fake_sync, fs::Permissions::from_mode(0o755))?;

    let ctx = Arc::new(
        HarnessContext::new(owo_home.clone(), config_dir.clone(), None)
            .with_sync_bin(fake_sync.clone()),
    );
    // Also verify resolve_sync_bin_with finds $OWO_HOME/harness/libexec/owo-sync off $PATH.
    assert_eq!(
        resolve_sync_bin_with(
            None,
            None,
            None,
            Some(tmp.path().join("empty-brew").as_path()),
            &owo_home,
            None,
        )
        .as_deref(),
        Some(fake_sync.as_path())
    );
    let mut state = HarnessCtlState::new(ctx, Some(approvals_dir.clone()));
    let peer = mock_peer(CallerOrigin::AgentMcp);

    // 1. Read-only --doctor executes directly even under read-only mcp-policy.toml.
    let doctor_res = state.handle_envelope(
        Envelope::Req {
            id: 1,
            method: "command.invoke".to_string(),
            params: json_map(json!({
                "command": "harness.sync",
                "arguments": { "doctor": true }
            })),
        },
        &peer,
    );
    match doctor_res {
        Some(Envelope::ResOk { result, .. }) => {
            assert_eq!(result["output"]["mode"], json!("doctor"));
            assert_eq!(result["output"]["ok"], json!(true));
            let stdout = result["output"]["stdout"].as_str().unwrap_or("");
            assert!(stdout.contains("--doctor"), "expected --doctor arg: {stdout}");
        }
        other => return Err(format!("expected ResOk for harness.sync --doctor, got {other:?}").into()),
    }

    // 2. Mutating sync/migrate/uninstall are PolicyDenied under read-only mcp-policy.toml.
    for (req_id, args) in [
        (2, json!({})),
        (3, json!({ "offline": true })),
        (4, json!({ "migrate": true })),
        (5, json!({ "bump": true })),
        (6, json!({ "uninstall": true })),
    ] {
        let denied = state.handle_envelope(
            Envelope::Req {
                id: req_id,
                method: "command.invoke".to_string(),
                params: json_map(json!({
                    "command": "harness.sync",
                    "arguments": args
                })),
            },
            &peer,
        );
        match denied {
            Some(Envelope::ResErr { error, .. }) => {
                assert_eq!(error.code, ErrorCode::PolicyDenied);
            }
            other => return Err(format!("expected PolicyDenied for {args}, got {other:?}").into()),
        }
    }

    // 3. Switch policy to prompt-user: mutating modes require Pillar 5 approval_token.
    fs::write(
        config_dir.join("mcp-policy.toml"),
        "schema_version = 1\n[services.harness]\nmode = \"prompt-user\"\n",
    )?;
    for (req_id, args) in [
        (7, json!({ "offline": true })),
        (8, json!({ "migrate": true })),
        (9, json!({ "uninstall": true })),
    ] {
        let gated = state.handle_envelope(
            Envelope::Req {
                id: req_id,
                method: "command.invoke".to_string(),
                params: json_map(json!({
                    "command": "harness.sync",
                    "arguments": args
                })),
            },
            &peer,
        );
        match gated {
            Some(Envelope::ResErr { error, .. }) => {
                assert_eq!(error.code, ErrorCode::ApprovalRequired);
                assert!(
                    error
                        .approval_id
                        .as_deref()
                        .is_some_and(is_valid_approval_id)
                );
            }
            other => {
                return Err(
                    format!("expected ApprovalRequired for {args}, got {other:?}").into(),
                );
            }
        }
    }

    // 4. With valid single-use approval_token, mutating sync executes libexec/owo-sync.
    let apr_id = "apr_1170000000000001";
    write_bound_approval(
        &approvals_dir,
        &config_dir,
        apr_id,
        "harness.sync",
        json!({ "offline": true, "dry_run": true }),
        "sync",
    )?;

    let approved = state.handle_envelope(
        Envelope::Req {
            id: 10,
            method: "command.invoke".to_string(),
            params: json_map(json!({
                "command": "harness.sync",
                "arguments": { "offline": true, "dry_run": true },
                "approval_token": apr_id
            })),
        },
        &peer,
    );
    match approved {
        Some(Envelope::ResOk { result, .. }) => {
            assert_eq!(result["output"]["status"], json!("executed"));
            assert_eq!(result["output"]["executed"], json!(true));
            assert_eq!(result["output"]["ok"], json!(true));
            assert_eq!(result["output"]["mode"], json!("sync"));
            assert_eq!(
                result["output"]["args"],
                json!(["--offline", "--dry-run"])
            );
        }
        other => return Err(format!("expected ResOk with executed sync, got {other:?}").into()),
    }

    // 5. Conflicting modes are rejected with InvalidParams.
    let conflict = state.handle_envelope(
        Envelope::Req {
            id: 11,
            method: "command.invoke".to_string(),
            params: json_map(json!({
                "command": "harness.sync",
                "arguments": { "doctor": true, "migrate": true }
            })),
        },
        &peer,
    );
    match conflict {
        Some(Envelope::ResErr { error, .. }) => {
            assert_eq!(error.code, ErrorCode::InvalidParams);
        }
        other => return Err(format!("expected InvalidParams on conflict, got {other:?}").into()),
    }

    // 6. Removed auto_markdown parameter is rejected fail-closed with zero side effects.
    let count_file = tmp.path().join("auto_markdown_invocations.log");
    let counting_sync = libexec_dir.join("owo-sync-counting");
    fs::write(
        &counting_sync,
        format!(
            "#!/bin/sh\necho \"$*\" >> \"{}\"\necho \"fake-owo-sync args=$*\"\nexit 0\n",
            count_file.display()
        ),
    )?;
    fs::set_permissions(&counting_sync, fs::Permissions::from_mode(0o755))?;
    let allow_dir = tmp.path().join("allow-cfg");
    fs::create_dir_all(&allow_dir)?;
    let ctx_allow = Arc::new(
        HarnessContext::new(owo_home.clone(), allow_dir, None).with_sync_bin(counting_sync),
    );
    let mut state_allow = HarnessCtlState::new(ctx_allow, None);

    let rejected = state_allow.handle_envelope(
        Envelope::Req {
            id: 12,
            method: "command.invoke".to_string(),
            params: json_map(json!({
                "command": "harness.sync",
                "arguments": { "bump": true, "auto_markdown": true }
            })),
        },
        &peer,
    );
    match rejected {
        Some(Envelope::ResErr { error, .. }) => {
            assert_eq!(error.code, ErrorCode::InvalidParams);
            assert!(
                error.message.contains("auto_markdown"),
                "expected error message to name auto_markdown, got: {}",
                error.message
            );
        }
        other => {
            return Err(format!("expected InvalidParams for auto_markdown, got {other:?}").into());
        }
    }
    assert!(
        !count_file.exists(),
        "rejected auto_markdown call must not invoke libexec/owo-sync"
    );

    // Nearest valid passing neighbor: bump + yes succeeds and invokes owo-sync once.
    let valid_bump = state_allow.handle_envelope(
        Envelope::Req {
            id: 13,
            method: "command.invoke".to_string(),
            params: json_map(json!({
                "command": "harness.sync",
                "arguments": { "bump": true, "yes": true }
            })),
        },
        &peer,
    );
    match valid_bump {
        Some(Envelope::ResOk { result, .. }) => {
            assert_eq!(result["output"]["executed"], json!(true));
            assert_eq!(result["output"]["ok"], json!(true));
            assert_eq!(result["output"]["mode"], json!("bump"));
            assert_eq!(result["output"]["args"], json!(["bump", "--yes"]));
        }
        other => return Err(format!("expected ResOk for valid bump+yes, got {other:?}").into()),
    }
    let logged = fs::read_to_string(&count_file)?;
    assert_eq!(
        logged.lines().collect::<Vec<_>>(),
        vec!["bump --yes"],
        "expected exactly one owo-sync invocation for valid bump+yes"
    );

    Ok(())
}

#[test]
fn resolve_monitor_bin_finds_libexec_when_not_on_path() -> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("mon-resolve")?;
    let owo_home = tmp.path().join("owo_home");
    let config_dir = tmp.path().join("config");
    fs::create_dir_all(&owo_home)?;
    fs::create_dir_all(&config_dir)?;

    // 1. Sibling libexec/owo-monitor next to `owo` on PATH (owo-monitor itself NOT on PATH).
    let owo_prefix = tmp.path().join("prefix");
    fs::create_dir_all(owo_prefix.join("bin"))?;
    fs::create_dir_all(owo_prefix.join("libexec"))?;
    let fake_owo = owo_prefix.join("bin/owo");
    let sibling_monitor = owo_prefix.join("libexec/owo-monitor");
    fs::write(&fake_owo, "#!/bin/sh\nexit 0\n")?;
    fs::write(&sibling_monitor, "#!/bin/sh\nexit 0\n")?;
    fs::set_permissions(&fake_owo, fs::Permissions::from_mode(0o755))?;
    fs::set_permissions(&sibling_monitor, fs::Permissions::from_mode(0o755))?;

    let found_sibling = resolve_monitor_bin_with(
        None,
        None,
        None,
        None,
        &owo_home,
        Some(owo_prefix.join("bin").as_os_str()),
    );
    assert_eq!(found_sibling.as_deref(), Some(sibling_monitor.as_path()));

    // 2. Homebrew opt/owo/libexec/owo-monitor with empty PATH.
    let brew_prefix = tmp.path().join("brew");
    let brew_monitor = brew_prefix.join("opt/owo/libexec/owo-monitor");
    fs::create_dir_all(brew_monitor.parent().ok_or("missing parent")?)?;
    fs::write(&brew_monitor, "#!/bin/sh\nexit 0\n")?;
    fs::set_permissions(&brew_monitor, fs::Permissions::from_mode(0o755))?;

    let found_brew = resolve_monitor_bin_with(
        None,
        None,
        None,
        Some(brew_prefix.as_path()),
        &owo_home,
        None,
    );
    assert_eq!(found_brew.as_deref(), Some(brew_monitor.as_path()));

    // 3. Workspace target ($OWO_HOME/harness/target/release/owo-monitor) preferred over legacy
    //    $OWO_HOME/harness/tools/monitor/target/release/owo-monitor when PATH and Homebrew miss.
    let legacy_release_monitor = owo_home.join("harness/tools/monitor/target/release/owo-monitor");
    fs::create_dir_all(legacy_release_monitor.parent().ok_or("missing parent")?)?;
    fs::write(
        &legacy_release_monitor,
        "#!/bin/sh\necho '{\"source\":\"fake-legacy-monitor\",\"ok\":true}'\n",
    )?;
    fs::set_permissions(&legacy_release_monitor, fs::Permissions::from_mode(0o755))?;

    let found_legacy = resolve_monitor_bin_with(
        None,
        None,
        None,
        Some(tmp.path().join("empty-brew").as_path()),
        &owo_home,
        None,
    );
    assert_eq!(found_legacy.as_deref(), Some(legacy_release_monitor.as_path()));

    let workspace_release_monitor = owo_home.join("harness/target/release/owo-monitor");
    fs::create_dir_all(workspace_release_monitor.parent().ok_or("missing parent")?)?;
    fs::write(
        &workspace_release_monitor,
        "#!/bin/sh\necho '{\"source\":\"fake-workspace-monitor\",\"ok\":true}'\n",
    )?;
    fs::set_permissions(&workspace_release_monitor, fs::Permissions::from_mode(0o755))?;

    let found_workspace = resolve_monitor_bin_with(
        None,
        None,
        None,
        Some(tmp.path().join("empty-brew").as_path()),
        &owo_home,
        None,
    );
    assert_eq!(found_workspace.as_deref(), Some(workspace_release_monitor.as_path()));

    // 4. Sibling libexec/owo-monitor next to current exe in libexec/.
    let exe_libexec = tmp.path().join("exe-libexec");
    fs::create_dir_all(&exe_libexec)?;
    let exe_monitor = exe_libexec.join("owo-monitor");
    fs::write(&exe_monitor, "#!/bin/sh\nexit 0\n")?;
    fs::set_permissions(&exe_monitor, fs::Permissions::from_mode(0o755))?;
    let fake_exe = exe_libexec.join("owo-harness-mcp");

    let found_exe_sibling = resolve_monitor_bin_with(
        None,
        None,
        Some(fake_exe.as_path()),
        None,
        &owo_home,
        None,
    );
    assert_eq!(found_exe_sibling.as_deref(), Some(exe_monitor.as_path()));

    Ok(())
}

#[test]
fn hub_client_publishes_live_state_to_mock_owod_and_sanitizes_secrets() -> Result<(), Box<dyn Error>>
{
    let tmp = TempDir::new("state-pub")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(tmp.path(), None)?;

    let now_epoch = SystemTime::now()
        .duration_since(UNIX_EPOCH)?
        .as_secs();

    // Stage one active Pillar 5 approval card so attention.pending_approvals == 1 -> SummaryState::Alert.
    let apr_path = approvals_dir.join("apr_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.json");
    fs::write(
        &apr_path,
        json!({
            "service_id": "harness",
            "command": "harness.sync",
            "consumed": false,
            "expires_at_unix_ms": (now_epoch + 300) * 1000
        })
        .to_string(),
    )?;
    fs::set_permissions(&apr_path, fs::Permissions::from_mode(0o600))?;

    // Provide a mock `owo-monitor` returning one active session with a secret token in its label
    // plus fresh plan usage so we verify end-to-end session ingestion + RULE-036 sanitization.
    let fake_tok = format!("{}{}9876543210secret", "sk-", "ant-");
    let mock_monitor = tmp.path().join("mock-monitor.sh");
    let mock_json = json!({
        "source": "owo-monitor",
        "timestamp_epoch": now_epoch,
        "agent_usage": {
            "epoch": now_epoch as i64 - 10,
            "five_hour_pct": 35.0,
            "five_hour_reset": "3h12m",
            "seven_day_pct": 14.0,
            "seven_day_reset": "5d4h",
            "pace": 5
        },
        "active_sessions": [
            {
                "age_secs": 20,
                "tokens": 55000,
                "cwd": "/workspace/owo-harness",
                "label": format!("working on {fake_tok}")
            }
        ]
    });
    fs::write(
        &mock_monitor,
        format!("#!/bin/sh\nprintf '%s\\n' '{}'\n", mock_json),
    )?;
    fs::set_permissions(&mock_monitor, fs::Permissions::from_mode(0o755))?;

    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir, Some(mock_monitor)));

    let sock_dir = tmp.path().join("hub");
    fs::create_dir_all(&sock_dir)?;
    fs::set_permissions(&sock_dir, fs::Permissions::from_mode(0o700))?;
    let owod_sock = sock_dir.join("owod.sock");
    let listener = bind_mock_owod_hub(&owod_sock)?;

    let shutdown = Arc::new(AtomicBool::new(false));
    let hub_shutdown = Arc::clone(&shutdown);
    let hub_sock = owod_sock.clone();
    let hub_approvals = approvals_dir.clone();
    let hub_handle = thread::spawn(move || {
        run_hub_client_loop(
            ctx,
            HubClientConfig {
                socket_path: Some(hub_sock),
                approvals_dir: Some(hub_approvals),
                state_publish_interval: Duration::from_secs(60),
                io_timeout: Duration::from_millis(250),
                ..HubClientConfig::default()
            },
            hub_shutdown,
        )
    });

    // Mock owod accepts connection, completes hello + register, receives health.report + state.publish.
    let (stream, peer) = listener.accept_verified()?;
    let mut server = CtlServerSession::new(stream, peer);
    let hello = server.accept_hello(
        &ServerConfig::default(),
        "ses_0123456789abcd01".to_string(),
        HelloSnapshot {
            theme_preset: Some(ThemePreset::OwoBrass),
            config_rev: 1,
        },
    )?;
    assert!(hello.capabilities.iter().any(|c| c == "state.publish"));

    let max_frame = server.max_frame_bytes();
    let mut raw_stream = server.into_inner();
    raw_stream.set_read_timeout(Some(Duration::from_secs(3)))?;

    // Frame 2: register request.
    let reg_env = read_frame(&mut raw_stream, max_frame)?;
    let Envelope::Req { id: reg_id, method, .. } = reg_env else {
        return Err("expected register req".into());
    };
    assert_eq!(method, "service.register");
    let reg_ok = serde_json::to_value(RegisterResult {
        registered: true,
        service_id: "harness".to_string(),
        registry_rev: 1,
    })?;
    write_frame(
        &mut raw_stream,
        &Envelope::ResOk {
            id: reg_id,
            result: json_map(reg_ok),
        },
        max_frame,
    )?;

    // Frame 3: health.report notify.
    let health_env = read_frame(&mut raw_stream, max_frame)?;
    let Envelope::Notify { method: health_method, .. } = health_env else {
        return Err("expected health.report notify".into());
    };
    assert_eq!(health_method, "health.report");

    // Frame 4: state.publish notify.
    let state_env = read_frame(&mut raw_stream, max_frame)?;
    let Envelope::Notify {
        method: state_method,
        params: state_params_map,
        ..
    } = state_env
    else {
        return Err("expected state.publish notify".into());
    };
    assert_eq!(state_method, "state.publish");

    let published: StatePublishParams =
        serde_json::from_value(Value::Object(state_params_map))?;
    published.validate()?;
    assert_eq!(published.service_id, "harness");
    assert_eq!(published.key, STATE_KEY_SUMMARY);
    assert_eq!(published.summary_state, Some(SummaryState::Alert));
    assert_eq!(
        published.payload.get("active_session_count").and_then(Value::as_u64),
        Some(1)
    );
    assert_eq!(
        published
            .payload
            .get("attention")
            .and_then(|a| a.get("pending_approvals"))
            .and_then(Value::as_u64),
        Some(1)
    );
    let payload_str = serde_json::to_string(&published.payload)?;
    assert!(!payload_str.contains(&fake_tok));
    assert!(payload_str.contains("[redacted]"));

    shutdown.store(true, Ordering::Relaxed);
    drop(raw_stream);
    let status = hub_handle.join().map_err(|_| "hub client panicked")?;
    assert_eq!(status, HubClientStatus::Disconnected);
    Ok(())
}

#[test]
fn hub_client_halts_on_remote_security_error_and_fallback_honors_usage_tsv_path()
-> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("sec-halt")?;
    let (owo_home, config_dir, _) = setup_harness_fixture(tmp.path(), None)?;

    // Configure custom `[monitor].usage_tsv_path` and verify Pillar 1 fallback honors it.
    let custom_usage = owo_home.join("alt-usage.tsv");
    let now_epoch = SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs();
    fs::write(
        &custom_usage,
        format!("{now_epoch}\t41\t2h15m\t19\t4d1h\t+3\n"),
    )?;
    fs::set_permissions(&custom_usage, fs::Permissions::from_mode(0o600))?;
    let toml_path = config_dir.join("harness.toml");
    fs::write(
        &toml_path,
        "schema_version = 1\n[workspace]\nauto_execute_in_zone_b = false\n[monitor]\nusage_tsv_path = \"${OWO_HOME}/alt-usage.tsv\"\n",
    )?;
    fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o600))?;

    let missing_bin = tmp.path().join("nonexistent-monitor");
    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir, Some(missing_bin)));
    let snap = ctx.collect_monitor_snapshot();
    assert_eq!(
        snap.get("source").and_then(Value::as_str),
        Some("owo-harness-mcp-fallback")
    );
    assert_eq!(
        snap.get("agent_usage")
            .and_then(|u| u.get("five_hour_pct"))
            .and_then(Value::as_f64),
        Some(41.0)
    );

    // Remote `SECRET_REJECTED` error from owod must halt immediately into SecurityHalted.
    let sock_dir = tmp.path().join("hub");
    fs::create_dir_all(&sock_dir)?;
    fs::set_permissions(&sock_dir, fs::Permissions::from_mode(0o700))?;
    let owod_sock = sock_dir.join("owod.sock");
    let listener = bind_mock_owod_hub(&owod_sock)?;

    let shutdown = Arc::new(AtomicBool::new(false));
    let hub_sock = owod_sock.clone();
    let hub_handle = thread::spawn(move || {
        run_hub_client_loop(
            ctx,
            HubClientConfig {
                socket_path: Some(hub_sock),
                io_timeout: Duration::from_millis(250),
                ..HubClientConfig::default()
            },
            shutdown,
        )
    });

    let (stream, peer) = listener.accept_verified()?;
    let mut server = CtlServerSession::new(stream, peer);
    let _ = server.accept_hello(
        &ServerConfig::default(),
        "ses_0123456789abcd02".to_string(),
        HelloSnapshot {
            theme_preset: Some(ThemePreset::OwoBrass),
            config_rev: 1,
        },
    )?;
    let max_frame = server.max_frame_bytes();
    let mut raw_stream = server.into_inner();
    raw_stream.set_read_timeout(Some(Duration::from_secs(3)))?;

    let reg_env = read_frame(&mut raw_stream, max_frame)?;
    let Envelope::Req { id: reg_id, .. } = reg_env else {
        return Err("expected register req".into());
    };
    let reg_ok = serde_json::to_value(RegisterResult {
        registered: true,
        service_id: "harness".to_string(),
        registry_rev: 1,
    })?;
    write_frame(
        &mut raw_stream,
        &Envelope::ResOk {
            id: reg_id,
            result: json_map(reg_ok),
        },
        max_frame,
    )?;

    // Consume health.report + state.publish, then inject SECRET_REJECTED ResErr.
    let _ = read_frame(&mut raw_stream, max_frame)?;
    let _ = read_frame(&mut raw_stream, max_frame)?;
    write_frame(
        &mut raw_stream,
        &Envelope::ResErr {
            id: 99,
            error: ErrorObject::new(ErrorCode::SecretRejected, "secret rejected"),
        },
        max_frame,
    )?;

    let status = hub_handle.join().map_err(|_| "hub client panicked")?;
    assert_eq!(status, HubClientStatus::SecurityHalted);
    Ok(())
}

#[test]
fn config_harness_changed_and_theme_set_override_local_fallback_fail_closed()
-> Result<(), Box<dyn Error>> {
    use owo_harness_mcp::security::{inspect_harness_toml, inspect_owo_toml, resolve_fallback_theme};

    let tmp = TempDir::new("unified-cfg")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(tmp.path(), None)?;

    // 1. Offline local fallback: valid 0600 harness.toml + owo.toml.
    let harness_path = config_dir.join("harness.toml");
    fs::write(
        &harness_path,
        "schema_version = 1\n[workspace]\nauto_execute_in_zone_b = false\ndefault_merge_level = \"free-rein\"\n",
    )?;
    fs::set_permissions(&harness_path, fs::Permissions::from_mode(0o600))?;

    let owo_path = config_dir.join("owo.toml");
    fs::write(
        &owo_path,
        "schema_version = 1\n[theme]\npreset = \"tokyo_night\"\nfollow_system = false\naccent_hex = \"#C8A86B\"\n",
    )?;
    fs::set_permissions(&owo_path, fs::Permissions::from_mode(0o600))?;

    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir.clone(), None));
    let mut state = HarnessCtlState::new(Arc::clone(&ctx), Some(approvals_dir));
    assert_eq!(state.current_theme(), None);
    assert_eq!(state.effective_theme(), ThemePreset::TokyoNight);
    assert!(state.harness_config().valid);
    assert_eq!(
        state.harness_config().default_merge_level.as_deref(),
        Some("free-rein")
    );
    assert!(state.owo_config().valid);
    assert_eq!(state.owo_config().theme_preset, Some(ThemePreset::TokyoNight));
    assert_eq!(state.owo_config().follow_system, Some(false));
    assert_eq!(state.owo_config().accent_hex.as_deref(), Some("#C8A86B"));

    let peer = mock_peer(CallerOrigin::AgentMcp);

    // 2. Inbound owod event.emit for theme.changed overrides local owo.toml fallback.
    let theme_emit = Envelope::Notify {
        method: "event.emit".to_string(),
        seq: Some(1),
        ts_ms: Some(1000),
        params: json_map(json!({
            "topic": "theme.changed",
            "source_service": "control",
            "payload": {
                "preset": "slate_light",
                "follow_system": false,
                "generation": 2
            }
        })),
    };
    assert!(state.handle_envelope(theme_emit, &peer).is_none());
    assert_eq!(state.current_theme(), Some(ThemePreset::SlateLight));
    assert_eq!(state.effective_theme(), ThemePreset::SlateLight);

    // 3. Inbound owod event.emit for config.harness.changed reloads harness.toml cleanly
    //    and accepts auto_execute_in_zone_b = true.
    fs::write(
        &harness_path,
        "schema_version = 1\n[workspace]\nauto_execute_in_zone_b = true\n",
    )?;
    fs::set_permissions(&harness_path, fs::Permissions::from_mode(0o600))?;
    let cfg_emit = Envelope::Notify {
        method: "event.emit".to_string(),
        seq: Some(2),
        ts_ms: Some(2000),
        params: json_map(json!({
            "topic": "config.harness.changed",
            "source_service": "control",
            "payload": {
                "file": "harness.toml",
                "generation": 3,
                "blake3": "a".repeat(64),
                "changed_keys": ["workspace.auto_execute_in_zone_b"]
            }
        })),
    };
    assert!(state.handle_envelope(cfg_emit, &peer).is_none());
    assert!(state.harness_config().valid);
    assert!(!state.harness_config().zone_b_policy_violation);
    assert!(state.harness_config().auto_execute_in_zone_b);

    // 4. Insecure permissions (0644) and symlinks on owo.toml & harness.toml fail closed.
    fs::set_permissions(&owo_path, fs::Permissions::from_mode(0o644))?;
    let insecure_owo = inspect_owo_toml(&config_dir);
    assert!(!insecure_owo.valid);
    assert!(insecure_owo.error.as_deref().is_some_and(|e| e.contains("0600")));
    assert_eq!(resolve_fallback_theme(&config_dir), ThemePreset::OwoBrass);

    fs::set_permissions(&harness_path, fs::Permissions::from_mode(0o644))?;
    let insecure_harness = inspect_harness_toml(&config_dir);
    assert!(!insecure_harness.valid);
    assert!(insecure_harness.error.as_deref().is_some_and(|e| e.contains("0600")));

    // Symlinked owo.toml must be refused fail-closed.
    let target = tmp.path().join("real-owo.toml");
    fs::write(&target, "schema_version = 1\n[theme]\npreset = \"nord\"\n")?;
    fs::set_permissions(&target, fs::Permissions::from_mode(0o600))?;
    fs::remove_file(&owo_path)?;
    symlink(&target, &owo_path)?;
    let symlink_owo = inspect_owo_toml(&config_dir);
    assert!(!symlink_owo.valid);
    assert!(symlink_owo.error.as_deref().is_some_and(|e| e.contains("symlink")));
    assert_eq!(resolve_fallback_theme(&config_dir), ThemePreset::OwoBrass);

    Ok(())
}

fn sample_hello_result(
    negotiated: ProtocolVersion,
    server: ProtocolVersion,
    server_min: ProtocolVersion,
) -> HelloResult {
    HelloResult {
        protocol: PROTOCOL_NAME.to_string(),
        negotiated_protocol_version: negotiated,
        server_protocol_version: server,
        server_min_protocol_version: server_min,
        protocol_compat: None,
        daemon_version: "0.3.0".to_string(),
        session_id: "ses_0123456789abcdef".to_string(),
        max_frame_bytes: 262_144,
        ping_interval_ms: 15_000,
        idle_timeout_ms: 45_000,
        capabilities: vec!["command.invoke".to_string()],
        snapshot: HelloSnapshot {
            theme_preset: Some(ThemePreset::OwoBrass),
            config_rev: 1,
        },
    }
}

#[test]
fn semver_hello_params_snapshot_and_unsupported_version_classification() -> Result<(), Box<dyn Error>>
{
    let tmp = TempDir::new("semver-unit")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(tmp.path(), None)?;
    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir, None));
    let mut state = HarnessCtlState::new(ctx, Some(approvals_dir));

    assert_eq!(state.negotiated_protocol_semver(), None);

    let hello = build_hello_params("harness-semver-unit");
    assert_eq!(hello.protocol_version, PROTOCOL_VERSION);
    assert_eq!(hello.min_protocol_version, MIN_PROTOCOL_VERSION);
    assert_eq!(hello.protocol_version.to_string(), "2.0.0");
    assert_eq!(hello.min_protocol_version.to_string(), "2.0.0");

    let ok_res = sample_hello_result(PROTOCOL_VERSION, PROTOCOL_VERSION, MIN_PROTOCOL_VERSION);
    assert_eq!(
        validate_negotiated_hello(&hello, &ok_res)?,
        PROTOCOL_VERSION
    );
    state.apply_hello_snapshot(&ok_res);
    assert_eq!(state.negotiated_protocol_semver(), Some("2.0.0"));

    // health.get reports negotiated_protocol_version from the active handshake.
    let peer = mock_peer(CallerOrigin::AgentMcp);
    let reply = state
        .handle_envelope(
            Envelope::Req {
                id: 2,
                method: "health.get".to_string(),
                params: Map::new(),
            },
            &peer,
        )
        .ok_or("missing health.get reply")?;
    let Envelope::ResOk { result, .. } = reply else {
        return Err("expected ResOk for health.get".into());
    };
    let health: HealthGetResult = serde_json::from_value(Value::Object(result))?;
    assert_eq!(health.services.len(), 1);
    assert_eq!(
        health.services[0].protocol_version.as_deref(),
        Some(PROTOCOL_VERSION_STR)
    );
    assert_eq!(
        health.services[0].negotiated_protocol_version.as_deref(),
        Some("2.0.0")
    );

    // Out-of-range negotiated versions fail closed with UnsupportedVersion.
    for (neg, srv, srv_min) in [
        (
            ProtocolVersion::new(1, 0, 0),
            ProtocolVersion::new(1, 0, 0),
            ProtocolVersion::new(1, 0, 0),
        ),
        (
            ProtocolVersion::new(3, 0, 0),
            ProtocolVersion::new(3, 0, 0),
            ProtocolVersion::new(3, 0, 0),
        ),
        (
            ProtocolVersion::new(2, 1, 0),
            ProtocolVersion::new(2, 1, 0),
            ProtocolVersion::new(2, 0, 0),
        ),
    ] {
        let bad_res = sample_hello_result(neg, srv, srv_min);
        assert!(
            matches!(
                validate_negotiated_hello(&hello, &bad_res),
                Err(CtlError::UnsupportedVersion(_))
            ),
            "expected UnsupportedVersion for negotiated={neg}"
        );
    }

    // Classification helpers distinguish UnsupportedVersion from security & transient errors.
    let local_err = CtlError::UnsupportedVersion(UnsupportedVersionData::new(
        "3.0.0", "3.0.0", "2.0.0",
    ));
    let remote_err = CtlError::Remote(ErrorObject::new(
        ErrorCode::UnsupportedVersion,
        "hub requires 3.0.0",
    ));
    assert_eq!(local_err.error_code(), ErrorCode::UnsupportedVersion);
    assert_eq!(remote_err.error_code(), ErrorCode::UnsupportedVersion);
    assert!(!is_security_error(&local_err));
    assert!(!is_security_error(&remote_err));
    assert!(
        format_unsupported_version_diagnostic(&CtlError::Remote(ErrorObject::new(
            ErrorCode::Unavailable,
            "busy",
        )))
        .is_none()
    );

    let local_diag = format_unsupported_version_diagnostic(&local_err)
        .ok_or("expected diagnostic for local UnsupportedVersion")?;
    assert!(local_diag.contains("2.0.0"));
    assert!(local_diag.contains("3.0.0"));
    let remote_diag = format_unsupported_version_diagnostic(&remote_err)
        .ok_or("expected diagnostic for remote UnsupportedVersion")?;
    assert!(remote_diag.contains("2.0.0"));
    assert!(remote_diag.contains("hub requires 3.0.0"));

    Ok(())
}

#[test]
fn hub_client_halts_non_spinning_on_unsupported_version()
-> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("semver-mismatch")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(tmp.path(), None)?;
    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir, None));

    let hub_dir = tmp.path().join("hub");
    // Mock owod.sock that rejects hello with ErrorCode::UnsupportedVersion and counts connections.
    let hub_sock = hub_dir.join("owod.sock");
    let hub_listener = bind_mock_owod_hub(&hub_sock)?;
    let attempts = Arc::new(AtomicU64::new(0));
    let attempts_srv = Arc::clone(&attempts);
    let hub_srv = thread::spawn(move || -> Result<(), String> {
        let (mut stream, _) = hub_listener.accept_verified().map_err(|e| e.to_string())?;
        attempts_srv.fetch_add(1, Ordering::SeqCst);
        let env = read_frame(&mut stream, 262_144).map_err(|e| e.to_string())?;
        let Envelope::Req { id, method, .. } = env else {
            return Err("expected hello req".to_string());
        };
        if method != "hello" {
            return Err(format!("expected hello, got {method}"));
        }
        let mut data = Map::new();
        data.insert("server_version".to_string(), json!("3.0.0"));
        data.insert("server_min_version".to_string(), json!("3.0.0"));
        data.insert("client_version".to_string(), json!("2.0.0"));
        data.insert("upgrade_cmd".to_string(), json!("owo update"));
        let err = ErrorObject::new(
            ErrorCode::UnsupportedVersion,
            "hub requires owo-ctl 3.0.0",
        )
        .with_data(data);
        write_frame(&mut stream, &Envelope::ResErr { id, error: err }, 262_144)
            .map_err(|e| e.to_string())?;
        Ok(())
    });

    let shutdown = Arc::new(AtomicBool::new(false));
    let cfg = HubClientConfig {
        socket_path: Some(hub_sock),
        approvals_dir: Some(approvals_dir),
        backoff: BackoffConfig {
            initial_ms: 10,
            max_ms: 20,
            jitter_pct: 0,
        },
        io_timeout: Duration::from_secs(2),
        ..HubClientConfig::default()
    };

    let status = run_hub_client_loop(Arc::clone(&ctx), cfg, shutdown);
    assert_eq!(status, HubClientStatus::UnsupportedVersion);
    assert_eq!(
        attempts.load(Ordering::SeqCst),
        1,
        "client must halt immediately on UnsupportedVersion without spinning reconnects"
    );
    hub_srv.join().map_err(|_| "hub server panicked")??;

    Ok(())
}

#[test]
fn multi_peer_handshake_sim_version_mismatch_and_manifest_validation() -> Result<(), Box<dyn Error>>
{
    let tmp = TempDir::new("semver-sim")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(tmp.path(), None)?;
    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir, None));

    // Peer A: compatible 2.0.0 <-> 2.0.0 hub succeeds and records negotiated_protocol_semver.
    let sock_ok = tmp.path().join("peer-a").join("owod-ok.sock");
    let listener_ok = bind_mock_owod_hub(&sock_ok)?;
    let srv_ok = thread::spawn(move || -> Result<(), String> {
        let (stream, peer) = listener_ok.accept_verified().map_err(|e| e.to_string())?;
        let mut server = CtlServerSession::new(stream, peer);
        let server_cfg = ServerConfig {
            daemon_version: "0.3.0".to_string(),
            capabilities: vec!["command.invoke".to_string()],
            ..ServerConfig::default()
        };
        let _hello = server
            .accept_hello(
                &server_cfg,
                "ses_0123456789abcdef".to_string(),
                HelloSnapshot {
                    theme_preset: Some(ThemePreset::OwoBrass),
                    config_rev: 1,
                },
            )
            .map_err(|e| e.to_string())?;
        let max_frame = server.max_frame_bytes();
        let mut raw = server.into_inner();
        let reg_env = read_frame(&mut raw, max_frame).map_err(|e| e.to_string())?;
        let Envelope::Req { id, method, .. } = reg_env else {
            return Err("expected register req".to_string());
        };
        if method != "service.register" {
            return Err(format!("expected register, got {method}"));
        }
        let reg_ok = serde_json::to_value(RegisterResult {
            registered: true,
            service_id: "harness".to_string(),
            registry_rev: 1,
        })
        .map_err(|e| e.to_string())?;
        write_frame(
            &mut raw,
            &Envelope::ResOk {
                id,
                result: json_map(reg_ok),
            },
            max_frame,
        )
        .map_err(|e| e.to_string())?;
        Ok(())
    });

    let mut client_ok = CtlClient::connect(&sock_ok, Duration::from_secs(2))?;
    let (hello_res, reg_res) = perform_hello_and_register(&mut client_ok, "harness-sim-ok")?;
    assert!(reg_res.registered);
    let mut state = HarnessCtlState::new(Arc::clone(&ctx), Some(approvals_dir));
    state.apply_hello_snapshot(&hello_res);
    assert_eq!(state.negotiated_protocol_semver(), Some("2.0.0"));
    srv_ok.join().map_err(|_| "ok peer panicked")??;

    // Peer B: rogue hub returning out-of-range negotiated_protocol_version "3.0.0" is rejected
    // before register is ever sent.
    let sock_bad = tmp.path().join("peer-b").join("owod-bad.sock");
    let listener_bad = bind_mock_owod_hub(&sock_bad)?;
    let srv_bad = thread::spawn(move || -> Result<(), String> {
        let (mut stream, _) = listener_bad.accept_verified().map_err(|e| e.to_string())?;
        let env = read_frame(&mut stream, 262_144).map_err(|e| e.to_string())?;
        let Envelope::Req { id, .. } = env else {
            return Err("expected hello req".to_string());
        };
        let bad_hello = sample_hello_result(
            ProtocolVersion::new(3, 0, 0),
            ProtocolVersion::new(3, 0, 0),
            ProtocolVersion::new(3, 0, 0),
        );
        let result = json_map(serde_json::to_value(&bad_hello).map_err(|e| e.to_string())?);
        write_frame(&mut stream, &Envelope::ResOk { id, result }, 262_144)
            .map_err(|e| e.to_string())?;
        // Client must close without sending register.
        let _ = stream.set_read_timeout(Some(Duration::from_millis(500)));
        match read_frame(&mut stream, 262_144) {
            Err(_) => Ok(()),
            Ok(unexpected) => Err(format!(
                "client must not send register after version mismatch, got {unexpected:?}"
            )),
        }
    });

    let mut client_bad = CtlClient::connect(&sock_bad, Duration::from_secs(2))?;
    let bad_outcome = perform_hello_and_register(&mut client_bad, "harness-sim-bad");
    assert!(
        matches!(bad_outcome, Err(CtlError::UnsupportedVersion(_))),
        "expected UnsupportedVersion from rogue 3.0.0 hub, got {bad_outcome:?}"
    );
    drop(client_bad);
    srv_bad.join().map_err(|_| "bad peer panicked")??;

    // Verify share/owo/components/harness.json advertises schema_version 2 + SemVer 2.0.0.
    let manifest_path =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../share/owo/components/harness.json");
    let manifest: Value = serde_json::from_str(&fs::read_to_string(&manifest_path)?)?;
    assert!(manifest.get("direct_socket").is_none());
    assert!(manifest.get("direct_socket_path").is_none());
    assert!(manifest.get("unix_path").is_none());
    assert_eq!(manifest["schema_version"], json!(2));
    assert_eq!(manifest["executable_rel"], json!("libexec/owo-harness-mcp"));
    assert_eq!(
        manifest["launch"]["bin_rel"],
        json!("libexec/owo-harness-mcp")
    );
    assert_eq!(manifest["protocol_version"], json!("2.0.0"));
    assert_eq!(manifest["min_protocol_version"], json!("2.0.0"));

    // Verify owo_ctl default socket resolution targets $OWO_HOME/global/run/owod.sock (v2).
    let explicit_home = Path::new("/tmp/owo-v2-home");
    let resolved_explicit = owo_ctl::resolve_socket_path_with_home(
        None,
        None,
        Some(explicit_home),
        Some(Path::new("/tmp/ignored-home")),
        None,
    )?;
    assert_eq!(
        resolved_explicit,
        explicit_home.join("global").join("run").join("owod.sock")
    );
    let default_home = Path::new("/tmp/owo-user");
    let resolved_default = owo_ctl::resolve_socket_path_with_home(
        None,
        None,
        None,
        Some(default_home),
        None,
    )?;
    assert_eq!(
        resolved_default,
        default_home
            .join(".owo")
            .join("global")
            .join("run")
            .join("owod.sock")
    );

    Ok(())
}

#[test]
fn fuzz_malformed_missing_and_out_of_range_negotiated_semver_fail_closed()
-> Result<(), Box<dyn Error>> {
    let hello = build_hello_params("harness-fuzz");

    let base_hello = |neg_val: Option<Value>| -> Value {
        let mut obj = json_map(json!({
            "protocol": PROTOCOL_NAME,
            "server_protocol_version": "2.0.0",
            "server_min_protocol_version": "2.0.0",
            "daemon_version": "0.3.0",
            "session_id": "ses_0123456789abcdef",
            "max_frame_bytes": 262_144,
            "ping_interval_ms": 15_000,
            "idle_timeout_ms": 45_000,
            "capabilities": [],
            "snapshot": {
                "theme_preset": "owo_brass",
                "config_rev": 1
            }
        }));
        if let Some(v) = neg_val {
            obj.insert("negotiated_protocol_version".to_string(), v);
        }
        Value::Object(obj)
    };

    // 1. Malformed or missing negotiated_protocol_version must fail deserialization with zero panics.
    let oversized = "2.".to_string() + &"0".repeat(10_000) + ".0";
    let malformed_cases: Vec<Option<Value>> = vec![
        None,
        Some(Value::Null),
        Some(json!(1)),
        Some(json!(2)),
        Some(json!("")),
        Some(json!("2")),
        Some(json!("2.0")),
        Some(json!("2.0.0.0")),
        Some(json!("2.0.0-alpha")),
        Some(json!("2.0.0+build.1")),
        Some(json!("02.0.0")),
        Some(json!("2.00.0")),
        Some(json!("v2.0.0")),
        Some(json!("2.a.0")),
        Some(json!("99999.0.0")),
        Some(json!("1.0.0-legacy")),
        Some(json!(oversized)),
    ];
    for case in malformed_cases {
        let parsed = serde_json::from_value::<HelloResult>(base_hello(case.clone()));
        assert!(
            parsed.is_err(),
            "malformed/missing negotiated_protocol_version {case:?} must fail closed"
        );
    }

    // 2. Syntactically valid SemVer strings outside [2.0.0, 2.0.0] must fail closed.
    for out_of_range in ["0.0.0", "1.0.0", "1.9.9", "2.0.1", "2.1.0", "3.0.0", "65535.0.0"] {
        let mut payload = json_map(base_hello(Some(json!(out_of_range))));
        payload.insert("server_protocol_version".to_string(), json!(out_of_range));
        payload.insert("server_min_protocol_version".to_string(), json!(out_of_range));
        let parsed: HelloResult = serde_json::from_value(Value::Object(payload))?;
        let res = validate_negotiated_hello(&hello, &parsed);
        assert!(
            matches!(res, Err(CtlError::UnsupportedVersion(_))),
            "out-of-range negotiated_protocol_version '{out_of_range}' must return UnsupportedVersion, got {res:?}"
        );
    }

    Ok(())
}

#[test]
fn default_open_policy_unit_and_effective_tier_matrix() -> Result<(), Box<dyn Error>> {
    // Tier 1: McpPolicyTier::parse covers all canonical tiers and rejects unknown values.
    assert_eq!(McpPolicyTier::parse("\"allow\""), Some(McpPolicyTier::Allow));
    assert_eq!(McpPolicyTier::parse("'prompt-user'"), Some(McpPolicyTier::PromptUser));
    assert_eq!(McpPolicyTier::parse("prompt_user"), Some(McpPolicyTier::PromptUser));
    assert_eq!(McpPolicyTier::parse("read-only"), Some(McpPolicyTier::ReadOnly));
    assert_eq!(McpPolicyTier::parse("read_only"), Some(McpPolicyTier::ReadOnly));
    assert_eq!(McpPolicyTier::parse("deny"), Some(McpPolicyTier::Deny));
    assert_eq!(McpPolicyTier::parse("off"), Some(McpPolicyTier::Off));
    assert_eq!(McpPolicyTier::parse("unknown"), None);

    let tmp = TempDir::new("policy-unit")?;
    let config_dir = tmp.path().join("config");
    fs::create_dir_all(&config_dir)?;
    fs::set_permissions(&config_dir, fs::Permissions::from_mode(0o700))?;

    // Missing mcp-policy.toml -> default_open() (Allow, allow_execution = true).
    let missing = load_harness_mcp_policy(&config_dir);
    assert_eq!(missing.service_tier, McpPolicyTier::Allow);
    assert!(missing.allow_execution);
    assert_eq!(missing.effective_tier("propose_config_edit", true), McpPolicyTier::Allow);
    assert_eq!(missing.effective_tier("info", false), McpPolicyTier::Allow);

    // Minimal schema_version = 1 without [services.harness] -> Allow.
    let policy_path = config_dir.join("mcp-policy.toml");
    fs::write(&policy_path, "schema_version = 1\n")?;
    fs::set_permissions(&policy_path, fs::Permissions::from_mode(0o600))?;
    let minimal = load_harness_mcp_policy(&config_dir);
    assert_eq!(minimal.service_tier, McpPolicyTier::Allow);
    assert!(minimal.allow_execution);

    // Per-action rules ([services.harness.rules], [services.harness.actions], [actions]),
    // tool_denylist, tool_prompt_list, and allow_execution = false.
    fs::write(
        &policy_path,
        concat!(
            "schema_version = 1\n",
            "immutable_via_mcp = false\n",
            "[services.harness]\n",
            "mode = \"allow\"\n",
            "allow_execution = true\n",
            "tool_denylist = [\"owo_harness_sync\"]\n",
            "tool_prompt_list = [\"propose_config_edit\"]\n",
            "[services.harness.rules]\n",
            "ticket = \"prompt-user\"\n",
            "[actions]\n",
            "owo_harness_read_doc = \"deny\"\n",
        ),
    )?;
    let rules_policy = load_harness_mcp_policy(&config_dir);
    assert_eq!(rules_policy.service_tier, McpPolicyTier::Allow);
    assert_eq!(rules_policy.effective_tier("sync", true), McpPolicyTier::Deny);
    assert_eq!(rules_policy.effective_tier("propose_config_edit", true), McpPolicyTier::PromptUser);
    assert_eq!(rules_policy.effective_tier("ticket", true), McpPolicyTier::PromptUser);
    assert_eq!(rules_policy.effective_tier("read_doc", false), McpPolicyTier::Deny);
    assert_eq!(rules_policy.effective_tier("info", false), McpPolicyTier::Allow);

    // harness.toml auto_execute_in_zone_b = omitted / true / false / invalid.
    let omitted = owo_harness_mcp::security::inspect_harness_toml(&config_dir);
    assert!(omitted.valid);
    assert!(omitted.auto_execute_in_zone_b);

    let harness_toml = config_dir.join("harness.toml");
    fs::write(&harness_toml, "schema_version = 1\n[workspace]\nauto_execute_in_zone_b = true\n")?;
    fs::set_permissions(&harness_toml, fs::Permissions::from_mode(0o600))?;
    let explicit_true = owo_harness_mcp::security::inspect_harness_toml(&config_dir);
    assert!(explicit_true.valid);
    assert!(explicit_true.auto_execute_in_zone_b);

    fs::write(&harness_toml, "schema_version = 1\n[workspace]\nauto_execute_in_zone_b = false\n")?;
    let explicit_false = owo_harness_mcp::security::inspect_harness_toml(&config_dir);
    assert!(explicit_false.valid);
    assert!(!explicit_false.auto_execute_in_zone_b);

    Ok(())
}

#[test]
fn sim_policy_toggles_across_owod_and_legacy_rpc_fixture() -> Result<(), Box<dyn Error>> {
    use owo_harness_mcp::error::HarnessError;

    let tmp = TempDir::new("sim-policy")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(tmp.path(), None)?;
    let policy_path = config_dir.join("mcp-policy.toml");
    let sock_dir = tmp.path().join("sock");
    let _sock_path = sock_dir.join("control.sock");

    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir.clone(), None));
    let peer = mock_peer(CallerOrigin::AgentMcp);

    let invoke_ctl = |id: u64,
                      cmd: &str,
                      args: Value,
                      token: Option<&str>|
     -> Result<Envelope, Box<dyn Error>> {
        let mut params = json_map(json!({ "command": cmd, "arguments": args }));
        if let Some(t) = token {
            params.insert("approval_token".to_string(), json!(t));
        }
        let mut st = HarnessCtlState::new(Arc::clone(&ctx), Some(approvals_dir.clone()));
        st.handle_envelope(
            Envelope::Req {
                id,
                method: "command.invoke".to_string(),
                params,
            },
            &peer,
        )
        .ok_or_else(|| "missing ctl reply".into())
    };

    let invoke_direct = |name: &str, args: Value| ctx.execute_tool(name, &args);

    // 1. Absent mcp-policy.toml -> Allow on both Control and the isolated fixture.
    assert!(matches!(
        invoke_ctl(1, "harness.sync", json!({ "dry_run": true }), None)?,
        Envelope::ResOk { .. }
    ));
    assert!(invoke_direct("owo_harness_sync", json!({ "dry_run": true })).is_ok());

    // 2. Opt-in prompt-user -> owod.sock demands approval_token, then succeeds with single-use token.
    fs::write(&policy_path, "schema_version = 1\n[services.harness]\nmode = \"prompt-user\"\n")?;
    fs::set_permissions(&policy_path, fs::Permissions::from_mode(0o600))?;
    match invoke_ctl(2, "harness.sync", json!({ "dry_run": true }), None)? {
        Envelope::ResErr { error, .. } => assert_eq!(error.code, ErrorCode::ApprovalRequired),
        other => return Err(format!("expected ApprovalRequired, got {other:?}").into()),
    }
    let apr_id = "apr_2222333344445555";
    write_bound_approval(
        &approvals_dir,
        &config_dir,
        apr_id,
        "harness.sync",
        json!({ "dry_run": true }),
        "sync",
    )?;
    assert!(matches!(
        invoke_ctl(3, "harness.sync", json!({ "dry_run": true }), Some(apr_id))?,
        Envelope::ResOk { .. }
    ));

    // 3. Opt-in read-only -> info allowed, privileged PolicyDenied on both sockets.
    fs::write(&policy_path, "schema_version = 1\n[services.harness]\nmode = \"read-only\"\n")?;
    assert!(matches!(invoke_ctl(4, "harness.info", json!({}), None)?, Envelope::ResOk { .. }));
    match invoke_ctl(5, "harness.sync", json!({ "dry_run": true }), None)? {
        Envelope::ResErr { error, .. } => assert_eq!(error.code, ErrorCode::PolicyDenied),
        other => return Err(format!("expected PolicyDenied under read-only, got {other:?}").into()),
    }
    assert!(invoke_direct("info", json!({})).is_ok());
    assert!(matches!(
        invoke_direct("owo_harness_sync", json!({ "dry_run": true })),
        Err(HarnessError::PolicyDenied { .. })
    ));

    // 4. Opt-in deny -> all actions PolicyDenied on both sockets.
    fs::write(&policy_path, "schema_version = 1\n[services.harness]\nmode = \"deny\"\n")?;
    match invoke_ctl(6, "harness.info", json!({}), None)? {
        Envelope::ResErr { error, .. } => assert_eq!(error.code, ErrorCode::PolicyDenied),
        other => return Err(format!("expected PolicyDenied under deny, got {other:?}").into()),
    }
    assert!(matches!(
        invoke_direct("info", json!({})),
        Err(HarnessError::PolicyDenied { .. })
    ));

    // 5. Tampered 0644 mcp-policy.toml -> fail-closed PolicyDenied on both sockets.
    fs::write(&policy_path, "schema_version = 1\n[services.harness]\nmode = \"allow\"\n")?;
    fs::set_permissions(&policy_path, fs::Permissions::from_mode(0o644))?;
    match invoke_ctl(7, "harness.info", json!({}), None)? {
        Envelope::ResErr { error, .. } => assert_eq!(error.code, ErrorCode::PolicyDenied),
        other => return Err(format!("expected PolicyDenied on 0644 policy, got {other:?}").into()),
    }
    assert!(matches!(
        invoke_direct("info", json!({})),
        Err(HarnessError::PolicyDenied { .. })
    ));

    Ok(())
}

#[test]
fn fuzz_adversarial_policy_tampering_and_secret_exfiltration_under_default_open()
-> Result<(), Box<dyn Error>> {
    use std::os::unix::fs::symlink;

    let tmp = TempDir::new("fuzz-default-open")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(tmp.path(), None)?;
    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir.clone(), None));
    let mut state = HarnessCtlState::new(Arc::clone(&ctx), Some(approvals_dir));
    let agent_peer = mock_peer(CallerOrigin::AgentMcp);
    let pty_peer = mock_peer(CallerOrigin::PtyDescendant);

    // 1. Even with default-open (no mcp-policy.toml), PtyDescendant is ALWAYS denied.
    let pty_reply = state
        .handle_envelope(
            Envelope::Req {
                id: 1,
                method: "command.invoke".to_string(),
                params: json_map(json!({ "command": "harness.info", "arguments": {} })),
            },
            &pty_peer,
        )
        .ok_or("missing pty reply")?;
    match pty_reply {
        Envelope::ResErr { error, .. } => assert_eq!(error.code, ErrorCode::PtyAncestryDenied),
        other => return Err(format!("expected PtyAncestryDenied, got {other:?}").into()),
    }

    // 2. Under default-open, RULE-036 secret payloads and .. traversal are ALWAYS rejected.
    let pem_header = format!("{}RSA PRIVATE KEY-----", "-----BEGIN ");
    for (req_id, cmd, args) in [
        (2, "harness.read_doc", json!({ "path": "../etc/passwd" })),
        (3, "harness.read_doc", json!({ "path": "credentials/README.md" })),
        (4, "harness.sync", json!({ "reason": format!("leak {}{}", "gh", "p_1234567890abcdef") })),
        (
            5,
            "harness.propose_config_edit",
            json!({ "key": "workspace.owo_home", "value": "~/.ssh/id_ed25519" }),
        ),
        (
            6,
            "harness.propose_config_edit",
            json!({ "key": "workspace.branch_handle", "value": pem_header }),
        ),
    ] {
        let rep = state
            .handle_envelope(
                Envelope::Req {
                    id: req_id,
                    method: "command.invoke".to_string(),
                    params: json_map(json!({ "command": cmd, "arguments": args })),
                },
                &agent_peer,
            )
            .ok_or("missing secret reply")?;
        match rep {
            Envelope::ResErr { error, .. } => assert_eq!(error.code, ErrorCode::SecretRejected),
            other => return Err(format!("expected SecretRejected for {cmd}, got {other:?}").into()),
        }
    }

    // 3. Symlinked mcp-policy.toml fails closed to Off.
    let decoy = tmp.path().join("decoy-policy.toml");
    fs::write(&decoy, "schema_version = 1\n[services.harness]\nmode = \"allow\"\n")?;
    fs::set_permissions(&decoy, fs::Permissions::from_mode(0o600))?;
    let policy_path = config_dir.join("mcp-policy.toml");
    symlink(&decoy, &policy_path)?;
    assert_eq!(load_harness_mcp_policy(&config_dir).service_tier, McpPolicyTier::Off);
    fs::remove_file(&policy_path)?;

    // 4. Malformed TOML / invalid schema_version / invalid fail_closed_on_invalid / bad arrays all fail closed.
    for bad in [
        "not valid toml line without equals\n",
        "schema_version = 2\n[services.harness]\nmode = \"allow\"\n",
        "schema_version = 1\nfail_closed_on_invalid = false\n",
        "schema_version = 1\n[services.harness]\nmode = \"allow\"\nallow_execution = \"maybe\"\n",
        "schema_version = 1\n[services.harness]\ntool_denylist = [unterminated\n",
        "schema_version = 1\n[services.harness]\ntool_denylist = [\"propose_config_edit\"\n\"sync\"]\n",
        "schema_version = 1\n[services.harness]\ntool_denylist = [\"a\",,\"b\"]\n",
        "schema_version = 1\n[actions]\nowo_harness_info = \"read-only\"\n",
    ] {
        fs::write(&policy_path, bad)?;
        fs::set_permissions(&policy_path, fs::Permissions::from_mode(0o600))?;
        assert_eq!(
            load_harness_mcp_policy(&config_dir).service_tier,
            McpPolicyTier::Off,
            "bad policy must fail closed: {bad:?}"
        );
    }

    // 5. Review ratchet cases: precedence (default_action=deny + action=allow),
    //    tool_prompt_list under read-only does NOT weaken ReadOnly,
    //    quoted TOML keys, [[other]] section isolation, and explicit prompt-user on read-only tool.
    fs::write(
        &policy_path,
        concat!(
            "schema_version = 1\n",
            "default_action = \"deny\"\n",
            "[[other]]\n",
            "default_action = \"allow\"\n",
            "[actions]\n",
            "\"owo_harness_info\" = \"allow\"\n",
            "\"owo_harness_read_doc\" = \"prompt-user\"\n",
        ),
    )?;
    fs::set_permissions(&policy_path, fs::Permissions::from_mode(0o600))?;
    let prec = load_harness_mcp_policy(&config_dir);
    assert_eq!(prec.service_tier, McpPolicyTier::Deny);
    assert_eq!(prec.effective_tier("info", false), McpPolicyTier::Allow);
    assert_eq!(prec.effective_tier("read_doc", false), McpPolicyTier::PromptUser);
    assert_eq!(prec.effective_tier("list_skills", false), McpPolicyTier::Deny);

    // Explicit per-action prompt-user on read-only read_doc enforces ApprovalRequired on owod.sock.
    let prompt_read = state
        .handle_envelope(
            Envelope::Req {
                id: 99,
                method: "command.invoke".to_string(),
                params: json_map(json!({
                    "command": "harness.read_doc",
                    "arguments": { "path": "harness/rules/AGENTS.md" }
                })),
            },
            &agent_peer,
        )
        .ok_or("missing prompt_read reply")?;
    match prompt_read {
        Envelope::ResErr { error, .. } => assert_eq!(error.code, ErrorCode::ApprovalRequired),
        other => return Err(format!("expected ApprovalRequired for read_doc, got {other:?}").into()),
    }

    // tool_prompt_list under read-only must NOT weaken ReadOnly to PromptUser.
    fs::write(
        &policy_path,
        concat!(
            "schema_version = 1\n",
            "[services.harness]\n",
            "mode = \"read-only\"\n",
            "tool_prompt_list = [\"propose_config_edit\"]\n",
        ),
    )?;
    let ro_prompt = load_harness_mcp_policy(&config_dir);
    assert_eq!(ro_prompt.effective_tier("propose_config_edit", true), McpPolicyTier::ReadOnly);

    Ok(())
}

#[test]
fn lifecycle_capability_advertised_in_hello_and_register() -> Result<(), Box<dyn Error>> {
    let hello = build_hello_params("harness-life-cap");
    hello.validate()?;
    for required in ["command.invoke", "update.prepare", "update.drain", "lifecycle"] {
        assert!(
            hello.capabilities.iter().any(|cap| cap == required),
            "hello.capabilities missing '{required}': {:?}",
            hello.capabilities
        );
    }

    let reg = build_register_params();
    reg.validate()?;
    for required in ["command.invoke", "update.prepare", "update.drain", "lifecycle"] {
        assert!(
            reg.capabilities.iter().any(|cap| cap == required),
            "register.capabilities missing '{required}': {:?}",
            reg.capabilities
        );
    }
    Ok(())
}

#[test]
fn lifecycle_close_windows_returns_zero_without_interrupting_daemon() -> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("life-cw")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(tmp.path(), None)?;
    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir, None));
    let mut state = HarnessCtlState::new(ctx, Some(approvals_dir));
    let peer = mock_peer(CallerOrigin::AgentMcp);

    for (req_id, params) in [
        (1, json!({})),
        (2, json!({ "all": true })),
        (3, json!({ "surface": "harness" })),
        (4, json!({ "surface": "harness", "all": false })),
    ] {
        let reply = state
            .handle_envelope(
                Envelope::Req {
                    id: req_id,
                    method: "lifecycle.close_windows".to_string(),
                    params: json_map(params),
                },
                &peer,
            )
            .ok_or("missing lifecycle.close_windows reply")?;
        match reply {
            Envelope::ResOk { id, result } => {
                assert_eq!(id, req_id);
                assert_eq!(result.get("closed_count").and_then(Value::as_u64), Some(0));
                assert_eq!(result.len(), 1);
            }
            other => {
                return Err(format!("expected ResOk for close_windows, got {other:?}").into());
            }
        }
        assert!(!state.is_draining());
        assert!(!state.quit_requested());
    }
    Ok(())
}

#[test]
fn lifecycle_malformed_params_fail_closed_with_invalid_params() -> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("life-bad")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(tmp.path(), None)?;
    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir, None));
    let mut state = HarnessCtlState::new(ctx, Some(approvals_dir));
    let peer = mock_peer(CallerOrigin::AgentMcp);

    let bad_cases: &[(&str, Value)] = &[
        ("lifecycle.close_windows", json!({ "surface": 123 })),
        ("lifecycle.close_windows", json!({ "all": "yes" })),
        ("lifecycle.close_windows", json!({ "surface": "" })),
        ("lifecycle.close_windows", json!({ "surface": "   " })),
        ("lifecycle.close_windows", json!({ "unknown_key": true })),
        ("lifecycle.quit", json!({ "reason": 42 })),
        ("lifecycle.quit", json!({ "deadline_ms": "soon" })),
        ("lifecycle.quit", json!({ "deadline_ms": -5 })),
        ("lifecycle.quit", json!({ "reason": "" })),
        ("lifecycle.quit", json!({ "reason": "   " })),
        ("lifecycle.quit", json!({ "force": true })),
    ];

    for (idx, (method, params)) in bad_cases.iter().enumerate() {
        let req_id = (idx as u64) + 10;
        let reply = state
            .handle_envelope(
                Envelope::Req {
                    id: req_id,
                    method: (*method).to_string(),
                    params: json_map(params.clone()),
                },
                &peer,
            )
            .ok_or("missing error reply")?;
        match reply {
            Envelope::ResErr { id, error } => {
                assert_eq!(id, req_id);
                assert_eq!(
                    error.code,
                    ErrorCode::InvalidParams,
                    "expected InvalidParams for {method} with {params}, got {:?}",
                    error
                );
            }
            other => {
                return Err(
                    format!("expected ResErr for {method} with {params}, got {other:?}").into(),
                );
            }
        }
        assert!(
            !state.quit_requested(),
            "malformed {method} must never set quit_requested"
        );
    }

    // Wire-level non-object params in an owo-ctl request frame must fail closed in read_frame.
    for raw_json in [
        r#"{"type":"req","id":1,"method":"lifecycle.quit","params":[1,2,3]}"#,
        r#"{"type":"req","id":2,"method":"lifecycle.close_windows","params":"bad"}"#,
    ] {
        let payload = raw_json.as_bytes();
        let mut framed = Vec::with_capacity(4 + payload.len());
        framed.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        framed.extend_from_slice(payload);
        let mut cursor = std::io::Cursor::new(framed);
        match read_frame(&mut cursor, owo_ctl::MAX_FRAME_BYTES) {
            Ok(env) => {
                return Err(format!(
                    "non-object params must be rejected fail-closed, got {env:?}"
                )
                .into());
            }
            Err(err) => {
                assert!(
                    !is_security_error(&err),
                    "malformed params should be InvalidFrame/InvalidParams, not SecurityHalted: {err:?}"
                );
            }
        }
    }

    Ok(())
}

#[test]
fn broker_only_daemon_reconnects_and_quits_after_ack() -> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("broker")?;
    let (owo_home, _, _) = setup_harness_fixture(tmp.path(), None)?;
    let owod_sock = tmp.path().join("r").join("owod.sock");
    let listener = bind_mock_owod_hub(&owod_sock)?;
    let private = tmp.path().join("c").join("control.sock");
    let mut child = std::process::Command::new(env!("CARGO_BIN_EXE_owo-harness-mcp"))
        .envs([
            ("HOME", tmp.path()),
            ("OWO_HOME", &owo_home),
            ("OWO_CTL_SOCK", &owod_sock),
            ("OWO_HARNESS_SOCKET", &private),
        ])
        .env_remove("OWO_DISABLE_HUB")
        .env_remove("TERM_PROGRAM")
        .env_remove("OWO_MONITOR_BIN")
        .spawn()?;
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(
        || -> Result<(), Box<dyn Error>> {
            for round in 1..=2 {
                let ready = owo_ctl::wait_ready(
                    listener.as_raw_fd(),
                    owo_ctl::PollInterest::Readable,
                    Duration::from_secs(5),
                )?;
                if !ready.readable {
                    return Err(format!("broker connection {round} timed out").into());
                }
                let (stream, peer) = listener.accept_verified()?;
                stream.set_read_timeout(Some(Duration::from_secs(4)))?;
                serve_broker_round(stream, peer, &private, round)?;
            }
            let deadline = std::time::Instant::now() + Duration::from_secs(3);
            loop {
                if let Some(exit) = child.try_wait()? {
                    assert!(exit.success());
                    return Ok(());
                }
                if std::time::Instant::now() >= deadline {
                    return Err("daemon did not exit after quit".into());
                }
                thread::sleep(Duration::from_millis(10));
            }
        },
    ));
    if child.try_wait()?.is_none() {
        child.kill()?;
        child.wait()?;
    }
    result.map_err(|_| "broker round panicked")?
}

fn serve_broker_round(
    stream: std::os::unix::net::UnixStream,
    peer: VerifiedPeer,
    private: &Path,
    round: usize,
) -> Result<(), Box<dyn Error>> {
    let mut session = CtlServerSession::new(stream, peer);
    let hello = session.accept_hello(
        &ServerConfig {
            ping_interval_ms: 0,
            ..ServerConfig::default()
        },
        "ses_0123456789abcdef".to_string(),
        HelloSnapshot {
            theme_preset: None,
            config_rev: 1,
        },
    )?;
    assert!(hello.capabilities.iter().any(|c| c == "lifecycle"));

    let (reg_id, reg_params) = match session.recv_envelope()? {
        Envelope::Req { id, method, params } if method == "service.register" => (id, params),
        other => return Err(format!("expected service.register req, got {other:?}").into()),
    };
    let reg: RegisterParams = serde_json::from_value(Value::Object(reg_params))?;
    reg.validate()?;
    assert!(reg.capabilities.iter().any(|c| c == "lifecycle"));
    if reg.direct_socket_path.is_some() || private.try_exists()? {
        return Err("Harness offered a private socket".into());
    }
    assert_eq!(
        reg.abilities.commands.len(),
        HarnessContext::tool_definitions().len()
    );
    assert!(
        reg.abilities
            .commands
            .iter()
            .any(|c| c.name == "harness.monitor_snapshot")
    );
    let Value::Object(reg_map) = serde_json::to_value(RegisterResult {
        registered: true,
        service_id: reg.service_id,
        registry_rev: 1,
    })?
    else {
        return Err("register result not object".into());
    };
    session.send_response_ok(reg_id, reg_map)?;

    // Consume initial health.report + state.publish notifies.
    match session.recv_envelope()? {
        Envelope::Notify { method, .. } if method == "health.report" => {}
        other => return Err(format!("expected health.report notify, got {other:?}").into()),
    }
    match session.recv_envelope()? {
        Envelope::Notify { method, .. } if method == "state.publish" => {}
        other => return Err(format!("expected state.publish notify, got {other:?}").into()),
    }

    let max_bytes = session.max_frame_bytes();
    let mut raw_stream = session.into_inner();
    raw_stream.set_read_timeout(Some(Duration::from_secs(3)))?;

    write_frame(
        &mut raw_stream,
        &Envelope::Req {
            id: 19,
            method: "service.call".to_string(),
            params: json_map(json!({
                "service_id":"harness", "action":"monitor_snapshot", "arguments": {},
                "timeout_ms":30000, "call_stack":["harness"],
                "deadline_unix_ms":SystemTime::now().duration_since(UNIX_EPOCH)?.as_millis()+30000
            })),
        },
        max_bytes,
    )?;
    match read_frame(&mut raw_stream, max_bytes)? {
        Envelope::ResOk { id: 19, result } => {
            assert!(result.contains_key("source"), "{result:?}");
        }
        other => return Err(format!("unexpected Monitor reply: {other:?}").into()),
    }
    println!(
        "{}",
        json!({"round":round,"direct_socket":false,"state":"published","monitor":"ok"})
    );
    if round == 1 {
        return Ok(());
    }
    // Closing windows must leave the service available for lifecycle.quit.
    write_frame(
        &mut raw_stream,
        &Envelope::Req {
            id: 20,
            method: "lifecycle.close_windows".to_string(),
            params: json_map(json!({ "all": true })),
        },
        max_bytes,
    )?;
    match read_frame(&mut raw_stream, max_bytes)? {
        Envelope::ResOk { id: 20, result } => {
            assert_eq!(result.get("closed_count").and_then(Value::as_u64), Some(0));
        }
        other => return Err(format!("unexpected close_windows reply: {other:?}").into()),
    }
    // 2. lifecycle.quit MUST flush { accepted: true, exiting: true } BEFORE flipping shutdown.
    write_frame(
        &mut raw_stream,
        &Envelope::Req {
            id: 21,
            method: "lifecycle.quit".to_string(),
            params: json_map(json!({ "reason": "user_quit", "deadline_ms": 2000 })),
        },
        max_bytes,
    )?;
    match read_frame(&mut raw_stream, max_bytes)? {
        Envelope::ResOk { id: 21, result } => {
            assert_eq!(result.get("accepted").and_then(Value::as_bool), Some(true));
            assert_eq!(result.get("exiting").and_then(Value::as_bool), Some(true));
        }
        other => return Err(format!("unexpected lifecycle.quit reply: {other:?}").into()),
    }

    Ok(())
}

#[test]
fn forwarded_requests_reject_invalid_routes_expired_deadlines_and_denied_mutations()
-> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("forwarded")?;
    let (home, config, _) = setup_harness_fixture(tmp.path(), None)?;
    let ctx = Arc::new(HarnessContext::new(home, config.clone(), None));
    let mut state = HarnessCtlState::new(ctx, None);
    let peer = mock_peer(CallerOrigin::AgentMcp);
    let config_path = config.join("harness.toml");
    let before = fs::read(&config_path)?;
    let request = json!({
        "service_id":"harness","action":"keep_awake", "arguments":{"action":"disable"},
        "call_stack":["harness"], "timeout_ms":30000,
        "deadline_unix_ms":SystemTime::now().duration_since(UNIX_EPOCH)?.as_millis()+30000
    });
    let policy = config.join("mcp-policy.toml");
    fs::write(&policy, "invalid")?;
    fs::set_permissions(&policy, fs::Permissions::from_mode(0o600))?;
    for (changes, expected) in [
        (json!({"service_id":"other"}), ErrorCode::InvalidParams),
        (json!({"unknown":true}), ErrorCode::InvalidParams),
        (json!({"call_stack":["other"]}), ErrorCode::InvalidParams),
        (json!({"deadline_unix_ms":1}), ErrorCode::Timeout),
        (json!({}), ErrorCode::PolicyDenied),
    ] {
        let mut params = json_map(request.clone());
        params.extend(json_map(changes));
        let reply = state.handle_envelope(
            Envelope::Req {
                id: 99,
                method: "service.call".to_string(),
                params,
            },
            &peer,
        );
        match reply {
            Some(Envelope::ResErr { error, .. }) => assert_eq!(error.code, expected),
            other => return Err(format!("unexpected forwarded reply {other:?}").into()),
        }
        assert_eq!(fs::read(&config_path)?, before);
    }
    Ok(())
}

#[test]
fn real_extracted_owo_sync_help_contract_in_isolated_owo_home() -> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("sync-contract")?;
    let owo_home = tmp.path().join("owo_home");
    fs::create_dir_all(&owo_home)?;
    let repo_root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let sync_bin = repo_root.join("libexec/owo-sync");
    let lib_dir = repo_root.join("libexec/lib");
    assert!(sync_bin.is_file(), "missing real extracted owo-sync entrypoint");
    assert!(lib_dir.is_dir(), "missing extracted libexec/lib modules");
    assert!(
        lib_dir.join("parse_external_plugins.py").is_file(),
        "extracted owo-sync modules must ship beside the entrypoint"
    );

    let output = std::process::Command::new(&sync_bin)
        .arg("--help")
        .env("HOME", tmp.path())
        .env("OWO_HOME", &owo_home)
        .env_remove("OWO_CTL_SOCK")
        .output()?;
    assert!(
        output.status.success(),
        "real owo-sync --help failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    let stdout = String::from_utf8_lossy(&output.stdout);
    assert!(stdout.contains("--help"), "expected help text, got {stdout}");
    assert!(
        stdout.contains("--doctor"),
        "expected doctor flag in help, got {stdout}"
    );
    Ok(())
}

#[test]
fn unified_ctl_gate_matches_direct_dispatch_under_policy_modes() -> Result<(), Box<dyn Error>> {
    use owo_harness_mcp::error::HarnessError;

    let tmp = TempDir::new("ctl-gate")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(tmp.path(), None)?;
    let ticket = owo_home.join("harness/tools/ticket/ticket.sh");
    fs::create_dir_all(ticket.parent().ok_or("missing ticket parent")?)?;
    fs::write(&ticket, "#!/bin/sh\necho \"ticket:$*\"\nexit 0\n")?;
    fs::set_permissions(&ticket, fs::Permissions::from_mode(0o700))?;
    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir.clone(), None));
    let peer = mock_peer(CallerOrigin::AgentMcp);

    let invoke = |cmd: &str, args: Value| -> Result<Envelope, Box<dyn Error>> {
        let mut st = HarnessCtlState::new(Arc::clone(&ctx), Some(approvals_dir.clone()));
        st.handle_envelope(
            Envelope::Req {
                id: 1,
                method: "command.invoke".to_string(),
                params: json_map(json!({ "command": cmd, "arguments": args })),
            },
            &peer,
        )
        .ok_or_else(|| "missing ctl reply".into())
    };

    let policy_path = config_dir.join("mcp-policy.toml");
    fs::write(&policy_path, "schema_version = 1\n[services.harness]\nmode = \"read-only\"\n")?;
    fs::set_permissions(&policy_path, fs::Permissions::from_mode(0o600))?;
    match invoke("harness.ticket", json!({ "subcommand": "survey" }))? {
        Envelope::ResOk { .. } => {}
        other => return Err(format!("expected survey ResOk, got {other:?}").into()),
    }
    match invoke("harness.ticket", json!({ "subcommand": "claim", "issue": 1 }))? {
        Envelope::ResErr { error, .. } => assert_eq!(error.code, ErrorCode::PolicyDenied),
        other => return Err(format!("expected PolicyDenied, got {other:?}").into()),
    }
    assert!(ctx.execute_tool("ticket", &json!({ "subcommand": "survey" })).is_ok());
    assert!(matches!(
        ctx.execute_tool("ticket", &json!({ "subcommand": "claim", "issue": 1 })),
        Err(HarnessError::PolicyDenied { .. })
    ));

    fs::write(&policy_path, "schema_version = 1\n[services.harness]\nmode = \"prompt-user\"\n")?;
    match invoke(
        "harness.propose_config_edit",
        json!({ "key": "monitor.refresh_interval_ms", "value": 500 }),
    )? {
        Envelope::ResErr { error, .. } => {
            assert_eq!(error.code, ErrorCode::ApprovalRequired);
            let apr = error.approval_id.ok_or("missing apr id")?;
            assert!(apr.starts_with("apr_"));
        }
        other => return Err(format!("expected ApprovalRequired, got {other:?}").into()),
    }
    Ok(())
}

#[test]
fn hub_loop_stays_responsive_while_snapshot_worker_runs_and_reports_monitor_failure()
-> Result<(), Box<dyn Error>> {
    use owo_harness_mcp::runner::{CommandOutput, FakeCommandRunner};
    use owo_harness_mcp::state::STATE_KEY_SUMMARY;
    use std::time::Instant;

    let tmp = TempDir::new("stall")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(tmp.path(), None)?;
    let runner = Arc::new(FakeCommandRunner::new());
    runner.push(|req| {
        if req.args.iter().any(|a| a == "--snapshot") {
            thread::sleep(Duration::from_millis(2500));
            return Ok(CommandOutput {
                ok: true,
                exit_code: Some(0),
                stdout: "{\"source\":\"owo-monitor\",\"active_sessions\":[]}".to_string(),
                stderr: String::new(),
            });
        }
        Err(owo_harness_mcp::error::HarnessError::method_not_found("skip"))
    });
    let ctx = Arc::new(
        HarnessContext::new(owo_home.clone(), config_dir.clone(), None).with_command_runner(runner),
    );

    let sock_dir = tmp.path().join("hub");
    fs::create_dir_all(&sock_dir)?;
    fs::set_permissions(&sock_dir, fs::Permissions::from_mode(0o700))?;
    let owod_sock = sock_dir.join("owod.sock");
    let listener = bind_mock_owod_hub(&owod_sock)?;

    let shutdown = Arc::new(AtomicBool::new(false));
    let hub_shutdown = Arc::clone(&shutdown);
    let hub_ctx = Arc::clone(&ctx);
    let hub_sock = owod_sock.clone();
    let hub_handle = thread::spawn(move || {
        run_hub_client_loop(
            hub_ctx,
            HubClientConfig {
                socket_path: Some(hub_sock),
                approvals_dir: Some(approvals_dir),
                state_publish_interval: Duration::from_millis(200),
                io_timeout: Duration::from_millis(250),
                ..HubClientConfig::default()
            },
            hub_shutdown,
        )
    });

    let (stream, peer) = listener.accept_verified()?;
    let mut session = CtlServerSession::new(stream, peer);
    let _ = session.accept_hello(
        &ServerConfig::default(),
        "ses_0123456789abcd03".to_string(),
        HelloSnapshot {
            theme_preset: Some(ThemePreset::OwoBrass),
            config_rev: 1,
        },
    )?;
    let reg_env = session.recv_envelope()?;
    let (reg_id, _) = match reg_env {
        Envelope::Req { id, method, .. } if method == "service.register" => (id, ()),
        other => return Err(format!("expected register, got {other:?}").into()),
    };
    session.send_response_ok(
        reg_id,
        json_map(json!({ "registered": true, "service_id": "harness", "registry_rev": 1 })),
    )?;
    let _ = session.recv_envelope()?; // health.report
    let _ = session.recv_envelope()?; // initial state.publish

    let max_bytes = session.max_frame_bytes();
    let mut raw = session.into_inner();
    thread::sleep(Duration::from_millis(250));
    let started = Instant::now();
    write_frame(
        &mut raw,
        &Envelope::Req {
            id: 21,
            method: "health.get".to_string(),
            params: json_map(json!({ "service_id": "harness" })),
        },
        max_bytes,
    )?;
    loop {
        match read_frame(&mut raw, max_bytes)? {
            Envelope::ResOk { id: 21, .. } => break,
            Envelope::Notify { .. } => continue,
            other => return Err(format!("unexpected health.get reply: {other:?}").into()),
        }
    }
    write_frame(
        &mut raw,
        &Envelope::Req {
            id: 22,
            method: "command.invoke".to_string(),
            params: json_map(json!({ "command": "harness.info", "arguments": {} })),
        },
        max_bytes,
    )?;
    loop {
        match read_frame(&mut raw, max_bytes)? {
            Envelope::ResOk { id: 22, .. } => break,
            Envelope::Notify { .. } => continue,
            other => return Err(format!("unexpected info reply: {other:?}").into()),
        }
    }
    assert!(
        started.elapsed() < Duration::from_millis(250),
        "hub loop stalled for {:?}",
        started.elapsed()
    );

    shutdown.store(true, Ordering::Relaxed);
    drop(raw);
    let _ = hub_handle.join();

    // Failing monitor must not publish Happy.
    let fail_runner = Arc::new(FakeCommandRunner::new());
    fail_runner.push(|req| {
        if req.args.iter().any(|a| a == "--snapshot") {
            return Ok(CommandOutput {
                ok: false,
                exit_code: Some(1),
                stdout: String::new(),
                stderr: "IOReport failure".to_string(),
            });
        }
        Err(owo_harness_mcp::error::HarnessError::method_not_found("skip"))
    });
    let fail_ctx = HarnessContext::new(owo_home, config_dir, None).with_command_runner(fail_runner);
    let record = fail_ctx.refresh_snapshot_cache();
    assert!(!record.source_ok);
    assert_eq!(record.last_error.as_deref(), Some("IOReport failure"));
    let mut state = HarnessCtlState::new(Arc::new(fail_ctx), None);
    let report = state.build_health_report();
    assert_eq!(report.status, ServiceHealthStatus::Degraded);
    assert!(report.last_error.is_some());
    let published = state.build_state_publish()?;
    assert_eq!(published.key, STATE_KEY_SUMMARY);
    assert_eq!(published.summary_state, Some(SummaryState::Alert));
    Ok(())
}

#[test]
fn bound_approval_rejects_substituted_config_key_without_mutating_disk()
-> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("bound-apr")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(
        tmp.path(),
        Some("schema_version = 1\n[services.harness]\nmode = \"prompt-user\"\n"),
    )?;
    let before = fs::read(config_dir.join("harness.toml"))?;
    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir.clone(), None));
    let mut state = HarnessCtlState::new(Arc::clone(&ctx), Some(approvals_dir.clone()));
    let peer = mock_peer(CallerOrigin::AgentMcp);
    write_bound_approval(
        &approvals_dir,
        &config_dir,
        "apr_bbbbccccddddeeee0001",
        "harness.propose_config_edit",
        json!({ "key": "monitor.no_color", "value": true }),
        "monitor.no_color",
    )?;
    let reply = state
        .handle_envelope(
            Envelope::Req {
                id: 1,
                method: "command.invoke".to_string(),
                params: json_map(json!({
                    "command": "harness.propose_config_edit",
                    "arguments": { "key": "monitor.keep_awake", "value": false },
                    "approval_token": "apr_bbbbccccddddeeee0001"
                })),
            },
            &peer,
        )
        .ok_or("missing substitution reply")?;
    match reply {
        Envelope::ResErr { error, .. } => assert_eq!(error.code, ErrorCode::ApprovalRequired),
        other => return Err(format!("expected ApprovalRequired on substitution, got {other:?}").into()),
    }
    assert_eq!(fs::read(config_dir.join("harness.toml"))?, before);
    Ok(())
}

fn service_call_params(
    action: &str,
    arguments: Value,
    idempotency_key: Option<&str>,
) -> Result<Map<String, Value>, Box<dyn Error>> {
    let deadline = SystemTime::now().duration_since(UNIX_EPOCH)?.as_millis() as u64 + 30_000;
    let mut params = json_map(json!({
        "service_id": "harness",
        "action": action,
        "arguments": arguments,
        "timeout_ms": 30_000,
        "call_stack": ["harness"],
        "deadline_unix_ms": deadline
    }));
    if let Some(key) = idempotency_key {
        params.insert("idempotency_key".to_string(), json!(key));
    }
    Ok(params)
}

fn count_sync_effects(path: &Path) -> Result<usize, Box<dyn Error>> {
    if !path.exists() {
        return Ok(0);
    }
    Ok(fs::read_to_string(path)?.lines().filter(|l| !l.is_empty()).count())
}

#[test]
fn idempotency_key_dedups_and_drain_refuses_mutations() -> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("idem-drain")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(tmp.path(), None)?;
    let effects = owo_home.join("sync-effects");
    let fake_sync = owo_home.join("harness/libexec/owo-sync");
    fs::write(
        &fake_sync,
        format!(
            "#!/bin/sh\necho sync >> '{}'\necho fake-sync \"$*\"\nexit 0\n",
            effects.display()
        ),
    )?;
    fs::set_permissions(&fake_sync, fs::Permissions::from_mode(0o700))?;

    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir.clone(), None));
    let mut state = HarnessCtlState::new(Arc::clone(&ctx), Some(approvals_dir.clone()));
    let peer = mock_peer(CallerOrigin::AgentMcp);

    let first = state
        .handle_envelope(
            Envelope::Req {
                id: 1,
                method: "service.call".to_string(),
                params: service_call_params("sync", json!({ "dry_run": true }), Some("retry-1"))?,
            },
            &peer,
        )
        .ok_or("missing first sync reply")?;
    match &first {
        Envelope::ResOk { .. } => {}
        other => return Err(format!("expected first sync ok, got {other:?}").into()),
    }
    assert_eq!(count_sync_effects(&effects)?, 1);

    let replay = state
        .handle_envelope(
            Envelope::Req {
                id: 2,
                method: "service.call".to_string(),
                params: service_call_params("sync", json!({ "dry_run": true }), Some("retry-1"))?,
            },
            &peer,
        )
        .ok_or("missing replay reply")?;
    match (&first, &replay) {
        (Envelope::ResOk { result: a, .. }, Envelope::ResOk { result: b, .. }) => {
            assert_eq!(a, b);
        }
        other => return Err(format!("expected cached replay, got {other:?}").into()),
    }
    assert_eq!(count_sync_effects(&effects)?, 1);

    let conflict = state
        .handle_envelope(
            Envelope::Req {
                id: 3,
                method: "service.call".to_string(),
                params: service_call_params("sync", json!({ "doctor": true }), Some("retry-1"))?,
            },
            &peer,
        )
        .ok_or("missing conflict reply")?;
    match conflict {
        Envelope::ResErr { error, .. } => assert_eq!(error.code, ErrorCode::Conflict),
        other => return Err(format!("expected Conflict, got {other:?}").into()),
    }
    assert_eq!(count_sync_effects(&effects)?, 1);

    let second = state
        .handle_envelope(
            Envelope::Req {
                id: 4,
                method: "service.call".to_string(),
                params: service_call_params("sync", json!({ "dry_run": true }), Some("retry-2"))?,
            },
            &peer,
        )
        .ok_or("missing second key reply")?;
    match second {
        Envelope::ResOk { .. } => {}
        other => return Err(format!("expected second distinct mutation, got {other:?}").into()),
    }
    assert_eq!(count_sync_effects(&effects)?, 2);

    let drain = state
        .handle_envelope(
            Envelope::Req {
                id: 5,
                method: "update.drain".to_string(),
                params: json_map(json!({ "target_version": "0.2.0", "deadline_ms": 2000 })),
            },
            &peer,
        )
        .ok_or("missing drain reply")?;
    match drain {
        Envelope::ResOk { result, .. } => {
            assert_eq!(result.get("ready").and_then(Value::as_bool), Some(true));
        }
        other => return Err(format!("expected drain ok, got {other:?}").into()),
    }

    let refused = state
        .handle_envelope(
            Envelope::Req {
                id: 6,
                method: "service.call".to_string(),
                params: service_call_params("sync", json!({ "dry_run": true }), Some("retry-3"))?,
            },
            &peer,
        )
        .ok_or("missing drain refusal")?;
    match refused {
        Envelope::ResErr { error, .. } => {
            assert_eq!(error.code, ErrorCode::Unavailable);
            assert!(error.retryable);
        }
        other => return Err(format!("expected Unavailable during drain, got {other:?}").into()),
    }
    assert_eq!(count_sync_effects(&effects)?, 2);

    let info = state
        .handle_envelope(
            Envelope::Req {
                id: 7,
                method: "command.invoke".to_string(),
                params: json_map(json!({ "command": "harness.info", "arguments": {} })),
            },
            &peer,
        )
        .ok_or("missing info during drain")?;
    match info {
        Envelope::ResOk { .. } => {}
        other => return Err(format!("read-only info must survive drain, got {other:?}").into()),
    }

    let first_pub = state.build_state_publish()?;
    let seq1 = state.last_published_seq();
    let second_pub = state.build_state_publish()?;
    let seq2 = state.last_published_seq();
    assert_eq!(seq1, 1);
    assert_eq!(seq2, 2);
    assert!(serde_json::to_vec(&first_pub.payload)?.len() <= 4096);
    assert!(serde_json::to_vec(&second_pub.payload)?.len() <= 4096);
    assert!(first_pub.payload.contains_key("usage_status"));
    assert!(first_pub.payload.contains_key("sessions_status"));
    assert!(first_pub.payload.contains_key("config_revision"));
    Ok(())
}

#[test]
fn prompt_user_retry_replays_without_reconsuming_token() -> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("idem-apr")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(
        tmp.path(),
        Some("schema_version = 1\n[services.harness]\nmode = \"prompt-user\"\n"),
    )?;
    let effects = owo_home.join("sync-effects");
    let fake_sync = owo_home.join("harness/libexec/owo-sync");
    fs::write(
        &fake_sync,
        format!(
            "#!/bin/sh\necho sync >> '{}'\necho fake-sync \"$*\"\nexit 0\n",
            effects.display()
        ),
    )?;
    fs::set_permissions(&fake_sync, fs::Permissions::from_mode(0o700))?;
    write_bound_approval(
        &approvals_dir,
        &config_dir,
        "apr_1111222233334444",
        "harness.sync",
        json!({ "dry_run": true }),
        "sync",
    )?;

    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir, None));
    let mut state = HarnessCtlState::new(ctx, Some(approvals_dir.clone()));
    let peer = mock_peer(CallerOrigin::AgentMcp);
    let mut params = service_call_params("sync", json!({ "dry_run": true }), Some("apr-retry"))?;
    params.insert("approval_token".to_string(), json!("apr_1111222233334444"));

    let first = state
        .handle_envelope(
            Envelope::Req {
                id: 1,
                method: "service.call".to_string(),
                params: params.clone(),
            },
            &peer,
        )
        .ok_or("missing approved sync")?;
    match first {
        Envelope::ResOk { .. } => {}
        other => return Err(format!("expected approved sync, got {other:?}").into()),
    }
    assert_eq!(count_sync_effects(&effects)?, 1);
    let token_path = approvals_dir.join("apr_1111222233334444.json");
    assert!(
        !token_path.exists()
            || fs::read_to_string(&token_path)
                .unwrap_or_default()
                .contains("\"consumed\": true"),
        "first prompt-user call must consume the single-use token"
    );

    let replay = state
        .handle_envelope(
            Envelope::Req {
                id: 2,
                method: "service.call".to_string(),
                params,
            },
            &peer,
        )
        .ok_or("missing approved replay")?;
    match replay {
        Envelope::ResOk { .. } => {}
        other => return Err(format!("dropped-reply retry must replay cache, got {other:?}").into()),
    }
    assert_eq!(count_sync_effects(&effects)?, 1);
    Ok(())
}

fn write_counting_sync(owo_home: &Path, effects: &Path) -> Result<(), Box<dyn Error>> {
    let fake_sync = owo_home.join("harness/libexec/owo-sync");
    fs::write(
        &fake_sync,
        format!(
            "#!/bin/sh\necho sync >> '{}'\necho fake-sync \"$*\"\nexit 0\n",
            effects.display()
        ),
    )?;
    fs::set_permissions(&fake_sync, fs::Permissions::from_mode(0o700))?;
    Ok(())
}

#[test]
fn idempotency_ttl_expiry_and_policy_revocation_block_replay() -> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("idem-ttl")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(tmp.path(), None)?;
    let effects = owo_home.join("sync-effects");
    write_counting_sync(&owo_home, &effects)?;
    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir.clone(), None));
    let mut state = HarnessCtlState::new(Arc::clone(&ctx), Some(approvals_dir));
    state.set_idempotency_ttl(Duration::from_millis(20));
    let peer = mock_peer(CallerOrigin::AgentMcp);

    let first = state
        .handle_envelope(
            Envelope::Req {
                id: 1,
                method: "service.call".to_string(),
                params: service_call_params("sync", json!({ "dry_run": true }), Some("ttl-1"))?,
            },
            &peer,
        )
        .ok_or("missing ttl first")?;
    match first {
        Envelope::ResOk { .. } => {}
        other => return Err(format!("expected ttl first ok, got {other:?}").into()),
    }
    assert_eq!(count_sync_effects(&effects)?, 1);

    thread::sleep(Duration::from_millis(40));
    let expired = state
        .handle_envelope(
            Envelope::Req {
                id: 2,
                method: "service.call".to_string(),
                params: service_call_params("sync", json!({ "dry_run": true }), Some("ttl-1"))?,
            },
            &peer,
        )
        .ok_or("missing ttl expiry reply")?;
    match expired {
        Envelope::ResOk { .. } => {}
        other => return Err(format!("expired key must execute again, got {other:?}").into()),
    }
    assert_eq!(count_sync_effects(&effects)?, 2);

    let cached = state
        .handle_envelope(
            Envelope::Req {
                id: 3,
                method: "service.call".to_string(),
                params: service_call_params("sync", json!({ "dry_run": true }), Some("ttl-2"))?,
            },
            &peer,
        )
        .ok_or("missing policy cache seed")?;
    match cached {
        Envelope::ResOk { .. } => {}
        other => return Err(format!("expected cache seed ok, got {other:?}").into()),
    }
    assert_eq!(count_sync_effects(&effects)?, 3);

    let policy_path = config_dir.join("mcp-policy.toml");
    fs::write(
        &policy_path,
        "schema_version = 1\n[services.harness]\nmode = \"deny\"\n",
    )?;
    fs::set_permissions(&policy_path, fs::Permissions::from_mode(0o600))?;
    let revoked = state
        .handle_envelope(
            Envelope::Req {
                id: 4,
                method: "service.call".to_string(),
                params: service_call_params("sync", json!({ "dry_run": true }), Some("ttl-2"))?,
            },
            &peer,
        )
        .ok_or("missing revoked replay")?;
    match revoked {
        Envelope::ResErr { error, .. } => assert_eq!(error.code, ErrorCode::PolicyDenied),
        other => return Err(format!("revoked policy must block cached replay, got {other:?}").into()),
    }
    assert_eq!(count_sync_effects(&effects)?, 3);
    Ok(())
}

#[test]
fn update_prepare_and_drain_report_in_flight_busy() -> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("inflight")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(tmp.path(), None)?;
    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir, None));
    let mut state = HarnessCtlState::new(ctx, Some(approvals_dir));
    let peer = mock_peer(CallerOrigin::AgentMcp);
    state.set_in_flight_ops(1);

    let prepare = state
        .handle_envelope(
            Envelope::Req {
                id: 1,
                method: "update.prepare".to_string(),
                params: json_map(json!({ "target_version": "0.2.0" })),
            },
            &peer,
        )
        .ok_or("missing prepare")?;
    match prepare {
        Envelope::ResOk { result, .. } => {
            assert_eq!(result.get("ready").and_then(Value::as_bool), Some(false));
            assert_eq!(
                result.get("busy_reason").and_then(Value::as_str),
                Some("in_flight_ops")
            );
        }
        other => return Err(format!("expected busy prepare, got {other:?}").into()),
    }

    let drain = state
        .handle_envelope(
            Envelope::Req {
                id: 2,
                method: "update.drain".to_string(),
                params: json_map(json!({ "target_version": "0.2.0", "deadline_ms": 2000 })),
            },
            &peer,
        )
        .ok_or("missing drain")?;
    match drain {
        Envelope::ResOk { result, .. } => {
            assert_eq!(result.get("ready").and_then(Value::as_bool), Some(false));
            assert_eq!(
                result.get("busy_reason").and_then(Value::as_str),
                Some("in_flight_ops")
            );
        }
        other => return Err(format!("expected busy drain, got {other:?}").into()),
    }
    assert!(!state.is_draining());
    Ok(())
}

#[test]
fn command_invoke_emits_metadata_only_audit_log() -> Result<(), Box<dyn Error>> {
    use owo_ctl::logging::{LogLevel, LoggerConfig, OwoLogger};

    let tmp = TempDir::new("audit-log")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(tmp.path(), None)?;
    let log_dir = tmp.path().join("logs");
    fs::create_dir_all(&log_dir)?;
    fs::set_permissions(&log_dir, fs::Permissions::from_mode(0o700))?;
    let logger = Arc::new(OwoLogger::new(LoggerConfig {
        service: "harness".into(),
        level: LogLevel::Info,
        log_dir: Some(log_dir.clone()),
        max_file_bytes: 1024 * 1024,
        max_rotated_files: 2,
        env_override: None,
    })?);
    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir, None));
    let mut state = HarnessCtlState::new(ctx, Some(approvals_dir)).with_logger(Arc::clone(&logger));
    let peer = mock_peer(CallerOrigin::AgentMcp);
    let reply = state
        .handle_envelope(
            Envelope::Req {
                id: 1,
                method: "command.invoke".to_string(),
                params: json_map(json!({ "command": "harness.info", "arguments": {} })),
            },
            &peer,
        )
        .ok_or("missing info")?;
    match reply {
        Envelope::ResOk { .. } => {}
        other => return Err(format!("expected info ok, got {other:?}").into()),
    }
    let log_text = fs::read_to_string(logger.log_path())?;
    assert!(log_text.contains("command.invoke"), "{log_text}");
    assert!(log_text.contains("\"action\":\"info\"") || log_text.contains("\"action\": \"info\""));
    assert!(log_text.contains("policy_tier"));
    assert!(log_text.contains("peer_pid"));
    assert!(!log_text.contains("arguments"));
    Ok(())
}

struct CtlIsolatedTicketRunner {
    work_dir: PathBuf,
    path_env: String,
    bare_origin: PathBuf,
    actor: String,
    fixture_dir: PathBuf,
    fake_log: PathBuf,
}

impl CommandRunner for CtlIsolatedTicketRunner {
    fn run(&self, req: &CommandRequest) -> Result<CommandOutput, HarnessError> {
        let out = Command::new(&req.program)
            .args(&req.args)
            .current_dir(&self.work_dir)
            .env("PATH", &self.path_env)
            .env("OWO_HOME", &req.owo_home)
            .env("OWO_CONFIG_DIR", &req.config_dir)
            .env("OWO_CLAIM_REMOTE", &self.bare_origin)
            .env("OWO_ACTOR", &self.actor)
            .env("FIXTURE", &self.fixture_dir)
            .env("FAKE_LOG", &self.fake_log)
            .env_remove("OWO_ACTOR_TYPE")
            .output()
            .map_err(|e| HarnessError::unavailable(format!("spawn failed: {e}")))?;
        Ok(CommandOutput {
            ok: out.status.success(),
            exit_code: out.status.code(),
            stdout: String::from_utf8_lossy(&out.stdout).into_owned(),
            stderr: String::from_utf8_lossy(&out.stderr).into_owned(),
        })
    }
}

#[test]
fn command_invoke_ticket_survey_read_only_real_origin_zero_ref_mutations_and_review_owed_parity()
-> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("ctl-survey-ro")?;
    let (owo_home, config_dir, approvals_dir) = setup_harness_fixture(
        tmp.path(),
        Some("schema_version = 1\n[services.harness]\nmode = \"read-only\"\n"),
    )?;
    let ticket_src = Path::new(env!("CARGO_MANIFEST_DIR")).join("../ticket");
    let ticket_dst = owo_home.join("harness/tools/ticket");
    fs::create_dir_all(&ticket_dst)?;
    for name in ["ticket.sh", "ownership.py", "rollout.py"] {
        fs::copy(ticket_src.join(name), ticket_dst.join(name))?;
    }
    fs::set_permissions(ticket_dst.join("ticket.sh"), fs::Permissions::from_mode(0o700))?;

    let bare = tmp.path().join("bare/origin.git");
    let work = tmp.path().join("work");
    let bin_dir = tmp.path().join("bin");
    let fixture_dir = tmp.path().join("fixture");
    let fake_log = tmp.path().join("gh.log");
    fs::create_dir_all(&bare)?;
    fs::create_dir_all(&work)?;
    fs::create_dir_all(&bin_dir)?;
    fs::create_dir_all(&fixture_dir)?;
    fs::write(&fake_log, "")?;

    assert!(Command::new("git").args(["init", "--bare", "-q"]).arg(&bare).status()?.success());
    let tree = String::from_utf8(
        Command::new("git")
            .args(["--git-dir"])
            .arg(&bare)
            .args(["hash-object", "-t", "tree", "-w", "/dev/null"])
            .output()?
            .stdout,
    )?;
    let oid = String::from_utf8(
        Command::new("git")
            .args(["--git-dir"])
            .arg(&bare)
            .args([
                "commit-tree",
                tree.trim(),
                "-m",
                r#"{"v":1,"issue":99,"actor":"old@host/00000099","actor_type":"agent","driver":null,"lease_epoch":1,"branch":"main","claimed_at":"2026-12-01T00:00:00Z","expires_at":"2099-01-01T00:00:00Z","gh_user":"me"}"#,
            ])
            .env("GIT_AUTHOR_NAME", "owo-ticket")
            .env("GIT_AUTHOR_EMAIL", "owo-ticket@localhost")
            .env("GIT_COMMITTER_NAME", "owo-ticket")
            .env("GIT_COMMITTER_EMAIL", "owo-ticket@localhost")
            .output()?
            .stdout,
    )?;
    assert!(
        Command::new("git")
            .args(["--git-dir"])
            .arg(&bare)
            .args(["update-ref", "refs/owo/claims/99", oid.trim()])
            .status()?
            .success()
    );
    let refs_before = String::from_utf8(
        Command::new("git")
            .args(["--git-dir"])
            .arg(&bare)
            .args(["for-each-ref", "--format=%(refname) %(objectname)", "refs/owo/claims"])
            .output()?
            .stdout,
    )?;
    assert!(refs_before.contains("refs/owo/claims/99 "));

    fs::write(
        fixture_dir.join("open_issues.json"),
        r#"[[{"number":78,"state":"open","title":"Open mine","html_url":"https://github.com/o/r/issues/78","user":{"login":"me"},"assignees":[{"login":"me"}],"labels":[]}]]"#,
    )?;
    fs::write(
        fixture_dir.join("review_owed.json"),
        r#"[[{"number":90,"state":"closed","title":"Review mine","html_url":"https://github.com/o/r/issues/90","user":{"login":"me"},"assignees":[{"login":"me"}],"labels":[{"name":"ready-for-human"}],"closed_at":"2026-12-05T12:00:00Z"},{"number":92,"state":"closed","title":"Closed PR","html_url":"https://github.com/o/r/pull/92","user":{"login":"me"},"assignees":[],"labels":[{"name":"ready-for-human"}],"pull_request":{}}]]"#,
    )?;
    let gh_stub = bin_dir.join("gh");
    fs::write(
        &gh_stub,
        "#!/bin/sh\necho \"$*\" >> \"$FAKE_LOG\"\ncase \"$*\" in\n  \"api user\") printf '{\"login\":\"me\"}\\n' ;;\n  *\"issues?state=open\"*) cat \"$FIXTURE/open_issues.json\" ;;\n  *\"issues?state=closed&labels=ready-for-human\"*) cat \"$FIXTURE/review_owed.json\" ;;\n  *) echo \"unexpected gh: $*\" >&2; exit 1 ;;\nesac\n",
    )?;
    fs::set_permissions(&gh_stub, fs::Permissions::from_mode(0o700))?;

    let base_path = std::env::var("PATH").unwrap_or_else(|_| "/usr/bin:/bin".to_string());
    let runner = Arc::new(CtlIsolatedTicketRunner {
        work_dir: work,
        path_env: format!("{}:{base_path}", bin_dir.display()),
        bare_origin: bare.clone(),
        actor: "viewer@host/00000009".to_string(),
        fixture_dir,
        fake_log: fake_log.clone(),
    });
    let ctx = Arc::new(
        HarnessContext::new(owo_home, config_dir, None).with_command_runner(runner),
    );
    let mut state = HarnessCtlState::new(ctx, Some(approvals_dir));
    let peer = mock_peer(CallerOrigin::AgentMcp);

    let default_reply = state
        .handle_envelope(
            Envelope::Req {
                id: 1,
                method: "command.invoke".to_string(),
                params: json_map(json!({
                    "command": "harness.ticket",
                    "arguments": { "subcommand": "survey", "repo": "o/r" }
                })),
            },
            &peer,
        )
        .ok_or("missing default survey reply")?;
    match default_reply {
        Envelope::ResOk { result, .. } => {
            let stdout = result
                .get("output")
                .and_then(|o| o.get("stdout"))
                .and_then(Value::as_str)
                .ok_or("missing survey stdout")?;
            let parsed: Value = serde_json::from_str(stdout)?;
            assert_eq!(parsed.get("pruned_claims"), Some(&json!([])));
            assert!(parsed.get("review_owed").is_none());
        }
        other => return Err(format!("expected ResOk for read-only survey, got {other:?}").into()),
    }
    assert!(!fs::read_to_string(&fake_log)?.contains("state=closed"));

    let rev_reply = state
        .handle_envelope(
            Envelope::Req {
                id: 2,
                method: "command.invoke".to_string(),
                params: json_map(json!({
                    "command": "harness.ticket",
                    "arguments": { "subcommand": "survey", "include_review_owed": true, "repo": "o/r" }
                })),
            },
            &peer,
        )
        .ok_or("missing review_owed survey reply")?;
    match rev_reply {
        Envelope::ResOk { result, .. } => {
            let stdout = result
                .get("output")
                .and_then(|o| o.get("stdout"))
                .and_then(Value::as_str)
                .ok_or("missing review_owed stdout")?;
            let parsed: Value = serde_json::from_str(stdout)?;
            assert_eq!(parsed.get("pruned_claims"), Some(&json!([])));
            assert_eq!(parsed["review_owed"].as_array().map(Vec::len), Some(1));
            assert_eq!(parsed["review_owed"][0]["number"], json!(90));
        }
        other => return Err(format!("expected ResOk for include_review_owed survey, got {other:?}").into()),
    }

    let gc_reply = state
        .handle_envelope(
            Envelope::Req {
                id: 3,
                method: "command.invoke".to_string(),
                params: json_map(json!({
                    "command": "harness.ticket",
                    "arguments": { "subcommand": "who", "gc": true, "repo": "o/r" }
                })),
            },
            &peer,
        )
        .ok_or("missing who --gc reply")?;
    match gc_reply {
        Envelope::ResErr { error, .. } => assert_eq!(error.code, ErrorCode::PolicyDenied),
        other => return Err(format!("expected PolicyDenied for who --gc under read-only, got {other:?}").into()),
    }

    let refs_after = String::from_utf8(
        Command::new("git")
            .args(["--git-dir"])
            .arg(&bare)
            .args(["for-each-ref", "--format=%(refname) %(objectname)", "refs/owo/claims"])
            .output()?
            .stdout,
    )?;
    assert_eq!(refs_after, refs_before, "read-only survey mutated remote refs");
    Ok(())
}

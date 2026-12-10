//! End-to-end unit and integration tests for `owo-harness-mcp`:
//! - Tool schema & argument validation
//! - Read-only harness & `owo-monitor` telemetry queries
//! - Pillar 5 `prompt-user` Micro-Approval Card gating (`workspace.auto_execute_in_zone_b: false`)
//! - `0600` `AF_UNIX` socket permissions, `0700` parent dir, peer auth, and Service RPC v1 round-trip
//! - CLI retirement of standalone `--stdio` mode
//! - `RULE-036` secret-path, symlink, and traversal refusal

use std::error::Error;
use std::fs;
use std::io::BufReader;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::Duration;

use owo_harness_mcp::ipc::{
    HealthResult, HealthStatus, PingResult, RpcRequest, RpcResponse, SERVICE_RPC_SEMVER,
    SERVICE_RPC_VERSION, ServiceDescribeResult, ToolCallResult, bind_secure_unix_socket,
    connect_verified, read_frame, serve_rpc_connection, verify_socket_file, write_frame,
};
use owo_harness_mcp::security::{
    MAX_DOC_BYTES, inspect_harness_toml, is_secret_path, list_non_secret_machine_env_keys,
    read_safe_doc,
};
use owo_harness_mcp::tools::HarnessContext;
use serde_json::{Value, json};

static NEXT_TMP_ID: AtomicU64 = AtomicU64::new(1);

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(label: &str) -> Result<Self, Box<dyn Error>> {
        let base = std::env::var_os("OWO_TEST_TMP")
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);
        let id = NEXT_TMP_ID.fetch_add(1, Ordering::Relaxed);
        let pid = std::process::id();
        let path = base.join(format!("om-{label}-{pid}-{id}"));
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

fn setup_fixture(root: &Path) -> Result<(PathBuf, PathBuf), Box<dyn Error>> {
    let owo_home = root.join("owo_home");
    let config_dir = root.join("config");

    fs::create_dir_all(owo_home.join("harness/rules"))?;
    fs::create_dir_all(owo_home.join("harness/guides"))?;
    fs::create_dir_all(owo_home.join("harness/skills/ticket-runbook"))?;
    fs::create_dir_all(owo_home.join("extensions/skills/custom-skill"))?;
    fs::create_dir_all(owo_home.join("audits"))?;
    fs::create_dir_all(owo_home.join("artifacts"))?;
    fs::create_dir_all(owo_home.join("cache"))?;
    fs::create_dir_all(owo_home.join("credentials"))?;
    fs::create_dir_all(owo_home.join("secret-access"))?;
    fs::create_dir_all(&config_dir)?;
    fs::set_permissions(&config_dir, fs::Permissions::from_mode(0o700))?;

    fs::write(
        owo_home.join("harness/rules/AGENTS.md"),
        "# Master context\nRULE-025\n",
    )?;
    fs::write(
        owo_home.join("harness/guides/programming.md"),
        "# Programming\n",
    )?;
    fs::write(owo_home.join("audits/sample.md"), "# Audit log\n")?;
    fs::write(
        owo_home.join("artifacts/log.tsv"),
        "2026-12-07T10:00:00Z\tSample Plan\t/tmp/plan.html\n",
    )?;
    fs::write(owo_home.join("artifacts/latest.html"), "<html></html>")?;
    fs::write(
        owo_home.join("cache/usage.txt"),
        "1700000000\t12.5\t3h10m\t45.0\t4d\t+3\n",
    )?;
    fs::write(
        owo_home.join("machine.env"),
        "BRANCH_HANDLE=\"cde\"\nPROJECT_ROOT=\"code\"\nAPI_TOKEN=\"super-secret-value\"\nSECRET_KEY=\"nope\"\n",
    )?;
    fs::write(
        owo_home.join("credentials/README.md"),
        "SECRET CREDENTIAL INDEX",
    )?;
    fs::write(
        owo_home.join("secret-access/fetch.sh"),
        "#!/bin/bash\necho secret\n",
    )?;
    fs::write(owo_home.join("harness/rules/.env"), "TOKEN=abc\n")?;
    fs::write(owo_home.join("harness/rules/private.pem"), "KEYDATA\n")?;
    fs::write(owo_home.join("vault.owoe"), "ENCRYPTED\n")?;

    let toml_path = config_dir.join("harness.toml");
    fs::write(
        &toml_path,
        "schema_version = 1\n[workspace]\nauto_execute_in_zone_b = false\ndefault_merge_level = \"free-rein\"\npull_only_harness = true\n",
    )?;
    fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o600))?;

    Ok((owo_home, config_dir))
}

#[test]
fn tool_schemas_follow_pillar5_naming_and_reject_extra_args() -> Result<(), Box<dyn Error>> {
    let defs = HarnessContext::tool_definitions();
    assert!(defs.len() >= 9);
    for def in &defs {
        assert!(
            def.name.starts_with("owo_harness_"),
            "tool name must use canonical owo_harness_* prefix: {}",
            def.name
        );
        assert_eq!(
            def.input_schema.get("type"),
            Some(&Value::String("object".to_string()))
        );
        assert_eq!(
            def.input_schema.get("additionalProperties"),
            Some(&Value::Bool(false))
        );
    }

    let tmp = TempDir::new("schema")?;
    let (owo_home, config_dir) = setup_fixture(tmp.path())?;
    let ctx = HarnessContext::new(owo_home, config_dir, None);

    let extra_err = ctx.execute_tool("owo_harness_info", &json!({"unexpected": 1}));
    assert!(extra_err.is_err());

    let missing_err = ctx.execute_tool("owo_harness_read_doc", &json!({}));
    assert!(missing_err.is_err());

    let unknown_err = ctx.execute_tool("owo_harness_nonexistent", &json!({}));
    assert!(unknown_err.is_err());
    Ok(())
}

#[test]
fn read_only_tools_inspect_harness_and_monitor_snapshot() -> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("readonly")?;
    let (owo_home, config_dir) = setup_fixture(tmp.path())?;
    let ctx = HarnessContext::new(owo_home.clone(), config_dir, None);

    // owo_harness_info
    let info_res = ctx.execute_tool("owo_harness_info", &json!({}))?;
    assert!(!info_res.is_error);
    let info_json: Value = serde_json::from_str(&info_res.content[0].text)?;
    assert_eq!(info_json.get("exists"), Some(&Value::Bool(true)));
    assert_eq!(
        info_json.get("auto_execute_in_zone_b"),
        Some(&Value::Bool(false))
    );
    let keys = info_json
        .get("machine_env_non_secret_keys")
        .and_then(Value::as_array)
        .ok_or("missing machine_env_non_secret_keys")?;
    assert!(keys.contains(&Value::String("BRANCH_HANDLE".to_string())));
    assert!(keys.contains(&Value::String("PROJECT_ROOT".to_string())));
    assert!(!keys.contains(&Value::String("API_TOKEN".to_string())));
    assert!(!keys.contains(&Value::String("SECRET_KEY".to_string())));

    // owo_harness_list_skills
    let skills_res = ctx.execute_tool("owo_harness_list_skills", &json!({}))?;
    let skills_json: Value = serde_json::from_str(&skills_res.content[0].text)?;
    let skills = skills_json
        .get("skills")
        .and_then(Value::as_array)
        .ok_or("missing skills array")?;
    assert!(skills.contains(&Value::String("harness/skills/ticket-runbook".to_string())));
    assert!(skills.contains(&Value::String("extensions/skills/custom-skill".to_string())));

    // owo_harness_list_docs & owo_harness_read_doc
    let docs_res = ctx.execute_tool("owo_harness_list_docs", &json!({}))?;
    let docs_json: Value = serde_json::from_str(&docs_res.content[0].text)?;
    let rules = docs_json
        .get("rules")
        .and_then(Value::as_array)
        .ok_or("missing rules array")?;
    assert!(rules.contains(&Value::String("harness/rules/AGENTS.md".to_string())));
    // Secret files in harness/rules/ must never appear in listing.
    assert!(!rules.contains(&Value::String("harness/rules/.env".to_string())));
    assert!(!rules.contains(&Value::String("harness/rules/private.pem".to_string())));

    let read_res = ctx.execute_tool(
        "owo_harness_read_doc",
        &json!({ "path": "harness/rules/AGENTS.md" }),
    )?;
    assert!(read_res.content[0].text.contains("RULE-025"));

    // owo_harness_list_audits & owo_harness_list_artifacts
    let audits_res = ctx.execute_tool("owo_harness_list_audits", &json!({}))?;
    let audits_json: Value = serde_json::from_str(&audits_res.content[0].text)?;
    assert_eq!(
        audits_json
            .get("audits")
            .and_then(Value::as_array)
            .map(Vec::len),
        Some(1)
    );

    let artifacts_res = ctx.execute_tool("owo_harness_list_artifacts", &json!({ "limit": 10 }))?;
    let artifacts_json: Value = serde_json::from_str(&artifacts_res.content[0].text)?;
    assert_eq!(
        artifacts_json.get("latest_html_exists"),
        Some(&Value::Bool(true))
    );
    assert_eq!(
        artifacts_json
            .get("entries")
            .and_then(Value::as_array)
            .map(Vec::len),
        Some(1)
    );

    // owo_harness_monitor_snapshot with fallback usage.txt (no monitor binary configured)
    let snap_res = ctx.execute_tool("owo_harness_monitor_snapshot", &json!({}))?;
    let snap_json: Value = serde_json::from_str(&snap_res.content[0].text)?;
    assert!(snap_json.get("agent_usage").is_some());

    // owo_harness_monitor_snapshot with explicit mock monitor binary
    let mock_bin = tmp.path().join("mock-monitor.sh");
    fs::write(
        &mock_bin,
        "#!/bin/sh\necho '{\"source\":\"owo-monitor\",\"cpu\":{\"global_pct\":12.5}}'\n",
    )?;
    fs::set_permissions(&mock_bin, fs::Permissions::from_mode(0o700))?;
    let ctx_with_mon = HarnessContext::new(owo_home, tmp.path().join("config"), Some(mock_bin));
    let mon_res = ctx_with_mon.execute_tool("owo_harness_monitor_snapshot", &json!({}))?;
    let mon_json: Value = serde_json::from_str(&mon_res.content[0].text)?;
    assert_eq!(
        mon_json.get("source"),
        Some(&Value::String("owo-monitor".to_string()))
    );
    Ok(())
}

#[test]
fn rule_036_refuses_secret_paths_symlinks_traversal_and_oversized_files() -> Result<(), Box<dyn Error>>
{
    let tmp = TempDir::new("rule036")?;
    let (owo_home, config_dir) = setup_fixture(tmp.path())?;

    // Secret path predicates
    assert!(is_secret_path(Path::new("credentials/README.md")));
    assert!(is_secret_path(Path::new("secret-access/fetch.sh")));
    assert!(is_secret_path(Path::new(".env")));
    assert!(is_secret_path(Path::new(".env.local")));
    assert!(is_secret_path(Path::new("keys/id_ed25519")));
    assert!(is_secret_path(Path::new("certs/dev.pem")));
    assert!(is_secret_path(Path::new("vault.owoe")));
    assert!(is_secret_path(Path::new("machine.env")));
    assert!(!is_secret_path(Path::new("harness/rules/AGENTS.md")));

    // Secret files refused by read_safe_doc
    for forbidden in [
        "credentials/README.md",
        "secret-access/fetch.sh",
        "harness/rules/.env",
        "harness/rules/private.pem",
        "vault.owoe",
        "machine.env",
        "../outside.txt",
        "/etc/passwd",
        "~/secret",
    ] {
        let res = read_safe_doc(&owo_home, forbidden);
        assert!(
            res.is_err(),
            "expected RULE-036 / traversal refusal for '{forbidden}'"
        );
    }

    // Symlink inside $OWO_HOME refused
    let outside = tmp.path().join("outside.md");
    fs::write(&outside, "OUTSIDE DATA")?;
    let link = owo_home.join("harness/rules/escape.md");
    symlink(&outside, &link)?;
    assert!(read_safe_doc(&owo_home, "harness/rules/escape.md").is_err());

    // Oversized document (> 64 KiB) refused
    let big = owo_home.join("harness/rules/big.md");
    fs::write(&big, "a".repeat(MAX_DOC_BYTES + 16))?;
    assert!(read_safe_doc(&owo_home, "harness/rules/big.md").is_err());

    // machine.env key list strips secret-looking keys and never exposes values
    let keys = list_non_secret_machine_env_keys(&owo_home);
    assert_eq!(
        keys,
        vec!["BRANCH_HANDLE".to_string(), "PROJECT_ROOT".to_string()]
    );

    // harness.toml auto_execute_in_zone_b accepts true/false/omitted; rejects non-boolean & 0644
    let toml_path = config_dir.join("harness.toml");
    fs::write(
        &toml_path,
        "schema_version = 1\n[workspace]\nauto_execute_in_zone_b = true\n",
    )?;
    let summary = inspect_harness_toml(&config_dir);
    assert!(summary.valid);
    assert!(!summary.zone_b_policy_violation);
    assert!(summary.auto_execute_in_zone_b);

    fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o644))?;
    let insecure = inspect_harness_toml(&config_dir);
    assert!(!insecure.valid);

    // Top-level dotted key with non-boolean value still fails closed.
    fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o600))?;
    fs::write(
        &toml_path,
        "schema_version = 1\nworkspace.auto_execute_in_zone_b = 1\n",
    )?;
    let dotted = inspect_harness_toml(&config_dir);
    assert!(!dotted.valid);
    assert!(!dotted.auto_execute_in_zone_b);
    Ok(())
}

#[test]
fn zone_a_mutations_stage_prompt_user_cards_and_never_auto_execute() -> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("promptuser")?;
    let (owo_home, config_dir) = setup_fixture(tmp.path())?;
    let toml_path = config_dir.join("harness.toml");
    let before = fs::read_to_string(&toml_path)?;

    let ctx = HarnessContext::new(owo_home, config_dir, None);

    // Proposing a valid non-secret config edit stages a Micro-Approval Card and does not mutate disk.
    let edit_res = ctx.execute_tool(
        "owo_harness_propose_config_edit",
        &json!({
            "key": "monitor.refresh_interval_ms",
            "value": 500,
            "reason": "Faster refresh"
        }),
    )?;
    assert!(!edit_res.is_error);
    let edit_json: Value = serde_json::from_str(&edit_res.content[0].text)?;
    assert_eq!(
        edit_json.get("status"),
        Some(&Value::String("prompt_user_required".to_string()))
    );
    assert_eq!(
        edit_json.get("ui_surface"),
        Some(&Value::String("approve".to_string()))
    );
    assert_eq!(
        edit_json.get("auto_execute_in_zone_b"),
        Some(&Value::Bool(false))
    );
    assert_eq!(fs::read_to_string(&toml_path)?, before);

    // Proposing workspace.auto_execute_in_zone_b = true is accepted (boolean); non-boolean is rejected.
    let zone_b_ok = ctx.execute_tool(
        "owo_harness_propose_config_edit",
        &json!({
            "key": "workspace.auto_execute_in_zone_b",
            "value": true
        }),
    )?;
    assert!(!zone_b_ok.is_error);
    let zone_b_bad = ctx.execute_tool(
        "owo_harness_propose_config_edit",
        &json!({
            "key": "workspace.auto_execute_in_zone_b",
            "value": "yes"
        }),
    );
    assert!(zone_b_bad.is_err());

    // Requesting an allowlisted Zone A script action stages a Micro-Approval Card and never executes.
    let act_res = ctx.execute_tool(
        "owo_harness_request_script_action",
        &json!({
            "action": "sync",
            "args": ["--check"],
            "reason": "Check harness sync"
        }),
    )?;
    let act_json: Value = serde_json::from_str(&act_res.content[0].text)?;
    assert_eq!(
        act_json.get("status"),
        Some(&Value::String("prompt_user_required".to_string()))
    );
    assert_eq!(
        act_json.get("auto_execute_in_zone_b"),
        Some(&Value::Bool(false))
    );

    // Non-scalar values and oversized/non-string reasons are rejected.
    assert!(
        ctx.execute_tool(
            "owo_harness_propose_config_edit",
            &json!({ "key": "monitor.refresh_interval_ms", "value": { "nested": 1 } }),
        )
        .is_err()
    );
    assert!(
        ctx.execute_tool(
            "owo_harness_propose_config_edit",
            &json!({
                "key": "monitor.refresh_interval_ms",
                "value": 500,
                "reason": "r".repeat(257)
            }),
        )
        .is_err()
    );

    // Shell metacharacters and non-allowlisted actions are rejected.
    assert!(
        ctx.execute_tool(
            "owo_harness_request_script_action",
            &json!({ "action": "sync", "args": ["foo; rm -rf /"] }),
        )
        .is_err()
    );
    assert!(
        ctx.execute_tool(
            "owo_harness_request_script_action",
            &json!({ "action": "arbitrary_shell" }),
        )
        .is_err()
    );
    Ok(())
}

#[test]
fn service_rpc_v1_over_0600_unix_socket_enforces_perms_and_peer_auth() -> Result<(), Box<dyn Error>>
{
    let tmp = TempDir::new("rpc")?;
    let (owo_home, config_dir) = setup_fixture(tmp.path())?;
    let sock_dir = tmp.path().join("r");
    let sock_path = sock_dir.join("h.sock");

    let listener = bind_secure_unix_socket(&sock_path)?;

    // Verify 0700 parent dir and 0600 socket permissions.
    let dir_mode = fs::symlink_metadata(&sock_dir)?.permissions().mode() & 0o777;
    assert_eq!(dir_mode, 0o700);
    let sock_mode = fs::symlink_metadata(&sock_path)?.permissions().mode() & 0o777;
    assert_eq!(sock_mode, 0o600);
    verify_socket_file(&sock_path)?;

    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir, None));
    let server_ctx = Arc::clone(&ctx);
    let listener = Arc::new(listener);
    let server_listener = Arc::clone(&listener);
    let handle = thread::spawn(move || -> Result<(), String> {
        let (stream, _peer) = server_listener
            .accept_verified()
            .map_err(|e| e.to_string())?;
        serve_rpc_connection(stream, server_ctx.as_ref())
    });

    let (stream, peer) = connect_verified(&sock_path, Duration::from_secs(2))?;
    assert!(peer.pid > 0);
    let mut writer = stream.try_clone()?;
    let mut reader = BufReader::new(stream);

    // 1. ping
    let ping_req = RpcRequest {
        jsonrpc: "2.0".to_string(),
        id: json!(1),
        method: "ping".to_string(),
        params: json!({}),
    };
    write_frame(&mut writer, &ping_req)?;
    let ping_resp: RpcResponse = read_frame(&mut reader)?.ok_or("missing ping response")?;
    let ping: PingResult = serde_json::from_value(ping_resp.result.ok_or("missing ping result")?)?;
    assert!(ping.ok);
    assert_eq!(ping.service, "harness");

    // 2. health
    let health_req = RpcRequest {
        jsonrpc: "2.0".to_string(),
        id: json!(2),
        method: "health".to_string(),
        params: json!({}),
    };
    write_frame(&mut writer, &health_req)?;
    let health_resp: RpcResponse = read_frame(&mut reader)?.ok_or("missing health response")?;
    let health: HealthResult =
        serde_json::from_value(health_resp.result.ok_or("missing health result")?)?;
    assert_eq!(health.status, HealthStatus::Ok);

    // 3. service/describe
    let desc_req = RpcRequest {
        jsonrpc: "2.0".to_string(),
        id: json!(3),
        method: "service/describe".to_string(),
        params: json!({}),
    };
    write_frame(&mut writer, &desc_req)?;
    let desc_resp: RpcResponse = read_frame(&mut reader)?.ok_or("missing describe response")?;
    let desc: ServiceDescribeResult =
        serde_json::from_value(desc_resp.result.ok_or("missing describe result")?)?;
    assert_eq!(desc.protocol_version, SERVICE_RPC_VERSION);
    assert_eq!(desc.protocol_semver.as_deref(), Some(SERVICE_RPC_SEMVER));
    assert_eq!(desc.protocol_semver.as_deref(), Some("2.0.0"));
    assert_eq!(desc.service, "harness");
    assert!(desc.tools.iter().any(|t| t.name == "owo_harness_monitor_snapshot"));

    // 4. tools/call (short name forwarding compatible with owo mcp)
    let call_req = RpcRequest {
        jsonrpc: "2.0".to_string(),
        id: json!(4),
        method: "tools/call".to_string(),
        params: json!({ "name": "info", "arguments": {} }),
    };
    write_frame(&mut writer, &call_req)?;
    let call_resp: RpcResponse = read_frame(&mut reader)?.ok_or("missing call response")?;
    let call_res: ToolCallResult =
        serde_json::from_value(call_resp.result.ok_or("missing call result")?)?;
    assert!(!call_res.is_error);
    assert!(call_res.content[0].text.contains("\"auto_execute_in_zone_b\": false"));
    assert!(call_res.content[0].text.contains("\"protocol_semver\": \"2.0.0\""));

    // 5. tools/call RULE-036 refusal over control.sock returns JSON-RPC error
    let deny_req = RpcRequest {
        jsonrpc: "2.0".to_string(),
        id: json!(5),
        method: "tools/call".to_string(),
        params: json!({
            "name": "owo_harness_read_doc",
            "arguments": { "path": "credentials/README.md" }
        }),
    };
    write_frame(&mut writer, &deny_req)?;
    let deny_resp: RpcResponse = read_frame(&mut reader)?.ok_or("missing deny response")?;
    assert!(deny_resp.result.is_none());
    let deny_err = deny_resp.error.ok_or("missing deny error")?;
    assert_eq!(deny_err.code, -32000);
    assert!(deny_err.message.contains("RULE-036"));

    drop(writer);
    drop(reader);
    let server_res = handle.join().map_err(|_| "server thread panicked")?;
    server_res?;

    // Verify insecure socket permissions are rejected by verify_socket_file.
    fs::set_permissions(&sock_path, fs::Permissions::from_mode(0o660))?;
    assert!(verify_socket_file(&sock_path).is_err());
    Ok(())
}

#[test]
fn cli_rejects_retired_stdio_flag_and_supports_metadata_flags() -> Result<(), Box<dyn Error>> {
    let bin = env!("CARGO_BIN_EXE_owo-harness-mcp");

    let stdio_out = Command::new(bin).arg("--stdio").output()?;
    assert!(
        !stdio_out.status.success(),
        "expected --stdio to exit non-zero after standalone MCP stdio retirement"
    );
    let stderr = String::from_utf8(stdio_out.stderr)?;
    assert!(
        stderr.contains("unknown argument '--stdio'"),
        "expected unknown argument message, got: {stderr}"
    );

    let help_out = Command::new(bin).arg("--help").output()?;
    assert!(help_out.status.success());
    let help_text = String::from_utf8(help_out.stdout)?;
    assert!(
        !help_text.contains("--stdio"),
        "--help must not advertise retired --stdio flag: {help_text}"
    );
    assert!(help_text.contains("--serve-socket"));
    assert!(help_text.contains("--print-tools"));

    let version_out = Command::new(bin).arg("--version").output()?;
    assert!(version_out.status.success());
    let version_text = String::from_utf8(version_out.stdout)?;
    assert!(version_text.starts_with("owo-harness-mcp "));

    let tools_out = Command::new(bin).arg("--print-tools").output()?;
    assert!(tools_out.status.success());
    let tools_json: Value = serde_json::from_slice(&tools_out.stdout)?;
    let tools = tools_json
        .as_array()
        .ok_or("--print-tools must output a JSON array")?;
    assert!(tools.len() >= 9);
    Ok(())
}

#[test]
fn service_describe_result_protocol_semver_round_trip_and_legacy_compat()
-> Result<(), Box<dyn Error>> {
    let modern = ServiceDescribeResult {
        service: "harness".to_string(),
        version: "0.3.0".to_string(),
        protocol_version: SERVICE_RPC_VERSION,
        protocol_semver: Some(SERVICE_RPC_SEMVER.to_string()),
        tools: Vec::new(),
    };
    let encoded = serde_json::to_value(&modern)?;
    assert_eq!(encoded["protocol_semver"], json!("2.0.0"));
    let decoded: ServiceDescribeResult = serde_json::from_value(encoded)?;
    assert_eq!(decoded, modern);

    // Legacy payloads without `protocol_semver` deserialize cleanly as None and omit it on re-encode.
    let legacy_json = json!({
        "service": "harness",
        "version": "0.3.0",
        "protocol_version": 1,
        "tools": []
    });
    let legacy: ServiceDescribeResult = serde_json::from_value(legacy_json)?;
    assert_eq!(legacy.protocol_semver, None);
    let legacy_reencoded = serde_json::to_value(&legacy)?;
    assert!(legacy_reencoded.get("protocol_semver").is_none());
    Ok(())
}

//! End-to-end unit and integration tests for `owo-harness-mcp`:
//! - Tool schema & argument validation
//! - Read-only harness & `owo-monitor` telemetry queries
//! - Pillar 5 `prompt-user` Micro-Approval Card gating (`workspace.auto_execute_in_zone_b: false`)
//! - `0600` `AF_UNIX` socket permissions, `0700` parent dir, and peer auth
//! - CLI retirement of standalone `--stdio` mode
//! - `RULE-036` secret-path, symlink, and traversal refusal

use std::error::Error;
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::thread;
use owo_harness_mcp::ctl::build_ability_manifest;
use owo_harness_mcp::error::HarnessError;
use owo_harness_mcp::runner::{CommandOutput, CommandRequest, CommandRunner};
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
        let action = def.name.strip_prefix("owo_harness_").unwrap_or(&def.name);
        assert!(action.len() <= 28, "action '{action}' exceeds 28 chars");
        assert!(!action.contains("__"), "action '{action}' contains '__'");
        assert!(
            format!("mcp__owo__{}", def.name).len() <= 64,
            "MCP tool name for {} exceeds 64 chars",
            def.name
        );
        assert!(
            def.description.len() <= 160,
            "description for {} is {} B, max 160",
            def.name,
            def.description.len()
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
    let info_json = Value::Object(info_res);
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
    let skills_json = Value::Object(skills_res);
    let skills = skills_json
        .get("skills")
        .and_then(Value::as_array)
        .ok_or("missing skills array")?;
    assert!(skills.contains(&Value::String("harness/skills/ticket-runbook".to_string())));
    assert!(skills.contains(&Value::String("extensions/skills/custom-skill".to_string())));

    // owo_harness_list_docs & owo_harness_read_doc
    let docs_res = ctx.execute_tool("owo_harness_list_docs", &json!({}))?;
    let docs_json = Value::Object(docs_res);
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
    assert!(read_res.get("content").and_then(Value::as_str).unwrap_or("").contains("RULE-025"));

    // Retired list_audits / list_artifacts stay unknown; list_docs covers audits.
    assert!(ctx.execute_tool("owo_harness_list_audits", &json!({})).is_err());
    assert!(ctx.execute_tool("owo_harness_list_artifacts", &json!({ "limit": 10 })).is_err());
    let docs_audits = docs_json
        .get("audits")
        .and_then(Value::as_array)
        .ok_or("missing audits array")?;
    assert!(docs_audits.iter().any(|v| v.as_str().is_some_and(|p| p.contains("sample.md"))));

    // owo_harness_monitor_snapshot with fallback usage.txt (no monitor binary configured)
    let snap_res = ctx.execute_tool("owo_harness_monitor_snapshot", &json!({}))?;
    let snap_json = Value::Object(snap_res);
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
    let mon_json = Value::Object(mon_res);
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
    let policy_path = config_dir.join("mcp-policy.toml");
    fs::write(
        &policy_path,
        "schema_version = 1\n[services.harness]\nmode = \"prompt-user\"\n",
    )?;
    fs::set_permissions(&policy_path, fs::Permissions::from_mode(0o600))?;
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
    );
    match edit_res {
        Err(HarnessError::ApprovalRequired { approval_id, .. }) => {
            assert!(approval_id.starts_with("apr_"));
        }
        other => {
            return Err(format!(
                "expected ApprovalRequired, got {}",
                tool_result_kind(&other)
            )
            .into())
        }
    }
    assert_eq!(fs::read_to_string(&toml_path)?, before);

    // workspace.auto_execute_in_zone_b is schema-pinned false and is not MCP-editable.
    let zone_b_ok = ctx.execute_tool(
        "owo_harness_propose_config_edit",
        &json!({
            "key": "workspace.auto_execute_in_zone_b",
            "value": true
        }),
    );
    assert!(zone_b_ok.is_err());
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
        "owo_harness_sync",
        &json!({
            "dry_run": true,
            "reason": "Check harness sync"
        }),
    );
    assert!(matches!(act_res, Err(HarnessError::ApprovalRequired { .. })));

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
            "owo_harness_sync",
            &json!({ "repo": "foo; rm -rf /" }),
        )
        .is_err()
    );
    assert!(
        ctx.execute_tool(
            "owo_harness_request_script_action",
            &json!({ "action": "sync" }),
        )
        .is_err()
    );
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
    assert!(!help_text.contains("--serve-socket"));
    assert!(!help_text.contains("--socket"));
    for flag in ["--socket", "--serve-socket"] {
        let retired = Command::new(bin).args([flag, "--help"]).output()?;
        assert_eq!(retired.status.code(), Some(2));
    }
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
fn action_parity_real_execution_config_scripts_sync_ticket_proof_artifact_and_keep_awake()
-> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("parity")?;
    let (owo_home, config_dir) = setup_fixture(tmp.path())?;

    // Create sandboxed scripts under $OWO_HOME/harness/ for every Zone A action.
    for rel in [
        "harness/libexec/owo-sync",
        "harness/tools/ticket/ticket.sh",
        "harness/tools/artifact/artifact.sh",
        "harness/tools/ticket-close/ticket-close.sh",
        "harness/tools/macros/new-ticket.sh",
        "harness/tools/macros/new-chat.sh",
    ] {
        let p = owo_home.join(rel);
        if let Some(parent) = p.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::write(&p, format!("#!/bin/sh\necho \"RUN:{rel}:$*\"\nexit 0\n"))?;
        fs::set_permissions(&p, fs::Permissions::from_mode(0o700))?;
    }
    let fake_proof = owo_home.join("harness/tools/proof/proof.py");
    fs::create_dir_all(fake_proof.parent().ok_or("missing proof parent")?)?;
    fs::write(
        &fake_proof,
        "import sys\nprint('PROOF:' + '|'.join(sys.argv[1:]))\n",
    )?;
    fs::set_permissions(&fake_proof, fs::Permissions::from_mode(0o700))?;

    let ctx = HarnessContext::new(owo_home.clone(), config_dir.clone(), None);

    // 1. Real atomic config edit under default-open Allow (including monitor.project_markers).
    let cfg_res = ctx.execute_tool(
        "owo_harness_propose_config_edit",
        &json!({
            "key": "monitor.project_markers",
            "value": [".git", "Cargo.toml", "AGENTS.md"],
            "reason": "Track Rust crates"
        }),
    )?;
    let cfg_json = Value::Object(cfg_res);
    assert_eq!(cfg_json["status"], json!("saved"));
    assert_eq!(cfg_json["saved_on_disk"], json!(true));
    assert_eq!(cfg_json["applied_running"], json!(false));
    assert_eq!(cfg_json["reload_required"], json!(true));
    assert_eq!(cfg_json["applied_state"], json!("restart_required"));
    let toml_path = config_dir.join("harness.toml");
    let toml_mode = fs::symlink_metadata(&toml_path)?.permissions().mode() & 0o777;
    assert_eq!(toml_mode, 0o600);
    let toml_text = fs::read_to_string(&toml_path)?;
    assert!(toml_text.contains("project_markers = [\".git\", \"Cargo.toml\", \"AGENTS.md\"]"));
    assert!(inspect_harness_toml(&config_dir).valid);

    // 2. Real keep_awake query + disable + enable. toggle is rejected.
    let ka_status = ctx.execute_tool("owo_harness_keep_awake", &json!({ "action": "status" }))?;
    let ka_json = Value::Object(ka_status);
    assert_eq!(ka_json["configured_enabled"], json!(true));

    let ka_off = ctx.execute_tool("owo_harness_keep_awake", &json!({ "action": "disable" }))?;
    let ka_off_json = Value::Object(ka_off);
    assert_eq!(ka_off_json["saved_on_disk"], json!(true));
    assert_eq!(ka_off_json["applied_running"], json!(false));
    assert_eq!(ka_off_json["keep_awake"], json!("Inactive"));
    assert_eq!(ka_off_json["configured_enabled"], json!(false));

    assert!(
        ctx.execute_tool("owo_harness_keep_awake", &json!({ "action": "toggle" }))
            .is_err()
    );
    let ka_on = ctx.execute_tool("owo_harness_keep_awake", &json!({ "action": "enable" }))?;
    let ka_on_json = Value::Object(ka_on);
    assert_eq!(ka_on_json["configured_enabled"], json!(true));

    // 3. Dedicated tools replace retired request_script_action.
    assert!(
        ctx.execute_tool("owo_harness_request_script_action", &json!({ "action": "sync" }))
            .is_err()
    );
    let artifact_target = tmp.path().join("a.html");
    fs::write(&artifact_target, "<html></html>")?;
    let artifact_target = artifact_target.to_string_lossy().into_owned();
    for (tool, payload) in [
        ("owo_harness_sync", json!({ "dry_run": true })),
        ("owo_harness_artifact", json!({ "subcommand": "open", "title": "My Plan", "target": artifact_target })),
        ("owo_harness_ticket", json!({ "subcommand": "close", "issue": 137, "dry_run": true })),
        ("owo_harness_new_ticket", json!({ "request": "Fix login", "no_launch": true })),
        ("owo_harness_new_chat", json!({ "description": "Quick chat", "no_launch": true })),
    ] {
        let res = ctx.execute_tool(tool, &payload)?;
        let out = Value::Object(res);
        assert_eq!(out["executed"], json!(true), "tool {tool}");
        assert_eq!(out["ok"], json!(true), "tool {tool}");
    }

    // 4. Real sync across all modes + --repo.
    let fake_repo = tmp.path().join("fake_repo");
    fs::create_dir_all(&fake_repo)?;
    let repo_str = fake_repo.to_string_lossy().into_owned();
    for (label, payload, expected_flag) in [
        ("sync", json!({ "dry_run": true, "repo": repo_str }), "--dry-run"),
        ("doctor", json!({ "doctor": true, "repo": repo_str }), "--doctor"),
        ("migrate", json!({ "migrate": true, "accept_personal": true }), "--migrate"),
        ("bump", json!({ "bump": true, "yes": true }), "bump"),
        ("uninstall", json!({ "uninstall": true, "dry_run": true }), "--uninstall"),
    ] {
        let res = ctx.execute_tool("owo_harness_sync", &payload)?;
        let out = Value::Object(res);
        assert_eq!(out["executed"], json!(true), "sync mode {label}");
        assert_eq!(out["ok"], json!(true), "sync mode {label}");
        assert!(
            out["stdout"]
                .as_str()
                .is_some_and(|s| s.contains(expected_flag)),
            "expected {expected_flag} in stdout for {label}: {out}"
        );
    }
    match ctx.execute_tool("owo_harness_sync", &json!({ "bump": true, "auto_markdown": true })) {
        Err(HarnessError::InvalidParams { message }) => {
            assert!(
                message.contains("auto_markdown"),
                "expected InvalidParams message to name auto_markdown"
            );
        }
        Err(_) => return Err("expected InvalidParams error for removed auto_markdown".into()),
        Ok(_) => return Err("expected removed auto_markdown argument to fail closed".into()),
    }

    // 5. Real ticket (all 12 Mechanism A + runbook subcommands).
    for (sub, payload) in [
        ("survey", json!({ "subcommand": "survey", "include_others": true, "include_review_owed": true })),
        ("file", json!({ "subcommand": "file", "title": "Sample", "body": "Plan body", "repo": "OwO-Workshop/owo-harness" })),
        ("claim", json!({ "subcommand": "claim", "issue": 137, "ttl": 60, "actor": "ck@host/a1b2c3d4", "repo": "OwO-Workshop/owo-harness" })),
        ("handoff", json!({ "subcommand": "handoff", "issue": 137, "driver": "ck@host/drv00001", "to": "ck@host/wrk00002", "actor": "ck@host/wrk00001", "force_reason": "merge train" })),
        ("renew", json!({ "subcommand": "renew", "issue": 137, "ttl": 90 })),
        ("release", json!({ "subcommand": "release", "issue": 137 })),
        ("verify", json!({ "subcommand": "verify", "issue": 137 })),
        ("who", json!({ "subcommand": "who", "issue": 137, "json": true })),
        ("step", json!({ "subcommand": "step", "issue": 137, "step": 3 })),
        ("tick", json!({ "subcommand": "tick", "issue": 137, "step": 3, "log": "done", "next": 4 })),
        ("block", json!({ "subcommand": "block", "issue": 137, "blocker": 136 })),
        ("needs-human", json!({ "subcommand": "needs-human", "issue": 137, "message": "Please check" })),
        ("close", json!({ "subcommand": "close", "issue": 137, "dry_run": true })),
        ("ensure-labels", json!({ "subcommand": "ensure-labels" })),
    ] {
        let res = ctx.execute_tool("owo_harness_ticket", &payload)?;
        let out = Value::Object(res);
        assert_eq!(out["executed"], json!(true), "ticket {sub}");
        assert_eq!(out["ok"], json!(true), "ticket {sub}");
        assert!(out["stdout"].as_str().is_some_and(|s| s.contains(sub)));
        if sub == "survey" {
            assert!(out["stdout"].as_str().is_some_and(|s| s.contains("--include-review-owed")));
        }
        if sub == "handoff" {
            assert!(out["stdout"].as_str().is_some_and(|s| s.contains("--actor")));
        }
    }
    assert!(matches!(
        ctx.execute_tool(
            "owo_harness_ticket",
            &json!({ "subcommand": "survey", "include_review_owed": "yes" })
        ),
        Err(HarnessError::InvalidParams { .. })
    ));

    // 6. Real proof invocation.
    let attach_file = tmp.path().join("sample.txt");
    fs::write(&attach_file, "hello")?;
    let proof_res = ctx.execute_tool(
        "owo_harness_proof",
        &json!({
            "title": "Ticket 137 Proof",
            "run": ["ok=true"],
            "expect_fail": ["bad=false"],
            "expect_match": ["saved=saved_on_disk..true"],
            "attach": [format!("note={}", attach_file.display())],
            "no_open": true
        }),
    )?;
    let proof_out = Value::Object(proof_res);
    assert_eq!(proof_out["executed"], json!(true));
    assert_eq!(proof_out["ok"], json!(true));
    assert!(
        proof_out["stdout"].as_str().is_some_and(|s| {
            s.contains("--title|Ticket 137 Proof")
                && s.contains("--no-open")
                && s.contains("--expect-match|saved=saved_on_disk..true")
        })
    );

    // 7. Real artifact (list, open, latest, number, pull).
    for (sub, payload) in [
        ("list", json!({ "subcommand": "list" })),
        ("open", json!({ "subcommand": "open", "title": "Plan", "target": "https://example.com" })),
        ("latest", json!({ "subcommand": "latest" })),
        ("number", json!({ "subcommand": "number", "number": 2 })),
        ("pull", json!({ "subcommand": "pull", "host": "mini" })),
    ] {
        let res = ctx.execute_tool("owo_harness_artifact", &payload)?;
        let out = Value::Object(res);
        assert_eq!(out["executed"], json!(true), "artifact {sub}");
        assert_eq!(out["ok"], json!(true), "artifact {sub}");
    }

    // 8. Real new_ticket and new_chat tools.
    let nt_res = ctx.execute_tool(
        "owo_harness_new_ticket",
        &json!({ "request": "Parity check", "name": "Parity-Check", "repos": ["owo-harness"], "no_launch": true }),
    )?;
    let nt_out = Value::Object(nt_res);
    assert_eq!(nt_out["executed"], json!(true));
    assert_eq!(nt_out["ok"], json!(true));

    let nc_res = ctx.execute_tool(
        "owo_harness_new_chat",
        &json!({ "description": "Parity chat", "name": "Parity-Chat", "no_launch": true }),
    )?;
    let nc_out = Value::Object(nc_res);
    assert_eq!(nc_out["executed"], json!(true));
    assert_eq!(nc_out["ok"], json!(true));

    Ok(())
}

#[test]
fn readme_and_aliases_match_exact_ability_manifest_commands() -> Result<(), Box<dyn Error>> {
    let manifest_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
    let readme = fs::read_to_string(manifest_dir.join("README.md"))?;
    let defs = HarnessContext::tool_definitions();
    for def in &defs {
        assert!(
            readme.contains(&format!("`{}`", def.name)),
            "tools/mcp/README.md missing tool `{}`",
            def.name
        );
        let action = def.name.strip_prefix("owo_harness_").unwrap_or(&def.name);
        let cmd = format!("harness.{action}");
        assert!(
            readme.contains(&format!("`{cmd}`")),
            "tools/mcp/README.md missing ability command `{cmd}`"
        );
    }

    let aliases = fs::read_to_string(manifest_dir.join("../aliases/aliases.sh"))?;
    assert!(
        aliases.contains("owo_bin"),
        "tools/aliases/aliases.sh must resolve owo via owo_bin()"
    );
    for expected in [
        "mux caffeine",
        "harness monitor_snapshot",
        "harness new_chat",
        "harness new_ticket",
        "harness artifact",
    ] {
        assert!(
            aliases.contains(expected),
            "tools/aliases/aliases.sh missing expected v2 route: {expected}"
        );
    }
    Ok(())
}

#[test]
fn headless_macros_new_ticket_and_new_chat_do_not_block_on_stdin() -> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("macros-headless")?;
    let owo_home = tmp.path().join("owo_home");
    let workspace = tmp.path().join("workspace");
    fs::create_dir_all(&owo_home)?;
    fs::create_dir_all(&workspace)?;
    fs::write(
        owo_home.join("machine.env"),
        format!(
            "AGENT_COMMAND=(true)\nQUICK_MODEL_COMMAND=(echo \"Quick-Name\")\nWORKSPACE_FOLDER=\"{}\"\n",
            workspace.display()
        ),
    )?;

    let manifest_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
    let new_ticket = manifest_dir.join("../macros/new-ticket.sh");
    let new_chat = manifest_dir.join("../macros/new-chat.sh");

    let nt_out = Command::new("bash")
        .arg(&new_ticket)
        .args(["--yes", "--no-launch", "--name", "Headless-Ticket", "--request", "Test headless ticket"])
        .env("OWO_HOME", &owo_home)
        .stdin(std::process::Stdio::null())
        .output()?;
    assert!(
        nt_out.status.success(),
        "new-ticket.sh failed: {}",
        String::from_utf8_lossy(&nt_out.stderr)
    );
    let ticket_dir = PathBuf::from(String::from_utf8_lossy(&nt_out.stdout).trim());
    assert!(ticket_dir.is_dir(), "expected ticket dir at {}", ticket_dir.display());
    assert!(fs::read_to_string(ticket_dir.join("plan.md"))?.contains("Test headless ticket"));

    let nc_out = Command::new("bash")
        .arg(&new_chat)
        .args(["--yes", "--no-launch", "--name", "Headless-Chat", "--description", "Test headless chat"])
        .env("OWO_HOME", &owo_home)
        .stdin(std::process::Stdio::null())
        .output()?;
    assert!(
        nc_out.status.success(),
        "new-chat.sh failed: {}",
        String::from_utf8_lossy(&nc_out.stderr)
    );
    let chat_dir = PathBuf::from(String::from_utf8_lossy(&nc_out.stdout).trim());
    assert!(chat_dir.is_dir(), "expected chat dir at {}", chat_dir.display());
    assert!(fs::read_to_string(chat_dir.join("README.md"))?.contains("Test headless chat"));

    Ok(())
}

#[test]
fn fuzz_tier4_argument_injection_traversal_oversized_arrays_and_rule036_zero_panics()
-> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("fuzz-t4")?;
    let (owo_home, config_dir) = setup_fixture(tmp.path())?;
    let ctx = HarnessContext::new(owo_home, config_dir, None);

    // 1. Oversized & malicious monitor.project_markers arrays.
    let too_many: Vec<String> = (0..17).map(|i| format!("marker{i}")).collect();
    for bad_markers in [
        json!([]),
        json!(too_many),
        json!(["a".repeat(65)]),
        json!(["../escape"]),
        json!(["foo/bar"]),
        json!(["bad;rm"]),
        json!([".env"]),
        json!(["secrets.pem"]),
        json!([123]),
    ] {
        assert!(
            matches!(
                ctx.execute_tool(
                    "owo_harness_propose_config_edit",
                    &json!({ "key": "monitor.project_markers", "value": bad_markers }),
                ),
                Err(HarnessError::InvalidParams { .. } | HarnessError::SecretRejected { .. })
            ),
            "expected rejection for bad monitor.project_markers: {bad_markers}"
        );
    }

    // 2. --repo traversal, shell metacharacters, and RULE-036 secret paths.
    for bad_repo in [
        "../outside",
        "/tmp/foo;rm -rf /",
        "/tmp/foo|cat",
        "credentials/repo",
        "secret-access/repo",
        "/tmp/id_ed25519",
    ] {
        assert!(
            ctx.execute_tool("owo_harness_sync", &json!({ "doctor": true, "repo": bad_repo }))
                .is_err(),
            "expected rejection for bad sync repo: {bad_repo}"
        );
    }

    // 3. proof --attach / --out traversal & secret paths.
    for bad_attach in [
        "leak=../secret.txt",
        "leak=credentials/README.md",
        "leak=/etc/.env",
        "no_equals_sign",
        "=missing_label",
        "missing_val=",
    ] {
        assert!(
            ctx.execute_tool(
                "owo_harness_proof",
                &json!({ "title": "Fuzz", "attach": [bad_attach], "no_open": true }),
            )
            .is_err(),
            "expected rejection for bad proof attach: {bad_attach}"
        );
    }
    assert!(
        ctx.execute_tool(
            "owo_harness_proof",
            &json!({ "title": "Fuzz", "out": "../escape.html", "no_open": true }),
        )
        .is_err()
    );

    // 4. artifact pull hostile hostnames & open traversal/secrets.
    for bad_host in ["-oProxyCommand=id", "host;id", "host$(id)", "../host", ""] {
        assert!(
            ctx.execute_tool(
                "owo_harness_artifact",
                &json!({ "subcommand": "pull", "host": bad_host }),
            )
            .is_err(),
            "expected rejection for bad artifact host: {bad_host}"
        );
    }
    assert!(
        ctx.execute_tool(
            "owo_harness_artifact",
            &json!({ "subcommand": "open", "title": "x", "target": "../secret.html" }),
        )
        .is_err()
    );

    // 5. ticket injection & bad repo slugs.
    for bad_slug in ["../evil", "owner/repo;id", "no-slash", "a/b/c"] {
        assert!(
            ctx.execute_tool(
                "owo_harness_ticket",
                &json!({ "subcommand": "claim", "issue": 1, "repo": bad_slug }),
            )
            .is_err(),
            "expected rejection for bad ticket repo: {bad_slug}"
        );
    }
    assert!(
        ctx.execute_tool(
            "owo_harness_ticket",
            &json!({ "subcommand": "step", "issue": 1, "step": 99 }),
        )
        .is_err()
    );
    assert!(
        ctx.execute_tool(
            "owo_harness_ticket",
            &json!({ "subcommand": "claim", "issue": 1, "actor": "../evil" }),
        )
        .is_err()
    );
    assert!(
        ctx.execute_tool(
            "owo_harness_ticket",
            &json!({ "subcommand": "claim", "issue": 1, "force": true }),
        )
        .is_err()
    );

    // 6. Symlink escape refused in proof --attach, proof --summary, and sync --repo (RULE-036).
    let secret_target = tmp.path().join("owo_home/credentials/README.md");
    let innocent_link = tmp.path().join("innocent.txt");
    symlink(&secret_target, &innocent_link)?;
    assert!(
        ctx.execute_tool(
            "owo_harness_proof",
            &json!({
                "title": "Symlink Fuzz",
                "attach": [format!("leak={}", innocent_link.display())],
                "no_open": true
            }),
        )
        .is_err()
    );
    assert!(
        ctx.execute_tool(
            "owo_harness_proof",
            &json!({
                "title": "Summary Symlink Fuzz",
                "summary": innocent_link.display().to_string(),
                "no_open": true
            }),
        )
        .is_err()
    );
    assert!(
        ctx.execute_tool(
            "owo_harness_sync",
            &json!({ "doctor": true, "repo": innocent_link.display().to_string() }),
        )
        .is_err()
    );

    // 7. Multiline TOML array replacement in harness.toml leaves no dangling lines.
    let multiline_toml = "schema_version = 1\n[monitor]\nproject_markers = [\n  \".git\",\n  \"docs\",\n]\nkeep_awake = true\n";
    let updated_ml = owo_harness_mcp::security::apply_toml_key_update(
        multiline_toml,
        "monitor.project_markers",
        &json!([".git", "Cargo.toml"]),
    )?;
    assert!(updated_ml.contains("project_markers = [\".git\", \"Cargo.toml\"]"));
    assert!(!updated_ml.contains("\"docs\""));
    assert!(updated_ml.contains("keep_awake = true"));

    // 8. Truncated < 6-column usage TSV fails closed (None) and concurrent keep_awake disables serialize under flock.
    assert_eq!(
        owo_harness_mcp::state::parse_usage_summary("1700000000\t25\t2h\n", 1_700_000_600),
        None
    );
    let disable_dir = tmp.path().join("disable_cfg");
    fs::create_dir_all(&disable_dir)?;
    fs::set_permissions(&disable_dir, fs::Permissions::from_mode(0o700))?;
    let disable_toml = disable_dir.join("harness.toml");
    fs::write(&disable_toml, "schema_version = 1\n[monitor]\nkeep_awake = true\n")?;
    fs::set_permissions(&disable_toml, fs::Permissions::from_mode(0o600))?;
    let disable_ctx = Arc::new(HarnessContext::new(
        tmp.path().join("owo_home"),
        disable_dir.clone(),
        None,
    ));
    let barrier = Arc::new(std::sync::Barrier::new(2));
    let mut handles = Vec::new();
    for _ in 0..2 {
        let c = Arc::clone(&disable_ctx);
        let b = Arc::clone(&barrier);
        handles.push(thread::spawn(move || {
            b.wait();
            c.execute_tool("owo_harness_keep_awake", &json!({ "action": "disable" }))
        }));
    }
    for h in handles {
        let res = h.join().map_err(|_| "disable worker panicked")??;
        assert_eq!(
            res.get("configured_enabled").and_then(Value::as_bool),
            Some(false)
        );
    }
    assert_eq!(inspect_harness_toml(&disable_dir).keep_awake, Some(false));

    Ok(())
}

fn tool_result_kind(
    result: &Result<owo_harness_mcp::tools::ActionOutput, HarnessError>,
) -> &'static str {
    match result {
        Ok(_) => "Ok",
        Err(HarnessError::SecretRejected { .. }) => "SecretRejected",
        Err(HarnessError::PolicyDenied { .. }) => "PolicyDenied",
        Err(HarnessError::ApprovalRequired { .. }) => "ApprovalRequired",
        Err(HarnessError::MethodNotFound { .. }) => "MethodNotFound",
        Err(HarnessError::InvalidParams { .. }) => "InvalidParams",
        Err(HarnessError::Unavailable { .. }) => "Unavailable",
        Err(HarnessError::Timeout { .. }) => "Timeout",
        Err(HarnessError::Internal { .. }) => "Internal",
    }
}

fn write_policy(config_dir: &Path, mode: &str) -> Result<(), Box<dyn Error>> {
    let policy_path = config_dir.join("mcp-policy.toml");
    fs::write(
        &policy_path,
        format!("schema_version = 1\n[services.harness]\nmode = \"{mode}\"\n"),
    )?;
    fs::set_permissions(&policy_path, fs::Permissions::from_mode(0o600))?;
    Ok(())
}

fn install_fake_ticket(owo_home: &Path) -> Result<(), Box<dyn Error>> {
    let ticket = owo_home.join("harness/tools/ticket/ticket.sh");
    fs::create_dir_all(ticket.parent().ok_or("missing ticket parent")?)?;
    fs::write(&ticket, "#!/bin/sh\necho \"ticket:$*\"\nexit 0\n")?;
    fs::set_permissions(&ticket, fs::Permissions::from_mode(0o700))?;
    Ok(())
}

#[test]
fn unified_gate_read_only_deny_and_prompt_user_match_across_entry_points()
-> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("gate")?;
    let (owo_home, config_dir) = setup_fixture(tmp.path())?;
    install_fake_ticket(&owo_home)?;
    let toml_path = config_dir.join("harness.toml");
    let before = fs::read(&toml_path)?;

    write_policy(&config_dir, "read-only")?;
    let ctx = HarnessContext::new(owo_home.clone(), config_dir.clone(), None);
    assert!(
        ctx.execute_tool("owo_harness_ticket", &json!({ "subcommand": "survey" }))
            .is_ok()
    );
    assert!(matches!(
        ctx.execute_tool(
            "owo_harness_ticket",
            &json!({ "subcommand": "claim", "issue": 1 })
        ),
        Err(HarnessError::PolicyDenied { .. })
    ));
    assert!(matches!(
        ctx.execute_tool(
            "owo_harness_propose_config_edit",
            &json!({ "key": "monitor.refresh_interval_ms", "value": 500 })
        ),
        Err(HarnessError::PolicyDenied { .. })
    ));

    write_policy(&config_dir, "deny")?;
    let ctx = HarnessContext::new(owo_home.clone(), config_dir.clone(), None);
    assert!(matches!(
        ctx.execute_tool("owo_harness_ticket", &json!({ "subcommand": "survey" })),
        Err(HarnessError::PolicyDenied { .. })
    ));
    assert!(matches!(
        ctx.execute_tool(
            "owo_harness_propose_config_edit",
            &json!({ "key": "monitor.refresh_interval_ms", "value": 500 })
        ),
        Err(HarnessError::PolicyDenied { .. })
    ));

    write_policy(&config_dir, "prompt-user")?;
    let ctx = HarnessContext::new(owo_home, config_dir, None);
    match ctx.execute_tool(
        "owo_harness_propose_config_edit",
        &json!({ "key": "monitor.refresh_interval_ms", "value": 500 }),
    ) {
        Err(HarnessError::ApprovalRequired { approval_id, .. }) => {
            assert!(approval_id.starts_with("apr_"));
        }
        other => {
            return Err(format!(
                "expected ApprovalRequired, got {}",
                tool_result_kind(&other)
            )
            .into())
        }
    }
    assert_eq!(fs::read(&toml_path)?, before);
    Ok(())
}

#[test]
fn typed_errors_do_not_classify_from_caller_keywords() -> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("typed-err")?;
    let (owo_home, config_dir) = setup_fixture(tmp.path())?;
    let toml_path = config_dir.join("harness.toml");
    let before = fs::read(&toml_path)?;
    let ctx = HarnessContext::new(owo_home, config_dir, None);

    assert!(matches!(
        ctx.execute_tool(
            "owo_harness_propose_config_edit",
            &json!({ "key": "monitor.secret_note", "value": 1 })
        ),
        Err(HarnessError::InvalidParams { .. })
    ));
    assert!(matches!(
        ctx.execute_tool(
            "owo_harness_keep_awake",
            &json!({ "action": "not found" })
        ),
        Err(HarnessError::InvalidParams { .. })
    ));
    assert!(matches!(
        ctx.execute_tool(
            "owo_harness_read_doc",
            &json!({ "path": "credentials/README.md" })
        ),
        Err(HarnessError::SecretRejected { .. })
    ));
    assert_eq!(fs::read(&toml_path)?, before);
    Ok(())
}

#[test]
fn print_tools_and_ability_manifest_share_thirteen_action_registry() -> Result<(), Box<dyn Error>> {
    let defs = HarnessContext::tool_definitions();
    assert_eq!(defs.len(), 13);
    let specs = owo_harness_mcp::tools::action_specs();
    assert_eq!(specs.len(), 13);
    let manifest = build_ability_manifest();
    assert_eq!(manifest.commands.len(), 13);
    for spec in specs {
        let def = defs
            .iter()
            .find(|d| d.name == format!("owo_harness_{}", spec.action))
            .ok_or("missing tool def")?;
        let mut schema_keys: Vec<String> = def
            .input_schema
            .get("properties")
            .and_then(Value::as_object)
            .map(|props| props.keys().cloned().collect())
            .unwrap_or_default();
        schema_keys.sort();
        let mut allowed: Vec<String> = spec.allowed_keys.iter().map(|k| (*k).to_string()).collect();
        allowed.sort();
        assert_eq!(
            schema_keys, allowed,
            "schema properties and allowed keys drifted for {}",
            spec.action
        );
        assert!(
            manifest
                .commands
                .iter()
                .any(|c| c.name == format!("harness.{}", spec.action))
        );
    }
    Ok(())
}

fn write_bound_approval(
    approvals_dir: &Path,
    config_dir: &Path,
    token: &str,
    command: &str,
    arguments: &Value,
    target: &str,
) -> Result<(), Box<dyn Error>> {
    fs::create_dir_all(approvals_dir)?;
    fs::set_permissions(approvals_dir, fs::Permissions::from_mode(0o700))?;
    let revision = owo_harness_mcp::security::current_config_revision(config_dir)?;
    let path = approvals_dir.join(format!("{token}.json"));
    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)?
        .as_millis() as u64;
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

#[test]
fn approval_token_rejects_substituted_arguments_and_stale_revision() -> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("approval-bind")?;
    let (owo_home, config_dir) = setup_fixture(tmp.path())?;
    write_policy(&config_dir, "prompt-user")?;
    let approvals_dir = tmp.path().join("approvals");
    let ctx = HarnessContext::new(owo_home, config_dir.clone(), None);
    let toml_path = config_dir.join("harness.toml");
    let before = fs::read(&toml_path)?;

    let approved_args = json!({ "key": "monitor.no_color", "value": true });
    write_bound_approval(
        &approvals_dir,
        &config_dir,
        "apr_aaaabbbbccccdddd0001",
        "harness.propose_config_edit",
        &approved_args,
        "monitor.no_color",
    )?;
    let substituted = ctx.authorize_and_dispatch(
        "propose_config_edit",
        &json!({ "key": "monitor.keep_awake", "value": false }),
        Some("apr_aaaabbbbccccdddd0001"),
        Some(&approvals_dir),
    );
    assert!(matches!(
        substituted,
        Err(HarnessError::ApprovalRequired { .. })
    ));
    assert_eq!(fs::read(&toml_path)?, before);
    assert!(approvals_dir.join("apr_aaaabbbbccccdddd0001.json").exists());

    let stale_token = "apr_aaaabbbbccccdddd0002";
    write_bound_approval(
        &approvals_dir,
        &config_dir,
        stale_token,
        "harness.propose_config_edit",
        &approved_args,
        "monitor.no_color",
    )?;
    fs::write(
        &toml_path,
        "schema_version = 1\n[workspace]\nauto_execute_in_zone_b = false\n[monitor]\nno_color = false\n",
    )?;
    fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o600))?;
    let after_external = fs::read(&toml_path)?;
    let stale = ctx.authorize_and_dispatch(
        "propose_config_edit",
        &approved_args,
        Some(stale_token),
        Some(&approvals_dir),
    );
    assert!(matches!(stale, Err(HarnessError::ApprovalRequired { .. })));
    assert_eq!(fs::read(&toml_path)?, after_external);
    Ok(())
}

#[test]
fn config_edit_cas_conflict_leaves_disk_unchanged_and_reports_saved_vs_applied()
-> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("cas")?;
    let (owo_home, config_dir) = setup_fixture(tmp.path())?;
    let ctx = HarnessContext::new(owo_home, config_dir.clone(), None);
    let toml_path = config_dir.join("harness.toml");
    let before = fs::read(&toml_path)?;
    let stale = "0".repeat(64);
    let conflict = ctx.execute_tool(
        "owo_harness_propose_config_edit",
        &json!({
            "key": "monitor.no_color",
            "value": true,
            "expected_rev": stale
        }),
    );
    match conflict {
        Err(HarnessError::InvalidParams { message }) => {
            assert!(message.contains("CONFIG_CONFLICT"));
        }
        other => {
            return Err(format!(
                "expected CONFIG_CONFLICT, got {}",
                tool_result_kind(&other)
            )
            .into());
        }
    }
    assert_eq!(fs::read(&toml_path)?, before);

    let rev = owo_harness_mcp::security::current_config_revision(&config_dir)?;
    let saved = ctx.execute_tool(
        "owo_harness_propose_config_edit",
        &json!({
            "key": "monitor.no_color",
            "value": true,
            "expected_rev": rev
        }),
    )?;
    assert_eq!(saved.get("saved_on_disk"), Some(&Value::Bool(true)));
    assert_eq!(saved.get("applied_running"), Some(&Value::Bool(false)));
    assert_eq!(saved.get("reload_required"), Some(&Value::Bool(true)));
    assert_eq!(
        saved.get("applied_state"),
        Some(&Value::String("restart_required".to_string()))
    );

    let again = ctx.execute_tool("owo_harness_keep_awake", &json!({ "action": "enable" }))?;
    assert_eq!(
        again.get("status"),
        Some(&Value::String("already_in_target_state".to_string()))
    );
    assert_eq!(again.get("changed"), Some(&Value::Bool(false)));
    assert_eq!(again.get("saved_on_disk"), Some(&Value::Bool(false)));
    assert!(again.get("reload_required").is_none());

    let stale_noop = ctx.execute_tool(
        "owo_harness_keep_awake",
        &json!({
            "action": "enable",
            "expected_rev": "0".repeat(64)
        }),
    );
    match stale_noop {
        Err(HarnessError::InvalidParams { message }) => {
            assert!(message.contains("CONFIG_CONFLICT"));
        }
        other => {
            return Err(format!(
                "expected CONFIG_CONFLICT on stale keep_awake rev, got {}",
                tool_result_kind(&other)
            )
            .into());
        }
    }
    Ok(())
}

struct IsolatedTicketRunner {
    work_dir: PathBuf,
    path_env: String,
    bare_origin: PathBuf,
    actor: String,
    fixture_dir: PathBuf,
    fake_log: PathBuf,
}

impl CommandRunner for IsolatedTicketRunner {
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

struct RealTicketFixture {
    bare: PathBuf,
    fixture_dir: PathBuf,
    fake_log: PathBuf,
    runner: Arc<IsolatedTicketRunner>,
}

fn setup_real_ticket_fixture(
    root: &Path,
    owo_home: &Path,
) -> Result<RealTicketFixture, Box<dyn Error>> {
    let ticket_src = Path::new(env!("CARGO_MANIFEST_DIR")).join("../ticket");
    let ticket_dst = owo_home.join("harness/tools/ticket");
    fs::create_dir_all(&ticket_dst)?;
    for name in ["ticket.sh", "ownership.py", "rollout.py"] {
        fs::copy(ticket_src.join(name), ticket_dst.join(name))?;
    }
    fs::set_permissions(ticket_dst.join("ticket.sh"), fs::Permissions::from_mode(0o700))?;

    let bare = root.join("bare/origin.git");
    let work = root.join("work");
    let bin_dir = root.join("bin");
    let fixture_dir = root.join("fixture");
    let fake_log = root.join("gh.log");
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
    let tree = tree.trim();
    for (num, payload) in [
        (
            78,
            r#"{"v":1,"issue":78,"actor":"bot-a@host/00000001","actor_type":"agent","driver":null,"lease_epoch":1,"branch":"main","claimed_at":"2026-12-01T00:00:00Z","expires_at":"2099-01-01T00:00:00Z","gh_user":"me"}"#,
        ),
        (
            99,
            r#"{"v":1,"issue":99,"actor":"old@host/00000099","actor_type":"agent","driver":null,"lease_epoch":1,"branch":"main","claimed_at":"2026-12-01T00:00:00Z","expires_at":"2099-01-01T00:00:00Z","gh_user":"me"}"#,
        ),
    ] {
        let oid = String::from_utf8(
            Command::new("git")
                .args(["--git-dir"])
                .arg(&bare)
                .args(["commit-tree", tree, "-m", payload])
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
                .args(["update-ref", &format!("refs/owo/claims/{num}"), oid.trim()])
                .status()?
                .success()
        );
    }

    fs::write(
        fixture_dir.join("open_issues.json"),
        r#"[[{"number":78,"state":"open","title":"Open mine","html_url":"https://github.com/o/r/issues/78","user":{"login":"me"},"assignees":[{"login":"me"}],"labels":[]},{"number":80,"state":"open","title":"Open other","html_url":"https://github.com/o/r/issues/80","user":{"login":"other"},"assignees":[],"labels":[]}]]"#,
    )?;
    fs::write(
        fixture_dir.join("review_owed.json"),
        r#"[[{"number":90,"state":"closed","title":"Review mine","html_url":"https://github.com/o/r/issues/90","user":{"login":"me"},"assignees":[{"login":"me"}],"labels":[{"name":"ready-for-human"}],"closed_at":"2026-12-05T12:00:00Z"},{"number":91,"state":"closed","title":"Review other","html_url":"https://github.com/o/r/issues/91","user":{"login":"other"},"assignees":[],"labels":[{"name":"ready-for-human"}],"closed_at":"2026-12-06T12:00:00Z"},{"number":92,"state":"closed","title":"Closed PR","html_url":"https://github.com/o/r/pull/92","user":{"login":"me"},"assignees":[],"labels":[{"name":"ready-for-human"}],"closed_at":"2026-12-06T13:00:00Z","pull_request":{}}]]"#,
    )?;
    let gh_stub = bin_dir.join("gh");
    fs::write(
        &gh_stub,
        "#!/bin/sh\necho \"$*\" >> \"$FAKE_LOG\"\ncase \"$*\" in\n  \"api user\") printf '{\"login\":\"me\"}\\n' ;;\n  *\"issues?state=open\"*) cat \"$FIXTURE/open_issues.json\" ;;\n  *\"issues?state=closed&labels=ready-for-human\"*)\n    if [ -f \"$FIXTURE/fail_review_owed\" ]; then echo \"mock closed API failed\" >&2; exit 1; fi\n    cat \"$FIXTURE/review_owed.json\" ;;\n  *) echo \"unexpected gh: $*\" >&2; exit 1 ;;\nesac\n",
    )?;
    fs::set_permissions(&gh_stub, fs::Permissions::from_mode(0o700))?;

    let base_path = std::env::var("PATH").unwrap_or_else(|_| "/usr/bin:/bin".to_string());
    let runner = Arc::new(IsolatedTicketRunner {
        work_dir: work,
        path_env: format!("{}:{base_path}", bin_dir.display()),
        bare_origin: bare.clone(),
        actor: "viewer@host/00000009".to_string(),
        fixture_dir: fixture_dir.clone(),
        fake_log: fake_log.clone(),
    });
    Ok(RealTicketFixture {
        bare,
        fixture_dir,
        fake_log,
        runner,
    })
}

fn list_claim_refs(bare: &Path) -> Result<String, Box<dyn Error>> {
    let out = Command::new("git")
        .args(["--git-dir"])
        .arg(bare)
        .args(["for-each-ref", "--format=%(refname) %(objectname)", "refs/owo/claims"])
        .output()?;
    assert!(out.status.success());
    Ok(String::from_utf8(out.stdout)?)
}

#[test]
fn ticket_survey_read_only_policy_zero_ref_mutations_and_tier5_review_owed_parity()
-> Result<(), Box<dyn Error>> {
    let tmp = TempDir::new("survey-ro")?;
    let (owo_home, config_dir) = setup_fixture(tmp.path())?;
    write_policy(&config_dir, "read-only")?;
    let RealTicketFixture {
        bare,
        fixture_dir,
        fake_log,
        runner,
    } = setup_real_ticket_fixture(tmp.path(), &owo_home)?;
    let refs_before = list_claim_refs(&bare)?;
    assert!(refs_before.contains("refs/owo/claims/99 "), "{refs_before}");

    let ctx = HarnessContext::new(owo_home.clone(), config_dir.clone(), None)
        .with_command_runner(runner.clone());
    let ticket_sh = owo_home.join("harness/tools/ticket/ticket.sh");

    let run_cli = |extra: &[&str]| -> Result<CommandOutput, Box<dyn Error>> {
        let mut args = vec![ticket_sh.to_string_lossy().into_owned(), "survey".to_string()];
        args.extend(extra.iter().map(|s| (*s).to_string()));
        args.extend(["--repo".to_string(), "o/r".to_string()]);
        let req = owo_harness_mcp::runner::command_request(
            Path::new("bash"),
            &args,
            &owo_home,
            &config_dir,
            std::time::Duration::from_secs(30),
        );
        Ok(runner.run(&req)?)
    };

    // 1. Default survey under read-only policy: zero ref mutations, zero closed API calls, CLI == MCP.
    fs::write(&fake_log, "")?;
    let mcp_default = ctx.execute_tool(
        "owo_harness_ticket",
        &json!({ "subcommand": "survey", "repo": "o/r" }),
    )?;
    assert_eq!(mcp_default.get("ok"), Some(&Value::Bool(true)));
    let mcp_default_json: Value = serde_json::from_str(
        mcp_default.get("stdout").and_then(Value::as_str).ok_or("missing stdout")?,
    )?;
    assert_eq!(mcp_default_json.get("pruned_claims"), Some(&json!([])));
    assert!(mcp_default_json.get("review_owed").is_none());
    assert!(!fs::read_to_string(&fake_log)?.contains("state=closed"));
    assert_eq!(list_claim_refs(&bare)?, refs_before);

    let cli_default = run_cli(&[])?;
    assert!(cli_default.ok);
    let cli_default_json: Value = serde_json::from_str(&cli_default.stdout)?;
    assert_eq!(mcp_default_json, cli_default_json);
    assert_eq!(list_claim_refs(&bare)?, refs_before);

    // 2. Opt-in include_review_owed (authored scope): PR #92 & foreign #91 filtered, CLI == MCP.
    let mcp_rev = ctx.execute_tool(
        "owo_harness_ticket",
        &json!({ "subcommand": "survey", "include_review_owed": true, "repo": "o/r" }),
    )?;
    assert_eq!(mcp_rev.get("ok"), Some(&Value::Bool(true)));
    let mcp_rev_json: Value = serde_json::from_str(
        mcp_rev.get("stdout").and_then(Value::as_str).ok_or("missing stdout")?,
    )?;
    let cli_rev = run_cli(&["--include-review-owed"])?;
    assert!(cli_rev.ok);
    let cli_rev_json: Value = serde_json::from_str(&cli_rev.stdout)?;
    assert_eq!(mcp_rev_json, cli_rev_json);
    assert_eq!(mcp_rev_json["review_owed"].as_array().map(Vec::len), Some(1));
    assert_eq!(mcp_rev_json["review_owed"][0]["number"], json!(90));
    assert_eq!(list_claim_refs(&bare)?, refs_before);

    // 3. Opt-in include_review_owed + include_others: includes #90 and #91, still filters PR #92.
    let mcp_all = ctx.execute_tool(
        "owo_harness_ticket",
        &json!({
            "subcommand": "survey",
            "include_others": true,
            "include_review_owed": true,
            "repo": "o/r"
        }),
    )?;
    assert_eq!(mcp_all.get("ok"), Some(&Value::Bool(true)));
    let mcp_all_json: Value = serde_json::from_str(
        mcp_all.get("stdout").and_then(Value::as_str).ok_or("missing stdout")?,
    )?;
    let cli_all = run_cli(&["--include-others", "--include-review-owed"])?;
    assert!(cli_all.ok);
    let cli_all_json: Value = serde_json::from_str(&cli_all.stdout)?;
    assert_eq!(mcp_all_json, cli_all_json);
    let nums: Vec<i64> = mcp_all_json["review_owed"]
        .as_array()
        .ok_or("missing review_owed array")?
        .iter()
        .filter_map(|row| row.get("number").and_then(Value::as_i64))
        .collect();
    assert_eq!(nums, vec![90, 91]);
    assert_eq!(list_claim_refs(&bare)?, refs_before);

    // 4. Fail-closed on closed-issue API error (exit 4 on both CLI and MCP).
    fs::write(fixture_dir.join("fail_review_owed"), "1")?;
    let mcp_err = ctx.execute_tool(
        "owo_harness_ticket",
        &json!({ "subcommand": "survey", "include_review_owed": true, "repo": "o/r" }),
    )?;
    assert_eq!(mcp_err.get("ok"), Some(&Value::Bool(false)));
    assert_eq!(mcp_err.get("exit_code"), Some(&json!(4)));
    let cli_err = run_cli(&["--include-review-owed"])?;
    assert!(!cli_err.ok);
    assert_eq!(cli_err.exit_code, Some(4));
    assert_eq!(list_claim_refs(&bare)?, refs_before);

    // 5. Mutating ticket actions remain denied under read-only policy.
    assert!(matches!(
        ctx.execute_tool(
            "owo_harness_ticket",
            &json!({ "subcommand": "who", "gc": true, "repo": "o/r" })
        ),
        Err(HarnessError::PolicyDenied { .. })
    ));
    assert_eq!(list_claim_refs(&bare)?, refs_before);
    Ok(())
}

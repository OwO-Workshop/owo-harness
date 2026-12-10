use std::fs;
use std::io;
use std::os::unix::fs::{DirBuilderExt, PermissionsExt, symlink};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use owo_ctl::logging::{LogLevel, LoggerConfig, OwoLogger, REDACTED};
use owo_harness_mcp::ctl::HarnessCtlState;
use owo_harness_mcp::logging::{build_logger_config, emit_log};
use owo_harness_mcp::security::inspect_owo_toml;
use owo_harness_mcp::tools::HarnessContext;
use serde_json::{Map, Value};

fn temp_test_dir(tag: &str) -> io::Result<PathBuf> {
    let root = std::env::var_os("TMPDIR")
        .map(PathBuf::from)
        .unwrap_or_else(std::env::temp_dir);
    let uniq = format!(
        "owo-harness-mcp-log-{tag}-{}-{}",
        std::process::id(),
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos()
    );
    let dir = root.join(uniq);
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&dir)?;
    Ok(dir)
}

fn write_private_file(path: &std::path::Path, content: &str) -> io::Result<()> {
    fs::write(path, content)?;
    fs::set_permissions(path, fs::Permissions::from_mode(0o600))
}

#[test]
fn inspect_owo_toml_parses_logging_section_and_precedence() -> io::Result<()> {
    let dir = temp_test_dir("parse")?;
    write_private_file(
        &dir.join("owo.toml"),
        "schema_version = 1\n\
         [logging]\n\
         level = \"warn\"\n\
         max_file_mb = 32\n\
         max_rotated_files = 8\n\
         [logging.services]\n\
         harness = \"debug\"\n\
         mux = \"trace\"\n",
    )?;

    let summary = inspect_owo_toml(&dir);
    assert!(summary.valid);
    assert_eq!(summary.logging_level, Some(LogLevel::Warn));
    assert_eq!(summary.logging_harness_level, Some(LogLevel::Debug));
    assert_eq!(summary.effective_logging_level(), LogLevel::Debug);
    assert_eq!(summary.effective_max_file_mb(), 32);
    assert_eq!(summary.effective_max_rotated_files(), 8);

    let _ = fs::remove_dir_all(&dir);
    Ok(())
}

#[test]
fn ctl_state_hot_reloads_logging_level_and_redacts_secrets() -> io::Result<()> {
    let dir = temp_test_dir("reload")?;
    let config_dir = dir.join("config");
    let owo_home = dir.join("owo");
    let log_dir = dir.join("logs");
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&config_dir)?;
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&owo_home)?;

    write_private_file(
        &config_dir.join("owo.toml"),
        "schema_version = 1\n[logging]\nlevel = \"warn\"\n",
    )?;

    let summary = inspect_owo_toml(&config_dir);
    let mut cfg = build_logger_config(&summary, Some(log_dir.clone()));
    cfg.env_override = None;
    let logger = Arc::new(OwoLogger::new(cfg)?);

    let ctx = Arc::new(HarnessContext::new(owo_home, config_dir.clone(), None));
    let mut state = HarnessCtlState::new(ctx, None).with_logger(Arc::clone(&logger));
    assert_eq!(logger.level(), LogLevel::Warn);

    // Debug record suppressed while configured at warn
    emit_log(
        Some(&logger),
        LogLevel::Debug,
        "harness::mcp",
        "test.suppressed",
        Map::new(),
    );
    assert!(!logger.log_path().exists());

    // Live reload after owo.toml raises harness to debug
    write_private_file(
        &config_dir.join("owo.toml"),
        "schema_version = 1\n[logging]\nlevel = \"warn\"\n[logging.services]\nharness = \"debug\"\n",
    )?;
    state.reload_local_configs();
    assert_eq!(logger.level(), LogLevel::Debug);

    let mut fields = Map::new();
    fields.insert("token".into(), Value::String("super-secret-value".into()));
    fields.insert("action".into(), Value::String("reload_check".into()));
    emit_log(
        Some(&logger),
        LogLevel::Debug,
        "harness::mcp",
        "test.after_reload",
        fields,
    );

    let dir_mode = fs::metadata(&log_dir)?.permissions().mode() & 0o777;
    assert_eq!(dir_mode, 0o700);
    let file_mode = fs::metadata(logger.log_path())?.permissions().mode() & 0o777;
    assert_eq!(file_mode, 0o600);

    let content = fs::read_to_string(logger.log_path())?;
    let records: Vec<Value> = content
        .lines()
        .map(serde_json::from_str)
        .collect::<Result<_, _>>()
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;

    assert!(
        records
            .iter()
            .any(|r| r["event"] == "config.reloaded" && r["service"] == "harness")
    );
    let debug_rec = records
        .iter()
        .find(|r| r["event"] == "test.after_reload")
        .ok_or_else(|| io::Error::other("missing debug record after live reload"))?;
    assert_eq!(debug_rec["level"], "debug");
    assert_eq!(debug_rec["target"], "harness::mcp");
    assert_eq!(debug_rec["fields"]["token"], REDACTED);
    assert_eq!(debug_rec["fields"]["action"], "reload_check");
    assert!(!content.contains("super-secret-value"));

    let _ = fs::remove_dir_all(&dir);
    Ok(())
}

#[test]
fn rejects_symlink_log_file_fail_closed() -> io::Result<()> {
    let dir = temp_test_dir("symlink")?;
    let victim = dir.join("victim.txt");
    fs::write(&victim, "untouched")?;
    let log_dir = dir.join("logs");
    fs::DirBuilder::new().mode(0o700).create(&log_dir)?;
    symlink(&victim, log_dir.join("harness.jsonl"))?;

    let logger = OwoLogger::new(LoggerConfig {
        service: "harness".into(),
        level: LogLevel::Info,
        log_dir: Some(log_dir),
        max_file_bytes: 1024 * 1024,
        max_rotated_files: 2,
        env_override: None,
    })?;
    assert!(
        logger
            .log(LogLevel::Info, "harness::mcp", "test.symlink", Map::new())
            .is_err()
    );
    assert_eq!(fs::read_to_string(&victim)?, "untouched");

    let _ = fs::remove_dir_all(&dir);
    Ok(())
}

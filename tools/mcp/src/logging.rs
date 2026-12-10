//! Standardized `owo_ctl::logging` integration for `owo-harness-mcp` (`policies/logging.md`, `ADR-0002`).

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};

use owo_ctl::logging::{LogLevel, LoggerConfig, OwoLogger};
use serde_json::{Map, Value};

use crate::security::{OwoTomlSummary, inspect_owo_toml};

/// Canonical OwO service ID shared by `owo-harness` components (`~/Library/Logs/OwO/harness.jsonl`).
pub const HARNESS_SERVICE_ID: &str = "harness";

static SINK_WARNED: AtomicBool = AtomicBool::new(false);

fn warn_sink_once(msg: &str, err: &std::io::Error) {
    if !SINK_WARNED.swap(true, Ordering::Relaxed) {
        eprintln!("owo-harness-mcp: {msg}: {err}");
    }
}

/// Builds a [`LoggerConfig`] for `service = "harness"` from an [`OwoTomlSummary`].
#[must_use]
pub fn build_logger_config(summary: &OwoTomlSummary, log_dir: Option<PathBuf>) -> LoggerConfig {
    let mut cfg = LoggerConfig::for_service(HARNESS_SERVICE_ID)
        .with_max_file_mb(summary.effective_max_file_mb())
        .with_max_rotated_files(summary.effective_max_rotated_files());
    cfg.level = summary.effective_logging_level();
    cfg.log_dir = log_dir;
    cfg
}

/// Initializes the process-wide [`OwoLogger`] for `owo-harness-mcp` from `config_dir/owo.toml`.
/// Fail-safe (`RULE-025`): warns once on `stderr` and returns `None` if initialization fails.
pub fn init_global_logger(config_dir: &Path) -> Option<&'static OwoLogger> {
    let summary = inspect_owo_toml(config_dir);
    let cfg = build_logger_config(&summary, None);
    match OwoLogger::init_global(cfg) {
        Ok(logger) => Some(logger),
        Err(err) => {
            warn_sink_once("structured logging init failed", &err);
            None
        }
    }
}

/// Emits a structured JSONL record through `logger` (or `OwoLogger::global()`), warning at most
/// once on `stderr` if the log sink rejects the write (`policies/logging.md` §5.1, `RULE-025`).
pub fn emit_log(
    logger: Option<&OwoLogger>,
    level: LogLevel,
    target: &str,
    event: &str,
    fields: Map<String, Value>,
) {
    let active: &OwoLogger = match logger {
        Some(explicit) => explicit,
        None => match OwoLogger::global() {
            Some(global) => global,
            None => return,
        },
    };
    if let Err(err) = active.log(level, target, event, fields) {
        warn_sink_once("structured log write failed", &err);
    }
}

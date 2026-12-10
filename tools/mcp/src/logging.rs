//! Standardized `owo_ctl::logging` integration for `owo-harness-mcp` (`policies/logging.md`, `ADR-0002`).

use std::path::{Path, PathBuf};

use owo_ctl::logging::{
    DEFAULT_MAX_FILE_MB, DEFAULT_MAX_ROTATED_FILES, LogContext, LogLevel, LoggerConfig, OwoLogger,
};
use serde_json::{Map, Value};

use crate::security::{OwoTomlSummary, inspect_owo_toml};

/// Canonical OwO service ID shared by `owo-harness` components (`~/Library/Logs/OwO/harness.jsonl`).
pub const HARNESS_SERVICE_ID: &str = "harness";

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
        Ok(logger) => {
            logger.set_level(summary.effective_logging_level());
            Some(logger)
        }
        Err(err) => {
            eprintln!("owo-harness-mcp: structured logging init failed: {err}");
            None
        }
    }
}

/// Applies the effective `[logging]` level from `summary` to `logger` (live hot reload).
pub fn apply_summary_level(logger: &OwoLogger, summary: &OwoTomlSummary) -> LogLevel {
    let next = summary.effective_logging_level();
    logger.set_level(next);
    next
}

/// Emits a structured JSONL record through `logger` (or `OwoLogger::global()`), warning on `stderr`
/// if the log sink rejects the write (fail-safe `RULE-025`).
pub fn emit_log(
    logger: Option<&OwoLogger>,
    level: LogLevel,
    target: &str,
    event: &str,
    fields: Map<String, Value>,
) {
    emit_log_with_context(logger, level, target, event, LogContext::default(), fields);
}

/// Emits a structured JSONL record with optional correlation IDs (`session_id` / `request_id`).
pub fn emit_log_with_context(
    logger: Option<&OwoLogger>,
    level: LogLevel,
    target: &str,
    event: &str,
    ctx: LogContext<'_>,
    fields: Map<String, Value>,
) {
    let active: &OwoLogger = match logger {
        Some(explicit) => explicit,
        None => match OwoLogger::global() {
            Some(global) => global,
            None => return,
        },
    };
    if let Err(err) = active.emit(level, target, event, ctx, fields) {
        eprintln!("owo-harness-mcp: structured log write failed: {err}");
    }
}

/// Convenience defaults exported for callers that inspect effective rotation settings.
pub const fn default_rotation_settings() -> (u64, usize) {
    (DEFAULT_MAX_FILE_MB, DEFAULT_MAX_ROTATED_FILES)
}

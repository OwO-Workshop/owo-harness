//! Thin `owo-harness-mcp` logging adapter delegating to `harness_core::logging`.

use std::path::{Path, PathBuf};

use owo_ctl::logging::{LogLevel, LoggerConfig, OwoLogger};
use serde_json::{Map, Value};

pub use harness_core::logging::HARNESS_SERVICE_ID;

use crate::security::OwoTomlSummary;

const BIN_LABEL: &str = "owo-harness-mcp";

/// Builds a [`LoggerConfig`] for `service = "harness"` from an [`OwoTomlSummary`].
#[must_use]
pub fn build_logger_config(summary: &OwoTomlSummary, log_dir: Option<PathBuf>) -> LoggerConfig {
    harness_core::logging::build_logger_config(summary, log_dir)
}

/// Initializes the process-wide [`OwoLogger`] for `owo-harness-mcp` from `config_dir/owo.toml`.
pub fn init_global_logger(config_dir: &Path) -> Option<&'static OwoLogger> {
    harness_core::logging::init_global_logger(config_dir, BIN_LABEL)
}

/// Emits a structured JSONL record through `logger` (or `OwoLogger::global()`).
pub fn emit_log(
    logger: Option<&OwoLogger>,
    level: LogLevel,
    target: &str,
    event: &str,
    fields: Map<String, Value>,
) {
    harness_core::logging::emit_log(logger, level, target, event, fields, BIN_LABEL);
}

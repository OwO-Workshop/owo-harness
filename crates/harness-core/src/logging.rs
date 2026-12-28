//! Single `owo_ctl::logging` integration and live `[logging]` reloader shared by
//! `owo-monitor` and `owo-harness-mcp`, backed by `harness_core::config::inspect_owo_toml`.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::SystemTime;

use owo_ctl::logging::{LogLevel, LoggerConfig, OwoLogger};
use serde_json::{Map, Value};

use crate::config::{OwoTomlSummary, inspect_owo_toml};

/// Canonical OwO service ID shared by `owo-harness` components (`~/Library/Logs/OwO/harness.jsonl`).
pub const HARNESS_SERVICE_ID: &str = "harness";

static SINK_WARNED: AtomicBool = AtomicBool::new(false);

fn warn_sink_once(bin_label: &str, msg: &str, err: &std::io::Error) {
    if !SINK_WARNED.swap(true, Ordering::Relaxed) {
        eprintln!("{bin_label}: {msg}: {err}");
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

/// Initializes the process-wide [`OwoLogger`] from `config_dir/owo.toml`.
/// Fail-safe (`RULE-025`): warns once on `stderr` and returns `None` if initialization fails.
pub fn init_global_logger(config_dir: &Path, bin_label: &str) -> Option<&'static OwoLogger> {
    let summary = inspect_owo_toml(config_dir);
    let cfg = build_logger_config(&summary, None);
    match OwoLogger::init_global(cfg) {
        Ok(logger) => Some(logger),
        Err(err) => {
            warn_sink_once(bin_label, "structured logging init failed", &err);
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
    bin_label: &str,
) {
    let active: &OwoLogger = match logger {
        Some(explicit) => explicit,
        None => match OwoLogger::global() {
            Some(global) => global,
            None => return,
        },
    };
    if let Err(err) = active.log(level, target, event, fields) {
        warn_sink_once(bin_label, "structured log write failed", &err);
    }
}

/// Live `[logging]` reloader checking `owo.toml` `(mtime, ino, mode)` without following symlinks.
pub struct LiveLoggingReloader {
    config_dir: PathBuf,
    target: &'static str,
    bin_label: &'static str,
    last_stamp: Option<(SystemTime, u64, u32)>,
    last_level: LogLevel,
}

impl LiveLoggingReloader {
    /// Initializes the global `OwoLogger` for `harness` and returns a live reloader.
    #[must_use]
    pub fn init(config_dir: PathBuf, target: &'static str, bin_label: &'static str) -> Self {
        let summary = inspect_owo_toml(&config_dir);
        let level = summary.effective_logging_level();
        let cfg = build_logger_config(&summary, None);
        if let Err(err) = OwoLogger::init_global(cfg) {
            warn_sink_once(bin_label, "structured logging init failed", &err);
        }
        let last_stamp = config_stamp(&config_dir);
        Self {
            config_dir,
            target,
            bin_label,
            last_stamp,
            last_level: level,
        }
    }

    /// Creates a reloader targeting an explicit test config directory without touching the global logger.
    #[must_use]
    pub fn for_test(
        config_dir: PathBuf,
        initial: LogLevel,
        target: &'static str,
        bin_label: &'static str,
    ) -> Self {
        let last_stamp = config_stamp(&config_dir);
        Self {
            config_dir,
            target,
            bin_label,
            last_stamp,
            last_level: initial,
        }
    }

    /// Re-reads `owo.toml` when `(mtime, ino, mode)` changed and updates `logger` live via `set_level`.
    pub fn check_reload(&mut self, logger: Option<&OwoLogger>) {
        let current_stamp = config_stamp(&self.config_dir);
        if current_stamp == self.last_stamp {
            return;
        }
        self.last_stamp = current_stamp;
        let next = inspect_owo_toml(&self.config_dir).effective_logging_level();
        if let Some(target_logger) = logger {
            target_logger.set_level(next);
        } else if let Some(global) = OwoLogger::global() {
            global.set_level(next);
        }
        if next != self.last_level {
            self.last_level = next;
            let mut fields = Map::new();
            fields.insert("level".into(), Value::String(next.as_str().into()));
            emit_log(
                logger,
                LogLevel::Info,
                self.target,
                "config.reloaded",
                fields,
                self.bin_label,
            );
        }
    }
}

#[cfg(unix)]
fn config_stamp(config_dir: &Path) -> Option<(SystemTime, u64, u32)> {
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    let meta = fs::symlink_metadata(config_dir.join("owo.toml")).ok()?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return None;
    }
    Some((
        meta.modified().ok()?,
        meta.ino(),
        meta.permissions().mode() & 0o777,
    ))
}

#[cfg(not(unix))]
fn config_stamp(config_dir: &Path) -> Option<(SystemTime, u64, u32)> {
    let meta = fs::symlink_metadata(config_dir.join("owo.toml")).ok()?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return None;
    }
    Some((meta.modified().ok()?, meta.len(), 0))
}

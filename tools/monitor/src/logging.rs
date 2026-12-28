//! Thin `owo-monitor` logging adapter delegating to `harness_core::logging` and `inspect_owo_toml`.

use std::env;
use std::path::Path;

use harness_core::paths::resolve_config_dir_from;
use owo_ctl::logging::{LogLevel, OwoLogger};
use serde_json::{Map, Value};

const MONITOR_TARGET: &str = "harness::monitor";
const BIN_LABEL: &str = "owo-monitor";

/// Live `[logging]` reloader for `owo-monitor`, backed by `harness_core::logging`.
pub(crate) struct LiveLoggingReloader {
    inner: harness_core::logging::LiveLoggingReloader,
}

impl LiveLoggingReloader {
    /// Initializes the global `OwoLogger` for `harness` and returns a live reloader.
    pub(crate) fn init(home: &Path) -> Self {
        let explicit = env::var_os("OWO_CONFIG_DIR");
        let config_dir = resolve_config_dir_from(explicit.as_deref(), Some(home.as_os_str()))
            .unwrap_or_else(|| home.join(".config").join("owo"));
        Self {
            inner: harness_core::logging::LiveLoggingReloader::init(
                config_dir,
                MONITOR_TARGET,
                BIN_LABEL,
            ),
        }
    }

    #[cfg(test)]
    fn for_test(config_dir: std::path::PathBuf, initial: LogLevel) -> Self {
        Self {
            inner: harness_core::logging::LiveLoggingReloader::for_test(
                config_dir,
                initial,
                MONITOR_TARGET,
                BIN_LABEL,
            ),
        }
    }

    /// Re-reads `owo.toml` when `(mtime, ino, mode)` changed and updates `logger` live via `set_level`.
    pub(crate) fn check_reload(&mut self, logger: Option<&OwoLogger>) {
        self.inner.check_reload(logger);
    }
}

/// Emits a structured JSONL record under target `harness::monitor` (fail-safe `RULE-025`).
pub(crate) fn emit_monitor_log(
    logger: Option<&OwoLogger>,
    level: LogLevel,
    event: &str,
    fields: Map<String, Value>,
) {
    harness_core::logging::emit_log(logger, level, MONITOR_TARGET, event, fields, BIN_LABEL);
}

#[cfg(test)]
mod tests {
    use super::*;
    use harness_core::config::inspect_owo_toml;
    use harness_core::logging::HARNESS_SERVICE_ID;
    use owo_ctl::logging::{DEFAULT_MAX_FILE_MB, LoggerConfig, REDACTED};
    use std::fs;
    use std::io;
    use std::os::unix::fs::{DirBuilderExt, PermissionsExt, symlink};
    use std::path::PathBuf;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_test_dir(tag: &str) -> io::Result<PathBuf> {
        let root = std::env::var_os("TMPDIR")
            .map(PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);
        let uniq = format!(
            "owo-monitor-log-{tag}-{}-{}",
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

    fn write_private(path: &Path, content: &str) -> io::Result<()> {
        fs::write(path, content)?;
        fs::set_permissions(path, fs::Permissions::from_mode(0o600))
    }

    #[test]
    fn parses_logging_precedence_and_rejects_insecure_config() -> io::Result<()> {
        let dir = temp_test_dir("parse")?;
        let path = dir.join("owo.toml");
        write_private(
            &path,
            "schema_version = 1\n[logging]\nlevel = \"warn\"\nmax_file_mb = 20\n[logging.services]\nharness = \"trace\"\n",
        )?;
        let parsed = inspect_owo_toml(&dir);
        assert!(parsed.valid);
        assert_eq!(parsed.effective_logging_level(), LogLevel::Trace);
        assert_eq!(parsed.effective_max_file_mb(), 20);

        fs::set_permissions(&path, fs::Permissions::from_mode(0o644))?;
        let insecure = inspect_owo_toml(&dir);
        assert!(!insecure.valid);
        assert_eq!(insecure.effective_logging_level(), LogLevel::Info);
        assert_eq!(insecure.effective_max_file_mb(), DEFAULT_MAX_FILE_MB);

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }

    #[test]
    fn live_reloader_updates_level_and_redacts_jsonl() -> io::Result<()> {
        let dir = temp_test_dir("reload")?;
        let cfg_dir = dir.join("cfg");
        let log_dir = dir.join("logs");
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&cfg_dir)?;
        write_private(
            &cfg_dir.join("owo.toml"),
            "schema_version = 1\n[logging]\nlevel = \"error\"\n",
        )?;

        let logger = OwoLogger::new(LoggerConfig {
            service: HARNESS_SERVICE_ID.into(),
            level: LogLevel::Error,
            log_dir: Some(log_dir),
            max_file_bytes: 1024 * 1024,
            max_rotated_files: 2,
            env_override: None,
        })?;
        let mut reloader = LiveLoggingReloader::for_test(cfg_dir.clone(), LogLevel::Error);

        std::thread::sleep(std::time::Duration::from_millis(15));
        write_private(
            &cfg_dir.join("owo.toml"),
            "schema_version = 1\n[logging]\nlevel = \"debug\"\n",
        )?;
        reloader.check_reload(Some(&logger));
        assert_eq!(logger.level(), LogLevel::Debug);

        let mut fields = Map::new();
        fields.insert("api_key".into(), Value::String("secret-123".into()));
        fields.insert("mode".into(), Value::String("tui".into()));
        emit_monitor_log(Some(&logger), LogLevel::Debug, "tick.sample", fields);

        let raw = fs::read_to_string(logger.log_path())?;
        assert!(!raw.contains("secret-123"));
        let last_line = raw
            .lines()
            .last()
            .ok_or_else(|| io::Error::other("empty log"))?;
        let rec: Value = serde_json::from_str(last_line)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
        assert_eq!(rec["service"], "harness");
        assert_eq!(rec["target"], "harness::monitor");
        assert_eq!(rec["event"], "tick.sample");
        assert_eq!(rec["fields"]["api_key"], REDACTED);
        assert_eq!(rec["fields"]["mode"], "tui");

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }

    #[test]
    fn refuses_symlink_log_sink() -> io::Result<()> {
        let dir = temp_test_dir("symlink")?;
        let victim = dir.join("victim.txt");
        fs::write(&victim, "safe")?;
        let log_dir = dir.join("logs");
        fs::DirBuilder::new().mode(0o700).create(&log_dir)?;
        symlink(&victim, log_dir.join("harness.jsonl"))?;

        let logger = OwoLogger::new(LoggerConfig {
            service: HARNESS_SERVICE_ID.into(),
            level: LogLevel::Info,
            log_dir: Some(log_dir),
            max_file_bytes: 1024 * 1024,
            max_rotated_files: 2,
            env_override: None,
        })?;
        assert!(
            logger
                .log(
                    LogLevel::Info,
                    "harness::monitor",
                    "test.symlink",
                    Map::new()
                )
                .is_err()
        );
        assert_eq!(fs::read_to_string(&victim)?, "safe");

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }
}

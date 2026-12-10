//! Standardized `owo_ctl::logging` integration and live `[logging]` reloader for `owo-monitor`
//! (`policies/logging.md`, `ADR-0002`).

use std::env;
use std::fs::{self, File};
use std::io::Read;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use owo_ctl::logging::{
    DEFAULT_MAX_FILE_MB, DEFAULT_MAX_ROTATED_FILES, LogLevel, LoggerConfig, MAX_MAX_FILE_MB,
    MAX_MAX_ROTATED_FILES, MIN_MAX_FILE_MB, MIN_MAX_ROTATED_FILES, OwoLogger,
};
use serde_json::{Map, Value};

/// Canonical OwO service ID shared by `owo-harness` tools (`~/Library/Logs/OwO/harness.jsonl`).
pub(crate) const HARNESS_SERVICE_ID: &str = "harness";

/// Maximum accepted byte size for `~/.config/owo/owo.toml` (64 KiB, `policies/security.md`).
const MAX_OWO_TOML_BYTES: u64 = 64 * 1024;

/// Parsed `[logging]` settings for `harness` from `~/.config/owo/owo.toml`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct OwoLoggingSettings {
    pub(crate) level: LogLevel,
    pub(crate) max_file_mb: u64,
    pub(crate) max_rotated_files: usize,
}

impl Default for OwoLoggingSettings {
    fn default() -> Self {
        Self {
            level: LogLevel::Info,
            max_file_mb: DEFAULT_MAX_FILE_MB,
            max_rotated_files: DEFAULT_MAX_ROTATED_FILES,
        }
    }
}

/// Resolves `~/.config/owo` (or `OWO_CONFIG_DIR` override).
pub(crate) fn resolve_config_dir(home: &Path) -> PathBuf {
    if let Some(explicit) = env::var_os("OWO_CONFIG_DIR").filter(|v| !v.is_empty()) {
        return PathBuf::from(explicit);
    }
    home.join(".config").join("owo")
}

/// Reads `~/.config/owo/owo.toml` fail-closed (`O_NOFOLLOW`, regular file, `0600`, `<= 64 KiB`)
/// and extracts `[logging]` / `[logging.services].harness`.
pub(crate) fn load_owo_logging_settings(config_dir: &Path) -> OwoLoggingSettings {
    let path = config_dir.join("owo.toml");
    let Some(raw) = read_private_config(&path) else {
        return OwoLoggingSettings::default();
    };
    extract_logging_settings(&raw)
}

fn read_private_config(path: &Path) -> Option<String> {
    let lmeta = fs::symlink_metadata(path).ok()?;
    if lmeta.file_type().is_symlink() || !lmeta.is_file() || lmeta.len() > MAX_OWO_TOML_BYTES {
        return None;
    }
    if (lmeta.permissions().mode() & 0o077) != 0 {
        return None;
    }
    let mut file = File::open(path).ok()?;
    let fmeta = file.metadata().ok()?;
    if !fmeta.is_file()
        || fmeta.dev() != lmeta.dev()
        || fmeta.ino() != lmeta.ino()
        || fmeta.len() > MAX_OWO_TOML_BYTES
        || (fmeta.permissions().mode() & 0o077) != 0
    {
        return None;
    }
    let mut buf = String::new();
    file.read_to_string(&mut buf).ok()?;
    Some(buf)
}

fn strip_inline_comment(line: &str) -> &str {
    let mut in_single = false;
    let mut in_double = false;
    let mut escaped = false;
    for (idx, ch) in line.char_indices() {
        if escaped {
            escaped = false;
            continue;
        }
        match ch {
            '\\' if in_double => escaped = true,
            '\'' if !in_double => in_single = !in_single,
            '"' if !in_single => in_double = !in_double,
            '#' if !in_single && !in_double => return line[..idx].trim(),
            _ => {}
        }
    }
    line.trim()
}

fn unquote_value(raw: &str) -> &str {
    raw.strip_prefix('"')
        .and_then(|s| s.strip_suffix('"'))
        .or_else(|| raw.strip_prefix('\'').and_then(|s| s.strip_suffix('\'')))
        .unwrap_or(raw)
}

fn extract_logging_settings(raw: &str) -> OwoLoggingSettings {
    let mut section = String::new();
    let mut schema_ok = false;
    let mut global_level: Option<LogLevel> = None;
    let mut harness_level: Option<LogLevel> = None;
    let mut max_file_mb = DEFAULT_MAX_FILE_MB;
    let mut max_rotated_files = DEFAULT_MAX_ROTATED_FILES;

    for line in raw.lines() {
        let stripped = strip_inline_comment(line);
        if stripped.is_empty() {
            continue;
        }
        if let Some(header) = stripped.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
            section = header.trim().to_string();
            continue;
        }
        let Some((k, v)) = stripped.split_once('=') else {
            continue;
        };
        let key = k.trim();
        let val = v.trim();
        match (section.as_str(), key) {
            ("", "schema_version") if val == "1" => schema_ok = true,
            ("logging", "level") => {
                if let Ok(parsed) = unquote_value(val).parse::<LogLevel>() {
                    global_level = Some(parsed);
                }
            }
            ("logging", "max_file_mb") => {
                if let Ok(mb) = val.parse::<u64>() {
                    max_file_mb = mb.clamp(MIN_MAX_FILE_MB, MAX_MAX_FILE_MB);
                }
            }
            ("logging", "max_rotated_files") => {
                if let Ok(count) = val.parse::<usize>() {
                    max_rotated_files = count.clamp(MIN_MAX_ROTATED_FILES, MAX_MAX_ROTATED_FILES);
                }
            }
            ("logging.services", "harness") => {
                if let Ok(parsed) = unquote_value(val).parse::<LogLevel>() {
                    harness_level = Some(parsed);
                }
            }
            _ => {}
        }
    }

    if !schema_ok {
        return OwoLoggingSettings::default();
    }
    OwoLoggingSettings {
        level: harness_level.or(global_level).unwrap_or(LogLevel::Info),
        max_file_mb,
        max_rotated_files,
    }
}

/// Live `[logging]` reloader that checks `owo.toml` mtime on TUI refresh ticks without restarting.
pub(crate) struct LiveLoggingReloader {
    config_dir: PathBuf,
    last_mtime: Option<SystemTime>,
    last_level: LogLevel,
}

impl LiveLoggingReloader {
    /// Initializes the global `OwoLogger` for `harness` and returns a live reloader.
    pub(crate) fn init(home: &Path) -> Self {
        let config_dir = resolve_config_dir(home);
        let settings = load_owo_logging_settings(&config_dir);
        let mut cfg = LoggerConfig::for_service(HARNESS_SERVICE_ID)
            .with_max_file_mb(settings.max_file_mb)
            .with_max_rotated_files(settings.max_rotated_files);
        cfg.level = settings.level;
        if let Err(err) = OwoLogger::init_global(cfg) {
            eprintln!("owo-monitor: structured logging init failed: {err}");
        } else if let Some(logger) = OwoLogger::global() {
            logger.set_level(settings.level);
        }
        let last_mtime = config_mtime(&config_dir);
        Self {
            config_dir,
            last_mtime,
            last_level: settings.level,
        }
    }

    #[cfg(test)]
    fn for_test(config_dir: PathBuf, initial: LogLevel) -> Self {
        let last_mtime = config_mtime(&config_dir);
        Self {
            config_dir,
            last_mtime,
            last_level: initial,
        }
    }

    /// Re-reads `owo.toml` when its mtime changed and updates `logger` live via `set_level`.
    pub(crate) fn check_reload(&mut self, logger: Option<&OwoLogger>) {
        let current_mtime = config_mtime(&self.config_dir);
        if current_mtime == self.last_mtime {
            return;
        }
        self.last_mtime = current_mtime;
        let next = load_owo_logging_settings(&self.config_dir).level;
        if let Some(target_logger) = logger {
            target_logger.set_level(next);
        } else if let Some(global) = OwoLogger::global() {
            global.set_level(next);
        }
        if next != self.last_level {
            self.last_level = next;
            let mut fields = Map::new();
            fields.insert("level".into(), Value::String(next.as_str().into()));
            emit_monitor_log(logger, LogLevel::Info, "config.reloaded", fields);
        }
    }
}

fn config_mtime(config_dir: &Path) -> Option<SystemTime> {
    let path = config_dir.join("owo.toml");
    File::open(path).ok()?.metadata().ok()?.modified().ok()
}

/// Emits a structured JSONL record under target `harness::monitor` (fail-safe `RULE-025`).
pub(crate) fn emit_monitor_log(
    logger: Option<&OwoLogger>,
    level: LogLevel,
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
    if let Err(err) = active.log(level, "harness::monitor", event, fields) {
        eprintln!("owo-monitor: structured log write failed: {err}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use owo_ctl::logging::REDACTED;
    use std::io;
    use std::os::unix::fs::{DirBuilderExt, symlink};
    use std::time::UNIX_EPOCH;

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
        let parsed = load_owo_logging_settings(&dir);
        assert_eq!(parsed.level, LogLevel::Trace);
        assert_eq!(parsed.max_file_mb, 20);

        // World-readable owo.toml must fail closed to defaults
        fs::set_permissions(&path, fs::Permissions::from_mode(0o644))?;
        assert_eq!(load_owo_logging_settings(&dir), OwoLoggingSettings::default());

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
            log_dir: Some(log_dir.clone()),
            max_file_bytes: 1024 * 1024,
            max_rotated_files: 2,
            env_override: None,
        })?;
        let mut reloader = LiveLoggingReloader::for_test(cfg_dir.clone(), LogLevel::Error);

        // Force mtime change by rewriting after sleeping 10ms (or replacing file)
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
        let last_line = raw.lines().last().ok_or_else(|| io::Error::other("empty log"))?;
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
                .log(LogLevel::Info, "harness::monitor", "test.symlink", Map::new())
                .is_err()
        );
        assert_eq!(fs::read_to_string(&victim)?, "safe");

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }
}

//! Standardized `owo_ctl::logging` integration and live `[logging]` reloader for `control-panel`
//! (`policies/logging.md`, `ADR-0002`).

use std::env;
use std::fs::{self, File};
use std::io::Read;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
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
pub(crate) fn resolve_config_dir() -> Option<PathBuf> {
    if let Some(explicit) = env::var_os("OWO_CONFIG_DIR").filter(|v| !v.is_empty()) {
        return Some(PathBuf::from(explicit));
    }
    env::var_os("HOME")
        .filter(|v| !v.is_empty())
        .map(|home| PathBuf::from(home).join(".config").join("owo"))
}

/// Reads `~/.config/owo/owo.toml` fail-closed (non-symlink, regular file, `0600`, `<= 64 KiB`)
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

/// Live `[logging]` reloader that checks `owo.toml` mtime during `ask`/`inbox` polling loops.
pub(crate) struct LiveLoggingReloader {
    config_dir: PathBuf,
    last_mtime: Option<SystemTime>,
    last_level: LogLevel,
}

static RELOADER: OnceLock<Mutex<LiveLoggingReloader>> = OnceLock::new();

impl LiveLoggingReloader {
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
            emit_cp_log(logger, LogLevel::Info, "config.reloaded", fields);
        }
    }
}

fn config_mtime(config_dir: &Path) -> Option<SystemTime> {
    let path = config_dir.join("owo.toml");
    File::open(path).ok()?.metadata().ok()?.modified().ok()
}

/// Initializes the process-wide `OwoLogger` for `control-panel` (`service = "harness"`).
pub(crate) fn init_global_logger() {
    let Some(config_dir) = resolve_config_dir() else {
        return;
    };
    let settings = load_owo_logging_settings(&config_dir);
    let mut cfg = LoggerConfig::for_service(HARNESS_SERVICE_ID)
        .with_max_file_mb(settings.max_file_mb)
        .with_max_rotated_files(settings.max_rotated_files);
    cfg.level = settings.level;
    if let Err(err) = OwoLogger::init_global(cfg) {
        eprintln!("control-panel: structured logging init failed: {err}");
    } else if let Some(logger) = OwoLogger::global() {
        logger.set_level(settings.level);
    }
    let last_mtime = config_mtime(&config_dir);
    let _ = RELOADER.set(Mutex::new(LiveLoggingReloader {
        config_dir,
        last_mtime,
        last_level: settings.level,
    }));
}

/// Checks for live `owo.toml` `[logging]` updates during long-running poll loops.
pub(crate) fn check_live_reload() {
    if let Some(mutex) = RELOADER.get() {
        let mut guard = mutex
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        guard.check_reload(None);
    }
}

/// Emits a structured JSONL record under target `harness::control_panel` (fail-safe `RULE-025`).
pub(crate) fn emit_cp_log(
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
    if let Err(err) = active.log(level, "harness::control_panel", event, fields) {
        eprintln!("control-panel: structured log write failed: {err}");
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
            "owo-cp-log-{tag}-{}-{}",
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
    fn live_reload_and_adr0002_redaction() -> io::Result<()> {
        let dir = temp_test_dir("reload")?;
        let cfg_dir = dir.join("cfg");
        let log_dir = dir.join("logs");
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&cfg_dir)?;
        write_private(
            &cfg_dir.join("owo.toml"),
            "schema_version = 1\n[logging]\nlevel = \"warn\"\n",
        )?;

        let logger = OwoLogger::new(LoggerConfig {
            service: HARNESS_SERVICE_ID.into(),
            level: LogLevel::Warn,
            log_dir: Some(log_dir.clone()),
            max_file_bytes: 1024 * 1024,
            max_rotated_files: 2,
            env_override: None,
        })?;
        let mut reloader = LiveLoggingReloader::for_test(cfg_dir.clone(), LogLevel::Warn);

        std::thread::sleep(std::time::Duration::from_millis(15));
        write_private(
            &cfg_dir.join("owo.toml"),
            "schema_version = 1\n[logging]\nlevel = \"warn\"\n[logging.services]\nharness = \"debug\"\n",
        )?;
        reloader.check_reload(Some(&logger));
        assert_eq!(logger.level(), LogLevel::Debug);

        let mut fields = Map::new();
        fields.insert("authorization".into(), Value::String("Bearer tok_xyz".into()));
        fields.insert("command".into(), Value::String("status".into()));
        emit_cp_log(Some(&logger), LogLevel::Debug, "cli.invoke", fields);

        let raw = fs::read_to_string(logger.log_path())?;
        assert!(!raw.contains("tok_xyz"));
        let last = raw.lines().last().ok_or_else(|| io::Error::other("empty log"))?;
        let parsed: Value = serde_json::from_str(last)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))?;
        assert_eq!(parsed["service"], "harness");
        assert_eq!(parsed["target"], "harness::control_panel");
        assert_eq!(parsed["event"], "cli.invoke");
        assert_eq!(parsed["fields"]["authorization"], REDACTED);
        assert_eq!(parsed["fields"]["command"], "status");

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }

    #[test]
    fn refuses_symlink_log_sink() -> io::Result<()> {
        let dir = temp_test_dir("symlink")?;
        let victim = dir.join("victim.txt");
        fs::write(&victim, "untouched")?;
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
                .log(LogLevel::Info, "harness::control_panel", "test.symlink", Map::new())
                .is_err()
        );
        assert_eq!(fs::read_to_string(&victim)?, "untouched");

        let _ = fs::remove_dir_all(&dir);
        Ok(())
    }
}

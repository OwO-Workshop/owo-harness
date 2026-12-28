//! Single typed TOML & `machine.env` configuration loader shared by `owo-monitor` and
//! `owo-harness-mcp`, backed by the pinned `toml` crate and `fs_guard::read_private_toml`.

use std::collections::BTreeMap;
use std::path::Path;

use owo_ctl::ThemePreset;
use owo_ctl::logging::{
    DEFAULT_MAX_FILE_MB, DEFAULT_MAX_ROTATED_FILES, LogLevel, MAX_MAX_FILE_MB,
    MAX_MAX_ROTATED_FILES, MIN_MAX_FILE_MB, MIN_MAX_ROTATED_FILES,
};
use serde::Serialize;
use serde_json::Value as JsonValue;

use crate::fs_guard::{
    MAX_CONFIG_BYTES, MODE_NO_GROUP_WORLD_WRITE_FORBIDDEN, read_bounded_regular_file,
    read_private_toml,
};
use crate::paths::{MAX_CONFIG_PATH_LEN, is_secret_path};

/// Directory entries that identify a project root during the `DISK BY PROJECT` walk.
pub const DEFAULT_PROJECT_MARKERS: [&str; 4] = [".git", "AGENTS.md", "context", "docs"];

/// Default and schema bounds for `[monitor]` intervals and limits (`schemas/v1/harness.schema.json`).
pub const DEFAULT_REFRESH_INTERVAL_MS: u64 = 1000;
pub const MIN_REFRESH_INTERVAL_MS: u64 = 250;
pub const MAX_REFRESH_INTERVAL_MS: u64 = 10_000;
pub const DEFAULT_DISK_SCAN_INTERVAL_MINS: u64 = 30;
pub const MIN_DISK_SCAN_INTERVAL_MINS: u64 = 5;
pub const MAX_DISK_SCAN_INTERVAL_MINS: u64 = 240;
pub const DEFAULT_SESSION_SCAN_INTERVAL_SECS: u64 = 15;
pub const MIN_SESSION_SCAN_INTERVAL_SECS: u64 = 5;
pub const MAX_SESSION_SCAN_INTERVAL_SECS: u64 = 300;
pub const MAX_MARKER_LEN: usize = 64;
pub const MAX_PROJECT_MARKERS: usize = 16;

/// Substrings in `machine.env` variable names that indicate secret values or tokens.
const SECRET_KEY_SUBSTRINGS: &[&str] = &["TOKEN", "SECRET", "KEY", "PASS", "AUTH", "CRED"];

/// Machine-specific settings read once at startup from `$OWO_HOME/machine.env`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct MachineConfig {
    /// Glob relative to `$HOME` (or absolute) matching agent session transcripts; `None` disables scanning.
    pub session_logs_glob: Option<String>,
    /// Lowercased process keywords from `AI_PROCESS_KEYWORDS`.
    pub ai_process_keywords: Vec<String>,
    /// Configured projects folder from `PROJECT_ROOT` (relative to `$HOME` or absolute).
    pub project_root: Option<String>,
}

/// Non-secret `[workspace]` settings parsed from `~/.config/owo/harness.toml`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WorkspaceConfig {
    /// Configured `$OWO_HOME` path (overridden by explicit `OWO_HOME` env var).
    pub owo_home: Option<String>,
    /// Configured projects root (overridden by `OWO_PROJECTS_DIR`, overrides `machine.env` `PROJECT_ROOT`).
    pub projects_dir: Option<String>,
    /// Fallback merge level (`restrictive`, `branch-dominion`, or `free-rein`).
    pub default_merge_level: Option<String>,
    /// Keep `$OWO_HOME/harness/` pull-only.
    pub pull_only_harness: Option<bool>,
    /// Optional boolean (default `true`, accepting `false`; non-boolean fails closed).
    pub auto_execute_in_zone_b: bool,
}

impl Default for WorkspaceConfig {
    fn default() -> Self {
        Self {
            owo_home: None,
            projects_dir: None,
            default_merge_level: None,
            pull_only_harness: None,
            auto_execute_in_zone_b: true,
        }
    }
}

/// Non-secret `[monitor]` settings parsed from `~/.config/owo/harness.toml`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MonitorConfig {
    /// Main TUI refresh interval in milliseconds (`250..=10000`, default `1000`).
    pub refresh_interval_ms: u64,
    /// Project disk scan interval in minutes (`5..=240`, default `30`).
    pub disk_scan_interval_mins: u64,
    /// Session transcript scan interval in seconds (`5..=300`, default `15`).
    pub session_scan_interval_secs: u64,
    /// Whether `owo-monitor` holds a keep-awake assertion while running (default `true`).
    pub keep_awake: bool,
    /// Whether to skip the native keep-awake assertion when running inside OwO Mux with keep-alive active (default `true`).
    pub skip_keep_awake_in_mux: bool,
    /// Whether ANSI colours are disabled by config (default `false`; `NO_COLOR` env also enables).
    pub no_color: bool,
    /// Optional custom path to the 6-column usage TSV (`${OWO_HOME}` and `~` expanded).
    pub usage_tsv_path: Option<String>,
    /// Directory entry names identifying a project root (default `[".git", "AGENTS.md", "context", "docs"]`).
    pub project_markers: Vec<String>,
}

impl Default for MonitorConfig {
    fn default() -> Self {
        Self {
            refresh_interval_ms: DEFAULT_REFRESH_INTERVAL_MS,
            disk_scan_interval_mins: DEFAULT_DISK_SCAN_INTERVAL_MINS,
            session_scan_interval_secs: DEFAULT_SESSION_SCAN_INTERVAL_SECS,
            keep_awake: true,
            skip_keep_awake_in_mux: true,
            no_color: false,
            usage_tsv_path: None,
            project_markers: DEFAULT_PROJECT_MARKERS
                .iter()
                .map(|marker| (*marker).to_string())
                .collect(),
        }
    }
}

/// Declarative settings parsed from `~/.config/owo/harness.toml` (`schemas/v1/harness.schema.json`).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct HarnessConfig {
    /// Non-secret `[workspace]` section settings.
    pub workspace: WorkspaceConfig,
    /// Non-secret `[monitor]` section settings.
    pub monitor: MonitorConfig,
}

/// Parsed `harness.toml` with both validated config and explicit presence tracking for optional booleans.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DecodedHarnessToml {
    /// Validated effective configuration with defaults applied for omitted optional fields.
    pub config: HarnessConfig,
    /// Explicit `[monitor].keep_awake` value when present and valid in the file.
    pub explicit_keep_awake: Option<bool>,
    /// Explicit `[monitor].skip_keep_awake_in_mux` value when present and valid in the file.
    pub explicit_skip_keep_awake_in_mux: Option<bool>,
}

/// Non-secret summary of `~/.config/owo/harness.toml` used by `owo-harness-mcp`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct HarnessTomlSummary {
    /// Display path to the inspected `harness.toml`.
    pub path: String,
    /// Whether `harness.toml` existed on disk (or failed stat/permission checks).
    pub exists: bool,
    /// Whether the file passed all security (`0600`/TOCTOU) and schema checks (missing is valid).
    pub valid: bool,
    /// Effective `[workspace].auto_execute_in_zone_b` flag (`false` when invalid).
    pub auto_execute_in_zone_b: bool,
    /// Retained as `false` for JSON wire compatibility with `owo_harness_info` consumers.
    pub zone_b_policy_violation: bool,
    /// Validated `[workspace].default_merge_level`, if configured.
    pub default_merge_level: Option<String>,
    /// Validated `[workspace].pull_only_harness`, if configured.
    pub pull_only_harness: Option<bool>,
    /// Validated `[workspace].owo_home` path string, omitted from serialized info payloads.
    #[serde(skip)]
    pub owo_home: Option<String>,
    /// Validated `[monitor].usage_tsv_path` string, omitted from serialized info payloads.
    #[serde(skip)]
    pub usage_tsv_path: Option<String>,
    /// Explicit `[monitor].keep_awake` setting, omitted from serialized info payloads.
    #[serde(skip)]
    pub keep_awake: Option<bool>,
    /// Explicit `[monitor].skip_keep_awake_in_mux` setting, omitted from serialized info payloads.
    #[serde(skip)]
    pub skip_keep_awake_in_mux: Option<bool>,
    /// Failure reason when `valid` is `false`.
    pub error: Option<String>,
}

/// Non-secret summary of `~/.config/owo/owo.toml` used by both `owo-monitor` and `owo-harness-mcp`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct OwoTomlSummary {
    /// Display path to the inspected `owo.toml`.
    pub path: String,
    /// Whether `owo.toml` existed on disk (or failed stat/permission checks).
    pub exists: bool,
    /// Whether the file passed all security (`0600`/TOCTOU) and schema checks (missing is valid).
    pub valid: bool,
    /// Validated `[theme].preset`, if configured.
    pub theme_preset: Option<ThemePreset>,
    /// Validated `[theme].follow_system`, if configured.
    pub follow_system: Option<bool>,
    /// Validated `[theme].accent_hex` (`#RRGGBB`), if configured.
    pub accent_hex: Option<String>,
    /// Validated global `[logging].level`, if configured.
    pub logging_level: Option<LogLevel>,
    /// Validated per-service `[logging.services].harness` override, if configured.
    pub logging_harness_level: Option<LogLevel>,
    /// Validated clamped `[logging].max_file_mb`, if configured.
    pub logging_max_file_mb: Option<u64>,
    /// Validated clamped `[logging].max_rotated_files`, if configured.
    pub logging_max_rotated_files: Option<usize>,
    /// Failure reason when `valid` is `false`.
    pub error: Option<String>,
}

impl OwoTomlSummary {
    /// Returns the validated `[theme].preset`, falling back to [`ThemePreset::OwoBrass`].
    #[must_use]
    pub const fn effective_theme(&self) -> ThemePreset {
        if self.valid
            && let Some(preset) = self.theme_preset
        {
            preset
        } else {
            ThemePreset::OwoBrass
        }
    }

    /// Returns the validated effective `[logging]` level for `harness`
    /// (`logging.services.harness` > `logging.level` > `info`).
    #[must_use]
    pub const fn effective_logging_level(&self) -> LogLevel {
        if !self.valid {
            return LogLevel::Info;
        }
        if let Some(level) = self.logging_harness_level {
            level
        } else if let Some(level) = self.logging_level {
            level
        } else {
            LogLevel::Info
        }
    }

    /// Returns the validated `[logging].max_file_mb` (clamped `1..=256`, default `10`).
    #[must_use]
    pub const fn effective_max_file_mb(&self) -> u64 {
        if self.valid
            && let Some(mb) = self.logging_max_file_mb
        {
            mb
        } else {
            DEFAULT_MAX_FILE_MB
        }
    }

    /// Returns the validated `[logging].max_rotated_files` (clamped `1..=32`, default `5`).
    #[must_use]
    pub const fn effective_max_rotated_files(&self) -> usize {
        if self.valid
            && let Some(count) = self.logging_max_rotated_files
        {
            count
        } else {
            DEFAULT_MAX_ROTATED_FILES
        }
    }
}

fn validate_config_path_str(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.len() > MAX_CONFIG_PATH_LEN
        || trimmed.bytes().any(|b| b < 0x20 || b == 0x7F)
        || Path::new(trimmed)
            .components()
            .any(|component| matches!(component, std::path::Component::ParentDir))
        || is_secret_path(Path::new(trimmed))
    {
        return None;
    }
    Some(trimmed.to_string())
}

fn validate_u64_in_range(val: &toml::Value, min: u64, max: u64) -> Option<u64> {
    let n = val.as_integer()?;
    let u = u64::try_from(n).ok()?;
    (min..=max).contains(&u).then_some(u)
}

fn validate_project_markers(val: &toml::Value) -> Option<Vec<String>> {
    let arr = val.as_array()?;
    if arr.len() > MAX_PROJECT_MARKERS {
        return None;
    }
    let mut items = Vec::with_capacity(arr.len());
    for item in arr {
        let marker = item.as_str()?;
        if marker.is_empty()
            || marker.len() > MAX_MARKER_LEN
            || marker == "."
            || marker == ".."
            || marker.contains('/')
            || marker.contains('\\')
            || marker.bytes().any(|b| b < 0x20 || b == 0x7F)
        {
            return None;
        }
        items.push(marker.to_string());
    }
    Some(items)
}

/// Decodes and validates raw `harness.toml` text using the pinned `toml` crate.
///
/// Fails closed with `Err(...)` when TOML syntax is invalid, `schema_version != 1`, or
/// `workspace.auto_execute_in_zone_b` is present with a non-boolean value. Individual out-of-range
/// or malformed optional `[workspace]` / `[monitor]` fields fall back to their schema defaults.
pub fn decode_harness_toml(contents: &str) -> Result<DecodedHarnessToml, String> {
    let table: toml::Table =
        toml::from_str(contents).map_err(|err| format!("malformed harness.toml: {err}"))?;

    if table.get("schema_version").and_then(toml::Value::as_integer) != Some(1) {
        return Err("harness.toml missing required schema_version = 1".to_string());
    }

    let mut config = HarnessConfig::default();
    let mut explicit_keep_awake = None;
    let mut explicit_skip_keep_awake_in_mux = None;

    if let Some(ws) = table.get("workspace").and_then(toml::Value::as_table) {
        if let Some(auto_exec_val) = ws.get("auto_execute_in_zone_b") {
            match auto_exec_val.as_bool() {
                Some(flag) => config.workspace.auto_execute_in_zone_b = flag,
                None => {
                    return Err(
                        "harness.toml has invalid workspace.auto_execute_in_zone_b (expected boolean)"
                            .to_string(),
                    );
                }
            }
        }
        if let Some(raw_home) = ws.get("owo_home").and_then(toml::Value::as_str)
            && let Some(valid) = validate_config_path_str(raw_home)
        {
            config.workspace.owo_home = Some(valid);
        }
        if let Some(raw_projects) = ws.get("projects_dir").and_then(toml::Value::as_str)
            && let Some(valid) = validate_config_path_str(raw_projects)
        {
            config.workspace.projects_dir = Some(valid);
        }
        if let Some(level) = ws.get("default_merge_level").and_then(toml::Value::as_str)
            && matches!(level, "restrictive" | "branch-dominion" | "free-rein")
        {
            config.workspace.default_merge_level = Some(level.to_string());
        }
        if let Some(pull_only) = ws.get("pull_only_harness").and_then(toml::Value::as_bool) {
            config.workspace.pull_only_harness = Some(pull_only);
        }
    }

    if let Some(mon) = table.get("monitor").and_then(toml::Value::as_table) {
        if let Some(val) = mon.get("refresh_interval_ms")
            && let Some(ms) =
                validate_u64_in_range(val, MIN_REFRESH_INTERVAL_MS, MAX_REFRESH_INTERVAL_MS)
        {
            config.monitor.refresh_interval_ms = ms;
        }
        if let Some(val) = mon.get("disk_scan_interval_mins")
            && let Some(mins) = validate_u64_in_range(
                val,
                MIN_DISK_SCAN_INTERVAL_MINS,
                MAX_DISK_SCAN_INTERVAL_MINS,
            )
        {
            config.monitor.disk_scan_interval_mins = mins;
        }
        if let Some(val) = mon.get("session_scan_interval_secs")
            && let Some(secs) = validate_u64_in_range(
                val,
                MIN_SESSION_SCAN_INTERVAL_SECS,
                MAX_SESSION_SCAN_INTERVAL_SECS,
            )
        {
            config.monitor.session_scan_interval_secs = secs;
        }
        if let Some(flag) = mon.get("keep_awake").and_then(toml::Value::as_bool) {
            config.monitor.keep_awake = flag;
            explicit_keep_awake = Some(flag);
        }
        if let Some(flag) = mon
            .get("skip_keep_awake_in_mux")
            .and_then(toml::Value::as_bool)
        {
            config.monitor.skip_keep_awake_in_mux = flag;
            explicit_skip_keep_awake_in_mux = Some(flag);
        }
        if let Some(flag) = mon.get("no_color").and_then(toml::Value::as_bool) {
            config.monitor.no_color = flag;
        }
        if let Some(raw_usage) = mon.get("usage_tsv_path").and_then(toml::Value::as_str)
            && let Some(valid) = validate_config_path_str(raw_usage)
        {
            config.monitor.usage_tsv_path = Some(valid);
        }
        if let Some(val) = mon.get("project_markers")
            && let Some(markers) = validate_project_markers(val)
        {
            config.monitor.project_markers = markers;
        }
    }

    Ok(DecodedHarnessToml {
        config,
        explicit_keep_awake,
        explicit_skip_keep_awake_in_mux,
    })
}

/// Loads `<config_dir>/harness.toml`, failing closed to [`HarnessConfig::default`] on missing,
/// insecure (`!= 0600`), symlinked, oversized, or schema-invalid files.
#[must_use]
pub fn load_harness_config_from_dir(config_dir: &Path) -> HarnessConfig {
    let path = config_dir.join("harness.toml");
    let Ok(Some(raw)) = read_private_toml(&path, "harness.toml") else {
        return HarnessConfig::default();
    };
    decode_harness_toml(&raw)
        .map(|decoded| decoded.config)
        .unwrap_or_default()
}

/// Loads `<home>/.config/owo/harness.toml` using the shared fail-closed `0600` + TOCTOU loader.
#[must_use]
pub fn load_harness_config(home: &Path) -> HarnessConfig {
    load_harness_config_from_dir(&home.join(".config").join("owo"))
}

/// Reads and summarizes `<config_dir>/harness.toml` fail-closed on tampered/insecure/malformed files.
#[must_use]
pub fn inspect_harness_toml(config_dir: &Path) -> HarnessTomlSummary {
    let path = config_dir.join("harness.toml");
    let path_str = path.to_string_lossy().into_owned();
    let raw = match read_private_toml(&path, "harness.toml") {
        Ok(Some(contents)) => contents,
        Ok(None) => {
            return HarnessTomlSummary {
                path: path_str,
                exists: false,
                valid: true,
                auto_execute_in_zone_b: true,
                zone_b_policy_violation: false,
                default_merge_level: None,
                pull_only_harness: None,
                owo_home: None,
                usage_tsv_path: None,
                keep_awake: None,
                skip_keep_awake_in_mux: None,
                error: None,
            };
        }
        Err(reason) => {
            return HarnessTomlSummary {
                path: path_str,
                exists: true,
                valid: false,
                auto_execute_in_zone_b: false,
                zone_b_policy_violation: false,
                default_merge_level: None,
                pull_only_harness: None,
                owo_home: None,
                usage_tsv_path: None,
                keep_awake: None,
                skip_keep_awake_in_mux: None,
                error: Some(reason),
            };
        }
    };

    match decode_harness_toml(&raw) {
        Ok(decoded) => HarnessTomlSummary {
            path: path_str,
            exists: true,
            valid: true,
            auto_execute_in_zone_b: decoded.config.workspace.auto_execute_in_zone_b,
            zone_b_policy_violation: false,
            default_merge_level: decoded.config.workspace.default_merge_level,
            pull_only_harness: decoded.config.workspace.pull_only_harness,
            owo_home: decoded.config.workspace.owo_home,
            usage_tsv_path: decoded.config.monitor.usage_tsv_path,
            keep_awake: decoded.explicit_keep_awake,
            skip_keep_awake_in_mux: decoded.explicit_skip_keep_awake_in_mux,
            error: None,
        },
        Err(reason) => HarnessTomlSummary {
            path: path_str,
            exists: true,
            valid: false,
            auto_execute_in_zone_b: false,
            zone_b_policy_violation: false,
            default_merge_level: None,
            pull_only_harness: None,
            owo_home: None,
            usage_tsv_path: None,
            keep_awake: None,
            skip_keep_awake_in_mux: None,
            error: Some(reason),
        },
    }
}

/// Parses a canonical `owo.schema.json` `[theme].preset` string into [`ThemePreset`].
#[must_use]
pub fn parse_theme_preset(raw: &str) -> Option<ThemePreset> {
    serde_json::from_value::<ThemePreset>(JsonValue::String(raw.to_string())).ok()
}

fn is_valid_hex_color(raw: &str) -> bool {
    let bytes = raw.as_bytes();
    bytes.len() == 7 && bytes[0] == b'#' && bytes[1..].iter().all(u8::is_ascii_hexdigit)
}

/// Reads and summarizes `<config_dir>/owo.toml` fail-closed (non-symlink, regular file, `0600` mode,
/// parent-dir safety, `(dev, ino, uid)` TOCTOU check, `MAX_DOC_BYTES` cap, `schema_version = 1`).
#[must_use]
pub fn inspect_owo_toml(config_dir: &Path) -> OwoTomlSummary {
    let path = config_dir.join("owo.toml");
    let path_str = path.to_string_lossy().into_owned();
    let raw = match read_private_toml(&path, "owo.toml") {
        Ok(Some(contents)) => contents,
        Ok(None) => {
            return OwoTomlSummary {
                path: path_str,
                exists: false,
                valid: true,
                theme_preset: None,
                follow_system: None,
                accent_hex: None,
                logging_level: None,
                logging_harness_level: None,
                logging_max_file_mb: None,
                logging_max_rotated_files: None,
                error: None,
            };
        }
        Err(reason) => {
            return OwoTomlSummary {
                path: path_str,
                exists: true,
                valid: false,
                theme_preset: None,
                follow_system: None,
                accent_hex: None,
                logging_level: None,
                logging_harness_level: None,
                logging_max_file_mb: None,
                logging_max_rotated_files: None,
                error: Some(reason),
            };
        }
    };

    let table: toml::Table = match toml::from_str(&raw) {
        Ok(t) => t,
        Err(err) => {
            return OwoTomlSummary {
                path: path_str,
                exists: true,
                valid: false,
                theme_preset: None,
                follow_system: None,
                accent_hex: None,
                logging_level: None,
                logging_harness_level: None,
                logging_max_file_mb: None,
                logging_max_rotated_files: None,
                error: Some(format!("malformed owo.toml: {err}")),
            };
        }
    };

    if table.get("schema_version").and_then(toml::Value::as_integer) != Some(1) {
        return OwoTomlSummary {
            path: path_str,
            exists: true,
            valid: false,
            theme_preset: None,
            follow_system: None,
            accent_hex: None,
            logging_level: None,
            logging_harness_level: None,
            logging_max_file_mb: None,
            logging_max_rotated_files: None,
            error: Some("owo.toml missing required schema_version = 1".to_string()),
        };
    }

    let mut theme_preset = None;
    let mut follow_system = None;
    let mut accent_hex = None;
    let mut invalid_theme: Option<String> = None;

    if let Some(theme) = table.get("theme").and_then(toml::Value::as_table) {
        if let Some(preset_val) = theme.get("preset") {
            match preset_val.as_str().and_then(parse_theme_preset) {
                Some(preset) => theme_preset = Some(preset),
                None => {
                    invalid_theme = Some(format!("owo.toml has invalid theme.preset {preset_val}"));
                }
            }
        }
        if let Some(flag) = theme.get("follow_system").and_then(toml::Value::as_bool) {
            follow_system = Some(flag);
        }
        if let Some(hex) = theme.get("accent_hex").and_then(toml::Value::as_str)
            && is_valid_hex_color(hex)
        {
            accent_hex = Some(hex.to_string());
        }
    }

    let mut logging_level = None;
    let mut logging_harness_level = None;
    let mut logging_max_file_mb = None;
    let mut logging_max_rotated_files = None;

    if let Some(logging) = table.get("logging").and_then(toml::Value::as_table) {
        if let Some(level_str) = logging.get("level").and_then(toml::Value::as_str)
            && let Ok(level) = level_str.parse::<LogLevel>()
        {
            logging_level = Some(level);
        }
        if let Some(mb_i64) = logging.get("max_file_mb").and_then(toml::Value::as_integer)
            && let Ok(mb) = u64::try_from(mb_i64)
        {
            logging_max_file_mb = Some(mb.clamp(MIN_MAX_FILE_MB, MAX_MAX_FILE_MB));
        }
        if let Some(cnt_i64) = logging
            .get("max_rotated_files")
            .and_then(toml::Value::as_integer)
            && let Ok(cnt) = usize::try_from(cnt_i64)
        {
            logging_max_rotated_files =
                Some(cnt.clamp(MIN_MAX_ROTATED_FILES, MAX_MAX_ROTATED_FILES));
        }
        if let Some(services) = logging.get("services").and_then(toml::Value::as_table)
            && let Some(h_str) = services.get("harness").and_then(toml::Value::as_str)
            && let Ok(level) = h_str.parse::<LogLevel>()
        {
            logging_harness_level = Some(level);
        }
    }

    let valid = invalid_theme.is_none();
    OwoTomlSummary {
        path: path_str,
        exists: true,
        valid,
        theme_preset: if valid { theme_preset } else { None },
        follow_system: if valid { follow_system } else { None },
        accent_hex: if valid { accent_hex } else { None },
        logging_level: if valid { logging_level } else { None },
        logging_harness_level: if valid { logging_harness_level } else { None },
        logging_max_file_mb: if valid { logging_max_file_mb } else { None },
        logging_max_rotated_files: if valid {
            logging_max_rotated_files
        } else {
            None
        },
        error: invalid_theme,
    }
}

/// Resolves the local fallback theme preset from `<config_dir>/owo.toml` when `owod` is absent.
#[must_use]
pub fn resolve_fallback_theme(config_dir: &Path) -> ThemePreset {
    inspect_owo_toml(config_dir).effective_theme()
}

/// MCP policy tier for the `harness` service (`~/.config/owo/mcp-policy.toml`).
/// Ordered from least strict (`Allow`) to most strict (`Off`) for `Ord::max` merging.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum McpPolicyTier {
    /// Permit tool execution without a Pillar 5 approval prompt.
    Allow,
    /// Require an explicit single-use Pillar 5 approval token before executing mutating actions.
    PromptUser,
    /// Permit read-only inspection tools while blocking mutating actions.
    ReadOnly,
    /// Deny matching actions with a policy-denied error.
    Deny,
    /// Disable the `harness` MCP surface completely (also the fail-closed default on tampering).
    Off,
}

impl McpPolicyTier {
    /// Parses an already-decoded canonical `mcp-policy.toml` capability tier string strictly.
    #[must_use]
    pub fn parse_strict(raw: &str) -> Option<Self> {
        match raw {
            "off" => Some(Self::Off),
            "deny" => Some(Self::Deny),
            "read-only" | "read_only" => Some(Self::ReadOnly),
            "prompt-user" | "prompt_user" => Some(Self::PromptUser),
            "allow" => Some(Self::Allow),
            _ => None,
        }
    }

    /// Parses a canonical `mcp-policy.toml` capability tier string (accepting optional surrounding quotes).
    #[must_use]
    pub fn parse(raw: &str) -> Option<Self> {
        let trimmed = raw.trim();
        let unquoted = trimmed
            .strip_prefix('"')
            .and_then(|s| s.strip_suffix('"'))
            .or_else(|| trimmed.strip_prefix('\'').and_then(|s| s.strip_suffix('\'')))
            .unwrap_or(trimmed);
        Self::parse_strict(unquoted)
    }

    /// Parses an already-decoded per-action decision (`allow`, `prompt-user`, `deny`) strictly.
    #[must_use]
    pub fn parse_action_decision(raw: &str) -> Option<Self> {
        match Self::parse_strict(raw)? {
            tier @ (Self::Allow | Self::PromptUser | Self::Deny) => Some(tier),
            Self::ReadOnly | Self::Off => None,
        }
    }
}

/// Parsed `~/.config/owo/mcp-policy.toml` policy for the `harness` service.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HarnessMcpPolicy {
    /// Effective baseline capability tier for `services.harness`.
    pub service_tier: McpPolicyTier,
    /// Whether mutating actions may execute without prompting when the tier is `Allow`.
    pub allow_execution: bool,
    /// Per-action capability overrides keyed by normalized bare action name (stricter wins).
    pub action_rules: BTreeMap<String, McpPolicyTier>,
    /// Tool names unconditionally denied for `harness`.
    pub tool_denylist: Vec<String>,
    /// Tool names elevated to at least `PromptUser`.
    pub tool_prompt_list: Vec<String>,
}

impl HarnessMcpPolicy {
    /// Default-open policy returned when `mcp-policy.toml` is absent (`ErrorKind::NotFound`).
    #[must_use]
    pub fn default_open() -> Self {
        Self {
            service_tier: McpPolicyTier::Allow,
            allow_execution: true,
            action_rules: BTreeMap::new(),
            tool_denylist: Vec::new(),
            tool_prompt_list: Vec::new(),
        }
    }

    /// Fail-closed policy returned when an existing `mcp-policy.toml` is tampered or malformed.
    #[must_use]
    pub fn fail_closed() -> Self {
        Self {
            service_tier: McpPolicyTier::Off,
            allow_execution: false,
            action_rules: BTreeMap::new(),
            tool_denylist: Vec::new(),
            tool_prompt_list: Vec::new(),
        }
    }

    /// Resolves the effective tier for `action` (bare, `harness.<action>`, or `owo_harness_<action>`).
    #[must_use]
    pub fn effective_tier(&self, action: &str, is_mutating: bool) -> McpPolicyTier {
        if self.service_tier == McpPolicyTier::Off {
            return McpPolicyTier::Off;
        }
        let bare = normalize_harness_action(action);
        if list_matches_action(&self.tool_denylist, bare) {
            return McpPolicyTier::Deny;
        }

        let mut base = match self.action_rules.get(bare).copied() {
            Some(tier) => tier,
            None => {
                if !is_mutating && self.service_tier == McpPolicyTier::PromptUser {
                    McpPolicyTier::Allow
                } else {
                    self.service_tier
                }
            }
        };

        if list_matches_action(&self.tool_prompt_list, bare) {
            base = base.max(McpPolicyTier::PromptUser);
        }

        if is_mutating && !self.allow_execution && base == McpPolicyTier::Allow {
            McpPolicyTier::PromptUser
        } else {
            base
        }
    }
}

fn normalize_harness_action(raw: &str) -> &str {
    let trimmed = raw.trim();
    trimmed
        .strip_prefix("owo_harness_")
        .or_else(|| trimmed.strip_prefix("harness."))
        .unwrap_or(trimmed)
}

fn list_matches_action(list: &[String], bare_action: &str) -> bool {
    list.iter()
        .any(|entry| normalize_harness_action(entry) == bare_action)
}

fn insert_stricter_rule(
    rules: &mut BTreeMap<String, McpPolicyTier>,
    action: &str,
    tier: McpPolicyTier,
) {
    let key = action.to_string();
    rules
        .entry(key)
        .and_modify(|existing| *existing = (*existing).max(tier))
        .or_insert(tier);
}

fn decode_non_empty_string_array(val: &toml::Value) -> Option<Vec<String>> {
    let arr = val.as_array()?;
    let mut out = Vec::with_capacity(arr.len());
    for item in arr {
        let s = item.as_str()?;
        if s.is_empty() {
            return None;
        }
        out.push(s.to_string());
    }
    Some(out)
}

/// Evaluates `<config_dir>/mcp-policy.toml` for the `harness` service using the pinned `toml` crate.
///
/// - Missing `mcp-policy.toml` (`ErrorKind::NotFound`) returns [`HarnessMcpPolicy::default_open`].
/// - Any permission (`!= 0600`), parent-dir, symlink, TOCTOU, size, TOML syntax, or schema error
///   fails closed to [`HarnessMcpPolicy::fail_closed`] (`Off`).
#[must_use]
pub fn load_harness_mcp_policy(config_dir: &Path) -> HarnessMcpPolicy {
    let path = config_dir.join("mcp-policy.toml");
    let raw = match read_private_toml(&path, "mcp-policy.toml") {
        Ok(Some(contents)) => contents,
        Ok(None) => return HarnessMcpPolicy::default_open(),
        Err(_) => return HarnessMcpPolicy::fail_closed(),
    };

    let Ok(table) = toml::from_str::<toml::Table>(&raw) else {
        return HarnessMcpPolicy::fail_closed();
    };

    if table.get("schema_version").and_then(toml::Value::as_integer) != Some(1) {
        return HarnessMcpPolicy::fail_closed();
    }
    if let Some(fc) = table.get("fail_closed_on_invalid")
        && fc.as_bool() != Some(true)
    {
        return HarnessMcpPolicy::fail_closed();
    }
    if let Some(imm) = table.get("immutable_via_mcp")
        && imm.as_bool().is_none()
    {
        return HarnessMcpPolicy::fail_closed();
    }

    let mut default_tier: Option<McpPolicyTier> = None;
    if let Some(def_val) = table.get("default_action") {
        let Some(tier) = def_val.as_str().and_then(McpPolicyTier::parse_strict) else {
            return HarnessMcpPolicy::fail_closed();
        };
        default_tier = Some(tier);
    }

    let mut harness_tier: Option<McpPolicyTier> = None;
    let mut allow_execution = true;
    let mut action_rules = BTreeMap::new();
    let mut tool_denylist = Vec::new();
    let mut tool_prompt_list = Vec::new();

    if let Some(services) = table.get("services") {
        let Some(services_tbl) = services.as_table() else {
            return HarnessMcpPolicy::fail_closed();
        };
        if let Some(harness_val) = services_tbl.get("harness") {
            match harness_val {
                toml::Value::String(s) => {
                    let Some(tier) = McpPolicyTier::parse_strict(s) else {
                        return HarnessMcpPolicy::fail_closed();
                    };
                    harness_tier = Some(tier);
                }
                toml::Value::Table(h_tbl) => {
                    for tier_key in ["mode", "tier", "action"] {
                        if let Some(v) = h_tbl.get(tier_key) {
                            let Some(tier) = v.as_str().and_then(McpPolicyTier::parse_strict) else {
                                return HarnessMcpPolicy::fail_closed();
                            };
                            harness_tier =
                                Some(harness_tier.map_or(tier, |prev| prev.max(tier)));
                        }
                    }
                    if let Some(v) = h_tbl.get("allow_execution") {
                        let Some(flag) = v.as_bool() else {
                            return HarnessMcpPolicy::fail_closed();
                        };
                        allow_execution = flag;
                    }
                    if let Some(v) = h_tbl.get("tool_denylist") {
                        let Some(items) = decode_non_empty_string_array(v) else {
                            return HarnessMcpPolicy::fail_closed();
                        };
                        tool_denylist = items;
                    }
                    if let Some(v) = h_tbl.get("tool_prompt_list") {
                        let Some(items) = decode_non_empty_string_array(v) else {
                            return HarnessMcpPolicy::fail_closed();
                        };
                        tool_prompt_list = items;
                    }
                    for rules_key in ["rules", "actions"] {
                        if let Some(rules_val) = h_tbl.get(rules_key) {
                            let Some(rules_tbl) = rules_val.as_table() else {
                                return HarnessMcpPolicy::fail_closed();
                            };
                            for (rule_action, decision_val) in rules_tbl {
                                let Some(tier) = decision_val
                                    .as_str()
                                    .and_then(McpPolicyTier::parse_action_decision)
                                else {
                                    return HarnessMcpPolicy::fail_closed();
                                };
                                insert_stricter_rule(
                                    &mut action_rules,
                                    normalize_harness_action(rule_action),
                                    tier,
                                );
                            }
                        }
                    }
                }
                _ => return HarnessMcpPolicy::fail_closed(),
            }
        }
    }

    if let Some(actions_val) = table.get("actions") {
        let Some(actions_tbl) = actions_val.as_table() else {
            return HarnessMcpPolicy::fail_closed();
        };
        for (wire_tool, decision_val) in actions_tbl {
            let Some(tier) = decision_val
                .as_str()
                .and_then(McpPolicyTier::parse_action_decision)
            else {
                return HarnessMcpPolicy::fail_closed();
            };
            if let Some(bare) = wire_tool
                .strip_prefix("owo_harness_")
                .or_else(|| wire_tool.strip_prefix("harness."))
            {
                insert_stricter_rule(&mut action_rules, bare, tier);
            }
        }
    }

    let service_tier = harness_tier.or(default_tier).unwrap_or(McpPolicyTier::Allow);
    HarnessMcpPolicy {
        service_tier,
        allow_execution,
        action_rules,
        tool_denylist,
        tool_prompt_list,
    }
}

/// Loads `$OWO_HOME/machine.env` fail-closed via `fs_guard`, falling back to defaults when absent/unsafe.
#[must_use]
pub fn load_machine_config(owo_home: Option<&Path>) -> MachineConfig {
    let Some(home) = owo_home else {
        return MachineConfig::default();
    };
    let path = home.join("machine.env");
    let Some((contents, _)) = read_bounded_regular_file(
        &path,
        MAX_CONFIG_BYTES,
        MODE_NO_GROUP_WORLD_WRITE_FORBIDDEN,
    ) else {
        return MachineConfig::default();
    };
    parse_machine_env(&contents)
}

/// Parses quoted `KEY="value"` / `KEY='value'` assignments from `machine.env`, skipping comments and arrays.
#[must_use]
pub fn parse_machine_env(contents: &str) -> MachineConfig {
    let mut config = MachineConfig::default();
    for raw_line in contents.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some((key, raw_value)) = line.split_once('=') else {
            continue;
        };
        let key = key.trim();
        let Some(value) = unquote_env_value(raw_value.trim()) else {
            continue;
        };
        match key {
            "SESSION_LOGS_GLOB" => {
                let trimmed = value.trim();
                config.session_logs_glob = (!trimmed.is_empty()).then(|| trimmed.to_string());
            }
            "AI_PROCESS_KEYWORDS" => {
                config.ai_process_keywords = value
                    .split_whitespace()
                    .map(str::to_lowercase)
                    .filter(|token| !token.is_empty())
                    .collect();
            }
            "PROJECT_ROOT" => {
                let trimmed = value.trim();
                config.project_root = (!trimmed.is_empty()).then(|| trimmed.to_string());
            }
            _ => {}
        }
    }
    config
}

/// Unquotes a single- or double-quoted shell value, returning `None` for arrays or unquoted values.
#[must_use]
pub fn unquote_env_value(raw: &str) -> Option<String> {
    if raw.len() >= 2 && raw.starts_with('\'') && raw.ends_with('\'') {
        let inner = &raw[1..raw.len() - 1];
        return Some(inner.replace("'\\''", "'"));
    }
    if raw.len() >= 2 && raw.starts_with('"') && raw.ends_with('"') {
        let inner = &raw[1..raw.len() - 1];
        let mut out = String::with_capacity(inner.len());
        let mut chars = inner.chars();
        while let Some(ch) = chars.next() {
            if ch == '\\' {
                match chars.next() {
                    Some(escaped @ ('"' | '\\')) => out.push(escaped),
                    Some(other) => {
                        out.push('\\');
                        out.push(other);
                    }
                    None => out.push('\\'),
                }
            } else {
                out.push(ch);
            }
        }
        return Some(out);
    }
    None
}

/// Lists non-secret variable names present in `$OWO_HOME/machine.env` (never returns values).
#[must_use]
pub fn list_non_secret_machine_env_keys(owo_home: &Path) -> Vec<String> {
    let path = owo_home.join("machine.env");
    let Some((raw, _)) = read_bounded_regular_file(
        &path,
        MAX_CONFIG_BYTES,
        MODE_NO_GROUP_WORLD_WRITE_FORBIDDEN,
    ) else {
        return Vec::new();
    };

    let mut keys = Vec::new();
    for line in raw.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let stripped = trimmed.strip_prefix("export ").unwrap_or(trimmed);
        let Some((key_raw, _)) = stripped.split_once('=') else {
            continue;
        };
        let key = key_raw.trim();
        if key.is_empty() || !key.chars().all(|c| c.is_ascii_alphanumeric() || c == '_') {
            continue;
        }
        let upper = key.to_ascii_uppercase();
        if SECRET_KEY_SUBSTRINGS.iter().any(|s| upper.contains(s)) {
            continue;
        }
        keys.push(key.to_string());
    }
    keys.sort();
    keys.dedup();
    keys
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::paths::{resolve_owo_home_from_config, resolve_usage_tsv_path};
    use std::fs;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU64, Ordering};

    static NEXT_ID: AtomicU64 = AtomicU64::new(1);

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(tag: &str) -> std::io::Result<Self> {
            let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
            let dir = std::env::temp_dir().join(format!(
                "harness-core-cfg-{tag}-{}-{id}",
                std::process::id()
            ));
            fs::create_dir_all(&dir)?;
            Ok(Self(dir))
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[cfg(unix)]
    #[test]
    fn cross_binary_config_permission_and_owo_home_parity() -> Result<(), Box<dyn std::error::Error>> {
        use std::os::unix::fs::PermissionsExt;

        let tmp = TempDir::new("parity")?;
        let home = &tmp.0;
        let cfg_dir = home.join(".config/owo");
        fs::create_dir_all(&cfg_dir)?;
        fs::set_permissions(&cfg_dir, fs::Permissions::from_mode(0o700))?;

        let toml_path = cfg_dir.join("harness.toml");
        fs::write(
            &toml_path,
            "schema_version = 1\n\
             [workspace]\n\
             owo_home = \"~/alt-owo\"\n\
             auto_execute_in_zone_b = true\n\
             [monitor]\n\
             usage_tsv_path = \"${OWO_HOME}/cache/usage.txt\"\n",
        )?;
        fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o600))?;

        // At 0600, both load_harness_config (monitor) and inspect_harness_toml (mcp) agree.
        let mon_cfg = load_harness_config(home);
        let mcp_sum = inspect_harness_toml(&cfg_dir);
        assert!(mcp_sum.valid);
        assert_eq!(mon_cfg.workspace.owo_home.as_deref(), Some("~/alt-owo"));
        assert_eq!(mcp_sum.owo_home.as_deref(), Some("~/alt-owo"));
        assert!(mon_cfg.workspace.auto_execute_in_zone_b);
        assert!(mcp_sum.auto_execute_in_zone_b);

        let mon_owo = resolve_owo_home_from_config(
            None,
            mon_cfg.workspace.owo_home.as_deref(),
            Some(home.as_os_str()),
        );
        let mcp_owo = resolve_owo_home_from_config(
            None,
            mcp_sum.owo_home.as_deref(),
            Some(home.as_os_str()),
        );
        assert_eq!(mon_owo, Some(home.join("alt-owo")));
        assert_eq!(mcp_owo, Some(home.join("alt-owo")));
        assert_eq!(
            resolve_usage_tsv_path(
                mon_cfg.monitor.usage_tsv_path.as_deref(),
                mon_owo.as_deref(),
                Some(home),
            ),
            Some(home.join("alt-owo/cache/usage.txt"))
        );

        // At 0644, BOTH loaders fail closed identically.
        fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o644))?;
        let mon_0644 = load_harness_config(home);
        let mcp_0644 = inspect_harness_toml(&cfg_dir);
        assert_eq!(mon_0644, HarnessConfig::default());
        assert!(!mcp_0644.valid);
        assert!(mcp_0644.owo_home.is_none());
        Ok(())
    }
}

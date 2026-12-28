//! Configuration loading and `harness.toml` / `machine.env` parsing for `owo-monitor`.

use std::env;
use std::ffi::OsStr;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};

use crate::usage_path;

/// Default harness home directory name under `$HOME` when `OWO_HOME` is unset.
pub(crate) const DEFAULT_OWO_DIR_NAME: &str = ".owo";

/// Legacy harness home directory name under `$HOME`, used when `~/.owo` is absent.
pub(crate) const LEGACY_OWO_DIR_NAME: &str = "context";

/// Default project root under `$HOME` when neither `OWO_PROJECTS_DIR` nor `PROJECT_ROOT` is set.
pub(crate) const DEFAULT_PROJECT_ROOT: &str = "code";

/// Directory entries that identify a project root during the `DISK BY PROJECT` walk.
pub(crate) const MARKERS: [&str; 4] = [".git", "AGENTS.md", "context", "docs"];

/// Maximum accepted byte size for `~/.config/owo/harness.toml` (64 KiB, per `policies/security.md`).
pub(crate) const MAX_HARNESS_TOML_BYTES: u64 = 64 * 1024;

/// Default and schema bounds for `[monitor]` intervals and string limits (`schemas/v1/harness.schema.json`).
pub(crate) const DEFAULT_REFRESH_INTERVAL_MS: u64 = 1000;
pub(crate) const MIN_REFRESH_INTERVAL_MS: u64 = 250;
pub(crate) const MAX_REFRESH_INTERVAL_MS: u64 = 10_000;
pub(crate) const DEFAULT_DISK_SCAN_INTERVAL_MINS: u64 = 30;
pub(crate) const MIN_DISK_SCAN_INTERVAL_MINS: u64 = 5;
pub(crate) const MAX_DISK_SCAN_INTERVAL_MINS: u64 = 240;
pub(crate) const DEFAULT_SESSION_SCAN_INTERVAL_SECS: u64 = 15;
pub(crate) const MIN_SESSION_SCAN_INTERVAL_SECS: u64 = 5;
pub(crate) const MAX_SESSION_SCAN_INTERVAL_SECS: u64 = 300;
pub(crate) const MAX_CONFIG_PATH_LEN: usize = 512;
pub(crate) const MAX_MARKER_LEN: usize = 64;
pub(crate) const MAX_PROJECT_MARKERS: usize = 16;

/// Machine-specific settings read once at startup from `$OWO_HOME/machine.env`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct MachineConfig {
    /// Glob relative to `$HOME` (or absolute) matching agent session transcripts; `None` disables scanning.
    pub(crate) session_logs_glob: Option<String>,
    /// Lowercased process keywords from `AI_PROCESS_KEYWORDS` merged with [`AI_HINTS`].
    pub(crate) ai_process_keywords: Vec<String>,
    /// Configured projects folder from `PROJECT_ROOT` (relative to `$HOME` or absolute).
    pub(crate) project_root: Option<String>,
}

/// Non-secret `[workspace]` settings parsed from `~/.config/owo/harness.toml`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct WorkspaceConfig {
    /// Configured `$OWO_HOME` path (overridden by explicit `OWO_HOME` env var).
    pub(crate) owo_home: Option<String>,
    /// Configured projects root (overridden by `OWO_PROJECTS_DIR`, overrides `machine.env` `PROJECT_ROOT`).
    pub(crate) projects_dir: Option<String>,
}

/// Non-secret `[monitor]` settings parsed from `~/.config/owo/harness.toml`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct MonitorConfig {
    /// Main TUI refresh interval in milliseconds (`250..=10000`, default `1000`).
    pub(crate) refresh_interval_ms: u64,
    /// Project disk scan interval in minutes (`5..=240`, default `30`).
    pub(crate) disk_scan_interval_mins: u64,
    /// Session transcript scan interval in seconds (`5..=300`, default `15`).
    pub(crate) session_scan_interval_secs: u64,
    /// Whether `owo-monitor` holds a keep-awake assertion while running (default `true`).
    pub(crate) keep_awake: bool,
    /// Whether to skip the native keep-awake assertion when running inside OwO Mux with keep-alive active (default `true`).
    pub(crate) skip_keep_awake_in_mux: bool,
    /// Whether ANSI colours are disabled by config (default `false`; `NO_COLOR` env also enables).
    pub(crate) no_color: bool,
    /// Optional custom path to the 6-column usage TSV (`${OWO_HOME}` and `~` expanded).
    pub(crate) usage_tsv_path: Option<String>,
    /// Directory entry names identifying a project root (default `[".git", "AGENTS.md", "context", "docs"]`).
    pub(crate) project_markers: Vec<String>,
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
            project_markers: MARKERS.iter().map(|marker| (*marker).to_string()).collect(),
        }
    }
}

/// Declarative settings parsed from `~/.config/owo/harness.toml` (`schemas/v1/harness.schema.json`).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct HarnessConfig {
    pub(crate) workspace: WorkspaceConfig,
    pub(crate) monitor: MonitorConfig,
}

/// Immutable startup context shared with render helpers.
pub(crate) struct AppConfig {
    /// Resolved path to the 6-column agent usage TSV (`${OWO_HOME}/cache/usage.txt` by default).
    pub(crate) usage_tsv_path: Option<PathBuf>,
    /// Human-readable projects root label (`~/...` when under `$HOME`) shown in the panel title.
    pub(crate) projects_display: String,
    /// Lowercased process keywords from `$OWO_HOME/machine.env` for AI process highlighting.
    pub(crate) ai_keywords: Vec<String>,
    /// Whether `SESSION_LOGS_GLOB` was configured in `$OWO_HOME/machine.env`.
    pub(crate) sessions_configured: bool,
    /// Whether ANSI colours are disabled via `NO_COLOR` env or `[monitor].no_color`.
    pub(crate) no_color: bool,
    /// Configured TUI refresh interval in milliseconds.
    pub(crate) refresh_interval_ms: u64,
    /// Configured disk scan interval in minutes.
    pub(crate) disk_scan_interval_mins: u64,
}

/// Resolves `$OWO_HOME` using the harness contract with optional `harness.toml` `[workspace].owo_home`:
/// 1. Explicit non-empty `OWO_HOME` env var
/// 2. Configured `[workspace].owo_home` from `~/.config/owo/harness.toml`
/// 3. `$HOME/.owo` if it exists (directory or symlink)
/// 4. `$HOME/context` if it exists (legacy fallback)
/// 5. `$HOME/.owo` default
///
/// Returns `None` when `OWO_HOME`, configured `owo_home`, and `HOME` are all unset or empty.
pub(crate) fn resolve_owo_home_from_config(
    owo_home: Option<&OsStr>,
    config_owo_home: Option<&str>,
    home: Option<&OsStr>,
) -> Option<PathBuf> {
    if let Some(explicit) = owo_home.filter(|value| !value.is_empty()) {
        return Some(normalize_path(Path::new(explicit)));
    }
    let home_dir = home
        .filter(|value| !value.is_empty())
        .map(|value| normalize_path(Path::new(value)));
    if let Some(configured) = config_owo_home
        .map(str::trim)
        .filter(|value| !value.is_empty())
        && let Some(expanded) = expand_config_path(configured, home_dir.as_deref())
    {
        return Some(expanded);
    }
    let home_dir = home_dir?;
    let default_dir = home_dir.join(DEFAULT_OWO_DIR_NAME);
    if fs::symlink_metadata(&default_dir).is_ok() {
        return Some(default_dir);
    }
    let legacy_dir = home_dir.join(LEGACY_OWO_DIR_NAME);
    if fs::symlink_metadata(&legacy_dir).is_ok() {
        return Some(legacy_dir);
    }
    Some(default_dir)
}

/// Resolves `$OWO_HOME` using the 4-step environment/home contract without config overlay.
#[cfg(test)]
pub(crate) fn resolve_owo_home_from(
    owo_home: Option<&OsStr>,
    home: Option<&OsStr>,
) -> Option<PathBuf> {
    resolve_owo_home_from_config(owo_home, None, home)
}

/// Resolves `$OWO_HOME` from the current process environment and optional `harness.toml` setting.
pub(crate) fn resolve_owo_home(config_owo_home: Option<&str>) -> Option<PathBuf> {
    let owo_home = env::var_os("OWO_HOME");
    let home = env::var_os("HOME");
    resolve_owo_home_from_config(owo_home.as_deref(), config_owo_home, home.as_deref())
}

/// Expands `~` / `~/` or relative paths against `home`, returning `None` if `~` needs a missing `home`.
pub(crate) fn expand_config_path(raw: &str, home: Option<&Path>) -> Option<PathBuf> {
    let resolved = if raw == "~" {
        home?.to_path_buf()
    } else if let Some(rest) = raw.strip_prefix("~/") {
        home?.join(rest)
    } else {
        let candidate = Path::new(raw);
        if candidate.is_absolute() {
            candidate.to_path_buf()
        } else {
            home?.join(candidate)
        }
    };
    Some(normalize_path(&resolved))
}

/// Substitutes `${OWO_HOME}` and word-bounded `$OWO_HOME` (followed by `/` or end-of-string).
pub(crate) fn expand_owo_home_var(raw: &str, owo_home_str: &str) -> String {
    let step1 = raw.replace("${OWO_HOME}", owo_home_str);
    let mut out = String::with_capacity(step1.len());
    let mut rest = step1.as_str();
    while let Some(idx) = rest.find("$OWO_HOME") {
        out.push_str(&rest[..idx]);
        let after = &rest[idx + "$OWO_HOME".len()..];
        let is_boundary = after
            .as_bytes()
            .first()
            .is_none_or(|&b| !(b.is_ascii_alphanumeric() || b == b'_'));
        if is_boundary {
            out.push_str(owo_home_str);
        } else {
            out.push_str("$OWO_HOME");
        }
        rest = after;
    }
    out.push_str(rest);
    out
}

/// Resolves the agent usage TSV path from `[monitor].usage_tsv_path`, expanding `${OWO_HOME}` and `~`.
pub(crate) fn resolve_usage_tsv_path(
    configured: Option<&str>,
    owo_home: Option<&Path>,
    home: &Path,
) -> Option<PathBuf> {
    let Some(raw) = configured.map(str::trim).filter(|value| !value.is_empty()) else {
        return usage_path(owo_home);
    };
    let needs_owo_home = raw.contains("${OWO_HOME}")
        || raw.match_indices("$OWO_HOME").any(|(idx, _)| {
            raw.as_bytes()
                .get(idx + "$OWO_HOME".len())
                .is_none_or(|&b| !(b.is_ascii_alphanumeric() || b == b'_'))
        });
    let expanded_var = if needs_owo_home {
        let owo_home_str = owo_home?.to_string_lossy();
        expand_owo_home_var(raw, &owo_home_str)
    } else {
        raw.to_string()
    };
    expand_config_path(&expanded_var, Some(home))
}

/// Normalizes redundant slashes and trailing separators via `Path::components`.
pub(crate) fn normalize_path(path: &Path) -> PathBuf {
    path.components().collect()
}

fn is_executable_file(path: &Path) -> bool {
    let Ok(meta) = fs::metadata(path) else {
        return false;
    };
    if !meta.is_file() {
        return false;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        meta.permissions().mode() & 0o111 != 0
    }
    #[cfg(not(unix))]
    {
        true
    }
}

/// Pure, testable `owo` CLI resolver matching `owo_bin()` precedence:
/// explicit `OWO_BIN` (fail-closed `None` if set empty or non-executable) ->
/// `$OWO_HOME/global/releases/current/{bin/,}owo` -> `~/.local/bin/owo` -> `"owo"` on `PATH`.
pub(crate) fn resolve_owo_cli_bin_with(
    owo_bin_env: Option<&std::ffi::OsStr>,
    owo_home: Option<&Path>,
    home: Option<&Path>,
) -> Option<PathBuf> {
    if let Some(explicit) = owo_bin_env {
        if explicit.is_empty() {
            return None;
        }
        let path = PathBuf::from(explicit);
        return is_executable_file(&path).then_some(path);
    }
    if let Some(root) = owo_home {
        for rel in [
            "global/releases/current/bin/owo",
            "global/releases/current/owo",
        ] {
            let candidate = root.join(rel);
            if is_executable_file(&candidate) {
                return Some(candidate);
            }
        }
    }
    if let Some(home_dir) = home {
        let local_bin = home_dir.join(".local/bin/owo");
        if is_executable_file(&local_bin) {
            return Some(local_bin);
        }
    }
    Some(PathBuf::from("owo"))
}

/// Resolves the `owo` CLI binary checking `$OWO_BIN`, `$OWO_HOME/global/releases/current/{bin/,}owo`,
/// `~/.local/bin/owo`, and falling back to `"owo"` on `PATH`. Returns `None` when `OWO_BIN` is
/// explicitly empty or points to a non-executable path.
pub(crate) fn resolve_owo_cli_bin() -> Option<PathBuf> {
    let owo_bin_env = env::var_os("OWO_BIN");
    let owo_home = resolve_owo_home(None);
    let home = env::var_os("HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from);
    resolve_owo_cli_bin_with(owo_bin_env.as_deref(), owo_home.as_deref(), home.as_deref())
}

/// Loads `$OWO_HOME/machine.env`, falling back to defaults when the file is absent or unreadable.
pub(crate) fn load_machine_config(owo_home: Option<&Path>) -> MachineConfig {
    let Some(home) = owo_home else {
        return MachineConfig::default();
    };
    let Ok(contents) = fs::read_to_string(home.join("machine.env")) else {
        return MachineConfig::default();
    };
    parse_machine_env(&contents)
}

/// Parses quoted `KEY="value"` / `KEY='value'` assignments from `machine.env`, skipping comments and arrays.
pub(crate) fn parse_machine_env(contents: &str) -> MachineConfig {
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
pub(crate) fn unquote_env_value(raw: &str) -> Option<String> {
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

/// Resolves the scanned projects directory in precedence order:
/// `OWO_PROJECTS_DIR` env var -> `PROJECT_ROOT` from `machine.env` -> `$HOME/code`.
pub(crate) fn resolve_projects_dir(
    env_override: Option<&str>,
    config_root: Option<&str>,
    home: &Path,
) -> PathBuf {
    let raw = env_override
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .or_else(|| config_root.map(str::trim).filter(|value| !value.is_empty()))
        .unwrap_or(DEFAULT_PROJECT_ROOT);

    expand_config_path(raw, Some(home))
        .unwrap_or_else(|| normalize_path(&home.join(DEFAULT_PROJECT_ROOT)))
}

/// Formats `root` for the `DISK BY PROJECT` panel title, shortening `$HOME/` prefixes to `~/`.
pub(crate) fn display_root_label(root: &Path, home: &Path) -> String {
    let normalized_root = normalize_path(root);
    let normalized_home = normalize_path(home);
    if normalized_root == normalized_home {
        return "~".to_string();
    }
    if let Ok(rel) = normalized_root.strip_prefix(&normalized_home) {
        return format!("~/{}", rel.display());
    }
    normalized_root.display().to_string()
}

/// Loads `~/.config/owo/harness.toml`, failing closed to defaults on missing, symlinked,
/// group-/world-writable (`policies/security.md` §3), oversized, or schema-invalid files.
pub(crate) fn load_harness_config(home: &Path) -> HarnessConfig {
    let cfg_dir = home.join(".config").join("owo");
    let Ok(dir_meta) = fs::symlink_metadata(&cfg_dir) else {
        return HarnessConfig::default();
    };
    if dir_meta.file_type().is_symlink() || !dir_meta.file_type().is_dir() {
        return HarnessConfig::default();
    }
    if is_group_or_world_writable(&dir_meta) {
        return HarnessConfig::default();
    }

    let path = cfg_dir.join("harness.toml");
    let Ok(file_meta) = fs::symlink_metadata(&path) else {
        return HarnessConfig::default();
    };
    if file_meta.file_type().is_symlink()
        || !file_meta.file_type().is_file()
        || file_meta.len() > MAX_HARNESS_TOML_BYTES
    {
        return HarnessConfig::default();
    }
    if is_group_or_world_writable(&file_meta) {
        return HarnessConfig::default();
    }

    let Ok(file) = fs::File::open(&path) else {
        return HarnessConfig::default();
    };
    let Ok(opened_meta) = file.metadata() else {
        return HarnessConfig::default();
    };
    if !opened_meta.file_type().is_file()
        || opened_meta.len() > MAX_HARNESS_TOML_BYTES
        || is_group_or_world_writable(&opened_meta)
        || !same_unix_file_and_owner(&dir_meta, &file_meta, &opened_meta)
    {
        return HarnessConfig::default();
    }
    let mut raw = Vec::new();
    if file
        .take(MAX_HARNESS_TOML_BYTES + 1)
        .read_to_end(&mut raw)
        .is_err()
        || raw.len() as u64 > MAX_HARNESS_TOML_BYTES
    {
        return HarnessConfig::default();
    }
    let Ok(contents) = String::from_utf8(raw) else {
        return HarnessConfig::default();
    };
    harness_config_from_toml(&contents)
}

/// Returns `true` on Unix when the opened fd matches the `lstat` inode/device and shares the directory owner.
#[cfg(unix)]
pub(crate) fn same_unix_file_and_owner(
    dir_meta: &fs::Metadata,
    lstat_meta: &fs::Metadata,
    opened_meta: &fs::Metadata,
) -> bool {
    use std::os::unix::fs::MetadataExt;
    lstat_meta.dev() == opened_meta.dev()
        && lstat_meta.ino() == opened_meta.ino()
        && dir_meta.uid() == opened_meta.uid()
}

#[cfg(not(unix))]
pub(crate) fn same_unix_file_and_owner(
    _dir_meta: &fs::Metadata,
    _lstat_meta: &fs::Metadata,
    _opened_meta: &fs::Metadata,
) -> bool {
    true
}

/// Returns `true` on Unix when group-write or other-write bits (`0o022`) are set.
#[cfg(unix)]
pub(crate) fn is_group_or_world_writable(meta: &fs::Metadata) -> bool {
    use std::os::unix::fs::PermissionsExt;
    meta.permissions().mode() & 0o022 != 0
}

#[cfg(not(unix))]
pub(crate) fn is_group_or_world_writable(_meta: &fs::Metadata) -> bool {
    false
}

/// Validates a non-empty bounded path string with no control characters or `..` traversal components.
fn checked_config_path(value: &str) -> Option<String> {
    let trimmed = value.trim();
    if trimmed.is_empty()
        || trimmed.len() > MAX_CONFIG_PATH_LEN
        || trimmed.bytes().any(|b| b < 0x20 || b == 0x7F)
        || Path::new(trimmed)
            .components()
            .any(|component| matches!(component, std::path::Component::ParentDir))
    {
        return None;
    }
    Some(trimmed.to_string())
}

fn table_get<'a>(table: &'a toml::Table, key: &str) -> Option<&'a toml::Value> {
    table.get(key)
}

fn nested_table<'a>(root: &'a toml::Table, key: &str) -> Option<&'a toml::Table> {
    root.get(key).and_then(toml::Value::as_table)
}

fn u64_in_range(value: &toml::Value, min: u64, max: u64) -> Option<u64> {
    let n = value.as_integer()?;
    let n = u64::try_from(n).ok()?;
    (min..=max).contains(&n).then_some(n)
}

fn checked_markers(value: &toml::Value) -> Option<Vec<String>> {
    let items = value.as_array()?;
    if items.len() > MAX_PROJECT_MARKERS {
        return None;
    }
    let mut markers = Vec::with_capacity(items.len());
    for item in items {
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
        markers.push(marker.to_string());
    }
    Some(markers)
}

/// Parses `~/.config/owo/harness.toml` per `schemas/v1/harness.schema.json`.
/// Fails closed to [`HarnessConfig::default`] if `schema_version` is missing or not `1`;
/// individual out-of-range or malformed fields fall back to their schema defaults.
pub(crate) fn harness_config_from_toml(contents: &str) -> HarnessConfig {
    let Ok(root) = contents.parse::<toml::Table>() else {
        return HarnessConfig::default();
    };
    match table_get(&root, "schema_version").and_then(toml::Value::as_integer) {
        Some(1) => {}
        _ => return HarnessConfig::default(),
    }

    let mut config = HarnessConfig::default();
    if let Some(workspace) = nested_table(&root, "workspace") {
        if let Some(path) = workspace
            .get("owo_home")
            .and_then(toml::Value::as_str)
            .and_then(checked_config_path)
        {
            config.workspace.owo_home = Some(path);
        }
        if let Some(path) = workspace
            .get("projects_dir")
            .and_then(toml::Value::as_str)
            .and_then(checked_config_path)
        {
            config.workspace.projects_dir = Some(path);
        }
        if let Some(flag) = workspace.get("auto_execute_in_zone_b")
            && flag.as_bool().is_none()
        {
            return HarnessConfig::default();
        }
    }

    if let Some(monitor) = nested_table(&root, "monitor") {
        if let Some(ms) = monitor
            .get("refresh_interval_ms")
            .and_then(|v| u64_in_range(v, MIN_REFRESH_INTERVAL_MS, MAX_REFRESH_INTERVAL_MS))
        {
            config.monitor.refresh_interval_ms = ms;
        }
        if let Some(mins) = monitor
            .get("disk_scan_interval_mins")
            .and_then(|v| u64_in_range(v, MIN_DISK_SCAN_INTERVAL_MINS, MAX_DISK_SCAN_INTERVAL_MINS))
        {
            config.monitor.disk_scan_interval_mins = mins;
        }
        if let Some(secs) = monitor.get("session_scan_interval_secs").and_then(|v| {
            u64_in_range(
                v,
                MIN_SESSION_SCAN_INTERVAL_SECS,
                MAX_SESSION_SCAN_INTERVAL_SECS,
            )
        }) {
            config.monitor.session_scan_interval_secs = secs;
        }
        if let Some(flag) = monitor.get("keep_awake").and_then(toml::Value::as_bool) {
            config.monitor.keep_awake = flag;
        }
        if let Some(flag) = monitor
            .get("skip_keep_awake_in_mux")
            .and_then(toml::Value::as_bool)
        {
            config.monitor.skip_keep_awake_in_mux = flag;
        }
        if let Some(flag) = monitor.get("no_color").and_then(toml::Value::as_bool) {
            config.monitor.no_color = flag;
        }
        if let Some(path) = monitor
            .get("usage_tsv_path")
            .and_then(toml::Value::as_str)
            .and_then(checked_config_path)
        {
            config.monitor.usage_tsv_path = Some(path);
        }
        if let Some(markers) = monitor.get("project_markers").and_then(checked_markers) {
            config.monitor.project_markers = markers;
        }
    }
    config
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{find_projects, read_usage};
    use std::sync::atomic::{AtomicU64, Ordering};

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    struct TempDirGuard(PathBuf);

    impl TempDirGuard {
        fn new(tag: &str) -> Result<Self, std::io::Error> {
            static NEXT_ID: AtomicU64 = AtomicU64::new(0);
            let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
            let dir = env::temp_dir().join(format!(
                "owo-monitor-config-test-{}-{}-{}",
                tag,
                std::process::id(),
                id
            ));
            fs::create_dir_all(&dir)?;
            Ok(Self(dir))
        }

        fn path(&self) -> &Path {
            &self.0
        }
    }

    impl Drop for TempDirGuard {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn parses_valid_harness_toml_workspace_and_monitor_fields() {
        let sample = r#"
# Top-level comment
schema_version = 1

[workspace]
owo_home = "~/custom-owo" # trailing comment
projects_dir = "/opt/repos#1"

[monitor]
refresh_interval_ms = 500
disk_scan_interval_mins = 1_5
session_scan_interval_secs = 45
keep_awake = false
skip_keep_awake_in_mux = false # user opt-out
no_color = true
usage_tsv_path = "${OWO_HOME}/custom/usage.tsv"
project_markers = [
  ".git",
  "Cargo.toml",
  'package.json',
]

[artifact]
# Keys in other sections must not affect [monitor]
skip_keep_awake_in_mux = true
no_color = false
"#;
        let cfg = harness_config_from_toml(sample);
        assert_eq!(cfg.workspace.owo_home.as_deref(), Some("~/custom-owo"));
        assert_eq!(cfg.workspace.projects_dir.as_deref(), Some("/opt/repos#1"));
        assert_eq!(cfg.monitor.refresh_interval_ms, 500);
        assert_eq!(cfg.monitor.disk_scan_interval_mins, 15);
        assert_eq!(cfg.monitor.session_scan_interval_secs, 45);
        assert!(!cfg.monitor.keep_awake);
        assert!(!cfg.monitor.skip_keep_awake_in_mux);
        assert!(cfg.monitor.no_color);
        assert_eq!(
            cfg.monitor.usage_tsv_path.as_deref(),
            Some("${OWO_HOME}/custom/usage.tsv")
        );
        assert_eq!(
            cfg.monitor.project_markers,
            vec![".git", "Cargo.toml", "package.json"]
        );

        // Dotted keys at top level work too when schema_version = 1.
        let dotted = "schema_version = 1\nworkspace.owo_home = '/srv/owo'\nmonitor.skip_keep_awake_in_mux = false\nmonitor.refresh_interval_ms = 250\n";
        let dotted_cfg = harness_config_from_toml(dotted);
        assert_eq!(dotted_cfg.workspace.owo_home.as_deref(), Some("/srv/owo"));
        assert!(!dotted_cfg.monitor.skip_keep_awake_in_mux);
        assert_eq!(dotted_cfg.monitor.refresh_interval_ms, 250);
    }

    #[test]
    fn rejects_missing_or_wrong_schema_version_and_out_of_range_fields() {
        // Missing or wrong schema_version fails closed to defaults.
        assert_eq!(
            harness_config_from_toml("[monitor]\nkeep_awake = false\nrefresh_interval_ms = 500\n"),
            HarnessConfig::default()
        );
        assert_eq!(
            harness_config_from_toml("schema_version = 2\n[monitor]\nkeep_awake = false\n"),
            HarnessConfig::default()
        );
        assert_eq!(
            harness_config_from_toml("schema_version = \"1\"\n[monitor]\nkeep_awake = false\n"),
            HarnessConfig::default()
        );

        // Out-of-range and malformed fields fall back to defaults without breaking valid fields.
        let out_of_range = r#"
schema_version = 1
[workspace]
owo_home = ""
projects_dir = "bad\npath"
[monitor]
refresh_interval_ms = 100
disk_scan_interval_mins = 999
session_scan_interval_secs = 2
keep_awake = "yes"
skip_keep_awake_in_mux = "no"
no_color = 1
usage_tsv_path = ""
project_markers = ["../escape", "ok"]
"#;
        assert_eq!(
            harness_config_from_toml(out_of_range),
            HarnessConfig::default()
        );

        // Upper bounds and >16 markers are rejected.
        let too_high = "schema_version = 1\n[monitor]\nrefresh_interval_ms = 10001\ndisk_scan_interval_mins = 4\nsession_scan_interval_secs = 301\n";
        assert_eq!(harness_config_from_toml(too_high), HarnessConfig::default());

        let too_many_markers = format!(
            "schema_version = 1\n[monitor]\nproject_markers = [{}]\n",
            (0..17)
                .map(|i| format!("\"m{i}\""))
                .collect::<Vec<_>>()
                .join(", ")
        );
        assert_eq!(
            harness_config_from_toml(&too_many_markers)
                .monitor
                .project_markers,
            MonitorConfig::default().project_markers
        );

        // Empty array is schema-valid (maxItems = 16, no minItems).
        let empty_markers = "schema_version = 1\n[monitor]\nproject_markers = []\n";
        assert!(
            harness_config_from_toml(empty_markers)
                .monitor
                .project_markers
                .is_empty()
        );

        // Path traversal '..' components are rejected per policies/security.md §5.
        let traversal = "schema_version = 1\n[workspace]\nowo_home = \"../escape\"\nprojects_dir = \"~/a/../b\"\n[monitor]\nusage_tsv_path = \"${OWO_HOME}/../secret\"\n";
        assert_eq!(
            harness_config_from_toml(traversal),
            HarnessConfig::default()
        );

        // Array-of-tables [[other]] resets section so its keys cannot leak into [monitor].
        let array_table = "schema_version = 1\n[monitor]\nrefresh_interval_ms = 500\n[[other]]\nkeep_awake = false\nrefresh_interval_ms = 250\n";
        let at_cfg = harness_config_from_toml(array_table);
        assert_eq!(at_cfg.monitor.refresh_interval_ms, 500);
        assert!(at_cfg.monitor.keep_awake);

        // workspace.auto_execute_in_zone_b accepts true/false/omitted; non-boolean fails closed.
        for line in [
            "auto_execute_in_zone_b = true\n",
            "auto_execute_in_zone_b = false\n",
            "",
        ] {
            assert_eq!(
                harness_config_from_toml(&format!(
                    "schema_version = 1\n[workspace]\n{line}[monitor]\nrefresh_interval_ms = 500\n"
                ))
                .monitor
                .refresh_interval_ms,
                500
            );
        }
        assert_eq!(
            harness_config_from_toml(
                "schema_version = 1\n[workspace]\nauto_execute_in_zone_b = \"yes\"\n[monitor]\nrefresh_interval_ms = 500\n"
            ),
            HarnessConfig::default()
        );
    }

    #[test]
    fn resolves_harness_config_env_precedence_and_usage_path() -> TestResult {
        let root = TempDirGuard::new("harness-precedence")?;
        let home = root.path();

        // OWO_HOME env beats harness.toml [workspace].owo_home, which beats ~/.owo / ~/context.
        let env_owo = home.join("from-env");
        assert_eq!(
            resolve_owo_home_from_config(
                Some(env_owo.as_os_str()),
                Some("~/from-toml"),
                Some(home.as_os_str()),
            ),
            Some(env_owo)
        );
        assert_eq!(
            resolve_owo_home_from_config(None, Some("~/from-toml"), Some(home.as_os_str())),
            Some(home.join("from-toml"))
        );

        // usage_tsv_path expands ${OWO_HOME}, ~/, and falls back to $OWO_HOME/cache/usage.txt.
        let owo = home.join(".owo");
        assert_eq!(
            resolve_usage_tsv_path(Some("${OWO_HOME}/alt/usage.tsv"), Some(&owo), home),
            Some(owo.join("alt/usage.tsv"))
        );
        assert_eq!(
            resolve_usage_tsv_path(Some("$OWO_HOME_EXTRA/usage.tsv"), Some(&owo), home),
            Some(home.join("$OWO_HOME_EXTRA/usage.tsv"))
        );
        assert_eq!(
            resolve_usage_tsv_path(Some("~/metrics/usage.txt"), Some(&owo), home),
            Some(home.join("metrics/usage.txt"))
        );
        assert_eq!(
            resolve_usage_tsv_path(None, Some(&owo), home),
            Some(owo.join("cache/usage.txt"))
        );

        // Custom project_markers respected by find_projects.
        fs::create_dir_all(home.join("ws/app-a"))?;
        fs::write(home.join("ws/app-a/Cargo.toml"), "[package]\n")?;
        fs::create_dir_all(home.join("ws/app-b/.git"))?;
        let mut found = Vec::new();
        find_projects(&home.join("ws"), 0, &["Cargo.toml".to_string()], &mut found);
        assert_eq!(found, vec![home.join("ws/app-a")]);
        Ok(())
    }

    #[cfg(unix)]
    #[test]
    fn read_usage_enforces_symlinks_permissions_and_size() -> TestResult {
        use std::os::unix::fs::{PermissionsExt, symlink};

        let root = TempDirGuard::new("usage-sec")?;
        let valid = root.path().join("usage.txt");
        fs::write(&valid, "1700000000\t32\t3h\t5\t6d\t+4\n")?;
        fs::set_permissions(&valid, fs::Permissions::from_mode(0o600))?;
        let parsed = read_usage(Some(&valid)).ok_or("expected valid 0600 usage TSV to parse")?;
        assert_eq!(parsed.ts, 1_700_000_000);
        assert_eq!(parsed.five_pct, Some(32.0));

        // Symlinked usage TSV is refused fail-closed.
        let link = root.path().join("link-usage.txt");
        symlink(&valid, &link)?;
        assert_eq!(read_usage(Some(&link)), None);

        // Group/world-writable usage TSV is refused fail-closed.
        let writable = root.path().join("writable-usage.txt");
        fs::write(&writable, "1700000000\t32\t3h\t5\t6d\t+4\n")?;
        fs::set_permissions(&writable, fs::Permissions::from_mode(0o666))?;
        assert_eq!(read_usage(Some(&writable)), None);

        // Oversized (> 4096 B) usage TSV is refused fail-closed.
        let huge = root.path().join("huge-usage.txt");
        let mut payload = String::from("1700000000\t32\t3h\t5\t6d\t+4\n");
        payload.push_str(&"x".repeat(4200));
        fs::write(&huge, payload)?;
        fs::set_permissions(&huge, fs::Permissions::from_mode(0o600))?;
        assert_eq!(read_usage(Some(&huge)), None);

        Ok(())
    }

    #[cfg(unix)]
    #[test]
    fn load_harness_config_enforces_permissions_symlinks_and_size() -> TestResult {
        use std::os::unix::fs::{PermissionsExt, symlink};

        let root = TempDirGuard::new("harness-sec")?;
        // Missing file returns defaults.
        assert_eq!(load_harness_config(root.path()), HarnessConfig::default());

        let cfg_dir = root.path().join(".config/owo");
        fs::create_dir_all(&cfg_dir)?;
        fs::set_permissions(&cfg_dir, fs::Permissions::from_mode(0o700))?;
        let toml_path = cfg_dir.join("harness.toml");
        let valid_body = "schema_version = 1\n[monitor]\nrefresh_interval_ms = 500\nskip_keep_awake_in_mux = false\n";
        fs::write(&toml_path, valid_body)?;
        fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o600))?;

        let loaded = load_harness_config(root.path());
        assert_eq!(loaded.monitor.refresh_interval_ms, 500);
        assert!(!loaded.monitor.skip_keep_awake_in_mux);

        // Group-writable file fails closed.
        fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o620))?;
        assert_eq!(load_harness_config(root.path()), HarnessConfig::default());

        // World-writable file fails closed.
        fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o602))?;
        assert_eq!(load_harness_config(root.path()), HarnessConfig::default());

        // Restore file to 0600, make parent dir group-writable -> fails closed.
        fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o600))?;
        fs::set_permissions(&cfg_dir, fs::Permissions::from_mode(0o720))?;
        assert_eq!(load_harness_config(root.path()), HarnessConfig::default());
        fs::set_permissions(&cfg_dir, fs::Permissions::from_mode(0o700))?;

        // Symlinked harness.toml fails closed.
        let real_copy = root.path().join("real-harness.toml");
        fs::write(&real_copy, valid_body)?;
        fs::set_permissions(&real_copy, fs::Permissions::from_mode(0o600))?;
        fs::remove_file(&toml_path)?;
        symlink(&real_copy, &toml_path)?;
        assert_eq!(load_harness_config(root.path()), HarnessConfig::default());

        // Oversized file (> 64 KiB) fails closed.
        fs::remove_file(&toml_path)?;
        let oversized = format!(
            "schema_version = 1\n[monitor]\nrefresh_interval_ms = 500\n# {}\n",
            "x".repeat((MAX_HARNESS_TOML_BYTES as usize) + 64)
        );
        fs::write(&toml_path, oversized)?;
        fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o600))?;
        assert_eq!(load_harness_config(root.path()), HarnessConfig::default());
        Ok(())
    }

    #[cfg(unix)]
    #[test]
    fn resolves_owo_cli_bin_precedence_and_fails_closed_on_empty_override() -> TestResult {
        use std::ffi::OsStr;
        use std::os::unix::fs::PermissionsExt;

        let root = TempDirGuard::new("owo-cli-bin")?;
        let home = root.path();
        let owo_home = home.join(".owo");
        let rel_bin = owo_home.join("global/releases/current/bin/owo");
        let rel_root = owo_home.join("global/releases/current/owo");
        let local_bin = home.join(".local/bin/owo");
        let explicit_bin = home.join("explicit-owo");

        fs::create_dir_all(rel_bin.parent().ok_or("missing parent")?)?;
        fs::create_dir_all(local_bin.parent().ok_or("missing parent")?)?;
        for path in [&rel_bin, &rel_root, &local_bin, &explicit_bin] {
            fs::write(path, "#!/bin/sh\nexit 0\n")?;
            fs::set_permissions(path, fs::Permissions::from_mode(0o755))?;
        }

        assert_eq!(
            resolve_owo_cli_bin_with(Some(OsStr::new("")), Some(&owo_home), Some(home)),
            None
        );
        assert_eq!(
            resolve_owo_cli_bin_with(Some(explicit_bin.as_os_str()), Some(&owo_home), Some(home)),
            Some(explicit_bin.clone())
        );

        // Non-executable explicit override fails closed; non-executable release bin does not shadow next candidate.
        fs::set_permissions(&explicit_bin, fs::Permissions::from_mode(0o644))?;
        assert_eq!(
            resolve_owo_cli_bin_with(Some(explicit_bin.as_os_str()), Some(&owo_home), Some(home)),
            None
        );
        assert_eq!(
            resolve_owo_cli_bin_with(None, Some(&owo_home), Some(home)),
            Some(rel_bin.clone())
        );

        fs::set_permissions(&rel_bin, fs::Permissions::from_mode(0o644))?;
        assert_eq!(
            resolve_owo_cli_bin_with(None, Some(&owo_home), Some(home)),
            Some(rel_root.clone())
        );

        fs::remove_file(&rel_root)?;
        assert_eq!(
            resolve_owo_cli_bin_with(None, Some(&owo_home), Some(home)),
            Some(local_bin.clone())
        );

        fs::remove_file(&local_bin)?;
        assert_eq!(
            resolve_owo_cli_bin_with(None, Some(&owo_home), Some(home)),
            Some(PathBuf::from("owo"))
        );
        Ok(())
    }
}

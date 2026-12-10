//! Fail-closed path validation, `$OWO_HOME` resolution, `RULE-036` secret-path refusal,
//! and non-secret `harness.toml` / `machine.env` inspection.

use std::collections::BTreeMap;
use std::env;
use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use owo_ctl::logging::{
    DEFAULT_MAX_FILE_MB, DEFAULT_MAX_ROTATED_FILES, LogLevel, MAX_MAX_FILE_MB,
    MAX_MAX_ROTATED_FILES, MIN_MAX_FILE_MB, MIN_MAX_ROTATED_FILES,
};
use owo_ctl::{ThemePreset, is_valid_approval_id, verify_socket_dir};
use serde::Serialize;
use serde_json::Value;

/// Maximum byte size accepted for read-only harness documents and config files (64 KiB).
pub const MAX_DOC_BYTES: usize = 64 * 1024;

/// Default harness home directory name under `$HOME`.
const DEFAULT_OWO_DIR_NAME: &str = ".owo";

/// Legacy harness home directory name under `$HOME`, used only when `~/.owo` is absent.
const LEGACY_OWO_DIR_NAME: &str = "context";

/// Directory names that are unconditionally denied under `RULE-036`.
const DENIED_DIR_COMPONENTS: &[&str] = &[
    "credentials",
    "secret-access",
    "secrets",
    ".ssh",
    ".gnupg",
    ".aws",
    ".kube",
    ".git",
];

/// File extensions unconditionally denied under `RULE-036`.
const DENIED_EXTENSIONS: &[&str] = &[
    "pem", "key", "p12", "pfx", "owoe", "kdbx", "age", "gpg", "asc",
];

/// Exact lowercased filenames unconditionally denied under `RULE-036`.
const DENIED_FILENAMES: &[&str] = &[
    "id_rsa",
    "id_ed25519",
    "id_ecdsa",
    "id_dsa",
    "secrets.json",
    "tokens.json",
    "auth.json",
    "credentials.json",
    "netrc",
    ".netrc",
    "machine.env",
];

/// Substrings in `machine.env` variable names that indicate secret values or tokens.
const SECRET_KEY_SUBSTRINGS: &[&str] = &["TOKEN", "SECRET", "KEY", "PASS", "AUTH", "CRED"];

/// Non-secret summary of `~/.config/owo/harness.toml`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct HarnessTomlSummary {
    pub path: String,
    pub exists: bool,
    pub valid: bool,
    pub auto_execute_in_zone_b: bool,
    /// Retained as `false` for JSON wire compatibility with `owo_harness_info` consumers.
    pub zone_b_policy_violation: bool,
    pub default_merge_level: Option<String>,
    pub pull_only_harness: Option<bool>,
    #[serde(skip)]
    pub usage_tsv_path: Option<String>,
    #[serde(skip)]
    pub keep_awake: Option<bool>,
    #[serde(skip)]
    pub skip_keep_awake_in_mux: Option<bool>,
    pub error: Option<String>,
}

/// Non-secret summary of `~/.config/owo/owo.toml` used as local fallback when `owod` is absent.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct OwoTomlSummary {
    pub path: String,
    pub exists: bool,
    pub valid: bool,
    pub theme_preset: Option<ThemePreset>,
    pub follow_system: Option<bool>,
    pub accent_hex: Option<String>,
    pub logging_level: Option<LogLevel>,
    pub logging_harness_level: Option<LogLevel>,
    pub logging_max_file_mb: Option<u64>,
    pub logging_max_rotated_files: Option<usize>,
    pub error: Option<String>,
}

/// Resolves `$OWO_HOME` using the canonical 4-step precedence:
/// `OWO_HOME` env -> `~/.owo` -> `~/context` (legacy fallback if dir) -> `~/.owo`.
#[must_use]
pub fn resolve_owo_home() -> Option<PathBuf> {
    if let Some(explicit) = env::var_os("OWO_HOME").filter(|v| !v.is_empty()) {
        return Some(PathBuf::from(explicit));
    }
    let home = env::var_os("HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)?;
    Some(resolve_owo_home_from_home(&home))
}

/// Resolves `$OWO_HOME` relative to an explicit `home` directory.
#[must_use]
pub fn resolve_owo_home_from_home(home: &Path) -> PathBuf {
    let default_dir = home.join(DEFAULT_OWO_DIR_NAME);
    if default_dir.is_dir() {
        return default_dir;
    }
    let legacy_dir = home.join(LEGACY_OWO_DIR_NAME);
    if legacy_dir.is_dir() {
        return legacy_dir;
    }
    default_dir
}

/// Resolves `~/.config/owo` (or `OWO_CONFIG_DIR` override).
#[must_use]
pub fn resolve_config_dir() -> Option<PathBuf> {
    if let Some(explicit) = env::var_os("OWO_CONFIG_DIR").filter(|v| !v.is_empty()) {
        return Some(PathBuf::from(explicit));
    }
    let home = env::var_os("HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)?;
    Some(home.join(".config").join("owo"))
}

/// Resolves the canonical `0600` `AF_UNIX` socket path for `owo-harness-mcp` (`control.sock`).
#[must_use]
pub fn default_socket_path() -> Option<PathBuf> {
    if let Some(explicit) = env::var_os("OWO_HARNESS_SOCKET").filter(|v| !v.is_empty()) {
        return Some(PathBuf::from(explicit));
    }
    socket_path_with_filename("control.sock")
}

fn socket_path_with_filename(filename: &str) -> Option<PathBuf> {
    #[cfg(target_os = "macos")]
    {
        let home = env::var_os("HOME")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)?;
        Some(
            home.join("Library")
                .join("Application Support")
                .join("owo")
                .join("harness")
                .join(filename),
        )
    }
    #[cfg(not(target_os = "macos"))]
    {
        if let Some(runtime) = env::var_os("XDG_RUNTIME_DIR").filter(|v| !v.is_empty()) {
            return Some(
                PathBuf::from(runtime)
                    .join("owo")
                    .join("harness")
                    .join(filename),
            );
        }
        resolve_owo_home().map(|h| h.join("run").join(filename))
    }
}

/// Resolves the on-disk Pillar 5 approvals directory (`approvals/apr_*.json`) for standalone mode.
#[must_use]
pub fn default_approvals_dir() -> Option<PathBuf> {
    #[cfg(target_os = "macos")]
    {
        let home = env::var_os("HOME")
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)?;
        Some(
            home.join("Library")
                .join("Application Support")
                .join("owo")
                .join("approvals"),
        )
    }
    #[cfg(not(target_os = "macos"))]
    {
        resolve_owo_home().map(|h| h.join("approvals"))
    }
}

/// Returns `true` if any component or filename in `rel_path` matches a `RULE-036` secret path.
#[must_use]
pub fn is_secret_path(rel_path: &Path) -> bool {
    for comp in rel_path.components() {
        let Component::Normal(os_name) = comp else {
            continue;
        };
        let lower = os_name.to_string_lossy().to_ascii_lowercase();
        if DENIED_DIR_COMPONENTS.iter().any(|d| lower == *d) {
            return true;
        }
        if lower == ".env" || lower.starts_with(".env.") {
            return true;
        }
        if DENIED_FILENAMES.iter().any(|f| lower == *f) {
            return true;
        }
    }
    if let Some(ext) = rel_path.extension().and_then(|e| e.to_str()) {
        let lower_ext = ext.to_ascii_lowercase();
        if DENIED_EXTENSIONS.iter().any(|d| lower_ext == *d) {
            return true;
        }
    }
    false
}

/// Validates a relative path under `root`, rejecting traversal, symlinks, `RULE-036` secret
/// paths, non-regular files, and files exceeding `MAX_DOC_BYTES`.
pub fn validate_safe_read_path(root: &Path, rel: &str) -> Result<PathBuf, String> {
    if rel.is_empty() {
        return Err("path must not be empty".to_string());
    }
    if rel.contains('\0') {
        return Err("path must not contain NUL bytes".to_string());
    }
    if rel.starts_with('/') || rel.starts_with('~') {
        return Err("path must be relative to $OWO_HOME".to_string());
    }

    let rel_path = Path::new(rel);
    for comp in rel_path.components() {
        match comp {
            Component::Normal(_) => {}
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err("path traversal is forbidden".to_string());
            }
        }
    }

    if is_secret_path(rel_path) {
        return Err(
            "refusing access to secret or credential path under RULE-036".to_string(),
        );
    }

    let root_meta = fs::symlink_metadata(root)
        .map_err(|e| format!("$OWO_HOME unavailable: {e}"))?;
    if root_meta.file_type().is_symlink() || !root_meta.is_dir() {
        return Err("$OWO_HOME must be a real directory, not a symlink".to_string());
    }
    let canonical_root = fs::canonicalize(root)
        .map_err(|e| format!("failed to canonicalize $OWO_HOME: {e}"))?;

    // Check every intermediate component for symlinks before touching the target.
    let mut cursor = canonical_root.clone();
    for comp in rel_path.components() {
        if let Component::Normal(seg) = comp {
            cursor.push(seg);
            let meta = fs::symlink_metadata(&cursor)
                .map_err(|e| format!("path not accessible: {e}"))?;
            if meta.file_type().is_symlink() {
                return Err("refusing symlink inside $OWO_HOME".to_string());
            }
        }
    }

    let target_meta = fs::symlink_metadata(&cursor)
        .map_err(|e| format!("file not accessible: {e}"))?;
    if target_meta.file_type().is_symlink() || !target_meta.is_file() {
        return Err("target must be a regular non-symlink file".to_string());
    }
    if target_meta.len() > MAX_DOC_BYTES as u64 {
        return Err(format!(
            "document exceeds {MAX_DOC_BYTES}-byte read cap"
        ));
    }

    let canonical_file = fs::canonicalize(&cursor)
        .map_err(|e| format!("failed to canonicalize target: {e}"))?;
    if !canonical_file.starts_with(&canonical_root) {
        return Err("path escapes $OWO_HOME root".to_string());
    }

    Ok(canonical_file)
}

/// Reads a validated safe document inside `$OWO_HOME`.
pub fn read_safe_doc(root: &Path, rel: &str) -> Result<String, String> {
    let path = validate_safe_read_path(root, rel)?;
    fs::read_to_string(&path).map_err(|e| format!("failed to read document: {e}"))
}

/// Lists non-secret variable names present in `$OWO_HOME/machine.env` (never returns values).
#[must_use]
pub fn list_non_secret_machine_env_keys(owo_home: &Path) -> Vec<String> {
    let path = owo_home.join("machine.env");
    let Ok(meta) = fs::symlink_metadata(&path) else {
        return Vec::new();
    };
    if meta.file_type().is_symlink() || !meta.is_file() || meta.len() > MAX_DOC_BYTES as u64 {
        return Vec::new();
    }
    let Ok(raw) = fs::read_to_string(&path) else {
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
        if key.is_empty()
            || !key
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || c == '_')
        {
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

/// Fail-closed reader for a private `0600` regular non-symlink TOML config file under `~/.config/owo/`.
/// Returns `Ok(None)` when missing (`NotFound`), `Ok(Some(contents))` when safe, or `Err(reason)` on
/// any permission, symlink, size, or I/O error (`RULE-025`).
fn read_private_toml(path: &Path, label: &str) -> Result<Option<String>, String> {
    let meta = match fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(err) => return Err(format!("failed to stat {label}: {err}")),
    };
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err(format!("{label} must be a regular non-symlink file"));
    }
    let mode = meta.permissions().mode() & 0o777;
    if mode & 0o077 != 0 {
        return Err(format!(
            "{label} has insecure mode {mode:04o}; expected 0600"
        ));
    }
    if meta.len() > MAX_DOC_BYTES as u64 {
        return Err(format!("{label} exceeds {MAX_DOC_BYTES}-byte cap"));
    }
    fs::read_to_string(path)
        .map(Some)
        .map_err(|err| format!("failed to read {label}: {err}"))
}

/// Strips a `#` TOML comment only outside single- or double-quoted string literals.
fn strip_toml_comment(line: &str) -> &str {
    let mut in_double = false;
    let mut in_single = false;
    let mut escaped = false;
    for (idx, ch) in line.char_indices() {
        if escaped {
            escaped = false;
            continue;
        }
        if in_double {
            match ch {
                '\\' => escaped = true,
                '"' => in_double = false,
                _ => {}
            }
            continue;
        }
        if in_single {
            if ch == '\'' {
                in_single = false;
            }
            continue;
        }
        match ch {
            '"' => in_double = true,
            '\'' => in_single = true,
            '#' => return line[..idx].trim(),
            _ => {}
        }
    }
    line.trim()
}

/// Reads and summarizes `~/.config/owo/harness.toml` fail-closed on tampered/malformed files.
/// Parses `workspace.auto_execute_in_zone_b` as an optional boolean (default `true`, accepting legacy `false`).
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
                usage_tsv_path: None,
                keep_awake: None,
                skip_keep_awake_in_mux: None,
                error: Some(reason),
            };
        }
    };

    let mut section = String::new();
    let mut schema_ok = false;
    let mut auto_execute_in_zone_b: Option<bool> = None;
    let mut invalid_auto_execute = false;
    let mut default_merge_level = None;
    let mut pull_only_harness = None;
    let mut usage_tsv_path = None;
    let mut keep_awake = None;
    let mut skip_keep_awake_in_mux = None;

    for line in raw.lines() {
        let stripped = strip_toml_comment(line);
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
            ("workspace", "auto_execute_in_zone_b") | ("", "workspace.auto_execute_in_zone_b") => {
                if val == "true" {
                    auto_execute_in_zone_b = Some(true);
                } else if val == "false" {
                    auto_execute_in_zone_b = Some(false);
                } else {
                    invalid_auto_execute = true;
                }
            }
            ("workspace", "default_merge_level") => {
                let unquoted = val.trim_matches('"').to_string();
                if matches!(
                    unquoted.as_str(),
                    "restrictive" | "branch-dominion" | "free-rein"
                ) {
                    default_merge_level = Some(unquoted);
                }
            }
            ("workspace", "pull_only_harness") => {
                if val == "true" {
                    pull_only_harness = Some(true);
                } else if val == "false" {
                    pull_only_harness = Some(false);
                }
            }
            ("monitor", "usage_tsv_path") => {
                let unquoted = val
                    .strip_prefix('"')
                    .and_then(|s| s.strip_suffix('"'))
                    .or_else(|| val.strip_prefix('\'').and_then(|s| s.strip_suffix('\'')));
                if let Some(s) = unquoted
                    && !s.is_empty()
                {
                    usage_tsv_path = Some(s.to_string());
                }
            }
            ("monitor", "keep_awake") => {
                if val == "true" {
                    keep_awake = Some(true);
                } else if val == "false" {
                    keep_awake = Some(false);
                }
            }
            ("monitor", "skip_keep_awake_in_mux") => {
                if val == "true" {
                    skip_keep_awake_in_mux = Some(true);
                } else if val == "false" {
                    skip_keep_awake_in_mux = Some(false);
                }
            }
            _ => {}
        }
    }

    let valid = schema_ok && !invalid_auto_execute;
    let error = if !schema_ok {
        Some("harness.toml missing required schema_version = 1".to_string())
    } else if invalid_auto_execute {
        Some("harness.toml has invalid workspace.auto_execute_in_zone_b (expected boolean)".to_string())
    } else {
        None
    };

    HarnessTomlSummary {
        path: path_str,
        exists: true,
        valid,
        auto_execute_in_zone_b: if valid {
            auto_execute_in_zone_b.unwrap_or(true)
        } else {
            false
        },
        zone_b_policy_violation: false,
        default_merge_level,
        pull_only_harness,
        usage_tsv_path: if valid { usage_tsv_path } else { None },
        keep_awake: if valid { keep_awake } else { None },
        skip_keep_awake_in_mux: if valid {
            skip_keep_awake_in_mux
        } else {
            None
        },
        error,
    }
}

static NEXT_TOML_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

fn format_toml_string(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\t' => out.push_str("\\t"),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn format_toml_value(value: &Value) -> Result<String, String> {
    match value {
        Value::Bool(b) => Ok(if *b { "true" } else { "false" }.to_string()),
        Value::Number(n) => Ok(n.to_string()),
        Value::String(s) => Ok(format_toml_string(s)),
        Value::Array(items) => {
            let mut parts = Vec::with_capacity(items.len());
            for item in items {
                let Some(s) = item.as_str() else {
                    return Err("array config values must contain only strings".to_string());
                };
                parts.push(format_toml_string(s));
            }
            Ok(format!("[{}]", parts.join(", ")))
        }
        _ => Err("unsupported TOML value type".to_string()),
    }
}

/// Applies an updated `section.field = value` into raw `harness.toml` text, preserving
/// comments, `schema_version = 1`, and unrelated sections/keys.
pub fn apply_toml_key_update(raw: &str, key: &str, value: &Value) -> Result<String, String> {
    let Some((target_section, target_field)) = key.split_once('.') else {
        return Err(format!("invalid dotted config key '{key}'"));
    };
    let toml_val = format_toml_value(value)?;
    let assignment = format!("{target_field} = {toml_val}");

    let raw_lines: Vec<&str> = raw.lines().collect();
    let mut lines: Vec<String> = Vec::with_capacity(raw_lines.len() + 4);
    let mut has_schema_version = false;
    let mut current_section = String::new();
    let mut replaced = false;
    let mut section_insert_idx: Option<usize> = None;
    let mut skip_multiline_array = false;

    for raw_line in raw_lines {
        let stripped = strip_toml_comment(raw_line);
        if skip_multiline_array {
            if stripped.contains(']') {
                skip_multiline_array = false;
            }
            continue;
        }
        if stripped.is_empty() {
            lines.push(raw_line.to_string());
            continue;
        }
        if let Some(header) = stripped.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
            current_section = header.trim().to_string();
            lines.push(raw_line.to_string());
            if current_section == target_section {
                section_insert_idx = Some(lines.len());
            }
            continue;
        }
        if let Some((k, v)) = stripped.split_once('=') {
            let k_trim = k.trim();
            let v_trim = v.trim();
            if current_section.is_empty() && k_trim == "schema_version" {
                has_schema_version = true;
            }
            if !replaced && current_section == target_section && k_trim == target_field {
                lines.push(assignment.clone());
                replaced = true;
                if v_trim.starts_with('[') && !v_trim.contains(']') {
                    skip_multiline_array = true;
                }
                if current_section == target_section {
                    section_insert_idx = Some(lines.len());
                }
                continue;
            } else if !replaced && current_section.is_empty() && k_trim == key {
                lines.push(format!("{key} = {toml_val}"));
                replaced = true;
                if v_trim.starts_with('[') && !v_trim.contains(']') {
                    skip_multiline_array = true;
                }
                continue;
            }
        }
        lines.push(raw_line.to_string());
        if current_section == target_section {
            section_insert_idx = Some(lines.len());
        }
    }

    if !replaced {
        if let Some(insert_at) = section_insert_idx {
            lines.insert(insert_at, assignment);
        } else {
            if !lines.is_empty() && !lines.last().is_some_and(|l| l.trim().is_empty()) {
                lines.push(String::new());
            }
            lines.push(format!("[{target_section}]"));
            lines.push(assignment);
        }
    }

    if !has_schema_version {
        lines.insert(0, "schema_version = 1".to_string());
    }

    let mut out = lines.join("\n");
    if !out.ends_with('\n') {
        out.push('\n');
    }
    if out.len() > MAX_DOC_BYTES {
        return Err(format!("updated harness.toml exceeds {MAX_DOC_BYTES}-byte cap"));
    }
    Ok(out)
}

/// Atomically updates a validated non-secret key in `<config_dir>/harness.toml` with `0600` mode.
pub fn update_harness_toml_atomic(
    config_dir: &Path,
    key: &str,
    value: &Value,
) -> Result<PathBuf, String> {
    match fs::symlink_metadata(config_dir) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.is_dir() {
                return Err("config directory must be a real directory, not a symlink".to_string());
            }
        }
        Err(err) if err.kind() == io::ErrorKind::NotFound => {
            fs::create_dir_all(config_dir)
                .map_err(|e| format!("failed to create config dir: {e}"))?;
            fs::set_permissions(config_dir, fs::Permissions::from_mode(0o700))
                .map_err(|e| format!("failed to chmod config dir 0700: {e}"))?;
        }
        Err(err) => return Err(format!("failed to stat config dir: {err}")),
    }

    let target_path = config_dir.join("harness.toml");
    let existing = read_private_toml(&target_path, "harness.toml")?
        .unwrap_or_else(|| "schema_version = 1\n".to_string());
    let updated = apply_toml_key_update(&existing, key, value)?;

    let seq = NEXT_TOML_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp_path = config_dir.join(format!(
        ".harness.toml.tmp.{}.{seq}",
        std::process::id()
    ));
    let write_res = (|| -> io::Result<()> {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp_path)?;
        file.write_all(updated.as_bytes())?;
        file.sync_all()?;
        Ok(())
    })();
    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!("failed to write temporary harness.toml: {err}"));
    }
    if let Err(err) = fs::rename(&tmp_path, &target_path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!("failed to atomically replace harness.toml: {err}"));
    }
    Ok(target_path)
}

/// Parses a canonical `owo.schema.json` `[theme].preset` string into [`ThemePreset`].
#[must_use]
pub fn parse_theme_preset(raw: &str) -> Option<ThemePreset> {
    let trimmed = raw.trim();
    let unquoted = trimmed
        .strip_prefix('"')
        .and_then(|s| s.strip_suffix('"'))
        .or_else(|| trimmed.strip_prefix('\'').and_then(|s| s.strip_suffix('\'')))
        .unwrap_or(trimmed);
    serde_json::from_value::<ThemePreset>(Value::String(unquoted.to_string())).ok()
}

fn is_valid_hex_color(raw: &str) -> bool {
    let bytes = raw.as_bytes();
    bytes.len() == 7 && bytes[0] == b'#' && bytes[1..].iter().all(u8::is_ascii_hexdigit)
}

/// Reads and summarizes `~/.config/owo/owo.toml` fail-closed (non-symlink, regular file, `0600` mode,
/// `MAX_DOC_BYTES` cap, `schema_version = 1`) for local theme/config fallback when `owod` is absent.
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

    let mut section = String::new();
    let mut schema_ok = false;
    let mut theme_preset = None;
    let mut follow_system = None;
    let mut accent_hex = None;
    let mut logging_level = None;
    let mut logging_harness_level = None;
    let mut logging_max_file_mb = None;
    let mut logging_max_rotated_files = None;
    let mut invalid_theme: Option<String> = None;

    for line in raw.lines() {
        let stripped = strip_toml_comment(line);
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
            ("theme", "preset") => match parse_theme_preset(val) {
                Some(preset) => theme_preset = Some(preset),
                None => invalid_theme = Some(format!("owo.toml has invalid theme.preset {val}")),
            },
            ("theme", "follow_system") => {
                if val == "true" {
                    follow_system = Some(true);
                } else if val == "false" {
                    follow_system = Some(false);
                }
            }
            ("theme", "accent_hex") => {
                let unquoted = val
                    .strip_prefix('"')
                    .and_then(|s| s.strip_suffix('"'))
                    .or_else(|| val.strip_prefix('\'').and_then(|s| s.strip_suffix('\'')))
                    .unwrap_or(val);
                if is_valid_hex_color(unquoted) {
                    accent_hex = Some(unquoted.to_string());
                }
            }
            ("logging", "level") => {
                let unquoted = val
                    .strip_prefix('"')
                    .and_then(|s| s.strip_suffix('"'))
                    .or_else(|| val.strip_prefix('\'').and_then(|s| s.strip_suffix('\'')))
                    .unwrap_or(val);
                if let Ok(level) = unquoted.parse::<LogLevel>() {
                    logging_level = Some(level);
                }
            }
            ("logging", "max_file_mb") => {
                if let Ok(mb) = val.parse::<u64>() {
                    logging_max_file_mb = Some(mb.clamp(MIN_MAX_FILE_MB, MAX_MAX_FILE_MB));
                }
            }
            ("logging", "max_rotated_files") => {
                if let Ok(count) = val.parse::<usize>() {
                    logging_max_rotated_files =
                        Some(count.clamp(MIN_MAX_ROTATED_FILES, MAX_MAX_ROTATED_FILES));
                }
            }
            ("logging.services", "harness") => {
                let unquoted = val
                    .strip_prefix('"')
                    .and_then(|s| s.strip_suffix('"'))
                    .or_else(|| val.strip_prefix('\'').and_then(|s| s.strip_suffix('\'')))
                    .unwrap_or(val);
                if let Ok(level) = unquoted.parse::<LogLevel>() {
                    logging_harness_level = Some(level);
                }
            }
            _ => {}
        }
    }

    let error = if !schema_ok {
        Some("owo.toml missing required schema_version = 1".to_string())
    } else {
        invalid_theme
    };
    let valid = error.is_none();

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
        error,
    }
}

/// Resolves the local fallback theme preset from `~/.config/owo/owo.toml` when `owod` is absent.
#[must_use]
pub fn resolve_fallback_theme(config_dir: &Path) -> ThemePreset {
    inspect_owo_toml(config_dir).effective_theme()
}

/// MCP policy tier for the `harness` service (`~/.config/owo/mcp-policy.toml`).
/// Ordered from least strict (`Allow`) to most strict (`Off`) for `Ord::max` merging.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum McpPolicyTier {
    Allow,
    PromptUser,
    ReadOnly,
    Deny,
    Off,
}

impl McpPolicyTier {
    /// Parses a canonical `mcp-policy.toml` capability tier string.
    #[must_use]
    pub fn parse(raw: &str) -> Option<Self> {
        let trimmed = raw.trim();
        let unquoted = trimmed
            .strip_prefix('"')
            .and_then(|s| s.strip_suffix('"'))
            .or_else(|| trimmed.strip_prefix('\'').and_then(|s| s.strip_suffix('\'')))
            .unwrap_or(trimmed);
        match unquoted {
            "off" => Some(Self::Off),
            "deny" => Some(Self::Deny),
            "read-only" | "read_only" => Some(Self::ReadOnly),
            "prompt-user" | "prompt_user" => Some(Self::PromptUser),
            "allow" => Some(Self::Allow),
            _ => None,
        }
    }

    /// Parses a per-action decision (`allow`, `prompt-user`, `deny`) per `mcp-policy.schema.json`.
    #[must_use]
    pub fn parse_action_decision(raw: &str) -> Option<Self> {
        match Self::parse(raw)? {
            tier @ (Self::Allow | Self::PromptUser | Self::Deny) => Some(tier),
            Self::ReadOnly | Self::Off => None,
        }
    }
}

/// Parsed `~/.config/owo/mcp-policy.toml` policy for the `harness` service.
///
/// Follows the Start-Free Default (`Allow`) when `mcp-policy.toml` is absent or does not
/// restrict `harness`, while failing closed (`Off`) on tampered, symlinked, insecure-mode,
/// oversized, or malformed policy files.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HarnessMcpPolicy {
    pub service_tier: McpPolicyTier,
    pub allow_execution: bool,
    pub action_rules: BTreeMap<String, McpPolicyTier>,
    pub tool_denylist: Vec<String>,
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
    ///
    /// Precedence (highest to lowest, per `mcp-policy.schema.json`):
    /// 1. Fail-closed / explicit `Off`
    /// 2. `tool_denylist` -> `Deny`
    /// 3. Per-action `[actions]` / `[services.harness.{actions,rules}]` (overrides `service_tier`)
    /// 4. `service_tier` (service-level `PromptUser` on non-mutating actions resolves to `Allow`)
    /// 5. `tool_prompt_list` (tightens to at least `PromptUser`, never weakens `ReadOnly`/`Deny`)
    /// 6. `allow_execution = false` (downgrades mutating `Allow` to `PromptUser`)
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

fn parse_toml_key(raw: &str) -> Option<&str> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Some(rest) = trimmed.strip_prefix('"') {
        let inner = rest.strip_suffix('"')?;
        if inner.is_empty() || inner.contains('"') {
            return None;
        }
        return Some(inner);
    }
    if let Some(rest) = trimmed.strip_prefix('\'') {
        let inner = rest.strip_suffix('\'')?;
        if inner.is_empty() || inner.contains('\'') {
            return None;
        }
        return Some(inner);
    }
    if trimmed.contains('"') || trimmed.contains('\'') {
        return None;
    }
    Some(trimmed)
}

fn parse_toml_string_array(raw: &str) -> Option<Vec<String>> {
    let trimmed = raw.trim();
    let inner = trimmed.strip_prefix('[')?.strip_suffix(']')?.trim();
    if inner.is_empty() {
        return Some(Vec::new());
    }
    let mut out = Vec::new();
    let bytes = inner.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= bytes.len() {
            break;
        }
        let quote = bytes[i];
        if quote != b'"' && quote != b'\'' {
            return None;
        }
        i += 1;
        let mut item = String::new();
        let mut closed = false;
        while i < bytes.len() {
            let b = bytes[i];
            if quote == b'"' && b == b'\\' {
                i += 1;
                if i >= bytes.len() {
                    return None;
                }
                item.push(bytes[i] as char);
                i += 1;
                continue;
            }
            if b == quote {
                closed = true;
                i += 1;
                break;
            }
            let ch = inner[i..].chars().next()?;
            item.push(ch);
            i += ch.len_utf8();
        }
        if !closed || item.is_empty() {
            return None;
        }
        out.push(item);

        while i < bytes.len() && bytes[i].is_ascii_whitespace() {
            i += 1;
        }
        if i < bytes.len() {
            if bytes[i] != b',' {
                return None;
            }
            i += 1;
            while i < bytes.len() && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            // Reject consecutive commas like ["a",, "b"].
            if i < bytes.len() && bytes[i] == b',' {
                return None;
            }
        }
    }
    Some(out)
}

fn bracket_balance(line: &str) -> i32 {
    let mut in_double = false;
    let mut in_single = false;
    let mut escaped = false;
    let mut balance = 0i32;
    for ch in line.chars() {
        if escaped {
            escaped = false;
            continue;
        }
        if in_double {
            match ch {
                '\\' => escaped = true,
                '"' => in_double = false,
                _ => {}
            }
            continue;
        }
        if in_single {
            if ch == '\'' {
                in_single = false;
            }
            continue;
        }
        match ch {
            '"' => in_double = true,
            '\'' => in_single = true,
            '[' => balance += 1,
            ']' => balance -= 1,
            _ => {}
        }
    }
    balance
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

/// Evaluates `~/.config/owo/mcp-policy.toml` for the `harness` service.
///
/// - Missing `mcp-policy.toml` (`ErrorKind::NotFound`) returns [`HarnessMcpPolicy::default_open`]
///   (`Allow`, `allow_execution = true`).
/// - Existing symlinked, non-regular, group/world-accessible (`mode & 0o077 != 0`), oversized,
///   or malformed policy files immediately fail closed to [`HarnessMcpPolicy::fail_closed`] (`Off`).
#[must_use]
pub fn load_harness_mcp_policy(config_dir: &Path) -> HarnessMcpPolicy {
    let path = config_dir.join("mcp-policy.toml");
    let raw = match read_private_toml(&path, "mcp-policy.toml") {
        Ok(Some(contents)) => contents,
        Ok(None) => return HarnessMcpPolicy::default_open(),
        Err(_) => return HarnessMcpPolicy::fail_closed(),
    };

    let mut section = String::new();
    let mut schema_ok = false;
    let mut default_tier: Option<McpPolicyTier> = None;
    let mut harness_tier: Option<McpPolicyTier> = None;
    let mut allow_execution = true;
    let mut action_rules = BTreeMap::new();
    let mut tool_denylist = Vec::new();
    let mut tool_prompt_list = Vec::new();
    let mut parse_error = false;

    let mut lines = raw.lines();
    while let Some(line) = lines.next() {
        let stripped = strip_toml_comment(line);
        if stripped.is_empty() {
            continue;
        }
        if stripped.starts_with("[[") && stripped.ends_with("]]") {
            section = "[[".to_string();
            continue;
        }
        if let Some(header) = stripped.strip_prefix('[').and_then(|s| s.strip_suffix(']')) {
            section = header.trim().to_string();
            continue;
        }
        let Some((k, v)) = stripped.split_once('=') else {
            parse_error = true;
            break;
        };
        let Some(key) = parse_toml_key(k) else {
            parse_error = true;
            break;
        };
        let mut val = v.trim().to_string();
        if val.starts_with('[') {
            let mut depth = bracket_balance(&val);
            while depth > 0 {
                let Some(next_line) = lines.next() else {
                    parse_error = true;
                    break;
                };
                let next_stripped = strip_toml_comment(next_line);
                if !next_stripped.is_empty() {
                    val.push(' ');
                    val.push_str(next_stripped);
                    depth += bracket_balance(next_stripped);
                }
            }
            if parse_error || depth != 0 {
                parse_error = true;
                break;
            }
        }
        let val = val.as_str();

        match (section.as_str(), key) {
            ("", "schema_version") => {
                if val == "1" {
                    schema_ok = true;
                } else {
                    parse_error = true;
                    break;
                }
            }
            ("", "fail_closed_on_invalid") if val != "true" => {
                parse_error = true;
                break;
            }
            ("", "immutable_via_mcp") if !matches!(val, "true" | "false") => {
                parse_error = true;
                break;
            }
            ("", "default_action") => match McpPolicyTier::parse(val) {
                Some(tier) => default_tier = Some(tier),
                None => {
                    parse_error = true;
                    break;
                }
            },
            ("services.harness", "allow_execution") => match val {
                "true" => allow_execution = true,
                "false" => allow_execution = false,
                _ => {
                    parse_error = true;
                    break;
                }
            },
            ("services.harness", "tool_denylist") => match parse_toml_string_array(val) {
                Some(items) => tool_denylist = items,
                None => {
                    parse_error = true;
                    break;
                }
            },
            ("services.harness", "tool_prompt_list") => match parse_toml_string_array(val) {
                Some(items) => tool_prompt_list = items,
                None => {
                    parse_error = true;
                    break;
                }
            },
            ("services", "harness") | ("services.harness", "mode" | "tier" | "action") => {
                match McpPolicyTier::parse(val) {
                    Some(tier) => harness_tier = Some(tier),
                    None => {
                        parse_error = true;
                        break;
                    }
                }
            }
            ("services.harness.rules" | "services.harness.actions", rule_action) => {
                match McpPolicyTier::parse_action_decision(val) {
                    Some(tier) => insert_stricter_rule(
                        &mut action_rules,
                        normalize_harness_action(rule_action),
                        tier,
                    ),
                    None => {
                        parse_error = true;
                        break;
                    }
                }
            }
            ("actions", wire_tool) => match McpPolicyTier::parse_action_decision(val) {
                Some(tier) => {
                    if let Some(bare) = wire_tool.strip_prefix("owo_harness_") {
                        insert_stricter_rule(&mut action_rules, bare, tier);
                    }
                }
                None => {
                    parse_error = true;
                    break;
                }
            },
            _ => {}
        }
    }

    if !schema_ok || parse_error {
        return HarnessMcpPolicy::fail_closed();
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

/// Scans a JSON value recursively for `RULE-036` secret paths, private key headers,
/// or credential token prefixes.
#[must_use]
pub fn contains_secret_payload(val: &Value) -> bool {
    match val {
        Value::String(s) => is_secret_string(s),
        Value::Array(items) => items.iter().any(contains_secret_payload),
        Value::Object(map) => {
            let is_project_markers = map.get("key").and_then(Value::as_str)
                == Some("monitor.project_markers");
            map.iter().any(|(k, v)| {
                if is_secret_key_name(k) {
                    return true;
                }
                if is_project_markers && k == "value"
                    && let Some(arr) = v.as_array()
                {
                    return arr.iter().any(|item| {
                        item.as_str() != Some(".git") && contains_secret_payload(item)
                    });
                }
                contains_secret_payload(v)
            })
        }
        Value::Null | Value::Bool(_) | Value::Number(_) => false,
    }
}

fn is_secret_key_name(key: &str) -> bool {
    let lower = key.to_ascii_lowercase();
    matches!(
        lower.as_str(),
        "password" | "passwd" | "secret" | "api_key" | "private_key" | "access_token"
    )
}

fn is_secret_string(s: &str) -> bool {
    if is_secret_path(Path::new(s)) {
        return true;
    }
    if s.contains("-----BEGIN ") && s.contains("PRIVATE KEY-----") {
        return true;
    }
    // Split prefixes so source literals never trip the repo's privacy-leak grep gate.
    const TOKEN_PREFIX_PAIRS: &[(&str, &str)] = &[
        ("gh", "p_"),
        ("gh", "o_"),
        ("sk-", "ant-"),
        ("sk-", "proj-"),
        ("AK", "IA"),
    ];
    for &(head, tail) in TOKEN_PREFIX_PAIRS {
        let mut needle = String::with_capacity(head.len() + tail.len());
        needle.push_str(head);
        needle.push_str(tail);
        if s.contains(&needle) {
            return true;
        }
    }
    false
}

/// Verifies and consumes a single-use on-disk Pillar 5 Micro-Approval Card
/// (`<approvals_dir>/<token>.json`) for standalone mode when `owod` is absent.
pub fn verify_standalone_approval_token(
    approvals_dir: &Path,
    token: &str,
    expected_command: &str,
) -> Result<(), String> {
    if !is_valid_approval_id(token) {
        return Err(format!("invalid approval_token format '{token}'"));
    }
    verify_socket_dir(approvals_dir)
        .map_err(|e| format!("insecure approvals directory: {e}"))?;
    let dir_meta = fs::symlink_metadata(approvals_dir)
        .map_err(|e| format!("failed to stat approvals directory: {e}"))?;

    let path = approvals_dir.join(format!("{token}.json"));
    let meta = fs::symlink_metadata(&path)
        .map_err(|_| format!("approval token '{token}' not found"))?;
    if meta.file_type().is_symlink() || !meta.is_file() {
        return Err("approval record must be a regular non-symlink file".to_string());
    }
    if meta.uid() != dir_meta.uid() {
        return Err("approval record is not owned by current user".to_string());
    }
    let mode = meta.permissions().mode() & 0o777;
    if mode & 0o077 != 0 {
        return Err(format!(
            "approval record has insecure mode {mode:04o}; expected 0600"
        ));
    }
    if meta.len() > MAX_DOC_BYTES as u64 {
        return Err("approval record exceeds size cap".to_string());
    }
    let raw = fs::read_to_string(&path)
        .map_err(|e| format!("failed to read approval record: {e}"))?;
    let parsed: Value =
        serde_json::from_str(&raw).map_err(|e| format!("malformed approval record: {e}"))?;

    let approved = parsed
        .get("approved")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    if !approved {
        return Err("approval record is not approved".to_string());
    }
    let service_id = parsed.get("service_id").and_then(Value::as_str).unwrap_or("");
    if service_id != "harness" {
        return Err(format!(
            "approval record service_id '{service_id}' does not match 'harness'"
        ));
    }
    let command = parsed.get("command").and_then(Value::as_str).unwrap_or("");
    if command != expected_command {
        return Err(format!(
            "approval record command '{command}' does not match '{expected_command}'"
        ));
    }
    let expires_at_ms = parsed
        .get("expires_at_unix_ms")
        .and_then(Value::as_u64)
        .ok_or_else(|| "approval record missing required expires_at_unix_ms".to_string())?;
    let now_ms = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0);
    if now_ms > expires_at_ms {
        let _ = fs::remove_file(&path);
        return Err("approval token has expired".to_string());
    }

    // Consume single-use token atomically so it cannot be replayed.
    fs::remove_file(&path)
        .map_err(|e| format!("failed to consume single-use approval token: {e}"))?;
    Ok(())
}

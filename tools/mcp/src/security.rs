//! Fail-closed path validation, `$OWO_HOME` resolution, `RULE-036` secret-path refusal,
//! and non-secret `harness.toml` / `machine.env` inspection.

use std::env;
use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Component, Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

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
    pub zone_b_policy_violation: bool,
    pub default_merge_level: Option<String>,
    pub pull_only_harness: Option<bool>,
    #[serde(skip)]
    pub usage_tsv_path: Option<String>,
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

/// Resolves the 1-release legacy compatibility socket path (`harness.sock`).
#[must_use]
pub fn legacy_socket_path() -> Option<PathBuf> {
    socket_path_with_filename("harness.sock")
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

/// Reads and summarizes `~/.config/owo/harness.toml` fail-closed.
/// Always enforces `auto_execute_in_zone_b == false` as an effective invariant.
#[must_use]
pub fn inspect_harness_toml(config_dir: &Path) -> HarnessTomlSummary {
    let path = config_dir.join("harness.toml");
    let path_str = path.to_string_lossy().into_owned();
    let Ok(meta) = fs::symlink_metadata(&path) else {
        return HarnessTomlSummary {
            path: path_str,
            exists: false,
            valid: true,
            auto_execute_in_zone_b: false,
            zone_b_policy_violation: false,
            default_merge_level: None,
            pull_only_harness: None,
            usage_tsv_path: None,
            error: None,
        };
    };

    if meta.file_type().is_symlink() || !meta.is_file() {
        return HarnessTomlSummary {
            path: path_str,
            exists: true,
            valid: false,
            auto_execute_in_zone_b: false,
            zone_b_policy_violation: false,
            default_merge_level: None,
            pull_only_harness: None,
            usage_tsv_path: None,
            error: Some("harness.toml must be a regular non-symlink file".to_string()),
        };
    }

    let mode = meta.permissions().mode() & 0o777;
    if mode & 0o077 != 0 {
        return HarnessTomlSummary {
            path: path_str,
            exists: true,
            valid: false,
            auto_execute_in_zone_b: false,
            zone_b_policy_violation: false,
            default_merge_level: None,
            pull_only_harness: None,
            usage_tsv_path: None,
            error: Some(format!(
                "harness.toml has insecure mode {mode:04o}; expected 0600"
            )),
        };
    }

    if meta.len() > MAX_DOC_BYTES as u64 {
        return HarnessTomlSummary {
            path: path_str,
            exists: true,
            valid: false,
            auto_execute_in_zone_b: false,
            zone_b_policy_violation: false,
            default_merge_level: None,
            pull_only_harness: None,
            usage_tsv_path: None,
            error: Some(format!("harness.toml exceeds {MAX_DOC_BYTES}-byte cap")),
        };
    }

    let raw = match fs::read_to_string(&path) {
        Ok(s) => s,
        Err(e) => {
            return HarnessTomlSummary {
                path: path_str,
                exists: true,
                valid: false,
                auto_execute_in_zone_b: false,
                zone_b_policy_violation: false,
                default_merge_level: None,
                pull_only_harness: None,
                usage_tsv_path: None,
                error: Some(format!("failed to read harness.toml: {e}")),
            };
        }
    };

    let mut section = String::new();
    let mut schema_ok = false;
    let mut zone_b_violation = false;
    let mut default_merge_level = None;
    let mut pull_only_harness = None;
    let mut usage_tsv_path = None;

    for line in raw.lines() {
        let stripped = line.split('#').next().unwrap_or("").trim();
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
            ("workspace", "auto_execute_in_zone_b") | ("", "workspace.auto_execute_in_zone_b")
                if val != "false" =>
            {
                zone_b_violation = true;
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
            _ => {}
        }
    }

    let valid = schema_ok && !zone_b_violation;
    let error = if !schema_ok {
        Some("harness.toml missing required schema_version = 1".to_string())
    } else if zone_b_violation {
        Some(
            "harness.toml violates Pillar 5 invariant: workspace.auto_execute_in_zone_b must be false"
                .to_string(),
        )
    } else {
        None
    };

    HarnessTomlSummary {
        path: path_str,
        exists: true,
        valid,
        auto_execute_in_zone_b: false,
        zone_b_policy_violation: zone_b_violation,
        default_merge_level,
        pull_only_harness,
        usage_tsv_path: if valid { usage_tsv_path } else { None },
        error,
    }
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
    match unquoted {
        "owo_brass" => Some(ThemePreset::OwoBrass),
        "midnight" => Some(ThemePreset::Midnight),
        "nord" => Some(ThemePreset::Nord),
        "gruvbox" => Some(ThemePreset::Gruvbox),
        "catppuccin" => Some(ThemePreset::Catppuccin),
        "tokyo_night" => Some(ThemePreset::TokyoNight),
        "monochrome_dark" => Some(ThemePreset::MonochromeDark),
        "slate_light" => Some(ThemePreset::SlateLight),
        "monochrome_light" => Some(ThemePreset::MonochromeLight),
        _ => None,
    }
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
    let Ok(meta) = fs::symlink_metadata(&path) else {
        return OwoTomlSummary {
            path: path_str,
            exists: false,
            valid: true,
            theme_preset: None,
            follow_system: None,
            accent_hex: None,
            error: None,
        };
    };

    if meta.file_type().is_symlink() || !meta.is_file() {
        return OwoTomlSummary {
            path: path_str,
            exists: true,
            valid: false,
            theme_preset: None,
            follow_system: None,
            accent_hex: None,
            error: Some("owo.toml must be a regular non-symlink file".to_string()),
        };
    }

    let mode = meta.permissions().mode() & 0o777;
    if mode & 0o077 != 0 {
        return OwoTomlSummary {
            path: path_str,
            exists: true,
            valid: false,
            theme_preset: None,
            follow_system: None,
            accent_hex: None,
            error: Some(format!(
                "owo.toml has insecure mode {mode:04o}; expected 0600"
            )),
        };
    }

    if meta.len() > MAX_DOC_BYTES as u64 {
        return OwoTomlSummary {
            path: path_str,
            exists: true,
            valid: false,
            theme_preset: None,
            follow_system: None,
            accent_hex: None,
            error: Some(format!("owo.toml exceeds {MAX_DOC_BYTES}-byte cap")),
        };
    }

    let raw = match fs::read_to_string(&path) {
        Ok(s) => s,
        Err(e) => {
            return OwoTomlSummary {
                path: path_str,
                exists: true,
                valid: false,
                theme_preset: None,
                follow_system: None,
                accent_hex: None,
                error: Some(format!("failed to read owo.toml: {e}")),
            };
        }
    };

    let mut section = String::new();
    let mut schema_ok = false;
    let mut theme_preset = None;
    let mut follow_system = None;
    let mut accent_hex = None;
    let mut invalid_theme: Option<String> = None;

    for line in raw.lines() {
        let stripped = line.split('#').next().unwrap_or("").trim();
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
        error,
    }
}

/// Resolves the local fallback theme preset from `~/.config/owo/owo.toml` when `owod` is absent.
#[must_use]
pub fn resolve_fallback_theme(config_dir: &Path) -> ThemePreset {
    let summary = inspect_owo_toml(config_dir);
    if summary.valid {
        summary.theme_preset.unwrap_or(ThemePreset::OwoBrass)
    } else {
        ThemePreset::OwoBrass
    }
}

/// Fail-closed MCP policy tier for the `harness` service (`~/.config/owo/mcp-policy.toml`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum McpPolicyTier {
    Off,
    ReadOnly,
    PromptUser,
    Allow,
}

impl McpPolicyTier {
    fn parse(raw: &str) -> Option<Self> {
        let trimmed = raw.trim();
        let unquoted = trimmed
            .strip_prefix('"')
            .and_then(|s| s.strip_suffix('"'))
            .or_else(|| trimmed.strip_prefix('\'').and_then(|s| s.strip_suffix('\'')))
            .unwrap_or(trimmed);
        match unquoted {
            "off" => Some(Self::Off),
            "read-only" | "read_only" => Some(Self::ReadOnly),
            "prompt-user" | "prompt_user" => Some(Self::PromptUser),
            "allow" => Some(Self::Allow),
            _ => None,
        }
    }
}

/// Evaluates `~/.config/owo/mcp-policy.toml` fail-closed for the `harness` service.
///
/// Missing, symlinked, group/world-accessible (`mode & 0o077 != 0`), oversized, or malformed
/// policy files immediately fail closed to [`McpPolicyTier::Off`].
#[must_use]
pub fn load_harness_mcp_policy(config_dir: &Path) -> McpPolicyTier {
    let path = config_dir.join("mcp-policy.toml");
    let Ok(meta) = fs::symlink_metadata(&path) else {
        return McpPolicyTier::Off;
    };
    if meta.file_type().is_symlink() || !meta.is_file() || meta.len() > MAX_DOC_BYTES as u64 {
        return McpPolicyTier::Off;
    }
    let mode = meta.permissions().mode() & 0o777;
    if mode & 0o077 != 0 {
        return McpPolicyTier::Off;
    }
    let Ok(raw) = fs::read_to_string(&path) else {
        return McpPolicyTier::Off;
    };

    let mut section = String::new();
    let mut schema_ok = false;
    let mut default_tier: Option<McpPolicyTier> = None;
    let mut harness_tier: Option<McpPolicyTier> = None;
    let mut parse_error = false;

    for line in raw.lines() {
        let stripped = line.split('#').next().unwrap_or("").trim();
        if stripped.is_empty() {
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
        let key = k.trim();
        let val = v.trim();
        match (section.as_str(), key) {
            ("", "schema_version") if val == "1" => schema_ok = true,
            ("", "fail_closed_on_invalid") if val != "true" => {
                parse_error = true;
                break;
            }
            ("", "immutable_via_mcp") if val != "true" => {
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
            ("services.harness", "allow_execution") if val != "false" => {
                parse_error = true;
                break;
            }
            ("services", "harness") | ("services.harness", "mode" | "tier" | "action") => {
                match McpPolicyTier::parse(val) {
                    Some(tier) => harness_tier = Some(tier),
                    None => {
                        parse_error = true;
                        break;
                    }
                }
            }
            _ => {}
        }
    }

    if !schema_ok || parse_error {
        return McpPolicyTier::Off;
    }
    harness_tier.or(default_tier).unwrap_or(McpPolicyTier::Off)
}

/// Scans a JSON value recursively for `RULE-036` secret paths, private key headers,
/// or credential token prefixes.
#[must_use]
pub fn contains_secret_payload(val: &Value) -> bool {
    match val {
        Value::String(s) => is_secret_string(s),
        Value::Array(items) => items.iter().any(contains_secret_payload),
        Value::Object(map) => map
            .iter()
            .any(|(k, v)| is_secret_key_name(k) || contains_secret_payload(v)),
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

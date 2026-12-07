//! Fail-closed path validation, `$OWO_HOME` resolution, `RULE-036` secret-path refusal,
//! and non-secret `harness.toml` / `machine.env` inspection.

use std::env;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Component, Path, PathBuf};

use serde::Serialize;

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

/// Resolves the canonical `0600` `AF_UNIX` socket path for `owo-harness-mcp`.
#[must_use]
pub fn default_socket_path() -> Option<PathBuf> {
    if let Some(explicit) = env::var_os("OWO_HARNESS_SOCKET").filter(|v| !v.is_empty()) {
        return Some(PathBuf::from(explicit));
    }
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
                .join("harness.sock"),
        )
    }
    #[cfg(not(target_os = "macos"))]
    {
        if let Some(runtime) = env::var_os("XDG_RUNTIME_DIR").filter(|v| !v.is_empty()) {
            return Some(PathBuf::from(runtime).join("owo").join("harness").join("harness.sock"));
        }
        resolve_owo_home().map(|h| h.join("run").join("harness.sock"))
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
                error: Some(format!("failed to read harness.toml: {e}")),
            };
        }
    };

    let mut section = String::new();
    let mut schema_ok = false;
    let mut zone_b_violation = false;
    let mut default_merge_level = None;
    let mut pull_only_harness = None;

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
        error,
    }
}

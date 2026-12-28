//! Canonical `$OWO_HOME`, config dir, usage TSV path, projects dir, `owo` CLI binary,
//! safe document reading, and `RULE-036` secret-path refusal shared across `owo-harness` binaries.

use std::env;
use std::ffi::OsStr;
use std::fs;
use std::io::Read;
use std::path::{Component, Path, PathBuf};

use serde_json::Value;

use crate::fs_guard::{MAX_DOC_BYTES, open_nofollow_readonly, same_unix_inode};

/// Default harness home directory name under `$HOME` when `OWO_HOME` is unset.
pub const DEFAULT_OWO_DIR_NAME: &str = ".owo";

/// Legacy harness home directory name under `$HOME`, used only when `~/.owo` is absent.
pub const LEGACY_OWO_DIR_NAME: &str = "context";

/// Default project root under `$HOME` when neither `OWO_PROJECTS_DIR` nor `PROJECT_ROOT` is set.
pub const DEFAULT_PROJECT_ROOT: &str = "code";

/// Maximum path string length accepted in `harness.toml` (`schemas/v1/harness.schema.json`).
pub const MAX_CONFIG_PATH_LEN: usize = 512;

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

/// Normalizes redundant slashes and trailing separators via `Path::components`.
#[must_use]
pub fn normalize_path(path: &Path) -> PathBuf {
    path.components().collect()
}

/// Returns `true` if `path` contains a NUL byte or a `..` parent-directory traversal component.
#[must_use]
pub fn has_unsafe_path_component(path: &Path) -> bool {
    path.as_os_str().to_string_lossy().contains('\0')
        || path
            .components()
            .any(|c| matches!(c, Component::ParentDir))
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

/// Scans a JSON value recursively for `RULE-036` secret paths, private key headers,
/// or credential token prefixes.
#[must_use]
pub fn contains_secret_payload(val: &Value) -> bool {
    match val {
        Value::String(s) => is_secret_string(s),
        Value::Array(items) => items.iter().any(contains_secret_payload),
        Value::Object(map) => {
            let is_project_markers =
                map.get("key").and_then(Value::as_str) == Some("monitor.project_markers");
            map.iter().any(|(k, v)| {
                if is_secret_key_name(k) {
                    return true;
                }
                if is_project_markers
                    && k == "value"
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

/// Resolves `~/.config/owo` (or explicit `OWO_CONFIG_DIR` override) from explicit env values.
#[must_use]
pub fn resolve_config_dir_from(
    owo_config_dir: Option<&OsStr>,
    home: Option<&OsStr>,
) -> Option<PathBuf> {
    if let Some(explicit) = owo_config_dir.filter(|v| !v.is_empty()) {
        return Some(normalize_path(Path::new(explicit)));
    }
    let home_dir = home.filter(|v| !v.is_empty()).map(PathBuf::from)?;
    Some(normalize_path(&home_dir.join(".config").join("owo")))
}

/// Resolves `~/.config/owo` (or `OWO_CONFIG_DIR` override) from the process environment.
#[must_use]
pub fn resolve_config_dir() -> Option<PathBuf> {
    let explicit = env::var_os("OWO_CONFIG_DIR");
    let home = env::var_os("HOME");
    resolve_config_dir_from(explicit.as_deref(), home.as_deref())
}

/// Expands `~` / `~/` or relative paths against `home`, returning `None` if `~` needs a missing `home`.
#[must_use]
pub fn expand_config_path(raw: &str, home: Option<&Path>) -> Option<PathBuf> {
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

/// Substitutes `${OWO_HOME}` and word-bounded `$OWO_HOME` (followed by non-identifier char or EOF).
#[must_use]
pub fn expand_owo_home_var(raw: &str, owo_home_str: &str) -> String {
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

/// Resolves `$OWO_HOME` using the canonical 5-step precedence shared by every `owo-harness` binary:
/// 1. Explicit non-empty `OWO_HOME` env var
/// 2. Configured `[workspace].owo_home` from `~/.config/owo/harness.toml`
/// 3. `$HOME/.owo` if it exists (checked via `symlink_metadata`, without following symlinks)
/// 4. `$HOME/context` if it exists (legacy fallback via `symlink_metadata`)
/// 5. `$HOME/.owo` default
#[must_use]
pub fn resolve_owo_home_from_config(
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
        .filter(|value| !value.is_empty() && !value.contains('\0'))
        && !Path::new(configured)
            .components()
            .any(|c| matches!(c, Component::ParentDir))
        && let Some(expanded) = expand_config_path(configured, home_dir.as_deref())
        && !is_secret_path(&expanded)
    {
        return Some(expanded);
    }
    let home_dir = home_dir?;
    Some(resolve_owo_home_from_home(&home_dir))
}

/// Resolves `$OWO_HOME` relative to an explicit `home` directory using `symlink_metadata`.
#[must_use]
pub fn resolve_owo_home_from_home(home: &Path) -> PathBuf {
    let default_dir = home.join(DEFAULT_OWO_DIR_NAME);
    if fs::symlink_metadata(&default_dir).is_ok() {
        return default_dir;
    }
    let legacy_dir = home.join(LEGACY_OWO_DIR_NAME);
    if fs::symlink_metadata(&legacy_dir).is_ok() {
        return legacy_dir;
    }
    default_dir
}

/// Resolves `$OWO_HOME` from process environment and an optional `harness.toml` `[workspace].owo_home`.
#[must_use]
pub fn resolve_owo_home(config_owo_home: Option<&str>) -> Option<PathBuf> {
    let owo_home = env::var_os("OWO_HOME");
    let home = env::var_os("HOME");
    resolve_owo_home_from_config(owo_home.as_deref(), config_owo_home, home.as_deref())
}

/// Resolves the agent usage TSV path from `[monitor].usage_tsv_path`, expanding `${OWO_HOME}`,
/// `$OWO_HOME`, and leading `~/`, defaulting to `<owo_home>/cache/usage.txt`.
///
/// Rejects NUL bytes, `..` traversal components, and `RULE-036` secret paths by falling back
/// to the default path (or `None` when no `$OWO_HOME` is available).
#[must_use]
pub fn resolve_usage_tsv_path(
    configured: Option<&str>,
    owo_home: Option<&Path>,
    home: Option<&Path>,
) -> Option<PathBuf> {
    let default_path = owo_home.map(|h| h.join("cache").join("usage.txt"));
    let Some(raw) = configured.map(str::trim).filter(|s| !s.is_empty()) else {
        return default_path;
    };
    if raw.contains('\0') {
        return default_path;
    }
    let needs_owo_home = raw.contains("${OWO_HOME}")
        || raw.match_indices("$OWO_HOME").any(|(idx, _)| {
            raw.as_bytes()
                .get(idx + "$OWO_HOME".len())
                .is_none_or(|&b| !(b.is_ascii_alphanumeric() || b == b'_'))
        });
    let expanded = if needs_owo_home {
        let root = owo_home?;
        let owo_str = root.to_string_lossy();
        expand_owo_home_var(raw, &owo_str)
    } else {
        raw.to_string()
    };

    let base = home.or(owo_home);
    let Some(candidate) = expand_config_path(&expanded, base) else {
        return default_path;
    };

    if has_unsafe_path_component(&candidate) || is_secret_path(&candidate) {
        default_path
    } else {
        Some(candidate)
    }
}

/// Resolves the on-disk Pillar 5 approvals directory (`approvals/apr_*.json`).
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
        resolve_owo_home(None).map(|h| h.join("approvals"))
    }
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
            Component::Normal(_) | Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err("path traversal is forbidden".to_string());
            }
        }
    }

    if is_secret_path(rel_path) {
        return Err("refusing access to secret or credential path under RULE-036".to_string());
    }

    let root_meta =
        fs::symlink_metadata(root).map_err(|e| format!("$OWO_HOME unavailable: {e}"))?;
    if root_meta.file_type().is_symlink() || !root_meta.is_dir() {
        return Err("$OWO_HOME must be a real directory, not a symlink".to_string());
    }
    let canonical_root =
        fs::canonicalize(root).map_err(|e| format!("failed to canonicalize $OWO_HOME: {e}"))?;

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

    let target_meta =
        fs::symlink_metadata(&cursor).map_err(|e| format!("file not accessible: {e}"))?;
    if target_meta.file_type().is_symlink() || !target_meta.is_file() {
        return Err("target must be a regular non-symlink file".to_string());
    }
    if target_meta.len() > MAX_DOC_BYTES as u64 {
        return Err(format!("document exceeds {MAX_DOC_BYTES}-byte read cap"));
    }

    let canonical_file =
        fs::canonicalize(&cursor).map_err(|e| format!("failed to canonicalize target: {e}"))?;
    if !canonical_file.starts_with(&canonical_root) {
        return Err("path escapes $OWO_HOME root".to_string());
    }
    if is_secret_path(&canonical_file) {
        return Err("refusing access to secret or credential path under RULE-036".to_string());
    }

    Ok(canonical_file)
}

/// Reads a validated safe document inside `$OWO_HOME` with `O_NOFOLLOW`, post-open `(dev, ino)`
/// verification, and a bounded `MAX_DOC_BYTES` read cap.
pub fn read_safe_doc(root: &Path, rel: &str) -> Result<String, String> {
    let path = validate_safe_read_path(root, rel)?;
    let lmeta =
        fs::symlink_metadata(&path).map_err(|e| format!("file not accessible: {e}"))?;
    if lmeta.file_type().is_symlink() || !lmeta.is_file() {
        return Err("target must be a regular non-symlink file".to_string());
    }
    let file =
        open_nofollow_readonly(&path).map_err(|e| format!("failed to open document: {e}"))?;
    let fmeta = file
        .metadata()
        .map_err(|e| format!("failed to stat open document: {e}"))?;
    if !fmeta.is_file() || !same_unix_inode(&lmeta, &fmeta) {
        return Err("document failed TOCTOU inode verification".to_string());
    }
    if fmeta.len() > MAX_DOC_BYTES as u64 {
        return Err(format!("document exceeds {MAX_DOC_BYTES}-byte read cap"));
    }
    let mut raw = Vec::new();
    file.take((MAX_DOC_BYTES as u64) + 1)
        .read_to_end(&mut raw)
        .map_err(|e| format!("failed to read document: {e}"))?;
    if raw.len() > MAX_DOC_BYTES {
        return Err(format!("document exceeds {MAX_DOC_BYTES}-byte read cap"));
    }
    String::from_utf8(raw).map_err(|e| format!("document is not valid UTF-8: {e}"))
}

/// Resolves the scanned projects directory in precedence order:
/// `OWO_PROJECTS_DIR` env var -> configured `projects_dir`/`PROJECT_ROOT` -> `$HOME/code`.
#[must_use]
pub fn resolve_projects_dir(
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

/// Formats `root` for display, shortening `$HOME/` prefixes to `~/`.
#[must_use]
pub fn display_root_label(root: &Path, home: &Path) -> String {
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
#[must_use]
pub fn resolve_owo_cli_bin_with(
    owo_bin_env: Option<&OsStr>,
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

/// Resolves the `owo` CLI binary from the current process environment.
#[must_use]
pub fn resolve_owo_cli_bin(config_owo_home: Option<&str>) -> Option<PathBuf> {
    let owo_bin_env = env::var_os("OWO_BIN");
    let owo_home = resolve_owo_home(config_owo_home);
    let home = env::var_os("HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from);
    resolve_owo_cli_bin_with(
        owo_bin_env.as_deref(),
        owo_home.as_deref(),
        home.as_deref(),
    )
}

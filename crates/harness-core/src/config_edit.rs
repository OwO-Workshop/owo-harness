//! Concurrency-safe, comment-preserving atomic `harness.toml` edits backed by `toml_edit`,
//! advisory `flock(2)` locking (`.owo-spec/policies/security.md` §6), and commit-time SHA-256
//! content-hash conflict enforcement.

use std::fmt;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use serde_json::Value;

use crate::config::{HarnessConfig, decode_harness_toml};
use crate::fs_guard::{
    MAX_DOC_BYTES, MODE_STRICT_PRIVATE_FORBIDDEN, ensure_private_dir, has_forbidden_mode_bits,
    read_private_toml, same_unix_file_and_owner,
};

static NEXT_TOML_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

/// Typed error returned by concurrency-safe `harness.toml` updates.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ConfigEditError {
    /// Expected content hash did not match the on-disk revision under lock (CAS conflict).
    Conflict { expected: String, actual: String },
    /// Invalid config key, value, TOML content, or security boundary rejection.
    Invalid(String),
    /// Filesystem or locking I/O failure.
    Io(String),
}

impl fmt::Display for ConfigEditError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Conflict { expected, actual } => write!(
                f,
                "harness.toml conflict: expected hash {expected}, found {actual}"
            ),
            Self::Invalid(msg) | Self::Io(msg) => f.write_str(msg),
        }
    }
}

impl std::error::Error for ConfigEditError {}

/// Computes the canonical lowercase 64-hex SHA-256 content hash (FIPS 180-4) of `data`.
#[must_use]
pub fn content_hash(data: &[u8]) -> String {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];

    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut padded = Vec::with_capacity(data.len() + 72);
    padded.extend_from_slice(data);
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in padded.as_chunks::<64>().0 {
        let mut w = [0u32; 64];
        for (i, word) in chunk.as_chunks::<4>().0.iter().enumerate() {
            w[i] = u32::from_be_bytes(*word);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }
        for (dst, delta) in h.iter_mut().zip([a, b, c, d, e, f, g, hh]) {
            *dst = dst.wrapping_add(delta);
        }
    }

    let mut hex = String::with_capacity(64);
    for word in h {
        let _ = fmt::Write::write_fmt(&mut hex, format_args!("{word:08x}"));
    }
    hex
}

/// Returns the current SHA-256 content hash of `<config_dir>/harness.toml`, or `Ok(None)` if absent.
pub fn current_harness_toml_hash(config_dir: &Path) -> Result<Option<String>, String> {
    let target = config_dir.join("harness.toml");
    let maybe_raw = read_private_toml(&target, "harness.toml")?;
    Ok(maybe_raw.map(|raw| content_hash(raw.as_bytes())))
}

/// RAII guard for temporary files created during atomic writes (always cleans up on error/drop).
struct TempFileGuard {
    path: PathBuf,
    armed: bool,
}

impl TempFileGuard {
    fn new(path: PathBuf) -> Self {
        Self { path, armed: true }
    }

    fn disarm(&mut self) {
        self.armed = false;
    }
}

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        if self.armed {
            let _ = fs::remove_file(&self.path);
        }
    }
}

/// RAII advisory exclusive `flock(2)` guard on `<config_dir>/.harness.toml.lock`.
struct FlockGuard {
    file: File,
}

impl FlockGuard {
    fn acquire(config_dir: &Path) -> Result<Self, ConfigEditError> {
        let lock_path = config_dir.join(".harness.toml.lock");
        let dir_meta = fs::symlink_metadata(config_dir)
            .map_err(|e| ConfigEditError::Io(format!("failed to stat config dir: {e}")))?;

        let mut opts = OpenOptions::new();
        opts.read(true).write(true).create(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600).custom_flags(libc::O_NOFOLLOW);
        }
        let file = opts
            .open(&lock_path)
            .map_err(|e| ConfigEditError::Io(format!("failed to open harness.toml lockfile: {e}")))?;

        let lmeta = fs::symlink_metadata(&lock_path)
            .map_err(|e| ConfigEditError::Io(format!("failed to stat harness.toml lockfile: {e}")))?;
        let fmeta = file
            .metadata()
            .map_err(|e| ConfigEditError::Io(format!("failed to stat open lockfile: {e}")))?;
        if lmeta.file_type().is_symlink()
            || !fmeta.is_file()
            || !same_unix_file_and_owner(&dir_meta, &lmeta, &fmeta)
            || has_forbidden_mode_bits(&fmeta, MODE_STRICT_PRIVATE_FORBIDDEN)
        {
            return Err(ConfigEditError::Invalid(
                "harness.toml lockfile failed security/permission verification".to_string(),
            ));
        }

        #[cfg(unix)]
        {
            use std::os::fd::AsRawFd;
            loop {
                // SAFETY: `file` owns a live open descriptor and `LOCK_EX` is a valid flock(2) op.
                let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) };
                if rc == 0 {
                    break;
                }
                let err = io::Error::last_os_error();
                if err.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(ConfigEditError::Io(format!(
                    "failed to acquire advisory flock on harness.toml: {err}"
                )));
            }
        }

        Ok(Self { file })
    }
}

impl Drop for FlockGuard {
    fn drop(&mut self) {
        #[cfg(unix)]
        {
            use std::os::fd::AsRawFd;
            // SAFETY: `self.file` is still open until after `drop` returns; `LOCK_UN` releases the lock.
            let _ = unsafe { libc::flock(self.file.as_raw_fd(), libc::LOCK_UN) };
        }
    }
}

fn json_to_toml_edit_value(value: &Value) -> Result<toml_edit::Value, String> {
    match value {
        Value::Bool(b) => Ok(toml_edit::Value::from(*b)),
        Value::Number(n) => {
            if let Some(i) = n.as_i64() {
                Ok(toml_edit::Value::from(i))
            } else if let Some(u) = n.as_u64() {
                let i = i64::try_from(u)
                    .map_err(|_| "integer config value exceeds TOML i64 range".to_string())?;
                Ok(toml_edit::Value::from(i))
            } else if let Some(f) = n.as_f64().filter(|v| v.is_finite()) {
                Ok(toml_edit::Value::from(f))
            } else {
                Err("unsupported non-finite numeric TOML value".to_string())
            }
        }
        Value::String(s) => Ok(toml_edit::Value::from(s.as_str())),
        Value::Array(items) => {
            let mut arr = toml_edit::Array::new();
            for item in items {
                let Some(s) = item.as_str() else {
                    return Err("array config values must contain only strings".to_string());
                };
                arr.push(s);
            }
            Ok(toml_edit::Value::Array(arr))
        }
        _ => Err("unsupported TOML value type".to_string()),
    }
}

/// Applies an updated `section.field = value` into raw `harness.toml` text using `toml_edit`,
/// preserving comments, `schema_version = 1`, and unrelated sections/keys.
pub fn apply_toml_key_update(raw: &str, key: &str, value: &Value) -> Result<String, String> {
    let Some((target_section, target_field)) = key.split_once('.') else {
        return Err(format!("invalid dotted config key '{key}'"));
    };
    if target_section.is_empty() || target_field.is_empty() || target_field.contains('.') {
        return Err(format!("invalid dotted config key '{key}'"));
    }

    let mut doc = raw
        .parse::<toml_edit::DocumentMut>()
        .map_err(|err| format!("failed to parse harness.toml for update: {err}"))?;
    let toml_val = json_to_toml_edit_value(value)?;

    if !doc.contains_key("schema_version") {
        doc.insert("schema_version", toml_edit::value(1));
    }

    if !doc.contains_key(target_section) {
        doc.insert(target_section, toml_edit::table());
    }
    let Some(section_tbl) = doc
        .get_mut(target_section)
        .and_then(toml_edit::Item::as_table_like_mut)
    else {
        return Err(format!(
            "section '{target_section}' in harness.toml is not a table"
        ));
    };
    if let Some(existing) = section_tbl.get_mut(target_field) {
        let mut replacement = toml_val;
        if let Some(old_val) = existing.as_value() {
            *replacement.decor_mut() = old_val.decor().clone();
        }
        *existing = toml_edit::Item::Value(replacement);
    } else {
        section_tbl.insert(target_field, toml_edit::Item::Value(toml_val));
    }

    let mut out = doc.to_string();
    if !out.ends_with('\n') {
        out.push('\n');
    }
    if out.len() > MAX_DOC_BYTES {
        return Err(format!(
            "updated harness.toml exceeds {MAX_DOC_BYTES}-byte cap"
        ));
    }
    Ok(out)
}

fn write_and_rename_private(
    config_dir: &Path,
    target_path: &Path,
    updated: &str,
) -> Result<(), ConfigEditError> {
    let seq = NEXT_TOML_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp_path = config_dir.join(format!(".harness.toml.tmp.{}.{seq}", std::process::id()));

    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut file = opts.open(&tmp_path).map_err(|err| {
        ConfigEditError::Io(format!("failed to create temporary harness.toml: {err}"))
    })?;
    let mut guard = TempFileGuard::new(tmp_path.clone());

    let write_res = (|| -> io::Result<()> {
        file.write_all(updated.as_bytes())?;
        file.sync_all()?;
        Ok(())
    })();
    if let Err(err) = write_res {
        return Err(ConfigEditError::Io(format!(
            "failed to write temporary harness.toml: {err}"
        )));
    }
    if let Err(err) = fs::rename(&tmp_path, target_path) {
        return Err(ConfigEditError::Io(format!(
            "failed to atomically replace harness.toml: {err}"
        )));
    }
    guard.disarm();
    Ok(())
}

/// Atomically mutates `<config_dir>/harness.toml` under a single advisory `flock`, enforcing
/// optional commit-time `expected_hash` CAS and fail-closed schema validation before invoking
/// `mutator` and writing atomically.
///
/// Returns `(target_path, new_content_hash, callback_result)`.
pub fn mutate_harness_toml_atomic<F, T>(
    config_dir: &Path,
    expected_hash: Option<&str>,
    mutator: F,
) -> Result<(PathBuf, String, T), ConfigEditError>
where
    F: FnOnce(&HarnessConfig) -> Result<(String, Value, T), String>,
{
    ensure_private_dir(config_dir).map_err(ConfigEditError::Invalid)?;
    let _lock = FlockGuard::acquire(config_dir)?;

    let target_path = config_dir.join("harness.toml");
    let maybe_existing = read_private_toml(&target_path, "harness.toml")
        .map_err(ConfigEditError::Invalid)?;

    if let Some(expected) = expected_hash {
        let actual_hash = maybe_existing
            .as_deref()
            .map(|raw| content_hash(raw.as_bytes()))
            .unwrap_or_else(|| content_hash(b""));
        if expected != actual_hash {
            return Err(ConfigEditError::Conflict {
                expected: expected.to_string(),
                actual: actual_hash,
            });
        }
    }

    let (existing, parsed) = match maybe_existing {
        Some(raw) => {
            let decoded = decode_harness_toml(&raw).map_err(ConfigEditError::Invalid)?;
            (raw, decoded.config)
        }
        None => ("schema_version = 1\n".to_string(), HarnessConfig::default()),
    };

    let (key, value, extra) = mutator(&parsed).map_err(ConfigEditError::Invalid)?;
    let updated = apply_toml_key_update(&existing, &key, &value)
        .map_err(ConfigEditError::Invalid)?;
    write_and_rename_private(config_dir, &target_path, &updated)?;
    let new_hash = content_hash(updated.as_bytes());
    Ok((target_path, new_hash, extra))
}

/// Atomically updates a validated key in `<config_dir>/harness.toml` with `0600` mode,
/// advisory `flock`, and optional commit-time expected content-hash CAS check.
pub fn update_harness_toml_atomic_checked(
    config_dir: &Path,
    key: &str,
    value: &Value,
    expected_hash: Option<&str>,
) -> Result<(PathBuf, String), ConfigEditError> {
    let key_owned = key.to_string();
    let val_owned = value.clone();
    let (path, new_hash, ()) =
        mutate_harness_toml_atomic(config_dir, expected_hash, move |_| {
            Ok((key_owned, val_owned, ()))
        })?;
    Ok((path, new_hash))
}

/// Atomically updates a validated key in `<config_dir>/harness.toml` with `0600` mode under `flock`.
pub fn update_harness_toml_atomic(
    config_dir: &Path,
    key: &str,
    value: &Value,
) -> Result<PathBuf, String> {
    update_harness_toml_atomic_checked(config_dir, key, value, None)
        .map(|(path, _)| path)
        .map_err(|err| err.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::load_harness_config_from_dir;
    use serde_json::json;
    use std::sync::{Arc, Barrier};
    use std::thread;

    static NEXT_ID: AtomicU64 = AtomicU64::new(1);

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(tag: &str) -> io::Result<Self> {
            let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
            let dir = std::env::temp_dir().join(format!(
                "harness-core-edit-{tag}-{}-{id}",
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

    #[test]
    fn sha256_matches_nist_vectors() {
        assert_eq!(
            content_hash(b""),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        );
        assert_eq!(
            content_hash(b"abc"),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
    }

    #[test]
    fn apply_toml_key_update_preserves_comments_and_replaces_multiline_arrays() -> Result<(), Box<dyn std::error::Error>> {
        let raw = "# Top comment\nschema_version = 1\n\n[monitor]\n# Keep this comment\nproject_markers = [\n  \".git\",\n  \"docs\",\n]\nkeep_awake = true # inline comment\n";
        let updated = apply_toml_key_update(raw, "monitor.project_markers", &json!([".git", "Cargo.toml"]))?;
        assert!(updated.contains("# Top comment"));
        assert!(updated.contains("# Keep this comment"));
        assert!(updated.contains("project_markers = [\".git\", \"Cargo.toml\"]"));
        assert!(!updated.contains("\"docs\""));
        let toggled = apply_toml_key_update(&updated, "monitor.keep_awake", &Value::Bool(false))?;
        assert!(toggled.contains("keep_awake = false # inline comment"));
        Ok(())
    }

    #[cfg(unix)]
    #[test]
    fn mutate_fails_closed_on_schema_invalid_existing_harness_toml() -> Result<(), Box<dyn std::error::Error>> {
        use std::os::unix::fs::PermissionsExt;

        let tmp = TempDir::new("invalid-schema")?;
        let cfg_dir = tmp.0.join("cfg");
        fs::create_dir_all(&cfg_dir)?;
        fs::set_permissions(&cfg_dir, fs::Permissions::from_mode(0o700))?;
        let toml_path = cfg_dir.join("harness.toml");
        let bad = "schema_version = 2\n[monitor]\nkeep_awake = false\n";
        fs::write(&toml_path, bad)?;
        fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o600))?;

        let err = mutate_harness_toml_atomic(&cfg_dir, None, |cfg| {
            Ok((
                "monitor.keep_awake".to_string(),
                Value::Bool(!cfg.monitor.keep_awake),
                (),
            ))
        });
        assert!(matches!(err, Err(ConfigEditError::Invalid(_))));
        assert_eq!(fs::read_to_string(&toml_path)?, bad);
        Ok(())
    }

    #[cfg(unix)]
    #[test]
    fn commit_time_cas_rejects_stale_hash_and_serializes_concurrent_toggles() -> Result<(), Box<dyn std::error::Error>> {
        use std::os::unix::fs::PermissionsExt;

        let tmp = TempDir::new("concurrency")?;
        let cfg_dir = tmp.0.join("cfg");
        fs::create_dir_all(&cfg_dir)?;
        fs::set_permissions(&cfg_dir, fs::Permissions::from_mode(0o700))?;

        let toml_path = cfg_dir.join("harness.toml");
        fs::write(&toml_path, "schema_version = 1\n[monitor]\nkeep_awake = true\n")?;
        fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o600))?;

        let h0 = current_harness_toml_hash(&cfg_dir)?.ok_or("expected hash H0")?;

        // Writer 1 advances harness.toml from H0 -> H1 (updating monitor.no_color = true).
        let (_, h1) = update_harness_toml_atomic_checked(
            &cfg_dir,
            "monitor.no_color",
            &Value::Bool(true),
            Some(&h0),
        )?;
        assert_ne!(h0, h1);

        // Writer 2 attempts a stale-hash write with H0 -> must fail closed with Conflict
        // without clobbering monitor.no_color = true.
        let conflict = update_harness_toml_atomic_checked(
            &cfg_dir,
            "monitor.keep_awake",
            &Value::Bool(false),
            Some(&h0),
        );
        assert!(matches!(conflict, Err(ConfigEditError::Conflict { .. })));
        let after_conflict = load_harness_config_from_dir(&cfg_dir);
        assert!(after_conflict.monitor.no_color);
        assert!(after_conflict.monitor.keep_awake);

        // Two concurrent keep_awake toggle calls serialize cleanly under flock:
        // true -> false -> true (net two transitions, zero lost updates).
        let barrier = Arc::new(Barrier::new(2));
        let mut handles = Vec::new();
        for _ in 0..2 {
            let dir = cfg_dir.clone();
            let b = Arc::clone(&barrier);
            handles.push(thread::spawn(move || {
                b.wait();
                mutate_harness_toml_atomic(&dir, None, |cfg| {
                    let next = !cfg.monitor.keep_awake;
                    Ok((
                        "monitor.keep_awake".to_string(),
                        Value::Bool(next),
                        next,
                    ))
                })
            }));
        }

        let mut observed = Vec::new();
        for h in handles {
            let res = h.join().map_err(|_| "worker thread panicked")??;
            observed.push(res.2);
        }
        observed.sort();
        assert_eq!(observed, vec![false, true]);

        let final_cfg = load_harness_config_from_dir(&cfg_dir);
        assert!(final_cfg.monitor.keep_awake);
        assert!(final_cfg.monitor.no_color);

        // Zero leftover .harness.toml.tmp.* files.
        for entry in fs::read_dir(&cfg_dir)? {
            let name = entry?.file_name();
            assert!(
                !name.to_string_lossy().starts_with(".harness.toml.tmp."),
                "leftover temp file: {}",
                name.to_string_lossy()
            );
        }
        Ok(())
    }
}

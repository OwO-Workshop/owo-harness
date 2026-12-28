//! Fail-closed private-file reader and directory safety checks (`policies/security.md` §2–§3, §5).
//!
//! Enforces non-symlink parent directory (not group/world-writable), non-symlink regular target
//! file, strict permission mode, bounded read cap, `O_NOFOLLOW`, and post-open `(dev, ino, uid)`
//! TOCTOU verification in one place for every `owo-harness` Rust binary.

use std::fs::{self, File, Metadata, OpenOptions};
use std::io::{self, Read};
use std::path::Path;

/// Maximum byte size accepted for read-only harness documents and TOML config files (64 KiB).
pub const MAX_DOC_BYTES: usize = 64 * 1024;

/// Maximum byte size accepted for TOML config files as `u64`.
pub const MAX_CONFIG_BYTES: u64 = MAX_DOC_BYTES as u64;

/// Permission bitmask disallowing any group or world access (`0600` strict).
pub const MODE_STRICT_PRIVATE_FORBIDDEN: u32 = 0o077;

/// Permission bitmask disallowing group or world write bits (`0644` / `0755` max).
pub const MODE_NO_GROUP_WORLD_WRITE_FORBIDDEN: u32 = 0o022;

/// Opens a regular file without following a final symlink (`O_NOFOLLOW` on Unix).
pub fn open_nofollow_readonly(path: &Path) -> io::Result<File> {
    let mut opts = OpenOptions::new();
    opts.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.custom_flags(libc::O_NOFOLLOW);
    }
    opts.open(path)
}

/// Returns the effective UID of the calling process on Unix.
#[cfg(unix)]
#[must_use]
pub fn caller_euid() -> u32 {
    // SAFETY: `libc::geteuid()` takes no pointers, cannot fail, and has no memory-safety preconditions.
    unsafe { libc::geteuid() }
}

/// Checks Unix permission bits against `forbidden_bits`; returns `true` when disallowed bits are set.
#[cfg(unix)]
#[must_use]
pub fn has_forbidden_mode_bits(meta: &Metadata, forbidden_bits: u32) -> bool {
    use std::os::unix::fs::PermissionsExt;
    (meta.permissions().mode() & forbidden_bits) != 0
}

#[cfg(not(unix))]
#[must_use]
pub fn has_forbidden_mode_bits(_meta: &Metadata, _forbidden_bits: u32) -> bool {
    false
}

/// Returns `true` on Unix when `opened_meta` matches `lstat_meta`'s `(dev, ino)` and shares
/// `owner_ref_meta`'s UID and the calling process's effective UID.
#[cfg(unix)]
#[must_use]
pub fn same_unix_file_and_owner(
    owner_ref_meta: &Metadata,
    lstat_meta: &Metadata,
    opened_meta: &Metadata,
) -> bool {
    use std::os::unix::fs::MetadataExt;
    let euid = caller_euid();
    lstat_meta.dev() == opened_meta.dev()
        && lstat_meta.ino() == opened_meta.ino()
        && owner_ref_meta.uid() == euid
        && opened_meta.uid() == euid
        && lstat_meta.uid() == euid
}

#[cfg(not(unix))]
#[must_use]
pub fn same_unix_file_and_owner(
    _owner_ref_meta: &Metadata,
    _lstat_meta: &Metadata,
    _opened_meta: &Metadata,
) -> bool {
    true
}

/// Returns `true` on Unix when `opened_meta` matches `lstat_meta`'s `(dev, ino)`.
#[cfg(unix)]
#[must_use]
pub fn same_unix_inode(lstat_meta: &Metadata, opened_meta: &Metadata) -> bool {
    use std::os::unix::fs::MetadataExt;
    lstat_meta.dev() == opened_meta.dev() && lstat_meta.ino() == opened_meta.ino()
}

#[cfg(not(unix))]
#[must_use]
pub fn same_unix_inode(_lstat_meta: &Metadata, _opened_meta: &Metadata) -> bool {
    true
}

/// Ensures `dir` exists as a real, caller-owned, non-symlink, non-group/world-writable directory (`0700` when created).
pub fn ensure_private_dir(dir: &Path) -> Result<(), String> {
    let verify_existing = |meta: &Metadata| -> Result<(), String> {
        if meta.file_type().is_symlink() || !meta.is_dir() {
            return Err("config directory must be a real directory, not a symlink".to_string());
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            if meta.uid() != caller_euid() {
                return Err("config directory is not owned by current user".to_string());
            }
        }
        if has_forbidden_mode_bits(meta, MODE_NO_GROUP_WORLD_WRITE_FORBIDDEN) {
            return Err("config directory is group- or world-writable; expected 0700".to_string());
        }
        Ok(())
    };

    match fs::symlink_metadata(dir) {
        Ok(meta) => verify_existing(&meta),
        Err(err) if err.kind() == io::ErrorKind::NotFound => {
            #[cfg(unix)]
            {
                use std::os::unix::fs::DirBuilderExt;
                fs::DirBuilder::new()
                    .recursive(true)
                    .mode(0o700)
                    .create(dir)
                    .map_err(|e| format!("failed to create config dir: {e}"))?;
            }
            #[cfg(not(unix))]
            {
                fs::create_dir_all(dir)
                    .map_err(|e| format!("failed to create config dir: {e}"))?;
            }
            let meta = fs::symlink_metadata(dir)
                .map_err(|e| format!("failed to stat created config dir: {e}"))?;
            verify_existing(&meta)
        }
        Err(err) => Err(format!("failed to stat config dir: {err}")),
    }
}

/// Fail-closed reader for a private `0600` regular non-symlink TOML config file under `~/.config/owo/`.
///
/// Enforces:
/// - Parent directory exists (if missing -> `Ok(None)`), is non-symlink, caller-owned, regular
///   dir, and not group/world-writable (`mode & 0o022 == 0`).
/// - Target file (if missing -> `Ok(None)`) is non-symlink regular file, strict `0600`
///   (`mode & 0o077 == 0`), and `<= MAX_DOC_BYTES`.
/// - Post-open `O_NOFOLLOW` verification checks regular file, `(dev, ino, uid)` match against
///   `lstat`, parent dir, and `geteuid()`, strict `0600` mode, and bounded UTF-8 read (`<= MAX_DOC_BYTES`).
///   Retries once if a concurrent atomic `rename` swaps the inode between `lstat` and `open`.
pub fn read_private_toml(path: &Path, label: &str) -> Result<Option<String>, String> {
    let parent = path
        .parent()
        .ok_or_else(|| format!("{label} has no parent directory"))?;
    let dir_meta = match fs::symlink_metadata(parent) {
        Ok(meta) => meta,
        Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(err) => return Err(format!("failed to stat {label} parent directory: {err}")),
    };
    if dir_meta.file_type().is_symlink() || !dir_meta.is_dir() {
        return Err(format!(
            "{label} parent directory must be a real non-symlink directory"
        ));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if dir_meta.uid() != caller_euid() {
            return Err(format!(
                "{label} parent directory is not owned by current user"
            ));
        }
    }
    if has_forbidden_mode_bits(&dir_meta, MODE_NO_GROUP_WORLD_WRITE_FORBIDDEN) {
        return Err(format!(
            "{label} parent directory is group- or world-writable; expected 0700"
        ));
    }

    for attempt in 0..2 {
        let lmeta = match fs::symlink_metadata(path) {
            Ok(meta) => meta,
            Err(err) if err.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(err) => return Err(format!("failed to stat {label}: {err}")),
        };
        if lmeta.file_type().is_symlink() || !lmeta.is_file() {
            return Err(format!("{label} must be a regular non-symlink file"));
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = lmeta.permissions().mode() & 0o777;
            if (mode & MODE_STRICT_PRIVATE_FORBIDDEN) != 0 {
                return Err(format!(
                    "{label} has insecure mode {mode:04o}; expected 0600"
                ));
            }
        }
        if lmeta.len() > MAX_CONFIG_BYTES {
            return Err(format!("{label} exceeds {MAX_DOC_BYTES}-byte cap"));
        }

        let file =
            open_nofollow_readonly(path).map_err(|err| format!("failed to open {label}: {err}"))?;
        let fmeta = file
            .metadata()
            .map_err(|err| format!("failed to stat open {label}: {err}"))?;
        if !fmeta.is_file() {
            return Err(format!("{label} must be a regular file"));
        }
        if !same_unix_inode(&lmeta, &fmeta) && attempt == 0 {
            continue;
        }
        if !same_unix_file_and_owner(&dir_meta, &lmeta, &fmeta) {
            return Err(format!("{label} failed TOCTOU inode/owner verification"));
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fmeta.permissions().mode() & 0o777;
            if (mode & MODE_STRICT_PRIVATE_FORBIDDEN) != 0 {
                return Err(format!(
                    "{label} has insecure mode {mode:04o}; expected 0600"
                ));
            }
        }
        if fmeta.len() > MAX_CONFIG_BYTES {
            return Err(format!("{label} exceeds {MAX_DOC_BYTES}-byte cap"));
        }

        let mut raw = Vec::new();
        file.take(MAX_CONFIG_BYTES + 1)
            .read_to_end(&mut raw)
            .map_err(|err| format!("failed to read {label}: {err}"))?;
        if raw.len() > MAX_DOC_BYTES {
            return Err(format!("{label} exceeds {MAX_DOC_BYTES}-byte cap"));
        }
        return String::from_utf8(raw)
            .map(Some)
            .map_err(|err| format!("{label} is not valid UTF-8: {err}"));
    }

    Err(format!("{label} changed concurrently during read"))
}

/// Reads a regular, non-symlink file bounded by `max_bytes` whose Unix permissions have none of
/// `forbidden_mode_bits` set, with `O_NOFOLLOW` and post-open `(dev, ino)` verification.
#[must_use]
pub fn read_bounded_regular_file(
    path: &Path,
    max_bytes: u64,
    forbidden_mode_bits: u32,
) -> Option<(String, Metadata)> {
    let lmeta = fs::symlink_metadata(path).ok()?;
    if lmeta.file_type().is_symlink() || !lmeta.is_file() || lmeta.len() > max_bytes {
        return None;
    }
    if has_forbidden_mode_bits(&lmeta, forbidden_mode_bits) {
        return None;
    }
    let file = open_nofollow_readonly(path).ok()?;
    let fmeta = file.metadata().ok()?;
    if !fmeta.is_file()
        || !same_unix_inode(&lmeta, &fmeta)
        || fmeta.len() > max_bytes
        || has_forbidden_mode_bits(&fmeta, forbidden_mode_bits)
    {
        return None;
    }
    let mut raw = Vec::new();
    file.take(max_bytes.saturating_add(1))
        .read_to_end(&mut raw)
        .ok()?;
    if (raw.len() as u64) > max_bytes {
        return None;
    }
    let body = String::from_utf8(raw).ok()?;
    Some((body, fmeta))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU64, Ordering};

    static NEXT_ID: AtomicU64 = AtomicU64::new(1);

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(tag: &str) -> io::Result<Self> {
            let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
            let dir = std::env::temp_dir().join(format!(
                "harness-core-fs-{tag}-{}-{id}",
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
    fn read_private_toml_enforces_0600_parent_dir_symlinks_and_size() -> Result<(), Box<dyn std::error::Error>> {
        use std::os::unix::fs::{PermissionsExt, symlink};

        let tmp = TempDir::new("strict")?;
        let cfg_dir = tmp.0.join("cfg");
        fs::create_dir_all(&cfg_dir)?;
        fs::set_permissions(&cfg_dir, fs::Permissions::from_mode(0o700))?;
        let file = cfg_dir.join("harness.toml");

        // Missing returns Ok(None).
        assert_eq!(read_private_toml(&file, "harness.toml")?, None);

        // Valid 0600 returns Ok(Some).
        fs::write(&file, "schema_version = 1\n")?;
        fs::set_permissions(&file, fs::Permissions::from_mode(0o600))?;
        assert_eq!(
            read_private_toml(&file, "harness.toml")?.as_deref(),
            Some("schema_version = 1\n")
        );

        // 0644 fails closed.
        fs::set_permissions(&file, fs::Permissions::from_mode(0o644))?;
        assert!(read_private_toml(&file, "harness.toml").is_err());

        // Group-writable parent dir fails closed even when file is 0600.
        fs::set_permissions(&file, fs::Permissions::from_mode(0o600))?;
        fs::set_permissions(&cfg_dir, fs::Permissions::from_mode(0o720))?;
        assert!(read_private_toml(&file, "harness.toml").is_err());
        fs::set_permissions(&cfg_dir, fs::Permissions::from_mode(0o700))?;

        // Symlinked file fails closed.
        let real = tmp.0.join("real.toml");
        fs::write(&real, "schema_version = 1\n")?;
        fs::set_permissions(&real, fs::Permissions::from_mode(0o600))?;
        fs::remove_file(&file)?;
        symlink(&real, &file)?;
        assert!(read_private_toml(&file, "harness.toml").is_err());

        // Oversized (> 64 KiB) fails closed.
        fs::remove_file(&file)?;
        fs::write(&file, "x".repeat(MAX_DOC_BYTES + 1))?;
        fs::set_permissions(&file, fs::Permissions::from_mode(0o600))?;
        assert!(read_private_toml(&file, "harness.toml").is_err());
        Ok(())
    }
}

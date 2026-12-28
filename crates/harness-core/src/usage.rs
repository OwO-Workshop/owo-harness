//! Single canonical usage TSV parser, staleness threshold, and fail-closed reader shared by
//! `owo-monitor` and `owo-harness-mcp`.

use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::fs_guard::{MODE_NO_GROUP_WORLD_WRITE_FORBIDDEN, read_bounded_regular_file};
use crate::paths::{has_unsafe_path_component, is_secret_path};

/// Canonical age threshold (seconds) beyond which cached plan-usage telemetry is marked stale.
/// Shared across `owo-monitor` and `owo-harness-mcp` so both agree identically on freshness.
pub const USAGE_STALE_SECS: i64 = 1800;

/// Maximum accepted size for the 6-column usage TSV file (`RULE-025`).
pub const MAX_USAGE_TSV_BYTES: u64 = 4096;

/// Maximum Unicode scalar values retained for usage reset countdown strings (`"6d8h"`, `"3h36m"`).
pub const MAX_RESET_LABEL_CHARS: usize = 32;

/// Canonical plan-usage summary parsed from `$OWO_HOME/cache/usage.txt` (or configured `usage_tsv_path`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct UsageSummary {
    /// Unix timestamp (seconds) recorded in column 0 of the usage TSV row.
    pub epoch: Option<i64>,
    /// Five-hour quota utilization percentage (`0.0..=100.0`), when present and finite.
    pub five_hour_pct: Option<f32>,
    /// Sanitized five-hour reset countdown string (capped to [`MAX_RESET_LABEL_CHARS`]).
    pub five_hour_reset: Option<String>,
    /// Seven-day quota utilization percentage (`0.0..=100.0`), when present and finite.
    pub seven_day_pct: Option<f32>,
    /// Sanitized seven-day reset countdown string (capped to [`MAX_RESET_LABEL_CHARS`]).
    pub seven_day_reset: Option<String>,
    /// Signed usage pace delta from column 5, when present and valid `i32`.
    pub pace: Option<i32>,
    /// Whether `epoch` is missing or older than [`USAGE_STALE_SECS`] relative to `now_epoch`.
    pub stale: bool,
}

/// Returns `true` when `epoch` is missing or older than [`USAGE_STALE_SECS`] relative to `now_epoch`.
#[must_use]
pub const fn is_usage_stale(epoch: Option<i64>, now_epoch: i64) -> bool {
    match epoch {
        Some(ts) => now_epoch.saturating_sub(ts) > USAGE_STALE_SECS,
        None => true,
    }
}

/// Collapses runs of control/whitespace characters into single ASCII spaces and trims ends.
#[must_use]
pub fn collapse_single_line(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len().min(160));
    let mut prev_space = true;
    for ch in raw.chars() {
        if ch.is_control() || ch.is_whitespace() {
            if !prev_space {
                out.push(' ');
                prev_space = true;
            }
        } else {
            out.push(ch);
            prev_space = false;
        }
    }
    if out.ends_with(' ') {
        out.pop();
    }
    out
}

/// Sanitizes a usage reset countdown label, collapsing whitespace, stripping `"--"`,
/// and bounding to [`MAX_RESET_LABEL_CHARS`] Unicode scalar values.
#[must_use]
pub fn sanitize_reset_label(raw: &str) -> Option<String> {
    let clean = collapse_single_line(raw);
    if clean.is_empty() || clean == "--" {
        return None;
    }
    Some(clean.chars().take(MAX_RESET_LABEL_CHARS).collect())
}

/// Reads and parses a 6-column usage TSV file fail-closed:
/// refuses `..` traversal, `RULE-036` secret paths (including via intermediate directory symlinks),
/// symlinks, non-regular files, oversized files (`> 4096 B`), group/world-writable files, and TOCTOU swaps.
#[must_use]
pub fn read_usage_summary(path: &Path, now_epoch: i64) -> Option<UsageSummary> {
    if has_unsafe_path_component(path) || is_secret_path(path) {
        return None;
    }
    let canonical = std::fs::canonicalize(path).ok()?;
    if is_secret_path(&canonical) {
        return None;
    }
    let (raw, _) = read_bounded_regular_file(
        path,
        MAX_USAGE_TSV_BYTES,
        MODE_NO_GROUP_WORLD_WRITE_FORBIDDEN,
    )?;
    parse_usage_summary(&raw, now_epoch)
}

/// Parses the first non-empty 6-column TSV row:
/// `<epoch>\t<5h %>\t<5h reset>\t<7d %>\t<7d reset>\t<pace>`.
///
/// Requires at least 6 tab-separated columns and a valid `i64` epoch; rejects truncated `< 6`
/// column rows and non-integer epochs with `None`.
#[must_use]
pub fn parse_usage_summary(raw: &str, now_epoch: i64) -> Option<UsageSummary> {
    let line = raw.lines().find(|l| !l.trim().is_empty())?;
    let trimmed_line = line.trim_end_matches(['\r', '\n']);
    let cols: Vec<&str> = trimmed_line.split('\t').collect();
    if cols.len() < 6 {
        return None;
    }
    let epoch = cols[0].trim().parse::<i64>().ok()?;
    let five_hour_pct = cols[1]
        .trim()
        .parse::<f32>()
        .ok()
        .filter(|v| v.is_finite());
    let five_hour_reset = sanitize_reset_label(cols[2]);
    let seven_day_pct = cols[3]
        .trim()
        .parse::<f32>()
        .ok()
        .filter(|v| v.is_finite());
    let seven_day_reset = sanitize_reset_label(cols[4]);
    let pace = cols[5].trim().parse::<i32>().ok();
    let stale = is_usage_stale(Some(epoch), now_epoch);

    Some(UsageSummary {
        epoch: Some(epoch),
        five_hour_pct,
        five_hour_reset,
        seven_day_pct,
        seven_day_reset,
        pace,
        stale,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::paths::resolve_usage_tsv_path;
    use std::fs;
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU64, Ordering};

    static NEXT_ID: AtomicU64 = AtomicU64::new(1);

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(tag: &str) -> std::io::Result<Self> {
            let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
            let dir = std::env::temp_dir().join(format!(
                "harness-core-usage-{tag}-{}-{id}",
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
    fn rejects_truncated_rows_and_unifies_staleness_and_secret_paths() -> Result<(), Box<dyn std::error::Error>> {
        // < 6-column truncated row returns None (never Some).
        assert_eq!(parse_usage_summary("1700000000\t25\t2h\n", 1_700_000_100), None);
        assert_eq!(parse_usage_summary("bad-epoch\t25\t2h\t10\t4d\t+1\n", 1_700_000_100), None);

        // Valid 6-column row aged 600s uses canonical USAGE_STALE_SECS (1800 -> fresh).
        let row = "1700000000\t25\t2h\t10\t--\t+1\n";
        let at_600 = parse_usage_summary(row, 1_700_000_600).ok_or("expected valid row")?;
        assert_eq!(at_600.epoch, Some(1_700_000_000));
        assert_eq!(at_600.five_hour_pct, Some(25.0));
        assert_eq!(at_600.five_hour_reset.as_deref(), Some("2h"));
        assert_eq!(at_600.seven_day_pct, Some(10.0));
        assert_eq!(at_600.seven_day_reset, None); // "--" stripped
        assert_eq!(at_600.pace, Some(1));
        assert!(!at_600.stale);

        let at_1801 = parse_usage_summary(row, 1_700_001_801).ok_or("expected stale row")?;
        assert!(at_1801.stale);

        // Leading blank lines skipped; oversized reset labels capped.
        let padded = format!("\n\n1700000000\t12\t{}\t34\t5d\t\n", "x".repeat(100));
        let parsed = parse_usage_summary(&padded, 1_700_000_010).ok_or("expected padded row")?;
        assert_eq!(
            parsed.five_hour_reset.as_deref().map(str::len),
            Some(MAX_RESET_LABEL_CHARS)
        );
        assert_eq!(parsed.pace, None);

        // RULE-036 secret path refused on both resolve and read.
        let tmp = TempDir::new("secret")?;
        let owo = tmp.0.join("owo");
        fs::create_dir_all(owo.join("credentials"))?;
        let secret_file = owo.join("credentials/usage.tsv");
        fs::write(&secret_file, row)?;
        assert_eq!(
            resolve_usage_tsv_path(
                Some("${OWO_HOME}/credentials/usage.tsv"),
                Some(&owo),
                Some(&tmp.0),
            ),
            Some(owo.join("cache/usage.txt"))
        );
        assert_eq!(read_usage_summary(&secret_file, 1_700_000_100), None);

        // Intermediate directory symlink pointing into credentials/ is also refused fail-closed.
        #[cfg(unix)]
        {
            use std::os::unix::fs::{PermissionsExt, symlink};
            fs::set_permissions(&secret_file, fs::Permissions::from_mode(0o600))?;
            let link_dir = owo.join("cache-link");
            symlink(owo.join("credentials"), &link_dir)?;
            assert_eq!(
                read_usage_summary(&link_dir.join("usage.tsv"), 1_700_000_100),
                None
            );
        }
        Ok(())
    }
}

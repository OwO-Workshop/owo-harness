//! Thin `owo-monitor` configuration facade delegating TOML/path/machine.env logic to `harness_core`.

#[cfg(test)]
use std::path::Path;
use std::path::PathBuf;

pub(crate) use harness_core::config::{
    HarnessConfig, MachineConfig, load_harness_config_from_dir, load_machine_config,
};
pub(crate) use harness_core::paths::{
    display_root_label, resolve_config_dir, resolve_owo_cli_bin, resolve_owo_home,
    resolve_projects_dir,
};

#[cfg(test)]
pub(crate) use harness_core::config::{
    MonitorConfig, decode_harness_toml, load_harness_config, parse_machine_env,
};
#[cfg(test)]
pub(crate) use harness_core::paths::{resolve_owo_cli_bin_with, resolve_owo_home_from_config};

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

/// Resolves the agent usage TSV path from `[monitor].usage_tsv_path`, expanding `${OWO_HOME}` and `~`
/// while refusing `..` traversal and `RULE-036` secret paths via `harness_core`.
#[cfg(test)]
pub(crate) fn resolve_usage_tsv_path(
    configured: Option<&str>,
    owo_home: Option<&Path>,
    home: &Path,
) -> Option<PathBuf> {
    harness_core::paths::resolve_usage_tsv_path(configured, owo_home, Some(home))
}

#[cfg(test)]
pub(crate) fn resolve_owo_home_from(
    owo_home: Option<&std::ffi::OsStr>,
    home: Option<&std::ffi::OsStr>,
) -> Option<PathBuf> {
    resolve_owo_home_from_config(owo_home, None, home)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{find_projects, read_usage};
    use harness_core::fs_guard::MAX_CONFIG_BYTES;
    use std::env;
    use std::fs;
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

    fn decode_or_default(raw: &str) -> HarnessConfig {
        decode_harness_toml(raw)
            .map(|d| d.config)
            .unwrap_or_default()
    }

    #[test]
    fn decodes_valid_harness_toml_workspace_and_monitor_fields() {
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
        let cfg = decode_or_default(sample);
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

        let dotted = "schema_version = 1\nworkspace.owo_home = '/srv/owo'\nmonitor.skip_keep_awake_in_mux = false\nmonitor.refresh_interval_ms = 250\n";
        let dotted_cfg = decode_or_default(dotted);
        assert_eq!(dotted_cfg.workspace.owo_home.as_deref(), Some("/srv/owo"));
        assert!(!dotted_cfg.monitor.skip_keep_awake_in_mux);
        assert_eq!(dotted_cfg.monitor.refresh_interval_ms, 250);
    }

    #[test]
    fn rejects_missing_or_wrong_schema_version_and_out_of_range_fields() {
        assert_eq!(
            decode_or_default("[monitor]\nkeep_awake = false\nrefresh_interval_ms = 500\n"),
            HarnessConfig::default()
        );
        assert_eq!(
            decode_or_default("schema_version = 2\n[monitor]\nkeep_awake = false\n"),
            HarnessConfig::default()
        );
        assert_eq!(
            decode_or_default("schema_version = \"1\"\n[monitor]\nkeep_awake = false\n"),
            HarnessConfig::default()
        );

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
        assert_eq!(decode_or_default(out_of_range), HarnessConfig::default());

        let too_high = "schema_version = 1\n[monitor]\nrefresh_interval_ms = 10001\ndisk_scan_interval_mins = 4\nsession_scan_interval_secs = 301\n";
        assert_eq!(decode_or_default(too_high), HarnessConfig::default());

        let too_many_markers = format!(
            "schema_version = 1\n[monitor]\nproject_markers = [{}]\n",
            (0..17)
                .map(|i| format!("\"m{i}\""))
                .collect::<Vec<_>>()
                .join(", ")
        );
        assert_eq!(
            decode_or_default(&too_many_markers).monitor.project_markers,
            MonitorConfig::default().project_markers
        );

        let empty_markers = "schema_version = 1\n[monitor]\nproject_markers = []\n";
        assert!(decode_or_default(empty_markers).monitor.project_markers.is_empty());

        let traversal = "schema_version = 1\n[workspace]\nowo_home = \"../escape\"\nprojects_dir = \"~/a/../b\"\n[monitor]\nusage_tsv_path = \"${OWO_HOME}/../secret\"\n";
        assert_eq!(decode_or_default(traversal), HarnessConfig::default());

        let array_table = "schema_version = 1\n[monitor]\nrefresh_interval_ms = 500\n[[other]]\nkeep_awake = false\nrefresh_interval_ms = 250\n";
        let at_cfg = decode_or_default(array_table);
        assert_eq!(at_cfg.monitor.refresh_interval_ms, 500);
        assert!(at_cfg.monitor.keep_awake);

        for line in [
            "auto_execute_in_zone_b = true\n",
            "auto_execute_in_zone_b = false\n",
            "",
        ] {
            assert_eq!(
                decode_or_default(&format!(
                    "schema_version = 1\n[workspace]\n{line}[monitor]\nrefresh_interval_ms = 500\n"
                ))
                .monitor
                .refresh_interval_ms,
                500
            );
        }
        assert_eq!(
            decode_or_default(
                "schema_version = 1\n[workspace]\nauto_execute_in_zone_b = \"yes\"\n[monitor]\nrefresh_interval_ms = 500\n"
            ),
            HarnessConfig::default()
        );
    }

    #[test]
    fn resolves_harness_config_env_precedence_and_usage_path() -> TestResult {
        let root = TempDirGuard::new("harness-precedence")?;
        let home = root.path();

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
        // RULE-036 secret path falls back to default usage path in owo-monitor too.
        assert_eq!(
            resolve_usage_tsv_path(Some("${OWO_HOME}/credentials/usage.tsv"), Some(&owo), home),
            Some(owo.join("cache/usage.txt"))
        );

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
    fn read_usage_enforces_symlinks_permissions_secret_paths_and_size() -> TestResult {
        use std::os::unix::fs::{PermissionsExt, symlink};

        let root = TempDirGuard::new("usage-sec")?;
        let valid = root.path().join("usage.txt");
        fs::write(&valid, "1700000000\t32\t3h\t5\t6d\t+4\n")?;
        fs::set_permissions(&valid, fs::Permissions::from_mode(0o600))?;
        let parsed = read_usage(Some(&valid)).ok_or("expected valid 0600 usage TSV to parse")?;
        assert_eq!(parsed.epoch, Some(1_700_000_000));
        assert_eq!(parsed.five_hour_pct, Some(32.0));

        // RULE-036 secret path refused fail-closed.
        let secret_dir = root.path().join("credentials");
        fs::create_dir_all(&secret_dir)?;
        let secret_usage = secret_dir.join("usage.txt");
        fs::write(&secret_usage, "1700000000\t32\t3h\t5\t6d\t+4\n")?;
        fs::set_permissions(&secret_usage, fs::Permissions::from_mode(0o600))?;
        assert_eq!(read_usage(Some(&secret_usage)), None);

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
    fn load_harness_config_enforces_0600_permissions_symlinks_and_size() -> TestResult {
        use std::os::unix::fs::{PermissionsExt, symlink};

        let root = TempDirGuard::new("harness-sec")?;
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

        // 0644 fails closed (reconciled strict 0600 across monitor, mcp, and artifact.sh).
        fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o644))?;
        assert_eq!(load_harness_config(root.path()), HarnessConfig::default());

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
            "x".repeat((MAX_CONFIG_BYTES as usize) + 64)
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

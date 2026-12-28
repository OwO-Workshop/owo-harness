//! One-shot JSON telemetry snapshot collector and `serde_json` serializer (`--snapshot`).

use std::collections::HashMap;
use std::env;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, SystemTime};

use harness_core::config_edit::content_hash;
use harness_core::usage::{USAGE_STALE_SECS, UsageSummary};
use serde::Serialize;
use sysinfo::{Disks, ProcessesToUpdate, System};

#[cfg(target_os = "macos")]
use crate::macos;
use crate::sessions::{self, scan_sessions};
use crate::{
    DirUsage, MIN_NET_RATE_BPS, SiliconMetrics, compute_net_rates, find_projects, is_ai, name_of,
    parse_du, probe_mux_keep_alive_active, read_usage, sample_net_bytes, should_skip_keep_awake,
};

/// Maximum number of top memory or network process rows included in `--snapshot`.
const MAX_SNAPSHOT_PROCESSES: usize = 20;

/// Maximum wall-clock budget for `du -sk` during `--snapshot` so cold 500G trees never hang.
const SNAPSHOT_DU_TIMEOUT: Duration = Duration::from_secs(2);

/// Aggregated per-process resident memory row for `--snapshot`.
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct ProcessMemEntry {
    pub(crate) name: String,
    pub(crate) rss_bytes: u64,
    pub(crate) share_pct: f32,
}

/// Per-process network throughput row for `--snapshot` with AI process flag.
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct ProcessNetEntry {
    pub(crate) pid: u32,
    pub(crate) name: String,
    pub(crate) rx_bps: f64,
    pub(crate) tx_bps: f64,
    pub(crate) is_ai: bool,
}

/// Aggregated network telemetry payload for `--snapshot`.
#[derive(Clone, Debug, Default, PartialEq)]
pub(crate) struct NetworkSnapshot {
    pub(crate) total_rx_bps: f64,
    pub(crate) total_tx_bps: f64,
    pub(crate) processes: Vec<ProcessNetEntry>,
}

/// Collects a one-shot machine and agent telemetry snapshot formatted as JSON.
pub(crate) fn collect_snapshot_json(
    usage_tsv_path: Option<&Path>,
    harness: &crate::config::HarnessConfig,
    machine: &crate::config::MachineConfig,
    home: &Path,
    projects_dir: &Path,
    config_dir: Option<&Path>,
) -> String {
    let session_logs_glob = machine.session_logs_glob.as_deref();
    let project_markers = &harness.monitor.project_markers;
    let ai_keywords = &machine.ai_process_keywords;
    let keep_awake_enabled = harness.monitor.keep_awake;
    let skip_keep_awake_in_mux = harness.monitor.skip_keep_awake_in_mux;
    let mut sys = System::new();
    sys.refresh_cpu_all();
    sys.refresh_memory();
    sys.refresh_processes(ProcessesToUpdate::All, true);

    let net_before = sample_net_bytes();
    let sample_start = Instant::now();

    #[cfg(target_os = "macos")]
    let mut sampler = {
        let mut s = macos::IoReportSampler::new();
        if let Some(ref mut inner) = s {
            let _ = inner.sample();
        }
        s
    };

    std::thread::sleep(Duration::from_millis(100));
    sys.refresh_cpu_all();
    sys.refresh_memory();
    sys.refresh_processes(ProcessesToUpdate::All, true);

    let net_after = sample_net_bytes();
    let net_dt = sample_start.elapsed().as_secs_f64().max(0.001);
    let net_rates = compute_net_rates(&net_before, &net_after, net_dt);

    #[cfg(target_os = "macos")]
    let silicon = match sampler.as_mut().and_then(macos::IoReportSampler::sample) {
        Some(m) => m,
        None => SiliconMetrics {
            compressed_mem_bytes: macos::mach_vm_stats().map(|vm| vm.compressed_bytes),
            ..SiliconMetrics::default()
        },
    };
    #[cfg(not(target_os = "macos"))]
    let silicon = SiliconMetrics::default();

    let per_core_pct: Vec<f32> = sys.cpus().iter().map(sysinfo::Cpu::cpu_usage).collect();
    let memory_by_process = collect_memory_by_process(&sys);
    let (disk_by_project, disk_status) = collect_disk_by_project_bounded(projects_dir, project_markers);
    let network = collect_network_snapshot(&sys, &net_rates, ai_keywords);
    let keep_awake = detect_keep_awake_state(
        keep_awake_enabled,
        skip_keep_awake_in_mux,
        harness.workspace.owo_home.as_deref(),
    );

    let disks = Disks::new_with_refreshed_list();
    let disk_entries: Vec<(String, u64, u64)> = disks
        .list()
        .iter()
        .map(|d| {
            (
                d.mount_point().to_string_lossy().into_owned(),
                d.total_space(),
                d.available_space(),
            )
        })
        .collect();

    let usage = read_usage(usage_tsv_path);
    let (usage_status, last_confirmed_epoch) = classify_usage(usage_tsv_path, usage.as_ref());
    let sessions_configured = session_logs_glob.is_some();
    let active_sessions = session_logs_glob
        .map(|glob| scan_sessions(glob, home))
        .unwrap_or_default();

    let now_epoch = SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let sources = SnapshotSources {
        usage_status,
        usage_last_confirmed_epoch: last_confirmed_epoch,
        sessions_status: if sessions_configured { "ok" } else { "unconfigured" },
        sessions_configured,
        sessions_last_scan_epoch: now_epoch,
        disk_status: disk_status.as_str(),
        config_revision: harness_config_revision(config_dir),
    };

    format_snapshot_json(
        now_epoch,
        sys.global_cpu_usage(),
        &per_core_pct,
        sys.total_memory(),
        sys.used_memory(),
        sys.total_swap(),
        sys.used_swap(),
        &memory_by_process,
        &silicon,
        &disk_entries,
        &disk_by_project,
        &network,
        keep_awake,
        usage.as_ref(),
        &active_sessions,
        &sources,
    )
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum DiskScanStatus {
    Ok,
    TimedOut,
    Unavailable,
}

impl DiskScanStatus {
    const fn as_str(self) -> &'static str {
        match self {
            Self::Ok => "ok",
            Self::TimedOut => "timed_out",
            Self::Unavailable => "unavailable",
        }
    }
}

pub(crate) struct SnapshotSources {
    usage_status: &'static str,
    usage_last_confirmed_epoch: Option<i64>,
    sessions_status: &'static str,
    sessions_configured: bool,
    sessions_last_scan_epoch: u64,
    disk_status: &'static str,
    config_revision: String,
}

fn classify_usage(
    path: Option<&Path>,
    usage: Option<&UsageSummary>,
) -> (&'static str, Option<i64>) {
    let Some(path) = path else {
        return ("missing", None);
    };
    match std::fs::symlink_metadata(path) {
        Err(_) => ("missing", None),
        Ok(_) => match usage {
            None => ("unreadable", None),
            Some(summary) if summary.stale => ("stale", summary.epoch),
            Some(summary) => ("ok", summary.epoch),
        },
    }
}

fn harness_config_revision(config_dir: Option<&Path>) -> String {
    let Some(dir) = config_dir else {
        return "default".to_string();
    };
    let path = dir.join("harness.toml");
    match std::fs::read(&path) {
        Ok(bytes) => content_hash(&bytes),
        Err(_) => "default".to_string(),
    }
}

fn collect_memory_by_process(sys: &System) -> Vec<ProcessMemEntry> {
    let total = sys.total_memory();
    let mut by_name: HashMap<String, u64> = HashMap::new();
    #[cfg(target_os = "macos")]
    for (pid, proc_info) in sys.processes() {
        let rss = macos::mach_proc_task_info(pid.as_u32())
            .map_or_else(|| proc_info.memory(), |ti| ti.resident_bytes);
        *by_name.entry(name_of(proc_info)).or_default() += rss;
    }
    #[cfg(not(target_os = "macos"))]
    for proc_info in sys.processes().values() {
        *by_name.entry(name_of(proc_info)).or_default() += proc_info.memory();
    }
    let mut top: Vec<(String, u64)> = by_name.into_iter().collect();
    top.sort_by_key(|(_, mem_bytes)| std::cmp::Reverse(*mem_bytes));
    top.into_iter()
        .take(MAX_SNAPSHOT_PROCESSES)
        .map(|(name, rss_bytes)| {
            let share_pct = if total > 0 {
                (rss_bytes as f64 / total as f64 * 100.0) as f32
            } else {
                0.0
            };
            ProcessMemEntry {
                name,
                rss_bytes,
                share_pct,
            }
        })
        .collect()
}

fn collect_network_snapshot(
    sys: &System,
    rates: &HashMap<u32, (f64, f64)>,
    ai_keywords: &[String],
) -> NetworkSnapshot {
    let (total_rx_bps, total_tx_bps) = rates
        .values()
        .fold((0.0, 0.0), |acc, r| (acc.0 + r.0, acc.1 + r.1));
    let mut procs: Vec<ProcessNetEntry> = sys
        .processes()
        .values()
        .filter_map(|proc_info| {
            let pid = proc_info.pid().as_u32();
            let (rx_bps, tx_bps) = rates.get(&pid).copied().unwrap_or((0.0, 0.0));
            if rx_bps + tx_bps <= MIN_NET_RATE_BPS {
                return None;
            }
            Some(ProcessNetEntry {
                pid,
                name: name_of(proc_info),
                rx_bps,
                tx_bps,
                is_ai: is_ai(proc_info, ai_keywords),
            })
        })
        .collect();
    procs.sort_by(|a, b| (b.rx_bps + b.tx_bps).total_cmp(&(a.rx_bps + a.tx_bps)));
    procs.truncate(MAX_SNAPSHOT_PROCESSES);
    NetworkSnapshot {
        total_rx_bps,
        total_tx_bps,
        processes: procs,
    }
}

fn collect_disk_by_project_bounded(root: &Path, markers: &[String]) -> (DirUsage, DiskScanStatus) {
    let mut projects: Vec<PathBuf> = Vec::new();
    find_projects(root, 0, markers, &mut projects);
    if projects.is_empty() {
        return (Vec::new(), DiskScanStatus::Ok);
    }
    let root_str = root.to_string_lossy().into_owned();
    let Ok(mut child) = Command::new("du")
        .args(["-s", "-k", "--"])
        .args(projects.iter().map(|p| p.as_os_str()))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
    else {
        return (Vec::new(), DiskScanStatus::Unavailable);
    };

    let stdout_handle = child.stdout.take().map(|stdout| {
        std::thread::spawn(move || {
            let mut buf = String::new();
            let _ = stdout.take(256 * 1024).read_to_string(&mut buf);
            buf
        })
    });

    let deadline = Instant::now() + SNAPSHOT_DU_TIMEOUT;
    loop {
        match child.try_wait() {
            Ok(Some(_)) => break,
            Ok(None) => {
                if Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    if let Some(handle) = stdout_handle {
                        let _ = handle.join();
                    }
                    return (Vec::new(), DiskScanStatus::TimedOut);
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            Err(_) => return (Vec::new(), DiskScanStatus::Unavailable),
        }
    }

    let buf = stdout_handle
        .and_then(|handle| handle.join().ok())
        .unwrap_or_default();
    let mut usage = parse_du(&buf, &root_str);
    usage.sort_by_key(|(_, bytes_used)| std::cmp::Reverse(*bytes_used));
    (usage, DiskScanStatus::Ok)
}

fn detect_keep_awake_state(
    keep_awake_enabled: bool,
    skip_in_mux: bool,
    config_owo_home: Option<&str>,
) -> &'static str {
    if !keep_awake_enabled {
        return "Inactive";
    }
    let term_program = env::var("TERM_PROGRAM").ok();
    let is_ssh = ["SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY"]
        .iter()
        .any(|key| env::var_os(key).is_some_and(|value| !value.is_empty()));
    if should_skip_keep_awake(
        term_program.as_deref(),
        skip_in_mux,
        is_ssh,
        || probe_mux_keep_alive_active(config_owo_home),
    ) {
        "Mux"
    } else if cfg!(target_os = "macos") {
        "Native"
    } else {
        "Inactive"
    }
}

fn round2_f32(val: f32) -> Option<f64> {
    val.is_finite()
        .then(|| ((f64::from(val) * 100.0).round()) / 100.0)
}

fn round2_f64(val: f64) -> Option<f64> {
    val.is_finite()
        .then(|| (val * 100.0).round() / 100.0)
        .filter(|r| r.is_finite())
}

#[derive(Serialize)]
struct SnapshotPayload<'a> {
    source: &'static str,
    version: &'static str,
    timestamp_epoch: u64,
    keep_awake: &'a str,
    cpu: CpuPayload,
    memory: MemoryPayload,
    memory_by_process: Vec<ProcessMemPayload<'a>>,
    apple_silicon: AppleSiliconPayload,
    disks: Vec<DiskPayload<'a>>,
    disk_by_project: Vec<ProjectDiskPayload<'a>>,
    network: NetworkPayload<'a>,
    agent_usage: Option<AgentUsagePayload<'a>>,
    active_sessions: Vec<SessionPayload<'a>>,
    sources: SourcesPayload<'a>,
    config_revision: &'a str,
}

#[derive(Serialize)]
struct SourcesPayload<'a> {
    usage: UsageSourcePayload,
    sessions: SessionsSourcePayload,
    disk_by_project: DiskSourcePayload<'a>,
    config_revision: &'a str,
}

#[derive(Serialize)]
struct UsageSourcePayload {
    status: &'static str,
    last_confirmed_epoch: Option<i64>,
    stale_after_secs: i64,
}

#[derive(Serialize)]
struct SessionsSourcePayload {
    status: &'static str,
    configured: bool,
    last_scan_epoch: u64,
}

#[derive(Serialize)]
struct DiskSourcePayload<'a> {
    status: &'a str,
}

#[derive(Serialize)]
struct CpuPayload {
    global_pct: Option<f64>,
    cores: usize,
    per_core_pct: Vec<Option<f64>>,
}

#[derive(Serialize)]
struct MemoryPayload {
    total_bytes: u64,
    used_bytes: u64,
    swap_total_bytes: u64,
    swap_used_bytes: u64,
    compressed_bytes: Option<u64>,
}

#[derive(Serialize)]
struct ProcessMemPayload<'a> {
    name: &'a str,
    rss_bytes: u64,
    share_pct: Option<f64>,
}

#[derive(Serialize)]
struct AppleSiliconPayload {
    e_cluster_pct: Option<f64>,
    p_cluster_pct: Option<f64>,
    gpu_pct: Option<f64>,
    cpu_watts: Option<f64>,
    gpu_watts: Option<f64>,
    ane_watts: Option<f64>,
}

#[derive(Serialize)]
struct DiskPayload<'a> {
    mount: &'a str,
    total_bytes: u64,
    available_bytes: u64,
}

#[derive(Serialize)]
struct ProjectDiskPayload<'a> {
    project: &'a str,
    bytes: u64,
}

#[derive(Serialize)]
struct NetworkPayload<'a> {
    total_rx_bps: Option<f64>,
    total_tx_bps: Option<f64>,
    processes: Vec<ProcessNetPayload<'a>>,
}

#[derive(Serialize)]
struct ProcessNetPayload<'a> {
    pid: u32,
    name: &'a str,
    rx_bps: Option<f64>,
    tx_bps: Option<f64>,
    is_ai: bool,
}

#[derive(Serialize)]
struct AgentUsagePayload<'a> {
    epoch: Option<i64>,
    five_hour_pct: Option<f64>,
    five_hour_reset: Option<&'a str>,
    seven_day_pct: Option<f64>,
    seven_day_reset: Option<&'a str>,
    pace: Option<i32>,
    stale: bool,
}

#[derive(Serialize)]
struct SessionPayload<'a> {
    age_secs: i64,
    tokens: u64,
    cwd: &'a str,
    label: &'a str,
}

/// Formats a telemetry snapshot as a compact, valid JSON object using `serde_json`.
// Why: takes independent borrowed slices/metrics directly from `collect_snapshot_json` without allocating an intermediate wrapper struct.
#[allow(clippy::too_many_arguments)]
pub(crate) fn format_snapshot_json(
    timestamp_epoch: u64,
    cpu_usage_pct: f32,
    per_core_pct: &[f32],
    mem_total_bytes: u64,
    mem_used_bytes: u64,
    swap_total_bytes: u64,
    swap_used_bytes: u64,
    memory_by_process: &[ProcessMemEntry],
    silicon: &SiliconMetrics,
    disks: &[(String, u64, u64)],
    disk_by_project: &[(String, u64)],
    network: &NetworkSnapshot,
    keep_awake: &str,
    usage: Option<&UsageSummary>,
    sessions: &[sessions::Session],
    sources: &SnapshotSources,
) -> String {
    let payload = SnapshotPayload {
        source: "owo-monitor",
        version: env!("CARGO_PKG_VERSION"),
        timestamp_epoch,
        keep_awake,
        cpu: CpuPayload {
            global_pct: round2_f32(cpu_usage_pct),
            cores: per_core_pct.len(),
            per_core_pct: per_core_pct.iter().copied().map(round2_f32).collect(),
        },
        memory: MemoryPayload {
            total_bytes: mem_total_bytes,
            used_bytes: mem_used_bytes,
            swap_total_bytes,
            swap_used_bytes,
            compressed_bytes: silicon.compressed_mem_bytes,
        },
        memory_by_process: memory_by_process
            .iter()
            .map(|p| ProcessMemPayload {
                name: &p.name,
                rss_bytes: p.rss_bytes,
                share_pct: round2_f32(p.share_pct),
            })
            .collect(),
        apple_silicon: AppleSiliconPayload {
            e_cluster_pct: silicon.e_cluster_pct.and_then(round2_f32),
            p_cluster_pct: silicon.p_cluster_pct.and_then(round2_f32),
            gpu_pct: silicon.gpu_pct.and_then(round2_f32),
            cpu_watts: silicon.cpu_watts.and_then(round2_f32),
            gpu_watts: silicon.gpu_watts.and_then(round2_f32),
            ane_watts: silicon.ane_watts.and_then(round2_f32),
        },
        disks: disks
            .iter()
            .map(|(mount, total_bytes, available_bytes)| DiskPayload {
                mount,
                total_bytes: *total_bytes,
                available_bytes: *available_bytes,
            })
            .collect(),
        disk_by_project: disk_by_project
            .iter()
            .map(|(project, bytes)| ProjectDiskPayload {
                project,
                bytes: *bytes,
            })
            .collect(),
        network: NetworkPayload {
            total_rx_bps: round2_f64(network.total_rx_bps),
            total_tx_bps: round2_f64(network.total_tx_bps),
            processes: network
                .processes
                .iter()
                .map(|p| ProcessNetPayload {
                    pid: p.pid,
                    name: &p.name,
                    rx_bps: round2_f64(p.rx_bps),
                    tx_bps: round2_f64(p.tx_bps),
                    is_ai: p.is_ai,
                })
                .collect(),
        },
        agent_usage: usage.map(|u| AgentUsagePayload {
            epoch: u.epoch,
            five_hour_pct: u.five_hour_pct.and_then(round2_f32),
            five_hour_reset: u.five_hour_reset.as_deref(),
            seven_day_pct: u.seven_day_pct.and_then(round2_f32),
            seven_day_reset: u.seven_day_reset.as_deref(),
            pace: u.pace,
            stale: u.stale,
        }),
        active_sessions: sessions
            .iter()
            .map(|s| SessionPayload {
                age_secs: s.age,
                tokens: s.tokens,
                cwd: &s.cwd,
                label: &s.label,
            })
            .collect(),
        sources: SourcesPayload {
            usage: UsageSourcePayload {
                status: sources.usage_status,
                last_confirmed_epoch: sources.usage_last_confirmed_epoch,
                stale_after_secs: USAGE_STALE_SECS,
            },
            sessions: SessionsSourcePayload {
                status: sources.sessions_status,
                configured: sources.sessions_configured,
                last_scan_epoch: sources.sessions_last_scan_epoch,
            },
            disk_by_project: DiskSourcePayload {
                status: sources.disk_status,
            },
            config_revision: &sources.config_revision,
        },
        config_revision: &sources.config_revision,
    };

    serde_json::to_string(&payload).unwrap_or_else(|_| "{}".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;

    #[test]
    fn format_snapshot_json_emits_valid_parseable_structure() -> Result<(), Box<dyn std::error::Error>> {
        let silicon = SiliconMetrics {
            e_cluster_pct: Some(12.5),
            p_cluster_pct: Some(4.25),
            gpu_pct: Some(1.0),
            cpu_watts: Some(2.3),
            gpu_watts: Some(0.4),
            ane_watts: Some(0.0),
            compressed_mem_bytes: Some(4096),
        };
        let per_core = vec![10.0, 20.5, f32::NAN];
        let mem_procs = vec![ProcessMemEntry {
            name: "ollama".to_string(),
            rss_bytes: 2_048_000,
            share_pct: 12.8,
        }];
        let disks = vec![("/".to_string(), 1000, 400)];
        let disk_projects = vec![("alpha".to_string(), 65_536)];
        let net = NetworkSnapshot {
            total_rx_bps: 4096.5,
            total_tx_bps: 1024.25,
            processes: vec![ProcessNetEntry {
                pid: 4242,
                name: "ollama".to_string(),
                rx_bps: 4096.5,
                tx_bps: 1024.25,
                is_ai: true,
            }],
        };
        let usage = UsageSummary {
            epoch: Some(1_700_000_000),
            five_hour_pct: Some(25.0),
            five_hour_reset: Some("2h10m".to_string()),
            seven_day_pct: Some(40.0),
            seven_day_reset: Some("3d".to_string()),
            pace: Some(5),
            stale: false,
        };
        let sess = vec![sessions::Session {
            age: 12,
            tokens: 42_000,
            cwd: "/work/\"quoted\"".to_string(),
            label: "line1\nline2".to_string(),
        }];
        let sources = SnapshotSources {
            usage_status: "ok",
            usage_last_confirmed_epoch: Some(1_700_000_000),
            sessions_status: "ok",
            sessions_configured: true,
            sessions_last_scan_epoch: 1_700_000_123,
            disk_status: "ok",
            config_revision: "default".to_string(),
        };
        let json = format_snapshot_json(
            1_700_000_123,
            15.5,
            &per_core,
            16_000,
            8_000,
            2_000,
            500,
            &mem_procs,
            &silicon,
            &disks,
            &disk_projects,
            &net,
            "Native",
            Some(&usage),
            &sess,
            &sources,
        );
        let parsed: Value = serde_json::from_str(&json)?;
        assert_eq!(parsed["source"], "owo-monitor");
        assert_eq!(parsed["keep_awake"], "Native");
        assert!(parsed["cpu"]["per_core_pct"][2].is_null());
        assert!(parsed["memory"].is_object());
        assert!(parsed["memory_by_process"].is_array());
        assert!(parsed["apple_silicon"].is_object());
        assert!(parsed["disk_by_project"].is_array());
        assert!(parsed["network"].is_object());
        assert_eq!(parsed["agent_usage"]["epoch"], 1_700_000_000);
        assert_eq!(parsed["agent_usage"]["stale"], false);
        assert_eq!(parsed["active_sessions"][0]["cwd"], "/work/\"quoted\"");
        assert_eq!(parsed["active_sessions"][0]["label"], "line1\nline2");
        assert_eq!(parsed["sources"]["usage"]["status"], "ok");
        assert_eq!(parsed["sources"]["sessions"]["status"], "ok");
        assert_eq!(parsed["sources"]["disk_by_project"]["status"], "ok");
        assert_eq!(parsed["config_revision"], "default");
        Ok(())
    }

    #[test]
    fn snapshot_sources_distinguish_unconfigured_timeout_and_stale_usage()
    -> Result<(), Box<dyn std::error::Error>> {
        let sources = SnapshotSources {
            usage_status: "stale",
            usage_last_confirmed_epoch: Some(1_699_000_000),
            sessions_status: "unconfigured",
            sessions_configured: false,
            sessions_last_scan_epoch: 1_700_000_123,
            disk_status: "timed_out",
            config_revision: "default".to_string(),
        };
        let json = format_snapshot_json(
            1_700_000_123,
            0.0,
            &[],
            1,
            1,
            0,
            0,
            &[],
            &SiliconMetrics::default(),
            &[],
            &[],
            &NetworkSnapshot::default(),
            "Inactive",
            None,
            &[],
            &sources,
        );
        let parsed: Value = serde_json::from_str(&json)?;
        assert_eq!(parsed["sources"]["sessions"]["status"], "unconfigured");
        assert_eq!(parsed["sources"]["sessions"]["configured"], false);
        assert_eq!(parsed["active_sessions"].as_array().map(Vec::len), Some(0));
        assert_eq!(parsed["sources"]["disk_by_project"]["status"], "timed_out");
        assert_eq!(parsed["disk_by_project"].as_array().map(Vec::len), Some(0));
        assert_eq!(parsed["sources"]["usage"]["status"], "stale");
        assert_eq!(parsed["sources"]["usage"]["last_confirmed_epoch"], 1_699_000_000);
        Ok(())
    }
}

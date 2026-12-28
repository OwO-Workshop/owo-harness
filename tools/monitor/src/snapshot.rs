//! One-shot JSON telemetry snapshot collector and serializer (`--snapshot`).

use std::collections::HashMap;
use std::env;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant, SystemTime};

use sysinfo::{Disks, ProcessesToUpdate, System};

#[cfg(target_os = "macos")]
use crate::macos;
use crate::sessions::{self, scan_sessions};
use crate::{
    DirUsage, MIN_NET_RATE_BPS, SiliconMetrics, Usage, compute_net_rates, find_projects, is_ai,
    name_of, parse_du, probe_mux_keep_alive_active, read_usage, sample_net_bytes,
    should_skip_keep_awake,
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
    let disk_by_project = collect_disk_by_project_bounded(projects_dir, project_markers);
    let network = collect_network_snapshot(&sys, &net_rates, ai_keywords);
    let keep_awake = detect_keep_awake_state(keep_awake_enabled, skip_keep_awake_in_mux);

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
    let active_sessions = session_logs_glob
        .map(|glob| scan_sessions(glob, home))
        .unwrap_or_default();

    let now_epoch = SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);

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
    )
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

fn collect_disk_by_project_bounded(root: &Path, markers: &[String]) -> DirUsage {
    let mut projects: Vec<PathBuf> = Vec::new();
    find_projects(root, 0, markers, &mut projects);
    if projects.is_empty() {
        return Vec::new();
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
        return Vec::new();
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
                    return Vec::new();
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            Err(_) => return Vec::new(),
        }
    }

    let buf = stdout_handle
        .and_then(|handle| handle.join().ok())
        .unwrap_or_default();
    let mut usage = parse_du(&buf, &root_str);
    usage.sort_by_key(|(_, bytes_used)| std::cmp::Reverse(*bytes_used));
    usage
}

fn detect_keep_awake_state(keep_awake_enabled: bool, skip_in_mux: bool) -> &'static str {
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
        probe_mux_keep_alive_active,
    ) {
        "Mux"
    } else if cfg!(target_os = "macos") {
        "Native"
    } else {
        "Inactive"
    }
}

/// Formats a telemetry snapshot as a compact, valid JSON object without external serializer crates.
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
    usage: Option<&Usage>,
    sessions: &[sessions::Session],
) -> String {
    let mut out = String::with_capacity(2048);
    out.push_str("{\"source\":\"owo-monitor\",\"version\":\"");
    push_json_escaped(&mut out, env!("CARGO_PKG_VERSION"));
    out.push_str("\",\"timestamp_epoch\":");
    out.push_str(&timestamp_epoch.to_string());
    out.push_str(",\"keep_awake\":\"");
    push_json_escaped(&mut out, keep_awake);
    out.push_str("\",\"cpu\":{\"global_pct\":");
    push_json_f32(&mut out, cpu_usage_pct);
    out.push_str(",\"cores\":");
    out.push_str(&per_core_pct.len().to_string());
    out.push_str(",\"per_core_pct\":[");
    for (idx, pct_val) in per_core_pct.iter().enumerate() {
        if idx > 0 {
            out.push(',');
        }
        push_json_f32(&mut out, *pct_val);
    }
    out.push_str("]},\"memory\":{\"total_bytes\":");
    out.push_str(&mem_total_bytes.to_string());
    out.push_str(",\"used_bytes\":");
    out.push_str(&mem_used_bytes.to_string());
    out.push_str(",\"swap_total_bytes\":");
    out.push_str(&swap_total_bytes.to_string());
    out.push_str(",\"swap_used_bytes\":");
    out.push_str(&swap_used_bytes.to_string());
    out.push_str(",\"compressed_bytes\":");
    push_json_opt_u64(&mut out, silicon.compressed_mem_bytes);
    out.push_str("},\"memory_by_process\":[");
    for (idx, p) in memory_by_process.iter().enumerate() {
        if idx > 0 {
            out.push(',');
        }
        out.push_str("{\"name\":\"");
        push_json_escaped(&mut out, &p.name);
        out.push_str("\",\"rss_bytes\":");
        out.push_str(&p.rss_bytes.to_string());
        out.push_str(",\"share_pct\":");
        push_json_f32(&mut out, p.share_pct);
        out.push('}');
    }
    out.push_str("],\"apple_silicon\":{\"e_cluster_pct\":");
    push_json_opt_f32(&mut out, silicon.e_cluster_pct);
    out.push_str(",\"p_cluster_pct\":");
    push_json_opt_f32(&mut out, silicon.p_cluster_pct);
    out.push_str(",\"gpu_pct\":");
    push_json_opt_f32(&mut out, silicon.gpu_pct);
    out.push_str(",\"cpu_watts\":");
    push_json_opt_f32(&mut out, silicon.cpu_watts);
    out.push_str(",\"gpu_watts\":");
    push_json_opt_f32(&mut out, silicon.gpu_watts);
    out.push_str(",\"ane_watts\":");
    push_json_opt_f32(&mut out, silicon.ane_watts);
    out.push_str("},\"disks\":[");
    for (idx, (mount, total, avail)) in disks.iter().enumerate() {
        if idx > 0 {
            out.push(',');
        }
        out.push_str("{\"mount\":\"");
        push_json_escaped(&mut out, mount);
        out.push_str("\",\"total_bytes\":");
        out.push_str(&total.to_string());
        out.push_str(",\"available_bytes\":");
        out.push_str(&avail.to_string());
        out.push('}');
    }
    out.push_str("],\"disk_by_project\":[");
    for (idx, (project, bytes_used)) in disk_by_project.iter().enumerate() {
        if idx > 0 {
            out.push(',');
        }
        out.push_str("{\"project\":\"");
        push_json_escaped(&mut out, project);
        out.push_str("\",\"bytes\":");
        out.push_str(&bytes_used.to_string());
        out.push('}');
    }
    out.push_str("],\"network\":{\"total_rx_bps\":");
    push_json_f64(&mut out, network.total_rx_bps);
    out.push_str(",\"total_tx_bps\":");
    push_json_f64(&mut out, network.total_tx_bps);
    out.push_str(",\"processes\":[");
    for (idx, p) in network.processes.iter().enumerate() {
        if idx > 0 {
            out.push(',');
        }
        out.push_str("{\"pid\":");
        out.push_str(&p.pid.to_string());
        out.push_str(",\"name\":\"");
        push_json_escaped(&mut out, &p.name);
        out.push_str("\",\"rx_bps\":");
        push_json_f64(&mut out, p.rx_bps);
        out.push_str(",\"tx_bps\":");
        push_json_f64(&mut out, p.tx_bps);
        out.push_str(",\"is_ai\":");
        out.push_str(if p.is_ai { "true" } else { "false" });
        out.push('}');
    }
    out.push_str("]},\"agent_usage\":");
    match usage {
        Some(u) => {
            out.push_str("{\"epoch\":");
            out.push_str(&u.ts.to_string());
            out.push_str(",\"five_hour_pct\":");
            push_json_opt_f32(&mut out, u.five_pct);
            out.push_str(",\"five_hour_reset\":");
            push_json_opt_str(&mut out, u.five_reset.as_deref());
            out.push_str(",\"seven_day_pct\":");
            push_json_opt_f32(&mut out, u.seven_pct);
            out.push_str(",\"seven_day_reset\":");
            push_json_opt_str(&mut out, u.seven_reset.as_deref());
            out.push_str(",\"pace\":");
            match u.pace {
                Some(p) => out.push_str(&p.to_string()),
                None => out.push_str("null"),
            }
            out.push('}');
        }
        None => out.push_str("null"),
    }
    out.push_str(",\"active_sessions\":[");
    for (idx, s) in sessions.iter().enumerate() {
        if idx > 0 {
            out.push(',');
        }
        out.push_str("{\"age_secs\":");
        out.push_str(&s.age.to_string());
        out.push_str(",\"tokens\":");
        out.push_str(&s.tokens.to_string());
        out.push_str(",\"cwd\":\"");
        push_json_escaped(&mut out, &s.cwd);
        out.push_str("\",\"label\":\"");
        push_json_escaped(&mut out, &s.label);
        out.push_str("\"}");
    }
    out.push_str("]}");
    out
}

pub(crate) fn push_json_f32(out: &mut String, val: f32) {
    if val.is_finite() {
        out.push_str(&format!("{val:.2}"));
    } else {
        out.push_str("null");
    }
}

pub(crate) fn push_json_f64(out: &mut String, val: f64) {
    if val.is_finite() {
        out.push_str(&format!("{val:.2}"));
    } else {
        out.push_str("null");
    }
}

pub(crate) fn push_json_opt_f32(out: &mut String, val: Option<f32>) {
    match val {
        Some(v) => push_json_f32(out, v),
        None => out.push_str("null"),
    }
}

pub(crate) fn push_json_opt_u64(out: &mut String, val: Option<u64>) {
    match val {
        Some(v) => out.push_str(&v.to_string()),
        None => out.push_str("null"),
    }
}

pub(crate) fn push_json_opt_str(out: &mut String, val: Option<&str>) {
    match val {
        Some(s) => {
            out.push('"');
            push_json_escaped(out, s);
            out.push('"');
        }
        None => out.push_str("null"),
    }
}

pub(crate) fn push_json_escaped(out: &mut String, raw: &str) {
    for ch in raw.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sessions::{obj_get, parse_json};

    #[test]
    fn format_snapshot_json_emits_valid_parseable_structure() {
        let silicon = SiliconMetrics {
            e_cluster_pct: Some(12.5),
            p_cluster_pct: Some(4.25),
            gpu_pct: Some(1.0),
            cpu_watts: Some(2.3),
            gpu_watts: Some(0.4),
            ane_watts: Some(0.0),
            compressed_mem_bytes: Some(4096),
        };
        let per_core = vec![10.0, 20.5, 5.25];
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
        let usage = Usage {
            ts: 1_700_000_000,
            five_pct: Some(25.0),
            five_reset: Some("2h10m".to_string()),
            seven_pct: Some(40.0),
            seven_reset: Some("3d".to_string()),
            pace: Some(5),
        };
        let sess = vec![sessions::Session {
            age: 12,
            tokens: 42_000,
            cwd: "/work/\"quoted\"".to_string(),
            label: "line1\nline2".to_string(),
        }];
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
        );
        let parsed = parse_json(&json);
        let Some(serde_json::Value::Object(entries)) = parsed else {
            assert!(
                parsed.is_some(),
                "snapshot JSON must parse as an object: {json}"
            );
            return;
        };
        assert_eq!(
            obj_get(&entries, "source"),
            Some(&serde_json::Value::String("owo-monitor".to_string()))
        );
        assert_eq!(
            obj_get(&entries, "keep_awake"),
            Some(&serde_json::Value::String("Native".to_string()))
        );
        assert!(obj_get(&entries, "cpu").is_some());
        assert!(obj_get(&entries, "memory").is_some());
        assert!(obj_get(&entries, "memory_by_process").is_some());
        assert!(obj_get(&entries, "apple_silicon").is_some());
        assert!(obj_get(&entries, "disk_by_project").is_some());
        assert!(obj_get(&entries, "network").is_some());
        assert!(obj_get(&entries, "agent_usage").is_some());
        assert!(obj_get(&entries, "active_sessions").is_some());
    }
}

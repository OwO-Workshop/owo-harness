//! One-shot JSON telemetry snapshot collector and serializer (`--snapshot-json`).

use std::path::Path;
use std::time::{Duration, SystemTime};

use sysinfo::{Disks, System};

#[cfg(target_os = "macos")]
use crate::macos;
use crate::sessions::{self, scan_sessions};
use crate::{SiliconMetrics, Usage, read_usage};

/// Collects a one-shot machine and agent telemetry snapshot formatted as JSON.
pub(crate) fn collect_snapshot_json(
    usage_tsv_path: Option<&Path>,
    session_logs_glob: Option<&str>,
    home: &Path,
) -> String {
    let mut sys = System::new();
    sys.refresh_cpu_all();
    sys.refresh_memory();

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
        sys.cpus().len(),
        sys.total_memory(),
        sys.used_memory(),
        sys.total_swap(),
        sys.used_swap(),
        &silicon,
        &disk_entries,
        usage.as_ref(),
        &active_sessions,
    )
}

/// Formats a telemetry snapshot as a compact, valid JSON object without external serializer crates.
#[allow(clippy::too_many_arguments)]
pub(crate) fn format_snapshot_json(
    timestamp_epoch: u64,
    cpu_usage_pct: f32,
    cpu_cores: usize,
    mem_total_bytes: u64,
    mem_used_bytes: u64,
    swap_total_bytes: u64,
    swap_used_bytes: u64,
    silicon: &SiliconMetrics,
    disks: &[(String, u64, u64)],
    usage: Option<&Usage>,
    sessions: &[sessions::Session],
) -> String {
    let mut out = String::with_capacity(1024);
    out.push_str("{\"source\":\"owo-monitor\",\"version\":\"");
    push_json_escaped(&mut out, env!("CARGO_PKG_VERSION"));
    out.push_str("\",\"timestamp_epoch\":");
    out.push_str(&timestamp_epoch.to_string());
    out.push_str(",\"cpu\":{\"global_pct\":");
    push_json_f32(&mut out, cpu_usage_pct);
    out.push_str(",\"cores\":");
    out.push_str(&cpu_cores.to_string());
    out.push_str("},\"memory\":{\"total_bytes\":");
    out.push_str(&mem_total_bytes.to_string());
    out.push_str(",\"used_bytes\":");
    out.push_str(&mem_used_bytes.to_string());
    out.push_str(",\"swap_total_bytes\":");
    out.push_str(&swap_total_bytes.to_string());
    out.push_str(",\"swap_used_bytes\":");
    out.push_str(&swap_used_bytes.to_string());
    out.push_str(",\"compressed_bytes\":");
    push_json_opt_u64(&mut out, silicon.compressed_mem_bytes);
    out.push_str("},\"apple_silicon\":{\"e_cluster_pct\":");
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
    out.push_str("],\"agent_usage\":");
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
    use crate::sessions::{JsonValue, obj_get, parse_json};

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
        let disks = vec![("/".to_string(), 1000, 400)];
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
            10,
            16_000,
            8_000,
            2_000,
            500,
            &silicon,
            &disks,
            Some(&usage),
            &sess,
        );
        let parsed = parse_json(&json);
        let Some(JsonValue::Object(entries)) = parsed else {
            assert!(
                parsed.is_some(),
                "snapshot JSON must parse as an object: {json}"
            );
            return;
        };
        assert_eq!(
            obj_get(&entries, "source"),
            Some(&JsonValue::String("owo-monitor".to_string()))
        );
        assert!(obj_get(&entries, "cpu").is_some());
        assert!(obj_get(&entries, "memory").is_some());
        assert!(obj_get(&entries, "apple_silicon").is_some());
        assert!(obj_get(&entries, "agent_usage").is_some());
        assert!(obj_get(&entries, "active_sessions").is_some());
    }
}

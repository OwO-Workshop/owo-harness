//! `owo-monitor`: terminal dashboard for Apple Silicon macOS dev machines and live agent sessions.
//! Displays CPU (with native `IOReport` P/E-cluster + GPU/ANE telemetry on Apple Silicon),
//! memory (with Mach `host_statistics64` compressed memory), memory by process, storage,
//! disk by project, per-process network, live agent sessions (pure-Rust JSONL scanner),
//! and cached plan usage (`$OWO_HOME/cache/usage.txt`) while holding the Mac awake via IOKit.

#[cfg(target_os = "macos")]
mod macos;
mod sessions;

mod config;
mod logging;
mod snapshot;
mod ui;


use std::collections::HashMap;
use std::env;
#[cfg(test)]
use std::ffi::OsStr;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant, SystemTime};

use crossterm::event::{self, Event, KeyCode, KeyEventKind};
#[cfg(test)]
use ratatui::style::{Color, Modifier, Style};
use sysinfo::{Disks, Pid, ProcessesToUpdate, System};

use sessions::{Sessions, obj_get, parse_json, scan_sessions};

use config::*;
use snapshot::collect_snapshot_json;
use ui::*;


/// Built-in model runtime and ML library substrings highlighted in the network table.
/// Merged at runtime with `AI_PROCESS_KEYWORDS` from `$OWO_HOME/machine.env`.
const AI_HINTS: &[&str] = &[
    "ollama",
    "llama",
    "lm studio",
    "lmstudio",
    "mlx",
    "whisper",
    "stable-diffusion",
    "diffusion",
    "comfyui",
    "vllm",
    "koboldcpp",
    "huggingface",
    "torch",
    "tensorflow",
    "onnx",
    "langchain",
    "llm",
];

/// Interpreter/launcher names whose first 6 argv entries are inspected for AI keywords.
/// Scoped to interpreters so shells launched inside an AI tool folder are not misclassified.
const INTERPRETERS: &[&str] = &[
    "python", "node", "bun", "deno", "uv", "ruby", "java", "electron",
];



/// Maximum directory depth walked under the projects root before giving up.
const MAX_PROJECT_WALK_DEPTH: usize = 3;



/// Milliseconds per footer animation frame (~2.5 fps).
const FRAME_MS: u128 = 400;

/// Minimum seconds between re-reads of `$OWO_HOME/cache/usage.txt`.
const USAGE_POLL_SECS: i64 = 10;

/// Age in seconds after which cached agent usage is labelled `(stale <n>m)`.
const USAGE_STALE_SECS: i64 = 300;

/// Minimum combined network throughput (bytes/sec) required for a process row to appear.
const MIN_NET_RATE_BPS: f64 = 512.0;

/// Per-PID network throughput map: `pid -> (bytes_in_per_sec, bytes_out_per_sec)`.
type NetRates = HashMap<u32, (f64, f64)>;

/// Project disk usage list: `(relative_label, bytes)`, sorted largest first.
type DirUsage = Vec<(String, u64)>;

/// Apple Silicon telemetry snapshot sampled from `IOReport` and Mach `host_statistics64`.
#[derive(Clone, Debug, Default, PartialEq)]
pub(crate) struct SiliconMetrics {
    /// Efficiency cluster active residency percentage (`0.0..=100.0`).
    pub(crate) e_cluster_pct: Option<f32>,
    /// Performance cluster active residency percentage (`0.0..=100.0`).
    pub(crate) p_cluster_pct: Option<f32>,
    /// GPU active residency percentage (`0.0..=100.0`).
    pub(crate) gpu_pct: Option<f32>,
    /// CPU package power draw in Watts.
    pub(crate) cpu_watts: Option<f32>,
    /// GPU power draw in Watts.
    pub(crate) gpu_watts: Option<f32>,
    /// Apple Neural Engine power draw in Watts.
    pub(crate) ane_watts: Option<f32>,
    /// Compressed memory footprint in bytes from Mach `host_statistics64`.
    pub(crate) compressed_mem_bytes: Option<u64>,
}


/// Cached plan-usage snapshot parsed from `$OWO_HOME/cache/usage.txt`.
#[derive(Clone, Debug, PartialEq)]
struct Usage {
    /// Unix epoch seconds when the statusline wrote the row.
    ts: i64,
    /// 5-hour quota usage percentage, if present and parseable.
    five_pct: Option<f32>,
    /// Human-readable countdown until the 5-hour window resets, if present.
    five_reset: Option<String>,
    /// 7-day quota usage percentage, if present and parseable.
    seven_pct: Option<f32>,
    /// Human-readable countdown until the 7-day window resets, if present.
    seven_reset: Option<String>,
    /// Even-burn pace delta (`+` slack, `-` over-burning), if present and parseable.
    pace: Option<i32>,
}

/// Keep-awake ownership established once at startup.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum KeepAwakeState {
    /// `owo-monitor` holds a native IOKit `PreventUserIdleSystemSleep` assertion.
    #[cfg_attr(not(target_os = "macos"), allow(dead_code))]
    NativeAssertion,
    /// Skipped keep-awake assertion because OwO Mux already holds an active keep-alive assertion.
    DelegatedToMux,
    /// Keep-awake is inactive (disabled in config or unavailable on this platform).
    Inactive,
}

/// RAII handle keeping any native IOKit sleep assertion alive for the lifetime of `main`.
struct KeepAwakeHandle {
    #[cfg(target_os = "macos")]
    _guard: Option<macos::KeepAwakeGuard>,
}

/// Set once at startup: records how macOS keep-awake is held for this session.
static AWAKE: OnceLock<KeepAwakeState> = OnceLock::new();

/// Runs the OwO Monitor TUI (or prints a single JSON telemetry snapshot with `--snapshot`).
fn main() -> std::io::Result<()> {
    let args: Vec<String> = env::args().skip(1).collect();
    let mut snapshot_mode = false;
    for arg in &args {
        match arg.as_str() {
            "--snapshot" => snapshot_mode = true,
            "-h" | "--help" => {
                println!(
                    "owo-monitor {}\nUsage: owo-monitor [--snapshot] [--help] [--version]",
                    env!("CARGO_PKG_VERSION")
                );
                return Ok(());
            }
            "-V" | "--version" => {
                println!("owo-monitor {}", env!("CARGO_PKG_VERSION"));
                return Ok(());
            }
            other => {
                eprintln!("owo-monitor: unknown argument '{other}' (try --help)");
                std::process::exit(2);
            }
        }
    }

    let env_home = env::var_os("HOME")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from);
    let harness = env_home
        .as_deref()
        .map(load_harness_config)
        .unwrap_or_default();
    let home = env_home.unwrap_or_else(|| PathBuf::from("/"));
    let mut log_reloader = logging::LiveLoggingReloader::init(&home);

    let owo_home = resolve_owo_home(harness.workspace.owo_home.as_deref());
    let machine = load_machine_config(owo_home.as_deref());
    let usage_tsv_path = resolve_usage_tsv_path(
        harness.monitor.usage_tsv_path.as_deref(),
        owo_home.as_deref(),
        &home,
    );

    let projects_override = env::var("OWO_PROJECTS_DIR").ok();
    let projects_dir = resolve_projects_dir(
        projects_override.as_deref(),
        harness.workspace.projects_dir.as_deref().or(machine.project_root.as_deref()),
        &home,
    );
    if snapshot_mode {
        logging::emit_monitor_log(None, owo_ctl::logging::LogLevel::Debug, "snapshot.emit", serde_json::Map::new());
        println!("{}", collect_snapshot_json(usage_tsv_path.as_deref(), &harness, &machine, &home, &projects_dir));
        return Ok(());
    }

    let _keep_awake_handle = init_keep_awake(
        harness.monitor.keep_awake,
        harness.monitor.skip_keep_awake_in_mux,
    );

    let projects_display = display_root_label(&projects_dir, &home);
    let no_color = env::var_os("NO_COLOR").is_some_and(|value| !value.is_empty())
        || harness.monitor.no_color;

    let app_config = AppConfig {
        usage_tsv_path,
        projects_display,
        ai_keywords: machine.ai_process_keywords,
        sessions_configured: machine.session_logs_glob.is_some(),
        no_color,
        refresh_interval_ms: harness.monitor.refresh_interval_ms,
        disk_scan_interval_mins: harness.monitor.disk_scan_interval_mins,
    };

    let net: Arc<Mutex<NetRates>> = Arc::default();
    {
        let net = net.clone();
        std::thread::spawn(move || net_loop(&net));
    }

    let dirs: Arc<Mutex<DirUsage>> = Arc::default();
    {
        let dirs = dirs.clone();
        let disk_scan_secs = harness.monitor.disk_scan_interval_mins.saturating_mul(60);
        let project_markers = harness.monitor.project_markers.clone();
        std::thread::spawn(move || du_loop(&dirs, &projects_dir, &project_markers, disk_scan_secs));
    }

    let sessions: Arc<Mutex<Sessions>> = Arc::default();
    if let Some(glob_pattern) = machine.session_logs_glob {
        let sessions = sessions.clone();
        let session_scan_secs = harness.monitor.session_scan_interval_secs;
        let session_home = home.clone();
        std::thread::spawn(move || {
            session_loop(&sessions, &glob_pattern, &session_home, session_scan_secs)
        });
    }

    let silicon: Arc<Mutex<SiliconMetrics>> = Arc::default();
    #[cfg(target_os = "macos")]
    {
        let silicon = silicon.clone();
        std::thread::spawn(move || silicon_loop(&silicon));
    }

    let mut sys = System::new_all();
    let mut disks = Disks::new_with_refreshed_list();
    let mut last: Option<Instant> = None;
    let start = Instant::now();
    let refresh_interval = Duration::from_millis(app_config.refresh_interval_ms);

    ratatui::run(|terminal| loop {
        if last.is_none_or(|prev| prev.elapsed() >= refresh_interval) {
            log_reloader.check_reload(None);
            sys.refresh_cpu_all();
            sys.refresh_memory();
            sys.refresh_processes(ProcessesToUpdate::All, true);
            disks.refresh(true);
            last = Some(Instant::now());
        }
        let rates = lock_recover(&net).clone();
        let dir_usage = lock_recover(&dirs).clone();
        let active_sessions = lock_recover(&sessions);
        let silicon_metrics = lock_recover(&silicon).clone();
        let tick = (start.elapsed().as_millis() / FRAME_MS) as usize;
        terminal.draw(|frame| {
            draw(
                frame,
                &app_config,
                &sys,
                &disks,
                &rates,
                &dir_usage,
                &active_sessions,
                &silicon_metrics,
                tick,
            );
        })?;
        drop(active_sessions);
        if event::poll(Duration::from_millis(250))?
            && let Event::Key(key) = event::read()?
            && key.kind == KeyEventKind::Press
            && matches!(key.code, KeyCode::Char('q') | KeyCode::Esc)
        {
            break Ok(());
        }
    })
}

/// Acquires a mutex guard, recovering the inner value if a worker thread panicked (RULE-025).
fn lock_recover<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}


/// Establishes keep-awake for this session, delegating to OwO Mux when already active.
fn init_keep_awake(keep_awake: bool, skip_in_mux: bool) -> KeepAwakeHandle {
    if !keep_awake {
        let _ = AWAKE.set(KeepAwakeState::Inactive);
        return KeepAwakeHandle {
            #[cfg(target_os = "macos")]
            _guard: None,
        };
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
        let _ = AWAKE.set(KeepAwakeState::DelegatedToMux);
        KeepAwakeHandle {
            #[cfg(target_os = "macos")]
            _guard: None,
        }
    } else {
        acquire_native_keep_awake()
    }
}

/// Returns `true` when `owo-monitor` should skip acquiring its own keep-awake assertion because it is
/// running locally inside OwO Mux with `monitor.skip_keep_awake_in_mux` enabled and Mux keep-alive active.
pub(crate) fn should_skip_keep_awake<F>(
    term_program: Option<&str>,
    skip_in_mux: bool,
    is_ssh: bool,
    probe_mux_keep_alive: F,
) -> bool
where
    F: FnOnce() -> bool,
{
    skip_in_mux && !is_ssh && term_program == Some("OwO-Mux") && probe_mux_keep_alive()
}

/// Queries `owo mux status` over `owod.sock` and returns `true` only when Mux caffeine is active.
pub(crate) fn probe_mux_keep_alive_active() -> bool {
    let Some(owo_bin) = resolve_owo_cli_bin() else {
        return false;
    };
    let Ok(output) = Command::new(owo_bin)
        .args(["mux", "status"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
    else {
        return false;
    };
    output.status.success()
        && parse_mux_keep_alive_enabled(&String::from_utf8_lossy(&output.stdout))
}

/// Returns `true` iff `json` reports active Mux keep-alive (`caffeine.active == true` in v2
/// `owo mux status`, or top-level `enabled == true` when `caffeine` is absent).
fn parse_mux_keep_alive_enabled(json: &str) -> bool {
    let Some(serde_json::Value::Object(ref fields)) = parse_json(json) else {
        return false;
    };
    if let Some(caffeine) = obj_get(fields, "caffeine") {
        return matches!(caffeine, serde_json::Value::Object(cf) if matches!(obj_get(cf, "active"), Some(serde_json::Value::Bool(true))));
    }
    matches!(obj_get(fields, "enabled"), Some(serde_json::Value::Bool(true)))
}

/// Formats the keep-awake footer segment for `state`.
fn format_awake_footer(state: KeepAwakeState, elapsed_secs: u64) -> String {
    match state {
        KeepAwakeState::NativeAssertion => format!(" · ☕ awake {}", dur(elapsed_secs)),
        KeepAwakeState::DelegatedToMux => " · ☕ awake (mux)".to_string(),
        KeepAwakeState::Inactive => String::new(),
    }
}

/// Acquires an unprivileged IOKit `PreventUserIdleSystemSleep` assertion on macOS; no-ops elsewhere.
fn acquire_native_keep_awake() -> KeepAwakeHandle {
    #[cfg(target_os = "macos")]
    {
        let guard = macos::KeepAwakeGuard::acquire();
        let state = if guard.is_some() {
            KeepAwakeState::NativeAssertion
        } else {
            KeepAwakeState::Inactive
        };
        let _ = AWAKE.set(state);
        KeepAwakeHandle { _guard: guard }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = AWAKE.set(KeepAwakeState::Inactive);
        KeepAwakeHandle {}
    }
}

/// Schedules the current background worker thread on `QOS_CLASS_UTILITY` (Apple Silicon E-cores).
fn set_worker_qos_utility() {
    #[cfg(target_os = "macos")]
    {
        let _ = macos::set_thread_qos_utility();
    }
}

/// Polls native per-PID network byte counters every 2 seconds and publishes byte-rate deltas.
fn net_loop(shared: &Mutex<NetRates>) {
    set_worker_qos_utility();
    let mut prev: HashMap<u32, (u64, u64)> = HashMap::new();
    let mut last = Instant::now();
    loop {
        let sample = sample_net_bytes();
        let dt = last.elapsed().as_secs_f64().max(0.001);
        if !prev.is_empty() && !sample.is_empty() {
            *lock_recover(shared) = compute_net_rates(&prev, &sample, dt);
        }
        if !sample.is_empty() {
            prev = sample;
            last = Instant::now();
        }
        std::thread::sleep(Duration::from_secs(2));
    }
}

/// Samples cumulative per-PID `(bytes_in, bytes_out)` natively on macOS; returns empty elsewhere.
pub(crate) fn sample_net_bytes() -> HashMap<u32, (u64, u64)> {
    #[cfg(target_os = "macos")]
    {
        macos::native_net_sample()
    }
    #[cfg(not(target_os = "macos"))]
    {
        HashMap::new()
    }
}

/// Computes per-PID `(bytes_in/s, bytes_out/s)` deltas between two cumulative counter snapshots.
pub(crate) fn compute_net_rates(
    prev: &HashMap<u32, (u64, u64)>,
    curr: &HashMap<u32, (u64, u64)>,
    dt_secs: f64,
) -> NetRates {
    let dt = if dt_secs.is_finite() {
        dt_secs.max(0.001)
    } else {
        1.0
    };
    curr.iter()
        .filter_map(|(pid, (bi, bo))| {
            let (pi, po) = prev.get(pid)?;
            Some((
                *pid,
                (
                    // saturating_sub - counter resets on PID reuse clamp to zero instead of underflowing
                    bi.saturating_sub(*pi) as f64 / dt,
                    bo.saturating_sub(*po) as f64 / dt,
                ),
            ))
        })
        .collect()
}

/// Polls active session transcripts every `interval_secs` using the pure-Rust JSONL scanner.
fn session_loop(shared: &Mutex<Sessions>, glob_pattern: &str, home: &Path, interval_secs: u64) {
    set_worker_qos_utility();
    loop {
        *lock_recover(shared) = scan_sessions(glob_pattern, home);
        std::thread::sleep(Duration::from_secs(interval_secs));
    }
}

/// Polls native Apple Silicon `IOReport` + Mach VM telemetry every 2 seconds on Efficiency cores.
#[cfg(target_os = "macos")]
fn silicon_loop(shared: &Mutex<SiliconMetrics>) {
    set_worker_qos_utility();
    let mut sampler = macos::IoReportSampler::new();
    if let Some(s) = sampler.as_mut() {
        // Establish initial `IOReport` baseline before first delta.
        let _ = s.sample();
    }
    loop {
        std::thread::sleep(Duration::from_secs(2));
        let metrics = match sampler.as_mut().and_then(macos::IoReportSampler::sample) {
            Some(m) => m,
            None => SiliconMetrics {
                compressed_mem_bytes: macos::mach_vm_stats().map(|vm| vm.compressed_bytes),
                ..SiliconMetrics::default()
            },
        };
        *lock_recover(shared) = metrics;
    }
}

// ponytail: re-walk + `du -sk` every 30 min, no incremental watching. A cold scan of
// ~26 projects (~500G, Rust target dirs) takes ~2.5 min, so don't shorten this without
// swapping in fsevents or skipping build dirs.
/// Rescans projects under `root` every `interval_secs` and publishes sorted byte totals into `shared`.
fn du_loop(shared: &Mutex<DirUsage>, root: &Path, markers: &[String], interval_secs: u64) {
    set_worker_qos_utility();
    let root_str = root.to_string_lossy().into_owned();
    loop {
        let mut projects = Vec::new();
        find_projects(root, 0, markers, &mut projects);
        let mut usage = du_sizes(&projects, &root_str);
        usage.sort_by_key(|(_, bytes_used)| std::cmp::Reverse(*bytes_used));
        if !usage.is_empty() {
            *lock_recover(shared) = usage;
        }
        std::thread::sleep(Duration::from_secs(interval_secs));
    }
}

/// Walks `dir` up to [`MAX_PROJECT_WALK_DEPTH`] levels deep, stopping at the first project marker.
/// Skips dot-folders and symlinks so a symlink cannot loop or escape outside the root.
pub(crate) fn find_projects(dir: &Path, depth: usize, markers: &[String], out: &mut Vec<PathBuf>) {
    if depth > MAX_PROJECT_WALK_DEPTH {
        return;
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let is_real_dir = entry
            .file_type()
            .is_ok_and(|kind| kind.is_dir() && !kind.is_symlink());
        if !is_real_dir || entry.file_name().to_string_lossy().starts_with('.') {
            continue;
        }
        let path = entry.path();
        if markers.iter().any(|marker| path.join(marker).exists()) {
            out.push(path);
        } else {
            find_projects(&path, depth + 1, markers, out);
        }
    }
}

/// Computes disk usage for `projects` with one `du -s -k -- <paths...>` invocation.
fn du_sizes(projects: &[PathBuf], root: &str) -> DirUsage {
    if projects.is_empty() {
        return DirUsage::new();
    }
    let out = Command::new("du")
        .args(["-s", "-k", "--"])
        .args(projects.iter().map(|path| path.as_os_str()))
        .output();
    match out {
        Ok(o) => parse_du(&String::from_utf8_lossy(&o.stdout), root),
        Err(_) => DirUsage::new(),
    }
}

/// Parses `du -sk` rows (`12345<TAB>/home/user/projects/alpha`) into labels relative to `root`.
pub(crate) fn parse_du(s: &str, root: &str) -> DirUsage {
    let prefix = format!("{}/", root.trim_end_matches('/'));
    s.lines()
        .filter_map(|line| {
            let (kb, path) = line.split_once('\t')?;
            let label = path.strip_prefix(&prefix).unwrap_or(path);
            let total_bytes = kb.trim().parse::<u64>().ok()?.checked_mul(1024)?;
            Some((label.to_string(), total_bytes))
        })
        .collect()
}

/// Returns true when a running process matches any built-in ML runtime or `AI_PROCESS_KEYWORDS`.
pub(crate) fn is_ai(proc_info: &sysinfo::Process, extra_keywords: &[String]) -> bool {
    let name_lower = proc_info.name().to_string_lossy().to_lowercase();
    let exe_lower = proc_info
        .exe()
        .map(|path| path.to_string_lossy().to_lowercase())
        .unwrap_or_default();
    if INTERPRETERS.iter().any(|interp| name_lower.contains(interp)) {
        let cmd_args: Vec<String> = proc_info
            .cmd()
            .iter()
            .take(6)
            .map(|arg| arg.to_string_lossy().to_lowercase())
            .collect();
        is_ai_match(&name_lower, &exe_lower, &cmd_args, extra_keywords)
    } else {
        is_ai_match(&name_lower, &exe_lower, &[], extra_keywords)
    }
}

/// Pure matcher for AI process classification against name, executable path, and interpreter argv.
fn is_ai_match(
    name_lower: &str,
    exe_lower: &str,
    cmd_args_lower: &[String],
    extra_keywords: &[String],
) -> bool {
    let mut hay = String::with_capacity(name_lower.len() + exe_lower.len() + 2);
    hay.push_str(name_lower);
    hay.push(' ');
    hay.push_str(exe_lower);
    if INTERPRETERS.iter().any(|interp| name_lower.contains(interp)) {
        for arg in cmd_args_lower.iter().take(6) {
            hay.push(' ');
            hay.push_str(arg);
        }
    }
    AI_HINTS.iter().any(|hint| hay.contains(hint))
        || extra_keywords
            .iter()
            .any(|keyword| !keyword.is_empty() && hay.contains(keyword.as_str()))
}

/// Truncates a process name to 24 Unicode scalar values for table columns.
pub(crate) fn name_of(proc_info: &sysinfo::Process) -> String {
    proc_info.name().to_string_lossy().chars().take(24).collect()
}

/// Looks up `(bytes_in/s, bytes_out/s)` for `pid`, defaulting to `(0.0, 0.0)`.
fn rate_of(rates: &NetRates, pid: Pid) -> (f64, f64) {
    rates.get(&(pid.as_u32())).copied().unwrap_or((0.0, 0.0))
}


/// Polls the configured usage TSV file at most every 10 seconds, keeping the last valid row.
fn agent_usage(usage_file: Option<&Path>) -> Option<Usage> {
    static LAST: Mutex<(i64, Option<Usage>)> = Mutex::new((0, None));
    let now = epoch();
    let mut last = lock_recover(&LAST);
    // saturating_sub - clock step backwards stays below USAGE_POLL_SECS rather than overflowing
    if now.saturating_sub(last.0) >= USAGE_POLL_SECS {
        last.0 = now;
        if let Some(usage) = read_usage(usage_file) {
            last.1 = Some(usage);
        }
    }
    last.1.clone()
}

/// Maximum accepted size for the 6-column usage TSV file (`RULE-025`).
const MAX_USAGE_TSV_BYTES: u64 = 4096;

/// Reads and parses the configured usage TSV file fail-closed (refusing symlinks,
/// non-regular files, oversized files, and group/world-writable files).
fn read_usage(usage_file: Option<&Path>) -> Option<Usage> {
    let path = usage_file?;
    let meta = fs::symlink_metadata(path).ok()?;
    if meta.file_type().is_symlink() || !meta.is_file() || meta.len() > MAX_USAGE_TSV_BYTES {
        return None;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if meta.permissions().mode() & 0o022 != 0 {
            return None;
        }
    }
    parse_usage(&fs::read_to_string(path).ok()?)
}

/// Returns `$OWO_HOME/cache/usage.txt` when `$OWO_HOME` is resolved.
fn usage_path(owo_home: Option<&Path>) -> Option<PathBuf> {
    Some(owo_home?.join("cache").join("usage.txt"))
}

/// Parses a finite `f32` metric field, returning `None` on blank, invalid, or non-finite values.
fn parse_finite_f32(raw: &str) -> Option<f32> {
    let parsed = raw.trim().parse::<f32>().ok()?;
    parsed.is_finite().then_some(parsed)
}

/// Returns a trimmed non-empty string field, or `None` when blank.
fn non_empty_trimmed(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_string())
}

/// Parses one statusline cache row: `<epoch>\t<5h %>\t<5h reset>\t<7d %>\t<7d reset>\t<pace>`.
/// Trims only `\r`/`\n` so trailing empty tab fields are preserved as `None`.
/// Requires at least 6 tab-separated fields and a valid `epoch`.
fn parse_usage(raw: &str) -> Option<Usage> {
    let line = raw.trim_end_matches(['\r', '\n']);
    let fields: Vec<&str> = line.split('\t').collect();
    if fields.len() < 6 {
        return None;
    }
    Some(Usage {
        ts: fields[0].trim().parse::<i64>().ok()?,
        five_pct: parse_finite_f32(fields[1]),
        five_reset: non_empty_trimmed(fields[2]),
        seven_pct: parse_finite_f32(fields[3]),
        seven_reset: non_empty_trimmed(fields[4]),
        pace: fields[5].trim().parse::<i32>().ok(),
    })
}

/// Returns current Unix epoch seconds, or `0` if the system clock precedes the Unix epoch.
fn epoch() -> i64 {
    SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .map(|duration| duration.as_secs() as i64)
        .unwrap_or(0)
}


#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    static TEST_COUNTER: AtomicU64 = AtomicU64::new(0);

    /// RAII temporary test directory removed automatically when dropped.
    struct TempDirGuard(PathBuf);

    impl TempDirGuard {
        fn new(prefix: &str) -> Result<Self, std::io::Error> {
            let id = TEST_COUNTER.fetch_add(1, Ordering::Relaxed);
            let dir = env::temp_dir().join(format!(
                "owo-monitor-{prefix}-{}-{id}",
                std::process::id()
            ));
            if dir.exists() {
                fs::remove_dir_all(&dir)?;
            }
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

    #[test]
    fn computes_net_rates_and_formats() {
        let prev = HashMap::from([(1804, (1000, 500)), (2000, (5000, 1000))]);
        let curr = HashMap::from([(1804, (5000, 1500)), (2000, (100, 100)), (3000, (999, 999))]);
        let rates = compute_net_rates(&prev, &curr, 2.0);
        assert_eq!(rates.len(), 2);
        assert_eq!(rates.get(&1804), Some(&(2000.0, 500.0)));
        assert_eq!(rates.get(&2000), Some(&(0.0, 0.0)));
        assert_eq!(bytes(512), "512B");
        assert_eq!(bytes(2048), "2.0K");
        assert_eq!(rate(0.4), "-");
        assert_eq!(rate(f64::NAN), "-");
        assert_eq!(rate(f64::INFINITY), "-");
        assert_eq!(rate(2048.0), "2.0K/s");
        assert_eq!(bar(50.0, 4), "██··");
        assert_eq!(bar(f32::NAN, 4), "····");
        assert_eq!(pct(1, 4), 25.0);
        assert_eq!(pct(1, 0), 0.0);
        let _ = gauge(f32::NAN, "nan", false);
        let _ = gauge(f32::INFINITY, "inf", true);
    }

    #[test]
    fn parses_du_and_clock() {
        let d = parse_du(
            "48\t/home/user/projects/alpha\n4096\t/home/user/projects/beta\nbogus\n",
            "/home/user",
        );
        assert_eq!(
            d,
            vec![
                ("projects/alpha".to_string(), 48 * 1024),
                ("projects/beta".to_string(), 4096 * 1024),
            ]
        );
        assert_eq!(parse_tz("-0530"), Some(-19_800));
        assert_eq!(parse_tz("+0200"), Some(7_200));
        assert_eq!(parse_tz("nope"), None);
        assert_eq!(parse_tz("ééééé"), None);
        assert_eq!(parse_tz("+-100"), None);
        assert_eq!(parse_tz("foo0530"), None);
        assert_eq!(parse_tz("+2500"), None);
        assert_eq!(parse_tz("+0560"), None);
        assert_eq!(clock_str(0), "00:00:00");
        assert_eq!(clock_str(-1), "23:59:59");
        assert_eq!(clock_str(86_399 + 86_400), "23:59:59");
    }

    #[test]
    fn ball_bounces() {
        assert_eq!(bounce(0), "[●       ]");
        assert_eq!(bounce(7), "[       ●]");
        assert_eq!(bounce(13), "[ ●      ]");
        assert_eq!(bounce(14), bounce(0));
        assert!((0..40).all(|t| bounce(t).chars().count() == TRACK + 2));
    }

    #[test]
    fn resolves_owo_home_precedence() -> TestResult {
        let root = TempDirGuard::new("owo-home")?;
        let explicit = root.path().join("explicit");
        let explicit_trailing = format!("{}/", explicit.display());

        assert_eq!(
            resolve_owo_home_from(
                Some(OsStr::new(&explicit_trailing)),
                Some(root.path().as_os_str())
            ),
            Some(explicit)
        );

        let fresh_home = root.path().join("fresh");
        fs::create_dir_all(&fresh_home)?;
        assert_eq!(
            resolve_owo_home_from(None, Some(fresh_home.as_os_str())),
            Some(fresh_home.join(".owo"))
        );

        let legacy_home = root.path().join("legacy");
        fs::create_dir_all(legacy_home.join("context"))?;
        assert_eq!(
            resolve_owo_home_from(None, Some(legacy_home.as_os_str())),
            Some(legacy_home.join("context"))
        );

        fs::create_dir_all(legacy_home.join(".owo"))?;
        assert_eq!(
            resolve_owo_home_from(None, Some(legacy_home.as_os_str())),
            Some(legacy_home.join(".owo"))
        );

        assert_eq!(resolve_owo_home_from(None, None), None);
        Ok(())
    }

    #[test]
    fn parses_machine_env_quotes_and_skips_arrays() {
        let sample = r#"
# machine settings comment
AGENT_COMMAND=(agent --model fast)
PROJECT_ROOT='projects/alpha'
SESSION_LOGS_GLOB=".agent/sessions/*/*.jsonl"
AI_PROCESS_KEYWORDS="Codex  OpenCode   Aider"
UNQUOTED_VALUE=ignored
"#;
        let cfg = parse_machine_env(sample);
        assert_eq!(cfg.project_root.as_deref(), Some("projects/alpha"));
        assert_eq!(
            cfg.session_logs_glob.as_deref(),
            Some(".agent/sessions/*/*.jsonl")
        );
        assert_eq!(cfg.ai_process_keywords, vec!["codex", "opencode", "aider"]);

        let empty = parse_machine_env("PROJECT_ROOT=\"\"\nSESSION_LOGS_GLOB=''\n");
        assert_eq!(empty, MachineConfig::default());

        let escaped = parse_machine_env("PROJECT_ROOT='team'\\''s-code'\n");
        assert_eq!(escaped.project_root.as_deref(), Some("team's-code"));
    }

    #[test]
    fn resolves_projects_dir_and_display_label() {
        let home = Path::new("/home/user");

        assert_eq!(
            resolve_projects_dir(Some("/var/work/"), Some("projects/alpha"), home),
            PathBuf::from("/var/work")
        );
        assert_eq!(
            resolve_projects_dir(Some("projects/override"), Some("projects/alpha"), home),
            PathBuf::from("/home/user/projects/override")
        );
        assert_eq!(
            resolve_projects_dir(Some("~/projects/tilde"), None, home),
            PathBuf::from("/home/user/projects/tilde")
        );

        assert_eq!(
            resolve_projects_dir(Some(""), Some("projects/beta"), home),
            PathBuf::from("/home/user/projects/beta")
        );
        assert_eq!(
            resolve_projects_dir(None, Some("/opt/repos"), home),
            PathBuf::from("/opt/repos")
        );

        assert_eq!(
            resolve_projects_dir(None, None, home),
            PathBuf::from("/home/user/code")
        );

        assert_eq!(
            display_root_label(Path::new("/home/user/projects/alpha"), home),
            "~/projects/alpha"
        );
        assert_eq!(display_root_label(home, home), "~");
        assert_eq!(display_root_label(Path::new("/opt/repos"), home), "/opt/repos");
    }

    #[test]
    fn parses_full_and_partial_usage_rows() {
        assert_eq!(
            parse_usage("100\t27\t1h31m\t18\t6d5h\t-7\n"),
            Some(Usage {
                ts: 100,
                five_pct: Some(27.0),
                five_reset: Some("1h31m".to_string()),
                seven_pct: Some(18.0),
                seven_reset: Some("6d5h".to_string()),
                pace: Some(-7),
            })
        );

        assert_eq!(
            parse_usage("1700000000\t32\t3h\t5\t6d\t\n"),
            Some(Usage {
                ts: 1_700_000_000,
                five_pct: Some(32.0),
                five_reset: Some("3h".to_string()),
                seven_pct: Some(5.0),
                seven_reset: Some("6d".to_string()),
                pace: None,
            })
        );

        assert_eq!(
            parse_usage("100\tabc\t\t18\t\tnot-int\r\n"),
            Some(Usage {
                ts: 100,
                five_pct: None,
                five_reset: None,
                seven_pct: Some(18.0),
                seven_reset: None,
                pace: None,
            })
        );
        assert_eq!(
            parse_usage("100\t\t\t\t\t\n"),
            Some(Usage {
                ts: 100,
                five_pct: None,
                five_reset: None,
                seven_pct: None,
                seven_reset: None,
                pace: None,
            })
        );

        assert_eq!(parse_usage("100\t27\t1h31m\n"), None);
        assert_eq!(parse_usage("bad-epoch\t27\t1h31m\t18\t6d5h\t-7\n"), None);
    }

    #[test]
    fn finds_projects_including_agents_md_without_descending_into_them() -> TestResult {
        let root = TempDirGuard::new("proj-walk")?;
        fs::create_dir_all(root.path().join("projects/alpha/docs"))?;
        fs::create_dir_all(root.path().join("projects/alpha/context"))?;
        fs::create_dir_all(root.path().join("projects/beta/.git"))?;
        fs::create_dir_all(root.path().join("projects/gamma/nested/docs"))?;
        fs::write(root.path().join("projects/gamma/AGENTS.md"), "# Agent rules\n")?;
        fs::create_dir_all(root.path().join("projects/empty-container/sub"))?;

        let mut found = Vec::new();
        let default_markers = MonitorConfig::default().project_markers;
        find_projects(root.path(), 0, &default_markers, &mut found);
        let mut labels: Vec<String> = Vec::with_capacity(found.len());
        for path in &found {
            labels.push(path.strip_prefix(root.path())?.display().to_string());
        }
        labels.sort();
        assert_eq!(
            labels,
            ["projects/alpha", "projects/beta", "projects/gamma"]
        );

        assert_eq!(
            [dur(9), dur(600), dur(4980), dur(180_000)],
            ["9s", "10m", "1h23m", "2d2h"]
        );
        assert_eq!([ktok(999), ktok(149_032)], ["999", "149k"]);
        Ok(())
    }

    #[test]
    fn classifies_ai_processes_with_builtin_and_configured_keywords() {
        let custom = vec!["myagent".to_string()];
        assert!(is_ai_match("ollama", "/usr/local/bin/ollama", &[], &[]));
        assert!(is_ai_match("myagent", "/usr/local/bin/myagent", &[], &custom));
        assert!(is_ai_match(
            "python3",
            "/usr/bin/python3",
            &["python3".to_string(), "run_vllm.py".to_string()],
            &[],
        ));
        assert!(!is_ai_match(
            "zsh",
            "/bin/zsh",
            &["zsh".to_string(), "/home/user/ollama/script.sh".to_string()],
            &custom,
        ));
        assert!(!is_ai_match("shell", "mtool", &[], &[]));
    }

    #[test]
    fn formats_silicon_summary_when_present() {
        assert_eq!(format_silicon_summary(&SiliconMetrics::default()), None);
        let metrics = SiliconMetrics {
            e_cluster_pct: Some(25.4),
            p_cluster_pct: Some(61.8),
            gpu_pct: Some(4.2),
            cpu_watts: Some(3.45),
            gpu_watts: Some(0.21),
            ane_watts: Some(0.0),
            compressed_mem_bytes: Some(2 * 1024 * 1024 * 1024),
        };
        assert_eq!(
            format_silicon_summary(&metrics).as_deref(),
            Some("E 25% · P 62% · GPU 4% · CPU 3.5W GPU 0.2W ANE 0.0W")
        );
    }

    #[cfg(unix)]
    #[test]
    fn find_projects_skips_symlinks() -> TestResult {
        use std::os::unix::fs::symlink;

        let root = TempDirGuard::new("symlink-walk")?;
        let real_project = root.path().join("alpha");
        fs::create_dir_all(real_project.join(".git"))?;
        symlink(&real_project, root.path().join("alpha-link"))?;

        let mut found = Vec::new();
        let default_markers = MonitorConfig::default().project_markers;
        find_projects(root.path(), 0, &default_markers, &mut found);
        assert_eq!(found, vec![real_project]);
        Ok(())
    }

    #[test]
    #[allow(clippy::panic)]
    fn recovers_poisoned_mutex_lock_without_panicking() {
        let mutex = Arc::new(Mutex::new(42_u64));
        let poisoned = mutex.clone();
        let _ = std::thread::spawn(move || {
            let mut guard = lock_recover(&poisoned);
            *guard = 99;
            panic!("intentional test panic to poison mutex");
        })
        .join();
        assert_eq!(*lock_recover(&mutex), 99);
    }

    #[test]
    fn palette_honors_no_color() {
        assert_eq!(load_color(10.0), Color::Green);
        assert_eq!(load_color(60.0), Color::Yellow);
        assert_eq!(load_color(85.0), Color::Red);
        assert_eq!(fg_style(Color::Cyan, false), Style::default().fg(Color::Cyan));
        assert_eq!(fg_style(Color::Cyan, true), Style::default());
        assert_eq!(
            header_style(false),
            Style::default().add_modifier(Modifier::BOLD).fg(Color::Cyan)
        );
        assert_eq!(
            header_style(true),
            Style::default().add_modifier(Modifier::BOLD)
        );
    }

    #[test]
    #[allow(clippy::panic)]
    fn decides_when_to_skip_keep_awake_in_owo_mux() {
        let mut probed = false;
        assert!(should_skip_keep_awake(Some("OwO-Mux"), true, false, || { probed = true; true }));
        assert!(probed);
        assert!(!should_skip_keep_awake(Some("OwO-Mux"), true, false, || false));
        // Legacy unhyphenated value, other terminals, SSH, or disabled config must never probe.
        assert!(!should_skip_keep_awake(Some("OwOMux"), true, false, || panic!("retired OwOMux")));
        assert!(!should_skip_keep_awake(Some("Apple_Terminal"), true, false, || panic!("outside Mux")));
        assert!(!should_skip_keep_awake(None, true, false, || panic!("unset TERM_PROGRAM")));
        assert!(!should_skip_keep_awake(Some("OwO-Mux"), false, false, || panic!("disabled")));
        assert!(!should_skip_keep_awake(Some("OwO-Mux"), true, true, || panic!("over SSH")));
    }

    #[test]
    fn parses_mux_keep_alive_status_json() {
        assert!(parse_mux_keep_alive_enabled(r#"{"service_id":"mux","caffeine":{"mode":"always","active":true,"window":true,"error":null}}"#));
        assert!(!parse_mux_keep_alive_enabled(r#"{"service_id":"mux","caffeine":{"mode":"off","active":false,"window":true,"error":null}}"#));
        assert!(!parse_mux_keep_alive_enabled(r#"{"caffeine":{"active":"true"}}"#));
        assert!(!parse_mux_keep_alive_enabled(r#"{"caffeine":true,"enabled":true}"#));
        assert!(parse_mux_keep_alive_enabled(r#"{"enabled":true,"popover_open":false,"error":null}"#));
        assert!(parse_mux_keep_alive_enabled("{\n  \"popover_open\": false,\n  \"enabled\" : true \n}"));
        assert!(!parse_mux_keep_alive_enabled(r#"{"enabled":false,"popover_open":false}"#));
        assert!(!parse_mux_keep_alive_enabled(r#"{"error":{"code":"server_unavailable","message":"not running"}}"#));
        assert!(!parse_mux_keep_alive_enabled(r#"{"nested":{"enabled":true},"enabled":false}"#));
        assert!(!parse_mux_keep_alive_enabled(r#"{"headline":"\"enabled\":true","popover_open":false}"#));
        assert!(!parse_mux_keep_alive_enabled(r#"{"enabled":"true"}"#));
        assert!(!parse_mux_keep_alive_enabled(r#"{"enabled":trueish}"#));
        assert!(!parse_mux_keep_alive_enabled(r#"{"e\nabled":true}"#));
        assert!(!parse_mux_keep_alive_enabled(r#"{"enabled":true"#));
        assert!(parse_mux_keep_alive_enabled(r#"{"headline":"☕ awake — active","enabled":true}"#));
        assert!(!parse_mux_keep_alive_enabled("not json"));
    }


    #[test]
    fn formats_awake_footer_for_each_state() {
        assert_eq!(
            format_awake_footer(KeepAwakeState::NativeAssertion, 90),
            " · ☕ awake 1m"
        );
        assert_eq!(
            format_awake_footer(KeepAwakeState::DelegatedToMux, 90),
            " · ☕ awake (mux)"
        );
        assert_eq!(format_awake_footer(KeepAwakeState::Inactive, 90), "");
    }


}

//! `owo-monitor`: terminal dashboard for Apple Silicon macOS dev machines and live agent sessions.
//! Displays CPU (with native `IOReport` P/E-cluster + GPU/ANE telemetry on Apple Silicon),
//! memory (with Mach `host_statistics64` compressed memory), memory by process, storage,
//! disk by project, per-process network, live agent sessions (pure-Rust JSONL scanner),
//! and cached plan usage (`$OWO_HOME/cache/usage.txt`) while holding the Mac awake via IOKit.

#[cfg(target_os = "macos")]
mod macos;
mod sessions;

use std::collections::HashMap;
use std::env;
use std::ffi::OsStr;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant, SystemTime};

use crossterm::event::{self, Event, KeyCode, KeyEventKind};
use ratatui::Frame;
use ratatui::layout::{Constraint, Layout, Rect};
use ratatui::style::{Color, Modifier, Style};
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, Cell, Gauge, Paragraph, Row, Table};
use sysinfo::{Disks, Pid, ProcessesToUpdate, System};

use sessions::{JsonValue, Sessions, obj_get, parse_json, scan_sessions};

/// Default harness home directory name under `$HOME` when `OWO_HOME` is unset.
const DEFAULT_OWO_DIR_NAME: &str = ".owo";

/// Legacy harness home directory name under `$HOME`, used when `~/.owo` is absent.
const LEGACY_OWO_DIR_NAME: &str = "context";

/// Default project root under `$HOME` when neither `OWO_PROJECTS_DIR` nor `PROJECT_ROOT` is set.
const DEFAULT_PROJECT_ROOT: &str = "code";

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

/// Directory entries that identify a project root during the `DISK BY PROJECT` walk.
const MARKERS: [&str; 4] = [".git", "AGENTS.md", "context", "docs"];

/// Maximum accepted byte size for `~/.config/owo/harness.toml` (64 KiB, per `policies/security.md`).
const MAX_HARNESS_TOML_BYTES: u64 = 64 * 1024;

/// Default and schema bounds for `[monitor]` intervals and string limits (`schemas/v1/harness.schema.json`).
const DEFAULT_REFRESH_INTERVAL_MS: u64 = 1000;
const MIN_REFRESH_INTERVAL_MS: u64 = 250;
const MAX_REFRESH_INTERVAL_MS: u64 = 10_000;
const DEFAULT_DISK_SCAN_INTERVAL_MINS: u64 = 30;
const MIN_DISK_SCAN_INTERVAL_MINS: u64 = 5;
const MAX_DISK_SCAN_INTERVAL_MINS: u64 = 240;
const DEFAULT_SESSION_SCAN_INTERVAL_SECS: u64 = 15;
const MIN_SESSION_SCAN_INTERVAL_SECS: u64 = 5;
const MAX_SESSION_SCAN_INTERVAL_SECS: u64 = 300;
const MAX_CONFIG_PATH_LEN: usize = 512;
const MAX_MARKER_LEN: usize = 64;
const MAX_PROJECT_MARKERS: usize = 16;

/// Maximum directory depth walked under the projects root before giving up.
const MAX_PROJECT_WALK_DEPTH: usize = 3;

/// Width of the bouncing-ball track in the footer, in terminal cells.
const TRACK: usize = 8;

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

/// Machine-specific settings read once at startup from `$OWO_HOME/machine.env`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct MachineConfig {
    /// Glob relative to `$HOME` (or absolute) matching agent session transcripts; `None` disables scanning.
    session_logs_glob: Option<String>,
    /// Lowercased process keywords from `AI_PROCESS_KEYWORDS` merged with [`AI_HINTS`].
    ai_process_keywords: Vec<String>,
    /// Configured projects folder from `PROJECT_ROOT` (relative to `$HOME` or absolute).
    project_root: Option<String>,
}

/// Non-secret `[workspace]` settings parsed from `~/.config/owo/harness.toml`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct WorkspaceConfig {
    /// Configured `$OWO_HOME` path (overridden by explicit `OWO_HOME` env var).
    owo_home: Option<String>,
    /// Configured projects root (overridden by `OWO_PROJECTS_DIR`, overrides `machine.env` `PROJECT_ROOT`).
    projects_dir: Option<String>,
}

/// Non-secret `[monitor]` settings parsed from `~/.config/owo/harness.toml`.
#[derive(Clone, Debug, PartialEq, Eq)]
struct MonitorConfig {
    /// Main TUI refresh interval in milliseconds (`250..=10000`, default `1000`).
    refresh_interval_ms: u64,
    /// Project disk scan interval in minutes (`5..=240`, default `30`).
    disk_scan_interval_mins: u64,
    /// Session transcript scan interval in seconds (`5..=300`, default `15`).
    session_scan_interval_secs: u64,
    /// Whether `owo-monitor` holds a keep-awake assertion while running (default `true`).
    keep_awake: bool,
    /// Whether to skip the native keep-awake assertion when running inside OwO Mux with keep-alive active (default `true`).
    skip_keep_awake_in_mux: bool,
    /// Whether ANSI colours are disabled by config (default `false`; `NO_COLOR` env also enables).
    no_color: bool,
    /// Optional custom path to the 6-column usage TSV (`${OWO_HOME}` and `~` expanded).
    usage_tsv_path: Option<String>,
    /// Directory entry names identifying a project root (default `[".git", "AGENTS.md", "context", "docs"]`).
    project_markers: Vec<String>,
}

impl Default for MonitorConfig {
    fn default() -> Self {
        Self {
            refresh_interval_ms: DEFAULT_REFRESH_INTERVAL_MS,
            disk_scan_interval_mins: DEFAULT_DISK_SCAN_INTERVAL_MINS,
            session_scan_interval_secs: DEFAULT_SESSION_SCAN_INTERVAL_SECS,
            keep_awake: true,
            skip_keep_awake_in_mux: true,
            no_color: false,
            usage_tsv_path: None,
            project_markers: MARKERS.iter().map(|marker| (*marker).to_string()).collect(),
        }
    }
}

/// Declarative settings parsed from `~/.config/owo/harness.toml` (`schemas/v1/harness.schema.json`).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct HarnessConfig {
    workspace: WorkspaceConfig,
    monitor: MonitorConfig,
}

/// Immutable startup context shared with render helpers.
struct AppConfig {
    /// Resolved path to the 6-column agent usage TSV (`${OWO_HOME}/cache/usage.txt` by default).
    usage_tsv_path: Option<PathBuf>,
    /// Human-readable projects root label (`~/...` when under `$HOME`) shown in the panel title.
    projects_display: String,
    /// Lowercased process keywords from `$OWO_HOME/machine.env` for AI process highlighting.
    ai_keywords: Vec<String>,
    /// Whether `SESSION_LOGS_GLOB` was configured in `$OWO_HOME/machine.env`.
    sessions_configured: bool,
    /// Whether ANSI colours are disabled via `NO_COLOR` env or `[monitor].no_color`.
    no_color: bool,
    /// Configured TUI refresh interval in milliseconds.
    refresh_interval_ms: u64,
    /// Configured disk scan interval in minutes.
    disk_scan_interval_mins: u64,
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

    let owo_home = resolve_owo_home(harness.workspace.owo_home.as_deref());
    let machine = load_machine_config(owo_home.as_deref());
    let usage_tsv_path = resolve_usage_tsv_path(
        harness.monitor.usage_tsv_path.as_deref(),
        owo_home.as_deref(),
        &home,
    );

    if snapshot_mode {
        let json = collect_snapshot_json(
            usage_tsv_path.as_deref(),
            machine.session_logs_glob.as_deref(),
            &home,
        );
        println!("{json}");
        return Ok(());
    }

    let _keep_awake_handle = init_keep_awake(
        harness.monitor.keep_awake,
        harness.monitor.skip_keep_awake_in_mux,
    );

    let projects_override = env::var("OWO_PROJECTS_DIR").ok();
    let projects_dir = resolve_projects_dir(
        projects_override.as_deref(),
        harness
            .workspace
            .projects_dir
            .as_deref()
            .or(machine.project_root.as_deref()),
        &home,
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

/// Collects a one-shot machine and agent telemetry snapshot formatted as JSON.
fn collect_snapshot_json(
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
fn format_snapshot_json(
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

fn push_json_f32(out: &mut String, val: f32) {
    if val.is_finite() {
        out.push_str(&format!("{val:.2}"));
    } else {
        out.push_str("null");
    }
}

fn push_json_opt_f32(out: &mut String, val: Option<f32>) {
    match val {
        Some(v) => push_json_f32(out, v),
        None => out.push_str("null"),
    }
}

fn push_json_opt_u64(out: &mut String, val: Option<u64>) {
    match val {
        Some(v) => out.push_str(&v.to_string()),
        None => out.push_str("null"),
    }
}

fn push_json_opt_str(out: &mut String, val: Option<&str>) {
    match val {
        Some(s) => {
            out.push('"');
            push_json_escaped(out, s);
            out.push('"');
        }
        None => out.push_str("null"),
    }
}

fn push_json_escaped(out: &mut String, raw: &str) {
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

/// Acquires a mutex guard, recovering the inner value if a worker thread panicked (RULE-025).
fn lock_recover<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// Resolves `$OWO_HOME` using the harness contract with optional `harness.toml` `[workspace].owo_home`:
/// 1. Explicit non-empty `OWO_HOME` env var
/// 2. Configured `[workspace].owo_home` from `~/.config/owo/harness.toml`
/// 3. `$HOME/.owo` if it exists (directory or symlink)
/// 4. `$HOME/context` if it exists (legacy fallback)
/// 5. `$HOME/.owo` default
///
/// Returns `None` when `OWO_HOME`, configured `owo_home`, and `HOME` are all unset or empty.
fn resolve_owo_home_from_config(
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
    if let Some(configured) = config_owo_home.map(str::trim).filter(|value| !value.is_empty())
        && let Some(expanded) = expand_config_path(configured, home_dir.as_deref())
    {
        return Some(expanded);
    }
    let home_dir = home_dir?;
    let default_dir = home_dir.join(DEFAULT_OWO_DIR_NAME);
    if fs::symlink_metadata(&default_dir).is_ok() {
        return Some(default_dir);
    }
    let legacy_dir = home_dir.join(LEGACY_OWO_DIR_NAME);
    if fs::symlink_metadata(&legacy_dir).is_ok() {
        return Some(legacy_dir);
    }
    Some(default_dir)
}

/// Resolves `$OWO_HOME` using the 4-step environment/home contract without config overlay.
#[cfg(test)]
fn resolve_owo_home_from(owo_home: Option<&OsStr>, home: Option<&OsStr>) -> Option<PathBuf> {
    resolve_owo_home_from_config(owo_home, None, home)
}

/// Resolves `$OWO_HOME` from the current process environment and optional `harness.toml` setting.
fn resolve_owo_home(config_owo_home: Option<&str>) -> Option<PathBuf> {
    let owo_home = env::var_os("OWO_HOME");
    let home = env::var_os("HOME");
    resolve_owo_home_from_config(owo_home.as_deref(), config_owo_home, home.as_deref())
}

/// Expands `~` / `~/` or relative paths against `home`, returning `None` if `~` needs a missing `home`.
fn expand_config_path(raw: &str, home: Option<&Path>) -> Option<PathBuf> {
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

/// Substitutes `${OWO_HOME}` and word-bounded `$OWO_HOME` (followed by `/` or end-of-string).
fn expand_owo_home_var(raw: &str, owo_home_str: &str) -> String {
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

/// Resolves the agent usage TSV path from `[monitor].usage_tsv_path`, expanding `${OWO_HOME}` and `~`.
fn resolve_usage_tsv_path(
    configured: Option<&str>,
    owo_home: Option<&Path>,
    home: &Path,
) -> Option<PathBuf> {
    let Some(raw) = configured.map(str::trim).filter(|value| !value.is_empty()) else {
        return usage_path(owo_home);
    };
    let needs_owo_home = raw.contains("${OWO_HOME}")
        || raw.match_indices("$OWO_HOME").any(|(idx, _)| {
            raw.as_bytes()
                .get(idx + "$OWO_HOME".len())
                .is_none_or(|&b| !(b.is_ascii_alphanumeric() || b == b'_'))
        });
    let expanded_var = if needs_owo_home {
        let owo_home_str = owo_home?.to_string_lossy();
        expand_owo_home_var(raw, &owo_home_str)
    } else {
        raw.to_string()
    };
    expand_config_path(&expanded_var, Some(home))
}

/// Normalizes redundant slashes and trailing separators via `Path::components`.
fn normalize_path(path: &Path) -> PathBuf {
    path.components().collect()
}

/// Loads `$OWO_HOME/machine.env`, falling back to defaults when the file is absent or unreadable.
fn load_machine_config(owo_home: Option<&Path>) -> MachineConfig {
    let Some(home) = owo_home else {
        return MachineConfig::default();
    };
    let Ok(contents) = fs::read_to_string(home.join("machine.env")) else {
        return MachineConfig::default();
    };
    parse_machine_env(&contents)
}

/// Parses quoted `KEY="value"` / `KEY='value'` assignments from `machine.env`, skipping comments and arrays.
fn parse_machine_env(contents: &str) -> MachineConfig {
    let mut config = MachineConfig::default();
    for raw_line in contents.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let Some((key, raw_value)) = line.split_once('=') else {
            continue;
        };
        let key = key.trim();
        let Some(value) = unquote_env_value(raw_value.trim()) else {
            continue;
        };
        match key {
            "SESSION_LOGS_GLOB" => {
                let trimmed = value.trim();
                config.session_logs_glob = (!trimmed.is_empty()).then(|| trimmed.to_string());
            }
            "AI_PROCESS_KEYWORDS" => {
                config.ai_process_keywords = value
                    .split_whitespace()
                    .map(str::to_lowercase)
                    .filter(|token| !token.is_empty())
                    .collect();
            }
            "PROJECT_ROOT" => {
                let trimmed = value.trim();
                config.project_root = (!trimmed.is_empty()).then(|| trimmed.to_string());
            }
            _ => {}
        }
    }
    config
}

/// Unquotes a single- or double-quoted shell value, returning `None` for arrays or unquoted values.
fn unquote_env_value(raw: &str) -> Option<String> {
    if raw.len() >= 2 && raw.starts_with('\'') && raw.ends_with('\'') {
        let inner = &raw[1..raw.len() - 1];
        return Some(inner.replace("'\\''", "'"));
    }
    if raw.len() >= 2 && raw.starts_with('"') && raw.ends_with('"') {
        let inner = &raw[1..raw.len() - 1];
        let mut out = String::with_capacity(inner.len());
        let mut chars = inner.chars();
        while let Some(ch) = chars.next() {
            if ch == '\\' {
                match chars.next() {
                    Some(escaped @ ('"' | '\\')) => out.push(escaped),
                    Some(other) => {
                        out.push('\\');
                        out.push(other);
                    }
                    None => out.push('\\'),
                }
            } else {
                out.push(ch);
            }
        }
        return Some(out);
    }
    None
}

/// Resolves the scanned projects directory in precedence order:
/// `OWO_PROJECTS_DIR` env var -> `PROJECT_ROOT` from `machine.env` -> `$HOME/code`.
fn resolve_projects_dir(
    env_override: Option<&str>,
    config_root: Option<&str>,
    home: &Path,
) -> PathBuf {
    let raw = env_override
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .or_else(|| config_root.map(str::trim).filter(|value| !value.is_empty()))
        .unwrap_or(DEFAULT_PROJECT_ROOT);

    expand_config_path(raw, Some(home)).unwrap_or_else(|| normalize_path(&home.join(DEFAULT_PROJECT_ROOT)))
}

/// Formats `root` for the `DISK BY PROJECT` panel title, shortening `$HOME/` prefixes to `~/`.
fn display_root_label(root: &Path, home: &Path) -> String {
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
fn should_skip_keep_awake<F>(
    term_program: Option<&str>,
    skip_in_mux: bool,
    is_ssh: bool,
    probe_mux_keep_alive: F,
) -> bool
where
    F: FnOnce() -> bool,
{
    skip_in_mux && !is_ssh && term_program == Some("OwOMux") && probe_mux_keep_alive()
}

/// Loads `~/.config/owo/harness.toml`, failing closed to defaults on missing, symlinked,
/// group-/world-writable (`policies/security.md` §3), oversized, or schema-invalid files.
fn load_harness_config(home: &Path) -> HarnessConfig {
    let cfg_dir = home.join(".config").join("owo");
    let Ok(dir_meta) = fs::symlink_metadata(&cfg_dir) else {
        return HarnessConfig::default();
    };
    if dir_meta.file_type().is_symlink() || !dir_meta.file_type().is_dir() {
        return HarnessConfig::default();
    }
    if is_group_or_world_writable(&dir_meta) {
        return HarnessConfig::default();
    }

    let path = cfg_dir.join("harness.toml");
    let Ok(file_meta) = fs::symlink_metadata(&path) else {
        return HarnessConfig::default();
    };
    if file_meta.file_type().is_symlink()
        || !file_meta.file_type().is_file()
        || file_meta.len() > MAX_HARNESS_TOML_BYTES
    {
        return HarnessConfig::default();
    }
    if is_group_or_world_writable(&file_meta) {
        return HarnessConfig::default();
    }

    let Ok(file) = fs::File::open(&path) else {
        return HarnessConfig::default();
    };
    let Ok(opened_meta) = file.metadata() else {
        return HarnessConfig::default();
    };
    if !opened_meta.file_type().is_file()
        || opened_meta.len() > MAX_HARNESS_TOML_BYTES
        || is_group_or_world_writable(&opened_meta)
        || !same_unix_file_and_owner(&dir_meta, &file_meta, &opened_meta)
    {
        return HarnessConfig::default();
    }
    let mut raw = Vec::new();
    if file
        .take(MAX_HARNESS_TOML_BYTES + 1)
        .read_to_end(&mut raw)
        .is_err()
        || raw.len() as u64 > MAX_HARNESS_TOML_BYTES
    {
        return HarnessConfig::default();
    }
    let Ok(contents) = String::from_utf8(raw) else {
        return HarnessConfig::default();
    };
    parse_harness_toml(&contents)
}

/// Returns `true` on Unix when the opened fd matches the `lstat` inode/device and shares the directory owner.
#[cfg(unix)]
fn same_unix_file_and_owner(
    dir_meta: &fs::Metadata,
    lstat_meta: &fs::Metadata,
    opened_meta: &fs::Metadata,
) -> bool {
    use std::os::unix::fs::MetadataExt;
    lstat_meta.dev() == opened_meta.dev()
        && lstat_meta.ino() == opened_meta.ino()
        && dir_meta.uid() == opened_meta.uid()
}

#[cfg(not(unix))]
fn same_unix_file_and_owner(
    _dir_meta: &fs::Metadata,
    _lstat_meta: &fs::Metadata,
    _opened_meta: &fs::Metadata,
) -> bool {
    true
}

/// Returns `true` on Unix when group-write or other-write bits (`0o022`) are set.
#[cfg(unix)]
fn is_group_or_world_writable(meta: &fs::Metadata) -> bool {
    use std::os::unix::fs::PermissionsExt;
    meta.permissions().mode() & 0o022 != 0
}

#[cfg(not(unix))]
fn is_group_or_world_writable(_meta: &fs::Metadata) -> bool {
    false
}

/// Tracks whether the current TOML character sits inside a single- or double-quoted string.
#[derive(Default)]
struct TomlQuoteState {
    in_double: bool,
    in_single: bool,
    escaped: bool,
}

impl TomlQuoteState {
    /// Advances state for `ch` and returns `true` only when `ch` is an unquoted character.
    fn step_unquoted(&mut self, ch: char) -> bool {
        if self.in_double {
            if self.escaped {
                self.escaped = false;
            } else if ch == '\\' {
                self.escaped = true;
            } else if ch == '"' {
                self.in_double = false;
            }
            return false;
        }
        if self.in_single {
            if ch == '\'' {
                self.in_single = false;
            }
            return false;
        }
        match ch {
            '"' => {
                self.in_double = true;
                false
            }
            '\'' => {
                self.in_single = true;
                false
            }
            _ => true,
        }
    }

    fn is_open(&self) -> bool {
        self.in_double || self.in_single
    }
}

/// Strips TOML `#` comments outside quoted strings and trims surrounding whitespace.
fn strip_toml_comment(raw: &str) -> &str {
    let mut state = TomlQuoteState::default();
    for (idx, ch) in raw.char_indices() {
        if state.step_unquoted(ch) && ch == '#' {
            return raw[..idx].trim();
        }
    }
    raw.trim()
}

/// Returns the net `[` minus `]` nesting delta outside quoted strings.
fn bracket_balance(text: &str) -> isize {
    let mut state = TomlQuoteState::default();
    let mut depth: isize = 0;
    for ch in text.chars() {
        if state.step_unquoted(ch) {
            if ch == '[' {
                depth += 1;
            } else if ch == ']' {
                depth -= 1;
            }
        }
    }
    depth
}

/// Parses a single- or double-quoted TOML string value.
fn parse_toml_string(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.len() >= 2 && trimmed.starts_with('\'') && trimmed.ends_with('\'') {
        let inner = &trimmed[1..trimmed.len() - 1];
        if inner.contains('\'') {
            return None;
        }
        return Some(inner.to_string());
    }
    if trimmed.len() >= 2 && trimmed.starts_with('"') && trimmed.ends_with('"') {
        let inner = &trimmed[1..trimmed.len() - 1];
        let mut out = String::with_capacity(inner.len());
        let mut chars = inner.chars();
        while let Some(ch) = chars.next() {
            if ch == '\\' {
                match chars.next()? {
                    '"' => out.push('"'),
                    '\\' => out.push('\\'),
                    'n' => out.push('\n'),
                    'r' => out.push('\r'),
                    't' => out.push('\t'),
                    _ => return None,
                }
            } else if ch == '"' {
                return None;
            } else {
                out.push(ch);
            }
        }
        return Some(out);
    }
    None
}

/// Validates a non-empty bounded path string with no control characters or `..` traversal components.
fn parse_toml_path(raw: &str) -> Option<String> {
    let value = parse_toml_string(raw)?;
    let trimmed = value.trim();
    if trimmed.is_empty()
        || trimmed.len() > MAX_CONFIG_PATH_LEN
        || trimmed.bytes().any(|b| b < 0x20 || b == 0x7F)
        || Path::new(trimmed)
            .components()
            .any(|component| matches!(component, std::path::Component::ParentDir))
    {
        return None;
    }
    Some(trimmed.to_string())
}

/// Parses a non-negative TOML integer with optional `_` separators within `min..=max`.
fn parse_toml_u64_in_range(raw: &str, min: u64, max: u64) -> Option<u64> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.starts_with('_')
        || trimmed.ends_with('_')
        || trimmed.contains("__")
    {
        return None;
    }
    let compact: String = trimmed.chars().filter(|&ch| ch != '_').collect();
    if compact.is_empty() || !compact.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let val = compact.parse::<u64>().ok()?;
    (min..=max).contains(&val).then_some(val)
}

/// Parses a TOML boolean (`true` or `false`).
fn parse_toml_bool(raw: &str) -> Option<bool> {
    match raw.trim() {
        "true" => Some(true),
        "false" => Some(false),
        _ => None,
    }
}

/// Parses a TOML array of safe single-segment project marker names (at most `MAX_PROJECT_MARKERS`).
fn parse_toml_project_markers(raw: &str) -> Option<Vec<String>> {
    let trimmed = raw.trim();
    let inner = trimmed.strip_prefix('[')?.strip_suffix(']')?.trim();
    if inner.is_empty() {
        return Some(Vec::new());
    }
    let mut items = Vec::new();
    let mut state = TomlQuoteState::default();
    let mut start = 0;
    let mut push_segment = |segment: &str| -> Option<()> {
        let seg = segment.trim();
        if seg.is_empty() {
            return None;
        }
        let marker = parse_toml_string(seg)?;
        if marker.is_empty()
            || marker.len() > MAX_MARKER_LEN
            || marker == "."
            || marker == ".."
            || marker.contains('/')
            || marker.contains('\\')
            || marker.bytes().any(|b| b < 0x20 || b == 0x7F)
        {
            return None;
        }
        if items.len() >= MAX_PROJECT_MARKERS {
            return None;
        }
        items.push(marker);
        Some(())
    };
    for (idx, ch) in inner.char_indices() {
        if state.step_unquoted(ch) && ch == ',' {
            push_segment(&inner[start..idx])?;
            start = idx + 1;
        }
    }
    if state.is_open() {
        return None;
    }
    let tail = inner[start..].trim();
    if !tail.is_empty() {
        push_segment(tail)?;
    }
    Some(items)
}

/// Parses `~/.config/owo/harness.toml` per `schemas/v1/harness.schema.json`.
/// Fails closed to [`HarnessConfig::default`] if `schema_version` is missing or not `1`;
/// individual out-of-range or malformed fields fall back to their schema defaults.
fn parse_harness_toml(contents: &str) -> HarnessConfig {
    let mut config = HarnessConfig::default();
    let mut schema_version: Option<u64> = None;
    let mut section = String::new();
    let mut lines = contents.lines();

    while let Some(raw_line) = lines.next() {
        let line = strip_toml_comment(raw_line);
        if line.is_empty() {
            continue;
        }
        if line.starts_with("[[") && line.ends_with("]]") {
            section = "[[".to_string();
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') {
            section = line[1..line.len() - 1].trim().to_string();
            continue;
        }
        let Some((raw_key, raw_value_start)) = line.split_once('=') else {
            continue;
        };
        let key = raw_key.trim();
        let mut value = raw_value_start.trim().to_string();
        if value.starts_with('[') {
            let mut depth = bracket_balance(&value);
            while depth > 0 {
                let Some(next_line) = lines.next() else {
                    break;
                };
                let stripped = strip_toml_comment(next_line);
                if !stripped.is_empty() {
                    value.push(' ');
                    value.push_str(stripped);
                    depth += bracket_balance(stripped);
                }
            }
        }

        let (sec, field) = if section.is_empty() {
            if let Some((prefix, rest)) = key.split_once('.') {
                (prefix.trim(), rest.trim())
            } else {
                ("", key)
            }
        } else {
            (section.as_str(), key)
        };

        match (sec, field) {
            ("", "schema_version") => {
                schema_version = parse_toml_u64_in_range(&value, 0, u64::MAX);
                if schema_version.is_none() {
                    return HarnessConfig::default();
                }
            }
            ("workspace", "owo_home") => {
                if let Some(path) = parse_toml_path(&value) {
                    config.workspace.owo_home = Some(path);
                }
            }
            ("workspace", "projects_dir") => {
                if let Some(path) = parse_toml_path(&value) {
                    config.workspace.projects_dir = Some(path);
                }
            }
            ("workspace", "auto_execute_in_zone_b") => {
                if parse_toml_bool(&value) != Some(false) {
                    return HarnessConfig::default();
                }
            }
            ("monitor", "refresh_interval_ms") => {
                if let Some(ms) = parse_toml_u64_in_range(
                    &value,
                    MIN_REFRESH_INTERVAL_MS,
                    MAX_REFRESH_INTERVAL_MS,
                ) {
                    config.monitor.refresh_interval_ms = ms;
                }
            }
            ("monitor", "disk_scan_interval_mins") => {
                if let Some(mins) = parse_toml_u64_in_range(
                    &value,
                    MIN_DISK_SCAN_INTERVAL_MINS,
                    MAX_DISK_SCAN_INTERVAL_MINS,
                ) {
                    config.monitor.disk_scan_interval_mins = mins;
                }
            }
            ("monitor", "session_scan_interval_secs") => {
                if let Some(secs) = parse_toml_u64_in_range(
                    &value,
                    MIN_SESSION_SCAN_INTERVAL_SECS,
                    MAX_SESSION_SCAN_INTERVAL_SECS,
                ) {
                    config.monitor.session_scan_interval_secs = secs;
                }
            }
            ("monitor", "keep_awake") => {
                if let Some(flag) = parse_toml_bool(&value) {
                    config.monitor.keep_awake = flag;
                }
            }
            ("monitor", "skip_keep_awake_in_mux") => {
                if let Some(flag) = parse_toml_bool(&value) {
                    config.monitor.skip_keep_awake_in_mux = flag;
                }
            }
            ("monitor", "no_color") => {
                if let Some(flag) = parse_toml_bool(&value) {
                    config.monitor.no_color = flag;
                }
            }
            ("monitor", "usage_tsv_path") => {
                if let Some(path) = parse_toml_path(&value) {
                    config.monitor.usage_tsv_path = Some(path);
                }
            }
            ("monitor", "project_markers") => {
                if let Some(markers) = parse_toml_project_markers(&value) {
                    config.monitor.project_markers = markers;
                }
            }
            _ => {}
        }
    }

    if schema_version != Some(1) {
        return HarnessConfig::default();
    }
    config
}

/// Queries `owo-mux ctl keep-alive status` and returns `true` only when keep-alive is active.
fn probe_mux_keep_alive_active() -> bool {
    let Ok(output) = Command::new("owo-mux")
        .args(["ctl", "keep-alive", "status"])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
    else {
        return false;
    };
    output.status.success()
        && parse_mux_keep_alive_enabled(&String::from_utf8_lossy(&output.stdout))
}

/// Returns `true` iff `json` is a JSON object whose top-level `"enabled"` field is boolean `true`.
fn parse_mux_keep_alive_enabled(json: &str) -> bool {
    matches!(
        parse_json(json),
        Some(JsonValue::Object(ref fields)) if matches!(obj_get(fields, "enabled"), Some(JsonValue::Bool(true)))
    )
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
fn sample_net_bytes() -> HashMap<u32, (u64, u64)> {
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
fn compute_net_rates(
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
fn find_projects(dir: &Path, depth: usize, markers: &[String], out: &mut Vec<PathBuf>) {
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
fn parse_du(s: &str, root: &str) -> DirUsage {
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

/// Renders the full 8-panel dashboard and footer bar into `frame`.
#[allow(clippy::too_many_arguments)]
fn draw(
    frame: &mut Frame,
    config: &AppConfig,
    sys: &System,
    disks: &Disks,
    rates: &NetRates,
    dirs: &DirUsage,
    sessions: &Sessions,
    silicon: &SiliconMetrics,
    tick: usize,
) {
    let [body, bottom, footer] = Layout::vertical([
        Constraint::Min(0),
        Constraint::Length(10),
        Constraint::Length(1),
    ])
    .areas(frame.area());
    let [left, right] = Layout::horizontal([Constraint::Percentage(50); 2]).areas(body);
    let cores = sys.cpus().len() as u16;
    let silicon_summary = format_silicon_summary(silicon);
    let extra_cpu_rows = u16::from(silicon_summary.is_some());
    let [cpu, mem, memtop] = Layout::vertical([
        Constraint::Length(cores + 4 + extra_cpu_rows),
        Constraint::Length(5),
        Constraint::Min(4),
    ])
    .areas(left);
    let [sess, net] = Layout::vertical([Constraint::Percentage(50); 2]).areas(right);
    let [storage, hogs, usage_area] =
        Layout::horizontal([Constraint::Ratio(1, 3); 3]).areas(bottom);
    let [hint, clock] =
        Layout::horizontal([Constraint::Min(0), Constraint::Length(21)]).areas(footer);

    draw_cpu(frame, cpu, sys, silicon_summary.as_deref(), config.no_color);
    draw_mem(frame, mem, sys, silicon.compressed_mem_bytes, config.no_color);
    draw_memtop(frame, memtop, sys, config.no_color);
    draw_storage(frame, storage, disks, config.no_color);
    draw_hogs(frame, hogs, dirs, &config.projects_display, config.no_color);
    draw_sessions(frame, sess, sessions, config.sessions_configured, config.no_color);
    draw_net(frame, net, sys, rates, &config.ai_keywords, config.no_color);
    draw_agent_usage(
        frame,
        usage_area,
        config.usage_tsv_path.as_deref(),
        config.no_color,
    );

    let awake = format_awake_footer(
        AWAKE.get().copied().unwrap_or(KeepAwakeState::Inactive),
        tick as u64 * FRAME_MS as u64 / 1000,
    );
    let refresh_label = if config.refresh_interval_ms.is_multiple_of(1000) {
        format!("{}s", config.refresh_interval_ms / 1000)
    } else {
        format!("{}ms", config.refresh_interval_ms)
    };
    let net_label = if cfg!(target_os = "macos") {
        "network 2s (native)"
    } else {
        "network 2s"
    };
    frame.render_widget(
        Line::from(format!(
            " q/esc quit · cpu+mem {refresh_label} · {net_label} · du {}m{awake} ",
            config.disk_scan_interval_mins
        ))
        .style(fg_style(Color::DarkGray, config.no_color)),
        hint,
    );
    frame.render_widget(
        Line::from(format!("{} {} ", bounce(tick), now_local()))
            .style(fg_style(Color::Cyan, config.no_color))
            .right_aligned(),
        clock,
    );
}

/// Renders the `AGENT USAGE` panel from the configured usage TSV path, supporting partial rows.
fn draw_agent_usage(frame: &mut Frame, area: Rect, usage_file: Option<&Path>, no_color: bool) {
    let usage = agent_usage(usage_file);
    // saturating_sub + max(0) - future or extreme timestamps clamp age to zero instead of overflowing
    let age = usage
        .as_ref()
        .map_or(0, |row| epoch().saturating_sub(row.ts).max(0));
    let title = if age > USAGE_STALE_SECS {
        format!(" AGENT USAGE  (stale {}m) ", age / 60)
    } else {
        " AGENT USAGE ".to_string()
    };
    let block = Block::default().borders(Borders::ALL).title(title);
    let inner = block.inner(area);
    frame.render_widget(block, area);

    let Some(usage) = usage else {
        let cached = usage_file.is_some_and(Path::exists);
        let why = if cached {
            "usage row unreadable - statusline format changed?"
        } else {
            "no usage cached - needs the statusline in a live session"
        };
        frame.render_widget(
            Paragraph::new(Span::styled(why, fg_style(Color::DarkGray, no_color))),
            inner,
        );
        return;
    };

    let [five, seven, _, pace] = Layout::vertical([Constraint::Length(1); 4]).areas(inner);
    frame.render_widget(
        usage_gauge("5h", usage.five_pct, usage.five_reset.as_deref(), no_color),
        five,
    );
    frame.render_widget(
        usage_gauge(
            "7d",
            usage.seven_pct,
            usage.seven_reset.as_deref(),
            no_color,
        ),
        seven,
    );

    let pace_line = match usage.pace {
        Some(delta) => {
            // Ahead of the even-burn line is slack; behind it burns the weekly budget early.
            let (mood, color) = match delta {
                p if p >= 5 => ("\u{1f634} coasting", Color::Green),
                p if p > -5 => ("\u{1f44c} on pace", Color::Green),
                p if p > -15 => ("\u{1f525} burning fast", Color::Yellow),
                _ => ("\u{1f525}\u{1f525} torching it", Color::Red),
            };
            Line::from(vec![
                Span::raw("pace "),
                Span::styled(format!("{delta:+}%"), fg_style(color, no_color)),
                Span::raw(format!("  {mood}")),
            ])
        }
        None => Line::from(Span::styled(
            "pace --",
            fg_style(Color::DarkGray, no_color),
        )),
    };
    frame.render_widget(Paragraph::new(pace_line), pace);
}

/// Builds a quota-window gauge (`5h` or `7d`), rendering `--` when the metric is missing.
fn usage_gauge<'a>(
    prefix: &str,
    pct_value: Option<f32>,
    reset: Option<&str>,
    no_color: bool,
) -> Gauge<'a> {
    match pct_value {
        Some(value) => {
            let label = match reset {
                Some(countdown) => format!("{prefix}  {value:.0}%   \u{21ba}{countdown}"),
                None => format!("{prefix}  {value:.0}%"),
            };
            gauge(value, &label, no_color)
        }
        None => Gauge::default()
            .gauge_style(fg_style(Color::DarkGray, no_color))
            .ratio(0.0)
            .label(format!("{prefix}  --")),
    }
}

/// Formats a compact one-line Apple Silicon P/E-cluster + GPU/ANE residency/watts summary.
fn format_silicon_summary(metrics: &SiliconMetrics) -> Option<String> {
    let mut parts = Vec::new();
    if let Some(e) = metrics.e_cluster_pct {
        parts.push(format!("E {e:.0}%"));
    }
    if let Some(p) = metrics.p_cluster_pct {
        parts.push(format!("P {p:.0}%"));
    }
    if let Some(g) = metrics.gpu_pct {
        parts.push(format!("GPU {g:.0}%"));
    }
    let mut watts = Vec::new();
    if let Some(cw) = metrics.cpu_watts {
        watts.push(format!("CPU {cw:.1}W"));
    }
    if let Some(gw) = metrics.gpu_watts {
        watts.push(format!("GPU {gw:.1}W"));
    }
    if let Some(aw) = metrics.ane_watts {
        watts.push(format!("ANE {aw:.1}W"));
    }
    if !watts.is_empty() {
        parts.push(watts.join(" "));
    }
    (!parts.is_empty()).then(|| parts.join(" · "))
}

/// Renders global CPU usage gauge, optional Apple Silicon cluster/power summary, and per-core bars.
fn draw_cpu(
    frame: &mut Frame,
    area: Rect,
    sys: &System,
    silicon_summary: Option<&str>,
    no_color: bool,
) {
    let block = Block::default().borders(Borders::ALL).title(" CPU ");
    let inner = block.inner(area);
    frame.render_widget(block, area);

    let global = sys.global_cpu_usage();
    let per_core = if let Some(summary) = silicon_summary {
        let [total, silicon_row, cores_area] = Layout::vertical([
            Constraint::Length(1),
            Constraint::Length(1),
            Constraint::Min(0),
        ])
        .areas(inner);
        frame.render_widget(gauge(global, &format!("{global:5.1}% total"), no_color), total);
        frame.render_widget(
            Paragraph::new(Span::styled(summary, fg_style(Color::Cyan, no_color))),
            silicon_row,
        );
        cores_area
    } else {
        let [total, cores_area] =
            Layout::vertical([Constraint::Length(1), Constraint::Min(0)]).areas(inner);
        frame.render_widget(gauge(global, &format!("{global:5.1}% total"), no_color), total);
        cores_area
    };

    let lines: Vec<Line> = sys
        .cpus()
        .iter()
        .enumerate()
        .map(|(i, cpu)| {
            let usage = cpu.cpu_usage();
            Line::from(vec![
                Span::raw(format!("{i:>3} ")),
                Span::styled(bar(usage, 20), fg_style(load_color(usage), no_color)),
                Span::raw(format!(" {usage:5.1}%")),
            ])
        })
        .collect();
    frame.render_widget(Paragraph::new(lines), per_core);
}

/// Renders RAM and swap gauges, showing Mach compressed memory in the title when available.
fn draw_mem(
    frame: &mut Frame,
    area: Rect,
    sys: &System,
    compressed_mem_bytes: Option<u64>,
    no_color: bool,
) {
    let title = match compressed_mem_bytes.filter(|&b| b > 0) {
        Some(comp) => format!(" MEMORY  (comp {}) ", bytes(comp)),
        None => " MEMORY ".to_string(),
    };
    let block = Block::default().borders(Borders::ALL).title(title);
    let inner = block.inner(area);
    frame.render_widget(block, area);
    let [ram, swap] = Layout::vertical([Constraint::Length(1), Constraint::Length(1)]).areas(inner);

    let used = pct(sys.used_memory(), sys.total_memory());
    frame.render_widget(
        gauge(
            used,
            &format!(
                "RAM  {} / {}",
                bytes(sys.used_memory()),
                bytes(sys.total_memory())
            ),
            no_color,
        ),
        ram,
    );
    let swap_pct = pct(sys.used_swap(), sys.total_swap());
    frame.render_widget(
        gauge(
            swap_pct,
            &format!(
                "SWAP {} / {}",
                bytes(sys.used_swap()),
                bytes(sys.total_swap())
            ),
            no_color,
        ),
        swap,
    );
}

// ponytail: per-process RSS summed by name, so shared pages are double counted. Good
// enough to answer "who is eating the RAM"; use `footprint`/vmmap for exact numbers.
/// Renders top processes by summed resident memory.
fn draw_memtop(frame: &mut Frame, area: Rect, sys: &System, no_color: bool) {
    let total = sys.total_memory();
    let block = Block::default()
        .borders(Borders::ALL)
        .title(format!(" MEMORY BY PROCESS  (of {}) ", bytes(total)));
    let inner = block.inner(area);
    frame.render_widget(block, area);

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
    let mut top: Vec<_> = by_name.into_iter().collect();
    top.sort_by_key(|(_, mem_bytes)| std::cmp::Reverse(*mem_bytes));

    let lines: Vec<Line> = top
        .iter()
        .take(inner.height as usize)
        .map(|(name, mem_bytes)| {
            let share = pct(*mem_bytes, total);
            Line::from(vec![
                Span::raw(format!("{name:<20.20} ")),
                Span::styled(
                    bar(share * 3.0, 12),
                    fg_style(load_color(share * 3.0), no_color),
                ),
                Span::raw(format!(" {:>8} {share:4.1}%", bytes(*mem_bytes))),
            ])
        })
        .collect();
    frame.render_widget(Paragraph::new(lines), inner);
}

/// Renders project disk usage bars under the configured projects directory.
fn draw_hogs(
    frame: &mut Frame,
    area: Rect,
    dirs: &DirUsage,
    projects_display: &str,
    no_color: bool,
) {
    let block = Block::default()
        .borders(Borders::ALL)
        .title(format!(" DISK BY PROJECT  ({projects_display}) "));
    let inner = block.inner(area);
    frame.render_widget(block, area);
    let Some((_, biggest)) = dirs.first() else {
        frame.render_widget(
            Paragraph::new(Span::styled(
                "scanning\u{2026}",
                fg_style(Color::DarkGray, no_color),
            )),
            inner,
        );
        return;
    };
    let lines: Vec<Line> = dirs
        .iter()
        .take(inner.height as usize)
        .map(|(name, size_bytes)| {
            Line::from(vec![
                Span::raw(format!("{name:<20.20} ")),
                Span::styled(
                    bar(pct(*size_bytes, *biggest), 12),
                    fg_style(Color::Blue, no_color),
                ),
                Span::raw(format!(" {:>8}", bytes(*size_bytes))),
            ])
        })
        .collect();
    frame.render_widget(Paragraph::new(lines), inner);
}

/// Renders one storage gauge per distinct non-zero mount point.
fn draw_storage(frame: &mut Frame, area: Rect, disks: &Disks, no_color: bool) {
    let block = Block::default().borders(Borders::ALL).title(" STORAGE ");
    let inner = block.inner(area);
    frame.render_widget(block, area);

    let mut seen = Vec::new();
    let mut y = inner.y;
    for disk in disks.list() {
        if disk.total_space() == 0
            || seen.contains(&disk.mount_point().to_owned())
            || y >= inner.bottom()
        {
            continue;
        }
        seen.push(disk.mount_point().to_owned());
        // saturating_sub - available space can briefly exceed total on APFS snapshots
        let used = disk.total_space().saturating_sub(disk.available_space());
        let label = format!(
            "{:<22} {} / {}",
            disk.mount_point()
                .display()
                .to_string()
                .chars()
                .take(22)
                .collect::<String>(),
            bytes(used),
            bytes(disk.total_space())
        );
        frame.render_widget(
            gauge(pct(used, disk.total_space()), &label, no_color),
            Rect::new(inner.x, y, inner.width, 1),
        );
        y += 1;
    }
}

/// Renders the `AGENT SESSIONS` table, or a muted placeholder when `SESSION_LOGS_GLOB` is unset.
fn draw_sessions(
    frame: &mut Frame,
    area: Rect,
    sessions: &Sessions,
    sessions_configured: bool,
    no_color: bool,
) {
    if !sessions_configured {
        let block = Block::default()
            .borders(Borders::ALL)
            .title(" AGENT SESSIONS ");
        let inner = block.inner(area);
        frame.render_widget(block, area);
        frame.render_widget(
            Paragraph::new(Span::styled(
                "no session logs configured",
                fg_style(Color::DarkGray, no_color),
            )),
            inner,
        );
        return;
    }

    let where_style = fg_style(Color::Magenta, no_color);
    let rows = sessions.iter().map(|session| {
        let folder = session
            .cwd
            .rsplit('/')
            .find(|segment| !segment.is_empty())
            .unwrap_or("?");
        Row::new(vec![
            Cell::from(folder.to_string()).style(where_style),
            Cell::from(ktok(session.tokens)),
            Cell::from(dur(session.age.max(0) as u64)),
            Cell::from(session.label.clone()),
        ])
    });
    let title = format!(" AGENT SESSIONS  {} active (30m) ", sessions.len());
    frame.render_widget(
        Table::new(
            rows,
            [
                Constraint::Length(16),
                Constraint::Length(6),
                Constraint::Length(5),
                Constraint::Min(10),
            ],
        )
        .header(
            Row::new(["WHERE", "CTX", "AGE", "WORKING ON"])
                .style(header_style(no_color)),
        )
        .block(Block::default().borders(Borders::ALL).title(title)),
        area,
    );
}

/// Renders the per-process `NETWORK` table with AI processes highlighted in magenta.
fn draw_net(
    frame: &mut Frame,
    area: Rect,
    sys: &System,
    rates: &NetRates,
    ai_keywords: &[String],
    no_color: bool,
) {
    let mut procs: Vec<_> = sys
        .processes()
        .values()
        .map(|proc_info| (proc_info, rate_of(rates, proc_info.pid())))
        .filter(|(_, (rx, tx))| rx + tx > MIN_NET_RATE_BPS)
        .collect();
    procs.sort_by(|a, b| (b.1.0 + b.1.1).total_cmp(&(a.1.0 + a.1.1)));

    let (total_in, total_out) = rates
        .values()
        .fold((0.0, 0.0), |acc, r| (acc.0 + r.0, acc.1 + r.1));
    let title = format!(" NETWORK  ↓{}  ↑{} ", rate(total_in), rate(total_out));

    let ai_style = fg_style(Color::Magenta, no_color);
    let rows = procs.iter().map(|(proc_info, (rx, tx))| {
        let name = Cell::from(name_of(proc_info));
        Row::new(vec![
            if is_ai(proc_info, ai_keywords) {
                name.style(ai_style)
            } else {
                name
            },
            Cell::from(proc_info.pid().to_string()),
            Cell::from(format!("{:.1}", proc_info.cpu_usage())),
            Cell::from(bytes(proc_info.memory())),
            Cell::from(rate(*rx)),
            Cell::from(rate(*tx)),
        ])
    });
    frame.render_widget(proc_table(rows, &title, no_color), area);
}

/// Builds the bordered network process table with bold cyan headers.
fn proc_table<'a>(
    rows: impl IntoIterator<Item = Row<'a>>,
    title: &'a str,
    no_color: bool,
) -> Table<'a> {
    Table::new(
        rows,
        [
            Constraint::Min(10),
            Constraint::Length(7),
            Constraint::Length(6),
            Constraint::Length(9),
            Constraint::Length(11),
            Constraint::Length(11),
        ],
    )
    .header(
        Row::new(["PROCESS", "PID", "CPU%", "MEM", "NET IN", "NET OUT"])
            .style(header_style(no_color)),
    )
    .block(Block::default().borders(Borders::ALL).title(title.to_string()))
}

/// Returns foreground style for `color`, omitting ANSI colour when `no_color` is set.
fn fg_style(color: Color, no_color: bool) -> Style {
    if no_color {
        Style::default()
    } else {
        Style::default().fg(color)
    }
}

/// Returns bold cyan table-header style, or plain bold when `no_color` is set.
fn header_style(no_color: bool) -> Style {
    if no_color {
        Style::default().add_modifier(Modifier::BOLD)
    } else {
        Style::default()
            .add_modifier(Modifier::BOLD)
            .fg(Color::Cyan)
    }
}

/// Returns true when a running process matches any built-in ML runtime or `AI_PROCESS_KEYWORDS`.
fn is_ai(proc_info: &sysinfo::Process, extra_keywords: &[String]) -> bool {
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
fn name_of(proc_info: &sysinfo::Process) -> String {
    proc_info.name().to_string_lossy().chars().take(24).collect()
}

/// Looks up `(bytes_in/s, bytes_out/s)` for `pid`, defaulting to `(0.0, 0.0)`.
fn rate_of(rates: &NetRates, pid: Pid) -> (f64, f64) {
    rates.get(&(pid.as_u32())).copied().unwrap_or((0.0, 0.0))
}

/// Builds a ratatui gauge coloured by [`load_color`], honouring `no_color`.
fn gauge<'a>(percent: f32, label: &str, no_color: bool) -> Gauge<'a> {
    let finite_pct = if percent.is_finite() { percent } else { 0.0 };
    Gauge::default()
        .gauge_style(fg_style(load_color(finite_pct), no_color))
        .ratio((finite_pct as f64 / 100.0).clamp(0.0, 1.0))
        .label(label.to_string())
}

/// Maps a 0..100 utilization percentage to the OwO token ANSI palette (green <60, yellow <85, red >=85).
fn load_color(percent: f32) -> Color {
    match percent {
        p if p < 60.0 => Color::Green,
        p if p < 85.0 => Color::Yellow,
        _ => Color::Red,
    }
}

/// Renders a fixed-width Unicode bar (`█` filled, `·` empty) clamped to `0..=width`.
fn bar(percent: f32, width: usize) -> String {
    let clamped = if percent.is_finite() {
        percent.clamp(0.0, 100.0)
    } else {
        0.0
    };
    let filled = ((clamped / 100.0 * width as f32).round() as usize).min(width);
    format!("{}{}", "█".repeat(filled), "·".repeat(width - filled))
}

/// Computes `used / total * 100.0`, returning `0.0` when `total == 0`.
fn pct(used: u64, total: u64) -> f32 {
    if total == 0 {
        0.0
    } else {
        used as f32 / total as f32 * 100.0
    }
}

/// Renders a bouncing-ball heartbeat across a `TRACK`-wide cell track, period `TRACK * 2 - 2`.
fn bounce(tick: usize) -> String {
    let span = TRACK * 2 - 2;
    let index = tick % span;
    let pos = if index < TRACK { index } else { span - index };
    format!("[{}●{}]", " ".repeat(pos), " ".repeat(TRACK - 1 - pos))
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

/// Formats the current local wall-clock time as `HH:MM:SS`.
fn now_local() -> String {
    clock_str(epoch() + tz_offset())
}

/// Formats signed seconds-since-epoch as `HH:MM:SS`, wrapping cleanly across midnight.
fn clock_str(secs: i64) -> String {
    let day_secs = secs.rem_euclid(86_400);
    format!(
        "{:02}:{:02}:{:02}",
        day_secs / 3600,
        day_secs / 60 % 60,
        day_secs % 60
    )
}

/// Reads the local UTC offset once at startup via `date +%z` (a DST flip mid-run is not tracked).
fn tz_offset() -> i64 {
    static OFFSET: OnceLock<i64> = OnceLock::new();
    *OFFSET.get_or_init(|| {
        Command::new("date")
            .arg("+%z")
            .output()
            .ok()
            .and_then(|output| parse_tz(String::from_utf8_lossy(&output.stdout).trim()))
            .unwrap_or(0)
    })
}

/// Parses an RFC-style UTC offset (`+HHMM` or `-HHMM`, e.g. `-0530` -> `-19800`).
fn parse_tz(s: &str) -> Option<i64> {
    if !s.is_ascii() || s.len() != 5 {
        return None;
    }
    let bytes = s.as_bytes();
    let sign = match bytes[0] {
        b'+' => 1_i64,
        b'-' => -1_i64,
        _ => return None,
    };
    if !bytes[1..].iter().all(u8::is_ascii_digit) {
        return None;
    }
    let hours = s[1..3].parse::<i64>().ok()?;
    let mins = s[3..5].parse::<i64>().ok()?;
    if hours >= 24 || mins >= 60 {
        return None;
    }
    let secs = hours.checked_mul(3600)?.checked_add(mins.checked_mul(60)?)?;
    secs.checked_mul(sign)
}

/// Formats token counts as raw under 1000 or floored thousands (`149032 -> 149k`).
fn ktok(n: u64) -> String {
    if n >= 1000 {
        format!("{}k", n / 1000)
    } else {
        n.to_string()
    }
}

/// Formats a duration in seconds as `9s`, `10m`, `1h23m`, or `2d4h`.
fn dur(secs: u64) -> String {
    match (secs / 86_400, secs / 3600 % 24, secs / 60 % 60) {
        (0, 0, 0) => format!("{secs}s"),
        (0, 0, minutes) => format!("{minutes}m"),
        (0, hours, minutes) => format!("{hours}h{minutes:02}m"),
        (days, hours, _) => format!("{days}d{hours}h"),
    }
}

/// Formats byte counts in 1024-step units (`B`, `K`, `M`, `G`, `T`) with one decimal above bytes.
fn bytes(b: u64) -> String {
    const UNITS: [&str; 5] = ["B", "K", "M", "G", "T"];
    let mut val = b as f64;
    let mut idx = 0;
    while val >= 1024.0 && idx < UNITS.len() - 1 {
        val /= 1024.0;
        idx += 1;
    }
    if idx == 0 {
        format!("{b}B")
    } else {
        format!("{val:.1}{}", UNITS[idx])
    }
}

/// Formats bytes/sec throughput, rendering `-` below 1 B/s or on non-finite values.
fn rate(bps: f64) -> String {
    if !bps.is_finite() || bps < 1.0 {
        "-".into()
    } else {
        format!("{}/s", bytes(bps as u64))
    }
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
        assert!(should_skip_keep_awake(Some("OwOMux"), true, false, || {
            probed = true;
            true
        }));
        assert!(probed);

        assert!(!should_skip_keep_awake(Some("OwOMux"), true, false, || false));

        // Outside OwO Mux, over SSH, or when disabled in config, never even spawn owo-mux.
        assert!(!should_skip_keep_awake(Some("Apple_Terminal"), true, false, || {
            panic!("probe must not run outside OwOMux");
        }));
        assert!(!should_skip_keep_awake(None, true, false, || {
            panic!("probe must not run when TERM_PROGRAM is unset");
        }));
        assert!(!should_skip_keep_awake(Some("OwOMux"), false, false, || {
            panic!("probe must not run when skip_keep_awake_in_mux is false");
        }));
        assert!(!should_skip_keep_awake(Some("OwOMux"), true, true, || {
            panic!("probe must not run over SSH");
        }));
    }

    #[test]
    fn parses_mux_keep_alive_status_json() {
        assert!(parse_mux_keep_alive_enabled(
            r#"{"enabled":true,"popover_open":false,"error":null}"#
        ));
        assert!(parse_mux_keep_alive_enabled(
            "{\n  \"popover_open\": false,\n  \"enabled\" : true \n}"
        ));
        assert!(!parse_mux_keep_alive_enabled(
            r#"{"enabled":false,"popover_open":false}"#
        ));
        assert!(!parse_mux_keep_alive_enabled(
            r#"{"error":{"code":"server_unavailable","message":"not running"}}"#
        ));
        assert!(!parse_mux_keep_alive_enabled(
            r#"{"nested":{"enabled":true},"enabled":false}"#
        ));
        assert!(!parse_mux_keep_alive_enabled(
            r#"{"headline":"\"enabled\":true","popover_open":false}"#
        ));
        assert!(!parse_mux_keep_alive_enabled(r#"{"enabled":"true"}"#));
        assert!(!parse_mux_keep_alive_enabled(r#"{"enabled":trueish}"#));
        assert!(!parse_mux_keep_alive_enabled(r#"{"e\nabled":true}"#));
        assert!(!parse_mux_keep_alive_enabled(r#"{"enabled":true"#));
        assert!(parse_mux_keep_alive_enabled(
            r#"{"headline":"☕ awake — active","enabled":true}"#
        ));
        assert!(!parse_mux_keep_alive_enabled("not json"));
    }

    #[test]
    fn parses_valid_harness_toml_workspace_and_monitor_fields() {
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
        let cfg = parse_harness_toml(sample);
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

        // Dotted keys at top level work too when schema_version = 1.
        let dotted = "schema_version = 1\nworkspace.owo_home = '/srv/owo'\nmonitor.skip_keep_awake_in_mux = false\nmonitor.refresh_interval_ms = 250\n";
        let dotted_cfg = parse_harness_toml(dotted);
        assert_eq!(dotted_cfg.workspace.owo_home.as_deref(), Some("/srv/owo"));
        assert!(!dotted_cfg.monitor.skip_keep_awake_in_mux);
        assert_eq!(dotted_cfg.monitor.refresh_interval_ms, 250);
    }

    #[test]
    fn rejects_missing_or_wrong_schema_version_and_out_of_range_fields() {
        // Missing or wrong schema_version fails closed to defaults.
        assert_eq!(
            parse_harness_toml("[monitor]\nkeep_awake = false\nrefresh_interval_ms = 500\n"),
            HarnessConfig::default()
        );
        assert_eq!(
            parse_harness_toml("schema_version = 2\n[monitor]\nkeep_awake = false\n"),
            HarnessConfig::default()
        );
        assert_eq!(
            parse_harness_toml("schema_version = \"1\"\n[monitor]\nkeep_awake = false\n"),
            HarnessConfig::default()
        );

        // Out-of-range and malformed fields fall back to defaults without breaking valid fields.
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
        assert_eq!(parse_harness_toml(out_of_range), HarnessConfig::default());

        // Upper bounds and >16 markers are rejected.
        let too_high = "schema_version = 1\n[monitor]\nrefresh_interval_ms = 10001\ndisk_scan_interval_mins = 4\nsession_scan_interval_secs = 301\n";
        assert_eq!(parse_harness_toml(too_high), HarnessConfig::default());

        let too_many_markers = format!(
            "schema_version = 1\n[monitor]\nproject_markers = [{}]\n",
            (0..17)
                .map(|i| format!("\"m{i}\""))
                .collect::<Vec<_>>()
                .join(", ")
        );
        assert_eq!(
            parse_harness_toml(&too_many_markers).monitor.project_markers,
            MonitorConfig::default().project_markers
        );

        // Empty array is schema-valid (maxItems = 16, no minItems).
        let empty_markers = "schema_version = 1\n[monitor]\nproject_markers = []\n";
        assert!(parse_harness_toml(empty_markers).monitor.project_markers.is_empty());

        // Path traversal '..' components are rejected per policies/security.md §5.
        let traversal = "schema_version = 1\n[workspace]\nowo_home = \"../escape\"\nprojects_dir = \"~/a/../b\"\n[monitor]\nusage_tsv_path = \"${OWO_HOME}/../secret\"\n";
        assert_eq!(parse_harness_toml(traversal), HarnessConfig::default());

        // Array-of-tables [[other]] resets section so its keys cannot leak into [monitor].
        let array_table = "schema_version = 1\n[monitor]\nrefresh_interval_ms = 500\n[[other]]\nkeep_awake = false\nrefresh_interval_ms = 250\n";
        let at_cfg = parse_harness_toml(array_table);
        assert_eq!(at_cfg.monitor.refresh_interval_ms, 500);
        assert!(at_cfg.monitor.keep_awake);

        // Trust-boundary invariant: workspace.auto_execute_in_zone_b != false fails closed.
        let bad_zone = "schema_version = 1\n[workspace]\nauto_execute_in_zone_b = true\n[monitor]\nrefresh_interval_ms = 500\n";
        assert_eq!(parse_harness_toml(bad_zone), HarnessConfig::default());
        let ok_zone = "schema_version = 1\n[workspace]\nauto_execute_in_zone_b = false\n[monitor]\nrefresh_interval_ms = 500\n";
        assert_eq!(parse_harness_toml(ok_zone).monitor.refresh_interval_ms, 500);
    }

    #[test]
    fn resolves_harness_config_env_precedence_and_usage_path() -> TestResult {
        let root = TempDirGuard::new("harness-precedence")?;
        let home = root.path();

        // OWO_HOME env beats harness.toml [workspace].owo_home, which beats ~/.owo / ~/context.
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

        // usage_tsv_path expands ${OWO_HOME}, ~/, and falls back to $OWO_HOME/cache/usage.txt.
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

        // Custom project_markers respected by find_projects.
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
    fn read_usage_enforces_symlinks_permissions_and_size() -> TestResult {
        use std::os::unix::fs::{PermissionsExt, symlink};

        let root = TempDirGuard::new("usage-sec")?;
        let valid = root.path().join("usage.txt");
        fs::write(&valid, "1700000000\t32\t3h\t5\t6d\t+4\n")?;
        fs::set_permissions(&valid, fs::Permissions::from_mode(0o600))?;
        let parsed = read_usage(Some(&valid)).ok_or("expected valid 0600 usage TSV to parse")?;
        assert_eq!(parsed.ts, 1_700_000_000);
        assert_eq!(parsed.five_pct, Some(32.0));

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
    fn load_harness_config_enforces_permissions_symlinks_and_size() -> TestResult {
        use std::os::unix::fs::{PermissionsExt, symlink};

        let root = TempDirGuard::new("harness-sec")?;
        // Missing file returns defaults.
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
            "x".repeat((MAX_HARNESS_TOML_BYTES as usize) + 64)
        );
        fs::write(&toml_path, oversized)?;
        fs::set_permissions(&toml_path, fs::Permissions::from_mode(0o600))?;
        assert_eq!(load_harness_config(root.path()), HarnessConfig::default());
        Ok(())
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

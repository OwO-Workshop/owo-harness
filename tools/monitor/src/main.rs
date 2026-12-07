//! `owo-monitor`: terminal dashboard for Apple Silicon macOS dev machines and live agent sessions.
//! Displays CPU, memory, memory by process, storage, disk by project, per-process network (`nettop`),
//! live agent sessions, and cached plan usage (`$OWO_HOME/cache/usage.txt`) while holding the Mac awake.

use std::collections::HashMap;
use std::env;
use std::ffi::OsStr;
use std::fs;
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

/// Active agent sessions list, sorted freshest first.
type Sessions = Vec<Session>;

/// One active coding-agent session parsed from its JSONL transcript.
#[derive(Debug, PartialEq, Eq)]
struct Session {
    /// Seconds since the transcript file was last modified.
    age: i64,
    /// Input tokens (including cached input tokens) at the newest turn.
    tokens: u64,
    /// Working directory recorded in the transcript.
    cwd: String,
    /// First non-wrapper user prompt, collapsed to one line and capped at 150 chars.
    label: String,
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

/// Immutable startup context shared with render helpers.
struct AppConfig {
    /// Resolved `$OWO_HOME` path used for reading `cache/usage.txt`, if `OWO_HOME` or `HOME` is set.
    owo_home: Option<PathBuf>,
    /// Human-readable projects root label (`~/...` when under `$HOME`) shown in the panel title.
    projects_display: String,
    /// Lowercased process keywords from `$OWO_HOME/machine.env` for AI process highlighting.
    ai_keywords: Vec<String>,
    /// Whether `SESSION_LOGS_GLOB` was configured in `$OWO_HOME/machine.env`.
    sessions_configured: bool,
    /// Whether `NO_COLOR` is set and non-empty in the environment.
    no_color: bool,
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
    /// `owo-monitor` spawned its own `caffeinate -dimsu -w <pid>` child.
    Caffeinate,
    /// Skipped `caffeinate` because OwO Mux already holds an active keep-alive assertion.
    DelegatedToMux,
    /// Keep-awake is inactive (e.g. `caffeinate` unavailable on this platform).
    Inactive,
}

/// Set once at startup: records how macOS keep-awake is held for this session.
static AWAKE: OnceLock<KeepAwakeState> = OnceLock::new();

/// Embedded Python reader for active JSONL session transcripts.
/// Receives `SESSION_LOGS_GLOB` via `sys.argv[1]` (never string-interpolated) so the crate needs no JSON dep.
const SESSION_SCAN: &str = r"
import glob, json, math, os, stat, sys, time

if len(sys.argv) < 2 or not sys.argv[1]:
    sys.exit(0)

def nonneg_int(val):
    if val is None or isinstance(val, bool):
        return 0
    if isinstance(val, float) and not math.isfinite(val):
        return 0
    try:
        n = int(val)
    except (TypeError, ValueError, OverflowError):
        return 0
    return n if n > 0 else 0

pattern = os.path.expanduser(sys.argv[1])
if not os.path.isabs(pattern):
    pattern = os.path.join(os.path.expanduser('~'), pattern)

open_flags = os.O_RDONLY | getattr(os, 'O_NOFOLLOW', 0)
now = time.time()
for path in glob.glob(pattern, recursive=True):
    try:
        fd = os.open(path, open_flags)
    except OSError:
        continue
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            os.close(fd)
            continue
        age = now - st.st_mtime
        size = st.st_size
        if age > 1800:
            os.close(fd)
            continue
        with os.fdopen(fd, 'rb') as fh:
            label = ''
            fallback_cwd = ''
            for _ in range(40):
                raw_line = fh.readline()
                if not raw_line:
                    break
                try:
                    record = json.loads(raw_line.decode('utf-8', errors='replace'))
                except ValueError:
                    continue
                if not isinstance(record, dict):
                    continue
                if not fallback_cwd and isinstance(record.get('cwd'), str) and record['cwd']:
                    fallback_cwd = record['cwd']
                if label or record.get('type') != 'user':
                    continue
                msg = record.get('message')
                if not isinstance(msg, dict):
                    continue
                content = msg.get('content')
                if isinstance(content, str):
                    text = content
                elif isinstance(content, list):
                    text = ' '.join(
                        item.get('text', '')
                        for item in content
                        if isinstance(item, dict) and isinstance(item.get('text'), str)
                    )
                else:
                    text = ''
                text = ' '.join(text.split())
                if text and not text.startswith('<'):
                    label = text[:150]
            fh.seek(max(0, size - 65536))
            chunk_lines = fh.read().decode('utf-8', errors='replace').splitlines()
            if size > 65536 and chunk_lines:
                chunk_lines = chunk_lines[1:]
            ctx = 0
            cwd = fallback_cwd
            found_usage = False
            for line in reversed(chunk_lines):
                try:
                    record = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(record, dict):
                    continue
                msg = record.get('message')
                if not isinstance(msg, dict):
                    continue
                usage = msg.get('usage')
                if not isinstance(usage, dict):
                    continue
                iterations = usage.get('iterations')
                if isinstance(iterations, list) and iterations and isinstance(iterations[-1], dict):
                    usage = iterations[-1]
                ctx = sum(
                    nonneg_int(usage.get(k))
                    for k in ('input_tokens', 'cache_creation_input_tokens', 'cache_read_input_tokens')
                )
                if isinstance(record.get('cwd'), str) and record['cwd']:
                    cwd = record['cwd']
                found_usage = True
                break
            if not found_usage and not label:
                continue
            clean_cwd = ' '.join(cwd.split())
            clean_label = ' '.join(label.split())
            print('\t'.join(str(x) for x in (int(max(0, age)), ctx, clean_cwd, clean_label)))
    except OSError:
        continue
";

/// Runs the OwO Monitor TUI until the user presses `q` or `Esc`.
fn main() -> std::io::Result<()> {
    let home = env::var_os("HOME")
        .filter(|value| !value.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/"));
    init_keep_awake(&home);

    let owo_home = resolve_owo_home();
    let machine = load_machine_config(owo_home.as_deref());
    let projects_override = env::var("OWO_PROJECTS_DIR").ok();
    let projects_dir = resolve_projects_dir(
        projects_override.as_deref(),
        machine.project_root.as_deref(),
        &home,
    );
    let projects_display = display_root_label(&projects_dir, &home);
    let no_color = env::var_os("NO_COLOR").is_some_and(|value| !value.is_empty());

    let app_config = AppConfig {
        owo_home,
        projects_display,
        ai_keywords: machine.ai_process_keywords,
        sessions_configured: machine.session_logs_glob.is_some(),
        no_color,
    };

    let net: Arc<Mutex<NetRates>> = Arc::default();
    {
        let net = net.clone();
        std::thread::spawn(move || net_loop(&net));
    }

    let dirs: Arc<Mutex<DirUsage>> = Arc::default();
    {
        let dirs = dirs.clone();
        std::thread::spawn(move || du_loop(&dirs, &projects_dir));
    }

    let sessions: Arc<Mutex<Sessions>> = Arc::default();
    if let Some(glob_pattern) = machine.session_logs_glob {
        let sessions = sessions.clone();
        std::thread::spawn(move || session_loop(&sessions, &glob_pattern));
    }

    let mut sys = System::new_all();
    let mut disks = Disks::new_with_refreshed_list();
    let mut last: Option<Instant> = None;
    let start = Instant::now();

    ratatui::run(|terminal| loop {
        if last.is_none_or(|prev| prev.elapsed() >= Duration::from_millis(1000)) {
            sys.refresh_cpu_all();
            sys.refresh_memory();
            sys.refresh_processes(ProcessesToUpdate::All, true);
            disks.refresh(true);
            last = Some(Instant::now());
        }
        let rates = lock_recover(&net).clone();
        let dir_usage = lock_recover(&dirs).clone();
        let active_sessions = lock_recover(&sessions);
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

/// Resolves `$OWO_HOME` using the 4-step harness contract:
/// 1. Explicit non-empty `OWO_HOME`
/// 2. `$HOME/.owo` if it exists (directory or symlink)
/// 3. `$HOME/context` if it exists (legacy fallback)
/// 4. `$HOME/.owo` default
///
/// Returns `None` when both `OWO_HOME` and `HOME` are unset or empty.
fn resolve_owo_home_from(owo_home: Option<&OsStr>, home: Option<&OsStr>) -> Option<PathBuf> {
    if let Some(explicit) = owo_home.filter(|value| !value.is_empty()) {
        return Some(normalize_path(Path::new(explicit)));
    }
    let home_dir = home
        .filter(|value| !value.is_empty())
        .map(|value| normalize_path(Path::new(value)))?;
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

/// Resolves `$OWO_HOME` from the current process environment.
fn resolve_owo_home() -> Option<PathBuf> {
    let owo_home = env::var_os("OWO_HOME");
    let home = env::var_os("HOME");
    resolve_owo_home_from(owo_home.as_deref(), home.as_deref())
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

    let resolved = if raw == "~" {
        home.to_path_buf()
    } else if let Some(rest) = raw.strip_prefix("~/") {
        home.join(rest)
    } else {
        let candidate = Path::new(raw);
        if candidate.is_absolute() {
            candidate.to_path_buf()
        } else {
            home.join(candidate)
        }
    };
    normalize_path(&resolved)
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
fn init_keep_awake(home: &Path) {
    let term_program = env::var("TERM_PROGRAM").ok();
    let is_ssh = ["SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY"]
        .iter()
        .any(|key| env::var_os(key).is_some_and(|value| !value.is_empty()));
    let skip_in_mux = load_skip_keep_awake_in_mux(home);
    if should_skip_caffeinate(
        term_program.as_deref(),
        skip_in_mux,
        is_ssh,
        probe_mux_keep_alive_active,
    ) {
        let _ = AWAKE.set(KeepAwakeState::DelegatedToMux);
    } else {
        caffeinate();
    }
}

/// Returns `true` when `owo-monitor` should skip spawning `caffeinate` because it is running
/// locally inside OwO Mux with `monitor.skip_keep_awake_in_mux` enabled and Mux keep-alive active.
fn should_skip_caffeinate<F>(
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

/// Reads `monitor.skip_keep_awake_in_mux` from `~/.config/owo/harness.toml` (default `true`).
fn load_skip_keep_awake_in_mux(home: &Path) -> bool {
    let path = home.join(".config").join("owo").join("harness.toml");
    let Ok(contents) = fs::read_to_string(path) else {
        return true;
    };
    parse_skip_keep_awake_in_mux(&contents)
}

/// Parses `monitor.skip_keep_awake_in_mux` from TOML text, defaulting to `true` when absent or invalid.
fn parse_skip_keep_awake_in_mux(contents: &str) -> bool {
    let mut in_root = true;
    let mut in_monitor = false;
    let mut skip = true;
    for raw_line in contents.lines() {
        let line = raw_line.split_once('#').map_or(raw_line, |(code, _)| code).trim();
        if line.is_empty() {
            continue;
        }
        if line.starts_with('[') && line.ends_with(']') {
            let section = line[1..line.len() - 1].trim();
            in_root = false;
            in_monitor = section == "monitor";
            continue;
        }
        let Some((raw_key, raw_value)) = line.split_once('=') else {
            continue;
        };
        let key = raw_key.trim();
        let is_target = (in_monitor && key == "skip_keep_awake_in_mux")
            || (in_root && key == "monitor.skip_keep_awake_in_mux");
        if is_target {
            match raw_value.trim() {
                "true" => skip = true,
                "false" => skip = false,
                _ => {}
            }
        }
    }
    skip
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
    let bytes = json.as_bytes();
    let mut i = 0;
    skip_json_ws(bytes, &mut i);
    if bytes.get(i) != Some(&b'{') {
        return false;
    }
    i += 1;
    loop {
        skip_json_ws(bytes, &mut i);
        match bytes.get(i) {
            Some(&b'}') | None => return false,
            Some(&b'"') => {}
            _ => return false,
        }
        let Some(key) = read_json_string(bytes, &mut i) else {
            return false;
        };
        skip_json_ws(bytes, &mut i);
        if bytes.get(i) != Some(&b':') {
            return false;
        }
        i += 1;
        skip_json_ws(bytes, &mut i);
        if key == "enabled" {
            return bytes.get(i..i + 4) == Some(b"true")
                && matches!(
                    bytes.get(i + 4),
                    Some(b' ' | b'\t' | b'\r' | b'\n' | b',' | b'}')
                );
        }
        if !skip_json_value(bytes, &mut i, 0) {
            return false;
        }
        skip_json_ws(bytes, &mut i);
        match bytes.get(i) {
            Some(&b',') => i += 1,
            Some(&b'}') | None => return false,
            _ => return false,
        }
    }
}

/// Advances `i` past ASCII JSON whitespace bytes.
fn skip_json_ws(bytes: &[u8], i: &mut usize) {
    while matches!(bytes.get(*i), Some(b' ' | b'\t' | b'\r' | b'\n')) {
        *i += 1;
    }
}

/// Reads a JSON string starting at `bytes[*i] == b'"'`, returning the decoded UTF-8 text on success.
fn read_json_string(bytes: &[u8], i: &mut usize) -> Option<String> {
    if bytes.get(*i) != Some(&b'"') {
        return None;
    }
    *i += 1;
    let mut out = Vec::new();
    while let Some(&b) = bytes.get(*i) {
        *i += 1;
        match b {
            b'"' => return String::from_utf8(out).ok(),
            b'\\' => {
                let &esc = bytes.get(*i)?;
                *i += 1;
                match esc {
                    b'"' | b'\\' | b'/' => out.push(esc),
                    b'b' => out.push(0x08),
                    b'f' => out.push(0x0C),
                    b'n' => out.push(b'\n'),
                    b'r' => out.push(b'\r'),
                    b't' => out.push(b'\t'),
                    b'u' => {
                        let hex = bytes.get(*i..*i + 4)?;
                        if !hex.iter().all(u8::is_ascii_hexdigit) {
                            return None;
                        }
                        *i += 4;
                        out.push(b'?');
                    }
                    _ => return None,
                }
            }
            _ => out.push(b),
        }
    }
    None
}

/// Skips one JSON value (object, array, string, or primitive), bounding nesting depth at 64.
fn skip_json_value(bytes: &[u8], i: &mut usize, depth: usize) -> bool {
    if depth > 64 {
        return false;
    }
    skip_json_ws(bytes, i);
    match bytes.get(*i) {
        Some(&b'"') => read_json_string(bytes, i).is_some(),
        Some(&b'{') => {
            *i += 1;
            skip_json_ws(bytes, i);
            if bytes.get(*i) == Some(&b'}') {
                *i += 1;
                return true;
            }
            loop {
                skip_json_ws(bytes, i);
                if read_json_string(bytes, i).is_none() {
                    return false;
                }
                skip_json_ws(bytes, i);
                if bytes.get(*i) != Some(&b':') {
                    return false;
                }
                *i += 1;
                if !skip_json_value(bytes, i, depth + 1) {
                    return false;
                }
                skip_json_ws(bytes, i);
                match bytes.get(*i) {
                    Some(&b',') => *i += 1,
                    Some(&b'}') => {
                        *i += 1;
                        return true;
                    }
                    _ => return false,
                }
            }
        }
        Some(&b'[') => {
            *i += 1;
            skip_json_ws(bytes, i);
            if bytes.get(*i) == Some(&b']') {
                *i += 1;
                return true;
            }
            loop {
                if !skip_json_value(bytes, i, depth + 1) {
                    return false;
                }
                skip_json_ws(bytes, i);
                match bytes.get(*i) {
                    Some(&b',') => *i += 1,
                    Some(&b']') => {
                        *i += 1;
                        return true;
                    }
                    _ => return false,
                }
            }
        }
        Some(_) => {
            let start = *i;
            while let Some(&b) = bytes.get(*i) {
                if matches!(b, b' ' | b'\t' | b'\r' | b'\n' | b',' | b'}' | b']') {
                    break;
                }
                *i += 1;
            }
            *i > start
        }
        None => false,
    }
}

/// Formats the keep-awake footer segment for `state`.
fn format_awake_footer(state: KeepAwakeState, elapsed_secs: u64) -> String {
    match state {
        KeepAwakeState::Caffeinate => format!(" · ☕ awake {}", dur(elapsed_secs)),
        KeepAwakeState::DelegatedToMux => " · ☕ awake (mux)".to_string(),
        KeepAwakeState::Inactive => String::new(),
    }
}

/// Holds the Mac (and display) awake while `owo-monitor` runs; `-w <pid>` exits automatically with us.
fn caffeinate() {
    let state = if Command::new("caffeinate")
        .args(["-dimsu", "-w", &std::process::id().to_string()])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .is_ok()
    {
        KeepAwakeState::Caffeinate
    } else {
        KeepAwakeState::Inactive
    };
    let _ = AWAKE.set(state);
}

/// Polls `nettop` every 2 seconds and publishes per-PID byte-rate deltas into `shared`.
fn net_loop(shared: &Mutex<NetRates>) {
    let mut prev: HashMap<u32, (u64, u64)> = HashMap::new();
    let mut last = Instant::now();
    loop {
        let sample = nettop_sample();
        let dt = last.elapsed().as_secs_f64().max(0.001);
        if !prev.is_empty() && !sample.is_empty() {
            let rates = sample
                .iter()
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
                .collect();
            *lock_recover(shared) = rates;
        }
        if !sample.is_empty() {
            prev = sample;
            last = Instant::now();
        }
        std::thread::sleep(Duration::from_secs(2));
    }
}

/// Runs one non-interactive `nettop` snapshot and parses per-PID cumulative byte counters.
fn nettop_sample() -> HashMap<u32, (u64, u64)> {
    let out = Command::new("nettop")
        .args(["-P", "-L", "1", "-x", "-J", "bytes_in,bytes_out"])
        .output();
    match out {
        Ok(o) => parse_nettop(&String::from_utf8_lossy(&o.stdout)),
        Err(_) => HashMap::new(),
    }
}

/// Parses `nettop` CSV lines (`ProcessName.<pid>,<bytes_in>,<bytes_out>,`), skipping headers and junk.
fn parse_nettop(s: &str) -> HashMap<u32, (u64, u64)> {
    s.lines()
        .filter_map(|line| {
            let mut fields = line.split(',');
            let pid = fields.next()?.rsplit('.').next()?.parse().ok()?;
            let bytes_in = fields.next()?.trim().parse().ok()?;
            let bytes_out = fields.next()?.trim().parse().ok()?;
            Some((pid, (bytes_in, bytes_out)))
        })
        .collect()
}

/// Polls active session transcripts every 15 seconds via `python3 -c`, passing `glob_pattern` in argv.
fn session_loop(shared: &Mutex<Sessions>, glob_pattern: &str) {
    loop {
        if let Ok(output) = Command::new("python3")
            .args(["-c", SESSION_SCAN, glob_pattern])
            .output()
            && output.status.success()
        {
            *lock_recover(shared) = parse_sessions(&String::from_utf8_lossy(&output.stdout));
        }
        std::thread::sleep(Duration::from_secs(15));
    }
}

/// Parses tab-separated session rows (`<age>\t<tokens>\t<cwd>\t<label>`) and sorts freshest first.
fn parse_sessions(out: &str) -> Sessions {
    let mut sessions: Sessions = out
        .lines()
        .filter_map(|line| {
            let fields: Vec<&str> = line.split('\t').collect();
            if fields.len() < 4 {
                return None;
            }
            Some(Session {
                age: fields[0].parse().ok()?,
                tokens: fields[1].parse().ok()?,
                cwd: fields[2].to_string(),
                label: fields[3].to_string(),
            })
        })
        .collect();
    sessions.sort_by_key(|session| session.age);
    sessions
}

// ponytail: re-walk + `du -sk` every 30 min, no incremental watching. A cold scan of
// ~26 projects (~500G, Rust target dirs) takes ~2.5 min, so don't shorten this without
// swapping in fsevents or skipping build dirs.
/// Rescans projects under `root` every 30 minutes and publishes sorted byte totals into `shared`.
fn du_loop(shared: &Mutex<DirUsage>, root: &Path) {
    let root_str = root.to_string_lossy().into_owned();
    loop {
        let mut projects = Vec::new();
        find_projects(root, 0, &mut projects);
        let mut usage = du_sizes(&projects, &root_str);
        usage.sort_by_key(|(_, bytes_used)| std::cmp::Reverse(*bytes_used));
        if !usage.is_empty() {
            *lock_recover(shared) = usage;
        }
        std::thread::sleep(Duration::from_secs(1800));
    }
}

/// Walks `dir` up to [`MAX_PROJECT_WALK_DEPTH`] levels deep, stopping at the first project marker.
/// Skips dot-folders and symlinks so a symlink cannot loop or escape outside the root.
fn find_projects(dir: &Path, depth: usize, out: &mut Vec<PathBuf>) {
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
        if MARKERS.iter().any(|marker| path.join(marker).exists()) {
            out.push(path);
        } else {
            find_projects(&path, depth + 1, out);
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
    let [cpu, mem, memtop] = Layout::vertical([
        Constraint::Length(cores + 4),
        Constraint::Length(5),
        Constraint::Min(4),
    ])
    .areas(left);
    let [sess, net] = Layout::vertical([Constraint::Percentage(50); 2]).areas(right);
    let [storage, hogs, usage_area] =
        Layout::horizontal([Constraint::Ratio(1, 3); 3]).areas(bottom);
    let [hint, clock] =
        Layout::horizontal([Constraint::Min(0), Constraint::Length(21)]).areas(footer);

    draw_cpu(frame, cpu, sys, config.no_color);
    draw_mem(frame, mem, sys, config.no_color);
    draw_memtop(frame, memtop, sys, config.no_color);
    draw_storage(frame, storage, disks, config.no_color);
    draw_hogs(frame, hogs, dirs, &config.projects_display, config.no_color);
    draw_sessions(frame, sess, sessions, config.sessions_configured, config.no_color);
    draw_net(frame, net, sys, rates, &config.ai_keywords, config.no_color);
    draw_agent_usage(frame, usage_area, config.owo_home.as_deref(), config.no_color);

    let awake = format_awake_footer(
        AWAKE.get().copied().unwrap_or(KeepAwakeState::Inactive),
        tick as u64 * FRAME_MS as u64 / 1000,
    );
    frame.render_widget(
        Line::from(format!(
            " q/esc quit · cpu+mem 1s · network 2s (nettop) · du 30m{awake} "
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

/// Renders the `AGENT USAGE` panel from `$OWO_HOME/cache/usage.txt`, supporting partial rows.
fn draw_agent_usage(frame: &mut Frame, area: Rect, owo_home: Option<&Path>, no_color: bool) {
    let usage = agent_usage(owo_home);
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
        let cached = usage_path(owo_home).is_some_and(|path| path.exists());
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

/// Renders global CPU usage gauge and per-core utilization bars.
fn draw_cpu(frame: &mut Frame, area: Rect, sys: &System, no_color: bool) {
    let block = Block::default().borders(Borders::ALL).title(" CPU ");
    let inner = block.inner(area);
    frame.render_widget(block, area);
    let [total, per_core] =
        Layout::vertical([Constraint::Length(1), Constraint::Min(0)]).areas(inner);

    let global = sys.global_cpu_usage();
    frame.render_widget(gauge(global, &format!("{global:5.1}% total"), no_color), total);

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

/// Renders RAM and swap gauges.
fn draw_mem(frame: &mut Frame, area: Rect, sys: &System, no_color: bool) {
    let block = Block::default().borders(Borders::ALL).title(" MEMORY ");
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

/// Polls `$OWO_HOME/cache/usage.txt` at most every 10 seconds, keeping the last valid row.
fn agent_usage(owo_home: Option<&Path>) -> Option<Usage> {
    static LAST: Mutex<(i64, Option<Usage>)> = Mutex::new((0, None));
    let now = epoch();
    let mut last = lock_recover(&LAST);
    // saturating_sub - clock step backwards stays below USAGE_POLL_SECS rather than overflowing
    if now.saturating_sub(last.0) >= USAGE_POLL_SECS {
        last.0 = now;
        if let Some(usage) = read_usage(owo_home) {
            last.1 = Some(usage);
        }
    }
    last.1.clone()
}

/// Reads and parses `$OWO_HOME/cache/usage.txt`.
fn read_usage(owo_home: Option<&Path>) -> Option<Usage> {
    parse_usage(&fs::read_to_string(usage_path(owo_home)?).ok()?)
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
    fn parses_nettop_and_formats() {
        let s = ",bytes_in,bytes_out,\nWeb Browser Helper.1804,34156099,1198683,\nbogus line\n";
        let m = parse_nettop(s);
        assert_eq!(m.len(), 1);
        assert_eq!(m.get(&1804), Some(&(34_156_099, 1_198_683)));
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
        find_projects(root.path(), 0, &mut found);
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

        let sessions = parse_sessions("90\t149032\t/home/user/projects/alpha\tadd a clock\nshort\n");
        assert_eq!(
            sessions,
            vec![Session {
                age: 90,
                tokens: 149_032,
                cwd: "/home/user/projects/alpha".to_string(),
                label: "add a clock".to_string(),
            }]
        );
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
    fn session_scan_reads_jsonl_and_skips_wrappers_malformed_empty_and_symlinks() -> TestResult {
        let root = TempDirGuard::new("sessions")?;
        let transcript = root.path().join("session-1.jsonl");
        let lines = [
            r#"{"type":"user","cwd":"/home/user/projects/alpha","message":"non-dict-should-not-crash"}"#,
            r#"{"type":"user","message":{"content":"<command-name>/clear</command-name>"}}"#,
            r#"{"type":"user","message":{"content":[{"type":"text","text":"build   owo-monitor"}]}}"#,
            r#"{"type":"assistant","message":"non-dict-assistant"}"#,
            r#"{"type":"assistant","message":{"usage":{"input_tokens":1000,"cache_creation_input_tokens":"bad","cache_read_input_tokens":2500}}}"#,
        ];
        fs::write(&transcript, format!("{}\n", lines.join("\n")))?;

        let metadata_only = root.path().join("session-empty.jsonl");
        fs::write(&metadata_only, r#"{"type":"system","cwd":"/home/user"}"#)?;

        #[cfg(unix)]
        {
            use std::os::unix::fs::symlink;
            symlink(&transcript, root.path().join("session-link.jsonl"))?;
        }

        let pattern = root.path().join("*.jsonl");
        let output = Command::new("python3")
            .args(["-c", SESSION_SCAN, &pattern.to_string_lossy()])
            .output()?;
        assert!(output.status.success());

        let parsed = parse_sessions(&String::from_utf8_lossy(&output.stdout));
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].tokens, 3500);
        assert_eq!(parsed[0].cwd, "/home/user/projects/alpha");
        assert_eq!(parsed[0].label, "build owo-monitor");

        let empty = Command::new("python3")
            .args(["-c", SESSION_SCAN, ""])
            .output()?;
        assert!(empty.status.success());
        assert!(empty.stdout.is_empty());
        Ok(())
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
        find_projects(root.path(), 0, &mut found);
        assert_eq!(found, vec![real_project]);
        Ok(())
    }

    #[test]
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
    fn decides_when_to_skip_caffeinate_in_owo_mux() {
        let mut probed = false;
        assert!(should_skip_caffeinate(Some("OwOMux"), true, false, || {
            probed = true;
            true
        }));
        assert!(probed);

        assert!(!should_skip_caffeinate(Some("OwOMux"), true, false, || false));

        // Outside OwO Mux, over SSH, or when disabled in config, never even spawn owo-mux.
        assert!(!should_skip_caffeinate(Some("Apple_Terminal"), true, false, || {
            panic!("probe must not run outside OwOMux");
        }));
        assert!(!should_skip_caffeinate(None, true, false, || {
            panic!("probe must not run when TERM_PROGRAM is unset");
        }));
        assert!(!should_skip_caffeinate(Some("OwOMux"), false, false, || {
            panic!("probe must not run when skip_keep_awake_in_mux is false");
        }));
        assert!(!should_skip_caffeinate(Some("OwOMux"), true, true, || {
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
    fn parses_skip_keep_awake_in_mux_from_harness_toml() -> TestResult {
        assert!(parse_skip_keep_awake_in_mux(""));
        assert!(parse_skip_keep_awake_in_mux("schema_version = 1\n"));
        assert!(!parse_skip_keep_awake_in_mux(
            "[monitor]\nskip_keep_awake_in_mux = false # user opt-out\n"
        ));
        assert!(parse_skip_keep_awake_in_mux(
            "[monitor]\nskip_keep_awake_in_mux = true\n"
        ));
        // Key in another section must not affect [monitor].
        assert!(parse_skip_keep_awake_in_mux(
            "[artifact]\nskip_keep_awake_in_mux = false\n"
        ));
        // Dotted key at top level works too.
        assert!(!parse_skip_keep_awake_in_mux(
            "monitor.skip_keep_awake_in_mux = false\n"
        ));
        // Malformed value keeps default true.
        assert!(parse_skip_keep_awake_in_mux(
            "[monitor]\nskip_keep_awake_in_mux = \"no\"\n"
        ));

        let root = TempDirGuard::new("harness-toml")?;
        assert!(load_skip_keep_awake_in_mux(root.path()));
        let cfg_dir = root.path().join(".config/owo");
        fs::create_dir_all(&cfg_dir)?;
        fs::write(
            cfg_dir.join("harness.toml"),
            "schema_version = 1\n[monitor]\nskip_keep_awake_in_mux = false\n",
        )?;
        assert!(!load_skip_keep_awake_in_mux(root.path()));
        Ok(())
    }

    #[test]
    fn formats_awake_footer_for_each_state() {
        assert_eq!(
            format_awake_footer(KeepAwakeState::Caffeinate, 90),
            " · ☕ awake 1m"
        );
        assert_eq!(
            format_awake_footer(KeepAwakeState::DelegatedToMux, 90),
            " · ☕ awake (mux)"
        );
        assert_eq!(format_awake_footer(KeepAwakeState::Inactive, 90), "");
    }
}

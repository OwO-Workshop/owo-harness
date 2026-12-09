//! `control-panel`: a local server and agent CLI that let a coding agent drive a browser control panel.
//! Every command prints one JSON line on stdout. A failure prints `{"error": ...}` there too and exits nonzero:
//! 2 for a bad argument, 3 for a timeout, 1 for anything else.

mod guard;
mod server;
mod store;

use std::env;
use std::ffi::{OsStr, OsString};
use std::fmt::Display;
use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::net::TcpListener;
use std::os::unix::fs::{FileTypeExt, MetadataExt};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode, Stdio};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use store::{ServerRecord, State};

/// Default harness home directory name under `$HOME` when `OWO_HOME` is unset.
const DEFAULT_OWO_DIR_NAME: &str = ".owo";

/// Legacy harness home directory name under `$HOME`, used when `.owo` is absent.
const LEGACY_OWO_DIR_NAME: &str = "context";

/// The state folder under `$OWO_HOME` when `--state` isn't given.
const DEFAULT_STATE_FROM_OWO_HOME: &str = "cache/control-panel";

/// The web folder under `$OWO_HOME` when `--web` isn't given: where the harness clone keeps the page.
const DEFAULT_WEB_FROM_OWO_HOME: &str = "harness/tools/control-panel/web";

/// The page routes `--route` may pick; the first is the default.
const ROUTES: [&str; 4] = ["panel", "doctor", "update", "install"];

/// How often `ask` and `inbox` look for their file. Fast enough to feel instant, slow enough to cost nothing.
const POLL_INTERVAL: Duration = Duration::from_millis(200);

/// How long `stop` waits for the server to let go of its lock.
const STOP_WAIT: Duration = Duration::from_secs(5);

/// Random bytes in a token: 16 bytes make the contract's 32 hex characters.
const TOKEN_BYTES: usize = 16;

/// How long `open_ui` waits for `owo ui` or `owo-mux ctl ui open` before falling back to the browser.
const MUX_OPEN_TIMEOUT: Duration = Duration::from_secs(2);

/// How often `run_opener_with_timeout` checks whether the UI opener subprocess has exited.
const MUX_OPEN_POLL: Duration = Duration::from_millis(15);

/// Maximum UTF-8 byte length of an `AF_UNIX` `sun_path` (`SPEC.md` §2.1: 104 bytes minus NUL).
const MAX_SUN_PATH_BYTES: usize = 103;

const USAGE: &str = "usage: control-panel [--state DIR] <command>
  serve [--port N] [--web DIR] [--route panel|doctor|update|install] [--no-browser]
  say '<event json>'
  ask <id> '<question json>' [--timeout SECONDS]
  inbox [--timeout SECONDS]
  status
  stop";

/// Every way a command fails. The exit code is what a caller branches on (PROG-069).
#[derive(Debug)]
enum Failure {
    Usage(String),
    BadEvent(String),
    Timeout(u64),
    AlreadyRunning,
    NotRunning,
    Io(String),
}

impl Failure {
    fn exit_code(&self) -> u8 {
        match self {
            Failure::Usage(_) | Failure::BadEvent(_) => 2,
            Failure::Timeout(_) => 3,
            Failure::AlreadyRunning | Failure::NotRunning | Failure::Io(_) => 1,
        }
    }

    fn to_json(&self) -> String {
        let (code, message) = match self {
            Failure::Timeout(seconds) => {
                return format!("{{\"error\":\"timeout\",\"seconds\":{seconds}}}");
            }
            Failure::Usage(message) => ("usage", message.as_str()),
            Failure::BadEvent(message) => ("bad_event", message.as_str()),
            Failure::AlreadyRunning => (
                "already_running",
                "a server is already running on this state folder",
            ),
            Failure::NotRunning => ("not_running", "no server is running on this state folder"),
            Failure::Io(message) => ("io", message.as_str()),
        };
        format!(
            "{{\"error\":\"{code}\",\"message\":{}}}",
            json_string(message)
        )
    }
}

/// Wraps an I/O error with what was being done, for `map_err`.
fn io_failure(context: &str) -> impl FnOnce(io::Error) -> Failure + '_ {
    move |error| Failure::Io(format!("{context}: {error}"))
}

fn main() -> ExitCode {
    match run(env::args_os().skip(1).collect()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(failure) => {
            if print_line(&failure.to_json()).is_err() {
                eprintln!("{}", failure.to_json());
            }
            ExitCode::from(failure.exit_code())
        }
    }
}

/// The parsed command line. `given` lists the flags present, so each command refuses the ones it doesn't take.
#[derive(Default)]
struct Options {
    given: Vec<&'static str>,
    state: Option<PathBuf>,
    web: Option<PathBuf>,
    port: Option<u16>,
    route: Option<String>,
    timeout: Option<u64>,
    positionals: Vec<String>,
}

fn run(raw_arguments: Vec<OsString>) -> Result<(), Failure> {
    let arguments = raw_arguments
        .into_iter()
        .map(|argument| {
            argument
                .into_string()
                .map_err(|_| Failure::Usage("arguments must be UTF-8".to_string()))
        })
        .collect::<Result<Vec<String>, Failure>>()?;
    let options = parse_options(arguments)?;
    let Some((command, rest)) = options.positionals.split_first() else {
        return Err(Failure::Usage(USAGE.to_string()));
    };
    let rest = rest.to_vec();
    match command.as_str() {
        "serve" => serve(&options, &rest),
        "say" => say(&options, &rest),
        "ask" => ask(&options, &rest),
        "inbox" => inbox(&options, &rest),
        "status" => status(&options, &rest),
        "stop" => stop(&options, &rest),
        _ => Err(Failure::Usage(format!(
            "unknown command {command}\n{USAGE}"
        ))),
    }
}

fn parse_options(arguments: Vec<String>) -> Result<Options, Failure> {
    let mut options = Options::default();
    let mut arguments = arguments.into_iter();
    while let Some(argument) = arguments.next() {
        let mut value = |flag: &str| {
            arguments
                .next()
                .ok_or_else(|| Failure::Usage(format!("{flag} needs a value")))
        };
        let flag: &'static str = match argument.as_str() {
            "--state" => {
                options.state = Some(PathBuf::from(value("--state")?));
                "--state"
            }
            "--web" => {
                options.web = Some(PathBuf::from(value("--web")?));
                "--web"
            }
            "--port" => {
                let text = value("--port")?;
                options.port = Some(
                    text.parse()
                        .map_err(|_| Failure::Usage(format!("--port {text} is not a port")))?,
                );
                "--port"
            }
            "--route" => {
                let route = value("--route")?;
                if !ROUTES.contains(&route.as_str()) {
                    return Err(Failure::Usage(format!(
                        "--route must be one of {}",
                        ROUTES.join(", ")
                    )));
                }
                options.route = Some(route);
                "--route"
            }
            "--timeout" => {
                let text = value("--timeout")?;
                options.timeout = Some(text.parse().map_err(|_| {
                    Failure::Usage(format!("--timeout {text} is not whole seconds"))
                })?);
                "--timeout"
            }
            "--no-browser" => "--no-browser",
            flag if flag.starts_with("--") => {
                return Err(Failure::Usage(format!("unknown flag {flag}\n{USAGE}")));
            }
            _ => {
                options.positionals.push(argument);
                continue;
            }
        };
        if options.given.contains(&flag) {
            return Err(Failure::Usage(format!("{flag} given twice")));
        }
        options.given.push(flag);
    }
    Ok(options)
}

/// Refuses flags the command doesn't take and a wrong number of arguments. `--state` is always allowed.
fn check_arguments(
    options: &Options,
    rest: &[String],
    flags: &[&str],
    argument_count: usize,
) -> Result<(), Failure> {
    if let Some(flag) = options
        .given
        .iter()
        .find(|flag| **flag != "--state" && !flags.contains(flag))
    {
        return Err(Failure::Usage(format!(
            "this command doesn't take {flag}\n{USAGE}"
        )));
    }
    if rest.len() != argument_count {
        return Err(Failure::Usage(format!(
            "this command takes {argument_count} argument(s)\n{USAGE}"
        )));
    }
    Ok(())
}

/// Returns `Ok(true)` if `path` exists or is a symlink, `Ok(false)` on `NotFound`,
/// and `Err(Failure::Io)` for any other filesystem error (RULE-025, PROG-074).
fn path_exists_or_symlink(path: &Path) -> Result<bool, Failure> {
    match fs::symlink_metadata(path) {
        Ok(_) => Ok(true),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(io_failure(&format!("stat {}", path.display()))(error)),
    }
}

/// Resolves `$OWO_HOME` using the same 4-step precedence as `tools/lib/owo-home.sh`:
/// explicit `$OWO_HOME`, existing `~/.owo`, legacy `~/context` fallback, or fresh `~/.owo`.
/// Returns `Failure::Usage` when both inputs are missing/empty, or `Failure::Io` if stat fails.
fn resolve_owo_home_from(
    owo_home: Option<&OsStr>,
    home: Option<&OsStr>,
) -> Result<PathBuf, Failure> {
    if let Some(explicit) = owo_home.filter(|value| !value.is_empty()) {
        return Ok(Path::new(explicit).components().collect());
    }
    let home_dir: PathBuf = home
        .filter(|value| !value.is_empty())
        .map(|value| Path::new(value).components().collect())
        .ok_or_else(|| {
            Failure::Usage(
                "HOME is not set and OWO_HOME is unset; pass the folder explicitly".to_string(),
            )
        })?;
    let default_dir = home_dir.join(DEFAULT_OWO_DIR_NAME);
    if path_exists_or_symlink(&default_dir)? {
        return Ok(default_dir);
    }
    let legacy_dir = home_dir.join(LEGACY_OWO_DIR_NAME);
    if path_exists_or_symlink(&legacy_dir)? {
        return Ok(legacy_dir);
    }
    Ok(default_dir)
}

/// Resolves `relative` under `$OWO_HOME` from the process environment (`OWO_HOME`, `HOME`).
/// Propagates `Failure::Usage` or `Failure::Io` from [`resolve_owo_home_from`].
fn owo_home_path(relative: &str) -> Result<PathBuf, Failure> {
    let owo_home = env::var_os("OWO_HOME");
    let home = env::var_os("HOME");
    Ok(resolve_owo_home_from(owo_home.as_deref(), home.as_deref())?.join(relative))
}

fn state_of(options: &Options) -> Result<State, Failure> {
    let root = match &options.state {
        Some(root) => root.clone(),
        None => owo_home_path(DEFAULT_STATE_FROM_OWO_HOME)?,
    };
    Ok(State::new(root))
}

fn serve(options: &Options, rest: &[String]) -> Result<(), Failure> {
    check_arguments(
        options,
        rest,
        &["--port", "--web", "--route", "--no-browser"],
        0,
    )?;
    let state = state_of(options)?;
    let web = match &options.web {
        Some(web) => web.clone(),
        None => owo_home_path(DEFAULT_WEB_FROM_OWO_HOME)?,
    };
    let web_root = fs::canonicalize(&web)
        .ok()
        .filter(|root| root.is_dir())
        .ok_or_else(|| Failure::Usage(format!("--web {} is not a folder", web.display())))?;
    let route = options.route.as_deref().unwrap_or(ROUTES[0]);
    let open_browser = !options.given.contains(&"--no-browser");

    state
        .create_root()
        .map_err(io_failure("create state folder"))?;
    let Some(_server_lock) = state
        .try_lock_server()
        .map_err(io_failure("lock state folder"))?
    else {
        return Err(Failure::AlreadyRunning);
    };
    state.reset().map_err(io_failure("reset state folder"))?;
    let token = random_token().map_err(io_failure("read /dev/urandom"))?;
    let listener = TcpListener::bind(("127.0.0.1", options.port.unwrap_or(0)))
        .map_err(io_failure("bind 127.0.0.1"))?;
    let port = listener
        .local_addr()
        .map_err(io_failure("read bound port"))?
        .port();
    let url = format!("http://127.0.0.1:{port}/?t={token}#{route}");
    state
        .write_server_record(&ServerRecord {
            pid: std::process::id(),
            port,
            token: token.clone(),
            url: url.clone(),
        })
        .map_err(io_failure("write server.json"))?;
    print_line(&format!(
        "{{\"url\":{},\"port\":{port},\"state\":{}}}",
        json_string(&url),
        json_string(&state.root().to_string_lossy())
    ))?;
    if open_browser {
        open_ui(url);
    }
    server::run(
        listener,
        Arc::new(server::Context {
            token,
            port,
            web_root,
            state,
        }),
    );
    Ok(())
}

fn random_token() -> io::Result<String> {
    let mut bytes = [0u8; TOKEN_BYTES];
    File::open("/dev/urandom")?.read_exact(&mut bytes)?;
    Ok(bytes.iter().map(|byte| format!("{byte:02x}")).collect())
}

/// Where `serve` opens the control panel UI.
#[derive(Debug, PartialEq, Eq)]
enum OpenTarget {
    OwoUi { bin: PathBuf, socket: PathBuf },
    Mux { bin: PathBuf, socket: PathBuf },
    Browser,
}

/// Result of fail-closed socket inspection.
#[derive(Debug, PartialEq, Eq)]
enum SocketProbe {
    Safe(PathBuf),
    Absent,
    Unsafe,
}

/// Environment inputs for deterministic UI target resolution.
#[derive(Default)]
struct OpenEnv<'a> {
    ctl_socket_override: Option<&'a OsStr>,
    runtime_dir: Option<&'a OsStr>,
    darwin_user_temp_dir: Option<&'a OsStr>,
    owo_bin_override: Option<&'a OsStr>,
    mux_socket_override: Option<&'a OsStr>,
    mux_bin_override: Option<&'a OsStr>,
    home: Option<&'a OsStr>,
    xdg_runtime_dir: Option<&'a OsStr>,
}

/// Validates socket path syntax: absolute UTF-8, no ASCII control bytes (`< 0x20`), no `..` segments.
fn is_safe_socket_path_syntax(path: &Path) -> bool {
    let Some(text) = path.to_str() else {
        return false;
    };
    if text.is_empty() || !text.starts_with('/') || text.bytes().any(|byte| byte < 0x20) {
        return false;
    }
    !path
        .components()
        .any(|component| matches!(component, std::path::Component::ParentDir))
}

/// Validates a control socket path against `SPEC.md` §2.1: safe syntax and `<= 103` UTF-8 bytes.
fn is_valid_ctl_socket_path(path: &Path) -> bool {
    is_safe_socket_path_syntax(path)
        && path
            .to_str()
            .is_some_and(|text| text.len() <= MAX_SUN_PATH_BYTES)
}

/// Builds a platform-standard per-user socket path under `Library/Application Support/` (macOS)
/// or `$XDG_RUNTIME_DIR` / `~/.local/share/` (Linux).
fn platform_socket_path(
    home: Option<&OsStr>,
    xdg_runtime_dir: Option<&OsStr>,
    relative: &str,
) -> Option<PathBuf> {
    if cfg!(target_os = "macos") {
        home.filter(|value| !value.is_empty())
            .map(|dir| Path::new(dir).join("Library/Application Support").join(relative))
    } else {
        xdg_runtime_dir
            .filter(|value| !value.is_empty())
            .map(|dir| Path::new(dir).join(relative))
            .or_else(|| {
                home.filter(|value| !value.is_empty())
                    .map(|dir| Path::new(dir).join(".local/share").join(relative))
            })
    }
}

/// Resolves `owod.sock` per `SPEC.md` §2.1 (`SUN_LEN <= 103`).
/// Returns `Err(())` when an explicit `OWO_CTL_SOCK` or `OWO_RUNTIME_DIR` fails syntax validation
/// (or `OWO_CTL_SOCK` exceeds 103 bytes), failing closed.
fn owod_socket_path_from(env: &OpenEnv<'_>) -> Result<Option<PathBuf>, ()> {
    if let Some(explicit) = env.ctl_socket_override.filter(|value| !value.is_empty()) {
        let path = PathBuf::from(explicit);
        return is_valid_ctl_socket_path(&path)
            .then_some(Some(path))
            .ok_or(());
    }
    if let Some(runtime_dir) = env.runtime_dir.filter(|value| !value.is_empty()) {
        let candidate = Path::new(runtime_dir).join("owod.sock");
        if !is_safe_socket_path_syntax(&candidate) {
            return Err(());
        }
        if is_valid_ctl_socket_path(&candidate) {
            return Ok(Some(candidate));
        }
    } else if let Some(candidate) =
        platform_socket_path(env.home, env.xdg_runtime_dir, "owo/owod.sock")
        && is_valid_ctl_socket_path(&candidate)
    {
        return Ok(Some(candidate));
    }
    if cfg!(target_os = "macos")
        && let Some(temp_dir) = env.darwin_user_temp_dir.filter(|value| !value.is_empty())
    {
        let fallback = Path::new(temp_dir).join("owo/owod.sock");
        if is_valid_ctl_socket_path(&fallback) {
            return Ok(Some(fallback));
        }
    }
    Ok(None)
}

fn canonical_mux_socket_path_from(
    home: Option<&OsStr>,
    xdg_runtime_dir: Option<&OsStr>,
) -> Option<PathBuf> {
    platform_socket_path(home, xdg_runtime_dir, "owo/mux/control.sock")
}

/// 1-release compat fallback for legacy `owo-mux/control.sock`; remove in Wave 4b.
fn legacy_mux_socket_path_from(
    home: Option<&OsStr>,
    xdg_runtime_dir: Option<&OsStr>,
) -> Option<PathBuf> {
    platform_socket_path(home, xdg_runtime_dir, "owo-mux/control.sock")
}

/// Fail-closed check that `path` is a non-symlink `0600` Unix socket in a non-symlink,
/// non-group/other-writable directory owned by the same UID.
fn probe_socket(path: &Path) -> SocketProbe {
    let sock_meta = match fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return SocketProbe::Absent,
        Err(_) => return SocketProbe::Unsafe,
    };
    if sock_meta.file_type().is_symlink()
        || !sock_meta.file_type().is_socket()
        || sock_meta.mode() & 0o077 != 0
    {
        return SocketProbe::Unsafe;
    }
    let Some(parent) = path.parent() else {
        return SocketProbe::Unsafe;
    };
    let Ok(parent_meta) = fs::symlink_metadata(parent) else {
        return SocketProbe::Unsafe;
    };
    if !parent_meta.file_type().is_symlink()
        && parent_meta.file_type().is_dir()
        && parent_meta.mode() & 0o022 == 0
        && parent_meta.uid() == sock_meta.uid()
    {
        SocketProbe::Safe(path.to_path_buf())
    } else {
        SocketProbe::Unsafe
    }
}

fn is_executable_file(path: &Path) -> bool {
    fs::metadata(path).is_ok_and(|meta| meta.is_file() && meta.mode() & 0o111 != 0)
}

/// Resolves `owo` from explicit `OWO_BIN` (fail-closed) or known local install locations,
/// avoiding untrusted `$PATH` lookup.
fn resolve_owo_binary_from(bin_override: Option<&OsStr>, home: Option<&OsStr>) -> Option<PathBuf> {
    if let Some(explicit) = bin_override {
        return (!explicit.is_empty())
            .then(|| PathBuf::from(explicit))
            .filter(|path| is_executable_file(path));
    }
    let home_candidates = home
        .filter(|value| !value.is_empty())
        .into_iter()
        .flat_map(|dir| {
            let base = Path::new(dir);
            [base.join(".local/bin/owo"), base.join(".cargo/bin/owo")]
        });
    let system_candidates = [
        PathBuf::from("/opt/homebrew/bin/owo"),
        PathBuf::from("/usr/local/bin/owo"),
    ];
    home_candidates
        .chain(system_candidates)
        .find(|path| is_executable_file(path))
}

/// Resolves `owo-mux` from explicit `OWO_MUX_BIN` (fail-closed), `OwO Mux.app` bundle,
/// or legacy local install locations, avoiding untrusted `$PATH` lookup.
fn resolve_owo_mux_binary_from(
    bin_override: Option<&OsStr>,
    home: Option<&OsStr>,
) -> Option<PathBuf> {
    if let Some(explicit) = bin_override {
        return (!explicit.is_empty())
            .then(|| PathBuf::from(explicit))
            .filter(|path| is_executable_file(path));
    }
    let home_candidates = home
        .filter(|value| !value.is_empty())
        .into_iter()
        .flat_map(|dir| {
            let base = Path::new(dir);
            [
                base.join("Applications/OwO Mux.app/Contents/MacOS/owo-mux"),
                base.join(".local/bin/owo-mux"),
                base.join(".cargo/bin/owo-mux"),
            ]
        });
    let system_candidates = [
        PathBuf::from("/Applications/OwO Mux.app/Contents/MacOS/owo-mux"),
        PathBuf::from("/opt/homebrew/bin/owo-mux"),
        PathBuf::from("/usr/local/bin/owo-mux"),
    ];
    home_candidates
        .chain(system_candidates)
        .find(|path| is_executable_file(path))
}

/// Resolves UI opening in strict GAP-2 order:
/// 1. `owod.sock` (`SPEC.md` §2.1 `SUN_LEN <= 103`, delegating to `owo ui harness --detach`).
/// 2. Canonical `owo/mux/control.sock` (or explicit `OWO_MUX_SOCKET`).
/// 3. 1-release compat `owo-mux/control.sock` (Wave 4b removal).
/// 4. Standalone `127.0.0.1` loopback browser fallback.
///
/// Fails closed on any unsafe/symlinked socket without falling back to legacy sockets.
fn select_open_target(env: &OpenEnv<'_>) -> OpenTarget {
    match owod_socket_path_from(env) {
        Err(()) => return OpenTarget::Browser,
        Ok(Some(socket)) => match probe_socket(&socket) {
            SocketProbe::Safe(safe_socket) => {
                if let Some(bin) = resolve_owo_binary_from(env.owo_bin_override, env.home) {
                    return OpenTarget::OwoUi {
                        bin,
                        socket: safe_socket,
                    };
                }
            }
            SocketProbe::Unsafe => return OpenTarget::Browser,
            SocketProbe::Absent => {}
        },
        Ok(None) => {}
    }

    let mux_socket = if let Some(explicit) = env
        .mux_socket_override
        .filter(|value| !value.is_empty())
    {
        let path = Path::new(explicit);
        if !is_safe_socket_path_syntax(path) {
            return OpenTarget::Browser;
        }
        match probe_socket(path) {
            SocketProbe::Safe(socket) => Some(socket),
            SocketProbe::Absent | SocketProbe::Unsafe => return OpenTarget::Browser,
        }
    } else {
        match canonical_mux_socket_path_from(env.home, env.xdg_runtime_dir)
            .map(|path| probe_socket(&path))
        {
            Some(SocketProbe::Safe(socket)) => Some(socket),
            Some(SocketProbe::Unsafe) => return OpenTarget::Browser,
            Some(SocketProbe::Absent) | None => {
                match legacy_mux_socket_path_from(env.home, env.xdg_runtime_dir)
                    .map(|path| probe_socket(&path))
                {
                    Some(SocketProbe::Safe(socket)) => Some(socket),
                    Some(SocketProbe::Absent | SocketProbe::Unsafe) | None => None,
                }
            }
        }
    };
    let Some(socket) = mux_socket else {
        return OpenTarget::Browser;
    };
    let Some(bin) = resolve_owo_mux_binary_from(env.mux_bin_override, env.home) else {
        return OpenTarget::Browser;
    };
    OpenTarget::Mux { bin, socket }
}

/// Runs a UI opener subprocess with null stdio and a timeout, returning `true` on exit 0.
fn run_opener_with_timeout(command: &mut Command, context: &str, timeout: Duration) -> bool {
    let mut child = match command
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    {
        Ok(child) => child,
        Err(error) => {
            log_error(context, &error);
            return false;
        }
    };
    let deadline = Instant::now() + timeout;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return status.success(),
            Ok(None) => {
                if Instant::now() >= deadline {
                    if let Err(error) = child.kill()
                        && error.kind() != io::ErrorKind::InvalidInput
                    {
                        log_error(&format!("kill {context}"), &error);
                    }
                    if let Err(error) = child.wait() {
                        log_error(&format!("wait {context}"), &error);
                    }
                    return false;
                }
                thread::sleep(MUX_OPEN_POLL);
            }
            Err(error) => {
                log_error(&format!("wait {context}"), &error);
                return false;
            }
        }
    }
}

/// Invokes `owo ui harness --detach` bound to the validated `owod.sock` with null stdio and a timeout.
fn try_open_in_owo_ui(bin: &Path, socket: &Path, timeout: Duration) -> bool {
    let mut command = Command::new(bin);
    command
        .env("OWO_CTL_SOCK", socket)
        .args(["ui", "harness", "--detach"]);
    run_opener_with_timeout(&mut command, "open owo ui", timeout)
}

/// Invokes `owo-mux ctl --socket <socket> ui open --surface harness` with null stdio and a timeout.
fn try_open_in_mux(bin: &Path, socket: &Path, timeout: Duration) -> bool {
    let mut command = Command::new(bin);
    command
        .args(["ctl", "--socket"])
        .arg(socket)
        .args(["ui", "open", "--surface", "harness"]);
    run_opener_with_timeout(&mut command, "open mux", timeout)
}

fn open_ui_with(
    target: OpenTarget,
    url: &str,
    timeout: Duration,
    open_browser: impl FnOnce(&str),
) {
    let opened = match target {
        OpenTarget::OwoUi { bin, socket } => try_open_in_owo_ui(&bin, &socket, timeout),
        OpenTarget::Mux { bin, socket } => try_open_in_mux(&bin, &socket, timeout),
        OpenTarget::Browser => false,
    };
    if !opened {
        open_browser(url);
    }
}

/// Queries macOS `_CS_DARWIN_USER_TEMP_DIR` via `/usr/bin/getconf` only when needed for `SUN_LEN > 103`.
fn darwin_user_temp_dir() -> Option<OsString> {
    if !cfg!(target_os = "macos") {
        return None;
    }
    let output = match Command::new("/usr/bin/getconf")
        .arg("DARWIN_USER_TEMP_DIR")
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
    {
        Ok(output) => output,
        Err(error) => {
            log_error("getconf DARWIN_USER_TEMP_DIR", &error);
            return None;
        }
    };
    if !output.status.success() {
        log_error(
            "getconf DARWIN_USER_TEMP_DIR",
            &format!("exited with {}", output.status),
        );
        return None;
    }
    let text = match String::from_utf8(output.stdout) {
        Ok(text) => text,
        Err(error) => {
            log_error("decode DARWIN_USER_TEMP_DIR", &error);
            return None;
        }
    };
    let trimmed = text.trim_end_matches(['\r', '\n']);
    (!trimmed.is_empty()).then(|| OsString::from(trimmed))
}

/// Opens the panel via `owod.sock` (`owo ui harness --detach`), canonical/compat `OwO Mux` socket,
/// or the default browser, off the main thread. A failure is logged, never fatal: the URL is already printed.
fn open_ui(url: String) {
    let ctl_socket_override = env::var_os("OWO_CTL_SOCK");
    let runtime_dir = env::var_os("OWO_RUNTIME_DIR");
    let owo_bin_override = env::var_os("OWO_BIN");
    let mux_socket_override = env::var_os("OWO_MUX_SOCKET");
    let mux_bin_override = env::var_os("OWO_MUX_BIN");
    let home = env::var_os("HOME");
    let xdg_runtime_dir = env::var_os("XDG_RUNTIME_DIR");
    let mut open_env = OpenEnv {
        ctl_socket_override: ctl_socket_override.as_deref(),
        runtime_dir: runtime_dir.as_deref(),
        darwin_user_temp_dir: None,
        owo_bin_override: owo_bin_override.as_deref(),
        mux_socket_override: mux_socket_override.as_deref(),
        mux_bin_override: mux_bin_override.as_deref(),
        home: home.as_deref(),
        xdg_runtime_dir: xdg_runtime_dir.as_deref(),
    };
    let darwin_temp = (cfg!(target_os = "macos")
        && matches!(owod_socket_path_from(&open_env), Ok(None)))
    .then(darwin_user_temp_dir)
    .flatten();
    open_env.darwin_user_temp_dir = darwin_temp.as_deref();
    let target = select_open_target(&open_env);
    thread::spawn(move || open_ui_with(target, &url, MUX_OPEN_TIMEOUT, open_in_browser));
}

/// Opens the URL in the default browser. A failure is logged, never fatal: the URL is printed.
fn open_in_browser(url: &str) {
    let opener = if cfg!(target_os = "macos") {
        "open"
    } else {
        "xdg-open"
    };
    match Command::new(opener)
        .arg(url)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
    {
        Ok(status) if status.success() => {}
        Ok(status) => log_error("open browser", &format!("{opener} exited with {status}")),
        Err(error) => log_error("open browser", &error),
    }
}

fn say(options: &Options, rest: &[String]) -> Result<(), Failure> {
    check_arguments(options, rest, &[], 1)?;
    let state = state_of(options)?;
    let line = checked_event(&rest[0])?;
    let seq = state
        .append_event(line)
        .map_err(io_failure("append event"))?;
    print_line(&format!("{{\"ok\":true,\"seq\":{seq}}}"))
}

fn checked_event(text: &str) -> Result<&str, Failure> {
    guard::check_event_line(text).map_err(|error| Failure::BadEvent(error.message().to_string()))
}

fn ask(options: &Options, rest: &[String]) -> Result<(), Failure> {
    check_arguments(options, rest, &["--timeout"], 2)?;
    let state = state_of(options)?;
    let (id, question) = (&rest[0], checked_event(&rest[1])?);
    if !guard::is_valid_id(id) {
        return Err(Failure::BadEvent(
            "id must match [A-Za-z0-9_-]{1,64}".to_string(),
        ));
    }
    if !guard::question_has_id(question, id) {
        return Err(Failure::BadEvent(format!(
            "question must contain \"id\":\"{id}\""
        )));
    }
    let answer_path = state.answer(id);
    // A late answer to an earlier ask of this id must not answer this one.
    store::remove_file_if_present(&answer_path).map_err(io_failure("clear old answer"))?;
    state
        .append_event(question)
        .map_err(io_failure("append question"))?;
    let answer = wait_for(options.timeout, || match fs::read_to_string(&answer_path) {
        Ok(answer) => {
            store::remove_file_if_present(&answer_path).map_err(io_failure("remove answer"))?;
            Ok(Some(answer))
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(io_failure("read answer")(error)),
    })?;
    print_line(answer.trim_end())
}

fn inbox(options: &Options, rest: &[String]) -> Result<(), Failure> {
    check_arguments(options, rest, &["--timeout"], 0)?;
    let state = state_of(options)?;
    let instruction = wait_for(options.timeout, || take_oldest_instruction(&state))?;
    print_line(instruction.trim_end())
}

/// Moves the oldest `inbox/<seq>.json` to `inbox/done/` and returns it. Another `inbox` winning the rename
/// just means there's nothing for this one yet.
fn take_oldest_instruction(state: &State) -> Result<Option<String>, Failure> {
    let entries = match fs::read_dir(state.inbox()) {
        Ok(entries) => entries,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(io_failure("read inbox")(error)),
    };
    let oldest = entries
        .filter_map(Result::ok)
        .filter(|entry| entry.file_type().is_ok_and(|kind| kind.is_file()))
        .filter_map(|entry| entry.file_name().into_string().ok())
        .filter(|name| name.ends_with(".json") && !name.starts_with('.'))
        .min();
    let Some(name) = oldest else {
        return Ok(None);
    };
    fs::create_dir_all(state.inbox_done()).map_err(io_failure("create inbox/done"))?;
    let done_path = state.inbox_done().join(&name);
    match fs::rename(state.inbox().join(&name), &done_path) {
        Ok(()) => fs::read_to_string(&done_path)
            .map(Some)
            .map_err(io_failure("read instruction")),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(io_failure("move instruction to inbox/done")(error)),
    }
}

/// Calls `check` every [`POLL_INTERVAL`] until it returns a value, or the timeout passes.
fn wait_for<T>(
    timeout_seconds: Option<u64>,
    mut check: impl FnMut() -> Result<Option<T>, Failure>,
) -> Result<T, Failure> {
    let deadline =
        timeout_seconds.map(|seconds| (seconds, Instant::now() + Duration::from_secs(seconds)));
    loop {
        if let Some(value) = check()? {
            return Ok(value);
        }
        if let Some((seconds, deadline)) = deadline
            && Instant::now() >= deadline
        {
            return Err(Failure::Timeout(seconds));
        }
        thread::sleep(POLL_INTERVAL);
    }
}

fn status(options: &Options, rest: &[String]) -> Result<(), Failure> {
    check_arguments(options, rest, &[], 0)?;
    let state = state_of(options)?;
    if state
        .server_running()
        .map_err(io_failure("check server lock"))?
    {
        let record = state
            .read_server_record()
            .map_err(io_failure("read server.json"))?;
        print_line(&format!(
            "{{\"running\":true,\"url\":{}}}",
            json_string(&record.url)
        ))
    } else {
        print_line("{\"running\":false,\"url\":null}")
    }
}

fn stop(options: &Options, rest: &[String]) -> Result<(), Failure> {
    check_arguments(options, rest, &[], 0)?;
    let state = state_of(options)?;
    if !state
        .server_running()
        .map_err(io_failure("check server lock"))?
    {
        return Err(Failure::NotRunning);
    }
    let record = state
        .read_server_record()
        .map_err(io_failure("read server.json"))?;
    let killed = Command::new("kill")
        .arg(record.pid.to_string())
        .status()
        .map_err(io_failure("run kill"))?;
    if !killed.success() {
        return Err(Failure::Io(format!(
            "kill {} exited with {killed}",
            record.pid
        )));
    }
    let deadline = Instant::now() + STOP_WAIT;
    while state
        .server_running()
        .map_err(io_failure("check server lock"))?
    {
        if Instant::now() >= deadline {
            return Err(Failure::Io(format!("server {} did not stop", record.pid)));
        }
        thread::sleep(POLL_INTERVAL);
    }
    state
        .remove_server_record()
        .map_err(io_failure("remove server.json"))?;
    print_line("{\"stopped\":true}")
}

fn print_line(text: &str) -> Result<(), Failure> {
    let mut stdout = io::stdout().lock();
    writeln!(stdout, "{text}")
        .and_then(|()| stdout.flush())
        .map_err(io_failure("write stdout"))
}

/// One JSON log line on stderr, so stdout holds only results (PROG-076). Never given the token.
pub fn log_error(context: &str, error: &dyn Display) {
    eprintln!(
        "{{\"level\":\"error\",\"context\":{},\"message\":{}}}",
        json_string(context),
        json_string(&error.to_string())
    );
}

/// A Rust string as a quoted JSON string.
pub fn json_string(text: &str) -> String {
    let mut quoted = String::with_capacity(text.len() + 2);
    quoted.push('"');
    for character in text.chars() {
        match character {
            '"' => quoted.push_str("\\\""),
            '\\' => quoted.push_str("\\\\"),
            '\n' => quoted.push_str("\\n"),
            '\r' => quoted.push_str("\\r"),
            '\t' => quoted.push_str("\\t"),
            control if u32::from(control) < 0x20 => {
                quoted.push_str(&format!("\\u{:04x}", u32::from(control)))
            }
            other => quoted.push(other),
        }
    }
    quoted.push('"');
    quoted
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn json_string_escapes() {
        assert_eq!(
            json_string("a\"b\\c\nd\u{1}é"),
            "\"a\\\"b\\\\c\\nd\\u0001é\""
        );
    }

    #[test]
    fn failure_exit_codes_and_json() {
        assert_eq!(Failure::Timeout(5).exit_code(), 3);
        assert_eq!(
            Failure::Timeout(5).to_json(),
            r#"{"error":"timeout","seconds":5}"#
        );
        assert_eq!(Failure::Usage(String::new()).exit_code(), 2);
        assert_eq!(Failure::BadEvent(String::new()).exit_code(), 2);
        assert_eq!(Failure::AlreadyRunning.exit_code(), 1);
        assert_eq!(
            Failure::NotRunning.to_json(),
            r#"{"error":"not_running","message":"no server is running on this state folder"}"#
        );
    }

    struct TestDir(PathBuf);

    impl TestDir {
        fn new(label: &str) -> Result<TestDir, String> {
            use std::sync::atomic::{AtomicUsize, Ordering};

            static COUNTER: AtomicUsize = AtomicUsize::new(0);
            let seq = COUNTER.fetch_add(1, Ordering::SeqCst);
            let path = env::temp_dir().join(format!("cp-{}-{seq}-{label}", std::process::id()));
            fs::create_dir_all(&path).map_err(|error| error.to_string())?;
            Ok(TestDir(path))
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            if let Err(error) = fs::remove_dir_all(&self.0) {
                eprintln!("could not remove {}: {error}", self.0.display());
            }
        }
    }

    #[test]
    fn resolve_owo_home_explicit_wins_and_strips_trailing_slashes() -> Result<(), String> {
        let base = TestDir::new("explicit")?;
        let home = base.0.join("home");
        fs::create_dir_all(home.join(".owo")).map_err(|error| error.to_string())?;
        fs::create_dir_all(home.join("context")).map_err(|error| error.to_string())?;
        let explicit = format!("{}/custom///", base.0.display());
        let resolved =
            resolve_owo_home_from(Some(OsStr::new(&explicit)), Some(home.as_os_str()))
                .map_err(|error| error.to_json())?;
        assert_eq!(resolved.as_os_str(), base.0.join("custom").as_os_str());
        Ok(())
    }

    #[test]
    fn resolve_owo_home_existing_dot_owo_wins_over_legacy() -> Result<(), String> {
        let base = TestDir::new("both")?;
        fs::create_dir_all(base.0.join(".owo")).map_err(|error| error.to_string())?;
        fs::create_dir_all(base.0.join("context")).map_err(|error| error.to_string())?;
        let resolved =
            resolve_owo_home_from(None, Some(base.0.as_os_str())).map_err(|error| error.to_json())?;
        assert_eq!(resolved.as_os_str(), base.0.join(".owo").as_os_str());
        Ok(())
    }

    #[test]
    fn resolve_owo_home_falls_back_to_legacy_context() -> Result<(), String> {
        let base = TestDir::new("legacy")?;
        fs::create_dir_all(base.0.join("context")).map_err(|error| error.to_string())?;
        let resolved =
            resolve_owo_home_from(None, Some(base.0.as_os_str())).map_err(|error| error.to_json())?;
        assert_eq!(resolved.as_os_str(), base.0.join("context").as_os_str());

        let resolved_empty = resolve_owo_home_from(Some(OsStr::new("")), Some(base.0.as_os_str()))
            .map_err(|error| error.to_json())?;
        assert_eq!(resolved_empty.as_os_str(), base.0.join("context").as_os_str());
        Ok(())
    }

    #[test]
    fn resolve_owo_home_fresh_defaults_to_dot_owo() -> Result<(), String> {
        let base = TestDir::new("fresh")?;
        let resolved =
            resolve_owo_home_from(None, Some(base.0.as_os_str())).map_err(|error| error.to_json())?;
        assert_eq!(resolved.as_os_str(), base.0.join(".owo").as_os_str());
        Ok(())
    }

    #[test]
    fn resolve_owo_home_respects_symlinks_and_missing_home() -> Result<(), String> {
        use std::os::unix::fs::symlink;

        let base = TestDir::new("symlink")?;
        let home = base.0.join("home");
        let target = base.0.join("real-context");
        fs::create_dir_all(&home).map_err(|error| error.to_string())?;
        fs::create_dir_all(&target).map_err(|error| error.to_string())?;
        symlink(&target, home.join("context")).map_err(|error| error.to_string())?;
        let resolved =
            resolve_owo_home_from(None, Some(home.as_os_str())).map_err(|error| error.to_json())?;
        assert_eq!(resolved.as_os_str(), home.join("context").as_os_str());

        assert!(matches!(resolve_owo_home_from(None, None), Err(Failure::Usage(_))));
        Ok(())
    }

    fn new_short_test_dir() -> Result<TestDir, String> {
        use std::sync::atomic::{AtomicUsize, Ordering};

        static SHORT_COUNTER: AtomicUsize = AtomicUsize::new(0);
        let pid_tag = (std::process::id() as usize) % 256;
        // Keep macOS sun_path <= 103 bytes while avoiding collisions across concurrent test runs.
        for _ in 0..64 {
            let seq = SHORT_COUNTER.fetch_add(1, Ordering::SeqCst);
            let path = env::temp_dir().join(format!("o{:02x}{seq}", pid_tag));
            match fs::create_dir(&path) {
                Ok(()) => return Ok(TestDir(path)),
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(error) => return Err(error.to_string()),
            }
        }
        Err("could not allocate unique short test directory".to_string())
    }

    fn bind_test_socket(
        path: &Path,
        dir_mode: u32,
        sock_mode: u32,
    ) -> Result<std::os::unix::net::UnixListener, String> {
        use std::os::unix::fs::PermissionsExt;
        use std::os::unix::net::UnixListener;

        let parent = path
            .parent()
            .ok_or_else(|| format!("socket path has no parent: {}", path.display()))?;
        fs::create_dir_all(parent).map_err(|error| error.to_string())?;
        fs::set_permissions(parent, fs::Permissions::from_mode(dir_mode))
            .map_err(|error| error.to_string())?;
        let listener = UnixListener::bind(path).map_err(|error| error.to_string())?;
        fs::set_permissions(path, fs::Permissions::from_mode(sock_mode))
            .map_err(|error| error.to_string())?;
        Ok(listener)
    }

    fn write_exec(path: &Path, script: &str) -> Result<(), String> {
        use std::os::unix::fs::PermissionsExt;

        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).map_err(|error| error.to_string())?;
        }
        fs::write(path, script).map_err(|error| error.to_string())?;
        fs::set_permissions(path, fs::Permissions::from_mode(0o700))
            .map_err(|error| error.to_string())
    }

    #[test]
    fn select_open_target_picks_mux_when_socket_and_bin_are_safe() -> Result<(), String> {
        let base = TestDir::new("mux-live")?;
        let sock_path = base.0.join("mux/control.sock");
        let _listener = bind_test_socket(&sock_path, 0o700, 0o600)?;

        let bin_path = base.0.join("owo-mux");
        write_exec(&bin_path, "#!/bin/sh\nexit 0\n")?;

        assert_eq!(
            select_open_target(&OpenEnv {
                mux_socket_override: Some(sock_path.as_os_str()),
                mux_bin_override: Some(bin_path.as_os_str()),
                home: Some(base.0.as_os_str()),
                ..OpenEnv::default()
            }),
            OpenTarget::Mux {
                bin: bin_path,
                socket: sock_path,
            }
        );
        Ok(())
    }

    #[test]
    fn select_open_target_falls_back_to_browser_when_mux_absent_or_unsafe() -> Result<(), String> {
        use std::os::unix::fs::{PermissionsExt, symlink};

        let base = TestDir::new("mux-absent")?;
        let bin_path = base.0.join("owo-mux");
        write_exec(&bin_path, "#!/bin/sh\nexit 0\n")?;

        // Absent socket -> Browser.
        let missing_sock = base.0.join("missing.sock");
        assert_eq!(
            select_open_target(&OpenEnv {
                mux_socket_override: Some(missing_sock.as_os_str()),
                mux_bin_override: Some(bin_path.as_os_str()),
                home: Some(base.0.as_os_str()),
                ..OpenEnv::default()
            }),
            OpenTarget::Browser
        );

        // Unsafe socket permissions (0644) -> Browser (fail-closed).
        let sock_path = base.0.join("mux/control.sock");
        let _listener = bind_test_socket(&sock_path, 0o700, 0o644)?;
        assert_eq!(
            select_open_target(&OpenEnv {
                mux_socket_override: Some(sock_path.as_os_str()),
                mux_bin_override: Some(bin_path.as_os_str()),
                home: Some(base.0.as_os_str()),
                ..OpenEnv::default()
            }),
            OpenTarget::Browser
        );

        // Symlink to a safe socket -> Browser (fail-closed).
        fs::set_permissions(&sock_path, fs::Permissions::from_mode(0o600))
            .map_err(|error| error.to_string())?;
        let link_path = base.0.join("mux/link.sock");
        symlink(&sock_path, &link_path).map_err(|error| error.to_string())?;
        assert_eq!(
            select_open_target(&OpenEnv {
                mux_socket_override: Some(link_path.as_os_str()),
                mux_bin_override: Some(bin_path.as_os_str()),
                home: Some(base.0.as_os_str()),
                ..OpenEnv::default()
            }),
            OpenTarget::Browser
        );

        // Missing or non-executable binary -> Browser.
        let non_exec = base.0.join("not-exec");
        fs::write(&non_exec, "#!/bin/sh\nexit 0\n").map_err(|error| error.to_string())?;
        fs::set_permissions(&non_exec, fs::Permissions::from_mode(0o600))
            .map_err(|error| error.to_string())?;
        assert_eq!(
            select_open_target(&OpenEnv {
                mux_socket_override: Some(sock_path.as_os_str()),
                mux_bin_override: Some(non_exec.as_os_str()),
                home: Some(base.0.as_os_str()),
                ..OpenEnv::default()
            }),
            OpenTarget::Browser
        );
        Ok(())
    }

    #[test]
    fn select_open_target_enforces_gap2_precedence_and_fail_closed() -> Result<(), String> {
        use std::os::unix::fs::{PermissionsExt, symlink};

        let home = new_short_test_dir()?;
        let owo_bin = home.0.join("bin/owo");
        let mux_bin = home.0.join("bin/owo-mux");
        write_exec(&owo_bin, "#!/bin/sh\nexit 0\n")?;
        write_exec(&mux_bin, "#!/bin/sh\nexit 0\n")?;

        let env = OpenEnv {
            owo_bin_override: Some(owo_bin.as_os_str()),
            mux_bin_override: Some(mux_bin.as_os_str()),
            home: Some(home.0.as_os_str()),
            ..OpenEnv::default()
        };

        // 4. Nothing present -> Browser.
        assert_eq!(select_open_target(&env), OpenTarget::Browser);

        let owod_path = owod_socket_path_from(&env)
            .map_err(|()| "expected valid owod.sock path".to_string())?
            .ok_or_else(|| "expected Some owod.sock path".to_string())?;
        let canonical_path = canonical_mux_socket_path_from(env.home, env.xdg_runtime_dir)
            .ok_or_else(|| "expected canonical mux socket path".to_string())?;
        let legacy_path = legacy_mux_socket_path_from(env.home, env.xdg_runtime_dir)
            .ok_or_else(|| "expected legacy mux socket path".to_string())?;

        // 3. Only legacy 1-release compat owo-mux/control.sock -> Mux (legacy).
        let _legacy_listener = bind_test_socket(&legacy_path, 0o700, 0o600)?;
        assert_eq!(
            select_open_target(&env),
            OpenTarget::Mux {
                bin: mux_bin.clone(),
                socket: legacy_path.clone(),
            }
        );

        // 2. Canonical owo/mux/control.sock beats legacy owo-mux/control.sock.
        let canonical_listener = bind_test_socket(&canonical_path, 0o700, 0o600)?;
        assert_eq!(
            select_open_target(&env),
            OpenTarget::Mux {
                bin: mux_bin.clone(),
                socket: canonical_path.clone(),
            }
        );

        // 1. owod.sock beats both canonical and legacy mux sockets.
        let owod_listener = bind_test_socket(&owod_path, 0o700, 0o600)?;
        assert_eq!(
            select_open_target(&env),
            OpenTarget::OwoUi {
                bin: owo_bin.clone(),
                socket: owod_path.clone(),
            }
        );

        // Fail-closed: unsafe owod.sock (0644) must NOT fall back to safe canonical/legacy sockets.
        fs::set_permissions(&owod_path, fs::Permissions::from_mode(0o644))
            .map_err(|error| error.to_string())?;
        assert_eq!(select_open_target(&env), OpenTarget::Browser);

        // Fail-closed: symlinked owod.sock must NOT fall back to safe canonical/legacy sockets.
        drop(owod_listener);
        fs::remove_file(&owod_path).map_err(|error| error.to_string())?;
        symlink(&canonical_path, &owod_path).map_err(|error| error.to_string())?;
        assert_eq!(select_open_target(&env), OpenTarget::Browser);
        fs::remove_file(&owod_path).map_err(|error| error.to_string())?;

        // Fail-closed: invalid explicit OWO_CTL_SOCK (>103 bytes, .., control char) -> Browser, no fallback.
        let too_long = format!("/{}/owod.sock", "a".repeat(MAX_SUN_PATH_BYTES));
        for bad_ctl in [too_long.as_str(), "/tmp/../owod.sock", "/tmp/bad\t/owod.sock", "relative/owod.sock"] {
            assert_eq!(
                select_open_target(&OpenEnv {
                    ctl_socket_override: Some(OsStr::new(bad_ctl)),
                    owo_bin_override: Some(owo_bin.as_os_str()),
                    mux_bin_override: Some(mux_bin.as_os_str()),
                    home: Some(home.0.as_os_str()),
                    ..OpenEnv::default()
                }),
                OpenTarget::Browser
            );
        }

        // Fail-closed: unsafe canonical owo/mux/control.sock (0644) must NOT fall back to safe legacy.
        fs::set_permissions(&canonical_path, fs::Permissions::from_mode(0o644))
            .map_err(|error| error.to_string())?;
        assert_eq!(select_open_target(&env), OpenTarget::Browser);

        // Fail-closed: symlinked canonical owo/mux/control.sock must NOT fall back to safe legacy.
        drop(canonical_listener);
        fs::remove_file(&canonical_path).map_err(|error| error.to_string())?;
        symlink(&legacy_path, &canonical_path).map_err(|error| error.to_string())?;
        assert_eq!(select_open_target(&env), OpenTarget::Browser);
        Ok(())
    }

    #[test]
    fn owod_socket_path_respects_runtime_dir_and_sun_len_fallback() -> Result<(), String> {
        let base = new_short_test_dir()?;
        let runtime_sock = base.0.join("owod.sock");
        assert_eq!(
            owod_socket_path_from(&OpenEnv {
                runtime_dir: Some(base.0.as_os_str()),
                ..OpenEnv::default()
            }),
            Ok(Some(runtime_sock))
        );

        // Invalid OWO_RUNTIME_DIR syntax must fail closed (Err), never fall through to HOME.
        for bad_runtime in ["/tmp/../evil", "relative/dir", "/tmp/bad\tdir"] {
            assert_eq!(
                owod_socket_path_from(&OpenEnv {
                    runtime_dir: Some(OsStr::new(bad_runtime)),
                    home: Some(base.0.as_os_str()),
                    ..OpenEnv::default()
                }),
                Err(())
            );
        }

        if cfg!(target_os = "macos") {
            let long_home = format!("/Users/{}", "x".repeat(70));
            let expected = base.0.join("owo/owod.sock");
            assert_eq!(
                owod_socket_path_from(&OpenEnv {
                    home: Some(OsStr::new(&long_home)),
                    darwin_user_temp_dir: Some(base.0.as_os_str()),
                    ..OpenEnv::default()
                }),
                Ok(Some(expected.clone()))
            );
            // Overlong OWO_RUNTIME_DIR falls back to DARWIN_USER_TEMP_DIR, not HOME.
            let long_runtime = format!("/{}", "r".repeat(MAX_SUN_PATH_BYTES));
            assert_eq!(
                owod_socket_path_from(&OpenEnv {
                    runtime_dir: Some(OsStr::new(&long_runtime)),
                    home: Some(base.0.as_os_str()),
                    darwin_user_temp_dir: Some(base.0.as_os_str()),
                    ..OpenEnv::default()
                }),
                Ok(Some(expected))
            );
        }
        Ok(())
    }

    #[test]
    fn resolve_owo_mux_binary_prefers_app_bundle_over_legacy_local_bin() -> Result<(), String> {
        let base = TestDir::new("mux-bin-pref")?;
        let app_bin = base
            .0
            .join("Applications/OwO Mux.app/Contents/MacOS/owo-mux");
        let legacy_bin = base.0.join(".local/bin/owo-mux");
        write_exec(&app_bin, "#!/bin/sh\nexit 0\n")?;
        write_exec(&legacy_bin, "#!/bin/sh\nexit 0\n")?;
        assert_eq!(
            resolve_owo_mux_binary_from(None, Some(base.0.as_os_str())),
            Some(app_bin)
        );
        Ok(())
    }

    #[test]
    fn open_ui_with_invokes_owo_ui_and_falls_back_on_failure() -> Result<(), String> {
        let base = TestDir::new("owo-ui-open")?;
        let argv_file = base.0.join("argv.txt");
        let sock_env_file = base.0.join("sock_env.txt");
        let ok_bin = base.0.join("owo-ok");
        write_exec(
            &ok_bin,
            &format!(
                "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"{}\"\nprintf '%s' \"$OWO_CTL_SOCK\" > \"{}\"\nexit 0\n",
                argv_file.display(),
                sock_env_file.display(),
            ),
        )?;

        let sock_path = base.0.join("owod.sock");
        let mut browser_url = None;
        open_ui_with(
            OpenTarget::OwoUi {
                bin: ok_bin,
                socket: sock_path.clone(),
            },
            "http://127.0.0.1:1234/?t=abc#panel",
            MUX_OPEN_TIMEOUT,
            |url| browser_url = Some(url.to_string()),
        );
        assert_eq!(browser_url, None);
        let recorded = fs::read_to_string(&argv_file).map_err(|error| error.to_string())?;
        assert_eq!(
            recorded.lines().collect::<Vec<_>>(),
            vec!["ui", "harness", "--detach"]
        );
        let recorded_sock =
            fs::read_to_string(&sock_env_file).map_err(|error| error.to_string())?;
        assert_eq!(recorded_sock, sock_path.to_string_lossy());

        let fail_bin = base.0.join("owo-fail");
        write_exec(&fail_bin, "#!/bin/sh\nexit 1\n")?;
        let mut fallback_url = None;
        open_ui_with(
            OpenTarget::OwoUi {
                bin: fail_bin,
                socket: sock_path,
            },
            "http://127.0.0.1:1234/?t=abc#panel",
            MUX_OPEN_TIMEOUT,
            |url| fallback_url = Some(url.to_string()),
        );
        assert_eq!(
            fallback_url.as_deref(),
            Some("http://127.0.0.1:1234/?t=abc#panel")
        );
        Ok(())
    }

    #[test]
    fn open_ui_with_invokes_mux_ctl_and_falls_back_on_failure() -> Result<(), String> {
        use std::os::unix::fs::PermissionsExt;

        let base = TestDir::new("mux-open")?;
        let argv_file = base.0.join("argv.txt");
        let ok_bin = base.0.join("mux-ok");
        fs::write(
            &ok_bin,
            format!(
                "#!/bin/sh\nprintf '%s\\n' \"$@\" > \"{}\"\nexit 0\n",
                argv_file.display()
            ),
        )
        .map_err(|error| error.to_string())?;
        fs::set_permissions(&ok_bin, fs::Permissions::from_mode(0o700))
            .map_err(|error| error.to_string())?;

        let sock_path = base.0.join("control.sock");
        let mut browser_url = None;
        open_ui_with(
            OpenTarget::Mux {
                bin: ok_bin,
                socket: sock_path.clone(),
            },
            "http://127.0.0.1:1234/?t=abc#panel",
            MUX_OPEN_TIMEOUT,
            |url| browser_url = Some(url.to_string()),
        );
        assert_eq!(browser_url, None);
        let recorded = fs::read_to_string(&argv_file).map_err(|error| error.to_string())?;
        assert_eq!(
            recorded.lines().collect::<Vec<_>>(),
            vec![
                "ctl",
                "--socket",
                sock_path.to_string_lossy().as_ref(),
                "ui",
                "open",
                "--surface",
                "harness",
            ]
        );

        // Failing owo-mux falls back to the browser with the URL.
        let fail_bin = base.0.join("mux-fail");
        fs::write(&fail_bin, "#!/bin/sh\nexit 1\n").map_err(|error| error.to_string())?;
        fs::set_permissions(&fail_bin, fs::Permissions::from_mode(0o700))
            .map_err(|error| error.to_string())?;
        let mut fallback_url = None;
        open_ui_with(
            OpenTarget::Mux {
                bin: fail_bin,
                socket: sock_path,
            },
            "http://127.0.0.1:1234/?t=abc#panel",
            MUX_OPEN_TIMEOUT,
            |url| fallback_url = Some(url.to_string()),
        );
        assert_eq!(
            fallback_url.as_deref(),
            Some("http://127.0.0.1:1234/?t=abc#panel")
        );

        // Browser target calls browser directly.
        let mut direct_url = None;
        open_ui_with(
            OpenTarget::Browser,
            "http://127.0.0.1:1234/?t=abc#doctor",
            MUX_OPEN_TIMEOUT,
            |url| direct_url = Some(url.to_string()),
        );
        assert_eq!(
            direct_url.as_deref(),
            Some("http://127.0.0.1:1234/?t=abc#doctor")
        );
        Ok(())
    }
}

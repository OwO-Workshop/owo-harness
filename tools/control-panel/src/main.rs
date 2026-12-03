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
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};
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
        open_in_browser(url);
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

/// Opens the URL in the default browser, off the main thread. A failure is logged, never fatal: the URL is printed.
fn open_in_browser(url: String) {
    let opener = if cfg!(target_os = "macos") {
        "open"
    } else {
        "xdg-open"
    };
    thread::spawn(move || match Command::new(opener).arg(&url).status() {
        Ok(status) if status.success() => {}
        Ok(status) => log_error("open browser", &format!("{opener} exited with {status}")),
        Err(error) => log_error("open browser", &error),
    });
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
            use std::time::{SystemTime, UNIX_EPOCH};

            static COUNTER: AtomicUsize = AtomicUsize::new(0);
            let nanos = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map_err(|error| error.to_string())?
                .as_nanos();
            let seq = COUNTER.fetch_add(1, Ordering::SeqCst);
            let path = env::temp_dir().join(format!(
                "control-panel-owo-home-{}-{nanos}-{seq}-{label}",
                std::process::id()
            ));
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
}

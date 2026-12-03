//! End to end through the built binary: each test starts its own server on a free port, in its own temp
//! state and web folders, with `--no-browser`. Nothing touches `$OWO_HOME`.

use std::fs;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::TcpStream;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdout, Command, Output, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

type TestResult = Result<(), String>;

/// One request: method, target and headers.
type Case<'a> = (&'a str, &'a str, Vec<(&'a str, &'a str)>);

const BINARY: &str = env!("CARGO_BIN_EXE_control-panel");
const WAIT: Duration = Duration::from_secs(10);
const INDEX_HTML: &str = "<!doctype html><title>panel</title>";

static NEXT_FOLDER: AtomicUsize = AtomicUsize::new(0);

/// A folder under the system temp folder, removed on drop.
struct TempFolder(PathBuf);

impl TempFolder {
    fn new(label: &str) -> Result<TempFolder, String> {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|error| error.to_string())?
            .as_nanos();
        let number = NEXT_FOLDER.fetch_add(1, Ordering::SeqCst);
        let path = std::env::temp_dir().join(format!(
            "control-panel-test-{}-{nanos}-{number}-{label}",
            std::process::id()
        ));
        fs::create_dir_all(&path).map_err(|error| format!("create {}: {error}", path.display()))?;
        Ok(TempFolder(path))
    }
}

impl Drop for TempFolder {
    fn drop(&mut self) {
        if let Err(error) = fs::remove_dir_all(&self.0) {
            eprintln!("could not remove {}: {error}", self.0.display());
        }
    }
}

/// A running `serve`, killed on drop.
struct Server {
    child: Child,
    _stdout: BufReader<ChildStdout>,
    port: u16,
    token: String,
    first_line: String,
    state: TempFolder,
    web: TempFolder,
}

impl Server {
    fn start() -> Result<Server, String> {
        let state = TempFolder::new("state")?;
        let web = TempFolder::new("web")?;
        fs::write(web.0.join("index.html"), INDEX_HTML).map_err(|error| error.to_string())?;
        fs::write(web.0.join("panel.js"), "console.log(1)").map_err(|error| error.to_string())?;
        let mut child = Command::new(BINARY)
            .args([
                "--state",
                &path_text(&state.0),
                "serve",
                "--no-browser",
                "--port",
                "0",
                "--web",
                &path_text(&web.0),
            ])
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .map_err(|error| format!("spawn serve: {error}"))?;
        let stdout = child.stdout.take().ok_or("serve has no stdout")?;
        let mut stdout = BufReader::new(stdout);
        let mut first_line = String::new();
        stdout
            .read_line(&mut first_line)
            .map_err(|error| format!("read serve's first line: {error}"))?;
        let port = between(&first_line, "\"port\":", ",")
            .and_then(|port| port.parse().ok())
            .ok_or_else(|| format!("no port in {first_line:?}"))?;
        let token = between(&first_line, "?t=", "#")
            .ok_or_else(|| format!("no token in {first_line:?}"))?
            .to_string();
        Ok(Server {
            child,
            _stdout: stdout,
            port,
            token,
            first_line,
            state,
            web,
        })
    }

    fn cli(&self, arguments: &[&str]) -> Result<Output, String> {
        cli(&self.state.0, arguments)
    }

    fn get(&self, target: &str, headers: &[(&str, &str)]) -> Result<(u16, String, String), String> {
        http(self.port, "GET", target, headers, "")
    }

    fn post(
        &self,
        target: &str,
        headers: &[(&str, &str)],
        body: &str,
    ) -> Result<(u16, String, String), String> {
        http(self.port, "POST", target, headers, body)
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        if let Err(error) = self.child.kill().and_then(|()| self.child.wait().map(drop)) {
            eprintln!("could not stop serve: {error}");
        }
    }
}

fn path_text(path: &Path) -> String {
    path.to_string_lossy().into_owned()
}

fn between<'a>(text: &'a str, start: &str, end: &str) -> Option<&'a str> {
    text.split_once(start)?
        .1
        .split_once(end)
        .map(|(value, _)| value)
}

fn cli(state: &Path, arguments: &[&str]) -> Result<Output, String> {
    Command::new(BINARY)
        .args(["--state", &path_text(state)])
        .args(arguments)
        .output()
        .map_err(|error| format!("run {arguments:?}: {error}"))
}

fn stdout_of(output: &Output) -> String {
    String::from_utf8_lossy(&output.stdout)
        .trim_end()
        .to_string()
}

/// One raw HTTP request; returns status, the head and the body.
fn http(
    port: u16,
    method: &str,
    target: &str,
    headers: &[(&str, &str)],
    body: &str,
) -> Result<(u16, String, String), String> {
    let mut stream =
        TcpStream::connect(("127.0.0.1", port)).map_err(|error| format!("connect: {error}"))?;
    stream
        .set_read_timeout(Some(WAIT))
        .map_err(|error| error.to_string())?;
    let mut request = format!("{method} {target} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n");
    for (name, value) in headers {
        request.push_str(&format!("{name}: {value}\r\n"));
    }
    if method == "POST" {
        request.push_str(&format!("Content-Length: {}\r\n", body.len()));
    }
    request.push_str("\r\n");
    request.push_str(body);
    stream
        .write_all(request.as_bytes())
        .map_err(|error| format!("write: {error}"))?;
    let mut response = String::new();
    stream
        .read_to_string(&mut response)
        .map_err(|error| format!("read: {error}"))?;
    let (head, body) = response
        .split_once("\r\n\r\n")
        .ok_or_else(|| format!("no head in {response:?}"))?;
    let status = head
        .split(' ')
        .nth(1)
        .and_then(|status| status.parse().ok())
        .ok_or_else(|| format!("no status in {head:?}"))?;
    Ok((status, head.to_string(), body.to_string()))
}

fn expect_eq<T: PartialEq + std::fmt::Debug>(actual: T, expected: T, what: &str) -> TestResult {
    if actual == expected {
        Ok(())
    } else {
        Err(format!("{what}: expected {expected:?}, got {actual:?}"))
    }
}

fn expect(condition: bool, what: &str) -> TestResult {
    if condition {
        Ok(())
    } else {
        Err(what.to_string())
    }
}

/// Polls until `check` passes or [`WAIT`] runs out.
fn eventually(what: &str, mut check: impl FnMut() -> Result<bool, String>) -> TestResult {
    let deadline = Instant::now() + WAIT;
    while Instant::now() < deadline {
        if check()? {
            return Ok(());
        }
        thread::sleep(Duration::from_millis(50));
    }
    Err(format!("timed out waiting for {what}"))
}

#[test]
fn serve_prints_url_with_token_and_route() -> TestResult {
    let server = Server::start()?;
    let expected = format!(
        "{{\"url\":\"http://127.0.0.1:{}/?t={}#panel\",\"port\":{},",
        server.port, server.token, server.port
    );
    expect(
        server.first_line.starts_with(&expected),
        &format!("first line {:?}", server.first_line),
    )?;
    expect_eq(server.token.len(), 32, "token length")?;
    expect(
        server.token.bytes().all(|byte| byte.is_ascii_hexdigit()),
        "token is hex",
    )
}

#[test]
fn say_events_come_back_through_events() -> TestResult {
    let server = Server::start()?;
    let token = [("X-Control-Panel-Token", server.token.as_str())];
    expect_eq(
        stdout_of(&server.cli(&["say", r#"{"type":"log","text":"one"}"#])?),
        r#"{"ok":true,"seq":0}"#.to_string(),
        "first say",
    )?;
    expect_eq(
        stdout_of(&server.cli(&["say", r#"{"type":"log","text":"two"}"#])?),
        r#"{"ok":true,"seq":1}"#.to_string(),
        "second say",
    )?;
    let (status, _, body) = server.get("/events?after=0", &token)?;
    expect_eq(status, 200, "events status")?;
    expect_eq(
        body,
        r#"{"events":[{"type":"log","text":"one"},{"type":"log","text":"two"}],"next":2}"#
            .to_string(),
        "all events",
    )?;
    let (_, _, body) = server.get("/events?after=1", &token)?;
    expect_eq(
        body,
        r#"{"events":[{"type":"log","text":"two"}],"next":2}"#.to_string(),
        "events after 1",
    )?;
    let (_, _, body) = server.get("/events?after=9", &token)?;
    expect_eq(
        body,
        r#"{"events":[],"next":2}"#.to_string(),
        "events past the end",
    )
}

#[test]
fn say_refuses_bad_events() -> TestResult {
    let server = Server::start()?;
    for bad in ["{\"a\":\n1}", "not json", "{\"a\":1},{\"b\":2}"] {
        let output = server.cli(&["say", bad])?;
        expect_eq(output.status.code(), Some(2), &format!("exit for {bad:?}"))?;
        expect(
            stdout_of(&output).starts_with(r#"{"error":"bad_event""#),
            &format!("error for {bad:?}"),
        )?;
    }
    let (_, _, body) = server.get("/events", &[("X-Control-Panel-Token", &server.token)])?;
    expect_eq(
        body,
        r#"{"events":[],"next":0}"#.to_string(),
        "log unchanged",
    )
}

#[test]
fn answer_unblocks_ask() -> TestResult {
    let server = Server::start()?;
    let token = [("X-Control-Panel-Token", server.token.as_str())];
    let question = r#"{"type":"question","id":"q1","prompt":"Go?","kind":"confirm"}"#;
    let mut ask = Command::new(BINARY)
        .args([
            "--state",
            &path_text(&server.state.0),
            "ask",
            "q1",
            question,
            "--timeout",
            "20",
        ])
        .stdout(Stdio::piped())
        .spawn()
        .map_err(|error| format!("spawn ask: {error}"))?;
    let waited = eventually("the question event", || {
        Ok(server
            .get("/events", &token)?
            .2
            .contains("\"id\":\"q1\",\"prompt\""))
    });
    let answer = r#"{"type":"answer","id":"q1","value":"yes","note":"go"}"#;
    let posted = waited.and_then(|()| server.post("/answer?id=q1", &token, answer));
    let output = match posted {
        Ok(_) => ask
            .wait_with_output()
            .map_err(|error| format!("wait for ask: {error}"))?,
        Err(error) => {
            let cleanup = ask.kill().and_then(|()| ask.wait().map(drop));
            return Err(format!("{error} (stopping ask: {cleanup:?})"));
        }
    };
    expect_eq(output.status.code(), Some(0), "ask exit")?;
    expect_eq(stdout_of(&output), answer.to_string(), "ask output")?;
    expect(
        !server.state.0.join("answers/q1.json").exists(),
        "answer file removed",
    )?;
    let (_, _, body) = server.get("/events", &token)?;
    expect_eq(
        body,
        format!("{{\"events\":[{question},{answer}],\"next\":2}}"),
        "events hold question and answer",
    )
}

#[test]
fn ask_refuses_a_question_without_its_id() -> TestResult {
    let server = Server::start()?;
    let output = server.cli(&["ask", "q1", r#"{"type":"question","id":"q2"}"#])?;
    expect_eq(output.status.code(), Some(2), "exit")?;
    let output = server.cli(&["ask", "../q1", r#"{"type":"question","id":"../q1"}"#])?;
    expect_eq(output.status.code(), Some(2), "exit for a bad id")?;
    let (_, _, body) = server.get("/events", &[("X-Control-Panel-Token", &server.token)])?;
    expect_eq(
        body,
        r#"{"events":[],"next":0}"#.to_string(),
        "log unchanged",
    )
}

#[test]
fn ask_and_inbox_time_out() -> TestResult {
    let server = Server::start()?;
    let output = server.cli(&["inbox", "--timeout", "0"])?;
    expect_eq(output.status.code(), Some(3), "inbox exit")?;
    expect_eq(
        stdout_of(&output),
        r#"{"error":"timeout","seconds":0}"#.to_string(),
        "inbox output",
    )?;
    let output = server.cli(&[
        "ask",
        "q1",
        r#"{"type":"question","id":"q1"}"#,
        "--timeout",
        "1",
    ])?;
    expect_eq(output.status.code(), Some(3), "ask exit")?;
    expect_eq(
        stdout_of(&output),
        r#"{"error":"timeout","seconds":1}"#.to_string(),
        "ask output",
    )
}

#[test]
fn instruction_is_returned_by_inbox_oldest_first() -> TestResult {
    let server = Server::start()?;
    let token = [("X-Control-Panel-Token", server.token.as_str())];
    let first = r#"{"type":"instruction","area":"skills","text":"prune","keep":[],"run":true}"#;
    let second = r#"{"type":"instruction","area":"rules","text":"recopy","keep":[],"run":true}"#;
    let (status, _, body) = server.post("/instruction", &token, first)?;
    expect_eq(
        (status, body),
        (200, r#"{"ok":true,"seq":0}"#.to_string()),
        "first post",
    )?;
    server.post("/instruction", &token, second)?;
    let output = server.cli(&["inbox", "--timeout", "5"])?;
    expect_eq(stdout_of(&output), first.to_string(), "first inbox")?;
    let output = server.cli(&["inbox", "--timeout", "5"])?;
    expect_eq(stdout_of(&output), second.to_string(), "second inbox")?;
    let done = fs::read_dir(server.state.0.join("inbox/done"))
        .map_err(|error| error.to_string())?
        .count();
    expect_eq(done, 2, "both moved to inbox/done")?;
    let (_, _, body) = server.get("/events", &token)?;
    expect_eq(
        body,
        format!("{{\"events\":[{first},{second}],\"next\":2}}"),
        "events hold both",
    )
}

#[test]
fn wrong_token_or_foreign_origin_is_403() -> TestResult {
    let server = Server::start()?;
    let good = server.token.as_str();
    let wrong = "00000000000000000000000000000000";
    let instruction = r#"{"type":"instruction","area":"rules","text":"x"}"#;
    let cases: [Case; 6] = [
        ("GET", "/events", vec![]),
        ("GET", "/events", vec![("X-Control-Panel-Token", wrong)]),
        (
            "GET",
            "/events",
            vec![
                ("X-Control-Panel-Token", good),
                ("Origin", "http://evil.example"),
            ],
        ),
        (
            "POST",
            "/instruction",
            vec![("X-Control-Panel-Token", wrong)],
        ),
        (
            "POST",
            "/answer?id=q1",
            vec![
                ("X-Control-Panel-Token", good),
                ("Origin", "http://127.0.0.1:1"),
            ],
        ),
        ("GET", "/?t=00000000000000000000000000000000", vec![]),
    ];
    for (method, target, headers) in &cases {
        let (status, head, body) = http(server.port, method, target, headers, instruction)?;
        expect_eq(status, 403, &format!("{method} {target} {headers:?}"))?;
        expect_eq(
            body,
            r#"{"error":"forbidden","message":"request refused"}"#.to_string(),
            "403 body",
        )?;
        expect(
            !head.to_ascii_lowercase().contains("access-control"),
            "no CORS headers",
        )?;
    }
    expect_eq(
        fs::read_dir(server.state.0.join("inbox"))
            .map_err(|error| error.to_string())?
            .count(),
        1,
        "inbox holds only done/",
    )?;
    let own_origin = format!("http://127.0.0.1:{}", server.port);
    let (status, _, _) = server.get(
        "/events",
        &[("X-Control-Panel-Token", good), ("Origin", &own_origin)],
    )?;
    expect_eq(status, 200, "own origin passes")
}

#[test]
fn static_files_and_index() -> TestResult {
    let server = Server::start()?;
    let (status, head, body) = server.get(&format!("/?t={}", server.token), &[])?;
    expect_eq((status, body.as_str()), (200, INDEX_HTML), "index")?;
    expect(
        head.contains("Content-Type: text/html; charset=utf-8"),
        "index content type",
    )?;
    expect(
        head.contains("Referrer-Policy: no-referrer"),
        "no referrer, so the token in the URL can't leak",
    )?;
    let (status, head, _) = server.get("/panel.js", &[])?;
    expect_eq(status, 200, "static asset needs no token")?;
    expect(
        head.contains("Content-Type: text/javascript; charset=utf-8"),
        "js content type",
    )?;
    expect_eq(server.get("/missing.js", &[])?.0, 404, "missing file")
}

#[test]
fn path_traversal_is_refused() -> TestResult {
    let server = Server::start()?;
    let outside = TempFolder::new("outside")?;
    fs::write(outside.0.join("secret.txt"), "secret").map_err(|error| error.to_string())?;
    symlink(outside.0.join("secret.txt"), server.web.0.join("link.txt"))
        .map_err(|error| error.to_string())?;
    for target in [
        "/../etc/passwd",
        "/%2e%2e/etc/passwd",
        "//etc/passwd",
        "/.hidden",
        "/a/../../etc/passwd",
    ] {
        let (status, _, body) = server.get(target, &[])?;
        expect(
            status == 404 || status == 403,
            &format!("{target} got {status}"),
        )?;
        expect(!body.contains("root:"), "no passwd content")?;
    }
    let (status, _, body) = server.get("/link.txt", &[])?;
    expect_eq(status, 403, "symlink out of the web folder")?;
    expect(!body.contains("secret"), "no secret content")
}

#[test]
fn bad_bodies_are_refused() -> TestResult {
    let server = Server::start()?;
    let token = [("X-Control-Panel-Token", server.token.as_str())];
    let (status, _, _) = server.post(
        "/instruction",
        &token,
        "{\"a\":1},{\"type\":\"instruction\"}",
    )?;
    expect_eq(status, 400, "two objects")?;
    let (status, _, _) = server.post("/instruction", &token, "{\"a\":\n1}")?;
    expect_eq(status, 400, "two lines")?;
    let big = format!("{{\"a\":\"{}\"}}", "x".repeat(64 * 1024));
    let (status, _, _) = server.post("/instruction", &token, &big)?;
    expect_eq(status, 413, "over 64 KB")?;
    let (_, _, body) = server.get("/events", &token)?;
    expect_eq(
        body,
        r#"{"events":[],"next":0}"#.to_string(),
        "log unchanged",
    )
}

#[test]
fn second_serve_is_refused_and_stop_stops() -> TestResult {
    let mut server = Server::start()?;
    let web = path_text(&server.web.0);
    let output = server.cli(&["serve", "--no-browser", "--web", &web])?;
    expect_eq(output.status.code(), Some(1), "second serve exit")?;
    expect(
        stdout_of(&output).starts_with(r#"{"error":"already_running""#),
        "second serve error",
    )?;
    let status = stdout_of(&server.cli(&["status"])?);
    expect_eq(
        status,
        format!(
            "{{\"running\":true,\"url\":\"http://127.0.0.1:{}/?t={}#panel\"}}",
            server.port, server.token
        ),
        "status",
    )?;
    expect_eq(
        stdout_of(&server.cli(&["stop"])?),
        r#"{"stopped":true}"#.to_string(),
        "stop",
    )?;
    server.child.wait().map_err(|error| error.to_string())?;
    expect_eq(
        stdout_of(&server.cli(&["status"])?),
        r#"{"running":false,"url":null}"#.to_string(),
        "status after stop",
    )?;
    let output = server.cli(&["stop"])?;
    expect_eq(
        (
            output.status.code(),
            stdout_of(&output).starts_with(r#"{"error":"not_running""#),
        ),
        (Some(1), true),
        "stop again",
    )
}

#[test]
fn bad_arguments_exit_2() -> TestResult {
    let state = TempFolder::new("args")?;
    for arguments in [
        vec![],
        vec!["nope"],
        vec!["say"],
        vec!["status", "--port", "1"],
        vec!["serve", "--route", "elsewhere"],
    ] {
        let output = cli(&state.0, &arguments)?;
        expect_eq(output.status.code(), Some(2), &format!("{arguments:?}"))?;
        expect(
            stdout_of(&output).starts_with(r#"{"error":"usage""#),
            &format!("usage error for {arguments:?}"),
        )?;
    }
    Ok(())
}

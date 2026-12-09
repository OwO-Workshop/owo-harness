//! End-to-end CLI tests for `control-panel` after retiring the standalone 127.0.0.1 HTTP server.

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

type TestResult = Result<(), String>;

const BINARY: &str = env!("CARGO_BIN_EXE_control-panel");

static NEXT_FOLDER: AtomicUsize = AtomicUsize::new(0);

struct TempFolder(PathBuf);

impl TempFolder {
    fn new(label: &str) -> Result<TempFolder, String> {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|error| error.to_string())?
            .as_nanos();
        let number = NEXT_FOLDER.fetch_add(1, Ordering::SeqCst);
        let path = std::env::temp_dir().join(format!(
            "cp-cli-{}-{nanos}-{number}-{label}",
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

fn run_cli(state: &Path, args: &[&str]) -> Result<Output, String> {
    let state_text = state
        .to_str()
        .ok_or_else(|| "state path is not UTF-8".to_string())?;
    Command::new(BINARY)
        .arg("--state")
        .arg(state_text)
        .args(args)
        .output()
        .map_err(|error| format!("run control-panel: {error}"))
}

fn stdout_text(output: &Output) -> String {
    String::from_utf8_lossy(&output.stdout).trim().to_string()
}

#[test]
fn serve_refuses_standalone_http_server_when_no_browser_or_no_host() -> TestResult {
    let state = TempFolder::new("retired")?;
    let out = run_cli(&state.0, &["serve", "--no-browser"])?;
    assert_eq!(out.status.code(), Some(1));
    let line = stdout_text(&out);
    assert!(line.contains("\"error\":\"retired\""), "got: {line}");
    assert!(line.contains("owo ui harness"), "got: {line}");
    Ok(())
}

#[test]
fn serve_delegates_to_master_owo_ui_without_binding_http() -> TestResult {
    let seq = NEXT_FOLDER.fetch_add(1, Ordering::SeqCst);
    let short_dir = std::env::temp_dir().join(format!("c{:02x}{seq}", std::process::id() % 256));
    fs::create_dir_all(&short_dir).map_err(|e| e.to_string())?;
    let dir = TempFolder(short_dir);
    let sock_dir = dir.0.join("s");
    fs::create_dir_all(&sock_dir).map_err(|e| e.to_string())?;
    fs::set_permissions(&sock_dir, fs::Permissions::from_mode(0o700))
        .map_err(|e| e.to_string())?;
    let sock_path = sock_dir.join("owod.sock");
    let _listener = UnixListener::bind(&sock_path).map_err(|e| e.to_string())?;
    fs::set_permissions(&sock_path, fs::Permissions::from_mode(0o600))
        .map_err(|e| e.to_string())?;

    let fake_owo = dir.0.join("owo");
    let log_file = dir.0.join("owo.log");
    fs::write(
        &fake_owo,
        format!("#!/bin/sh\necho \"$*\" > \"{}\"\nexit 0\n", log_file.display()),
    )
    .map_err(|e| e.to_string())?;
    fs::set_permissions(&fake_owo, fs::Permissions::from_mode(0o755))
        .map_err(|e| e.to_string())?;

    let out = Command::new(BINARY)
        .args(["serve", "--route", "doctor"])
        .env("OWO_CTL_SOCK", &sock_path)
        .env("OWO_BIN", &fake_owo)
        .output()
        .map_err(|e| e.to_string())?;
    assert_eq!(out.status.code(), Some(0), "stdout: {}", stdout_text(&out));
    let line = stdout_text(&out);
    assert!(line.contains("\"delegated\":true"), "got: {line}");
    assert!(line.contains("\"host\":\"owo-ui\""), "got: {line}");
    assert!(line.contains("\"route\":\"doctor\""), "got: {line}");
    let logged = fs::read_to_string(&log_file).map_err(|e| e.to_string())?;
    assert_eq!(logged.trim(), "ui harness --detach");
    Ok(())
}

#[test]
fn status_say_and_inbox_work_without_standalone_server() -> TestResult {
    let state = TempFolder::new("cli")?;
    let st = run_cli(&state.0, &["status"])?;
    assert_eq!(st.status.code(), Some(0));
    assert_eq!(stdout_text(&st), r#"{"running":false,"url":null}"#);

    let say = run_cli(&state.0, &["say", r#"{"type":"log","text":"hello"}"#])?;
    assert_eq!(say.status.code(), Some(0));
    assert_eq!(stdout_text(&say), r#"{"ok":true,"seq":0}"#);

    let inbox_dir = state.0.join("inbox");
    fs::create_dir_all(&inbox_dir).map_err(|e| e.to_string())?;
    fs::write(
        inbox_dir.join("0001.json"),
        r#"{"type":"instruction","area":"skills","text":"sync","keep":[],"run":true}"#,
    )
    .map_err(|e| e.to_string())?;
    let inbox = run_cli(&state.0, &["inbox", "--timeout", "1"])?;
    assert_eq!(inbox.status.code(), Some(0));
    assert!(stdout_text(&inbox).contains("\"area\":\"skills\""));

    let stop = run_cli(&state.0, &["stop"])?;
    assert_eq!(stop.status.code(), Some(1));
    assert!(stdout_text(&stop).contains("\"error\":\"not_running\""));
    Ok(())
}

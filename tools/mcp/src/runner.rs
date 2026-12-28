//! Injectable subprocess and clock seams for harness dispatch and snapshot collection.

use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::error::HarnessError;
use crate::security::MAX_DOC_BYTES;

/// Default timeout for ordinary harness helper commands.
pub const COMMAND_TIMEOUT: Duration = Duration::from_secs(30);

/// Timeout for `owo-monitor --snapshot` (covers the 2 s `du` budget plus sampling).
pub const MONITOR_SNAPSHOT_TIMEOUT: Duration = Duration::from_secs(5);

/// Snapshot older than this is stale (`3` × the default 15 s publish interval).
pub const MONITOR_SNAPSHOT_STALE_SECS: u64 = 45;

/// One subprocess invocation.
#[derive(Debug, Clone)]
pub struct CommandRequest {
    pub program: PathBuf,
    pub args: Vec<String>,
    pub owo_home: PathBuf,
    pub config_dir: PathBuf,
    pub timeout: Duration,
    pub max_output_bytes: usize,
}

/// Bounded subprocess result.
#[derive(Debug, Clone)]
pub struct CommandOutput {
    pub ok: bool,
    pub exit_code: Option<i32>,
    pub stdout: String,
    pub stderr: String,
}

/// Narrow port over process execution.
pub trait CommandRunner: Send + Sync {
    fn run(&self, req: &CommandRequest) -> Result<CommandOutput, HarnessError>;
}

/// Clock seam for snapshot freshness and approval expiry.
pub trait Clock: Send + Sync {
    fn now_epoch_secs(&self) -> u64;
}

/// Wall-clock implementation.
#[derive(Debug, Default, Clone, Copy)]
pub struct SystemClock;

impl Clock for SystemClock {
    fn now_epoch_secs(&self) -> u64 {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0)
    }
}

/// Controllable clock for Layer 3 simulation.
#[derive(Debug)]
pub struct FakeClock {
    now_epoch_secs: Mutex<u64>,
}

impl FakeClock {
    #[must_use]
    pub fn new(now_epoch_secs: u64) -> Self {
        Self {
            now_epoch_secs: Mutex::new(now_epoch_secs),
        }
    }

    pub fn set(&self, now_epoch_secs: u64) {
        if let Ok(mut guard) = self.now_epoch_secs.lock() {
            *guard = now_epoch_secs;
        }
    }
}

impl Clock for FakeClock {
    fn now_epoch_secs(&self) -> u64 {
        self.now_epoch_secs.lock().map(|g| *g).unwrap_or(0)
    }
}

/// OS runner with explicit timeouts and output caps.
#[derive(Debug, Default, Clone, Copy)]
pub struct OsCommandRunner;

impl CommandRunner for OsCommandRunner {
    fn run(&self, req: &CommandRequest) -> Result<CommandOutput, HarnessError> {
        let mut child = Command::new(&req.program)
            .args(&req.args)
            .env("OWO_HOME", &req.owo_home)
            .env("OWO_CONFIG_DIR", &req.config_dir)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|e| {
                HarnessError::unavailable(format!(
                    "failed to execute '{}': {e}",
                    req.program.display()
                ))
            })?;

        let cap = req.max_output_bytes.min(MAX_DOC_BYTES);
        let stdout_reader = child.stdout.take().map(|pipe| {
            std::thread::spawn(move || read_capped(pipe, cap))
        });
        let stderr_reader = child.stderr.take().map(|pipe| {
            std::thread::spawn(move || read_capped(pipe, cap))
        });

        let started = Instant::now();
        loop {
            match child.try_wait() {
                Ok(Some(status)) => {
                    let stdout = join_reader(stdout_reader);
                    let stderr = join_reader(stderr_reader);
                    return Ok(CommandOutput {
                        ok: status.success(),
                        exit_code: status.code(),
                        stdout: String::from_utf8_lossy(&stdout).into_owned(),
                        stderr: String::from_utf8_lossy(&stderr).into_owned(),
                    });
                }
                Ok(None) => {
                    if started.elapsed() >= req.timeout {
                        let _ = child.kill();
                        let _ = child.wait();
                        let _ = join_reader(stdout_reader);
                        let _ = join_reader(stderr_reader);
                        return Err(HarnessError::timeout(format!(
                            "command '{}' timed out after {} ms",
                            req.program.display(),
                            req.timeout.as_millis()
                        )));
                    }
                    std::thread::sleep(Duration::from_millis(10));
                }
                Err(e) => {
                    let _ = child.kill();
                    let _ = child.wait();
                    let _ = join_reader(stdout_reader);
                    let _ = join_reader(stderr_reader);
                    return Err(HarnessError::unavailable(format!(
                        "failed to wait for '{}': {e}",
                        req.program.display()
                    )));
                }
            }
        }
    }
}

fn read_capped(mut reader: impl Read, cap: usize) -> Vec<u8> {
    let mut kept = Vec::new();
    let mut buf = [0_u8; 8192];
    loop {
        match reader.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                if kept.len() < cap {
                    let take = n.min(cap - kept.len());
                    kept.extend_from_slice(&buf[..take]);
                }
            }
            Err(_) => break,
        }
    }
    kept
}

fn join_reader(handle: Option<std::thread::JoinHandle<Vec<u8>>>) -> Vec<u8> {
    handle.and_then(|h| h.join().ok()).unwrap_or_default()
}

/// In-memory runner for unit and Layer 3 tests.
#[derive(Default)]
pub struct FakeCommandRunner {
    handlers: Mutex<Vec<FakeHandler>>,
}

type FakeHandler = Box<dyn Fn(&CommandRequest) -> Result<CommandOutput, HarnessError> + Send + Sync>;

impl FakeCommandRunner {
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    pub fn push<F>(&self, handler: F)
    where
        F: Fn(&CommandRequest) -> Result<CommandOutput, HarnessError> + Send + Sync + 'static,
    {
        if let Ok(mut handlers) = self.handlers.lock() {
            handlers.push(Box::new(handler));
        }
    }
}

impl CommandRunner for FakeCommandRunner {
    fn run(&self, req: &CommandRequest) -> Result<CommandOutput, HarnessError> {
        let handlers = self
            .handlers
            .lock()
            .map_err(|_| HarnessError::internal("fake runner lock poisoned"))?;
        for handler in handlers.iter() {
            match handler(req) {
                Ok(output) => return Ok(output),
                Err(HarnessError::MethodNotFound { .. }) => continue,
                Err(err) => return Err(err),
            }
        }
        Err(HarnessError::unavailable(format!(
            "no fake handler for '{}'",
            req.program.display()
        )))
    }
}

/// Cached monitor snapshot plus source-health metadata.
#[derive(Debug, Clone)]
pub struct MonitorSnapshotRecord {
    pub snapshot: serde_json::Value,
    pub source_ok: bool,
    pub collected_at_epoch: u64,
    pub last_error: Option<String>,
    pub fallback_reason: Option<String>,
}

impl MonitorSnapshotRecord {
    #[must_use]
    pub fn is_stale(&self, now_epoch: u64) -> bool {
        now_epoch.saturating_sub(self.collected_at_epoch) > MONITOR_SNAPSHOT_STALE_SECS
    }

    #[must_use]
    pub fn source_failed_or_stale(&self, now_epoch: u64) -> bool {
        !self.source_ok || self.is_stale(now_epoch)
    }
}

/// Builds a [`CommandRequest`] for a helper binary.
#[must_use]
pub fn command_request(
    program: &Path,
    args: &[String],
    owo_home: &Path,
    config_dir: &Path,
    timeout: Duration,
) -> CommandRequest {
    CommandRequest {
        program: program.to_path_buf(),
        args: args.to_vec(),
        owo_home: owo_home.to_path_buf(),
        config_dir: config_dir.to_path_buf(),
        timeout,
        max_output_bytes: MAX_DOC_BYTES,
    }
}

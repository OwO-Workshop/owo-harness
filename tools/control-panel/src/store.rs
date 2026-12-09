//! The state folder: the event log, answer files, the inbox and legacy server status/stop records.

use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

/// Only this user reads the state folder.
const PRIVATE_DIR_MODE: u32 = 0o700;
const PRIVATE_FILE_MODE: u32 = 0o600;

pub struct State {
    root: PathBuf,
}

/// Legacy server record read by `status` and `stop`.
pub struct ServerRecord {
    pub pid: u32,
    pub url: String,
}

impl State {
    pub fn new(root: PathBuf) -> State {
        State { root }
    }

    fn events(&self) -> PathBuf {
        self.root.join("events.jsonl")
    }

    fn answers(&self) -> PathBuf {
        self.root.join("answers")
    }

    pub fn answer(&self, id: &str) -> PathBuf {
        self.answers().join(format!("{id}.json"))
    }

    pub fn inbox(&self) -> PathBuf {
        self.root.join("inbox")
    }

    pub fn inbox_done(&self) -> PathBuf {
        self.inbox().join("done")
    }

    fn server_json(&self) -> PathBuf {
        self.root.join("server.json")
    }

    fn server_lock(&self) -> PathBuf {
        self.root.join("server.lock")
    }

    pub fn create_root(&self) -> io::Result<()> {
        make_private_dir(&self.root)
    }

    /// Appends one checked event line and returns its zero-based index (`seq`).
    pub fn append_event(&self, line: &str) -> io::Result<usize> {
        self.create_root()?;
        let mut file = open_private(
            &self.events(),
            OpenOptions::new().read(true).append(true).create(true),
        )?;
        file.lock()?;
        let mut existing = Vec::new();
        // shortcut: counts every line on each append, upgrade to a sidecar counter if logs reach millions of lines.
        file.read_to_end(&mut existing)?;
        let seq = existing.iter().filter(|&&byte| byte == b'\n').count();
        file.write_all(format!("{line}\n").as_bytes())?;
        Ok(seq)
    }

    /// Whether a legacy server holds the lock. The OS drops the lock when its process dies.
    pub fn server_running(&self) -> io::Result<bool> {
        let file = match File::open(self.server_lock()) {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(false),
            Err(error) => return Err(error),
        };
        match file.try_lock_shared() {
            Ok(()) => Ok(false),
            Err(fs::TryLockError::WouldBlock) => Ok(true),
            Err(fs::TryLockError::Error(error)) => Err(error),
        }
    }

    pub fn read_server_record(&self) -> io::Result<ServerRecord> {
        let text = fs::read_to_string(self.server_json())?;
        let field = |name: &str| {
            flat_field(&text, name).ok_or_else(|| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("server.json has no {name}"),
                )
            })
        };
        let pid = field("pid")?
            .parse::<u32>()
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "server.json pid is invalid"))?;
        Ok(ServerRecord {
            pid,
            url: field("url")?.to_string(),
        })
    }

    pub fn remove_server_record(&self) -> io::Result<()> {
        remove_file_if_present(&self.server_json())
    }
}

pub fn remove_file_if_present(path: &Path) -> io::Result<()> {
    match fs::remove_file(path) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
        _ => Ok(()),
    }
}

fn make_private_dir(path: &Path) -> io::Result<()> {
    DirBuilder::new()
        .recursive(true)
        .mode(PRIVATE_DIR_MODE)
        .create(path)
}

fn open_private(path: &Path, options: &mut OpenOptions) -> io::Result<File> {
    options.mode(PRIVATE_FILE_MODE).open(path)
}

/// Reads one field of the flat JSON `server.json` format: a number or an escape-free string.
fn flat_field<'a>(text: &'a str, name: &str) -> Option<&'a str> {
    let rest = text.split_once(&format!("\"{name}\":"))?.1;
    match rest.strip_prefix('"') {
        Some(quoted) => quoted.split_once('"').map(|(value, _)| value),
        None => rest.split([',', '}']).next(),
    }
}

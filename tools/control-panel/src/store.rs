//! The state folder: the event log, answer files, the inbox and the running server's record.
//! The CLI and the server both go through these functions, so every write locks and lands the same way.

use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

/// Only this user reads the state folder: `server.json` holds the token.
const PRIVATE_DIR_MODE: u32 = 0o700;
const PRIVATE_FILE_MODE: u32 = 0o600;

pub struct State {
    root: PathBuf,
}

/// What `serve` records about itself, for `status`, `stop` and tests.
pub struct ServerRecord {
    pub pid: u32,
    pub port: u16,
    pub token: String,
    pub url: String,
}

impl State {
    pub fn new(root: PathBuf) -> State {
        State { root }
    }

    pub fn root(&self) -> &Path {
        &self.root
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

    /// Empties the event log, answers and inbox, for a fresh `serve`.
    pub fn reset(&self) -> io::Result<()> {
        for folder in [self.answers(), self.inbox()] {
            remove_dir_if_present(&folder)?;
        }
        make_private_dir(&self.answers())?;
        make_private_dir(&self.inbox_done())?;
        open_private(
            &self.events(),
            OpenOptions::new().write(true).create(true).truncate(true),
        )
        .map(drop)
    }

    /// Appends one checked event line and returns its index, the `seq` that `/events?after=` counts in.
    /// The exclusive lock keeps a `say` and the server from interleaving or numbering two lines the same.
    pub fn append_event(&self, line: &str) -> io::Result<usize> {
        self.create_root()?;
        let mut file = open_private(
            &self.events(),
            OpenOptions::new().read(true).append(true).create(true),
        )?;
        file.lock()?;
        let mut existing = Vec::new();
        // ponytail: counts every line on each append; keep a count beside the log if logs reach millions of lines.
        file.read_to_end(&mut existing)?;
        let seq = existing.iter().filter(|&&byte| byte == b'\n').count();
        file.write_all(format!("{line}\n").as_bytes())?;
        Ok(seq)
    }

    /// Every complete event line. A missing log is an empty one.
    pub fn read_events(&self) -> io::Result<Vec<String>> {
        let mut file = match File::open(self.events()) {
            Ok(file) => file,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Vec::new()),
            Err(error) => return Err(error),
        };
        file.lock_shared()?;
        let mut text = String::new();
        file.read_to_string(&mut text)?;
        let mut lines: Vec<String> = text.split('\n').map(str::to_string).collect();
        lines.pop();
        Ok(lines)
    }

    /// Takes the lock only a running `serve` holds. `Ok(None)` means another server holds it.
    pub fn try_lock_server(&self) -> io::Result<Option<File>> {
        let file = open_private(
            &self.server_lock(),
            OpenOptions::new().write(true).create(true).truncate(false),
        )?;
        match file.try_lock() {
            Ok(()) => Ok(Some(file)),
            Err(fs::TryLockError::WouldBlock) => Ok(None),
            Err(fs::TryLockError::Error(error)) => Err(error),
        }
    }

    /// Whether a server holds the lock. The OS drops the lock when its process dies, so a crash never leaves it stuck.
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

    pub fn write_server_record(&self, record: &ServerRecord) -> io::Result<()> {
        let text = format!(
            "{{\"pid\":{},\"port\":{},\"token\":\"{}\",\"url\":\"{}\"}}\n",
            record.pid, record.port, record.token, record.url
        );
        write_atomically(&self.server_json(), text.as_bytes())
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
        let number = |name: &str| -> io::Result<u64> {
            field(name)?.parse().map_err(|_| {
                io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("server.json {name} is not a number"),
                )
            })
        };
        let port = u16::try_from(number("port")?).map_err(|_| {
            io::Error::new(
                io::ErrorKind::InvalidData,
                "server.json port is out of range",
            )
        })?;
        let pid = u32::try_from(number("pid")?).map_err(|_| {
            io::Error::new(
                io::ErrorKind::InvalidData,
                "server.json pid is out of range",
            )
        })?;
        Ok(ServerRecord {
            pid,
            port,
            token: field("token")?.to_string(),
            url: field("url")?.to_string(),
        })
    }

    pub fn remove_server_record(&self) -> io::Result<()> {
        remove_file_if_present(&self.server_json())
    }
}

/// Writes through a dot-named temp file and a rename, so a reader polling for `path` never sees half a file.
pub fn write_atomically(path: &Path, contents: &[u8]) -> io::Result<()> {
    let name = path
        .file_name()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "path has no file name"))?;
    let temp = path.with_file_name(format!(".{}.tmp", name.to_string_lossy()));
    let mut file = open_private(
        &temp,
        OpenOptions::new().write(true).create(true).truncate(true),
    )?;
    file.write_all(contents)?;
    file.sync_all()?;
    fs::rename(&temp, path)
}

pub fn remove_file_if_present(path: &Path) -> io::Result<()> {
    match fs::remove_file(path) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
        _ => Ok(()),
    }
}

fn remove_dir_if_present(path: &Path) -> io::Result<()> {
    match fs::remove_dir_all(path) {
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

/// Reads one field of the flat JSON `write_server_record` writes: a number or an escape-free string.
fn flat_field<'a>(text: &'a str, name: &str) -> Option<&'a str> {
    let rest = text.split_once(&format!("\"{name}\":"))?.1;
    match rest.strip_prefix('"') {
        Some(quoted) => quoted.split_once('"').map(|(value, _)| value),
        None => rest.split([',', '}']).next(),
    }
}

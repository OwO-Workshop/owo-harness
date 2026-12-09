//! The state folder: the event log, answer files, and the inbox.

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

//! Pure-Rust streaming JSONL session transcript scanner for `owo-monitor`.
//! Replaces the Phase 1 `python3 -c` subprocess with bounded, symlink-refusing Rust I/O.

use std::fs::{self, File, OpenOptions};
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

/// Maximum age (seconds) for a transcript to be considered an active session (30 minutes).
const MAX_SESSION_AGE_SECS: u64 = 1800;

/// Maximum number of leading lines scanned for the user prompt label and fallback `cwd`.
const HEAD_SCAN_LINES: usize = 40;

/// Maximum bytes buffered for a single JSONL line during head scan (1 MiB).
const MAX_LINE_BYTES: usize = 1024 * 1024;

/// Number of trailing bytes read from each transcript to locate the newest token usage record.
const TAIL_SCAN_BYTES: u64 = 65_536;

/// Maximum Unicode scalar values kept for the one-line session label.
const MAX_LABEL_CHARS: usize = 150;

/// Maximum JSON nesting depth accepted while parsing transcript records (`policies/security.md` §5).
const MAX_JSON_DEPTH: usize = 64;

/// Upper bound on matched files per scan to guard against pathological `**` globs.
const MAX_GLOB_FILES: usize = 4096;

/// Active agent sessions list, sorted freshest first.
pub(crate) type Sessions = Vec<Session>;

/// One active coding-agent session parsed from its JSONL transcript.
#[derive(Debug, PartialEq, Eq)]
pub(crate) struct Session {
    /// Seconds since the transcript file was last modified.
    pub(crate) age: i64,
    /// Input tokens (including cached input tokens) at the newest turn.
    pub(crate) tokens: u64,
    /// Working directory recorded in the transcript.
    pub(crate) cwd: String,
    /// First non-wrapper user prompt, collapsed to one line and capped at 150 chars.
    pub(crate) label: String,
}

/// Scans active JSONL session transcripts matching `glob_pattern` relative to `home`.
pub(crate) fn scan_sessions(glob_pattern: &str, home: &Path) -> Sessions {
    scan_sessions_at(glob_pattern, home, SystemTime::now())
}

/// Scans active JSONL session transcripts using an explicit `now` timestamp (for deterministic tests).
pub(crate) fn scan_sessions_at(glob_pattern: &str, home: &Path, now: SystemTime) -> Sessions {
    let trimmed = glob_pattern.trim();
    if trimmed.is_empty() {
        return Vec::new();
    }
    let resolved_pattern = expand_glob_pattern(trimmed, home);
    let paths = expand_glob(&resolved_pattern, MAX_GLOB_FILES);
    let mut sessions = Vec::new();
    for path in paths {
        if let Some(session) = scan_single_transcript(&path, now) {
            sessions.push(session);
        }
    }
    sessions.sort_by_key(|session| session.age);
    sessions
}

/// Expands leading `~` / `~/` or relative patterns against `home`.
fn expand_glob_pattern(raw: &str, home: &Path) -> String {
    if raw == "~" {
        return home.to_string_lossy().into_owned();
    }
    if let Some(rest) = raw.strip_prefix("~/") {
        return home.join(rest).to_string_lossy().into_owned();
    }
    if Path::new(raw).is_absolute() {
        raw.to_string()
    } else {
        home.join(raw).to_string_lossy().into_owned()
    }
}

/// Expands a POSIX-style glob pattern supporting `*`, `?`, `[...]`, and recursive `**`.
fn expand_glob(pattern: &str, limit: usize) -> Vec<PathBuf> {
    if pattern.is_empty() || limit == 0 {
        return Vec::new();
    }
    let (base, segments) = split_glob_pattern(pattern);
    if segments.is_empty() {
        return if base.exists() { vec![base] } else { Vec::new() };
    }
    let mut out = Vec::new();
    walk_glob(&base, &segments, limit, &mut out);
    out
}

/// Splits `pattern` into its starting directory and remaining slash-separated segments.
fn split_glob_pattern(pattern: &str) -> (PathBuf, Vec<&str>) {
    let is_abs = pattern.starts_with('/');
    let mut base = if is_abs {
        PathBuf::from("/")
    } else {
        PathBuf::from(".")
    };
    let parts: Vec<&str> = pattern.split('/').filter(|part| !part.is_empty()).collect();
    let first_meta = parts
        .iter()
        .position(|part| has_glob_meta(part))
        .unwrap_or(parts.len());
    for part in &parts[..first_meta] {
        base.push(part);
    }
    (base, parts[first_meta..].to_vec())
}

/// Returns `true` when `segment` contains glob metacharacters (`*`, `?`, `[`).
fn has_glob_meta(segment: &str) -> bool {
    segment.contains('*') || segment.contains('?') || segment.contains('[')
}

/// Recursively walks `dir` matching `segments`, skipping symlinked directories to avoid loops.
fn walk_glob(dir: &Path, segments: &[&str], limit: usize, out: &mut Vec<PathBuf>) {
    if out.len() >= limit {
        return;
    }
    let Some((&first, rest)) = segments.split_first() else {
        out.push(dir.to_path_buf());
        return;
    };

    if first == "**" {
        // `**` matches zero segments (stay in `dir`) plus one or more non-hidden subdirectories.
        walk_glob(dir, rest, limit, out);
        let Ok(entries) = fs::read_dir(dir) else {
            return;
        };
        for entry in entries.flatten() {
            if out.len() >= limit {
                return;
            }
            let name = entry.file_name();
            let name_str = name.to_string_lossy();
            if name_str.starts_with('.') {
                continue;
            }
            let Ok(ft) = entry.file_type() else {
                continue;
            };
            if ft.is_dir() && !ft.is_symlink() {
                walk_glob(&entry.path(), segments, limit, out);
            }
        }
        return;
    }

    if !has_glob_meta(first) {
        let next = dir.join(first);
        if rest.is_empty() {
            if fs::symlink_metadata(&next).is_ok() {
                out.push(next);
            }
        } else if next.is_dir() {
            walk_glob(&next, rest, limit, out);
        }
        return;
    }

    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    let match_dot = first.starts_with('.');
    for entry in entries.flatten() {
        if out.len() >= limit {
            return;
        }
        let name = entry.file_name();
        let name_str = name.to_string_lossy();
        if name_str.starts_with('.') && !match_dot {
            continue;
        }
        if !glob_segment_matches(first, &name_str) {
            continue;
        }
        let path = entry.path();
        if rest.is_empty() {
            out.push(path);
        } else if entry
            .file_type()
            .is_ok_and(|ft| ft.is_dir() && !ft.is_symlink())
        {
            walk_glob(&path, rest, limit, out);
        }
    }
}

/// Matches a single path segment against a glob pattern containing `*`, `?`, and `[...]`.
fn glob_segment_matches(pattern: &str, text: &str) -> bool {
    let pat: Vec<char> = pattern.chars().collect();
    let txt: Vec<char> = text.chars().collect();
    glob_match_chars(&pat, &txt)
}

/// Iterative backtracking matcher for `*`, `?`, and `[...]` over Unicode scalar slices.
fn glob_match_chars(pat: &[char], txt: &[char]) -> bool {
    let (mut pi, mut ti) = (0, 0);
    let mut star_pi: Option<usize> = None;
    let mut star_ti: usize = 0;

    while ti < txt.len() {
        if pi < pat.len() {
            match pat[pi] {
                '*' => {
                    star_pi = Some(pi);
                    star_ti = ti;
                    pi += 1;
                    continue;
                }
                '?' => {
                    pi += 1;
                    ti += 1;
                    continue;
                }
                '[' => {
                    if let Some((matched, next_pi)) = match_char_class(&pat[pi + 1..], txt[ti]) {
                        if matched {
                            pi += 1 + next_pi;
                            ti += 1;
                            continue;
                        }
                    } else if pat[pi] == txt[ti] {
                        pi += 1;
                        ti += 1;
                        continue;
                    }
                }
                ch if ch == txt[ti] => {
                    pi += 1;
                    ti += 1;
                    continue;
                }
                _ => {}
            }
        }
        if let Some(sp) = star_pi {
            star_ti += 1;
            ti = star_ti;
            pi = sp + 1;
        } else {
            return false;
        }
    }

    while pi < pat.len() && pat[pi] == '*' {
        pi += 1;
    }
    pi == pat.len()
}

/// Matches a `[...]` character class starting right after `[`.
/// Returns `Some((matched, consumed_chars_including_closing_bracket))` or `None` if unclosed.
fn match_char_class(rest: &[char], target: char) -> Option<(bool, usize)> {
    let mut i = 0;
    let negate = matches!(rest.first(), Some('!' | '^'));
    if negate {
        i += 1;
    }
    let start = i;
    let mut matched = false;
    while i < rest.len() {
        let ch = rest[i];
        if ch == ']' && i > start {
            return Some((if negate { !matched } else { matched }, i + 1));
        }
        if i + 2 < rest.len() && rest[i + 1] == '-' && rest[i + 2] != ']' {
            let lo = ch;
            let hi = rest[i + 2];
            if lo <= target && target <= hi {
                matched = true;
            }
            i += 3;
        } else {
            if ch == target {
                matched = true;
            }
            i += 1;
        }
    }
    None
}

/// Opens `path` as a regular non-symlink file, verifying inode/device parity on Unix.
fn open_regular_nofollow(path: &Path) -> Option<(File, fs::Metadata)> {
    let lstat = fs::symlink_metadata(path).ok()?;
    if lstat.file_type().is_symlink() || !lstat.file_type().is_file() {
        return None;
    }
    let mut opts = OpenOptions::new();
    opts.read(true);
    #[cfg(target_os = "macos")]
    {
        use std::os::unix::fs::OpenOptionsExt;
        // O_NOFOLLOW = 0x0100 on macOS; prevents TOCTOU symlink replacement on open().
        opts.custom_flags(0x0100);
    }
    let file = opts.open(path).ok()?;
    let opened = file.metadata().ok()?;
    if !opened.file_type().is_file() {
        return None;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if lstat.dev() != opened.dev() || lstat.ino() != opened.ino() {
            return None;
        }
    }
    Some((file, opened))
}

/// Scans one JSONL transcript file and returns a [`Session`] if active and non-empty.
fn scan_single_transcript(path: &Path, now: SystemTime) -> Option<Session> {
    let (file, meta) = open_regular_nofollow(path)?;
    let modified = meta.modified().ok()?;
    let age_dur = now.duration_since(modified).unwrap_or(Duration::ZERO);
    if age_dur.as_secs() > MAX_SESSION_AGE_SECS {
        return None;
    }
    let age = i64::try_from(age_dur.as_secs()).unwrap_or(i64::MAX);
    let size = meta.len();

    let mut reader = BufReader::new(file);
    let mut label = String::new();
    let mut fallback_cwd = String::new();
    let mut line_buf = Vec::new();

    for _ in 0..HEAD_SCAN_LINES {
        match read_bounded_line(&mut reader, &mut line_buf, MAX_LINE_BYTES) {
            LineRead::Eof => break,
            LineRead::Oversized => continue,
            LineRead::Line => {}
        }
        let line = String::from_utf8_lossy(&line_buf);
        let Some(JsonValue::Object(record)) = parse_json(&line) else {
            continue;
        };
        if fallback_cwd.is_empty()
            && let Some(cwd) = obj_str(&record, "cwd").filter(|s| !s.is_empty())
        {
            fallback_cwd = cwd.to_string();
        }
        if !label.is_empty() || obj_str(&record, "type") != Some("user") {
            continue;
        }
        let Some(JsonValue::Object(msg)) = obj_get(&record, "message") else {
            continue;
        };
        let text = match obj_get(msg, "content") {
            Some(JsonValue::String(s)) => s.clone(),
            Some(JsonValue::Array(items)) => items
                .iter()
                .filter_map(|item| match item {
                    JsonValue::Object(obj) => obj_str(obj, "text"),
                    _ => None,
                })
                .collect::<Vec<_>>()
                .join(" "),
            _ => String::new(),
        };
        let collapsed = collapse_ws(&text);
        if !collapsed.is_empty() && !collapsed.starts_with('<') {
            label = collapsed.chars().take(MAX_LABEL_CHARS).collect();
        }
    }

    let mut file = reader.into_inner();
    let tail_start = size.saturating_sub(TAIL_SCAN_BYTES);
    file.seek(SeekFrom::Start(tail_start)).ok()?;
    let mut tail_bytes = Vec::new();
    file.take(TAIL_SCAN_BYTES).read_to_end(&mut tail_bytes).ok()?;
    let tail_text = String::from_utf8_lossy(&tail_bytes);
    let mut chunk_lines: Vec<&str> = tail_text.lines().collect();
    if size > TAIL_SCAN_BYTES && !chunk_lines.is_empty() {
        chunk_lines.remove(0);
    }

    let mut ctx: u64 = 0;
    let mut cwd = fallback_cwd;
    let mut found_usage = false;
    for line in chunk_lines.into_iter().rev() {
        let Some(JsonValue::Object(record)) = parse_json(line) else {
            continue;
        };
        let Some(JsonValue::Object(msg)) = obj_get(&record, "message") else {
            continue;
        };
        let Some(JsonValue::Object(usage_root)) = obj_get(msg, "usage") else {
            continue;
        };
        let usage = match obj_get(usage_root, "iterations") {
            Some(JsonValue::Array(iters)) => match iters.last() {
                Some(JsonValue::Object(last_iter)) => last_iter,
                _ => usage_root,
            },
            _ => usage_root,
        };
        ctx = ["input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"]
            .iter()
            .fold(0_u64, |acc, key| {
                acc.saturating_add(nonneg_int(obj_get(usage, key)))
            });
        if let Some(rec_cwd) = obj_str(&record, "cwd").filter(|s| !s.is_empty()) {
            cwd = rec_cwd.to_string();
        }
        found_usage = true;
        break;
    }

    if !found_usage && label.is_empty() {
        return None;
    }

    Some(Session {
        age,
        tokens: ctx,
        cwd: collapse_ws(&cwd),
        label: collapse_ws(&label),
    })
}

/// Outcome of reading a single bounded line from a buffered stream.
enum LineRead {
    Line,
    Oversized,
    Eof,
}

/// Reads one newline-terminated line into `buf`, draining and discarding lines exceeding `max_bytes`.
fn read_bounded_line<R: BufRead>(reader: &mut R, buf: &mut Vec<u8>, max_bytes: usize) -> LineRead {
    buf.clear();
    let mut oversized = false;
    let mut saw_any = false;
    loop {
        let Ok(available) = reader.fill_buf() else {
            return LineRead::Eof;
        };
        if available.is_empty() {
            if !saw_any {
                return LineRead::Eof;
            }
            return if oversized {
                LineRead::Oversized
            } else {
                LineRead::Line
            };
        }
        saw_any = true;
        if let Some(nl) = available.iter().position(|&b| b == b'\n') {
            let chunk = &available[..nl];
            if !oversized {
                if buf.len().saturating_add(chunk.len()) <= max_bytes {
                    buf.extend_from_slice(chunk);
                } else {
                    oversized = true;
                    buf.clear();
                }
            }
            reader.consume(nl + 1);
            return if oversized {
                LineRead::Oversized
            } else {
                LineRead::Line
            };
        }
        let len = available.len();
        if !oversized {
            if buf.len().saturating_add(len) <= max_bytes {
                buf.extend_from_slice(available);
            } else {
                oversized = true;
                buf.clear();
            }
        }
        reader.consume(len);
    }
}

/// Collapses runs of Unicode whitespace into single ASCII spaces and trims ends.
fn collapse_ws(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Minimal depth-bounded JSON AST for transcript parsing without external dependencies.
#[derive(Debug, PartialEq)]
enum JsonValue {
    Null,
    Bool(bool),
    Int(i64),
    Float(f64),
    String(String),
    Array(Vec<JsonValue>),
    Object(Vec<(String, JsonValue)>),
}

/// Looks up a field value in a parsed JSON object (last matching key wins, matching RFC 8259 / Python `json`).
fn obj_get<'a>(obj: &'a [(String, JsonValue)], key: &str) -> Option<&'a JsonValue> {
    obj.iter().rev().find(|(k, _)| k == key).map(|(_, v)| v)
}

/// Looks up a string field in a parsed JSON object.
fn obj_str<'a>(obj: &'a [(String, JsonValue)], key: &str) -> Option<&'a str> {
    match obj_get(obj, key) {
        Some(JsonValue::String(s)) => Some(s.as_str()),
        _ => None,
    }
}

/// Converts a JSON number to a non-negative integer, returning `0` on non-numbers, bools, or negatives.
fn nonneg_int(val: Option<&JsonValue>) -> u64 {
    match val {
        Some(JsonValue::Int(n)) if *n > 0 => *n as u64,
        Some(JsonValue::Float(f)) if f.is_finite() && *f >= 1.0 && *f <= u64::MAX as f64 => {
            *f as u64
        }
        _ => 0,
    }
}

/// Parses one JSON value from `input`, enforcing `MAX_JSON_DEPTH` and rejecting trailing garbage.
fn parse_json(input: &str) -> Option<JsonValue> {
    let bytes = input.as_bytes();
    let mut i = 0;
    let val = parse_json_value(bytes, &mut i, 0)?;
    skip_ws(bytes, &mut i);
    (i == bytes.len()).then_some(val)
}

fn skip_ws(bytes: &[u8], i: &mut usize) {
    while matches!(bytes.get(*i), Some(b' ' | b'\t' | b'\r' | b'\n')) {
        *i += 1;
    }
}

fn parse_json_value(bytes: &[u8], i: &mut usize, depth: usize) -> Option<JsonValue> {
    if depth > MAX_JSON_DEPTH {
        return None;
    }
    skip_ws(bytes, i);
    match *bytes.get(*i)? {
        b'"' => parse_json_string(bytes, i).map(JsonValue::String),
        b'{' => parse_json_object(bytes, i, depth + 1),
        b'[' => parse_json_array(bytes, i, depth + 1),
        b't' => {
            if bytes.get(*i..*i + 4) == Some(b"true") {
                *i += 4;
                Some(JsonValue::Bool(true))
            } else {
                None
            }
        }
        b'f' => {
            if bytes.get(*i..*i + 5) == Some(b"false") {
                *i += 5;
                Some(JsonValue::Bool(false))
            } else {
                None
            }
        }
        b'n' => {
            if bytes.get(*i..*i + 4) == Some(b"null") {
                *i += 4;
                Some(JsonValue::Null)
            } else {
                None
            }
        }
        b'-' | b'0'..=b'9' => parse_json_number(bytes, i),
        _ => None,
    }
}

fn parse_json_object(bytes: &[u8], i: &mut usize, depth: usize) -> Option<JsonValue> {
    *i += 1; // '{'
    skip_ws(bytes, i);
    let mut fields = Vec::new();
    if bytes.get(*i) == Some(&b'}') {
        *i += 1;
        return Some(JsonValue::Object(fields));
    }
    loop {
        skip_ws(bytes, i);
        let key = parse_json_string(bytes, i)?;
        skip_ws(bytes, i);
        if bytes.get(*i) != Some(&b':') {
            return None;
        }
        *i += 1;
        let val = parse_json_value(bytes, i, depth)?;
        fields.push((key, val));
        skip_ws(bytes, i);
        match bytes.get(*i) {
            Some(&b',') => *i += 1,
            Some(&b'}') => {
                *i += 1;
                return Some(JsonValue::Object(fields));
            }
            _ => return None,
        }
    }
}

fn parse_json_array(bytes: &[u8], i: &mut usize, depth: usize) -> Option<JsonValue> {
    *i += 1; // '['
    skip_ws(bytes, i);
    let mut items = Vec::new();
    if bytes.get(*i) == Some(&b']') {
        *i += 1;
        return Some(JsonValue::Array(items));
    }
    loop {
        items.push(parse_json_value(bytes, i, depth)?);
        skip_ws(bytes, i);
        match bytes.get(*i) {
            Some(&b',') => *i += 1,
            Some(&b']') => {
                *i += 1;
                return Some(JsonValue::Array(items));
            }
            _ => return None,
        }
    }
}

fn parse_json_number(bytes: &[u8], i: &mut usize) -> Option<JsonValue> {
    let start = *i;
    if bytes.get(*i) == Some(&b'-') {
        *i += 1;
    }
    match bytes.get(*i) {
        Some(&b'0') => *i += 1,
        Some(b'1'..=b'9') => {
            while matches!(bytes.get(*i), Some(b'0'..=b'9')) {
                *i += 1;
            }
        }
        _ => return None,
    }
    let mut is_float = false;
    if bytes.get(*i) == Some(&b'.') {
        is_float = true;
        *i += 1;
        if !matches!(bytes.get(*i), Some(b'0'..=b'9')) {
            return None;
        }
        while matches!(bytes.get(*i), Some(b'0'..=b'9')) {
            *i += 1;
        }
    }
    if matches!(bytes.get(*i), Some(b'e' | b'E')) {
        is_float = true;
        *i += 1;
        if matches!(bytes.get(*i), Some(b'+' | b'-')) {
            *i += 1;
        }
        if !matches!(bytes.get(*i), Some(b'0'..=b'9')) {
            return None;
        }
        while matches!(bytes.get(*i), Some(b'0'..=b'9')) {
            *i += 1;
        }
    }
    let slice = std::str::from_utf8(bytes.get(start..*i)?).ok()?;
    if !is_float
        && let Ok(n) = slice.parse::<i64>()
    {
        return Some(JsonValue::Int(n));
    }
    let f = slice.parse::<f64>().ok()?;
    f.is_finite().then_some(JsonValue::Float(f))
}

fn parse_json_string(bytes: &[u8], i: &mut usize) -> Option<String> {
    if bytes.get(*i) != Some(&b'"') {
        return None;
    }
    *i += 1;
    let mut out = String::new();
    let mut raw_chunk_start = *i;
    while let Some(&b) = bytes.get(*i) {
        if b == b'"' {
            out.push_str(std::str::from_utf8(bytes.get(raw_chunk_start..*i)?).ok()?);
            *i += 1;
            return Some(out);
        }
        if b == b'\\' {
            out.push_str(std::str::from_utf8(bytes.get(raw_chunk_start..*i)?).ok()?);
            *i += 1;
            let &esc = bytes.get(*i)?;
            *i += 1;
            match esc {
                b'"' => out.push('"'),
                b'\\' => out.push('\\'),
                b'/' => out.push('/'),
                b'b' => out.push('\u{0008}'),
                b'f' => out.push('\u{000C}'),
                b'n' => out.push('\n'),
                b'r' => out.push('\r'),
                b't' => out.push('\t'),
                b'u' => {
                    let code = parse_hex4(bytes, i)?;
                    if (0xD800..=0xDBFF).contains(&code) {
                        if bytes.get(*i..*i + 2) == Some(b"\\u") {
                            *i += 2;
                            let low = parse_hex4(bytes, i)?;
                            if (0xDC00..=0xDFFF).contains(&low) {
                                let cp = 0x10000
                                    + (((u32::from(code) - 0xD800) << 10)
                                        | (u32::from(low) - 0xDC00));
                                out.push(char::from_u32(cp).unwrap_or(char::REPLACEMENT_CHARACTER));
                            } else {
                                out.push(char::REPLACEMENT_CHARACTER);
                            }
                        } else {
                            out.push(char::REPLACEMENT_CHARACTER);
                        }
                    } else {
                        out.push(
                            char::from_u32(u32::from(code)).unwrap_or(char::REPLACEMENT_CHARACTER),
                        );
                    }
                }
                _ => return None,
            }
            raw_chunk_start = *i;
            continue;
        }
        if b < 0x20 {
            return None;
        }
        *i += 1;
    }
    None
}

fn parse_hex4(bytes: &[u8], i: &mut usize) -> Option<u16> {
    let hex = bytes.get(*i..*i + 4)?;
    let s = std::str::from_utf8(hex).ok()?;
    let val = u16::from_str_radix(s, 16).ok()?;
    *i += 4;
    Some(val)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    static COUNTER: AtomicU64 = AtomicU64::new(0);

    struct TempDir(PathBuf);

    impl TempDir {
        fn new(prefix: &str) -> Result<Self, std::io::Error> {
            let id = COUNTER.fetch_add(1, Ordering::Relaxed);
            let dir = std::env::temp_dir().join(format!(
                "owo-monitor-sess-{prefix}-{}-{id}",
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

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn scans_jsonl_and_skips_wrappers_malformed_empty_and_symlinks() -> TestResult {
        let root = TempDir::new("basic")?;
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
        let parsed = scan_sessions(&pattern.to_string_lossy(), root.path());
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].tokens, 3500);
        assert_eq!(parsed[0].cwd, "/home/user/projects/alpha");
        assert_eq!(parsed[0].label, "build owo-monitor");

        assert!(scan_sessions("", root.path()).is_empty());
        Ok(())
    }

    #[test]
    fn supports_iterations_tail_truncation_unicode_and_recursive_globs() -> TestResult {
        let root = TempDir::new("deep")?;
        let nested = root.path().join(".claude/projects/alpha");
        fs::create_dir_all(&nested)?;
        let transcript = nested.join("s.jsonl");

        // Build > 64 KiB file so tail seek exercises partial first-line drop.
        let mut body = String::new();
        body.push_str(
            r#"{"type":"user","cwd":"/work/alpha","message":{"content":"ship \u2728 phase 2"}}"#,
        );
        body.push('\n');
        let padding = "x".repeat(4096);
        for _ in 0..20 {
            body.push_str(&format!(r#"{{"type":"progress","note":"{padding}"}}"#));
            body.push('\n');
        }
        body.push_str(
            r#"{"type":"assistant","cwd":"/work/beta","message":{"usage":{"iterations":[{"input_tokens":10},{"input_tokens":500,"cache_read_input_tokens":700,"cache_creation_input_tokens":-5}]}}}"#,
        );
        body.push('\n');
        fs::write(&transcript, body)?;

        let parsed = scan_sessions(".claude/**/*.jsonl", root.path());
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].tokens, 1200);
        assert_eq!(parsed[0].cwd, "/work/beta");
        assert_eq!(parsed[0].label, "ship ✨ phase 2");
        Ok(())
    }

    #[test]
    fn skips_stale_files_and_rejects_deep_json() -> TestResult {
        let root = TempDir::new("stale")?;
        let transcript = root.path().join("old.jsonl");
        fs::write(
            &transcript,
            r#"{"type":"user","cwd":"/work","message":{"content":"old task"}}"#,
        )?;
        let future_now = SystemTime::now() + Duration::from_secs(MAX_SESSION_AGE_SECS + 120);
        let pattern = root.path().join("*.jsonl");
        let parsed = scan_sessions_at(&pattern.to_string_lossy(), root.path(), future_now);
        assert!(parsed.is_empty());

        let deep = format!("{}{}", "[".repeat(MAX_JSON_DEPTH + 5), "]".repeat(MAX_JSON_DEPTH + 5));
        assert!(parse_json(&deep).is_none());
        Ok(())
    }

    #[test]
    fn glob_segment_matcher_handles_wildcards_and_classes() {
        assert!(glob_segment_matches("*.jsonl", "abc.jsonl"));
        assert!(!glob_segment_matches("*.jsonl", "abc.json"));
        assert!(glob_segment_matches("s-?.jsonl", "s-1.jsonl"));
        assert!(!glob_segment_matches("s-?.jsonl", "s-12.jsonl"));
        assert!(glob_segment_matches("[a-c]*.txt", "beta.txt"));
        assert!(!glob_segment_matches("[!a-c]*.txt", "beta.txt"));
    }
}

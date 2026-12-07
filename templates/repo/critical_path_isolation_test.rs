//! Starter PROG-099 isolation test (copy into `tests/critical_path_isolation.rs` and adjust constants).
//! Fails when the pure critical-path module imports outside the allowlist or calls I/O, clock, or logging.

use std::fs;
use std::path::{Path, PathBuf};

/// Relative path from crate root (`CARGO_MANIFEST_DIR`) to the pure critical-path module.
const CRITICAL_PATH_DIR: &str = "src/critical_path";

/// Import prefixes allowed inside `CRITICAL_PATH_DIR`. Keep this list short and pure.
const ALLOWED_IMPORTS: &[&str] = &[
    "core::",
    "alloc::",
    "std::collections::BTreeMap",
    "std::collections::BTreeSet",
    "std::fmt",
    "crate::critical_path::",
    "super::",
    "self::",
];

/// Forbidden I/O, clock, randomness, and logging tokens paired with positive remediation guidance.
const FORBIDDEN_TOKENS: &[(&str, &str)] = &[
    (
        "std::fs",
        "Move filesystem I/O to the outer shell and pass loaded data into the critical path (PROG-099).",
    ),
    (
        "std::io",
        "Move I/O to the outer shell and pass plain values into the critical path (PROG-099).",
    ),
    (
        "std::net",
        "Move network I/O to an adapter in the outer shell and pass responses into the critical path (PROG-099).",
    ),
    (
        "std::process",
        "Move process execution and exits to the outer shell; return a typed error instead (PROG-099, RULE-025).",
    ),
    (
        "std::env",
        "Read environment variables once in startup config validation (PROG-075) and pass a typed config struct.",
    ),
    (
        "SystemTime::now",
        "Pass wall-clock time across a seam (`now_ms: u64`) so the critical path stays deterministic (PROG-038, PROG-099).",
    ),
    (
        "Instant::now",
        "Pass monotonic time across a seam so the critical path stays deterministic (PROG-038, PROG-099).",
    ),
    (
        "println!",
        "Return structured data to the outer shell and log from there (PROG-076, PROG-099).",
    ),
    (
        "eprintln!",
        "Return structured errors or events to the outer shell and log from there (PROG-076, PROG-099).",
    ),
    (
        "dbg!",
        "Remove debug printing and assert state in a unit test instead (PROG-099).",
    ),
    (
        "tracing::",
        "Emit events or return values to the outer shell so the critical path stays free of logging (PROG-099).",
    ),
    (
        "log::",
        "Emit events or return values to the outer shell so the critical path stays free of logging (PROG-099).",
    ),
];

/// Recursively collects `.rs` files under `dir`, returning a sorted list for deterministic output.
fn collect_rust_files(dir: &Path, out: &mut Vec<PathBuf>) -> Result<(), String> {
    let entries = fs::read_dir(dir)
        .map_err(|err| format!("failed to read {}: {err}", dir.display()))?;
    for entry_result in entries {
        let entry = entry_result
            .map_err(|err| format!("failed to read entry in {}: {err}", dir.display()))?;
        let path = entry.path();
        if path.is_dir() {
            collect_rust_files(&path, out)?;
        } else if path.extension().and_then(|ext| ext.to_str()) == Some("rs") {
            out.push(path);
        }
    }
    out.sort();
    Ok(())
}

/// Strips a `//` line comment outside double-quoted string literals so prose comments do not false-positive.
fn strip_line_comment(line: &str) -> &str {
    let bytes = line.as_bytes();
    let mut in_string = false;
    let mut escaped = false;
    let mut idx = 0;
    while idx < bytes.len() {
        let byte = bytes[idx];
        if in_string {
            if escaped {
                escaped = false;
            } else if byte == b'\\' {
                escaped = true;
            } else if byte == b'"' {
                in_string = false;
            }
        } else if byte == b'"' {
            in_string = true;
        } else if byte == b'/' && idx + 1 < bytes.len() && bytes[idx + 1] == b'/' {
            return &line[..idx];
        }
        idx += 1;
    }
    line
}

/// Extracts the imported path from a `use` statement, returning `None` for non-`use` lines.
fn extract_use_path(code: &str) -> Option<&str> {
    let trimmed = code.trim_start();
    let after_vis = trimmed
        .strip_prefix("pub(crate) ")
        .or_else(|| trimmed.strip_prefix("pub(super) "))
        .or_else(|| trimmed.strip_prefix("pub "))
        .unwrap_or(trimmed);
    let after_use = after_vis.strip_prefix("use ")?;
    Some(after_use.trim().trim_end_matches(';').trim())
}

/// Checks one `.rs` file for disallowed imports and forbidden I/O, clock, or logging calls.
fn check_file(path: &Path) -> Result<Vec<String>, String> {
    let contents = fs::read_to_string(path)
        .map_err(|err| format!("failed to read {}: {err}", path.display()))?;
    let mut violations = Vec::new();
    for (idx, raw_line) in contents.lines().enumerate() {
        let line_no = idx + 1;
        let code = strip_line_comment(raw_line).trim();
        if code.starts_with("#[cfg(test)]") {
            break;
        }
        if let Some(import_path) = extract_use_path(code) {
            let allowed = ALLOWED_IMPORTS
                .iter()
                .any(|prefix| import_path.starts_with(prefix));
            if !allowed {
                violations.push(format!(
                    "{}:{}: disallowed import `use {}`; keep critical-path imports within ALLOWED_IMPORTS and pass dependencies across a seam (PROG-099).",
                    path.display(),
                    line_no,
                    import_path
                ));
            }
        }
        for (token, guidance) in FORBIDDEN_TOKENS {
            if code.contains(token) {
                violations.push(format!(
                    "{}:{}: forbidden `{}` in critical path; {}",
                    path.display(),
                    line_no,
                    token,
                    guidance
                ));
            }
        }
    }
    Ok(violations)
}

#[test]
fn critical_path_stays_isolated() -> Result<(), String> {
    let manifest_dir = std::env::var("CARGO_MANIFEST_DIR").unwrap_or_else(|_| ".".to_string());
    let root = Path::new(&manifest_dir).join(CRITICAL_PATH_DIR);
    let mut files = Vec::new();
    collect_rust_files(&root, &mut files)?;
    if files.is_empty() {
        return Err(format!(
            "no .rs files found under {}; update CRITICAL_PATH_DIR to point at your critical-path module (PROG-099).",
            root.display()
        ));
    }

    let mut violations = Vec::new();
    for file in &files {
        violations.extend(check_file(file)?);
    }

    if !violations.is_empty() {
        return Err(format!(
            "PROG-099 critical-path isolation failed ({} violation(s)):\n{}",
            violations.len(),
            violations.join("\n")
        ));
    }
    Ok(())
}

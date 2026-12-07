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
        "rand::",
        "Pass a seeded PRNG or random value across a seam so tests replay deterministically (PROG-038, PROG-099).",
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

/// Recursively collects `.rs` files under `dir`.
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
    Ok(())
}

/// Strips `//` and `/* ... */` comments outside double-quoted strings, carrying block-comment state across lines.
fn strip_comments(line: &str, in_block_comment: &mut bool) -> String {
    let bytes = line.as_bytes();
    let mut out = String::with_capacity(line.len());
    let mut in_string = false;
    let mut escaped = false;
    let mut idx = 0;

    while idx < bytes.len() {
        if *in_block_comment {
            if bytes[idx] == b'*' && idx + 1 < bytes.len() && bytes[idx + 1] == b'/' {
                *in_block_comment = false;
                idx += 2;
            } else {
                idx += 1;
            }
            continue;
        }
        let byte = bytes[idx];
        if in_string {
            out.push(byte as char);
            if escaped {
                escaped = false;
            } else if byte == b'\\' {
                escaped = true;
            } else if byte == b'"' {
                in_string = false;
            }
            idx += 1;
            continue;
        }
        if byte == b'"' {
            in_string = true;
            out.push('"');
            idx += 1;
            continue;
        }
        if byte == b'/' && idx + 1 < bytes.len() && bytes[idx + 1] == b'/' {
            break;
        }
        if byte == b'/' && idx + 1 < bytes.len() && bytes[idx + 1] == b'*' {
            *in_block_comment = true;
            idx += 2;
            continue;
        }
        out.push(byte as char);
        idx += 1;
    }
    out
}

/// Extracts the imported path from a `use` statement, stripping optional `pub(...)` visibility.
fn extract_use_path(code: &str) -> Option<&str> {
    let mut rest = code.trim_start();
    if let Some(after_pub) = rest.strip_prefix("pub") {
        let after_pub = after_pub.trim_start();
        if let Some(after_paren) = after_pub.strip_prefix('(') {
            if let Some(close) = after_paren.find(')') {
                rest = after_paren[close + 1..].trim_start();
            }
        } else if rest.starts_with("pub ") || rest.starts_with("pub\t") {
            rest = after_pub;
        }
    }
    let after_use = rest.strip_prefix("use ")?;
    Some(after_use.trim().trim_end_matches(';').trim())
}

/// Checks one `.rs` file for disallowed imports and forbidden I/O, clock, randomness, or logging calls.
fn check_file(path: &Path) -> Result<Vec<String>, String> {
    let contents = fs::read_to_string(path)
        .map_err(|err| format!("failed to read {}: {err}", path.display()))?;
    let mut violations = Vec::new();
    let mut in_block_comment = false;
    let mut pending_use = false;

    for (idx, raw_line) in contents.lines().enumerate() {
        let line_no = idx + 1;
        let stripped = strip_comments(raw_line, &mut in_block_comment);
        let code = stripped.trim();

        // shortcut: assumes #[cfg(test)] sits at the bottom of the file, upgrade to a syn AST check if inline test items sit above prod code.
        if code.starts_with("#[cfg(test)]") {
            break;
        }

        let import_path = if pending_use {
            if code.is_empty() {
                None
            } else {
                pending_use = false;
                Some(code.trim_end_matches(';').trim())
            }
        } else if code == "use" || code.ends_with(" use") {
            pending_use = true;
            None
        } else {
            extract_use_path(code)
        };

        if let Some(import_path) = import_path {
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
    files.sort();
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

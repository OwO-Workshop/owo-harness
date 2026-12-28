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
    "self::",
];

/// Forbidden I/O, clock, randomness, global state, and logging tokens paired with positive remediation guidance.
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
        "std::time::SystemTime",
        "Pass wall-clock time across a seam (`now_ms: u64`) so the critical path stays deterministic (PROG-038, PROG-099).",
    ),
    (
        "Instant::now",
        "Pass monotonic time across a seam so the critical path stays deterministic (PROG-038, PROG-099).",
    ),
    (
        "thread::sleep",
        "Pass a sim clock or delay request across a seam; do not sleep inside the critical path (PROG-038, PROG-007, PROG-102).",
    ),
    (
        "std::thread",
        "Keep threads and sleeps in the outer shell; pass results into the critical path (PROG-038, PROG-099, RULE-028).",
    ),
    (
        "OnceLock",
        "Pass initialized values across a seam instead of caching them in process-global OnceLock state (PROG-038, PROG-099, RULE-028).",
    ),
    (
        "LazyLock",
        "Pass initialized values across a seam instead of caching them in process-global LazyLock state (PROG-038, PROG-099, RULE-028).",
    ),
    (
        "static mut ",
        "Replace mutable global state with values passed across a seam (PROG-038, PROG-099, RULE-028).",
    ),
    (
        "thread_local!",
        "Replace thread-local state with values passed across a seam (PROG-038, PROG-099, RULE-028).",
    ),
    (
        "tokio::",
        "Keep async runtime calls in the outer shell and pass completed values into the critical path (PROG-038, PROG-099, RULE-028).",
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

fn brace_delta(code: &str) -> (i32, bool) {
    let mut delta = 0;
    let mut saw_brace = false;
    let mut in_string = false;
    let mut escaped = false;
    for byte in code.bytes() {
        if in_string {
            if escaped {
                escaped = false;
            } else if byte == b'\\' {
                escaped = true;
            } else if byte == b'"' {
                in_string = false;
            }
            continue;
        }
        if byte == b'"' {
            in_string = true;
            continue;
        }
        if byte == b'{' {
            delta += 1;
            saw_brace = true;
        } else if byte == b'}' {
            delta -= 1;
            saw_brace = true;
        }
    }
    (delta, saw_brace)
}

fn prefix_matches(import_path: &str, prefix: &str) -> bool {
    if prefix.ends_with("::") {
        let stem = prefix.trim_end_matches(':');
        import_path == stem || import_path.starts_with(prefix)
    } else {
        import_path == prefix || import_path.starts_with(&format!("{prefix}::"))
    }
}

fn import_allowed(import_path: &str) -> bool {
    ALLOWED_IMPORTS
        .iter()
        .any(|prefix| prefix_matches(import_path, prefix))
}

fn strip_alias(item: &str) -> &str {
    item.split(" as ").next().unwrap_or(item).trim()
}

fn split_top_level(body: &str) -> Vec<&str> {
    let mut parts = Vec::new();
    let mut depth = 0;
    let mut start = 0;
    for (idx, ch) in body.char_indices() {
        match ch {
            '{' => depth += 1,
            '}' => depth -= 1,
            ',' if depth == 0 => {
                parts.push(body[start..idx].trim());
                start = idx + 1;
            }
            _ => {}
        }
    }
    let tail = body[start..].trim();
    if !tail.is_empty() {
        parts.push(tail);
    }
    parts
}

fn flatten_use_tree(prefix: &str, tree: &str, out: &mut Vec<String>) {
    let tree = tree.trim();
    if tree.is_empty() {
        return;
    }
    if let Some(open) = tree.find('{') {
        let head = tree[..open].trim().trim_end_matches(':').trim_end_matches(':');
        let close = tree.rfind('}').unwrap_or(tree.len());
        let inner = &tree[open + 1..close];
        let next_prefix = if prefix.is_empty() {
            head.to_string()
        } else if head.is_empty() {
            prefix.to_string()
        } else {
            format!("{prefix}::{head}")
        };
        for part in split_top_level(inner) {
            flatten_use_tree(&next_prefix, part, out);
        }
        return;
    }
    let item = strip_alias(tree);
    if item == "self" {
        if !prefix.is_empty() {
            out.push(prefix.to_string());
        }
        return;
    }
    if prefix.is_empty() {
        out.push(item.to_string());
    } else {
        out.push(format!("{prefix}::{item}"));
    }
}

fn flatten_use_path(use_path: &str) -> Vec<String> {
    let mut out = Vec::new();
    flatten_use_tree("", use_path.trim().trim_end_matches(';').trim(), &mut out);
    out
}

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
    Some(after_use.trim())
}

fn split_statements(code: &str) -> Vec<String> {
    let mut statements = Vec::new();
    let mut current = String::new();
    let mut depth = 0;
    let mut in_string = false;
    let mut escaped = false;
    for ch in code.chars() {
        if in_string {
            current.push(ch);
            if escaped {
                escaped = false;
            } else if ch == '\\' {
                escaped = true;
            } else if ch == '"' {
                in_string = false;
            }
            continue;
        }
        if ch == '"' {
            in_string = true;
            current.push(ch);
            continue;
        }
        if ch == '{' {
            depth += 1;
        } else if ch == '}' {
            depth -= 1;
        }
        if ch == ';' && depth == 0 {
            let stmt = current.trim();
            if !stmt.is_empty() {
                statements.push(stmt.to_string());
            }
            current.clear();
            continue;
        }
        current.push(ch);
    }
    let tail = current.trim();
    if !tail.is_empty() {
        statements.push(tail.to_string());
    }
    statements
}

fn is_ident_byte(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || byte == b'_'
}

fn token_present(code: &str, token: &str) -> bool {
    let bytes = code.as_bytes();
    let token_bytes = token.as_bytes();
    if token_bytes.is_empty() || bytes.len() < token_bytes.len() {
        return false;
    }
    let mut start = 0;
    while start + token_bytes.len() <= bytes.len() {
        if &bytes[start..start + token_bytes.len()] == token_bytes {
            let before_ok = start == 0 || !is_ident_byte(bytes[start - 1]);
            let after = start + token_bytes.len();
            let after_ok = token.ends_with("::")
                || token.ends_with('!')
                || token.ends_with(' ')
                || after == bytes.len()
                || !is_ident_byte(bytes[after]);
            if before_ok && after_ok {
                return true;
            }
        }
        start += 1;
    }
    false
}

fn record_forbidden(path: &Path, line_no: usize, code: &str, violations: &mut Vec<String>) {
    for (token, guidance) in FORBIDDEN_TOKENS {
        if token_present(code, token) {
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

fn record_imports(path: &Path, line_no: usize, use_path: &str, violations: &mut Vec<String>) {
    for import_path in flatten_use_path(use_path) {
        if !import_allowed(&import_path) {
            violations.push(format!(
                "{}:{}: disallowed import `use {}`; keep critical-path imports within ALLOWED_IMPORTS and pass dependencies across a seam (PROG-099).",
                path.display(),
                line_no,
                import_path
            ));
        }
    }
}

fn is_cfg_test_attr(code: &str) -> bool {
    let trimmed = code.trim();
    trimmed == "#[cfg(test)]" || trimmed.starts_with("#[cfg(test)]")
}

fn is_attr_line(code: &str) -> bool {
    code.trim_start().starts_with("#[")
}

/// Checks one `.rs` file for disallowed imports and forbidden I/O, clock, randomness, or logging calls.
fn check_file(path: &Path) -> Result<Vec<String>, String> {
    let contents = fs::read_to_string(path)
        .map_err(|err| format!("failed to read {}: {err}", path.display()))?;
    let mut violations = Vec::new();
    let mut in_block_comment = false;
    let mut pending_use = String::new();
    let mut pending_use_line = 0;
    let mut waiting_for_test_item = false;
    let mut skipping_test_item = false;
    let mut skip_depth: i32 = 0;
    let mut skip_saw_brace = false;

    for (idx, raw_line) in contents.lines().enumerate() {
        let line_no = idx + 1;
        let stripped = strip_comments(raw_line, &mut in_block_comment);
        let code = stripped.trim();
        if code.is_empty() {
            continue;
        }

        if skipping_test_item {
            let (delta, saw_brace) = brace_delta(code);
            skip_depth += delta;
            skip_saw_brace = skip_saw_brace || saw_brace;
            if (skip_saw_brace && skip_depth <= 0) || (!skip_saw_brace && code.ends_with(';')) {
                skipping_test_item = false;
                skip_depth = 0;
                skip_saw_brace = false;
            }
            continue;
        }

        if waiting_for_test_item {
            if is_attr_line(code) {
                continue;
            }
            waiting_for_test_item = false;
            skipping_test_item = true;
            let (delta, saw_brace) = brace_delta(code);
            skip_depth = delta;
            skip_saw_brace = saw_brace;
            if (skip_saw_brace && skip_depth <= 0) || (!skip_saw_brace && code.ends_with(';')) {
                skipping_test_item = false;
                skip_depth = 0;
                skip_saw_brace = false;
            }
            continue;
        }

        if is_cfg_test_attr(code) {
            let rest = code.trim_start_matches("#[cfg(test)]").trim();
            if rest.is_empty() {
                waiting_for_test_item = true;
            } else {
                skipping_test_item = true;
                let (delta, saw_brace) = brace_delta(rest);
                skip_depth = delta;
                skip_saw_brace = saw_brace;
                if (skip_saw_brace && skip_depth <= 0) || (!skip_saw_brace && rest.ends_with(';')) {
                    skipping_test_item = false;
                    skip_depth = 0;
                    skip_saw_brace = false;
                }
            }
            continue;
        }

        if !pending_use.is_empty() {
            pending_use.push(' ');
            pending_use.push_str(code);
            if pending_use.contains(';') {
                let finished = pending_use.clone();
                pending_use.clear();
                for stmt in split_statements(&finished) {
                    if let Some(use_path) = extract_use_path(&stmt) {
                        record_imports(path, pending_use_line, use_path, &mut violations);
                    }
                    record_forbidden(path, pending_use_line, &stmt, &mut violations);
                }
            }
            continue;
        }

        let statements = split_statements(code);
        let incomplete_use = extract_use_path(code).is_some() && !code.contains(';');
        if incomplete_use {
            pending_use = code.to_string();
            pending_use_line = line_no;
            continue;
        }

        for stmt in statements {
            if let Some(use_path) = extract_use_path(&stmt) {
                if !stmt.contains('{') || stmt.contains('}') {
                    record_imports(path, line_no, use_path, &mut violations);
                } else {
                    pending_use = stmt;
                    pending_use_line = line_no;
                    continue;
                }
            }
            record_forbidden(path, line_no, &stmt, &mut violations);
        }
    }

    if !pending_use.is_empty() {
        if let Some(use_path) = extract_use_path(&pending_use) {
            record_imports(path, pending_use_line, use_path, &mut violations);
        }
        record_forbidden(path, pending_use_line, &pending_use, &mut violations);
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

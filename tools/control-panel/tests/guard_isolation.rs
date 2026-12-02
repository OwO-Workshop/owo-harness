//! Holds `src/guard.rs` to PROG-099: pure functions only. Fails if its non-test code imports anything
//! beyond the allowlist, reaches another module, or names I/O, the clock, threads, processes or logging.

use std::fs;
use std::path::Path;

/// The only paths into the standard library guard may name.
const ALLOWED_STD_PATHS: [&str; 1] = ["std::path::Path"];

/// Names that mean I/O, the clock, logging or an escape hatch, anywhere in guard's non-test code.
const FORBIDDEN: [&str; 24] = [
    "core::",
    "alloc::",
    "crate::",
    "super::",
    "extern ",
    "unsafe",
    "mod ",
    "include",
    "print!",
    "println!",
    "eprint",
    "dbg!",
    "log::",
    "File",
    "Instant",
    "SystemTime",
    "canonicalize",
    "metadata",
    "read_link",
    "read_dir",
    ".exists(",
    ".is_file(",
    ".is_dir(",
    "env!",
];

fn guard_source() -> Result<String, String> {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("src/guard.rs");
    let text =
        fs::read_to_string(&path).map_err(|error| format!("read {}: {error}", path.display()))?;
    let (code, _tests) = text
        .split_once("#[cfg(test)]")
        .ok_or_else(|| "guard.rs has no #[cfg(test)] module".to_string())?;
    Ok(code.to_string())
}

#[test]
fn guard_names_only_allowed_std_paths() -> Result<(), String> {
    let code = guard_source()?;
    let strays: Vec<&str> = code
        .match_indices("std::")
        .map(|(start, _)| &code[start..])
        .filter(|rest| {
            !ALLOWED_STD_PATHS
                .iter()
                .any(|allowed| rest.starts_with(allowed))
        })
        .map(|rest| rest.split([';', ' ', '\n', '(']).next().unwrap_or(rest))
        .collect();
    if strays.is_empty() {
        Ok(())
    } else {
        Err(format!(
            "guard.rs names std paths outside the allowlist: {strays:?}"
        ))
    }
}

#[test]
fn guard_names_no_io_clock_or_logging() -> Result<(), String> {
    let code = guard_source()?;
    let found: Vec<&str> = FORBIDDEN
        .iter()
        .copied()
        .filter(|name| code.contains(name))
        .collect();
    if found.is_empty() {
        Ok(())
    } else {
        Err(format!("guard.rs names forbidden items: {found:?}"))
    }
}

#[test]
fn guard_has_exactly_the_allowed_use_lines() -> Result<(), String> {
    let code = guard_source()?;
    let uses: Vec<&str> = code
        .lines()
        .map(str::trim)
        .filter(|line| line.starts_with("use "))
        .collect();
    if uses == ["use std::path::Path;"] {
        Ok(())
    } else {
        Err(format!("guard.rs use lines changed: {uses:?}"))
    }
}

#!/bin/bash
set -euo pipefail
# Planted-fault suite for templates/repo isolation, boundary, ratchet, and clippy starters.
# Bash 3.2 compatible. Override interpreters via PYTHON=/usr/bin/python3.

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
python_bin="${PYTHON:-python3}"
isolation_src="$script_dir/critical_path_isolation_test.rs"
eslint_src="$script_dir/eslint-boundaries.mjs"
ratchet_py="$script_dir/comment-ratchet.py"
ratchet_sh="$script_dir/comment-ratchet.sh"
clippy_src="$script_dir/clippy.toml"

scratch_dir="$(mktemp -d)"
trap 'rm -rf "$scratch_dir"' EXIT

failure_count=0
out=""
rc=0

check() {
    local description="$1"
    shift
    if "$@"; then
        echo "ok    $description"
    else
        echo "FAIL  $description"
        if [ -n "$out" ]; then
            printf '  output: %s\n' "$out"
        fi
        failure_count=$((failure_count + 1))
    fi
}

contains() {
    case "$1" in
        *"$2"*) return 0 ;;
        *) return 1 ;;
    esac
}

find_tomllib_python() {
    local candidate
    for candidate in "$python_bin" python3 python3.15 python3.14 python3.13 python3.12 python3.11 /opt/homebrew/bin/python3 /usr/local/bin/python3; do
        if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -c 'import tomllib' >/dev/null 2>&1; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

write_iso_crate() {
    local crate="$1"
    local body="$2"
    mkdir -p "$crate/src/critical_path" "$crate/tests"
    cat > "$crate/Cargo.toml" <<EOF
[package]
name = "iso_fixture"
version = "0.1.0"
edition = "2021"
EOF
    printf 'pub fn ping() {}\n' > "$crate/src/lib.rs"
    printf '%s\n' "$body" > "$crate/src/critical_path/mod.rs"
    cp "$isolation_src" "$crate/tests/critical_path_isolation.rs"
}

run_iso() {
    local crate="$1"
    out="$(
        cd "$crate" &&
            CARGO_TARGET_DIR="$scratch_dir/cargo-target" cargo test --offline --test critical_path_isolation -- --nocapture 2>&1
    )" && rc=0 || rc=$?
}

run_ratchet() {
    out="$("$python_bin" "$ratchet_py" "$@" 2>&1)" && rc=0 || rc=$?
}

# --- critical_path_isolation_test.rs ---
if ! command -v cargo >/dev/null 2>&1; then
    echo "FAIL  cargo is required to run critical-path isolation fixtures"
    failure_count=$((failure_count + 1))
else
    iso_clean="$scratch_dir/iso-clean"
    write_iso_crate "$iso_clean" "use std::collections::BTreeMap;
pub fn add(a: u64, b: u64) -> u64 { a + b }"
    run_iso "$iso_clean"
    check "isolation: clean BTreeMap fixture exits 0" [ "$rc" -eq 0 ]

    iso_super="$scratch_dir/iso-super"
    write_iso_crate "$iso_super" "use super::db;
pub fn ping() {}"
    mkdir -p "$iso_super/src"
    printf 'pub fn db() {}\n' > "$iso_super/src/db.rs"
    printf 'pub mod critical_path;\npub mod db;\n' > "$iso_super/src/lib.rs"
    run_iso "$iso_super"
    check "isolation: super:: import exits nonzero" [ "$rc" -ne 0 ]
    check "isolation: super:: names the disallowed import" contains "$out" "super::db"

    iso_cfg="$scratch_dir/iso-cfg"
    write_iso_crate "$iso_cfg" "#[cfg(test)]
mod t {}
use std::fs;
pub fn leak() { let _ = std::fs::read(\"x\"); }"
    run_iso "$iso_cfg"
    check "isolation: mid-file #[cfg(test)] does not skip later std::fs" [ "$rc" -ne 0 ]
    check "isolation: mid-file #[cfg(test)] reports std::fs" contains "$out" "std::fs"

    iso_prefix="$scratch_dir/iso-prefix"
    write_iso_crate "$iso_prefix" "use std::fmt_secret::Leak;
pub fn ping() {}"
    run_iso "$iso_prefix"
    check "isolation: std::fmt prefix does not allow std::fmt_secret" [ "$rc" -ne 0 ]

    iso_multi="$scratch_dir/iso-multi"
    write_iso_crate "$iso_multi" "use crate::critical_path::ok; use std::{fs};
pub fn ping() {}"
    run_iso "$iso_multi"
    check "isolation: multi-statement use std::{fs} exits nonzero" [ "$rc" -ne 0 ]

    iso_multiline="$scratch_dir/iso-multiline-ok"
    write_iso_crate "$iso_multiline" "use std::collections::{
    BTreeMap,
    BTreeSet,
};
pub fn ping() {}"
    run_iso "$iso_multiline"
    check "isolation: multi-line allowed BTreeMap/BTreeSet exits 0" [ "$rc" -eq 0 ]

    iso_multiline_bad="$scratch_dir/iso-multiline-bad"
    write_iso_crate "$iso_multiline_bad" "use std::{
    fs,
};
pub fn ping() {}"
    run_iso "$iso_multiline_bad"
    check "isolation: multi-line use std::{fs} exits nonzero" [ "$rc" -ne 0 ]

    iso_once="$scratch_dir/iso-once"
    write_iso_crate "$iso_once" "static STATE: std::sync::OnceLock<u64> = std::sync::OnceLock::new();
pub fn ping() {}"
    run_iso "$iso_once"
    check "isolation: OnceLock exits nonzero" [ "$rc" -ne 0 ]
    check "isolation: OnceLock names the token" contains "$out" "OnceLock"

    iso_lazy="$scratch_dir/iso-lazy"
    write_iso_crate "$iso_lazy" "static STATE: std::sync::LazyLock<u64> = std::sync::LazyLock::new(|| 1);
pub fn ping() {}"
    run_iso "$iso_lazy"
    check "isolation: LazyLock exits nonzero" [ "$rc" -ne 0 ]

    iso_static="$scratch_dir/iso-static"
    write_iso_crate "$iso_static" "static mut COUNTER: u64 = 0;
pub fn ping() {}"
    run_iso "$iso_static"
    check "isolation: static mut exits nonzero" [ "$rc" -ne 0 ]

    iso_thread="$scratch_dir/iso-thread"
    write_iso_crate "$iso_thread" "pub fn ping() { std::thread::sleep(std::time::Duration::from_millis(1)); }"
    run_iso "$iso_thread"
    check "isolation: std::thread::sleep exits nonzero" [ "$rc" -ne 0 ]

    iso_tls="$scratch_dir/iso-tls"
    write_iso_crate "$iso_tls" "thread_local! { static N: u64 = 1; }
pub fn ping() {}"
    run_iso "$iso_tls"
    check "isolation: thread_local! exits nonzero" [ "$rc" -ne 0 ]

    iso_tokio="$scratch_dir/iso-tokio"
    write_iso_crate "$iso_tokio" "pub fn ping() { tokio::spawn(async {}); }"
    run_iso "$iso_tokio"
    check "isolation: tokio:: exits nonzero" [ "$rc" -ne 0 ]

    iso_catalog="$scratch_dir/iso-catalog"
    write_iso_crate "$iso_catalog" "use catalog::Item;
pub fn ping() {}"
    run_iso "$iso_catalog"
    check "isolation: catalog:: import is disallowed without a false log:: hit" [ "$rc" -ne 0 ]
    check "isolation: catalog:: output does not claim forbidden log::" contains "$out" "catalog::Item"
    case "$out" in
        *"forbidden \`log::\`"*) log_hit=0 ;;
        *) log_hit=1 ;;
    esac
    check "isolation: catalog:: does not trip the log:: token" [ "$log_hit" -eq 1 ]
fi

# --- comment-ratchet.py ---
if [ ! -f "$ratchet_py" ]; then
    echo "FAIL  templates/repo/comment-ratchet.py is missing"
    failure_count=$((failure_count + 1))
else
    clean_rs="$scratch_dir/clean.rs"
    printf 'pub fn ping() {}\n' > "$clean_rs"
    run_ratchet --max-comments 0 --max-suppressions 0 "$clean_rs"
    check "ratchet: clean file exits 0" [ "$rc" -eq 0 ]

    comment_rs="$scratch_dir/comment.rs"
    printf '// leftover note\npub fn ping() {}\n' > "$comment_rs"
    run_ratchet --max-comments 0 --max-suppressions 0 "$comment_rs"
    check "ratchet: comment over ceiling exits nonzero" [ "$rc" -ne 0 ]

    shortcut_bad="$scratch_dir/shortcut-bad.rs"
    printf '// shortcut: unbounded\npub fn ping() {}\n' > "$shortcut_bad"
    run_ratchet --max-comments 10 --max-suppressions 10 --check-shortcuts --max-shortcuts 10 "$shortcut_bad"
    check "ratchet: malformed shortcut exits nonzero" [ "$rc" -ne 0 ]
    check "ratchet: malformed shortcut names shortcut" contains "$out" "shortcut"

    shortcut_ok="$scratch_dir/shortcut-ok.rs"
    printf '// shortcut: one retry, upgrade when the seam returns a typed timeout\npub fn ping() {}\n' > "$shortcut_ok"
    run_ratchet --max-comments 10 --max-suppressions 10 --check-shortcuts --max-shortcuts 1 "$shortcut_ok"
    check "ratchet: well-formed shortcut within ceiling exits 0" [ "$rc" -eq 0 ]

    run_ratchet --max-comments 5 --max-suppressions 5 "$clean_rs"
    check "ratchet: actual below ceiling prints ratchet-down hint" contains "$out" "ratchet"

    run_ratchet --json --max-comments 0 --max-suppressions 0 "$clean_rs"
    check "ratchet: --json clean exits 0" [ "$rc" -eq 0 ]
    check "ratchet: --json clean is ok true" contains "$out" '"ok": true'

    json_out="$("$python_bin" "$ratchet_py" --json --max-comments 10 --max-suppressions 10 --check-shortcuts --max-shortcuts 10 "$shortcut_bad" 2>/dev/null)" && rc=0 || rc=$?
    out="$json_out"
    check "ratchet: --json malformed shortcut exits nonzero" [ "$rc" -ne 0 ]
    printf '%s\n' "$json_out" | "$python_bin" -c 'import json,sys; json.load(sys.stdin)' >/dev/null && json_rc=0 || json_rc=$?
    check "ratchet: --json malformed shortcut emits JSON" [ "$json_rc" -eq 0 ]

    if [ -f "$ratchet_sh" ]; then
        out="$(bash "$ratchet_sh" --max-comments 0 --max-suppressions 0 "$clean_rs" 2>&1)" && rc=0 || rc=$?
        check "ratchet: comment-ratchet.sh wrapper still runs clean fixture" [ "$rc" -eq 0 ]
    fi
fi

# --- eslint-boundaries.mjs ---
if ! command -v node >/dev/null 2>&1; then
    echo "FAIL  node is required to check eslint-boundaries.mjs"
    failure_count=$((failure_count + 1))
else
    out="$(node --check "$eslint_src" 2>&1)" && rc=0 || rc=$?
    check "eslint: config parses with node --check" [ "$rc" -eq 0 ]

    out="$(node --input-type=module -e '
import { pathToFileURL } from "node:url";
const cfg = (await import(pathToFileURL(process.argv[1]).href)).default;
const feat = cfg.find((entry) => entry.name === "owo/features-depend-only-on-core");
const sibling = cfg.find((entry) => entry.name === "owo/features-no-relative-sibling-escape");
const crit = cfg.find((entry) => entry.name === "owo/critical-path-stays-pure");
if (!feat || !sibling || !crit) {
  console.error("missing named configs");
  process.exit(1);
}
const featFiles = (sibling.files || []).join(" ");
if (!featFiles.includes("src/features/*/*.")) {
  console.error("feature glob must be src/features/*/* to avoid nested intra-feature false positives");
  process.exit(1);
}
const patterns = JSON.stringify(sibling.rules["no-restricted-imports"]);
for (const needle of ["../*", "../**", "!../../core", "!../../core/**"]) {
  if (!patterns.includes(needle)) {
    console.error("missing sibling-feature pattern " + needle);
    process.exit(1);
  }
}
const syntax = JSON.stringify(crit.rules["no-restricted-syntax"]);
for (const needle of ["process.env", "process.exit", "setTimeout", "setInterval", "performance.now"]) {
  if (!syntax.includes(needle) && !JSON.stringify(crit).includes(needle)) {
    console.error("missing critical-path selector " + needle);
    process.exit(1);
  }
}
const all = JSON.stringify(cfg);
if (!all.includes("require") || !all.includes("ImportExpression")) {
  console.error("missing require() or dynamic import() ban");
  process.exit(1);
}
console.log("eslint selectors ok");
' "$eslint_src" 2>&1)" && rc=0 || rc=$?
    check "eslint: sibling, require/import, and critical-path selectors present" [ "$rc" -eq 0 ]
fi

# --- clippy.toml ---
toml_python=""
if toml_python="$(find_tomllib_python)"; then
    out="$("$toml_python" - "$clippy_src" <<'PY'
import sys
import tomllib

path = sys.argv[1]
with open(path, "rb") as fh:
    data = tomllib.load(fh)

required_methods = {
    "std::time::SystemTime::now",
    "std::time::Instant::now",
    "std::env::var",
    "std::env::var_os",
    "std::env::vars",
    "std::env::vars_os",
    "std::env::set_var",
    "std::env::remove_var",
    "std::process::exit",
    "std::thread::sleep",
}
methods = data.get("disallowed-methods") or []
types = data.get("disallowed-types") or []
found = set()
for entry in list(methods) + list(types):
    if not isinstance(entry, dict):
        raise SystemExit("clippy.toml entries must be tables with path and reason")
    reason = str(entry.get("reason") or "")
    path_name = str(entry.get("path") or "")
    if "PROG-102" not in reason:
        raise SystemExit("%s is missing a PROG-102 replacement reason" % path_name)
    found.add(path_name)
missing = sorted(required_methods - found)
if missing:
    raise SystemExit("missing disallowed-methods: " + ", ".join(missing))
print("clippy.toml ok")
PY
    )" && rc=0 || rc=$?
    check "clippy: tomllib validates methods and PROG-102 reasons" [ "$rc" -eq 0 ]
else
    echo "FAIL  no Python interpreter with tomllib for clippy.toml validation"
    failure_count=$((failure_count + 1))
fi

echo ""
if [ "$failure_count" -eq 0 ]; then
    echo "all checks passed"
    exit 0
else
    echo "$failure_count check(s) failed" >&2
    exit 1
fi

#!/bin/bash
set -euo pipefail
# Standalone fixture test suite for templates/repo/check-unit-graph.py (PROG-037).
# Bash 3.2 compatible. Override interpreter via PYTHON=/usr/bin/python3.

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
checker="$script_dir/check-unit-graph.py"
python_bin="${PYTHON:-python3}"

scratch_dir="$(mktemp -d)"
trap 'rm -rf "$scratch_dir"' EXIT

failure_count=0

check() {
    local description="$1"
    shift
    if "$@"; then
        echo "ok    $description"
    else
        echo "FAIL  $description"
        failure_count=$((failure_count + 1))
    fi
}

contains() {
    printf '%s' "$1" | grep -qF -- "$2"
}

run_checker() {
    "$python_bin" "$checker" "$@"
}

remediation="-> route cross-unit calls through a seam or shared core (PROG-037)"

# ---------------------------------------------------------------------------
# 1. Python fixtures
# ---------------------------------------------------------------------------

py_clean="$scratch_dir/py-clean/units"
mkdir -p "$py_clean/core" "$py_clean/alpha" "$py_clean/beta"
cat > "$py_clean/core/__init__.py" <<'EOF'
EOF
cat > "$py_clean/core/types.py" <<'EOF'
VALUE = 1
EOF
cat > "$py_clean/alpha/__init__.py" <<'EOF'
EOF
cat > "$py_clean/alpha/helper.py" <<'EOF'
def ok():
    return True
EOF
cat > "$py_clean/alpha/service.py" <<'EOF'
import core.types
from ..core import types
from .helper import ok
EOF
cat > "$py_clean/beta/__init__.py" <<'EOF'
EOF
cat > "$py_clean/beta/handler.py" <<'EOF'
from core import types
import units.core.types
EOF

set +e
out="$(run_checker --lang python --units "$py_clean" --core core 2>&1)"
rc=$?
set -e
check "python: clean core-only fixture exits 0" [ "$rc" -eq 0 ]

# Python sibling imports (absolute, relative, and prefixed)
py_sibling="$scratch_dir/py-sibling/units"
mkdir -p "$py_sibling/core" "$py_sibling/alpha" "$py_sibling/beta" "$py_sibling/gamma"
printf '' > "$py_sibling/core/__init__.py"
printf '' > "$py_sibling/alpha/__init__.py"
printf '' > "$py_sibling/beta/__init__.py"
printf '' > "$py_sibling/gamma/__init__.py"
cat > "$py_sibling/alpha/service.py" <<'EOF'
import beta.handler
EOF
cat > "$py_sibling/beta/handler.py" <<'EOF'
from ..gamma import api
EOF
cat > "$py_sibling/gamma/api.py" <<'EOF'
from units.alpha import service
EOF

set +e
out="$(run_checker --lang python --units "$py_sibling" --core core 2>&1)"
rc=$?
set -e
check "python: sibling-import fixture exits nonzero" [ "$rc" -ne 0 ]
check "python: sibling-import output includes PROG-037 remediation hint" contains "$out" "$remediation"
check "python: sibling-import catches absolute import alpha->beta" contains "$out" "alpha/service.py:1"
check "python: sibling-import catches relative import beta->gamma" contains "$out" "beta/handler.py:1"
check "python: sibling-import catches prefixed import gamma->alpha" contains "$out" "gamma/api.py:1"

# Python cycle between core units (no non-core edges, pure cycle)
py_core_cycle="$scratch_dir/py-core-cycle/units"
mkdir -p "$py_core_cycle/core_a" "$py_core_cycle/core_b"
printf '' > "$py_core_cycle/core_a/__init__.py"
printf '' > "$py_core_cycle/core_b/__init__.py"
cat > "$py_core_cycle/core_a/mod.py" <<'EOF'
import core_b.mod
EOF
cat > "$py_core_cycle/core_b/mod.py" <<'EOF'
import core_a.mod
EOF

set +e
out="$(run_checker --lang python --units "$py_core_cycle" --core core_a,core_b 2>&1)"
rc=$?
set -e
check "python: core-unit cycle fixture exits nonzero" [ "$rc" -ne 0 ]
check "python: core-unit cycle output includes PROG-037 remediation hint" contains "$out" "$remediation"
check "python: core-unit cycle output names cycle" contains "$out" "cycle"

# Python core depending on non-core unit
py_core_to_unit="$scratch_dir/py-core-to-unit/units"
mkdir -p "$py_core_to_unit/core" "$py_core_to_unit/alpha"
printf '' > "$py_core_to_unit/core/__init__.py"
printf '' > "$py_core_to_unit/alpha/__init__.py"
cat > "$py_core_to_unit/core/mod.py" <<'EOF'
from alpha import mod
EOF
printf '' > "$py_core_to_unit/alpha/mod.py"

set +e
out="$(run_checker --lang python --units "$py_core_to_unit" --core core 2>&1)"
rc=$?
set -e
check "python: core depending on non-core unit exits nonzero" [ "$rc" -ne 0 ]
check "python: core depending on non-core unit includes PROG-037 hint" contains "$out" "$remediation"

# Python syntax error fails loudly
py_syntax="$scratch_dir/py-syntax/units"
mkdir -p "$py_syntax/core" "$py_syntax/alpha"
printf 'def broken(:\n' > "$py_syntax/alpha/bad.py"
printf '' > "$py_syntax/core/__init__.py"

set +e
out="$(run_checker --lang python --units "$py_syntax" --core core 2>&1)"
rc=$?
set -e
check "python: syntax error exits nonzero" [ "$rc" -ne 0 ]

# CLI validation errors
set +e
out="$(run_checker --lang python --units "$scratch_dir/does-not-exist" --core core 2>&1)"
rc=$?
set -e
check "cli: missing --units dir exits nonzero" [ "$rc" -ne 0 ]

# ---------------------------------------------------------------------------
# 2. Rust workspace fixtures
# ---------------------------------------------------------------------------

if ! command -v cargo >/dev/null 2>&1; then
    echo "FAIL  cargo is required to run rust-workspace fixtures"
    failure_count=$((failure_count + 1))
else
    write_crate() {
        local dir="$1"
        local name="$2"
        local deps="$3"
        mkdir -p "$dir/src"
        cat > "$dir/Cargo.toml" <<EOF
[package]
name = "$name"
version = "0.1.0"
edition = "2021"

$deps
EOF
        printf 'pub fn ping() {}\n' > "$dir/src/lib.rs"
    }

    # Clean Rust workspace (tests hyphen/underscore normalization via --core my_core)
    rs_clean="$scratch_dir/rs-clean"
    mkdir -p "$rs_clean/crates"
    cat > "$rs_clean/Cargo.toml" <<'EOF'
[workspace]
members = ["crates/my-core", "crates/unit-alpha", "crates/unit-beta"]
resolver = "2"
EOF
    write_crate "$rs_clean/crates/my-core" "my-core" ""
    write_crate "$rs_clean/crates/unit-alpha" "unit-alpha" $'[dependencies]\nmy-core = { path = "../my-core" }'
    write_crate "$rs_clean/crates/unit-beta" "unit-beta" $'[dependencies]\nmy-core = { path = "../my-core" }'

    set +e
    out="$(run_checker --lang rust-workspace --units "$rs_clean/crates" --core my_core 2>&1)"
    rc=$?
    set -e
    check "rust-workspace: clean core-only fixture exits 0 (underscore/hyphen normalized)" [ "$rc" -eq 0 ]

    # Rust workspace sibling import
    rs_sibling="$scratch_dir/rs-sibling"
    mkdir -p "$rs_sibling/crates"
    cat > "$rs_sibling/Cargo.toml" <<'EOF'
[workspace]
members = ["crates/my-core", "crates/unit-alpha", "crates/unit-beta"]
resolver = "2"
EOF
    write_crate "$rs_sibling/crates/my-core" "my-core" ""
    write_crate "$rs_sibling/crates/unit-alpha" "unit-alpha" $'[dependencies]\nmy-core = { path = "../my-core" }\nunit-beta = { path = "../unit-beta" }'
    write_crate "$rs_sibling/crates/unit-beta" "unit-beta" $'[dependencies]\nmy-core = { path = "../my-core" }'

    set +e
    out="$(run_checker --lang rust-workspace --units "$rs_sibling/crates" --core my-core 2>&1)"
    rc=$?
    set -e
    check "rust-workspace: sibling-import fixture exits nonzero" [ "$rc" -ne 0 ]
    check "rust-workspace: sibling-import output includes PROG-037 remediation hint" contains "$out" "$remediation"
    check "rust-workspace: sibling-import output names offending Cargo.toml" contains "$out" "unit-alpha/Cargo.toml:"

    # Rust workspace normal [dependencies] cycle (rejected by cargo metadata itself)
    rs_cycle="$scratch_dir/rs-cycle"
    mkdir -p "$rs_cycle/crates"
    cat > "$rs_cycle/Cargo.toml" <<'EOF'
[workspace]
members = ["crates/my-core", "crates/unit-alpha", "crates/unit-beta"]
resolver = "2"
EOF
    write_crate "$rs_cycle/crates/my-core" "my-core" ""
    write_crate "$rs_cycle/crates/unit-alpha" "unit-alpha" $'[dependencies]\nunit-beta = { path = "../unit-beta" }'
    write_crate "$rs_cycle/crates/unit-beta" "unit-beta" $'[dependencies]\nunit-alpha = { path = "../unit-alpha" }'

    set +e
    out="$(run_checker --lang rust-workspace --units "$rs_cycle/crates" --core my-core 2>&1)"
    rc=$?
    set -e
    check "rust-workspace: normal dependency cycle fixture exits nonzero" [ "$rc" -ne 0 ]
    check "rust-workspace: normal dependency cycle includes PROG-037 remediation hint" contains "$out" "$remediation"

    # Rust workspace dev-dependency cycle between core units (cargo metadata succeeds, checker catches cycle)
    rs_dev_cycle="$scratch_dir/rs-dev-cycle"
    mkdir -p "$rs_dev_cycle/crates"
    cat > "$rs_dev_cycle/Cargo.toml" <<'EOF'
[workspace]
members = ["crates/core-a", "crates/core-b"]
resolver = "2"
EOF
    write_crate "$rs_dev_cycle/crates/core-a" "core-a" $'[dependencies]\ncore-b = { path = "../core-b" }'
    write_crate "$rs_dev_cycle/crates/core-b" "core-b" $'[dev-dependencies]\ncore-a = { path = "../core-a" }'

    set +e
    out="$(run_checker --lang rust-workspace --units "$rs_dev_cycle/crates" --core core_a,core_b 2>&1)"
    rc=$?
    set -e
    check "rust-workspace: dev-dependency cycle between core units exits nonzero" [ "$rc" -ne 0 ]
    check "rust-workspace: dev-dependency cycle includes PROG-037 remediation hint" contains "$out" "$remediation"
    check "rust-workspace: dev-dependency cycle names cycle" contains "$out" "cycle"
fi

echo ""
if [ "$failure_count" -eq 0 ]; then
    echo "all checks passed ($python_bin)"
    exit 0
else
    echo "$failure_count check(s) failed ($python_bin)" >&2
    exit 1
fi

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
out=""
rc=0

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
    case "$1" in
        *"$2"*) return 0 ;;
        *) return 1 ;;
    esac
}

run_checker() {
    out="$("$python_bin" "$checker" "$@" 2>&1)" && rc=0 || rc=$?
}

remediation="-> route cross-unit calls through a seam or shared core (PROG-037)"

py_clean="$scratch_dir/py-clean/units"
mkdir -p "$py_clean/core" "$py_clean/alpha" "$py_clean/beta"
printf '' > "$py_clean/core/__init__.py"
printf 'VALUE = 1\n' > "$py_clean/core/types.py"
printf '' > "$py_clean/alpha/__init__.py"
cat > "$py_clean/alpha/helper.py" <<'EOF'
def ok():
    return True
EOF
cat > "$py_clean/alpha/service.py" <<'EOF'
import core.types
from ..core import types
from .helper import ok
EOF
printf '' > "$py_clean/beta/__init__.py"
cat > "$py_clean/beta/handler.py" <<'EOF'
from core import types
import units.core.types
EOF

run_checker --lang python --units "$py_clean" --core core
check "python: clean core-only fixture exits 0" [ "$rc" -eq 0 ]

py_sibling="$scratch_dir/py-sibling/myapp/units"
mkdir -p "$py_sibling/core" "$py_sibling/alpha" "$py_sibling/beta" "$py_sibling/gamma" "$py_sibling/delta"
printf '' > "$scratch_dir/py-sibling/myapp/__init__.py"
printf '' > "$py_sibling/__init__.py"
printf '' > "$py_sibling/core/__init__.py"
printf '' > "$py_sibling/alpha/__init__.py"
printf '' > "$py_sibling/beta/__init__.py"
printf '' > "$py_sibling/gamma/__init__.py"
printf '' > "$py_sibling/delta/__init__.py"
printf 'import beta.handler\n' > "$py_sibling/alpha/service.py"
printf 'from ..gamma import api\n' > "$py_sibling/beta/handler.py"
printf 'from myapp.units.alpha import service\n' > "$py_sibling/gamma/api.py"
printf 'from ...units import alpha\n' > "$py_sibling/delta/view.py"

run_checker --lang python --units "$py_sibling" --core core
check "python: sibling-import fixture exits nonzero" [ "$rc" -ne 0 ]
check "python: sibling-import output includes PROG-037 remediation hint" contains "$out" "$remediation"
check "python: sibling-import catches absolute import alpha->beta" contains "$out" "alpha/service.py:1"
check "python: sibling-import catches relative import beta->gamma" contains "$out" "beta/handler.py:1"
check "python: sibling-import catches multi-segment prefixed import gamma->alpha" contains "$out" "gamma/api.py:1"
check "python: sibling-import catches parent-relative import delta->alpha" contains "$out" "delta/view.py:1"

# Two core units with no non-core edges isolate cycle detection from sibling-import checks.
py_core_cycle="$scratch_dir/py-core-cycle/units"
mkdir -p "$py_core_cycle/core_a" "$py_core_cycle/core_b"
printf '' > "$py_core_cycle/core_a/__init__.py"
printf '' > "$py_core_cycle/core_b/__init__.py"
printf 'import core_b.mod\n' > "$py_core_cycle/core_a/mod.py"
printf 'import core_a.mod\n' > "$py_core_cycle/core_b/mod.py"

run_checker --lang python --units "$py_core_cycle" --core core_a,core_b
check "python: core-unit cycle fixture exits nonzero" [ "$rc" -ne 0 ]
check "python: core-unit cycle output includes PROG-037 remediation hint" contains "$out" "$remediation"
check "python: core-unit cycle output names cycle" contains "$out" "cycle"

py_core_to_unit="$scratch_dir/py-core-to-unit/units"
mkdir -p "$py_core_to_unit/core" "$py_core_to_unit/alpha"
printf '' > "$py_core_to_unit/core/__init__.py"
printf '' > "$py_core_to_unit/alpha/__init__.py"
printf 'from alpha import mod\n' > "$py_core_to_unit/core/mod.py"
printf '' > "$py_core_to_unit/alpha/mod.py"

run_checker --lang python --units "$py_core_to_unit" --core core
check "python: core depending on non-core unit exits nonzero" [ "$rc" -ne 0 ]
check "python: core depending on non-core unit includes PROG-037 hint" contains "$out" "$remediation"

py_syntax="$scratch_dir/py-syntax/units"
mkdir -p "$py_syntax/core" "$py_syntax/alpha"
printf 'def broken(:\n' > "$py_syntax/alpha/bad.py"
printf '' > "$py_syntax/core/__init__.py"

run_checker --lang python --units "$py_syntax" --core core
check "python: syntax error exits nonzero" [ "$rc" -ne 0 ]

run_checker --lang python --units "$scratch_dir/does-not-exist" --core core
check "cli: missing --units dir exits nonzero" [ "$rc" -ne 0 ]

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

    run_checker --lang rust-workspace --units "$rs_clean/crates" --core my_core
    check "rust-workspace: clean core-only fixture exits 0 (underscore/hyphen normalized)" [ "$rc" -eq 0 ]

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

    run_checker --lang rust-workspace --units "$rs_sibling/crates" --core my-core
    check "rust-workspace: sibling-import fixture exits nonzero" [ "$rc" -ne 0 ]
    check "rust-workspace: sibling-import output includes PROG-037 remediation hint" contains "$out" "$remediation"
    check "rust-workspace: sibling-import output names offending Cargo.toml" contains "$out" "unit-alpha/Cargo.toml:"

    # Cargo itself rejects normal [dependencies] cycles; verify we still emit the PROG-037 hint.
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

    run_checker --lang rust-workspace --units "$rs_cycle/crates" --core my-core
    check "rust-workspace: normal dependency cycle fixture exits nonzero" [ "$rc" -ne 0 ]
    check "rust-workspace: normal dependency cycle includes PROG-037 remediation hint" contains "$out" "$remediation"

    # Cargo allows dev-dependency cycles, so this exercises the checker's own cycle detector.
    rs_dev_cycle="$scratch_dir/rs-dev-cycle"
    mkdir -p "$rs_dev_cycle/crates"
    cat > "$rs_dev_cycle/Cargo.toml" <<'EOF'
[workspace]
members = ["crates/core-a", "crates/core-b"]
resolver = "2"
EOF
    write_crate "$rs_dev_cycle/crates/core-a" "core-a" $'[dependencies]\ncore-b = { path = "../core-b" }'
    write_crate "$rs_dev_cycle/crates/core-b" "core-b" $'[dev-dependencies]\ncore-a = { path = "../core-a" }'

    run_checker --lang rust-workspace --units "$rs_dev_cycle/crates" --core core_a,core_b
    check "rust-workspace: dev-dependency cycle between core units exits nonzero" [ "$rc" -ne 0 ]
    check "rust-workspace: dev-dependency cycle includes PROG-037 remediation hint" contains "$out" "$remediation"
    check "rust-workspace: dev-dependency cycle names cycle" contains "$out" "cycle"
fi

confine_hint="confine third-party dependency"
py_confine_clean="$scratch_dir/py-confine-clean/units"
mkdir -p "$py_confine_clean/core" "$py_confine_clean/owner" "$py_confine_clean/other"
printf '' > "$py_confine_clean/core/__init__.py"
printf '' > "$py_confine_clean/owner/__init__.py"
printf '' > "$py_confine_clean/other/__init__.py"
printf 'import requests\n' > "$py_confine_clean/owner/client.py"
printf 'from core import types\n' > "$py_confine_clean/other/handler.py"
printf 'VALUE = 1\n' > "$py_confine_clean/core/types.py"

run_checker --lang python --units "$py_confine_clean" --core core --confine requests=owner
check "python: confined owner import exits 0" [ "$rc" -eq 0 ]

py_confine_bad="$scratch_dir/py-confine-bad/units"
mkdir -p "$py_confine_bad/core" "$py_confine_bad/owner" "$py_confine_bad/other"
printf '' > "$py_confine_bad/core/__init__.py"
printf '' > "$py_confine_bad/owner/__init__.py"
printf '' > "$py_confine_bad/other/__init__.py"
printf 'import requests\n' > "$py_confine_bad/owner/client.py"
printf 'import requests\n' > "$py_confine_bad/other/handler.py"

run_checker --lang python --units "$py_confine_bad" --core core --confine requests=owner
check "python: unconfined third-party import exits nonzero" [ "$rc" -ne 0 ]
check "python: unconfined import includes confine remediation" contains "$out" "$confine_hint"
check "python: unconfined import names requests" contains "$out" "requests"

run_checker --json --lang python --units "$py_clean" --core core
check "json: python clean exits 0" [ "$rc" -eq 0 ]
check "json: python clean ok true" contains "$out" '"ok": true'
check "json: python clean names rule" contains "$out" '"rule"'

run_checker --json --lang python --units "$py_confine_bad" --core core --confine requests=owner
check "json: python confine breach exits nonzero" [ "$rc" -ne 0 ]
check "json: python confine breach has violations" contains "$out" '"violations"'
check "json: python confine breach has remediation_hint" contains "$out" '"remediation_hint"'

run_checker --json --lang python --units "$scratch_dir/does-not-exist" --core core
check "json: missing units exits 2" [ "$rc" -eq 2 ]
check "json: missing units ok false" contains "$out" '"ok": false'
check "json: missing units has error object" contains "$out" '"error"'

if command -v cargo >/dev/null 2>&1; then
    rs_confine="$scratch_dir/rs-confine"
    mkdir -p "$rs_confine/crates"
    cat > "$rs_confine/Cargo.toml" <<'EOF'
[workspace]
members = ["crates/my-core", "crates/owner", "crates/other"]
resolver = "2"
EOF
    write_crate "$rs_confine/crates/my-core" "my-core" ""
    write_crate "$rs_confine/crates/owner" "owner" $'[dependencies]\nmy-core = { path = "../my-core" }\nserde = "1"'
    write_crate "$rs_confine/crates/other" "other" $'[dependencies]\nmy-core = { path = "../my-core" }'

    run_checker --lang rust-workspace --units "$rs_confine/crates" --core my-core --confine serde=owner
    check "rust-workspace: confined serde owner exits 0" [ "$rc" -eq 0 ]

    write_crate "$rs_confine/crates/other" "other" $'[dependencies]\nmy-core = { path = "../my-core" }\nserde = "1"'
    run_checker --lang rust-workspace --units "$rs_confine/crates" --core my-core --confine serde=owner
    check "rust-workspace: unconfined serde in other crate exits nonzero" [ "$rc" -ne 0 ]
    check "rust-workspace: unconfined serde includes confine remediation" contains "$out" "$confine_hint"

    run_checker --json --lang rust-workspace --units "$rs_clean/crates" --core my_core
    check "json: rust clean exits 0" [ "$rc" -eq 0 ]
    check "json: rust clean ok true" contains "$out" '"ok": true'
fi

echo ""
if [ "$failure_count" -eq 0 ]; then
    echo "all checks passed ($python_bin)"
    exit 0
else
    echo "$failure_count check(s) failed ($python_bin)" >&2
    exit 1
fi

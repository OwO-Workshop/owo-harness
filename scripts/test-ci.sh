#!/bin/bash
set -euo pipefail
# Regression tests for scripts/ci.sh (Python AST bare-except gate, CLI flags, Cargo clippy lints).
# Uses mktemp -d (honoring TMPDIR) so the host is never touched.

script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$script_dir/.." && pwd)"
ci_script="$repo_root/scripts/ci.sh"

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

cat >"$scratch_dir/bare_except.py" <<'EOF'
def f():
    try:
        return 1
    except:
        return 0
EOF

cat >"$scratch_dir/nested_bare_except.py" <<'EOF'
class C:
    def m(self):
        try:
            try:
                return 1
            except ValueError:
                return 2
        except:
            return 3
EOF

cat >"$scratch_dir/typed_except.py" <<'EOF'
# comment mentioning except: must not trigger AST check
LITERAL = "except:"

def f():
    try:
        return int("x")
    except ValueError:
        return 0
    except (OSError, KeyError):
        return -1
EOF

cat >"$scratch_dir/syntax_error.py" <<'EOF'
def broken(
    return 1
EOF

check_bare_except_fails() {
    local out rc
    set +e
    out="$(bash "$ci_script" --check-python "$scratch_dir/bare_except.py" 2>&1)"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q "bare_except.py:4"
}

check_nested_bare_except_fails() {
    local out rc
    set +e
    out="$(bash "$ci_script" --check-python "$scratch_dir/nested_bare_except.py" 2>&1)"
    rc=$?
    set -e
    [ "$rc" -ne 0 ] && printf '%s\n' "$out" | grep -q "nested_bare_except.py:8"
}

check_typed_except_passes() {
    bash "$ci_script" --check-python "$scratch_dir/typed_except.py" >/dev/null 2>&1
}

check_syntax_error_fails() {
    ! bash "$ci_script" --check-python "$scratch_dir/syntax_error.py" >/dev/null 2>&1
}

check_help_flag() {
    local out
    out="$(bash "$ci_script" --help 2>&1)"
    printf '%s\n' "$out" | grep -q -- "--check" && printf '%s\n' "$out" | grep -q -- "--fix"
}

check_unknown_flag_fails() {
    ! bash "$ci_script" --not-a-real-flag >/dev/null 2>&1
}

check_cargo_clippy_lints() {
    local manifest="$1"
    python3 - "$manifest" <<'PY'
import re
import sys

path = sys.argv[1]
in_clippy = False
clippy = {}
with open(path, "r", encoding="utf-8") as fh:
    for raw_line in fh:
        line = raw_line.split("#", 1)[0].strip()
        if not line:
            continue
        if line.startswith("[") and line.endswith("]"):
            in_clippy = line == "[lints.clippy]"
            continue
        if in_clippy:
            match = re.match(r'^([A-Za-z0-9_-]+)\s*=\s*"([^"]+)"$', line)
            if match:
                clippy[match.group(1)] = match.group(2)

for lint in ("unwrap_used", "expect_used", "panic"):
    if clippy.get(lint) != "deny":
        print(f"{path}: [lints.clippy].{lint} != 'deny' (got {clippy.get(lint)!r})", file=sys.stderr)
        sys.exit(1)
PY
}

check "Python AST gate rejects bare except:" check_bare_except_fails
check "Python AST gate rejects nested bare except:" check_nested_bare_except_fails
check "Python AST gate allows typed except and string/comment literals" check_typed_except_passes
check "Python AST gate fails loudly on syntax error" check_syntax_error_fails
check "scripts/ci.sh --help documents --check and --fix" check_help_flag
check "scripts/ci.sh rejects unknown flags" check_unknown_flag_fails
check "scripts/ci.sh invokes test-check-unit-graph.sh" grep -qF "templates/repo/test-check-unit-graph.sh" "$ci_script"
check "scripts/ci.sh runs shellcheck on production scripts" grep -qF "shellcheck -S warning" "$ci_script"
check "tools/monitor/Cargo.toml denies unwrap_used, expect_used, and panic" check_cargo_clippy_lints "$repo_root/tools/monitor/Cargo.toml"
check "tools/control-panel/Cargo.toml denies unwrap_used, expect_used, and panic" check_cargo_clippy_lints "$repo_root/tools/control-panel/Cargo.toml"

if [ "$failure_count" -ne 0 ]; then
    echo "FAILED: $failure_count check(s) failed." >&2
    exit 1
fi
echo "ALL CHECKS PASSED."

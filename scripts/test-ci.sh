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
check "scripts/ci.sh runs templates/repo/test-repo-templates.sh" grep -qF "templates/repo/test-repo-templates.sh" "$ci_script"
check "scripts/ci.sh runs tools/ticket/test-audit-metrics.sh" grep -qF "tools/ticket/test-audit-metrics.sh" "$ci_script"
check "scripts/ci.sh ShellChecks skills/agent-fuzzing/draw.sh" grep -qF "skills/agent-fuzzing/draw.sh" "$ci_script"

write_json() {
    local path="$1"
    shift
    printf '%s\n' "$@" >"$path"
}

check_schema_allof_fails() {
    local schema="$scratch_dir/allof.schema.json"
    local manifest="$scratch_dir/allof.json"
    write_json "$schema" '{"type":"object","allOf":[{"required":["service_id"]},{"required":["version"]}]}'
    write_json "$manifest" '{"service_id":"allof"}'
    ! python3 "$repo_root/scripts/validate-component-manifest.py" "$manifest" "$schema" >/dev/null 2>&1
}

check_schema_if_then_fails() {
    local schema="$scratch_dir/ifthen.schema.json"
    local manifest="$scratch_dir/ifthen.json"
    write_json "$schema" '{"type":"object","if":{"required":["transport"]},"then":{"required":["executable_rel"]}}'
    write_json "$manifest" '{"service_id":"ifthen","transport":"owod"}'
    ! python3 "$repo_root/scripts/validate-component-manifest.py" "$manifest" "$schema" >/dev/null 2>&1
}

check_schema_if_else_passes() {
    local schema="$scratch_dir/ifelse.schema.json"
    local manifest="$scratch_dir/ifelse.json"
    write_json "$schema" '{"type":"object","if":{"required":["transport"]},"then":{"required":["executable_rel"]},"else":{"required":["service_id"]}}'
    write_json "$manifest" '{"service_id":"ifelse"}'
    python3 "$repo_root/scripts/validate-component-manifest.py" "$manifest" "$schema" >/dev/null 2>&1
}

check_schema_pattern_properties_fails() {
    local schema="$scratch_dir/pattern.schema.json"
    local manifest="$scratch_dir/pattern.json"
    write_json "$schema" '{"type":"object","properties":{"service_id":{"type":"string"}},"patternProperties":{"^x-":{"type":"integer"}},"additionalProperties":false}'
    write_json "$manifest" '{"service_id":"pattern","x-count":"nope"}'
    ! python3 "$repo_root/scripts/validate-component-manifest.py" "$manifest" "$schema" >/dev/null 2>&1
}

check_schema_pattern_properties_allows_match() {
    local schema="$scratch_dir/pattern-ok.schema.json"
    local manifest="$scratch_dir/pattern-ok.json"
    write_json "$schema" '{"type":"object","properties":{"service_id":{"type":"string"}},"patternProperties":{"^x-":{"type":"integer"}},"additionalProperties":false}'
    write_json "$manifest" '{"service_id":"pattern-ok","x-count":3}'
    python3 "$repo_root/scripts/validate-component-manifest.py" "$manifest" "$schema" >/dev/null 2>&1
}

check_missing_config_schema_rel_fails() {
    local schema="$scratch_dir/cfg.schema.json"
    local manifest="$scratch_dir/cfg.json"
    write_json "$schema" '{"type":"object"}'
    write_json "$manifest" '{"service_id":"cfg","config_schema_rel":"share/owo/schemas/v1/missing.schema.json"}'
    ! python3 "$repo_root/scripts/validate-component-manifest.py" "$manifest" "$schema" >/dev/null 2>&1
}

check_real_manifest_passes() {
    python3 "$repo_root/scripts/validate-component-manifest.py" >/dev/null
}

copy_invariant_fixture() {
    local fixture="$1"
    mkdir -p "$fixture"
    tar -C "$repo_root" --exclude .git -cf - . | tar -C "$fixture" -xf -
    git -C "$fixture" init -q
    git -C "$fixture" add -A
    git -C "$fixture" -c user.name=test -c user.email=test@localhost commit -q -m fixture
}

check_broken_link_fails() {
    local fixture="$scratch_dir/link-fixture"
    copy_invariant_fixture "$fixture"
    printf '\nSee [missing](guides/nope.md)\n' >>"$fixture/rules/AGENTS.md"
    ! TEST_CONTEXT_DIET_ROOT="$fixture" bash "$repo_root/scripts/test-context-diet.sh" --invariants-only >/dev/null 2>&1
}

check_duplicate_rule_055_fails() {
    local fixture="$scratch_dir/rule-fixture"
    copy_invariant_fixture "$fixture"
    printf '\n**RULE-055 - Use Figma MCP for design**\n' >>"$fixture/guides/programming.md"
    ! TEST_CONTEXT_DIET_ROOT="$fixture" bash "$repo_root/scripts/test-context-diet.sh" --invariants-only >/dev/null 2>&1
}

check_clean_invariant_fixture_passes() {
    local fixture="$scratch_dir/clean-fixture"
    copy_invariant_fixture "$fixture"
    TEST_CONTEXT_DIET_ROOT="$fixture" bash "$repo_root/scripts/test-context-diet.sh" --invariants-only >/dev/null 2>&1
}

check_mcp_65_char_name_fails() {
    local tools="$scratch_dir/tools.rs"
    cat >"$tools" <<'EOF'
name: "owo_harness_this_name_is_way_too_long_for_the_mcp_cap_xx".to_string(),
description: "short".to_string(),
EOF
    ! MCP_TOOLS_RS="$tools" bash -c '
        python3 - "$1" <<'"'"'PY'"'"'
import os, re, sys
path = os.environ["MCP_TOOLS_RS"]
text = open(path, encoding="utf-8").read()
pairs = re.findall(r"name:\s*\"([^\"]+)\"\.to_string\(\),\s*description:\s*\"([^\"]+)\"\.to_string\(\)", text)
assert pairs
for name, desc in pairs:
    prefixed = "mcp__owo__" + name
    assert len(name) <= 64 and len(prefixed) <= 64
    desc_bytes = len(desc.encode("utf-8"))
    assert desc_bytes <= 160
PY
    ' _ "$tools" >/dev/null 2>&1
}

check "Draft 2020-12 allOf rejects a missing required field" check_schema_allof_fails
check "Draft 2020-12 if/then rejects a missing then field" check_schema_if_then_fails
check "Draft 2020-12 if/else accepts the else branch" check_schema_if_else_passes
check "patternProperties rejects a mistyped patterned field" check_schema_pattern_properties_fails
check "patternProperties allows a matching key under additionalProperties false" check_schema_pattern_properties_allows_match
check "missing config_schema_rel file fails closed" check_missing_config_schema_rel_fails
check "real harness.json still validates" check_real_manifest_passes
check "clean Wave 3 invariant fixture still passes" check_clean_invariant_fixture_passes
check "broken Markdown link fails the Wave 3 invariant checker" check_broken_link_fails
check "duplicate RULE-055 header fails the Wave 3 invariant checker" check_duplicate_rule_055_fails
check "65-char MCP tool name fails the 64-char cap" check_mcp_65_char_name_fails

if [ "$failure_count" -ne 0 ]; then
    echo "FAILED: $failure_count check(s) failed." >&2
    exit 1
fi
echo "ALL CHECKS PASSED."

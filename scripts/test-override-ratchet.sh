#!/bin/bash
set -euo pipefail
# Unit tests for scripts/check-override-ratchet.py (ADR-0001).

script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$script_dir/.." && pwd)"
checker="$repo_root/scripts/check-override-ratchet.py"

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/test-override-ratchet.XXXXXX")"
live_sync_bak=""
live_logging_bak=""
restore_live_files() {
    if [ -n "$live_sync_bak" ] && [ -f "$live_sync_bak" ]; then
        cp "$live_sync_bak" "$repo_root/libexec/owo-sync"
    fi
    if [ -n "$live_logging_bak" ] && [ -f "$live_logging_bak" ]; then
        cp "$live_logging_bak" "$repo_root/tools/monitor/src/logging.rs"
    fi
}
trap 'restore_live_files; rm -rf -- "$tmp_dir"' EXIT

make_fixture() {
    local root="$1"
    mkdir -p "$root/tools/monitor/src" "$root/scripts" "$root/tools/artifact"
    printf 'fn main() {}\n' > "$root/tools/monitor/src/main.rs"
    printf '#!/bin/bash\nexec python3 -c '\''\nprint("hi")\n'\''\n' > "$root/scripts/secret-guard.sh"
    printf '#!/bin/bash\nexec python3 lib/git_guard.py\n' > "$root/scripts/git-guard.sh"
    printf '#!/bin/bash\n_parse_toml() {\n  echo ok\n}\n' > "$root/tools/artifact/artifact.sh"
    cat > "$root/scripts/override-ceiling.json" <<'JSON'
{
  "monitor_main_path": "tools/monitor/src/main.rs",
  "max_monitor_main_loc": 1,
  "inline_python_guard_paths": [
    "scripts/secret-guard.sh",
    "scripts/git-guard.sh"
  ],
  "max_inline_python_guard_loc": 1,
  "hand_rolled_toml_parser_allowlist": [
    "tools/artifact/artifact.sh"
  ]
}
JSON
}

# 1. Passing baseline fixture
fx_ok="$tmp_dir/ok"
make_fixture "$fx_ok"
out="$(python3 "$checker" --repo-root "$fx_ok")"
printf '%s\n' "$out" | grep -q 'override-ratchet ok: monitor_main=1/1, inline_py_guards=1/1, toml_parsers=1/1'

# 2. Ceiling breach fails closed
fx_breach="$tmp_dir/breach"
make_fixture "$fx_breach"
printf 'fn extra() {}\n' >> "$fx_breach/tools/monitor/src/main.rs"
if python3 "$checker" --repo-root "$fx_breach" >/dev/null 2>&1; then
    echo "FAIL: expected monitor_main ceiling breach to fail" >&2
    exit 1
fi

# 3. Unallowlisted hand-rolled TOML parser fails closed (including evasive names)
for fn_decl in \
    'fn strip_toml_comment(s: &str) -> &str { s }' \
    'fn strip_inline_comment(s: &str) -> &str { s }' \
    'fn extract_custom_toml(s: &str) -> &str { s }' \
    'fn extract_logging_settings(s: &str) -> &str { s }'; do
    fx_toml="$tmp_dir/toml-$$-${RANDOM:-0}"
    make_fixture "$fx_toml"
    printf '%s\n' "$fn_decl" > "$fx_toml/tools/monitor/src/extra.rs"
    if python3 "$checker" --repo-root "$fx_toml" >/dev/null 2>&1; then
        echo "FAIL: expected unallowlisted TOML parser to fail: $fn_decl" >&2
        exit 1
    fi
done

# 4. tomllib-based shell parser is NOT flagged and triggers ratchet-down hint
fx_hint="$tmp_dir/hint"
make_fixture "$fx_hint"
printf '#!/bin/bash\n_parse_toml() {\n  python3 -c "import tomllib"\n}\n' > "$fx_hint/tools/artifact/artifact.sh"
out="$(python3 "$checker" --repo-root "$fx_hint")"
printf '%s\n' "$out" | grep -q 'ratchet-down hint: remove `tools/artifact/artifact.sh`'

# 5. Live repo passes against its own ceiling file
python3 "$checker" --repo-root "$repo_root" >/dev/null

# 6. Injected inline Python in libexec/owo-sync fails closed
live_sync_bak="$tmp_dir/owo-sync.bak"
cp "$repo_root/libexec/owo-sync" "$live_sync_bak"
cat >> "$repo_root/libexec/owo-sync" <<'EOF'

python3 - <<'PY'
print("injected-inline-python")
PY
EOF
if python3 "$checker" --repo-root "$repo_root" >/dev/null 2>&1; then
    echo "FAIL: expected injected libexec/owo-sync inline Python to fail" >&2
    exit 1
fi
cp "$live_sync_bak" "$repo_root/libexec/owo-sync"
live_sync_bak=""

# 7. Injected extract_custom_toml in logging.rs fails closed
live_logging_bak="$tmp_dir/logging.rs.bak"
cp "$repo_root/tools/monitor/src/logging.rs" "$live_logging_bak"
printf '\nfn extract_custom_toml() {}\n' >> "$repo_root/tools/monitor/src/logging.rs"
if python3 "$checker" --repo-root "$repo_root" >/dev/null 2>&1; then
    echo "FAIL: expected injected extract_custom_toml parser to fail" >&2
    exit 1
fi
cp "$live_logging_bak" "$repo_root/tools/monitor/src/logging.rs"
live_logging_bak=""

# 8. Restored live repo still passes
python3 "$checker" --repo-root "$repo_root" >/dev/null

# 9. Smuggled $(cat <<'PY') + python3 -c "$var" fails closed
fx_cat="$tmp_dir/cat-smuggle"
make_fixture "$fx_cat"
mkdir -p "$fx_cat/tools/ticket"
cat > "$fx_cat/tools/ticket/ticket.sh" <<'EOF'
#!/bin/bash
py=$(cat <<'PY'
print("smuggled-cat-heredoc")
print("second-line")
PY
)
python3 -c "$py"
EOF
if python3 "$checker" --repo-root "$fx_cat" >/dev/null 2>&1; then
    echo "FAIL: expected \$(cat <<'PY') smuggling to fail closed" >&2
    exit 1
fi

# 10. Indirect "$py_bin" <<'PY' heredoc fails closed
fx_pybin="$tmp_dir/pybin-smuggle"
make_fixture "$fx_pybin"
cat > "$fx_pybin/tools/artifact/artifact.sh" <<'EOF'
#!/bin/bash
py_bin=python3
"$py_bin" - "$cfg" <<'PY'
print("smuggled-py-bin-heredoc")
print("second-line")
PY
EOF
if python3 "$checker" --repo-root "$fx_pybin" >/dev/null 2>&1; then
    echo "FAIL: expected \"\$py_bin\" <<'PY' smuggling to fail closed" >&2
    exit 1
fi

# 11. Live ticket/artifact scripts report 0 inline Python LOC
python3 - "$repo_root" <<'PY'
import importlib.util
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
spec = importlib.util.spec_from_file_location(
    "check_override_ratchet", root / "scripts" / "check-override-ratchet.py"
)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
for rel in (
    "tools/ticket/ticket.sh",
    "tools/ticket-close/ticket-close.sh",
    "tools/artifact/artifact.sh",
):
    loc = mod.count_inline_python_loc((root / rel).read_text(encoding="utf-8"))
    if loc != 0:
        sys.stderr.write(f"FAIL: {rel} still has {loc} inline Python LOC\n")
        sys.exit(1)
PY

assert_json_contract() {
    local label="$1"
    local expected_exit="$2"
    local payload="$3"
    python3 - "$label" "$expected_exit" "$payload" <<'PY'
import json
import sys

label, expected_exit, payload = sys.argv[1], int(sys.argv[2]), sys.argv[3]
try:
    data = json.loads(payload)
except json.JSONDecodeError as err:
    sys.stderr.write(f"FAIL: {label} --json stdout is not valid JSON: {err}\n")
    sys.exit(1)
required = ("ok", "metrics", "ceilings", "breaches", "hints")
missing = [key for key in required if key not in data]
if missing:
    sys.stderr.write(f"FAIL: {label} --json missing keys {missing}\n")
    sys.exit(1)
if not isinstance(data["metrics"], dict) or not isinstance(data["ceilings"], dict):
    sys.stderr.write(f"FAIL: {label} --json metrics/ceilings must be objects\n")
    sys.exit(1)
if not isinstance(data["breaches"], list) or not isinstance(data["hints"], list):
    sys.stderr.write(f"FAIL: {label} --json breaches/hints must be lists\n")
    sys.exit(1)
for breach in data["breaches"]:
    if not isinstance(breach, dict):
        sys.stderr.write(f"FAIL: {label} breach is not an object\n")
        sys.exit(1)
    for key in ("code", "summary", "cause", "remediation_hint"):
        if key not in breach or not isinstance(breach[key], str) or not breach[key]:
            sys.stderr.write(f"FAIL: {label} breach missing {key}\n")
            sys.exit(1)
if expected_exit == 0:
    if data["ok"] is not True or data["breaches"]:
        sys.stderr.write(f"FAIL: {label} expected ok true and empty breaches\n")
        sys.exit(1)
else:
    if data["ok"] is not False or not data["breaches"]:
        sys.stderr.write(f"FAIL: {label} expected ok false and structured breaches\n")
        sys.exit(1)
PY
}

# 12. --json passing fixture
fx_json_ok="$tmp_dir/json-ok"
make_fixture "$fx_json_ok"
json_ok_out="$(python3 "$checker" --repo-root "$fx_json_ok" --json)"
assert_json_contract "passing fixture" 0 "$json_ok_out"
python3 - "$json_ok_out" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
assert data["metrics"]["monitor_main_loc"] == 1
assert data["ceilings"]["max_monitor_main_loc"] == 1
assert data["hints"] == []
PY

# 13. --json ceiling breach
fx_json_breach="$tmp_dir/json-breach"
make_fixture "$fx_json_breach"
printf 'fn extra() {}\n' >> "$fx_json_breach/tools/monitor/src/main.rs"
set +e
json_breach_out="$(python3 "$checker" --repo-root "$fx_json_breach" --json)"
json_breach_exit=$?
set -e
if [ "$json_breach_exit" -ne 1 ]; then
    echo "FAIL: expected --json ceiling breach to exit 1, got $json_breach_exit" >&2
    exit 1
fi
assert_json_contract "ceiling breach" 1 "$json_breach_out"
python3 - "$json_breach_out" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
assert any(item["code"] == "ceiling_breach" for item in data["breaches"])
PY

# 14. --json ratchet-down hint
fx_json_hint="$tmp_dir/json-hint"
make_fixture "$fx_json_hint"
printf '#!/bin/bash\n_parse_toml() {\n  python3 -c "import tomllib"\n}\n' > "$fx_json_hint/tools/artifact/artifact.sh"
json_hint_out="$(python3 "$checker" --repo-root "$fx_json_hint" --json)"
assert_json_contract "ratchet-down hint" 0 "$json_hint_out"
python3 - "$json_hint_out" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
assert any("tools/artifact/artifact.sh" in hint for hint in data["hints"])
PY

# 15. --json invalid config
fx_json_bad="$tmp_dir/json-bad"
make_fixture "$fx_json_bad"
printf '{not-json\n' > "$fx_json_bad/scripts/override-ceiling.json"
set +e
json_bad_out="$(python3 "$checker" --repo-root "$fx_json_bad" --json)"
json_bad_exit=$?
set -e
if [ "$json_bad_exit" -ne 2 ]; then
    echo "FAIL: expected --json invalid config to exit 2, got $json_bad_exit" >&2
    exit 1
fi
assert_json_contract "invalid config" 2 "$json_bad_out"

# 16. Default human output stays unchanged when --json is omitted
human_ok="$(python3 "$checker" --repo-root "$fx_ok")"
printf '%s\n' "$human_ok" | grep -q 'override-ratchet ok: monitor_main=1/1, inline_py_guards=1/1, toml_parsers=1/1'
if printf '%s\n' "$human_ok" | grep -q '"ok"'; then
    echo "FAIL: default human output must not emit JSON" >&2
    exit 1
fi

# 17. Live repo --json reports ok
live_json="$(python3 "$checker" --repo-root "$repo_root" --json)"
assert_json_contract "live repo" 0 "$live_json"

# 18. main() docstring matches the three enforced checks
if grep -q 'five ADR-0001' "$checker"; then
    echo "FAIL: stale five-check docstring remains" >&2
    exit 1
fi
grep -q 'three ADR-0001' "$checker"

# 19. --json argparse failure still emits the JSON contract
set +e
json_args_out="$(python3 "$checker" --json --bogus 2>"$tmp_dir/json-args.err")"
json_args_exit=$?
set -e
if [ "$json_args_exit" -ne 2 ]; then
    echo "FAIL: expected --json invalid args to exit 2, got $json_args_exit" >&2
    exit 1
fi
if [ -s "$tmp_dir/json-args.err" ]; then
    echo "FAIL: --json invalid args wrote stderr" >&2
    exit 1
fi
assert_json_contract "invalid args" 2 "$json_args_out"

echo "test-override-ratchet.sh: all checks passed."

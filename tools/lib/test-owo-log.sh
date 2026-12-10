#!/bin/bash
# Dual-shell (macOS Bash 3.2 + Zsh) tests for tools/lib/owo-log.sh.
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
lib_file="$script_dir/owo-log.sh"

tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/test-owo-log.XXXXXX")"
trap 'rm -rf -- "$tmp_root"' EXIT

pass_count=0
fail_count=0

assert_eq() {
    local actual="$1"
    local expected="$2"
    local label="$3"
    if [ "$actual" = "$expected" ]; then
        pass_count=$((pass_count + 1))
    else
        echo "FAIL: $label (expected '$expected', got '$actual')" >&2
        fail_count=$((fail_count + 1))
    fi
}

# shellcheck source=tools/lib/owo-log.sh
source "$lib_file"

# 1. Default level is info when no OWO_LOG and no owo.toml exist
test_home="$tmp_root/home1"
mkdir -p "$test_home"
lvl="$(HOME="$test_home" OWO_CONFIG_DIR="$test_home/.config/owo" OWO_LOG="" owo_log_level harness)"
assert_eq "$lvl" "info" "default level is info"

# 2. owo.toml [logging].level and [logging.services].harness precedence
cfg_dir="$test_home/.config/owo"
mkdir -p "$cfg_dir"
chmod 700 "$cfg_dir"
cat > "$cfg_dir/owo.toml" <<'EOF'
schema_version = 1

[logging]
level = "warn"

[logging.services]
mux = "trace"
harness = "debug"
EOF
chmod 600 "$cfg_dir/owo.toml"

lvl="$(HOME="$test_home" OWO_CONFIG_DIR="$cfg_dir" OWO_LOG="" owo_log_level harness)"
assert_eq "$lvl" "debug" "owo.toml logging.services.harness overrides logging.level"

lvl="$(HOME="$test_home" OWO_CONFIG_DIR="$cfg_dir" OWO_LOG="" owo_log_level other)"
assert_eq "$lvl" "warn" "owo.toml logging.level applies to services without override"

# 3. OWO_LOG overrides owo.toml (both bare level and comma-separated directives)
lvl="$(HOME="$test_home" OWO_CONFIG_DIR="$cfg_dir" OWO_LOG="error" owo_log_level harness)"
assert_eq "$lvl" "error" "OWO_LOG bare level overrides owo.toml"

lvl="$(HOME="$test_home" OWO_CONFIG_DIR="$cfg_dir" OWO_LOG="warn,harness=trace,mux=off" owo_log_level harness)"
assert_eq "$lvl" "trace" "OWO_LOG service directive overrides bare fallback and owo.toml"

# 4. Insecure owo.toml (0644) fails closed to info
chmod 644 "$cfg_dir/owo.toml"
lvl="$(HOME="$test_home" OWO_CONFIG_DIR="$cfg_dir" OWO_LOG="" owo_log_level harness)"
assert_eq "$lvl" "info" "world-readable owo.toml fails closed to info"
chmod 600 "$cfg_dir/owo.toml"

# 5. Emits canonical JSONL with 0700 dir, 0600 file, level filtering, and ADR-0002 redaction
log_dir="$tmp_root/logs"
fake_tok="gh""p_1234567890abcdef"
HOME="$test_home" OWO_CONFIG_DIR="$cfg_dir" OWO_LOG="debug" OWO_LOG_DIR="$log_dir" \
    owo_log_trace "harness::shell" "trace.skipped" step=1
if [ -e "$log_dir/harness.jsonl" ]; then
    echo "FAIL: trace record should have been filtered at debug level" >&2
    fail_count=$((fail_count + 1))
else
    pass_count=$((pass_count + 1))
fi

HOME="$test_home" OWO_CONFIG_DIR="$cfg_dir" OWO_LOG="debug" OWO_LOG_DIR="$log_dir" \
    owo_log_debug "harness::shell" "sync.done" status="ok \"quoted\"" api_key="plain-secret" note="$fake_tok"

log_file="$log_dir/harness.jsonl"
if [ ! -f "$log_file" ]; then
    echo "FAIL: expected $log_file to exist" >&2
    fail_count=$((fail_count + 1))
else
    dir_mode="$(_owo_log_file_mode "$log_dir")"
    file_mode="$(_owo_log_file_mode "$log_file")"
    assert_eq "$dir_mode" "700" "log dir mode is 0700"
    assert_eq "$file_mode" "600" "log file mode is 0600"

    python3 - "$log_file" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    lines = [line.rstrip("\n") for line in fh if line.strip()]
assert len(lines) == 1, f"expected 1 line, got {len(lines)}"
rec = json.loads(lines[0])
assert rec["level"] == "debug", rec
assert rec["service"] == "harness", rec
assert rec["target"] == "harness::shell", rec
assert rec["event"] == "sync.done", rec
assert rec["ts"].endswith("Z"), rec
assert rec["fields"]["status"] == 'ok "quoted"', rec
assert rec["fields"]["api_key"] == "[REDACTED]", rec
assert rec["fields"]["note"] == "[REDACTED]", rec
PY
    pass_count=$((pass_count + 1))
fi

# 6. Refuses symlink log file and group/world-writable log dir fail-closed
sym_dir="$tmp_root/sym_logs"
mkdir -p "$sym_dir"
chmod 700 "$sym_dir"
victim="$tmp_root/victim.txt"
printf 'untouched' > "$victim"
ln -s "$victim" "$sym_dir/harness.jsonl"

if HOME="$test_home" OWO_LOG="info" OWO_LOG_DIR="$sym_dir" \
    owo_log_info "harness::shell" "bad.symlink" 2>/dev/null; then
    echo "FAIL: symlink log file must be refused" >&2
    fail_count=$((fail_count + 1))
else
    assert_eq "$(cat "$victim")" "untouched" "symlink target left untouched"
fi

rm -f "$sym_dir/harness.jsonl"
chmod 770 "$sym_dir"
if HOME="$test_home" OWO_LOG="info" OWO_LOG_DIR="$sym_dir" \
    owo_log_info "harness::shell" "bad.dirmode" 2>/dev/null; then
    echo "FAIL: group-writable log dir must be refused" >&2
    fail_count=$((fail_count + 1))
else
    pass_count=$((pass_count + 1))
fi

# 7. Rejects uppercase service IDs under UTF-8 locale and insecure 0644 existing log file
if LC_ALL=en_US.UTF-8 HOME="$test_home" OWO_LOG="info" OWO_LOG_SERVICE="Harness" OWO_LOG_DIR="$log_dir" \
    owo_log_info "harness::shell" "bad.service" 2>/dev/null; then
    echo "FAIL: uppercase service ID must be rejected under UTF-8 locale" >&2
    fail_count=$((fail_count + 1))
else
    pass_count=$((pass_count + 1))
fi

bad_file_dir="$tmp_root/bad_file_logs"
mkdir -p "$bad_file_dir"
chmod 700 "$bad_file_dir"
touch "$bad_file_dir/harness.jsonl"
chmod 644 "$bad_file_dir/harness.jsonl"
if HOME="$test_home" OWO_LOG="info" OWO_LOG_DIR="$bad_file_dir" \
    owo_log_info "harness::shell" "bad.filemode" 2>/dev/null; then
    echo "FAIL: group/world-readable existing log file must be refused" >&2
    fail_count=$((fail_count + 1))
else
    pass_count=$((pass_count + 1))
fi

# 8. Control characters (e.g. ANSI ESC 0x1b, BS 0x08) are escaped as valid RFC 8259 JSON
ctrl_dir="$tmp_root/ctrl_logs"
esc_val="$(printf 'a\033[31mb\010c')"
HOME="$test_home" OWO_LOG="info" OWO_LOG_DIR="$ctrl_dir" \
    owo_log_info "harness::shell" "ctrl.test" msg="$esc_val"
python3 - "$ctrl_dir/harness.jsonl" <<'PY'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    rec = json.loads(fh.readline())
assert rec["fields"]["msg"] == "a\x1b[31mb\x08c", repr(rec["fields"]["msg"])
PY
pass_count=$((pass_count + 1))

if [ "$fail_count" -ne 0 ]; then
    echo "test-owo-log.sh: $fail_count failed, $pass_count passed" >&2
    exit 1
fi
echo "test-owo-log.sh: all $pass_count checks passed."

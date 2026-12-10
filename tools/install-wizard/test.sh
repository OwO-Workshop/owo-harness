#!/bin/bash
set -euo pipefail
# Behavioral tests for tools/install-wizard/install-wizard.sh.

script_dir="$(cd "$(dirname "$0")" && pwd)"
wizard="$script_dir/install-wizard.sh"

tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/test-install-wizard.XXXXXX")"
trap 'rm -rf -- "$tmp_dir"' EXIT

pass() { printf 'ok    %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1" >&2; exit 1; }
check() {
    local desc="$1"
    shift
    if "$@"; then
        pass "$desc"
    else
        fail "$desc"
    fi
}

# Build a clean fake bin directory containing a detected agent command (`claude`) and no `gh`
fake_bin="$tmp_dir/bin"
mkdir -p "$fake_bin"
printf '#!/bin/sh\nexit 0\n' > "$fake_bin/claude"
chmod +x "$fake_bin/claude"
base_path="$fake_bin:/usr/bin:/bin"

# 1. Happy-path install flow with path normalization and auto-detection
home1="$tmp_dir/home1"
owo1="$home1/.owo"
mkdir -p "$home1/projects/alpha/.git" "$home1/projects/beta/.git" "$home1/code/one/.git"
mkdir -p "$owo1/repos/ref-a"
git -C "$owo1/repos/ref-a" init -q
git -C "$owo1/repos/ref-a" remote add origin "https://example.invalid/org/ref-a.git"

out1="$(printf 'WORKSPACE_FOLDER ~/my-ws/\nBRANCH_HANDLE testuser\ninstall\n' \
    | env -i HOME="$home1" OWO_HOME="$owo1" USER="fallback" PATH="$base_path" bash "$wizard" 2>&1)"
check "install flow prints Setup complete" grep -q "Setup complete" <<<"$out1"
check "install flow creates machine.env" test -f "$owo1/machine.env"
mode1="$(python3 -c 'import os, sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$owo1/machine.env")"
check "machine.env created with mode 0600" test "$mode1" = "600"
check "install sets WIPE_OLD_CONTEXT='no'" grep -qx "WIPE_OLD_CONTEXT='no'" "$owo1/machine.env"
check "install sets DELETE_SECOND_RULES_FILES='no'" grep -qx "DELETE_SECOND_RULES_FILES='no'" "$owo1/machine.env"
check "install sets REPLACE_STATUS_LINE='no'" grep -qx "REPLACE_STATUS_LINE='no'" "$owo1/machine.env"
check "auto-detects claude on PATH" grep -qx "HARNESSES='claude'" "$owo1/machine.env"
check "auto-detects MACROS_HARNESS from HARNESSES" grep -qx "MACROS_HARNESS='claude'" "$owo1/machine.env"
check "auto-detects busiest_project_root (projects)" grep -qx "PROJECT_ROOT='projects'" "$owo1/machine.env"
check "auto-detects reference_repo_urls" grep -qx "REFERENCE_REPOS='https://example.invalid/org/ref-a.git'" "$owo1/machine.env"
check "normalizes WORKSPACE_FOLDER (~ expanded, trailing slash stripped)" grep -qx "WORKSPACE_FOLDER='$home1/my-ws'" "$owo1/machine.env"
check "persists custom BRANCH_HANDLE" grep -qx "BRANCH_HANDLE='testuser'" "$owo1/machine.env"

# 2. Wipe flow sets follower keys to yes and strips HOME/ prefix from PROJECT_ROOT
home2="$tmp_dir/home2"
owo2="$home2/.owo"
mkdir -p "$home2"
out2="$(printf 'PROJECT_ROOT %s/src/\nBRANCH_HANDLE wiper\nwipe\n' "$home2" \
    | env -i HOME="$home2" OWO_HOME="$owo2" USER="fallback" PATH="$base_path" bash "$wizard" 2>&1)"
check "wipe flow prints Setup complete" grep -q "Setup complete" <<<"$out2"
check "wipe sets WIPE_OLD_CONTEXT='yes'" grep -qx "WIPE_OLD_CONTEXT='yes'" "$owo2/machine.env"
check "wipe sets DELETE_SECOND_RULES_FILES='yes'" grep -qx "DELETE_SECOND_RULES_FILES='yes'" "$owo2/machine.env"
check "wipe sets REPLACE_STATUS_LINE='yes'" grep -qx "REPLACE_STATUS_LINE='yes'" "$owo2/machine.env"
check "normalizes PROJECT_ROOT (strips HOME/ and trailing /)" grep -qx "PROJECT_ROOT='src'" "$owo2/machine.env"

# 3. Re-run preserves saved values (including single-quote escaping) and respects saved follower overrides
cat > "$owo2/machine.env" <<'EOF'
WIPE_OLD_CONTEXT='yes'
HARNESSES='claude'
MACROS_HARNESS='claude'
WORKSPACE_FOLDER='/custom/ws'
PROJECT_ROOT='dev'
BRANCH_HANDLE='o'\''neill'
VOICE_SAMPLES='default'
REFERENCE_REPOS='none'
DELETE_SECOND_RULES_FILES='no'
REPLACE_STATUS_LINE='no'
EOF
out3="$(printf 'wipe\n' \
    | env -i HOME="$home2" OWO_HOME="$owo2" USER="fallback" PATH="$base_path" bash "$wizard" 2>&1)"
check "re-run preserves single-quoted saved BRANCH_HANDLE" grep -qx "BRANCH_HANDLE='o'\\\\''neill'" "$owo2/machine.env"
check "re-run preserves saved DELETE_SECOND_RULES_FILES='no' even on wipe" grep -qx "DELETE_SECOND_RULES_FILES='no'" "$owo2/machine.env"
check "re-run preserves saved REPLACE_STATUS_LINE='no' even on wipe" grep -qx "REPLACE_STATUS_LINE='no'" "$owo2/machine.env"
check "re-run marks saved values on card" grep -q "(saved)" <<<"$out3"

# 4. Validation: rejects mismatched MACROS_HARNESS, unknown key, WIPE_OLD_CONTEXT key, and EOF without saving
home4="$tmp_dir/home4"
owo4="$home4/.owo"
mkdir -p "$home4"
rc4=0
out4="$(printf 'MACROS_HARNESS bogus\ninstall\n\nBOGUS_KEY val\n\nWIPE_OLD_CONTEXT yes\n\n' \
    | env -i HOME="$home4" OWO_HOME="$owo4" USER="fallback" PATH="$base_path" bash "$wizard" 2>&1)" || rc4=$?
check "EOF exits non-zero without saving" test "$rc4" -ne 0
check "warns on mismatched MACROS_HARNESS" grep -q "set HARNESSES, and MACROS_HARNESS to one of them, first" <<<"$out4"
check "warns on unknown setting BOGUS_KEY" grep -q "no setting called BOGUS_KEY" <<<"$out4"
check "rejects direct WIPE_OLD_CONTEXT edit" grep -q "no setting called WIPE_OLD_CONTEXT" <<<"$out4"
check "EOF leaves machine.env absent" test ! -e "$owo4/machine.env"

echo "tools/install-wizard/test.sh: all checks passed."

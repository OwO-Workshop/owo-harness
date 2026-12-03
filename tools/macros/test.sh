#!/bin/bash
set -euo pipefail
# Regression tests for portable macro helpers, new-ticket.sh template substitution,
# portable aliases error/CDPATH handling, and INSTALL.md 7-harness detection.
# Run: bash tools/macros/test.sh

script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$script_dir/../.." && pwd)"
helpers_path="$script_dir/macro-helpers.sh"
new_ticket_path="$script_dir/new-ticket.sh"
aliases_path="$repo_root/tools/aliases/aliases.sh"
wizard_path="$repo_root/tools/install-wizard/install-wizard.sh"
install_md_path="$repo_root/INSTALL.md"

scratch_folder="$(mktemp -d)"
trap 'rm -rf "$scratch_folder"' EXIT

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

check_eq() {
    local description="$1"
    local expected="$2"
    local actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "ok    $description"
    else
        echo "FAIL  $description (expected '$expected', got '$actual')"
        failure_count=$((failure_count + 1))
    fi
}

check_contains() {
    local description="$1"
    local expected_substring="$2"
    local actual="$3"
    case "$actual" in
        *"$expected_substring"*)
            echo "ok    $description"
            ;;
        *)
            echo "FAIL  $description (expected substring '$expected_substring' in '$actual')"
            failure_count=$((failure_count + 1))
            ;;
    esac
}

file_mode_string() {
    ls -ld -- "$1" | awk '{print $1}'
}

has_function() {
    declare -F "$1" >/dev/null 2>&1
}

# 1. Source macro-helpers.sh and verify replace_in_file exists
# shellcheck source=tools/macros/macro-helpers.sh
source "$helpers_path"

check "macro-helpers.sh defines replace_in_file" has_function replace_in_file

if has_function replace_in_file; then
    # 2. Basic replacement leaves no sidecar/backup files and preserves permissions
    work_dir="$scratch_folder/replace-basic"
    mkdir -p "$work_dir"
    target_md="$work_dir/AGENTS.md"
    printf '# TICKET_NAME\n\nWork on TICKET_NAME and TICKET_NAME.\n' > "$target_md"
    chmod 0644 "$target_md"
    before_mode="$(file_mode_string "$target_md")"

    replace_in_file "TICKET_NAME" "Fix-Login-Timeout" "$target_md"
    after_content="$(cat "$target_md")"
    expected_content="$(printf '# Fix-Login-Timeout\n\nWork on Fix-Login-Timeout and Fix-Login-Timeout.\n')"
    check_eq "replace_in_file substitutes every occurrence" "$expected_content" "$after_content"
    check_eq "replace_in_file preserves 0644 permissions" "$before_mode" "$(file_mode_string "$target_md")"
    stray_count="$(find "$work_dir" -maxdepth 1 -mindepth 1 | wc -l | tr -d ' ')"
    check_eq "replace_in_file leaves no stray sidecar files" "1" "$stray_count"

    # 3. Executable (0755) and read-only (0444) permissions are preserved without hanging
    exec_file="$work_dir/run.sh"
    printf 'echo TICKET_NAME\n' > "$exec_file"
    chmod 0755 "$exec_file"
    before_exec_mode="$(file_mode_string "$exec_file")"
    replace_in_file "TICKET_NAME" "My-Ticket" "$exec_file"
    check_eq "replace_in_file preserves 0755 permissions" "$before_exec_mode" "$(file_mode_string "$exec_file")"

    readonly_file="$work_dir/readonly.md"
    printf '# TICKET_NAME\n' > "$readonly_file"
    chmod 0444 "$readonly_file"
    before_readonly_mode="$(file_mode_string "$readonly_file")"
    replace_in_file "TICKET_NAME" "ReadOnly-Ticket" "$readonly_file" </dev/null
    check_eq "replace_in_file updates read-only file without prompt" "# ReadOnly-Ticket" "$(cat "$readonly_file")"
    check_eq "replace_in_file preserves 0444 permissions" "$before_readonly_mode" "$(file_mode_string "$readonly_file")"
    chmod 0644 "$readonly_file"

    # 4. Special sed regex and replacement metacharacters are handled literally
    meta_file="$scratch_folder/meta.txt"
    printf 'path=[a/b.*^$]\\end and keep=literal\n' > "$meta_file"
    replace_in_file '[a/b.*^$]\end' 'x/y&z\1' "$meta_file"
    meta_after='path=x/y&z\1 and keep=literal'
    check_eq "replace_in_file escapes sed metacharacters literally" "$meta_after" "$(cat "$meta_file")"

    # 5. Failure cases assert exact stderr message and unchanged file state (PROG-019)
    set +e
    stderr_output="$(replace_in_file "only-two" "args" 2>&1 >/dev/null)"
    exit_code=$?
    set -e
    check "replace_in_file rejects wrong arg count" [ "$exit_code" -ne 0 ]
    check_contains "wrong arg count reports expected argument count on stderr" "expected 3 arguments" "$stderr_output"

    set +e
    stderr_output="$(replace_in_file "" "replacement" "$meta_file" 2>&1 >/dev/null)"
    exit_code=$?
    set -e
    check "replace_in_file rejects empty search string" [ "$exit_code" -ne 0 ]
    check_contains "empty search error explains why" "search string must not be empty" "$stderr_output"
    check_eq "empty search leaves file unchanged" "$meta_after" "$(cat "$meta_file")"

    set +e
    stderr_output="$(replace_in_file "TICKET_NAME" "Foo" "$scratch_folder/does-not-exist.md" 2>&1 >/dev/null)"
    exit_code=$?
    set -e
    check "replace_in_file fails on missing file" [ "$exit_code" -ne 0 ]
    check_contains "missing file error explains why" "file not found" "$stderr_output"

    set +e
    stderr_output="$(replace_in_file $'line1\nline2' "Foo" "$meta_file" 2>&1 >/dev/null)"
    exit_code=$?
    set -e
    check "replace_in_file rejects multiline search string" [ "$exit_code" -ne 0 ]
    check_contains "multiline search error explains why" "single-line" "$stderr_output"
    check_eq "multiline search leaves file unchanged" "$meta_after" "$(cat "$meta_file")"

    set +e
    stderr_output="$(replace_in_file "path" $'line1\nline2' "$meta_file" 2>&1 >/dev/null)"
    exit_code=$?
    set -e
    check "replace_in_file rejects multiline replacement string" [ "$exit_code" -ne 0 ]
    check_contains "multiline replacement error explains why" "single-line" "$stderr_output"
    check_eq "multiline replacement leaves file unchanged" "$meta_after" "$(cat "$meta_file")"
fi

# 6. End-to-end new-ticket.sh template substitution on a temp workspace (macOS + Linux)
bsd_sed_pattern="sed -i ""''"
check "new-ticket.sh contains no BSD-only in-place sed" bash -c '! grep -qF "$1" "$2"' _ "$bsd_sed_pattern" "$new_ticket_path"

ticket_home="$scratch_folder/ticket-home"
ticket_owo_home="$ticket_home/.owo"
ticket_workspace="$scratch_folder/ticket-workspace"
ticket_bin="$scratch_folder/ticket-bin"
mkdir -p "$ticket_owo_home/repos" "$ticket_workspace/tickets/Template" "$ticket_bin"
cp -R "$script_dir/ticket-template/." "$ticket_workspace/tickets/Template/"
printf 'Secondary file for TICKET_NAME.\n' > "$ticket_workspace/tickets/Template/NOTES.md"

cat > "$ticket_bin/fake-agent" <<'EOF'
#!/bin/bash
printf 'STARTED %s\n' "$*" > "$FAKE_AGENT_LOG"
exit 0
EOF
cat > "$ticket_bin/fake-quick" <<'EOF'
#!/bin/bash
printf 'Fix-Login-Timeout\nnone\n'
EOF
chmod +x "$ticket_bin/fake-agent" "$ticket_bin/fake-quick"

cat > "$ticket_owo_home/machine.env" <<EOF
AGENT_COMMAND=("$ticket_bin/fake-agent")
AGENT_SESSION_NAME_FLAG="-n"
AGENT_CHAT_FLAGS=()
QUICK_MODEL_COMMAND=("$ticket_bin/fake-quick")
WORKSPACE_FOLDER="$ticket_workspace"
EOF

# Drive new-ticket.sh through a PTY so [ -t 0 ] is true on both macOS and Linux
set +e
FAKE_AGENT_LOG="$scratch_folder/agent.log" HOME="$ticket_home" OWO_HOME="$ticket_owo_home" \
python3 - "$new_ticket_path" <<'PY' >/dev/null 2>&1
import os, pty, select, subprocess, sys, time

master_fd, slave_fd = pty.openpty()
proc = subprocess.Popen(
    ["bash", sys.argv[1]],
    stdin=slave_fd,
    stdout=slave_fd,
    stderr=slave_fd,
    close_fds=True,
)
os.close(slave_fd)

buf = b""
sent_name = False
sent_confirm = False
deadline = time.time() + 15

while time.time() < deadline:
    rlist, _, _ = select.select([master_fd], [], [], 0.2)
    if rlist:
        try:
            chunk = os.read(master_fd, 4096)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
        if not sent_name and b"What ticket are we working on?" in buf:
            os.write(master_fd, b"Fix-Login-Timeout\n")
            sent_name = True
        elif sent_name and not sent_confirm and b"Enter to start" in buf:
            os.write(master_fd, b"\n")
            sent_confirm = True
    if proc.poll() is not None:
        break

os.close(master_fd)
remaining = max(0.5, deadline - time.time())
try:
    sys.exit(proc.wait(timeout=remaining))
except subprocess.TimeoutExpired:
    proc.terminate()
    try:
        proc.wait(timeout=2)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait(timeout=2)
    sys.exit(124)
PY
new_ticket_exit_code=$?
set -e

check_eq "new-ticket.sh exits 0 on temp workspace" "0" "$new_ticket_exit_code"
created_ticket="$ticket_workspace/tickets/Fix-Login-Timeout"
check "new-ticket.sh creates ticket directory" [ -d "$created_ticket" ]
if [ -d "$created_ticket" ]; then
    check "new-ticket.sh substitutes TICKET_NAME in AGENTS.md" grep -qxF "# Fix-Login-Timeout" "$created_ticket/AGENTS.md"
    check "new-ticket.sh leaves no TICKET_NAME in AGENTS.md" bash -c '! grep -qF "TICKET_NAME" "$1"' _ "$created_ticket/AGENTS.md"
    check "new-ticket.sh substitutes TICKET_NAME in NOTES.md" grep -qxF "Secondary file for Fix-Login-Timeout." "$created_ticket/NOTES.md"
    # Exact non-.git entry count catches any leaked temp file or backup sidecar (.gitignore, AGENTS.md, NOTES.md, plan.md)
    entry_count="$(find "$created_ticket" -maxdepth 1 -mindepth 1 ! -name .git | wc -l | tr -d ' ')"
    check_eq "new-ticket.sh leaves no backup or temp sidecar files" "4" "$entry_count"
fi

# 7. Portable aliases.sh handles CDPATH and propagates owo-home.sh errors (RULE-025)
check "aliases.sh sources cleanly even when CDPATH is set" \
    bash -c 'cd "$1" && CDPATH=".:$2" source tools/aliases/aliases.sh && alias artifact >/dev/null && [ -n "$OWO_HOME" ]' \
    _ "$repo_root" "$scratch_folder"

set +e
aliases_err="$(env -i "PATH=$PATH" bash -c 'unset HOME OWO_HOME; source "$1"' _ "$aliases_path" 2>&1 >/dev/null)"
aliases_rc=$?
set -e
check "aliases.sh propagates owo-home.sh failure when HOME and OWO_HOME are unset" [ "$aliases_rc" -ne 0 ]
check_contains "aliases.sh error mentions HOME" "HOME" "$aliases_err"

# 8. install-wizard.sh agent_commands_on_path extracts all 7 harnesses from INSTALL.md
wizard_fn="$scratch_folder/agent-commands-fn.sh"
awk '/^agent_commands_on_path\(\)/,/^}/' "$wizard_path" > "$wizard_fn"
check "install-wizard.sh defines agent_commands_on_path" [ -s "$wizard_fn" ]

bash_bin="$(command -v bash)"
grep_bin="$(command -v grep)"
tr_bin="$(command -v tr)"

# Runs agent_commands_on_path with an isolated PATH containing only grep, tr, and the listed harness stubs
detect_harnesses() {
    local case_name="$1"
    shift
    local isolated_bin="$scratch_folder/bin-$case_name"
    mkdir -p "$isolated_bin"
    ln -sf "$grep_bin" "$isolated_bin/grep"
    ln -sf "$tr_bin" "$isolated_bin/tr"
    local cmd
    for cmd in "$@"; do
        printf '#!/bin/sh\nexit 0\n' > "$isolated_bin/$cmd"
        chmod +x "$isolated_bin/$cmd"
    done
    PATH="$isolated_bin" "$bash_bin" -c '
        set -euo pipefail
        source "$1"
        INSTALL_FILE="$2"
        agent_commands_on_path
    ' _ "$wizard_fn" "$install_md_path"
}

detected_all="$(detect_harnesses all claude codex agy opencode goose cursor aider)"
check_eq "agent_commands_on_path extracts all 7 harnesses from INSTALL.md" \
    "claude codex agy opencode goose cursor aider" "$detected_all"

detected_subset="$(detect_harnesses subset opencode aider)"
check_eq "agent_commands_on_path detects subset cleanly with isolated PATH" \
    "opencode aider" "$detected_subset"

if [ "$failure_count" -ne 0 ]; then
    echo "$failure_count check(s) failed"
    exit 1
fi
echo "all checks passed"

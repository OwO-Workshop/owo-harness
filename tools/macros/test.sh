#!/bin/bash
set -euo pipefail
# Regression tests for portable macro helpers, new-ticket.sh template substitution,
# and INSTALL.md 7-harness detection in install-wizard.sh.
# Run: bash tools/macros/test.sh

script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$script_dir/../.." && pwd)"
helpers_path="$script_dir/macro-helpers.sh"
new_ticket_path="$script_dir/new-ticket.sh"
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

file_mode_string() {
    ls -ld "$1" | awk '{print $1}'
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

    # 3. Executable permissions (0755) are also preserved
    exec_file="$work_dir/run.sh"
    printf 'echo TICKET_NAME\n' > "$exec_file"
    chmod 0755 "$exec_file"
    before_exec_mode="$(file_mode_string "$exec_file")"
    replace_in_file "TICKET_NAME" "My-Ticket" "$exec_file"
    check_eq "replace_in_file preserves 0755 permissions" "$before_exec_mode" "$(file_mode_string "$exec_file")"

    # 4. Special sed regex and replacement metacharacters are handled literally
    meta_file="$scratch_folder/meta.txt"
    printf 'path=[a/b.*^$]\\end and keep=literal\n' > "$meta_file"
    replace_in_file '[a/b.*^$]\end' 'x/y&z\1' "$meta_file"
    check_eq "replace_in_file escapes sed metacharacters literally" 'path=x/y&z\1 and keep=literal' "$(cat "$meta_file")"

    # 5. Error handling: wrong arg count, empty search, missing file, multiline input
    set +e
    err_out="$(replace_in_file "only-two" "args" 2>&1)"
    err_rc=$?
    set -e
    check "replace_in_file rejects wrong arg count" [ "$err_rc" -ne 0 ]
    check "wrong arg count error goes to stderr" [ -n "$err_out" ]

    set +e
    err_out="$(replace_in_file "" "replacement" "$meta_file" 2>&1)"
    err_rc=$?
    set -e
    check "replace_in_file rejects empty search string" [ "$err_rc" -ne 0 ]

    set +e
    err_out="$(replace_in_file "TICKET_NAME" "Foo" "$scratch_folder/does-not-exist.md" 2>&1)"
    err_rc=$?
    set -e
    check "replace_in_file fails on missing file" [ "$err_rc" -ne 0 ]

    set +e
    err_out="$(replace_in_file $'line1\nline2' "Foo" "$meta_file" 2>&1)"
    err_rc=$?
    set -e
    check "replace_in_file rejects multiline search string" [ "$err_rc" -ne 0 ]
fi

# 6. End-to-end new-ticket.sh template substitution on a temp workspace (macOS + Linux)
check "new-ticket.sh contains no BSD-only sed -i ''" bash -c "! grep -qF \"sed -i ''\" \"$new_ticket_path\""

nt_home="$scratch_folder/nt-home"
nt_owo="$nt_home/.owo"
nt_ws="$scratch_folder/nt-workspace"
nt_bin="$scratch_folder/nt-bin"
mkdir -p "$nt_owo/repos" "$nt_ws/tickets/Template" "$nt_bin"
cp -R "$script_dir/ticket-template/." "$nt_ws/tickets/Template/"
printf 'Secondary file for TICKET_NAME.\n' > "$nt_ws/tickets/Template/NOTES.md"

cat > "$nt_bin/fake-agent" <<'EOF'
#!/bin/bash
printf 'STARTED %s\n' "$*" > "$FAKE_AGENT_LOG"
exit 0
EOF
cat > "$nt_bin/fake-quick" <<'EOF'
#!/bin/bash
printf 'Fix-Login-Timeout\nnone\n'
EOF
chmod +x "$nt_bin/fake-agent" "$nt_bin/fake-quick"

cat > "$nt_owo/machine.env" <<EOF
AGENT_COMMAND=("$nt_bin/fake-agent")
AGENT_SESSION_NAME_FLAG="-n"
AGENT_CHAT_FLAGS=()
QUICK_MODEL_COMMAND=("$nt_bin/fake-quick")
WORKSPACE_FOLDER="$nt_ws"
EOF

# Drive new-ticket.sh through a PTY so [ -t 0 ] is true on both macOS and Linux
set +e
FAKE_AGENT_LOG="$scratch_folder/agent.log" HOME="$nt_home" OWO_HOME="$nt_owo" \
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
sys.exit(proc.wait(timeout=5))
PY
nt_rc=$?
set -e

check_eq "new-ticket.sh exits 0 on temp workspace" "0" "$nt_rc"
created_ticket="$nt_ws/tickets/Fix-Login-Timeout"
check "new-ticket.sh creates ticket directory" [ -d "$created_ticket" ]
if [ -d "$created_ticket" ]; then
    check "new-ticket.sh substitutes TICKET_NAME in AGENTS.md" grep -qxF "# Fix-Login-Timeout" "$created_ticket/AGENTS.md"
    check "new-ticket.sh leaves no TICKET_NAME in AGENTS.md" bash -c "! grep -qF 'TICKET_NAME' \"$created_ticket/AGENTS.md\""
    check "new-ticket.sh substitutes TICKET_NAME in NOTES.md" grep -qxF "Secondary file for Fix-Login-Timeout." "$created_ticket/NOTES.md"
    stray_ticket_files="$(find "$created_ticket" -maxdepth 1 -name "*''*" -o -name "*.bak" | wc -l | tr -d ' ')"
    check_eq "new-ticket.sh leaves no backup sidecar files" "0" "$stray_ticket_files"
fi

# 7. install-wizard.sh agent_commands_on_path extracts all 7 harnesses from INSTALL.md
wizard_fn="$scratch_folder/agent-commands-fn.sh"
awk '/^agent_commands_on_path\(\)/,/^}/' "$wizard_path" > "$wizard_fn"
check "install-wizard.sh defines agent_commands_on_path" [ -s "$wizard_fn" ]

fake_all_bin="$scratch_folder/fake-all-harnesses"
mkdir -p "$fake_all_bin"
for cmd in claude codex agy opencode goose cursor aider; do
    printf '#!/bin/sh\nexit 0\n' > "$fake_all_bin/$cmd"
    chmod +x "$fake_all_bin/$cmd"
done

detected_all="$(
    PATH="$fake_all_bin:/usr/bin:/bin" bash -c "
        set -euo pipefail
        source \"$wizard_fn\"
        INSTALL_FILE=\"$install_md_path\"
        agent_commands_on_path
    "
)"
check_eq "agent_commands_on_path extracts all 7 harnesses from INSTALL.md" \
    "claude codex agy opencode goose cursor aider" "$detected_all"

fake_subset_bin="$scratch_folder/fake-subset-harnesses"
mkdir -p "$fake_subset_bin"
for cmd in opencode aider; do
    printf '#!/bin/sh\nexit 0\n' > "$fake_subset_bin/$cmd"
    chmod +x "$fake_subset_bin/$cmd"
done

detected_subset="$(
    PATH="$fake_subset_bin:/usr/bin:/bin" bash -c "
        set -euo pipefail
        source \"$wizard_fn\"
        INSTALL_FILE=\"$install_md_path\"
        agent_commands_on_path
    "
)"
check_eq "agent_commands_on_path detects subset cleanly without choking on missing commands" \
    "opencode aider" "$detected_subset"

if [ "$failure_count" -ne 0 ]; then
    echo "$failure_count check(s) failed"
    exit 1
fi
echo "all checks passed"

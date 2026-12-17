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

# 9. OwO Mux first-class terminal launch, fail-closed socket checks, SSH isolation, and OWO_MACROS_TERMINAL override
make_unix_socket() {
    local sock_path="$1"
    mkdir -p "$(dirname "$sock_path")"
    chmod 0700 "$(dirname "$sock_path")"
    python3 - "$sock_path" <<'PY'
import os, socket, sys

sock_path = sys.argv[1]
parent = os.path.dirname(sock_path)
name = os.path.basename(sock_path)
if os.path.exists(sock_path) or os.path.islink(sock_path):
    os.unlink(sock_path)
os.chdir(parent)
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(name)
os.chmod(name, 0o600)
srv.close()
PY
}

mux_home="$scratch_folder/mux-home"
mux_default_sock="$mux_home/.owo/global/run/owod.sock"
make_unix_socket "$mux_default_sock"

mux_custom_dir="$scratch_folder/custom-sock"
mux_custom_sock="$mux_custom_dir/owod.sock"
make_unix_socket "$mux_custom_sock"

mux_work_dir="$scratch_folder/mux-work"
mkdir -p "$mux_work_dir"

mux_fake_bin="$scratch_folder/mux-bin"
mkdir -p "$mux_fake_bin"
mux_ctl_log="$scratch_folder/owo-ctl.log"
osascript_log="$scratch_folder/osascript.log"

cat > "$mux_fake_bin/owo" <<'EOF'
#!/bin/bash
set -euo pipefail
{
    printf 'CALL\t%s' "${OWO_CTL_SOCK:-}"
    for arg in "$@"; do
        printf '\t%s' "$arg"
    done
    printf '\n'
} >> "$FAKE_OWO_CTL_LOG"
if [ "${FAKE_OWO_CTL_FAIL:-0}" = "1" ]; then
    exit 1
fi
exit 0
EOF

cat > "$mux_fake_bin/osascript" <<'EOF'
#!/bin/bash
set -euo pipefail
script_body="$(cat)"
app_id="unknown"
case "$script_body" in
    *com.googlecode.iterm2*) app_id="iterm2" ;;
    *com.mitchellh.ghostty*) app_id="ghostty" ;;
    *com.apple.Terminal*) app_id="terminal" ;;
esac
printf '%s\t%s\n' "$app_id" "${2:-}" >> "$FAKE_OSASCRIPT_LOG"
exit 0
EOF
chmod +x "$mux_fake_bin/owo" "$mux_fake_bin/osascript"

# Run open_in_terminal in a clean env without ambient SSH vars or host OWO_MACROS_TERMINAL
run_open_in_terminal() {
    local cmd="$1"
    shift
    env -i \
        HOME="$mux_home" \
        PATH="$mux_fake_bin:/usr/bin:/bin" \
        SHELL="$bash_bin" \
        FAKE_OWO_CTL_LOG="$mux_ctl_log" \
        FAKE_OSASCRIPT_LOG="$osascript_log" \
        "$@" \
        "$bash_bin" -c 'set -euo pipefail; cd "$1"; source "$2"; open_in_terminal "$3"' \
        _ "$mux_work_dir" "$helpers_path" "$cmd"
}

# 9a. Live default owod.sock routes to owo ptyd session_create and skips osascript
rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo 'hello world'"
expected_payload="$(python3 -c 'import json,sys; print(json.dumps({"title":"Macro Session","cwd":sys.argv[1],"program":sys.argv[2],"args":["-lic","echo '\''hello world'\''"]}))' "$mux_work_dir" "$bash_bin")"
expected_mux_call="$(printf 'CALL\t%s\tptyd\tsession_create\t--json\t%s' "$mux_default_sock" "$expected_payload")"
check_eq "open_in_terminal routes to owo ptyd session_create over default owod.sock" "$expected_mux_call" "$(cat "$mux_ctl_log" 2>/dev/null || true)"
check "open_in_terminal skips osascript when owo succeeds" [ ! -s "$osascript_log" ]

# 9b. Explicit OWO_CTL_SOCK is forwarded
rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo custom" OWO_CTL_SOCK="$mux_custom_sock"
expected_custom_payload="$(python3 -c 'import json,sys; print(json.dumps({"title":"Macro Session","cwd":sys.argv[1],"program":sys.argv[2],"args":["-lic","echo custom"]}))' "$mux_work_dir" "$bash_bin")"
expected_custom_call="$(printf 'CALL\t%s\tptyd\tsession_create\t--json\t%s' "$mux_custom_sock" "$expected_custom_payload")"
check_eq "open_in_terminal forwards explicit OWO_CTL_SOCK" "$expected_custom_call" "$(cat "$mux_ctl_log" 2>/dev/null || true)"
check "explicit OWO_CTL_SOCK skips osascript" [ ! -s "$osascript_log" ]

# 9c. Stale socket (owo non-zero) falls back cleanly to osascript
rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo stale" FAKE_OWO_CTL_FAIL=1
check "stale socket attempts owo first" [ -s "$mux_ctl_log" ]
check_contains "stale socket falls back cleanly to osascript" "echo stale" "$(cat "$osascript_log" 2>/dev/null || true)"

# 9d. Missing socket fails closed without calling owo and falls back to osascript
rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo missing" OWO_CTL_SOCK="$scratch_folder/does-not-exist.sock"
check "missing socket does not invoke owo" [ ! -s "$mux_ctl_log" ]
check_contains "missing socket falls back to osascript" "echo missing" "$(cat "$osascript_log" 2>/dev/null || true)"

# 9e. Regular file at socket path fails closed without calling owo
regular_file_sock="$scratch_folder/not-a-socket"
: > "$regular_file_sock"
rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo regfile" OWO_CTL_SOCK="$regular_file_sock"
check "regular file at socket path fails closed without invoking owo" [ ! -s "$mux_ctl_log" ]
check_contains "regular file falls back to osascript" "echo regfile" "$(cat "$osascript_log" 2>/dev/null || true)"

# 9f. Symlinked socket fails closed without calling owo
symlink_sock="$scratch_folder/symlink-owod.sock"
ln -s "$mux_custom_sock" "$symlink_sock"
rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo symlink" OWO_CTL_SOCK="$symlink_sock"
check "symlinked socket fails closed without invoking owo" [ ! -s "$mux_ctl_log" ]
check_contains "symlinked socket falls back to osascript" "echo symlink" "$(cat "$osascript_log" 2>/dev/null || true)"

# 9g. Symlinked parent or grandparent directory fails closed without calling owo
symlink_sock_dir="$scratch_folder/symlink-sock-dir"
ln -s "$mux_custom_dir" "$symlink_sock_dir"
rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo symlink-dir" OWO_CTL_SOCK="$symlink_sock_dir/owod.sock"
check "symlinked parent dir fails closed without invoking owo" [ ! -s "$mux_ctl_log" ]
check_contains "symlinked parent dir falls back to osascript" "echo symlink-dir" "$(cat "$osascript_log" 2>/dev/null || true)"

nested_sock_root="$scratch_folder/nested-root"
make_unix_socket "$nested_sock_root/sub/owod.sock"
symlink_grandparent="$scratch_folder/symlink-grandparent"
ln -s "$nested_sock_root" "$symlink_grandparent"
rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo symlink-grandparent" OWO_CTL_SOCK="$symlink_grandparent/sub/owod.sock"
check "symlinked grandparent dir fails closed without invoking owo" [ ! -s "$mux_ctl_log" ]
check_contains "symlinked grandparent falls back to osascript" "echo symlink-grandparent" "$(cat "$osascript_log" 2>/dev/null || true)"

# 9h. Path traversal, relative path, control chars, and loose permissions fail closed without calling owo
rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo traversal" OWO_CTL_SOCK="$mux_custom_dir/../custom-sock/owod.sock"
check "path traversal socket fails closed without invoking owo" [ ! -s "$mux_ctl_log" ]
check_contains "path traversal falls back to osascript" "echo traversal" "$(cat "$osascript_log" 2>/dev/null || true)"

rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo relative" OWO_CTL_SOCK="relative/owod.sock"
check "relative socket path fails closed without invoking owo" [ ! -s "$mux_ctl_log" ]
check_contains "relative socket path falls back to osascript" "echo relative" "$(cat "$osascript_log" 2>/dev/null || true)"

rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo cntrl" OWO_CTL_SOCK="$(printf '%s\towod.sock' "$mux_custom_dir")"
check "control character in socket path fails closed without invoking owo" [ ! -s "$mux_ctl_log" ]
check_contains "control character falls back to osascript" "echo cntrl" "$(cat "$osascript_log" 2>/dev/null || true)"

loose_sock_dir="$scratch_folder/loose-dir"
loose_sock="$loose_sock_dir/owod.sock"
make_unix_socket "$loose_sock"
chmod 0770 "$loose_sock_dir"
rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo loose-dir" OWO_CTL_SOCK="$loose_sock"
check "group-writable socket parent dir fails closed without invoking owo" [ ! -s "$mux_ctl_log" ]
check_contains "group-writable parent dir falls back to osascript" "echo loose-dir" "$(cat "$osascript_log" 2>/dev/null || true)"

chmod 0700 "$loose_sock_dir"
chmod 0644 "$loose_sock"
rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo loose-sock" OWO_CTL_SOCK="$loose_sock"
check "group-readable socket fails closed without invoking owo" [ ! -s "$mux_ctl_log" ]
check_contains "group-readable socket falls back to osascript" "echo loose-sock" "$(cat "$osascript_log" 2>/dev/null || true)"

# 9i. Active SSH session (SSH_CONNECTION / SSH_TTY) never invokes local owod.sock
rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo ssh-conn" SSH_CONNECTION="10.0.0.2 50000 10.0.0.1 22"
check "SSH_CONNECTION never invokes owo" [ ! -s "$mux_ctl_log" ]
check_contains "SSH_CONNECTION falls back cleanly" "echo ssh-conn" "$(cat "$osascript_log" 2>/dev/null || true)"

rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo ssh-tty" SSH_TTY="/dev/ttys001"
check "SSH_TTY never invokes owo" [ ! -s "$mux_ctl_log" ]
check_contains "SSH_TTY falls back cleanly" "echo ssh-tty" "$(cat "$osascript_log" 2>/dev/null || true)"

# 9j. OWO_MACROS_TERMINAL overrides skip owo and dispatch to the requested terminal
rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo term" OWO_MACROS_TERMINAL="terminal"
check "OWO_MACROS_TERMINAL=terminal skips owo" [ ! -s "$mux_ctl_log" ]
check_eq "OWO_MACROS_TERMINAL=terminal targets Apple Terminal" "$(printf 'terminal\techo term')" "$(cat "$osascript_log" 2>/dev/null || true)"

rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo iterm" OWO_MACROS_TERMINAL="iterm"
check "OWO_MACROS_TERMINAL=iterm skips owo" [ ! -s "$mux_ctl_log" ]
check_eq "OWO_MACROS_TERMINAL=iterm targets iTerm2" "$(printf 'iterm2\techo iterm')" "$(cat "$osascript_log" 2>/dev/null || true)"

rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo ghostty" OWO_MACROS_TERMINAL="ghostty"
check "OWO_MACROS_TERMINAL=ghostty skips owo" [ ! -s "$mux_ctl_log" ]
check_eq "OWO_MACROS_TERMINAL=ghostty targets Ghostty" "$(printf 'ghostty\techo ghostty')" "$(cat "$osascript_log" 2>/dev/null || true)"

rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo explicit-mux" OWO_MACROS_TERMINAL="owo-mux"
check "OWO_MACROS_TERMINAL=owo-mux invokes owo" [ -s "$mux_ctl_log" ]
check "OWO_MACROS_TERMINAL=owo-mux skips osascript" [ ! -s "$osascript_log" ]

set +e
bad_term_err="$(run_open_in_terminal "echo bad" OWO_MACROS_TERMINAL="bogus" 2>&1 >/dev/null)"
bad_term_rc=$?
set -e
check "unknown OWO_MACROS_TERMINAL exits non-zero" [ "$bad_term_rc" -ne 0 ]
check_contains "unknown OWO_MACROS_TERMINAL reports error on stderr" "OWO_MACROS_TERMINAL" "$bad_term_err"

# 9k. Absent owo binary preserves fallback to osascript (hermetic via OWO_BIN="")
no_mux_bin="$scratch_folder/no-mux-bin"
mkdir -p "$no_mux_bin"
cp "$mux_fake_bin/osascript" "$no_mux_bin/osascript"
rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo no-mux" PATH="$no_mux_bin:/usr/bin:/bin" OWO_BIN=""
check "missing owo binary does not invoke owo" [ ! -s "$mux_ctl_log" ]
check_contains "missing owo binary falls back cleanly to osascript" "echo no-mux" "$(cat "$osascript_log" 2>/dev/null || true)"

# 9l. Minimal hotkey PATH (/usr/bin:/bin) still discovers $HOME/.local/bin/owo
mkdir -p "$mux_home/.local/bin"
cp "$mux_fake_bin/owo" "$mux_home/.local/bin/owo"
chmod +x "$mux_home/.local/bin/owo"
rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo hotkey" PATH="$no_mux_bin:/usr/bin:/bin"
check "minimal hotkey PATH discovers HOME/.local/bin/owo" [ -s "$mux_ctl_log" ]
check "minimal hotkey PATH skips osascript when owo succeeds" [ ! -s "$osascript_log" ]
rm -f "$mux_home/.local/bin/owo"

# 9m. Unrecognized SHELL falls back to a POSIX login shell instead of passing -lic to an incompatible shell
rm -f "$mux_ctl_log" "$osascript_log"
run_open_in_terminal "echo shell-guard" SHELL="/bin/csh"
check_contains "incompatible SHELL is replaced with POSIX login shell" '"program": "/bin/' "$(cat "$mux_ctl_log" 2>/dev/null || true)"
check "incompatible SHELL does not pass /bin/csh" bash -c '! grep -qF "/bin/csh" "$1"' _ "$mux_ctl_log"

# 9n. CDPATH does not break sourcing macro-helpers.sh via relative path
check "macro-helpers.sh sources cleanly when CDPATH is set" \
    bash -c 'set -euo pipefail; cd "$1" && CDPATH=".:$2" source tools/macros/macro-helpers.sh && declare -F open_in_terminal >/dev/null' \
    _ "$repo_root" "$scratch_folder"

if [ "$failure_count" -ne 0 ]; then
    echo "$failure_count check(s) failed"
    exit 1
fi
echo "all checks passed"

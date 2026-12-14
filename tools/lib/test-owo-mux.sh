#!/bin/bash
# Unit tests for tools/lib/owo-mux.sh - runs under both bash and zsh:
#   bash tools/lib/test-owo-mux.sh
#   zsh tools/lib/test-owo-mux.sh
set -euo pipefail

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
lib_path="$script_dir/owo-mux.sh"

scratch_folder="$(mktemp -d)"
chmod 0700 "$scratch_folder"
trap 'rm -rf "$scratch_folder"' EXIT

failure_count=0

# Runs a command; prints ok or FAIL with the description and counts failures.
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

# Compares expected and actual strings; prints ok or FAIL and counts failures.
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

if [ ! -f "$lib_path" ]; then
    echo "FAIL  missing library: $lib_path"
    exit 1
fi

if [ -n "${ZSH_VERSION:-}" ]; then
    shell_bin="${SHELL_BIN:-zsh}"
else
    shell_bin="${SHELL_BIN:-${BASH:-bash}}"
fi

# Binds a real AF_UNIX socket at <path> with the given parent dir and socket modes (default 0700/0600).
# Binds by basename after chdir, so long temp paths stay under the sun_path length limit.
make_unix_socket() {
    local sock_path="$1"
    local dir_mode="${2:-0700}"
    local sock_mode="${3:-0600}"
    mkdir -p "$(dirname "$sock_path")"
    chmod "$dir_mode" "$(dirname "$sock_path")"
    python3 - "$sock_path" "$sock_mode" <<'PY'
import os, socket, sys

sock_path = sys.argv[1]
sock_mode = int(sys.argv[2], 8)
parent = os.path.dirname(sock_path)
name = os.path.basename(sock_path)
if os.path.exists(sock_path) or os.path.islink(sock_path):
    os.unlink(sock_path)
os.chdir(parent)
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(name)
os.chmod(name, sock_mode)
srv.close()
PY
}

fake_home="$scratch_folder/home"
mkdir -p "$fake_home"
chmod 0700 "$fake_home"

safe_sock="$scratch_folder/sock-dir/control.sock"
make_unix_socket "$safe_sock" 0700 0600

fake_bin="$scratch_folder/bin"
mkdir -p "$fake_bin"
stub_mux="$fake_bin/owo-mux"
call_log="$scratch_folder/calls.jsonl"

cat > "$stub_mux" <<'EOF'
#!/bin/bash
set -euo pipefail
python3 - "$FAKE_OWO_MUX_LOG" "$@" <<'PY'
import json, sys

log_path = sys.argv[1]
with open(log_path, "a", encoding="utf-8") as fh:
    fh.write(json.dumps(sys.argv[2:]) + "\n")
PY
if [ -n "${FAKE_OWO_MUX_STDOUT:-}" ]; then
    printf '%s\n' "$FAKE_OWO_MUX_STDOUT"
fi
if [ -n "${FAKE_OWO_MUX_STDERR:-}" ]; then
    printf '%s\n' "$FAKE_OWO_MUX_STDERR" >&2
fi
exit "${FAKE_OWO_MUX_EXIT:-0}"
EOF
chmod +x "$stub_mux"

# Sources owo-mux.sh in a clean env (HOME, PATH, stub log, plus extra VAR=value args) and runs <snippet>.
run_helper() {
    local snippet="$1"
    shift
    env -i \
        "HOME=$fake_home" \
        "PATH=$PATH" \
        "FAKE_OWO_MUX_LOG=$call_log" \
        "$@" \
        "$shell_bin" -c "set -eu; source \"$lib_path\"; $snippet"
}

# Checks the stub owo-mux's last logged argv equals the expected words; counts a failure otherwise.
assert_last_argv() {
    local description="$1"
    shift
    if python3 - "$call_log" "$@" <<'PY'
import json, sys

log_path = sys.argv[1]
expected = sys.argv[2:]
with open(log_path, "r", encoding="utf-8") as fh:
    lines = [line.strip() for line in fh if line.strip()]
assert lines, "expected at least one owo-mux invocation"
actual = json.loads(lines[-1])
assert actual == expected, f"argv mismatch:\n  expected: {expected!r}\n  actual:   {actual!r}"
PY
    then
        echo "ok    $description"
    else
        echo "FAIL  $description"
        failure_count=$((failure_count + 1))
    fi
}

# Checks the stub owo-mux was never called since the call log was last cleared.
assert_no_calls() {
    local description="$1"
    if [ ! -s "$call_log" ]; then
        echo "ok    $description"
    else
        echo "FAIL  $description (unexpected calls: $(cat "$call_log"))"
        failure_count=$((failure_count + 1))
    fi
}

rm -f "$call_log"
out="$(run_helper 'owo_mux_register_app --title "Build Monitor" --app-name "Build Monitor"' \
    "OWO_MUX_BIN=$stub_mux" \
    "OWO_MUX_SOCKET=$safe_sock" \
    'FAKE_OWO_MUX_STDOUT={"session_id":42}')"
check_eq "owo_mux_register_app prints JSON result" '{"session_id":42}' "$out"
assert_last_argv "owo_mux_register_app passes minimal argv" \
    ctl --socket "$safe_sock" session register-app --title "Build Monitor" --app-name "Build Monitor"

rm -f "$call_log"
# shellcheck disable=SC2016
out="$(run_helper 'owo_mux_register_app --title '\''Render "Watcher" $(id) `uname` ; *'\'' --bundle-id "com.example.render-watcher" --app-name "Render '\''Pro'\'' | Watcher" --pid 12345 --folder "Work & Tools" --adopt-session 7' \
    "OWO_MUX_BIN=$stub_mux" \
    "OWO_MUX_SOCKET=$safe_sock" \
    'FAKE_OWO_MUX_STDOUT={"session_id":7}')"
check_eq "owo_mux_register_app with --adopt-session prints JSON result" '{"session_id":7}' "$out"
# shellcheck disable=SC2016
assert_last_argv "owo_mux_register_app preserves spaces, quotes, metacharacters, and --adopt-session" \
    ctl --socket "$safe_sock" session register-app \
    --title 'Render "Watcher" $(id) `uname` ; *' \
    --bundle-id "com.example.render-watcher" \
    --app-name "Render 'Pro' | Watcher" \
    --pid 12345 \
    --folder "Work & Tools" \
    --adopt-session 7

rm -f "$call_log"
run_helper 'owo_mux_register_app --title "Adopt Prefixed" --pid 9876 --adopt-session session-7' \
    "OWO_MUX_BIN=$stub_mux" \
    "OWO_MUX_SOCKET=$safe_sock" >/dev/null
assert_last_argv "owo_mux_register_app accepts session-<n> for --adopt-session" \
    ctl --socket "$safe_sock" session register-app \
    --title "Adopt Prefixed" --pid 9876 --adopt-session session-7

for bad_case in \
    'owo_mux_register_app' \
    'owo_mux_register_app --title "No Target"' \
    'owo_mux_register_app --title "" --app-name "App"' \
    'owo_mux_register_app --title' \
    'owo_mux_register_app --title "App" --bundle-id ""' \
    'owo_mux_register_app --title "App" --app-name ""' \
    'owo_mux_register_app --title "App" --pid ""' \
    'owo_mux_register_app --title "App" --pid 123 --folder ""' \
    'owo_mux_register_app --title "App" --pid 123 --adopt-session ""' \
    'owo_mux_register_app --title "App" --pid 0' \
    'owo_mux_register_app --title "App" --pid 00' \
    'owo_mux_register_app --title "App" --pid notapid' \
    'owo_mux_register_app --title "App" --pid 123 --adopt-session 0' \
    'owo_mux_register_app --title "App" --pid 123 --adopt-session 00' \
    'owo_mux_register_app --title "App" --pid 123 --adopt-session session-0' \
    'owo_mux_register_app --title "App" --pid 123 --adopt-session nope' \
    'owo_mux_register_app --title "App" --pid 123 --unknown flag'; do
    rm -f "$call_log"
    set +e
    err="$(run_helper "$bad_case" "OWO_MUX_BIN=$stub_mux" "OWO_MUX_SOCKET=$safe_sock" 2>&1 >/dev/null)"
    rc=$?
    set -e
    check "register-app rejects invalid args ($bad_case)" [ "$rc" -ne 0 ]
    check "register-app reports stderr on invalid args ($bad_case)" [ -n "$err" ]
    assert_no_calls "register-app does not invoke owo-mux on invalid args ($bad_case)"
done

for valid_status in running needs_attention error stopped; do
    rm -f "$call_log"
    run_helper "owo_mux_set_status --id 42 --status $valid_status" \
        "OWO_MUX_BIN=$stub_mux" \
        "OWO_MUX_SOCKET=$safe_sock" >/dev/null
    assert_last_argv "owo_mux_set_status passes valid status '$valid_status'" \
        ctl --socket "$safe_sock" session set-status --id 42 --status "$valid_status"
done

rm -f "$call_log"
# shellcheck disable=SC2016
run_helper 'owo_mux_set_status --id 42 --status needs_attention --subtitle '\''Waiting: "confirm" $HOME `id` ; *'\''' \
    "OWO_MUX_BIN=$stub_mux" \
    "OWO_MUX_SOCKET=$safe_sock" >/dev/null
# shellcheck disable=SC2016
assert_last_argv "owo_mux_set_status preserves subtitle metacharacters verbatim" \
    ctl --socket "$safe_sock" session set-status \
    --id 42 --status needs_attention --subtitle 'Waiting: "confirm" $HOME `id` ; *'

rm -f "$call_log"
run_helper 'owo_mux_set_status --id 42 --status running --subtitle ""' \
    "OWO_MUX_BIN=$stub_mux" \
    "OWO_MUX_SOCKET=$safe_sock" >/dev/null
assert_last_argv "owo_mux_set_status forwards empty --subtitle verbatim" \
    ctl --socket "$safe_sock" session set-status --id 42 --status running --subtitle ""

rm -f "$call_log"
run_helper 'owo_mux_set_status --id session-42 --status running --subtitle "-1 exit"' \
    "OWO_MUX_BIN=$stub_mux" \
    "OWO_MUX_SOCKET=$safe_sock" >/dev/null
assert_last_argv "owo_mux_set_status accepts session-<n> and leading-dash --subtitle" \
    ctl --socket "$safe_sock" session set-status --id session-42 --status running --subtitle "-1 exit"

for bad_status in idle RUNNING alert "" "running;id"; do
    rm -f "$call_log"
    set +e
    err="$(run_helper "owo_mux_set_status --id 42 --status '$bad_status'" "OWO_MUX_BIN=$stub_mux" "OWO_MUX_SOCKET=$safe_sock" 2>&1 >/dev/null)"
    rc=$?
    set -e
    check "owo_mux_set_status rejects invalid status '$bad_status'" [ "$rc" -ne 0 ]
    check "owo_mux_set_status prints stderr for invalid status '$bad_status'" [ -n "$err" ]
    assert_no_calls "owo_mux_set_status never calls owo-mux for invalid status '$bad_status'"
done

rm -f "$call_log"
set +e
err="$(run_helper 'owo_mux_set_status --id 42 --status bogus' "OWO_MUX_BIN=" "OWO_MUX_SOCKET=$scratch_folder/absent.sock" 2>&1 >/dev/null)"
rc=$?
set -e
check "owo_mux_set_status still rejects invalid status when owo-mux is absent" [ "$rc" -ne 0 ]
check "owo_mux_set_status prints stderr when offline invalid status rejected" [ -n "$err" ]

for bad_case in \
    'owo_mux_set_status --status running' \
    'owo_mux_set_status --id 0 --status running' \
    'owo_mux_set_status --id 00 --status running' \
    'owo_mux_set_status --id session-0 --status running' \
    'owo_mux_set_status --id abc --status running' \
    'owo_mux_set_status --id 42' \
    'owo_mux_set_status --id 42 --status running --subtitle'; do
    rm -f "$call_log"
    set +e
    run_helper "$bad_case" "OWO_MUX_BIN=$stub_mux" "OWO_MUX_SOCKET=$safe_sock" >/dev/null 2>&1
    rc=$?
    set -e
    check "owo_mux_set_status rejects malformed args ($bad_case)" [ "$rc" -ne 0 ]
    assert_no_calls "owo_mux_set_status skips owo-mux on malformed args ($bad_case)"
done

rm -f "$call_log"
rect_json='{"x":120,"y":40,"width":1280,"height":800,"selected":true}'
out="$(run_helper 'owo_mux_stage_rect --id 42' \
    "OWO_MUX_BIN=$stub_mux" \
    "OWO_MUX_SOCKET=$safe_sock" \
    "FAKE_OWO_MUX_STDOUT=$rect_json")"
check_eq "owo_mux_stage_rect prints JSON rect payload" "$rect_json" "$out"
assert_last_argv "owo_mux_stage_rect passes exact argv" \
    ctl --socket "$safe_sock" session stage-rect --id 42

rm -f "$call_log"
run_helper 'owo_mux_stage_rect --id session-42' \
    "OWO_MUX_BIN=$stub_mux" \
    "OWO_MUX_SOCKET=$safe_sock" >/dev/null
assert_last_argv "owo_mux_stage_rect accepts session-<n>" \
    ctl --socket "$safe_sock" session stage-rect --id session-42

for bad_case in \
    'owo_mux_stage_rect' \
    'owo_mux_stage_rect --id 0' \
    'owo_mux_stage_rect --id 00' \
    'owo_mux_stage_rect --id notanumber' \
    'owo_mux_stage_rect --id 42 --extra foo'; do
    rm -f "$call_log"
    set +e
    run_helper "$bad_case" "OWO_MUX_BIN=$stub_mux" "OWO_MUX_SOCKET=$safe_sock" >/dev/null 2>&1
    rc=$?
    set -e
    check "owo_mux_stage_rect rejects invalid args ($bad_case)" [ "$rc" -ne 0 ]
    assert_no_calls "owo_mux_stage_rect skips owo-mux on invalid args ($bad_case)"
done

rm -f "$call_log"
out="$(run_helper 'owo_mux_release_app --id 42' \
    "OWO_MUX_BIN=$stub_mux" \
    "OWO_MUX_SOCKET=$safe_sock" \
    'FAKE_OWO_MUX_STDOUT={"released":true}')"
check_eq "owo_mux_release_app prints JSON result" '{"released":true}' "$out"
assert_last_argv "owo_mux_release_app passes exact argv" \
    ctl --socket "$safe_sock" session release-app --id 42

rm -f "$call_log"
run_helper 'owo_mux_release_app --id session-42' \
    "OWO_MUX_BIN=$stub_mux" \
    "OWO_MUX_SOCKET=$safe_sock" >/dev/null
assert_last_argv "owo_mux_release_app accepts session-<n>" \
    ctl --socket "$safe_sock" session release-app --id session-42

for bad_case in \
    'owo_mux_release_app' \
    'owo_mux_release_app --id 0' \
    'owo_mux_release_app --id notanumber' \
    'owo_mux_release_app --id 42 --extra foo'; do
    rm -f "$call_log"
    set +e
    run_helper "$bad_case" "OWO_MUX_BIN=$stub_mux" "OWO_MUX_SOCKET=$safe_sock" >/dev/null 2>&1
    rc=$?
    set -e
    check "owo_mux_release_app rejects invalid args ($bad_case)" [ "$rc" -ne 0 ]
    assert_no_calls "owo_mux_release_app skips owo-mux on invalid args ($bad_case)"
done

rm -f "$call_log"
set +e
err="$(run_helper 'owo_mux_release_app --id 99' \
    "OWO_MUX_BIN=$stub_mux" \
    "OWO_MUX_SOCKET=$safe_sock" \
    'FAKE_OWO_MUX_STDERR={"error":"session not found"}' \
    'FAKE_OWO_MUX_EXIT=1' 2>&1)"
rc=$?
set -e
check "helper propagates non-zero exit from owo-mux ctl" [ "$rc" -eq 1 ]
check_eq "helper preserves stderr from owo-mux ctl" '{"error":"session not found"}' "$err"

for helper_call in \
    'owo_mux_register_app --title "Demo App" --bundle-id "com.example.demo"' \
    'owo_mux_set_status --id 42 --status running --subtitle "ok"' \
    'owo_mux_stage_rect --id 42' \
    'owo_mux_release_app --id 42'; do

    rm -f "$call_log"
    out_err="$(run_helper "$helper_call" "OWO_MUX_BIN=" "OWO_MUX_SOCKET=$safe_sock" 2>&1)"
    check "missing owo-mux bin is clean no-op ($helper_call)" [ -z "$out_err" ]
    assert_no_calls "missing owo-mux bin does not invoke stub ($helper_call)"

    rm -f "$call_log"
    out_err="$(run_helper "$helper_call" "OWO_MUX_BIN=$stub_mux" "OWO_MUX_SOCKET=$scratch_folder/not-running/control.sock" 2>&1)"
    check "absent control.sock is clean no-op ($helper_call)" [ -z "$out_err" ]
    assert_no_calls "absent control.sock does not invoke stub ($helper_call)"

    rm -f "$call_log"
    out_err="$(run_helper "$helper_call" "OWO_MUX_BIN=$stub_mux" "OWO_MUX_SOCKET=$safe_sock" "SSH_CONNECTION=10.0.0.2 50000 10.0.0.1 22" 2>&1)"
    check "SSH_CONNECTION is clean no-op ($helper_call)" [ -z "$out_err" ]
    assert_no_calls "SSH_CONNECTION does not invoke stub ($helper_call)"
done

rm -f "$call_log"
out_err="$(run_helper 'owo_mux_stage_rect --id 42' "OWO_MUX_BIN=$stub_mux" "OWO_MUX_SOCKET=$safe_sock" "SSH_TTY=/dev/ttys001" 2>&1)"
check "SSH_TTY is clean no-op" [ -z "$out_err" ]
assert_no_calls "SSH_TTY does not invoke stub"

rm -f "$call_log"
out_err="$(run_helper 'owo_mux_stage_rect --id 42' "OWO_MUX_BIN=$stub_mux" "OWO_MUX_SOCKET=$safe_sock" "SSH_CLIENT=10.0.0.2 50000 22" 2>&1)"
check "SSH_CLIENT is clean no-op" [ -z "$out_err" ]
assert_no_calls "SSH_CLIENT does not invoke stub"

unsafe_perm_sock="$scratch_folder/unsafe-perm/control.sock"
make_unix_socket "$unsafe_perm_sock" 0700 0644

world_perm_sock="$scratch_folder/world-perm/control.sock"
make_unix_socket "$world_perm_sock" 0700 0666

unsafe_dir_sock="$scratch_folder/unsafe-dir/control.sock"
make_unix_socket "$unsafe_dir_sock" 0777 0600

symlink_sock="$scratch_folder/symlink.sock"
ln -s "$safe_sock" "$symlink_sock"

dangling_symlink_sock="$scratch_folder/dangling-symlink.sock"
ln -s "$scratch_folder/does-not-exist.sock" "$dangling_symlink_sock"

symlink_parent_dir="$scratch_folder/symlink-parent"
ln -s "$scratch_folder/sock-dir" "$symlink_parent_dir"

regular_file_sock="$scratch_folder/regular-file.sock"
printf 'not a socket\n' > "$regular_file_sock"
chmod 0600 "$regular_file_sock"

# Safe socket under a group/other-writable, non-sticky ancestor (parent itself is 0700).
open_ancestor_sock="$scratch_folder/open-ancestor/inner/control.sock"
make_unix_socket "$open_ancestor_sock" 0700 0600
chmod 0777 "$scratch_folder/open-ancestor"

mkdir -p "$scratch_folder/real-ancestor"
chmod 0700 "$scratch_folder/real-ancestor"
make_unix_socket "$scratch_folder/real-ancestor/inner/control.sock" 0700 0600
ln -s "$scratch_folder/real-ancestor" "$scratch_folder/link-ancestor"

tab_char="$(printf '\t')"
cntrl_sock="$scratch_folder/ctl${tab_char}dir/control.sock"
make_unix_socket "$cntrl_sock" 0700 0600

for bad_sock_desc in \
    "unsticky writable ancestor|$open_ancestor_sock" \
    "non-root symlinked ancestor|$scratch_folder/link-ancestor/inner/control.sock" \
    "control character in path|$cntrl_sock" \
    "trailing slash on safe socket|$safe_sock/" \
    "0644 socket|$unsafe_perm_sock" \
    "0666 socket|$world_perm_sock" \
    "0777 parent dir|$unsafe_dir_sock" \
    "symlink socket|$symlink_sock" \
    "dangling symlink socket|$dangling_symlink_sock" \
    "symlinked parent dir|$symlink_parent_dir/control.sock" \
    "regular file socket|$regular_file_sock" \
    "trailing slash on unsafe socket|$unsafe_perm_sock/" \
    "trailing slash on regular file|$regular_file_sock/" \
    "relative socket path|relative/control.sock" \
    "dot-dot traversal socket|$scratch_folder/sock-dir/../sock-dir/control.sock"; do
    desc="${bad_sock_desc%%|*}"
    bad_sock="${bad_sock_desc#*|}"
    rm -f "$call_log"
    set +e
    err="$(run_helper 'owo_mux_register_app --title "Untrusted" --app-name "Untrusted"' \
        "OWO_MUX_BIN=$stub_mux" \
        "OWO_MUX_SOCKET=$bad_sock" 2>&1 >/dev/null)"
    rc=$?
    set -e
    check "rejects $desc with non-zero exit" [ "$rc" -ne 0 ]
    check "reports stderr when rejecting $desc" [ -n "$err" ]
    assert_no_calls "never invokes owo-mux for $desc"
done

sticky_ancestor_sock="$scratch_folder/sticky-ancestor/inner/control.sock"
make_unix_socket "$sticky_ancestor_sock" 0700 0600
chmod 1777 "$scratch_folder/sticky-ancestor"
rm -f "$call_log"
set +e
run_helper 'owo_mux_release_app --id 3' \
    "OWO_MUX_BIN=$stub_mux" \
    "OWO_MUX_SOCKET=$sticky_ancestor_sock" >/dev/null
rc=$?
set -e
check "sticky world-writable ancestor exits zero" [ "$rc" -eq 0 ]
assert_last_argv "accepts safe socket under sticky world-writable ancestor" \
    ctl --socket "$sticky_ancestor_sock" session release-app --id 3

rm -f "$call_log"
# shellcheck disable=SC2016
actual_path="$(run_helper 'owo_mux_set_status --id 42 --status running >/dev/null; printf "%s" "$PATH"' \
    "OWO_MUX_BIN=$stub_mux" \
    "OWO_MUX_SOCKET=$safe_sock")"
check_eq "sourcing and calling helpers preserves PATH" "$PATH" "$actual_path"

stub_owo="$fake_bin/owo"
cp "$stub_mux" "$stub_owo"
chmod +x "$stub_owo"

out="$(run_helper 'owo_bin' "OWO_BIN=$stub_owo")"
check_eq "owo_bin honors explicit OWO_BIN" "$stub_owo" "$out"

out="$(run_helper 'owo_bin' "PATH=$fake_bin:/usr/bin:/bin")"
check_eq "owo_bin resolves owo from PATH" "$stub_owo" "$out"

out="$(run_helper 'owo() { echo fake; }; owo_bin' "PATH=$fake_bin:/usr/bin:/bin" "HOME=$scratch_folder/empty-home" || true)"
check "owo_bin ignores shell function named owo" [ "$out" != "owo" ]

set +e
run_helper 'owo_bin' "OWO_BIN=" >/dev/null 2>&1
rc=$?
set -e
check "owo_bin fails when OWO_BIN is empty" [ "$rc" -ne 0 ]

rm -f "$call_log"
ui_json='{"opened_in":"mux"}'
out="$(run_helper 'owo_ui_open print/jobs --detach --json' \
    "OWO_BIN=$stub_owo" \
    "FAKE_OWO_MUX_STDOUT=$ui_json")"
check_eq "owo_ui_open prints --json payload" "$ui_json" "$out"
assert_last_argv "owo_ui_open forwards surface/subpath and flags" \
    ui print/jobs --detach --json

rm -f "$call_log"
browser_json='{"opened_in":"browser","url":"http://127.0.0.1:41234/hardware#t=00000000000000000000000000000000/setup"}'
out="$(run_helper 'owo_ui_open --browser --detach --no-open --json --idle-timeout-secs 15 hardware/setup' \
    "OWO_BIN=$stub_owo" \
    "FAKE_OWO_MUX_STDOUT=$browser_json")"
check_eq "owo_ui_open prints browser --json payload" "$browser_json" "$out"
assert_last_argv "owo_ui_open normalizes target before flags" \
    ui hardware/setup --browser --detach --no-open --json --idle-timeout-secs 15

max_subpath="$(python3 -c 'print("a" * 128)')"
rm -f "$call_log"
# shellcheck disable=SC2016
run_helper 'owo_ui_open "print/$max_subpath" --detach' "OWO_BIN=$stub_owo" "max_subpath=$max_subpath" >/dev/null
assert_last_argv "owo_ui_open accepts 128-byte subpath boundary" \
    ui "print/$max_subpath" --detach

for valid_surface in config mux speak hardware macros maker install approve print room; do
    rm -f "$call_log"
    run_helper "owo_ui_open '$valid_surface' --detach" "OWO_BIN=$stub_owo" >/dev/null
    assert_last_argv "owo_ui_open accepts canonical surface $valid_surface" \
        ui "$valid_surface" --detach
done

long_subpath="$(python3 -c 'print("a" * 129)')"
# shellcheck disable=SC2016
for bad_ui_case in \
    'owo_ui_open' \
    'owo_ui_open "" print' \
    'owo_ui_open bogus' \
    'owo_ui_open rooms' \
    'owo_ui_open harness' \
    'owo_ui_open control' \
    'owo_ui_open print/' \
    'owo_ui_open print//jobs' \
    'owo_ui_open print/../etc' \
    'owo_ui_open print/-bad' \
    'owo_ui_open print/a/-b' \
    'owo_ui_open print/a.b' \
    'owo_ui_open "print/a${tab_char}b"' \
    'owo_ui_open "print/$long_subpath"' \
    'owo_ui_open print --idle-timeout-secs 0' \
    'owo_ui_open print --idle-timeout-secs abc' \
    'owo_ui_open print --idle-timeout-secs' \
    'owo_ui_open print --bogus' \
    'owo_ui_open print mux'; do
    rm -f "$call_log"
    set +e
    err="$(run_helper "$bad_ui_case" "OWO_BIN=$stub_owo" "long_subpath=$long_subpath" "tab_char=$tab_char" 2>&1 >/dev/null)"
    rc=$?
    set -e
    check "owo_ui_open rejects invalid args ($bad_ui_case)" [ "$rc" -ne 0 ]
    check "owo_ui_open prints stderr for ($bad_ui_case)" [ -n "$err" ]
    assert_no_calls "owo_ui_open skips owo on invalid args ($bad_ui_case)"
done

rm -f "$call_log"
set +e
err="$(run_helper 'owo_ui_open print --detach' "OWO_BIN=$stub_owo" "FAKE_OWO_MUX_EXIT=7" "FAKE_OWO_MUX_STDERR=boom" 2>&1 >/dev/null)"
rc=$?
set -e
check_eq "owo_ui_open propagates non-zero owo exit code" "7" "$rc"
check_eq "owo_ui_open propagates owo stderr" "boom" "$err"

rm -f "$call_log"
set +e
err="$(run_helper 'owo_ui_open print --detach --json' "OWO_BIN=" 2>&1 >/dev/null)"
rc=$?
set -e
check "owo_ui_open fails closed when owo is missing" [ "$rc" -ne 0 ]
check "owo_ui_open reports missing owo on stderr" [ -n "$err" ]
assert_no_calls "owo_ui_open never calls owo when missing"

gap2_home="$scratch_folder/gap2-home"
mkdir -p "$gap2_home"
chmod 0700 "$gap2_home"
canonical_sock="$gap2_home/Library/Application Support/owo/mux/control.sock"
legacy_sock="$gap2_home/Library/Application Support/owo-mux/control.sock"

out="$(run_helper 'owo_mux_socket_path' "HOME=$gap2_home")"
check_eq "owo_mux_socket_path defaults to canonical owo/mux/control.sock when neither exists" "$canonical_sock" "$out"

make_unix_socket "$legacy_sock" 0700 0600
out="$(run_helper 'owo_mux_socket_path' "HOME=$gap2_home")"
check_eq "owo_mux_socket_path returns canonical owo/mux/control.sock and never falls back to legacy owo-mux/control.sock" "$canonical_sock" "$out"

make_unix_socket "$canonical_sock" 0700 0600
out="$(run_helper 'owo_mux_socket_path' "HOME=$gap2_home")"
check_eq "owo_mux_socket_path uses canonical owo/mux/control.sock when both exist" "$canonical_sock" "$out"

rm -f "$call_log"
run_helper 'owo_mux_stage_rect --id 5' "HOME=$gap2_home" "OWO_MUX_BIN=$stub_mux" >/dev/null
assert_last_argv "owo_mux_stage_rect uses canonical owo/mux/control.sock when both exist" \
    ctl --socket "$canonical_sock" session stage-rect --id 5

chmod 0644 "$canonical_sock"
out="$(run_helper 'owo_mux_socket_path' "HOME=$gap2_home")"
check_eq "owo_mux_socket_path keeps unsafe canonical socket rather than falling back to legacy" "$canonical_sock" "$out"
rm -f "$call_log"
set +e
err="$(run_helper 'owo_mux_stage_rect --id 5' "HOME=$gap2_home" "OWO_MUX_BIN=$stub_mux" 2>&1 >/dev/null)"
rc=$?
set -e
check "rejects unsafe canonical socket without falling back to safe legacy socket" [ "$rc" -ne 0 ]
check "reports stderr when rejecting unsafe canonical socket" [ -n "$err" ]
assert_no_calls "never invokes owo-mux when canonical socket is unsafe"

rm -f "$canonical_sock"
ln -s "$legacy_sock" "$canonical_sock"
out="$(run_helper 'owo_mux_socket_path' "HOME=$gap2_home")"
check_eq "owo_mux_socket_path keeps symlinked canonical socket rather than falling back to legacy" "$canonical_sock" "$out"
rm -f "$call_log"
set +e
err="$(run_helper 'owo_mux_stage_rect --id 5' "HOME=$gap2_home" "OWO_MUX_BIN=$stub_mux" 2>&1 >/dev/null)"
rc=$?
set -e
check "rejects symlinked canonical socket without falling back to safe legacy socket" [ "$rc" -ne 0 ]
assert_no_calls "never invokes owo-mux when canonical socket is a symlink"

app_home="$scratch_folder/app-home"
mkdir -p "$app_home/.local/bin" "$app_home/Applications/OwO Mux.app/Contents/MacOS"
app_bundle_bin="$app_home/Applications/OwO Mux.app/Contents/MacOS/owo-mux"
local_legacy_bin="$app_home/.local/bin/owo-mux"
printf '#!/bin/sh\nexit 0\n' > "$app_bundle_bin"
printf '#!/bin/sh\nexit 0\n' > "$local_legacy_bin"
chmod +x "$app_bundle_bin" "$local_legacy_bin"
out="$(run_helper 'owo_mux_bin' "HOME=$app_home" "PATH=/usr/bin:/bin")"
check_eq "owo_mux_bin prefers OwO Mux.app bundle over legacy .local/bin when absent from PATH" "$app_bundle_bin" "$out"

if [ "$failure_count" -ne 0 ]; then
    echo "$failure_count check(s) failed"
    exit 1
fi
echo "all checks passed"

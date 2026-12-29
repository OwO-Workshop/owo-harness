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

safe_sock="$scratch_folder/sock-dir/owod.sock"
make_unix_socket "$safe_sock" 0700 0600

fake_bin="$scratch_folder/bin"
mkdir -p "$fake_bin"
stub_owo="$fake_bin/owo"
call_log="$scratch_folder/calls.jsonl"

cat > "$stub_owo" <<'EOF'
#!/bin/bash
set -euo pipefail
python3 - "$FAKE_OWO_LOG" "${OWO_CTL_SOCK:-}" "$@" <<'PY'
import json, sys

log_path, sock = sys.argv[1], sys.argv[2]
with open(log_path, "a", encoding="utf-8") as fh:
    fh.write(json.dumps({"sock": sock, "argv": sys.argv[3:]}) + "\n")
PY
if [ -n "${FAKE_OWO_STDOUT:-}" ]; then
    printf '%s\n' "$FAKE_OWO_STDOUT"
fi
if [ -n "${FAKE_OWO_STDERR:-}" ]; then
    printf '%s\n' "$FAKE_OWO_STDERR" >&2
fi
exit "${FAKE_OWO_EXIT:-0}"
EOF
chmod +x "$stub_owo"

# Sources owo-mux.sh in a clean env (HOME, PATH, stub log, plus extra VAR=value args) and runs <snippet>.
run_helper() {
    local snippet="$1"
    shift
    env -i \
        "HOME=$fake_home" \
        "PATH=$PATH" \
        "FAKE_OWO_LOG=$call_log" \
        "$@" \
        "$shell_bin" -c "set -eu; source \"$lib_path\"; $snippet"
}

# Checks the stub owo's last logged argv equals the expected words; counts a failure otherwise.
assert_last_argv() {
    local description="$1"
    shift
    if python3 - "$call_log" "$@" <<'PY'
import json, sys

log_path = sys.argv[1]
expected = sys.argv[2:]
with open(log_path, "r", encoding="utf-8") as fh:
    lines = [line.strip() for line in fh if line.strip()]
assert lines, "expected at least one owo invocation"
actual = json.loads(lines[-1])["argv"]
assert actual == expected, f"argv mismatch:\n  expected: {expected!r}\n  actual:   {actual!r}"
PY
    then
        echo "ok    $description"
    else
        echo "FAIL  $description"
        failure_count=$((failure_count + 1))
    fi
}

# Checks the stub owo was never called since the call log was last cleared.
assert_no_calls() {
    local description="$1"
    if [ ! -s "$call_log" ]; then
        echo "ok    $description"
    else
        echo "FAIL  $description (unexpected calls: $(cat "$call_log"))"
        failure_count=$((failure_count + 1))
    fi
}

out="$(run_helper 'owo_ctl_socket_path' "HOME=$fake_home")"
check_eq "owo_ctl_socket_path defaults to ~/.owo/global/run/owod.sock" "$fake_home/.owo/global/run/owod.sock" "$out"

out="$(run_helper 'owo_mux_socket_path' "HOME=$fake_home" "OWO_HOME=$scratch_folder/custom-owo")"
check_eq "owo_mux_socket_path honors OWO_HOME/global/run/owod.sock" "$scratch_folder/custom-owo/global/run/owod.sock" "$out"

out="$(run_helper 'owo_ctl_socket_path' "HOME=$fake_home" "OWO_RUNTIME_DIR=$scratch_folder/rt")"
check_eq "owo_ctl_socket_path honors OWO_RUNTIME_DIR/owod.sock" "$scratch_folder/rt/owod.sock" "$out"

out="$(run_helper 'owo_ctl_socket_path' "HOME=$fake_home" "OWO_CTL_SOCK=$safe_sock" "OWO_RUNTIME_DIR=$scratch_folder/rt")"
check_eq "owo_ctl_socket_path prioritizes OWO_CTL_SOCK" "$safe_sock" "$out"

if [ "$(uname -s)" = "Darwin" ] && [ -n "$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)" ]; then
    long_owo="$scratch_folder/$(python3 -c 'print("a" * 95)')"
    expected_darwin_tmp="$(getconf DARWIN_USER_TEMP_DIR)"
    expected_darwin_tmp="${expected_darwin_tmp%/}/owo/owod.sock"
    out="$(run_helper 'owo_ctl_socket_path' "HOME=$fake_home" "OWO_HOME=$long_owo")"
    check_eq "owo_ctl_socket_path falls back to DARWIN_USER_TEMP_DIR when >103 bytes" "$expected_darwin_tmp" "$out"
fi

out="$(run_helper 'owo_bin' "OWO_BIN=$stub_owo")"
check_eq "owo_bin honors explicit OWO_BIN" "$stub_owo" "$out"

out="$(run_helper 'owo_bin' "PATH=$fake_bin:/usr/bin:/bin")"
check_eq "owo_bin resolves owo from PATH" "$stub_owo" "$out"

out="$(run_helper 'owo() { echo fake; }; owo_bin' "PATH=$fake_bin:/usr/bin:/bin" "HOME=$scratch_folder/empty-home" || true)"
check_eq "owo_bin ignores shell function named owo" "$stub_owo" "$out"

set +e
run_helper 'owo_bin' "OWO_BIN=" >/dev/null 2>&1
rc=$?
set -e
check "owo_bin fails when OWO_BIN is empty" [ "$rc" -ne 0 ]

rel_home="$scratch_folder/rel-home"
mkdir -p "$rel_home/.owo/global/releases/current/bin" "$rel_home/.local/bin"
cp "$stub_owo" "$rel_home/.owo/global/releases/current/bin/owo"
cp "$stub_owo" "$rel_home/.owo/global/releases/current/owo"
cp "$stub_owo" "$rel_home/.local/bin/owo"
chmod +x "$rel_home/.owo/global/releases/current/bin/owo" "$rel_home/.owo/global/releases/current/owo" "$rel_home/.local/bin/owo"
out="$(run_helper 'owo_bin' "HOME=$rel_home" "PATH=/usr/bin:/bin")"
check_eq "owo_bin prefers releases/current/bin/owo" "$rel_home/.owo/global/releases/current/bin/owo" "$out"
rm -f "$rel_home/.owo/global/releases/current/bin/owo"
out="$(run_helper 'owo_bin' "HOME=$rel_home" "PATH=/usr/bin:/bin")"
check_eq "owo_bin falls back to releases/current/owo" "$rel_home/.owo/global/releases/current/owo" "$out"
rm -f "$rel_home/.owo/global/releases/current/owo"
out="$(run_helper 'owo_bin' "HOME=$rel_home" "PATH=/usr/bin:/bin")"
check_eq "owo_bin falls back to ~/.local/bin/owo" "$rel_home/.local/bin/owo" "$out"

rm -f "$call_log"
out="$(run_helper 'owo_ctl_discover' "OWO_BIN=$stub_owo" "OWO_CTL_SOCK=$safe_sock" 'FAKE_OWO_STDOUT={"services":[]}')"
check_eq "owo_ctl_discover prints JSON" '{"services":[]}' "$out"
assert_last_argv "owo_ctl_discover invokes owo --discover" --discover

rm -f "$call_log"
run_helper 'owo_ctl_discover ptyd' "OWO_BIN=$stub_owo" "OWO_CTL_SOCK=$safe_sock" >/dev/null
assert_last_argv "owo_ctl_discover forwards service_id" --discover ptyd

rm -f "$call_log"
run_helper 'owo_ctl_state mux caffeine' "OWO_BIN=$stub_owo" "OWO_CTL_SOCK=$safe_sock" >/dev/null
assert_last_argv "owo_ctl_state invokes owo --state <service> <key>" --state mux caffeine

rm -f "$call_log"
run_helper 'owo_ctl_config_get display.biome' "OWO_BIN=$stub_owo" "OWO_CTL_SOCK=$safe_sock" >/dev/null
assert_last_argv "owo_ctl_config_get invokes owo config get <key>" config get display.biome

rm -f "$call_log"
run_helper 'owo_ctl_config_set display.biome=minimal display.color_scheme=slate-dark display.audio=false' "OWO_BIN=$stub_owo" "OWO_CTL_SOCK=$safe_sock" >/dev/null
assert_last_argv "owo_ctl_config_set invokes owo config set" config set display.biome=minimal display.color_scheme=slate-dark display.audio=false

rm -f "$call_log"
run_helper 'owo_ctl_doctor --fix --strict' "OWO_BIN=$stub_owo" >/dev/null
assert_last_argv "owo_ctl_doctor invokes owo doctor" doctor --fix --strict

rm -f "$call_log"
run_helper 'owo_ctl_daemon status' "OWO_BIN=$stub_owo" >/dev/null
assert_last_argv "owo_ctl_daemon invokes owo daemon status" daemon status

long_state_key="$(python3 -c 'print("k" * 65)')"
for bad_ctl_case in \
    'owo_ctl_discover BAD_SVC' \
    'owo_ctl_discover UPPER' \
    'owo_ctl_discover a b' \
    'owo_ctl_state' \
    'owo_ctl_state BAD_SVC' \
    'owo_ctl_state mux ../bad' \
    'owo_ctl_state mux --json' \
    'owo_ctl_state mux UPPER' \
    "owo_ctl_state mux $long_state_key" \
    'owo_ctl_config_get ../bad' \
    'owo_ctl_config_get --help' \
    'owo_ctl_config_get BAD.KEY' \
    'owo_ctl_config_set' \
    'owo_ctl_config_set noequals' \
    'owo_ctl_config_set ../bad=1' \
    'owo_ctl_config_set --dry-run=true' \
    'owo_ctl_doctor --bogus' \
    'owo_ctl_daemon' \
    'owo_ctl_daemon explode'; do
    rm -f "$call_log"
    set +e
    err="$(run_helper "$bad_ctl_case" "OWO_BIN=$stub_owo" "OWO_CTL_SOCK=$safe_sock" 2>&1 >/dev/null)"
    rc=$?
    set -e
    check "rejects invalid args ($bad_ctl_case)" [ "$rc" -ne 0 ]
    check "prints stderr on invalid args ($bad_ctl_case)" [ -n "$err" ]
    assert_no_calls "never invokes owo on invalid args ($bad_ctl_case)"
done

rm -f "$call_log"
# shellcheck disable=SC2016
run_helper 'owo_ptyd_session_create --cwd "/tmp/work dir" --program "/bin/zsh" --title "Ticket 178" --arg "-lic" --arg '\''echo "$HOME" `id` ; *'\''' \
    "OWO_BIN=$stub_owo" \
    "OWO_CTL_SOCK=$safe_sock" >/dev/null
check "owo_ptyd_session_create passes JSON payload to owo ptyd session_create" python3 - "$call_log" "$safe_sock" <<'PY'
import json, sys

with open(sys.argv[1], encoding="utf-8") as fh:
    rec = json.loads(fh.read().strip().splitlines()[-1])
assert rec["sock"] == sys.argv[2]
assert rec["argv"][:3] == ["ptyd", "session_create", "--json"]
payload = json.loads(rec["argv"][3])
assert payload == {
    "title": "Ticket 178",
    "cwd": "/tmp/work dir",
    "program": "/bin/zsh",
    "args": ["-lic", 'echo "$HOME" `id` ; *'],
}, payload
PY

for bad_session_case in \
    'owo_ptyd_session_create' \
    'owo_ptyd_session_create --cwd "" --program /bin/sh' \
    'owo_ptyd_session_create --cwd /tmp --program ""' \
    'owo_ptyd_session_create --cwd /tmp --program /bin/sh --unknown x'; do
    rm -f "$call_log"
    set +e
    run_helper "$bad_session_case" "OWO_BIN=$stub_owo" "OWO_CTL_SOCK=$safe_sock" >/dev/null 2>&1
    rc=$?
    set -e
    check "owo_ptyd_session_create rejects invalid args ($bad_session_case)" [ "$rc" -ne 0 ]
    assert_no_calls "owo_ptyd_session_create skips owo on invalid args ($bad_session_case)"
done

rm -f "$call_log"
out_err="$(run_helper 'owo_ptyd_session_create --cwd /tmp --program /bin/sh' "OWO_BIN=" "OWO_CTL_SOCK=$safe_sock" 2>&1)"
check "missing owo bin is clean no-op for owo_ptyd_session_create" [ -z "$out_err" ]
assert_no_calls "missing owo bin skips stub"

rm -f "$call_log"
out_err="$(run_helper 'owo_ptyd_session_create --cwd /tmp --program /bin/sh' "OWO_BIN=$stub_owo" "OWO_CTL_SOCK=$scratch_folder/absent/owod.sock" 2>&1)"
check "absent owod.sock is clean no-op for owo_ptyd_session_create" [ -z "$out_err" ]
assert_no_calls "absent owod.sock skips stub"

for ssh_var in "SSH_CONNECTION=10.0.0.2 50000 10.0.0.1 22" "SSH_TTY=/dev/ttys001" "SSH_CLIENT=10.0.0.2 50000 22"; do
    rm -f "$call_log"
    out_err="$(run_helper 'owo_ptyd_session_create --cwd /tmp --program /bin/sh' "OWO_BIN=$stub_owo" "OWO_CTL_SOCK=$safe_sock" "$ssh_var" 2>&1)"
    check "$ssh_var is clean no-op" [ -z "$out_err" ]
    assert_no_calls "$ssh_var skips stub"
done

unsafe_perm_sock="$scratch_folder/unsafe-perm/owod.sock"
make_unix_socket "$unsafe_perm_sock" 0700 0644

world_perm_sock="$scratch_folder/world-perm/owod.sock"
make_unix_socket "$world_perm_sock" 0700 0666

unsafe_dir_sock="$scratch_folder/unsafe-dir/owod.sock"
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

open_ancestor_sock="$scratch_folder/open-ancestor/inner/owod.sock"
make_unix_socket "$open_ancestor_sock" 0700 0600
chmod 0777 "$scratch_folder/open-ancestor"

mkdir -p "$scratch_folder/real-ancestor"
chmod 0700 "$scratch_folder/real-ancestor"
make_unix_socket "$scratch_folder/real-ancestor/inner/owod.sock" 0700 0600
ln -s "$scratch_folder/real-ancestor" "$scratch_folder/link-ancestor"

tab_char="$(printf '\t')"
cntrl_sock="$scratch_folder/ctl${tab_char}dir/owod.sock"
make_unix_socket "$cntrl_sock" 0700 0600

for bad_sock_desc in \
    "unsticky writable ancestor|$open_ancestor_sock" \
    "non-root symlinked ancestor|$scratch_folder/link-ancestor/inner/owod.sock" \
    "control character in path|$cntrl_sock" \
    "trailing slash on safe socket|$safe_sock/" \
    "0644 socket|$unsafe_perm_sock" \
    "0666 socket|$world_perm_sock" \
    "0777 parent dir|$unsafe_dir_sock" \
    "symlink socket|$symlink_sock" \
    "dangling symlink socket|$dangling_symlink_sock" \
    "symlinked parent dir|$symlink_parent_dir/owod.sock" \
    "regular file socket|$regular_file_sock" \
    "relative socket path|relative/owod.sock" \
    "dot-dot traversal socket|$scratch_folder/sock-dir/../sock-dir/owod.sock"; do
    desc="${bad_sock_desc%%|*}"
    bad_sock="${bad_sock_desc#*|}"
    rm -f "$call_log"
    set +e
    err="$(run_helper 'owo_ptyd_session_create --cwd /tmp --program /bin/sh' \
        "OWO_BIN=$stub_owo" \
        "OWO_CTL_SOCK=$bad_sock" 2>&1 >/dev/null)"
    rc=$?
    set -e
    check "rejects $desc with non-zero exit" [ "$rc" -ne 0 ]
    check "reports stderr when rejecting $desc" [ -n "$err" ]
    assert_no_calls "never invokes owo for $desc"
done

sticky_ancestor_sock="$scratch_folder/sticky-ancestor/inner/owod.sock"
make_unix_socket "$sticky_ancestor_sock" 0700 0600
chmod 1777 "$scratch_folder/sticky-ancestor"
rm -f "$call_log"
set +e
run_helper 'owo_ctl_discover' \
    "OWO_BIN=$stub_owo" \
    "OWO_CTL_SOCK=$sticky_ancestor_sock" >/dev/null
rc=$?
set -e
check "sticky world-writable ancestor exits zero" [ "$rc" -eq 0 ]
assert_last_argv "accepts safe socket under sticky world-writable ancestor" --discover

rm -f "$call_log"
# shellcheck disable=SC2016
actual_path="$(run_helper 'owo_ctl_discover >/dev/null; printf "%s" "$PATH"' \
    "OWO_BIN=$stub_owo" \
    "OWO_CTL_SOCK=$safe_sock")"
check_eq "sourcing and calling helpers preserves PATH" "$PATH" "$actual_path"

if [ "$failure_count" -ne 0 ]; then
    echo "$failure_count check(s) failed"
    exit 1
fi
echo "all checks passed"

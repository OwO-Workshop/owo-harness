#!/bin/bash
set -euo pipefail
# The checks for artifact.sh - run it with: bash tools/artifact/test.sh
# Every run gets a throwaway HOME and a fake opener, so no browser opens and the real $OWO_HOME is never touched

script_path="$(cd "$(dirname "$0")" && pwd)/artifact.sh"
scratch_folder="$(mktemp -d)"
trap 'rm -rf "$scratch_folder"' EXIT

fake_home="$scratch_folder/home"
artifact_folder="$fake_home/.owo/artifacts"
opened_record="$scratch_folder/opened"
fake_bin="$scratch_folder/bin"
mkdir -p "$fake_home" "$fake_bin"

# The fake opener writes down what it was asked to open, in place of a browser
printf '#!/bin/bash\nprintf "%%s\\n" "$1" >> "%s"\n' "$opened_record" > "$fake_bin/fake-opener"
# The fake scp serves files from $scratch_folder/remotes/<host>/<relpath> so tests cover both .owo and legacy context/ pull paths
cat > "$fake_bin/scp" <<EOF
#!/bin/bash
set -euo pipefail
src="\${@: -2:1}"
dst="\${@: -1}"
host="\${src%%:*}"
rel="\${src#*:}"
if [ "\$host" = "deniedbox" ]; then
    echo "scp: \$rel: Permission denied" >&2
    exit 1
fi
target="$scratch_folder/remotes/\$host/\$rel"
if [ -f "\$target" ]; then
    cp "\$target" "\$dst"
    exit 0
fi
echo "scp: \$rel: No such file or directory" >&2
exit 1
EOF
chmod +x "$fake_bin/fake-opener" "$fake_bin/scp"

failure_count=0

# Prints ok or FAIL for one check, and counts the failures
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

# env -i keeps this machine's own SSH and editor variables out, so each run sees only the session we give it
clean_sys_path="/usr/bin:/bin"
run_local() {
    env -i HOME="$fake_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" "$@" 2>&1
}
run_remote() {
    env -i HOME="$fake_home" PATH="$fake_bin:$clean_sys_path" SSH_CONNECTION='10.0.0.2 50000 10.0.0.1 22' ARTIFACT_SSH_HOST=devbox ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" "$@" 2>&1
}
contains() { printf '%s' "$1" | grep -qF -- "$2"; }
nothing_opened() { [ ! -s "$opened_record" ]; }
last_log_line() { tail -n 1 "$artifact_folder/log.tsv"; }

echo '<html><body>audit</body></html>' > "$scratch_folder/page.html"

# Nothing opened yet - there's nothing to reopen
set +e
output="$(run_local)"; exit_code=$?
set -e
check "empty log exits 1 with a message" [ "$exit_code" -eq 1 ]
check "empty log says how to open one" contains "$output" "no artifacts yet"

# Local file - stored under a short safe name, logged, opened, and latest points at it
output="$(run_local open "Audit Report: Q4!" "$scratch_folder/page.html")"
check "local file prints the block" contains "$output" "📄 Artifact - Audit Report: Q4!"
check "local file stored under a safe short name" cmp -s "$scratch_folder/page.html" "$artifact_folder/audit-report-q4.html"
check "local file opened from the stable folder" [ "$(cat "$opened_record")" = "$artifact_folder/audit-report-q4.html" ]
check "local file logged" contains "$(last_log_line)" "	Audit Report: Q4!	$artifact_folder/audit-report-q4.html"
check "latest.html points at it" [ "$(readlink "$artifact_folder/latest.html")" = "audit-report-q4.html" ]

# Local URL - opened as given, never copied
rm -f "$opened_record"
output="$(run_local open "Design doc" "https://example.com/doc?id=1&tab=2")"
check "url opened as given" [ "$(cat "$opened_record")" = "https://example.com/doc?id=1&tab=2" ]
check "url logged" contains "$(last_log_line)" "	Design doc	https://example.com/doc?id=1&tab=2"
check "url prints the block with the url" contains "$output" "   https://example.com/doc?id=1&tab=2"

# Remote URL - the block with the URL, and nothing launched on the server
rm -f "$opened_record"
output="$(run_remote open "Remote doc" "https://example.com/remote")"
check "remote url launches nothing" nothing_opened
check "remote url prints the block" [ "$output" = "$(printf '📄 Artifact - Remote doc\n   https://example.com/remote')" ]

# Remote URL in a remote editor's terminal - its BROWSER helper opens it on the laptop
env -i HOME="$fake_home" PATH="$fake_bin:$PATH" SSH_CONNECTION='10.0.0.2 50000 10.0.0.1 22' VSCODE_IPC_HOOK_CLI=/tmp/fake.sock BROWSER="$fake_bin/fake-opener" bash "$script_path" open "Editor doc" "https://example.com/editor" > /dev/null 2>&1
check "remote editor url goes to its BROWSER" [ "$(cat "$opened_record")" = "https://example.com/editor" ]
rm -f "$opened_record"

# Remote file - the block with the short pull command, nothing launched, latest points at it
output="$(run_remote open "Remote page" "$scratch_folder/page.html")"
check "remote file launches nothing" nothing_opened
check "remote file prints the pull command" [ "$output" = "$(printf '📄 Artifact - Remote page\n   artifact pull devbox')" ]
check "remote file moves latest.html" [ "$(readlink "$artifact_folder/latest.html")" = "remote-page.html" ]

# Reopen - list numbers the newest first, a number and no argument both reopen
output="$(run_local list)"
check "list puts the newest first" contains "$(printf '%s' "$output" | head -n 1)" " 1  "
check "list names the newest" contains "$(printf '%s' "$output" | head -n 1)" "Remote page"
rm -f "$opened_record"
run_local 4 > /dev/null
check "a number reopens that one" [ "$(cat "$opened_record")" = "https://example.com/doc?id=1&tab=2" ]
rm -f "$opened_record"
run_local > /dev/null
check "no argument reopens the latest" [ "$(cat "$opened_record")" = "$artifact_folder/remote-page.html" ]
check "reopening adds no log line" [ "$(wc -l < "$artifact_folder/log.tsv" | tr -d ' ')" -eq 5 ]

# The same title again is an update - one file, and list shows it once
run_local open "Audit Report: Q4!" "$scratch_folder/page.html" > /dev/null
check "an update keeps one entry in list" [ "$(run_local list | grep -c 'Audit Report')" -eq 1 ]

# Pull - fetches the host's latest file from .owo first, and falls back to legacy context/ for mixed-version hosts
mkdir -p "$scratch_folder/remotes/devbox/.owo/artifacts"
echo '<html><body>from devbox</body></html>' > "$scratch_folder/remotes/devbox/.owo/artifacts/latest.html"
rm -f "$opened_record"
run_local pull devbox > /dev/null
check "pull stores the host's latest (.owo)" cmp -s "$scratch_folder/remotes/devbox/.owo/artifacts/latest.html" "$artifact_folder/devbox-latest.html"
check "pull opens it" [ "$(cat "$opened_record")" = "$artifact_folder/devbox-latest.html" ]

mkdir -p "$scratch_folder/remotes/legacybox/context/artifacts"
echo '<html><body>from legacybox</body></html>' > "$scratch_folder/remotes/legacybox/context/artifacts/latest.html"
rm -f "$opened_record"
run_local pull legacybox > /dev/null
check "pull falls back to legacy context/artifacts/latest.html" cmp -s "$scratch_folder/remotes/legacybox/context/artifacts/latest.html" "$artifact_folder/legacybox-latest.html"
check "pull fallback opens it" [ "$(cat "$opened_record")" = "$artifact_folder/legacybox-latest.html" ]

# Explicit OWO_HOME overrides default ~/.owo (and works when HOME is unset)
explicit_owo="$scratch_folder/explicit-owo"
rm -f "$opened_record"
env -i HOME="$fake_home" OWO_HOME="$explicit_owo" PATH="$fake_bin:$PATH" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Explicit Home" "$scratch_folder/page.html" > /dev/null
check "explicit OWO_HOME stores artifact under OWO_HOME/artifacts" cmp -s "$scratch_folder/page.html" "$explicit_owo/artifacts/explicit-home.html"

rm -f "$opened_record"
no_home_output="$(env -i OWO_HOME="$explicit_owo" PATH="$fake_bin:$PATH" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "No Home" "$scratch_folder/page.html" 2>&1)"
check "explicit OWO_HOME works with unset HOME" cmp -s "$scratch_folder/page.html" "$explicit_owo/artifacts/no-home.html"
check "unset HOME keeps full path in block" contains "$no_home_output" "$explicit_owo/artifacts/no-home.html"

# Legacy ~/context fallback when ~/.owo is absent
legacy_home="$scratch_folder/legacy-home"
mkdir -p "$legacy_home/context"
rm -f "$opened_record"
env -i HOME="$legacy_home" PATH="$fake_bin:$PATH" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Legacy Home" "$scratch_folder/page.html" > /dev/null
check "legacy ~/context fallback stores artifact under ~/context/artifacts" cmp -s "$scratch_folder/page.html" "$legacy_home/context/artifacts/legacy-home.html"
check "legacy ~/context fallback does not create ~/.owo" [ ! -e "$legacy_home/.owo" ]

# Invoking artifact.sh through a symlink resolves lib/owo-home.sh
symlink_bin="$scratch_folder/symlink-artifact"
ln -s "$script_path" "$symlink_bin"
rm -f "$opened_record"
env -i HOME="$fake_home" PATH="$fake_bin:$PATH" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$symlink_bin" open "Via Symlink" "$scratch_folder/page.html" > /dev/null
check "symlinked artifact.sh resolves owo-home.sh and stores artifact" cmp -s "$scratch_folder/page.html" "$artifact_folder/via-symlink.html"

# Opened twice within 30 seconds - a hook and the agent both open each new artifact, so the second only prints the block
rm -f "$opened_record"
run_local open "Twice" "https://example.com/twice" > /dev/null
output="$(run_local open "Twice" "https://example.com/twice")"
check "a second open within 30 seconds launches nothing" [ "$(wc -l < "$opened_record" | tr -d ' ')" -eq 1 ]
check "a second open still prints the block" contains "$output" "📄 Artifact - Twice"

# The hook - opens the artifact a publish returns, and skips every other call
hook_path="$(dirname "$script_path")/hook.sh"
run_hook() {
    printf '%s' "$1" | env -i HOME="$fake_home" PATH="$fake_bin:$PATH" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$hook_path"
}
printf '<html><title>Hook Page</title></html>\n' > "$scratch_folder/hook-page.html"
rm -f "$opened_record"
run_hook "{\"tool_input\":{\"file_path\":\"$scratch_folder/hook-page.html\"},\"tool_response\":\"Published at https://example.com/artifact/AbC123 (Version 1)\"}"
check "hook opens a published artifact" [ "$(cat "$opened_record")" = "https://example.com/artifact/AbC123" ]
check "hook takes the page's title" contains "$(last_log_line)" "	Hook Page	https://example.com/artifact/AbC123"
rm -f "$opened_record"
run_hook '{"tool_input":{"action":"read","url":"https://example.com/artifact/Read1"},"tool_response":"the page"}'
check "hook skips a read" nothing_opened
run_hook '{"tool_input":{"url":"https://example.com/artifact/Up1","asset":true},"tool_response":"uploaded"}'
check "hook skips an asset upload" nothing_opened
run_hook '{"tool_input":{"type_url":"https://example.com/artifact/Type1","title":"From Type"},"tool_response":"Created https://example.com/artifact/New1"}'
check "hook opens the new artifact, not its type" [ "$(cat "$opened_record")" = "https://example.com/artifact/New1" ]
check "hook falls back to the title field" contains "$(last_log_line)" "	From Type	https://example.com/artifact/New1"

# Bad input - each exits non-zero and says what to do
expect_failure() {
    local description="$1"
    local expected_text="$2"
    shift 2
    local failure_output
    set +e
    failure_output="$(run_local "$@")"
    local failure_exit_code=$?
    set -e
    check "$description exits non-zero" [ "$failure_exit_code" -ne 0 ]
    check "$description says why" contains "$failure_output" "$expected_text"
}
expect_failure "open with no target" "usage" open "Only a title"
expect_failure "missing file" "no such file" open "Gone" "$scratch_folder/missing.html"
expect_failure "non-html file" "not an HTML file" open "Notes" "$script_path"
expect_failure "number past the end" "no artifact number 99" 99
expect_failure "unknown command" "usage" frobnicate
expect_failure "pull missing on both paths" "could not fetch latest.html from missingbox" pull missingbox
expect_failure "pull preserves non-NotFound scp error" "Permission denied" pull deniedbox

# OwO Mux integration - live socket, explicit OWO_MUX_SOCKET, fail-closed socket checks, fallback, SSH isolation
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
mux_artifact_folder="$mux_home/.owo/artifacts"
mux_default_sock="$mux_home/Library/Application Support/owo/mux/control.sock"
make_unix_socket "$mux_default_sock"

mux_custom_dir="$scratch_folder/mux-custom-sock"
mux_custom_sock="$mux_custom_dir/custom.sock"
make_unix_socket "$mux_custom_sock"

mux_bin="$scratch_folder/mux-bin"
mkdir -p "$mux_bin"
mux_ctl_log="$scratch_folder/mux-ctl.log"
browser_log="$scratch_folder/browser-opened.log"

cat > "$mux_bin/owo-mux" <<'EOF'
#!/bin/bash
set -euo pipefail
{
    printf 'CALL'
    for arg in "$@"; do
        printf '\t%s' "$arg"
    done
    printf '\n'
} >> "$FAKE_OWO_MUX_LOG"
if [ "${FAKE_OWO_MUX_FAIL:-0}" = "1" ]; then
    exit 1
fi
exit 0
EOF
printf '#!/bin/bash\nprintf "%%s\\n" "$1" >> "$FAKE_BROWSER_LOG"\n' > "$mux_bin/open"
printf '#!/bin/bash\nprintf "%%s\\n" "$1" >> "$FAKE_BROWSER_LOG"\n' > "$mux_bin/xdg-open"
chmod +x "$mux_bin/owo-mux" "$mux_bin/open" "$mux_bin/xdg-open"

run_mux_local() {
    env -i \
        HOME="$mux_home" \
        PATH="$mux_bin:$fake_bin:$clean_sys_path" \
        DISPLAY=:0 \
        FAKE_OWO_MUX_LOG="$mux_ctl_log" \
        FAKE_BROWSER_LOG="$browser_log" \
        "$@"
}

# Local HTML inside OwO Mux (TERM_PROGRAM=OwOMux, no ARTIFACT_OPENER) routes to owo-mux ctl artifact open
rm -f "$mux_ctl_log" "$browser_log"
output="$(run_mux_local TERM_PROGRAM=OwOMux bash "$script_path" open "Mux Report" "$scratch_folder/page.html" 2>&1)"
expected_mux_artifact="$(printf 'CALL\tctl\t--socket\t%s\tartifact\topen\t--path\t%s\t--title\tMux Report' "$mux_default_sock" "$mux_artifact_folder/mux-report.html")"
check "OwO Mux TERM_PROGRAM routes HTML to owo-mux ctl artifact open with live flags" [ "$(cat "$mux_ctl_log" 2>/dev/null || true)" = "$expected_mux_artifact" ]
check "OwO Mux HTML open does not launch OS browser" [ ! -s "$browser_log" ]
check "OwO Mux HTML open prints canonical artifact block" contains "$output" "📄 Artifact - Mux Report"

# Quiet-repeat (30s) inside OwO Mux suppresses duplicate owo-mux ctl call but still prints the block; latest reopens
output="$(run_mux_local TERM_PROGRAM=OwOMux bash "$script_path" open "Mux Report" "$scratch_folder/page.html" 2>&1)"
check "second open within 30s inside OwO Mux skips duplicate owo-mux ctl call" [ "$(wc -l < "$mux_ctl_log" | tr -d ' ')" -eq 1 ]
check "second open inside OwO Mux still prints canonical block" contains "$output" "📄 Artifact - Mux Report"
run_mux_local TERM_PROGRAM=OwOMux bash "$script_path" latest > /dev/null 2>&1
check "reopen inside OwO Mux calls owo-mux ctl again" [ "$(wc -l < "$mux_ctl_log" | tr -d ' ')" -eq 2 ]

# Explicit OWO_MUX_SOCKET routes to owo-mux even when TERM_PROGRAM is unset
rm -f "$mux_ctl_log" "$browser_log"
output="$(run_mux_local OWO_MUX_SOCKET="$mux_custom_sock" bash "$script_path" open "Custom Socket" "$scratch_folder/page.html" 2>&1)"
expected_custom_artifact="$(printf 'CALL\tctl\t--socket\t%s\tartifact\topen\t--path\t%s\t--title\tCustom Socket' "$mux_custom_sock" "$mux_artifact_folder/custom-socket.html")"
check "explicit OWO_MUX_SOCKET routes HTML to owo-mux ctl with --socket" [ "$(cat "$mux_ctl_log" 2>/dev/null || true)" = "$expected_custom_artifact" ]
check "explicit OWO_MUX_SOCKET does not launch OS browser" [ ! -s "$browser_log" ]
check "explicit OWO_MUX_SOCKET prints canonical block" contains "$output" "📄 Artifact - Custom Socket"

# Outside OwO Mux (other TERM_PROGRAM, no OWO_MUX_SOCKET) leaves browser opener untouched even when default socket exists
rm -f "$mux_ctl_log" "$browser_log"
run_mux_local TERM_PROGRAM=iTerm.app bash "$script_path" open "Outside Mux" "$scratch_folder/page.html" > /dev/null 2>&1
check "outside OwO Mux does not call owo-mux" [ ! -s "$mux_ctl_log" ]
check "outside OwO Mux launches OS browser" [ "$(cat "$browser_log" 2>/dev/null || true)" = "$mux_artifact_folder/outside-mux.html" ]

# ARTIFACT_OPENER takes precedence even when TERM_PROGRAM=OwOMux and OWO_MUX_SOCKET are set
rm -f "$mux_ctl_log" "$browser_log" "$opened_record"
run_mux_local TERM_PROGRAM=OwOMux OWO_MUX_SOCKET="$mux_custom_sock" ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Opener Override" "$scratch_folder/page.html" > /dev/null 2>&1
check "ARTIFACT_OPENER wins over OwO Mux" [ ! -s "$mux_ctl_log" ]
check "ARTIFACT_OPENER receives stored HTML path" [ "$(cat "$opened_record" 2>/dev/null || true)" = "$mux_artifact_folder/opener-override.html" ]

# URL artifacts inside OwO Mux continue to use OS browser opener
rm -f "$mux_ctl_log" "$browser_log"
run_mux_local TERM_PROGRAM=OwOMux bash "$script_path" open "Mux URL" "https://example.com/mux-url" > /dev/null 2>&1
check "URL artifact inside OwO Mux skips owo-mux HTML hook" [ ! -s "$mux_ctl_log" ]
check "URL artifact inside OwO Mux opens in OS browser" [ "$(cat "$browser_log" 2>/dev/null || true)" = "https://example.com/mux-url" ]

# Stale socket (owo-mux ctl exits non-zero) falls back cleanly to OS browser
rm -f "$mux_ctl_log" "$browser_log"
output="$(run_mux_local TERM_PROGRAM=OwOMux FAKE_OWO_MUX_FAIL=1 bash "$script_path" open "Stale Mux" "$scratch_folder/page.html" 2>&1)"
check "stale socket attempts owo-mux ctl first" [ -s "$mux_ctl_log" ]
check "stale socket falls back cleanly to OS browser" [ "$(cat "$browser_log" 2>/dev/null || true)" = "$mux_artifact_folder/stale-mux.html" ]
check "stale socket fallback still prints canonical block" contains "$output" "📄 Artifact - Stale Mux"

# Missing owo-mux binary falls back cleanly to OS browser (hermetic via OWO_MUX_BIN="")
rm -f "$mux_ctl_log" "$browser_log"
run_mux_local TERM_PROGRAM=OwOMux OWO_MUX_BIN="" bash "$script_path" open "No Mux Bin" "$scratch_folder/page.html" > /dev/null 2>&1
check "missing owo-mux binary does not call owo-mux" [ ! -s "$mux_ctl_log" ]
check "missing owo-mux binary falls back cleanly to OS browser" [ "$(cat "$browser_log" 2>/dev/null || true)" = "$mux_artifact_folder/no-mux-bin.html" ]

# Missing and symlinked sockets fail closed without calling owo-mux and fall back to OS browser
rm -f "$mux_ctl_log" "$browser_log"
run_mux_local OWO_MUX_SOCKET="$scratch_folder/missing.sock" bash "$script_path" open "Missing Sock" "$scratch_folder/page.html" > /dev/null 2>&1
check "missing socket does not call owo-mux" [ ! -s "$mux_ctl_log" ]
check "missing socket falls back to OS browser" [ "$(cat "$browser_log" 2>/dev/null || true)" = "$mux_artifact_folder/missing-sock.html" ]

symlink_mux_sock="$scratch_folder/symlink-artifact.sock"
ln -s "$mux_custom_sock" "$symlink_mux_sock"
rm -f "$mux_ctl_log" "$browser_log"
run_mux_local OWO_MUX_SOCKET="$symlink_mux_sock" bash "$script_path" open "Symlink Sock" "$scratch_folder/page.html" > /dev/null 2>&1
check "symlinked socket fails closed without calling owo-mux" [ ! -s "$mux_ctl_log" ]
check "symlinked socket falls back to OS browser" [ "$(cat "$browser_log" 2>/dev/null || true)" = "$mux_artifact_folder/symlink-sock.html" ]

# Relative OWO_HOME still passes an absolute --path to owo-mux ctl artifact open
rel_work="$scratch_folder/rel-owo-work"
mkdir -p "$rel_work"
rm -f "$mux_ctl_log" "$browser_log"
(
    cd "$rel_work"
    run_mux_local OWO_HOME=".rel-owo" OWO_MUX_SOCKET="$mux_custom_sock" bash "$script_path" open "Rel Path" "$scratch_folder/page.html" > /dev/null 2>&1
)
expected_rel_abs="$(cd -P "$rel_work/.rel-owo/artifacts" && pwd)/rel-path.html"
check "relative OWO_HOME sends absolute --path to owo-mux ctl" contains "$(cat "$mux_ctl_log" 2>/dev/null || true)" "--path	$expected_rel_abs"

# CDPATH does not break invoking artifact.sh via relative path
check "artifact.sh runs cleanly via relative path when CDPATH is set" \
    bash -c 'set -euo pipefail; cd "$1" && CDPATH=".:$2" HOME="$3" PATH="$4" DISPLAY=:0 ARTIFACT_OPENER="$5" bash tools/artifact/artifact.sh list >/dev/null' \
    _ "$(cd "$(dirname "$script_path")/../.." && pwd)" "$scratch_folder" "$fake_home" "$fake_bin:$PATH" "$fake_bin/fake-opener"

# Active SSH session (SSH_CONNECTION / SSH_TTY) never touches local GUI socket even with leaked TERM_PROGRAM=OwOMux or OWO_MUX_SOCKET
rm -f "$mux_ctl_log" "$browser_log"
output="$(env -i HOME="$mux_home" PATH="$mux_bin:$fake_bin:$PATH" SSH_CONNECTION='10.0.0.2 50000 10.0.0.1 22' ARTIFACT_SSH_HOST=devbox TERM_PROGRAM=OwOMux OWO_MUX_SOCKET="$mux_custom_sock" FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "SSH Leak" "$scratch_folder/page.html" 2>&1)"
check "SSH_CONNECTION with leaked TERM_PROGRAM=OwOMux never invokes owo-mux" [ ! -s "$mux_ctl_log" ]
check "SSH_CONNECTION never launches OS browser" [ ! -s "$browser_log" ]
check "SSH_CONNECTION falls back cleanly to artifact pull block" [ "$output" = "$(printf '📄 Artifact - SSH Leak\n   artifact pull devbox')" ]

rm -f "$mux_ctl_log" "$browser_log"
output="$(env -i HOME="$mux_home" PATH="$mux_bin:$fake_bin:$PATH" SSH_TTY=/dev/ttys001 ARTIFACT_SSH_HOST=devbox TERM_PROGRAM=OwOMux FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "SSH TTY Leak" "$scratch_folder/page.html" 2>&1)"
check "SSH_TTY with leaked TERM_PROGRAM=OwOMux never invokes owo-mux" [ ! -s "$mux_ctl_log" ]
check "SSH_TTY falls back cleanly to artifact pull block" [ "$output" = "$(printf '📄 Artifact - SSH TTY Leak\n   artifact pull devbox')" ]

# harness.toml & owo config export-env integration (schemas/v1/harness.schema.json)
cfg_home="$scratch_folder/cfg-home"
mkdir -p "$cfg_home/.config/owo"
chmod 0700 "$cfg_home/.config/owo"
cfg_toml="$cfg_home/.config/owo/harness.toml"

ext_html="$scratch_folder/external.html"
cat > "$ext_html" <<'EOF'
<html><head><script src="https://cdn.example.com/app.js"></script></head><body>ext</body></html>
EOF

link_html="$scratch_folder/with-link.html"
cat > "$link_html" <<'EOF'
<html><body><a href="https://example.com/docs">Docs</a></body></html>
EOF

css_ext_html="$scratch_folder/css-ext.html"
cat > "$css_ext_html" <<'EOF'
<html><head><style>body { background: url("https://cdn.example.com/bg.png"); }</style></head><body>css</body></html>
EOF

# Default strict_csp=true rejects external resource fetches, but allows <a href="https://...">
set +e
csp_out="$(env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Ext Script" "$ext_html" 2>&1)"
csp_rc=$?
set -e
check "default strict_csp=true rejects external script src" [ "$csp_rc" -ne 0 ]
check "default strict_csp=true explains violation" contains "$csp_out" "strict_csp"

set +e
css_out="$(env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Ext CSS" "$css_ext_html" 2>&1)"
css_rc=$?
set -e
check "default strict_csp=true rejects external CSS url()" [ "$css_rc" -ne 0 ]
check "default strict_csp=true explains CSS violation" contains "$css_out" "strict_csp"

rm -f "$opened_record"
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Safe Link" "$link_html" > /dev/null 2>&1
check "default strict_csp=true allows normal <a href> hyperlink" [ "$(cat "$opened_record" 2>/dev/null || true)" = "$cfg_home/.owo/artifacts/safe-link.html" ]

# Valid harness.toml configures [workspace].owo_home and [artifact] (history_dir, dedup_window_secs, strict_csp, opener)
cat > "$cfg_toml" <<'EOF'
schema_version = 1

[workspace]
owo_home = "~/toml-owo"

[artifact]
opener = "browser"
history_dir = "${OWO_HOME}/custom-artifacts"
dedup_window_secs = 0
strict_csp = false
EOF
chmod 0600 "$cfg_toml"

rm -f "$opened_record"
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Toml Ext" "$ext_html" > /dev/null 2>&1
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Toml Ext" "$ext_html" > /dev/null 2>&1
check "harness.toml workspace.owo_home + artifact.history_dir store artifact in custom dir" cmp -s "$ext_html" "$cfg_home/toml-owo/custom-artifacts/toml-ext.html"
check "harness.toml dedup_window_secs=0 launches on immediate repeat" [ "$(wc -l < "$opened_record" | tr -d ' ')" -eq 2 ]
check "harness.toml strict_csp=false permits external script src" [ "$(head -n 1 "$opened_record")" = "$cfg_home/toml-owo/custom-artifacts/toml-ext.html" ]

# harness.toml [artifact].opener = "browser" skips OwO Mux even when TERM_PROGRAM=OwOMux & OWO_MUX_SOCKET are set
mkdir -p "$mux_home/.config/owo"
chmod 0700 "$mux_home/.config/owo"
cat > "$mux_home/.config/owo/harness.toml" <<'EOF'
schema_version = 1
[artifact]
opener = "browser"
EOF
chmod 0600 "$mux_home/.config/owo/harness.toml"
rm -f "$mux_ctl_log" "$browser_log"
env -i HOME="$mux_home" PATH="$mux_bin:$fake_bin:$clean_sys_path" DISPLAY=:0 TERM_PROGRAM=OwOMux OWO_MUX_SOCKET="$mux_custom_sock" FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "Force Browser" "$scratch_folder/page.html" > /dev/null 2>&1
check "harness.toml opener=browser skips OwO Mux even inside OwOMux" [ ! -s "$mux_ctl_log" ]
check "harness.toml opener=browser opens in OS browser" [ "$(cat "$browser_log" 2>/dev/null || true)" = "$mux_artifact_folder/force-browser.html" ]

# harness.toml [artifact].opener = "owo-mux" routes to OwO Mux even outside TERM_PROGRAM=OwOMux
cat > "$mux_home/.config/owo/harness.toml" <<'EOF'
schema_version = 1
[artifact]
opener = "owo-mux"
EOF
chmod 0600 "$mux_home/.config/owo/harness.toml"
rm -f "$mux_ctl_log" "$browser_log"
env -i HOME="$mux_home" PATH="$mux_bin:$fake_bin:$clean_sys_path" DISPLAY=:0 TERM_PROGRAM=iTerm.app FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "Force Mux" "$scratch_folder/page.html" > /dev/null 2>&1
check "harness.toml opener=owo-mux routes to OwO Mux outside OwOMux" contains "$(cat "$mux_ctl_log" 2>/dev/null || true)" "--title	Force Mux"
check "harness.toml opener=owo-mux does not launch OS browser when Mux is live" [ ! -s "$browser_log" ]
rm -f "$mux_home/.config/owo/harness.toml"

# Fail-closed security checks: group-writable, world-writable, symlinked harness.toml, and wrong schema_version
chmod 0620 "$cfg_toml"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Group Writable" "$ext_html" > /dev/null 2>&1
gw_rc=$?
set -e
check "group-writable harness.toml fails closed to strict_csp=true" [ "$gw_rc" -ne 0 ]

chmod 0602 "$cfg_toml"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "World Writable" "$ext_html" > /dev/null 2>&1
ww_rc=$?
set -e
check "world-writable harness.toml fails closed to strict_csp=true" [ "$ww_rc" -ne 0 ]

chmod 0600 "$cfg_toml"
chmod 0720 "$cfg_home/.config/owo"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Writable Dir" "$ext_html" > /dev/null 2>&1
wd_rc=$?
set -e
check "group-writable ~/.config/owo dir fails closed" [ "$wd_rc" -ne 0 ]
chmod 0700 "$cfg_home/.config/owo"

mv "$cfg_toml" "$scratch_folder/target-harness.toml"
ln -s "$scratch_folder/target-harness.toml" "$cfg_toml"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Symlink Toml" "$ext_html" > /dev/null 2>&1
sym_rc=$?
set -e
check "symlinked harness.toml fails closed" [ "$sym_rc" -ne 0 ]
rm -f "$cfg_toml"

cat > "$cfg_toml" <<'EOF'
schema_version = 2
[artifact]
strict_csp = false
EOF
chmod 0600 "$cfg_toml"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Bad Schema" "$ext_html" > /dev/null 2>&1
schema_rc=$?
set -e
check "unsupported schema_version fails closed" [ "$schema_rc" -ne 0 ]

# Out-of-range / invalid values in harness.toml fall back to defaults without breaking valid fields
cat > "$cfg_toml" <<'EOF'
schema_version = 1
[artifact]
opener = "invalid-opener"
history_dir = "../escape"
dedup_window_secs = 999
strict_csp = "notabool"
EOF
chmod 0600 "$cfg_toml"
rm -f "$opened_record"
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Invalid Values" "$scratch_folder/page.html" > /dev/null 2>&1
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Invalid Values" "$scratch_folder/page.html" > /dev/null 2>&1
check "invalid history_dir falls back to default ~/.owo/artifacts" cmp -s "$scratch_folder/page.html" "$cfg_home/.owo/artifacts/invalid-values.html"
check "out-of-range dedup_window_secs falls back to default 30s" [ "$(wc -l < "$opened_record" | tr -d ' ')" -eq 1 ]

# owo config export-env stub: overrides harness.toml, and explicit runtime env overrides export-env
owo_bin="$scratch_folder/owo-bin"
mkdir -p "$owo_bin"
cat > "$owo_bin/owo" <<'EOF'
#!/bin/bash
set -euo pipefail
if [ "${1:-}" = "config" ] && [ "${2:-}" = "export-env" ]; then
    if [ "${FAKE_OWO_FAIL:-0}" = "1" ]; then
        echo "owo: config error" >&2
        exit 1
    fi
    printf '%s\n' "$FAKE_OWO_EXPORT"
    exit 0
fi
exit 1
EOF
chmod +x "$owo_bin/owo"

export_owo_dir="$scratch_folder/export-owo"
export_hist_dir="$scratch_folder/export-history"
rm -f "$opened_record"
fake_export="$(printf 'OWO_HOME=%s\nOWO_ARTIFACT_HISTORY_DIR=%s\nOWO_ARTIFACT_DEDUP_WINDOW_SECS=0\nOWO_ARTIFACT_STRICT_CSP=false\nOWO_ARTIFACT_OPENER=browser\n' "$export_owo_dir" "$export_hist_dir")"
env -i HOME="$cfg_home" PATH="$owo_bin:$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" FAKE_OWO_EXPORT="$fake_export" bash "$script_path" open "From Export" "$ext_html" > /dev/null 2>&1
env -i HOME="$cfg_home" PATH="$owo_bin:$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" FAKE_OWO_EXPORT="$fake_export" bash "$script_path" open "From Export" "$ext_html" > /dev/null 2>&1
check "owo config export-env history_dir and strict_csp=false apply" cmp -s "$ext_html" "$export_hist_dir/from-export.html"
check "owo config export-env dedup_window_secs=0 applies" [ "$(wc -l < "$opened_record" | tr -d ' ')" -eq 2 ]

# Explicit runtime env overrides owo config export-env
explicit_hist_dir="$scratch_folder/explicit-history"
rm -f "$opened_record"
env -i HOME="$cfg_home" OWO_ARTIFACT_HISTORY_DIR="$explicit_hist_dir" OWO_ARTIFACT_DEDUP_WINDOW_SECS=30 PATH="$owo_bin:$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" FAKE_OWO_EXPORT="$fake_export" bash "$script_path" open "Env Wins" "$ext_html" > /dev/null 2>&1
env -i HOME="$cfg_home" OWO_ARTIFACT_HISTORY_DIR="$explicit_hist_dir" OWO_ARTIFACT_DEDUP_WINDOW_SECS=30 PATH="$owo_bin:$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" FAKE_OWO_EXPORT="$fake_export" bash "$script_path" open "Env Wins" "$ext_html" > /dev/null 2>&1
check "explicit OWO_ARTIFACT_HISTORY_DIR overrides export-env" cmp -s "$ext_html" "$explicit_hist_dir/env-wins.html"
check "explicit OWO_ARTIFACT_DEDUP_WINDOW_SECS overrides export-env" [ "$(wc -l < "$opened_record" | tr -d ' ')" -eq 1 ]

# Failing owo config export-env falls back cleanly to harness.toml
cat > "$cfg_toml" <<'EOF'
schema_version = 1
[artifact]
history_dir = "~/fallback-hist"
EOF
chmod 0600 "$cfg_toml"
rm -f "$opened_record"
env -i HOME="$cfg_home" PATH="$owo_bin:$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" FAKE_OWO_FAIL=1 bash "$script_path" open "Fallback Ok" "$scratch_folder/page.html" > /dev/null 2>&1
check "failing owo config export-env falls back cleanly to harness.toml" cmp -s "$scratch_folder/page.html" "$cfg_home/fallback-hist/fallback-ok.html"

# Review regression tests: [[array_of_tables]] isolation, auto_execute_in_zone_b, dedup overflow, OWO_ARTIFACT_OPENER env, strict_csp edge cases, pull staging
cat > "$cfg_toml" <<'EOF'
schema_version = 1
[artifact]
strict_csp = true
[[other]]
strict_csp = false
dedup_window_secs = 0
EOF
chmod 0600 "$cfg_toml"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Array Table" "$ext_html" > /dev/null 2>&1
at_rc=$?
set -e
check "[[other]] array-of-tables does not leak into [artifact]" [ "$at_rc" -ne 0 ]

cat > "$cfg_toml" <<'EOF'
schema_version = 1
[workspace]
auto_execute_in_zone_b = true
[artifact]
strict_csp = false
EOF
chmod 0600 "$cfg_toml"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Zone B" "$ext_html" > /dev/null 2>&1
zb_rc=$?
set -e
check "workspace.auto_execute_in_zone_b=true fails closed" [ "$zb_rc" -ne 0 ]

cat > "$cfg_toml" <<'EOF'
schema_version = 1
[artifact]
dedup_window_secs = 18446744073709551616
EOF
chmod 0600 "$cfg_toml"
rm -f "$opened_record"
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Dedup Overflow" "$scratch_folder/page.html" > /dev/null 2>&1
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Dedup Overflow" "$scratch_folder/page.html" > /dev/null 2>&1
check "64-bit overflowing dedup_window_secs falls back to default 30s" [ "$(wc -l < "$opened_record" | tr -d ' ')" -eq 1 ]

# OWO_ARTIFACT_OPENER runtime env overrides owo config export-env
rm -f "$mux_ctl_log" "$browser_log"
env -i HOME="$mux_home" PATH="$owo_bin:$mux_bin:$fake_bin:$clean_sys_path" DISPLAY=:0 TERM_PROGRAM=OwOMux OWO_ARTIFACT_OPENER=browser FAKE_OWO_EXPORT="OWO_ARTIFACT_OPENER=owo-mux" FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "Env Opener" "$scratch_folder/page.html" > /dev/null 2>&1
check "OWO_ARTIFACT_OPENER=browser runtime env overrides export-env" [ ! -s "$mux_ctl_log" ]
check "OWO_ARTIFACT_OPENER=browser launches OS browser" [ "$(cat "$browser_log" 2>/dev/null || true)" = "$mux_artifact_folder/env-opener.html" ]

# strict_csp catches multi-line <link> and srcset, allows data-src= and query-param src=
multiline_link_html="$scratch_folder/multiline-link.html"
printf '<html><head><link\n rel="stylesheet"\n href="https://cdn.example.com/a.css"></head></html>\n' > "$multiline_link_html"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Multiline Link" "$multiline_link_html" > /dev/null 2>&1
ml_rc=$?
set -e
check "strict_csp rejects multi-line <link> external href" [ "$ml_rc" -ne 0 ]

srcset_html="$scratch_folder/srcset.html"
printf '<html><body><img srcset="local.png 1x, https://cdn.example.com/hi.png 2x"></body></html>\n' > "$srcset_html"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Srcset Ext" "$srcset_html" > /dev/null 2>&1
ss_rc=$?
set -e
check "strict_csp rejects external img srcset" [ "$ss_rc" -ne 0 ]

safe_attrs_html="$scratch_folder/safe-attrs.html"
printf '<html><body><div data-src="https://example.com/x"></div><a href="https://example.com/?src=https://a">ok</a></body></html>\n' > "$safe_attrs_html"
rm -f "$opened_record"
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Safe Attrs" "$safe_attrs_html" > /dev/null 2>&1
check "strict_csp allows data-src and query-param src in <a>" [ "$(cat "$opened_record" 2>/dev/null || true)" = "$cfg_home/.owo/artifacts/safe-attrs.html" ]

# pull staging: rejecting a remote HTML via strict_csp must not clobber an existing stored copy
cp "$ext_html" "$scratch_folder/remotes/devbox/.owo/artifacts/latest.html"
set +e
run_local pull devbox > /dev/null 2>&1
pull_csp_rc=$?
set -e
check "pull rejects remote HTML violating strict_csp" [ "$pull_csp_rc" -ne 0 ]
check "pull failure preserves previously stored devbox-latest.html" grep -qF "from devbox" "$artifact_folder/devbox-latest.html"

if [ "$failure_count" -ne 0 ]; then
    echo "$failure_count check(s) failed"
    exit 1
fi
echo "all checks passed"

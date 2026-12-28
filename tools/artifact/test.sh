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

# Control routing with isolated CLI and browser fixtures.
mux_home="$scratch_folder/mux-home"
mux_artifact_folder="$mux_home/.owo/artifacts"
mux_custom_sock="$scratch_folder/legacy.sock"
mux_bin="$scratch_folder/mux-bin"
mkdir -p "$mux_bin" "$mux_home"
mux_ctl_log="$scratch_folder/control.log"
browser_log="$scratch_folder/browser-opened.log"
cat > "$mux_bin/owo" <<'EOF'
#!/bin/bash
set -euo pipefail
if [ "$1" = config ]; then
    [ "${2:-}" = "get" ] || exit 99
    exit 1
fi
[ "$#" = 4 ] && [ "$1 $2 $3" = 'ptyd artifact_open --json' ] || exit 9
python3 - "$4" >> "$FAKE_OWO_MUX_LOG" <<'JSON'
import json, os, sys
payload = json.loads(sys.argv[1])
assert list(payload) == ["path"] and os.path.isabs(payload["path"])
print(payload["path"])
JSON
case "${FAILURE:-}" in
    timeout) echo 'TIMEOUT' >&2; exit 124 ;;
    read_timeout) printf 'Error: RPC call failed.\nCause: I/O error (read frame header): Operation timed out\nFix: Verify `owod` is running.\n' >&2; exit 1 ;;
    eagain) printf 'Error: RPC call failed.\nCause: I/O error (read frame header): Resource temporarily unavailable (os error 35)\nFix: Verify `owod` is running.\n' >&2; exit 1 ;;
    artifact_invalid) printf 'Error: RPC call failed.\nCause: INVALID_PARAMS: artifact unavailable: outside root\nFix: Check arguments.\n' >&2; exit 1 ;;
    unavailable) echo 'SERVICE_UNAVAILABLE' >&2; exit 1 ;;
    offline) printf 'Error: RPC call failed.\nCause: connect owod.sock: No such file or directory\nFix: Verify `owod` is running.\n' >&2; exit 1 ;;
    not_registered) printf "Error: Service 'ptyd' was not found.\nCause: No registered service with ID 'ptyd' is advertised by \`owod\`.\nFix: Ensure the service is installed and connected to \`owod.sock\`.\n" >&2; exit 1 ;;
    peerauth) printf 'Error: RPC call failed.\nCause: PeerAuth: uid mismatch\nFix: Check socket ownership.\n' >&2; exit 1 ;;
    invalid) echo '{"opened":false}'; exit 0 ;;
esac
python3 -c 'import json,sys; print(json.dumps(dict(opened=True, **json.loads(sys.argv[1]))))' "$4"
EOF
printf '#!/bin/bash\nprintf "%%s\\n" "$1" >> "$FAKE_BROWSER_LOG"\n' > "$mux_bin/open"
cp "$mux_bin/open" "$mux_bin/xdg-open"
chmod +x "$mux_bin/"*
run_mux_local() {
    env -i HOME="$mux_home" PATH="$mux_bin:$fake_bin:$clean_sys_path" DISPLAY=:0 \
        FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" "$@"
}

output="$(run_mux_local TERM_PROGRAM=OwO-Mux bash "$script_path" open "Mux Report" "$scratch_folder/page.html" 2>&1)"
check "local HTML routes via Control" [ "$(cat "$mux_ctl_log" 2>/dev/null || true)" = "$mux_artifact_folder/mux-report.html" ]
check "Control owns the viewer" [ ! -s "$browser_log" ]
check "canonical block" contains "$output" "📄 Artifact - Mux Report"
run_mux_local bash "$script_path" open "Mux Report" "$scratch_folder/page.html" >/dev/null
check "quiet repeat does not dispatch again" [ "$(wc -l < "$mux_ctl_log")" -eq 1 ]
run_mux_local TERM_PROGRAM=iTerm.app bash "$script_path" latest >/dev/null
check "explicit reopen works outside Mux" [ "$(wc -l < "$mux_ctl_log")" -eq 2 ]

rm -f "$mux_ctl_log" "$browser_log" "$opened_record"
run_mux_local TERM_PROGRAM=OwO-Mux ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Opener Override" "$scratch_folder/page.html" >/dev/null
check "custom opener receives stored path" [ "$(cat "$opened_record")" = "$mux_artifact_folder/opener-override.html" ]
run_mux_local bash "$script_path" open "Mux URL" "https://example.com/mux-url" >/dev/null
check "URLs and explicit openers skip Control" [ ! -s "$mux_ctl_log" ]
check "URL uses OS browser" [ "$(cat "$browser_log")" = "https://example.com/mux-url" ]

# Uncertain failures (timeout, post-send read timeout/EAGAIN, invalid reply, peer-auth security error) stay fail-closed with zero browser launch.
for failure in timeout read_timeout eagain artifact_invalid invalid peerauth; do
    rm -f "$mux_ctl_log" "$browser_log"
    status=0
    output="$(run_mux_local FAILURE="$failure" bash "$script_path" open "$failure" "$scratch_folder/page.html" 2>&1)" || status=$?
    check "$failure reported" [ "$status" -ne 0 ]
    check "$failure prints recovery block" contains "$output" "📄 Artifact - $failure"
    status=0
    run_mux_local FAILURE="$failure" bash "$script_path" open "$failure" "$scratch_folder/page.html" >/dev/null 2>&1 || status=$?
    check "$failure repeat remains unconfirmed" [ "$status" -ne 0 ]
    check "$failure dispatches once" [ "$(wc -l < "$mux_ctl_log")" -eq 1 ]
    check "$failure never launches a second viewer" [ ! -s "$browser_log" ]
done

# Offline owod/ptyd falls back cleanly to OS browser open.
for offline_case in unavailable offline not_registered; do
    rm -f "$mux_ctl_log" "$browser_log"
    status=0
    output="$(run_mux_local FAILURE="$offline_case" bash "$script_path" open "Fallback $offline_case" "$scratch_folder/page.html" 2>&1)" || status=$?
    check "$offline_case falls back cleanly with exit 0" [ "$status" -eq 0 ]
    check "$offline_case prints canonical block" contains "$output" "📄 Artifact - Fallback $offline_case"
    expected_slug="fallback-${offline_case//_/-}.html"
    check "$offline_case opens in OS browser" [ "$(cat "$browser_log" 2>/dev/null || true)" = "$mux_artifact_folder/$expected_slug" ]
    run_mux_local FAILURE="$offline_case" bash "$script_path" open "Fallback $offline_case" "$scratch_folder/page.html" >/dev/null 2>&1
    check "$offline_case quiet repeat deduplicates after browser fallback" [ "$(wc -l < "$browser_log" | tr -d ' ')" -eq 1 ]
done

# Non-login shell owo_bin discovery: $OWO_HOME/global/releases/current/{bin/,}owo and ~/.local/bin/owo without PATH.
rel_home="$scratch_folder/rel-bin-home"
mkdir -p "$rel_home/.owo/global/releases/current/bin" "$rel_home/.local/bin"
cp "$mux_bin/owo" "$rel_home/.owo/global/releases/current/bin/owo"
chmod +x "$rel_home/.owo/global/releases/current/bin/owo"
rm -f "$mux_ctl_log" "$browser_log"
env -i HOME="$rel_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "Release Bin" "$scratch_folder/page.html" >/dev/null
check "artifact.sh discovers \$OWO_HOME/global/releases/current/bin/owo without PATH" [ "$(cat "$mux_ctl_log" 2>/dev/null || true)" = "$rel_home/.owo/artifacts/release-bin.html" ]

rm -f "$rel_home/.owo/global/releases/current/bin/owo" "$mux_ctl_log" "$browser_log"
cp "$mux_bin/owo" "$rel_home/.owo/global/releases/current/owo"
chmod +x "$rel_home/.owo/global/releases/current/owo"
env -i HOME="$rel_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "Release Root" "$scratch_folder/page.html" >/dev/null
check "artifact.sh discovers \$OWO_HOME/global/releases/current/owo without PATH" [ "$(cat "$mux_ctl_log" 2>/dev/null || true)" = "$rel_home/.owo/artifacts/release-root.html" ]

rm -f "$rel_home/.owo/global/releases/current/owo" "$mux_ctl_log" "$browser_log"
cp "$mux_bin/owo" "$rel_home/.local/bin/owo"
chmod +x "$rel_home/.local/bin/owo"
env -i HOME="$rel_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "Local Bin" "$scratch_folder/page.html" >/dev/null
check "artifact.sh discovers ~/.local/bin/owo without PATH" [ "$(cat "$mux_ctl_log" 2>/dev/null || true)" = "$rel_home/.owo/artifacts/local-bin.html" ]
rm -f "$rel_home/.local/bin/owo"

rel_work="$scratch_folder/rel-owo-work"
mkdir -p "$rel_work"
rm -f "$mux_ctl_log" "$browser_log"
(
    cd "$rel_work"
    run_mux_local OWO_HOME='.rel-owo "quoted"' OWO_MUX_SOCKET="$mux_custom_sock" bash "$script_path" open "Rel Path" "$scratch_folder/page.html" >/dev/null
)
expected_rel_abs="$(cd -P "$rel_work/"'.rel-owo "quoted"/artifacts' && pwd)/rel-path.html"
check "relative OWO_HOME resolves with quotes and legacy socket ignored" [ "$(cat "$mux_ctl_log")" = "$expected_rel_abs" ]

# CDPATH does not break invoking artifact.sh via relative path
check "artifact.sh runs cleanly via relative path when CDPATH is set" \
    bash -c 'set -euo pipefail; cd "$1" && env -i CDPATH=".:$2" HOME="$3" PATH="$4" DISPLAY=:0 ARTIFACT_OPENER="$5" bash tools/artifact/artifact.sh list >/dev/null' \
    _ "$(cd "$(dirname "$script_path")/../.." && pwd)" "$scratch_folder" "$fake_home" "$fake_bin:$clean_sys_path" "$fake_bin/fake-opener"

# Active SSH session (SSH_CONNECTION / SSH_TTY) never touches local GUI socket even with leaked TERM_PROGRAM=OwO-Mux or OWO_MUX_SOCKET
rm -f "$mux_ctl_log" "$browser_log"
output="$(env -i HOME="$mux_home" PATH="$mux_bin:$fake_bin:$PATH" SSH_CONNECTION='10.0.0.2 50000 10.0.0.1 22' ARTIFACT_SSH_HOST=devbox TERM_PROGRAM=OwO-Mux OWO_MUX_SOCKET="$mux_custom_sock" FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "SSH Leak" "$scratch_folder/page.html" 2>&1)"
check "SSH_CONNECTION with leaked TERM_PROGRAM=OwO-Mux never invokes Control" [ ! -s "$mux_ctl_log" ]
check "SSH_CONNECTION never launches OS browser" [ ! -s "$browser_log" ]
check "SSH_CONNECTION falls back cleanly to artifact pull block" [ "$output" = "$(printf '📄 Artifact - SSH Leak\n   artifact pull devbox')" ]

rm -f "$mux_ctl_log" "$browser_log"
output="$(env -i HOME="$mux_home" PATH="$mux_bin:$fake_bin:$PATH" SSH_TTY=/dev/ttys001 ARTIFACT_SSH_HOST=devbox TERM_PROGRAM=OwO-Mux FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "SSH TTY Leak" "$scratch_folder/page.html" 2>&1)"
check "SSH_TTY with leaked TERM_PROGRAM=OwO-Mux never invokes Control" [ ! -s "$mux_ctl_log" ]
check "SSH_TTY falls back cleanly to artifact pull block" [ "$output" = "$(printf '📄 Artifact - SSH TTY Leak\n   artifact pull devbox')" ]

# harness.toml & owo config get integration (schemas/v1/harness.schema.json)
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

# harness.toml [artifact].opener = "browser" skips Control even when TERM_PROGRAM=OwO-Mux & OWO_MUX_SOCKET are set
mkdir -p "$mux_home/.config/owo"
chmod 0700 "$mux_home/.config/owo"
cat > "$mux_home/.config/owo/harness.toml" <<'EOF'
schema_version = 1
[artifact]
opener = "browser"
EOF
chmod 0600 "$mux_home/.config/owo/harness.toml"
rm -f "$mux_ctl_log" "$browser_log"
env -i HOME="$mux_home" PATH="$mux_bin:$fake_bin:$clean_sys_path" DISPLAY=:0 TERM_PROGRAM=OwO-Mux OWO_MUX_SOCKET="$mux_custom_sock" FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "Force Browser" "$scratch_folder/page.html" > /dev/null 2>&1
check "harness.toml opener=browser skips Control even inside OwO-Mux" [ ! -s "$mux_ctl_log" ]
check "harness.toml opener=browser opens in OS browser" [ "$(cat "$browser_log" 2>/dev/null || true)" = "$mux_artifact_folder/force-browser.html" ]

# harness.toml [artifact].opener = "owo-mux" routes to Control even outside TERM_PROGRAM=OwO-Mux
cat > "$mux_home/.config/owo/harness.toml" <<'EOF'
schema_version = 1
[artifact]
opener = "owo-mux"
EOF
chmod 0600 "$mux_home/.config/owo/harness.toml"
rm -f "$mux_ctl_log" "$browser_log"
env -i HOME="$mux_home" PATH="$mux_bin:$fake_bin:$clean_sys_path" DISPLAY=:0 TERM_PROGRAM=iTerm.app FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "Force Mux" "$scratch_folder/page.html" > /dev/null 2>&1
check "harness.toml opener=owo-mux routes through Control" contains "$(cat "$mux_ctl_log" 2>/dev/null || true)" "$mux_artifact_folder/force-mux.html"
check "harness.toml opener=owo-mux avoids duplicate browser dispatch" [ ! -s "$browser_log" ]
rm -f "$mux_home/.config/owo/harness.toml"

# Fail-closed security checks: 0644, group-writable, world-writable, symlinked harness.toml, and wrong schema_version
chmod 0644 "$cfg_toml"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Mode 0644" "$ext_html" > /dev/null 2>&1
m644_rc=$?
set -e
check "0644 harness.toml fails closed to strict_csp=true" [ "$m644_rc" -ne 0 ]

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

# owo config get stub: overrides harness.toml, explicit runtime env overrides config get, and never calls retired export-env
owo_bin_dir="$scratch_folder/owo-bin"
mkdir -p "$owo_bin_dir"
cat > "$owo_bin_dir/owo" <<'EOF'
#!/bin/bash
set -euo pipefail
if [ "${1:-}" = "config" ] && [ "${2:-}" = "export-env" ]; then
    echo "retired owo config export-env must not be called" >&2
    exit 99
fi
if [ "${1:-}" = "config" ] && [ "${2:-}" = "get" ]; then
    if [ "${FAKE_OWO_FAIL:-0}" = "1" ]; then
        echo "owo: config error" >&2
        exit 1
    fi
    printf '%s\n' "$FAKE_OWO_CONFIG_JSON"
    exit 0
fi
exit 1
EOF
chmod +x "$owo_bin_dir/owo"

export_owo_dir="$scratch_folder/export-owo"
export_hist_dir="$scratch_folder/export-history"
rm -f "$opened_record"
fake_cfg_json="$(python3 -c 'import json,sys; print(json.dumps({"config_rev":1,"config":{"workspace.owo_home":sys.argv[1],"artifact.history_dir":sys.argv[2],"artifact.dedup_window_secs":0,"artifact.strict_csp":False,"artifact.opener":"browser"}}))' "$export_owo_dir" "$export_hist_dir")"
env -i HOME="$cfg_home" PATH="$owo_bin_dir:$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" FAKE_OWO_CONFIG_JSON="$fake_cfg_json" bash "$script_path" open "From Config" "$ext_html" > /dev/null 2>&1
env -i HOME="$cfg_home" PATH="$owo_bin_dir:$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" FAKE_OWO_CONFIG_JSON="$fake_cfg_json" bash "$script_path" open "From Config" "$ext_html" > /dev/null 2>&1
check "owo config get history_dir and strict_csp=false apply" cmp -s "$ext_html" "$export_hist_dir/from-config.html"
check "owo config get dedup_window_secs=0 applies" [ "$(wc -l < "$opened_record" | tr -d ' ')" -eq 2 ]

# Explicit runtime env overrides owo config get
explicit_hist_dir="$scratch_folder/explicit-history"
rm -f "$opened_record"
env -i HOME="$cfg_home" OWO_ARTIFACT_HISTORY_DIR="$explicit_hist_dir" OWO_ARTIFACT_DEDUP_WINDOW_SECS=30 PATH="$owo_bin_dir:$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" FAKE_OWO_CONFIG_JSON="$fake_cfg_json" bash "$script_path" open "Env Wins" "$ext_html" > /dev/null 2>&1
env -i HOME="$cfg_home" OWO_ARTIFACT_HISTORY_DIR="$explicit_hist_dir" OWO_ARTIFACT_DEDUP_WINDOW_SECS=30 PATH="$owo_bin_dir:$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" FAKE_OWO_CONFIG_JSON="$fake_cfg_json" bash "$script_path" open "Env Wins" "$ext_html" > /dev/null 2>&1
check "explicit OWO_ARTIFACT_HISTORY_DIR overrides owo config get" cmp -s "$ext_html" "$explicit_hist_dir/env-wins.html"
check "explicit OWO_ARTIFACT_DEDUP_WINDOW_SECS overrides owo config get" [ "$(wc -l < "$opened_record" | tr -d ' ')" -eq 1 ]

# Failing owo config get falls back cleanly to harness.toml
cat > "$cfg_toml" <<'EOF'
schema_version = 1
[artifact]
history_dir = "~/fallback-hist"
EOF
chmod 0600 "$cfg_toml"
rm -f "$opened_record"
env -i HOME="$cfg_home" PATH="$owo_bin_dir:$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" FAKE_OWO_FAIL=1 bash "$script_path" open "Fallback Ok" "$scratch_folder/page.html" > /dev/null 2>&1
check "failing owo config get falls back cleanly to harness.toml" cmp -s "$scratch_folder/page.html" "$cfg_home/fallback-hist/fallback-ok.html"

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
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Zone B True" "$ext_html" > /dev/null 2>&1
zb_true_rc=$?
set -e
check "workspace.auto_execute_in_zone_b=true is accepted (matches harness-core)" [ "$zb_true_rc" -eq 0 ]

cat > "$cfg_toml" <<'EOF'
schema_version = 1
[workspace]
auto_execute_in_zone_b = "yes"
[artifact]
strict_csp = false
EOF
chmod 0600 "$cfg_toml"
set +e
env -i HOME="$cfg_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Zone B Invalid" "$ext_html" > /dev/null 2>&1
zb_bad_rc=$?
set -e
check "non-boolean workspace.auto_execute_in_zone_b fails closed" [ "$zb_bad_rc" -ne 0 ]

# OWO_CONFIG_DIR override is honored (parity with harness-core::paths::resolve_config_dir)
alt_cfg_dir="$scratch_folder/alt-cfg"
mkdir -p "$alt_cfg_dir"
chmod 0700 "$alt_cfg_dir"
cat > "$alt_cfg_dir/harness.toml" <<'EOF'
schema_version = 1
[artifact]
history_dir = "~/from-owo-config-dir"
EOF
chmod 0600 "$alt_cfg_dir/harness.toml"
env -i HOME="$cfg_home" OWO_CONFIG_DIR="$alt_cfg_dir" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" open "Alt Cfg" "$scratch_folder/page.html" > /dev/null 2>&1
check "OWO_CONFIG_DIR overrides ~/.config/owo for harness.toml" cmp -s "$scratch_folder/page.html" "$cfg_home/from-owo-config-dir/alt-cfg.html"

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

# OWO_ARTIFACT_OPENER runtime env overrides owo config get
rm -f "$mux_ctl_log" "$browser_log"
env -i HOME="$mux_home" PATH="$owo_bin_dir:$mux_bin:$fake_bin:$clean_sys_path" DISPLAY=:0 TERM_PROGRAM=OwO-Mux OWO_ARTIFACT_OPENER=browser FAKE_OWO_CONFIG_JSON='{"config_rev":1,"config":{"artifact.opener":"owo-mux"}}' FAKE_OWO_MUX_LOG="$mux_ctl_log" FAKE_BROWSER_LOG="$browser_log" bash "$script_path" open "Env Opener" "$scratch_folder/page.html" > /dev/null 2>&1
check "OWO_ARTIFACT_OPENER=browser runtime env overrides owo config get" [ ! -s "$mux_ctl_log" ]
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

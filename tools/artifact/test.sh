#!/bin/bash
set -euo pipefail
# The checks for artifact.sh - run it with: bash tools/artifact/test.sh
# Every run gets a throwaway HOME and a fake opener, so no browser opens and the real ~/context is never touched

script_path="$(cd "$(dirname "$0")" && pwd)/artifact.sh"
scratch_folder="$(mktemp -d)"
trap 'rm -rf "$scratch_folder"' EXIT

fake_home="$scratch_folder/home"
artifact_folder="$fake_home/context/artifacts"
opened_record="$scratch_folder/opened"
fake_bin="$scratch_folder/bin"
mkdir -p "$fake_home" "$fake_bin"

# The fake opener writes down what it was asked to open, in place of a browser
printf '#!/bin/bash\nprintf "%%s\\n" "$1" >> "%s"\n' "$opened_record" > "$fake_bin/fake-opener"
# The fake scp copies a local file in place of fetching one from a host - the source's host: part is dropped
printf '#!/bin/bash\ncp "%s/remote-latest.html" "${@: -1}"\n' "$scratch_folder" > "$fake_bin/scp"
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
run_local() {
    env -i HOME="$fake_home" PATH="$fake_bin:$PATH" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" "$@" 2>&1
}
run_remote() {
    env -i HOME="$fake_home" PATH="$fake_bin:$PATH" SSH_CONNECTION='10.0.0.2 50000 10.0.0.1 22' ARTIFACT_SSH_HOST=devbox ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$script_path" "$@" 2>&1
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

# Pull - fetches the host's latest file and opens it here
echo '<html><body>from devbox</body></html>' > "$scratch_folder/remote-latest.html"
rm -f "$opened_record"
run_local pull devbox > /dev/null
check "pull stores the host's latest" cmp -s "$scratch_folder/remote-latest.html" "$artifact_folder/devbox-latest.html"
check "pull opens it" [ "$(cat "$opened_record")" = "$artifact_folder/devbox-latest.html" ]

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

if [ "$failure_count" -ne 0 ]; then
    echo "$failure_count check(s) failed"
    exit 1
fi
echo "all checks passed"

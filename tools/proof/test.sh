#!/bin/bash
set -euo pipefail
# Hermetic tests for tools/proof/proof.py (Bash 3.2 compatible).
# Uses a throwaway HOME and fake opener so no browser opens and real $OWO_HOME is never touched.

script_dir="$(cd "$(dirname "$0")" && pwd)"
proof_py="$script_dir/proof.py"
artifact_sh="$(cd "$script_dir/../artifact" && pwd)/artifact.sh"

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

fake_home="$scratch/home"
fake_bin="$scratch/bin"
opened_record="$scratch/opened"
mkdir -p "$fake_home" "$fake_bin"

printf '#!/bin/bash\nprintf "%%s\\n" "$1" >> "%s"\n' "$opened_record" > "$fake_bin/fake-opener"
chmod +x "$fake_bin/fake-opener"

clean_sys_path="/usr/bin:/bin"
py_bin="${PROOF_PYTHON:-python3}"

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

contains() { printf '%s' "$1" | grep -qF -- "$2"; }
file_contains() { grep -qF -- "$2" "$1"; }
file_lacks() { ! grep -qF -- "$2" "$1"; }

run_proof() {
    env -i HOME="$fake_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 ARTIFACT_OPENER="$fake_bin/fake-opener" "$py_bin" "$proof_py" "$@" 2>&1
}

# Fixtures
printf 'Summary from file with <script>alert(1)</script> & quotes.\n' > "$scratch/summary.txt"
printf '{"api_key":"super-secret-1","authToken":"tok-2","password":"pw-3","Authorization":"Bearer xyz","client_secret":"sec-4","safe":"visible-val"}\n' > "$scratch/sample.json"
printf '{"access_token":"cmd-tok","ok":true}\n' > "$scratch/cmd-out.json"
printf '{"secret":"ndjson-sec-1"}\n{"safe":"ndjson-ok"}\n' > "$scratch/ndjson.log"
printf '{invalid json "secret": "leak"}\n' > "$scratch/bad.json"
printf '<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>\n' > "$scratch/bad.svg"
printf 'plain log line with <b>html</b>\n' > "$scratch/notes.txt"
printf '<svg xmlns="http://www.w3.org/2000/svg" width="20" height="20"><circle cx="10" cy="10" r="8" fill="#4f46e5"/></svg>\n' > "$scratch/diagram.svg"
# 1x1 transparent PNG
"$py_bin" -c 'import base64, sys; open(sys.argv[1], "wb").write(base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="))' "$scratch/pixel.png"

has_shebang() { [ -f "$1" ] && head -n 1 "$1" | grep -q '^#!/usr/bin/env python3$'; }

# 1. Executable bit and shebang
check "proof.py is executable" [ -x "$proof_py" ]
check "proof.py has python3 shebang" has_shebang "$proof_py"

# 2. Full flag coverage with --no-open and --out
out_html="$scratch/out/full-proof.html"
set +e
full_out="$(run_proof \
    --title "Proof <Check> #80" \
    --summary "$scratch/summary.txt" \
    --run "echo-xss=printf '<script>alert(1)</script>\n'" \
    --run "json-cmd=cat \"$scratch/cmd-out.json\"" \
    --run "ndjson-cmd=cat \"$scratch/ndjson.log\"" \
    --expect-fail "fail-closed=exit 7" \
    --attach "payload=$scratch/sample.json" \
    --attach "shot=$scratch/pixel.png" \
    --attach "fig=$scratch/diagram.svg" \
    --attach "log=$scratch/notes.txt" \
    --out "$out_html" \
    --no-open)"
full_rc=$?
set -e
check "full proof run exits 0" [ "$full_rc" -eq 0 ]
check "--no-open prints output HTML path" [ "$full_out" = "$out_html" ]
check "--no-open creates output HTML at --out" [ -f "$out_html" ]
check "--no-open launches nothing" [ ! -s "$opened_record" ]
check "title is html-escaped" file_contains "$out_html" "Proof &lt;Check&gt; #80"
check "summary file is read and html-escaped" file_contains "$out_html" "Summary from file with &lt;script&gt;alert(1)&lt;/script&gt; &amp; quotes."
check "stdout XSS payload is html-escaped" file_contains "$out_html" "&lt;script&gt;alert(1)&lt;/script&gt;"
check "raw script tag is absent from HTML" file_lacks "$out_html" "<script>alert(1)</script>"
check "--expect-fail nonzero exit recorded as PASS" file_contains "$out_html" "fail-closed"
check "image attachment inlined as base64 data URI" file_contains "$out_html" "data:image/png;base64,"
check "SVG attachment inlined directly" file_contains "$out_html" "<circle cx=\"10\" cy=\"10\" r=\"8\" fill=\"#4f46e5\"/>"
check "plain text attachment escaped in pre" file_contains "$out_html" "plain log line with &lt;b&gt;html&lt;/b&gt;"
check "JSON attachment redacts secret keys" file_lacks "$out_html" "super-secret-1"
check "JSON attachment redacts token keys" file_lacks "$out_html" "tok-2"
check "JSON attachment redacts password keys" file_lacks "$out_html" "pw-3"
check "JSON attachment redacts authorization keys" file_lacks "$out_html" "Bearer xyz"
check "JSON attachment redacts secret suffix keys" file_lacks "$out_html" "sec-4"
check "JSON attachment preserves non-secret values" file_contains "$out_html" "visible-val"
check "JSON attachment inserts REDACTED marker" file_contains "$out_html" "[REDACTED]"
check "JSON command output redacts access_token" file_lacks "$out_html" "cmd-tok"
check "NDJSON command output redacts secret" file_lacks "$out_html" "ndjson-sec-1"
check "NDJSON command output preserves non-secret" file_contains "$out_html" "ndjson-ok"

# 3. Literal --summary and real artifact.sh handoff with strict_csp = true
rm -f "$opened_record"
set +e
open_out="$(run_proof \
    --title "Strict CSP Proof" \
    --summary "Literal summary line" \
    --run "ok=echo hello")"
open_rc=$?
set -e
check "default open run exits 0 under strict_csp=true" [ "$open_rc" -eq 0 ]
check "default open echoes canonical artifact block" contains "$open_out" "📄 Artifact - Strict CSP Proof"
check "default open stores HTML under OWO_HOME/artifacts" [ -f "$fake_home/.owo/artifacts/strict-csp-proof.html" ]
check "default open invokes fake opener via artifact.sh" [ "$(cat "$opened_record" 2>/dev/null || true)" = "$fake_home/.owo/artifacts/strict-csp-proof.html" ]
check "literal summary rendered in HTML" file_contains "$fake_home/.owo/artifacts/strict-csp-proof.html" "Literal summary line"

# Also verify real artifact.sh accepts the full proof HTML (with PNG, SVG, JSON, escaped text) under strict_csp=true
rm -f "$opened_record"
set +e
csp_out="$(env -i HOME="$fake_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 OWO_ARTIFACT_STRICT_CSP=true ARTIFACT_OPENER="$fake_bin/fake-opener" bash "$artifact_sh" open "Full CSP Check" "$out_html" 2>&1)"
csp_rc=$?
set -e
check "real artifact.sh accepts full proof HTML with strict_csp=true" [ "$csp_rc" -eq 0 ]
check "real artifact.sh prints block for full proof HTML" contains "$csp_out" "📄 Artifact - Full CSP Check"

# 4. --expect-fail fail-closed rejection (command exiting 0 must fail proof.py)
ef_html="$scratch/expect-fail-bad.html"
set +e
run_proof \
    --title "Expect Fail Rejection" \
    --expect-fail "should-have-failed=exit 0" \
    --out "$ef_html" \
    --no-open >/dev/null
ef_rc=$?
set -e
check "--expect-fail with exit 0 exits non-zero" [ "$ef_rc" -ne 0 ]
check "--expect-fail with exit 0 still writes HTML showing FAIL" file_contains "$ef_html" "FAIL"

# 5. --run failing command exits non-zero
rf_html="$scratch/run-fail.html"
set +e
run_proof \
    --title "Run Fail" \
    --run "boom=exit 3" \
    --out "$rf_html" \
    --no-open >/dev/null
rf_rc=$?
set -e
check "--run with nonzero exit causes proof.py to exit non-zero" [ "$rf_rc" -ne 0 ]
check "--run failure still writes HTML" [ -f "$rf_html" ]

# 5b. Vacuous 0/0 runs fail closed
empty_html="$scratch/empty.html"
set +e
run_proof \
    --title "empty" \
    --out "$empty_html" \
    --no-open >/dev/null
empty_rc=$?
set -e
check "zero-check proof exits non-zero" [ "$empty_rc" -ne 0 ]
check "zero-check proof still writes HTML" [ -f "$empty_html" ]
check "zero-check proof never renders PASS badge" file_lacks "$empty_html" "badge-pass\">PASS"
check "zero-check proof renders FAIL" file_contains "$empty_html" "FAIL"

# 5c. --expect-fail of a missing command (exit 127) fails closed
missing_html="$scratch/missing.html"
set +e
run_proof \
    --title "missing" \
    --expect-fail "missing=nonexistent_owo_cmd_xyz" \
    --out "$missing_html" \
    --no-open >/dev/null
missing_rc=$?
set -e
check "--expect-fail of missing command exits non-zero" [ "$missing_rc" -ne 0 ]
check "--expect-fail of missing command never renders PASS badge" file_lacks "$missing_html" "badge-pass\">PASS"
check "--expect-fail of missing command records FAIL" file_contains "$missing_html" "FAIL"

# 5d. --expect-fail of exit 126 fails closed
perm_html="$scratch/perm.html"
set +e
run_proof \
    --title "perm" \
    --expect-fail "perm=exit 126" \
    --out "$perm_html" \
    --no-open >/dev/null
perm_rc=$?
set -e
check "--expect-fail of exit 126 exits non-zero" [ "$perm_rc" -ne 0 ]
check "--expect-fail of exit 126 never renders PASS badge" file_lacks "$perm_html" "badge-pass\">PASS"

# 5e. --expect-fail of a real nonzero command still passes
real_fail_html="$scratch/real-fail.html"
set +e
run_proof \
    --title "real-fail" \
    --expect-fail "fail-closed=exit 7" \
    --out "$real_fail_html" \
    --no-open >/dev/null
real_fail_rc=$?
set -e
check "--expect-fail of exit 7 still exits 0" [ "$real_fail_rc" -eq 0 ]
check "--expect-fail of exit 7 renders PASS" file_contains "$real_fail_html" "PASS"

# 5f. Optional --expect-fail-status requires the exact code
status_ok_html="$scratch/status-ok.html"
set +e
run_proof \
    --title "status-ok" \
    --expect-fail "denied=exit 7" \
    --expect-fail-status "denied=7" \
    --out "$status_ok_html" \
    --no-open >/dev/null
status_ok_rc=$?
set -e
check "--expect-fail-status matching exit 7 exits 0" [ "$status_ok_rc" -eq 0 ]

status_bad_html="$scratch/status-bad.html"
set +e
run_proof \
    --title "status-bad" \
    --expect-fail "denied=exit 7" \
    --expect-fail-status "denied=2" \
    --out "$status_bad_html" \
    --no-open >/dev/null
status_bad_rc=$?
set -e
check "--expect-fail-status mismatch exits non-zero" [ "$status_bad_rc" -ne 0 ]
check "--expect-fail-status mismatch still writes HTML" [ -f "$status_bad_html" ]
check "--expect-fail-status mismatch never renders PASS badge" file_lacks "$status_bad_html" "badge-pass\">PASS"

# 6. Invalid arguments exit non-zero
expect_bad_args() {
    local desc="$1"
    shift
    local rc=0
    set +e
    run_proof "$@" >/dev/null
    rc=$?
    set -e
    check "$desc exits non-zero" [ "$rc" -ne 0 ]
}

expect_bad_args "missing --title" --no-open
expect_bad_args "empty --title" --title "   " --no-open
expect_bad_args "malformed --run missing =" --title "Bad" --run "no-equals" --no-open
expect_bad_args "malformed --run empty cmd" --title "Bad" --run "lbl=" --no-open
expect_bad_args "malformed --expect-fail missing =" --title "Bad" --expect-fail "no-equals" --no-open
expect_bad_args "malformed --attach missing =" --title "Bad" --attach "no-equals" --no-open
expect_bad_args "missing --attach file" --title "Bad" --attach "missing=$scratch/does-not-exist.txt" --no-open
expect_bad_args "malformed .json attachment fails closed" --title "Bad" --attach "broken=$scratch/bad.json" --no-open
expect_bad_args "SVG attachment with <script> fails closed" --title "Bad" --attach "xss=$scratch/bad.svg" --no-open

# 7. macOS /usr/bin/python3 (3.9+) compatibility check when present
if [ -x /usr/bin/python3 ]; then
    sys_html="$scratch/sys-py.html"
    set +e
    env -i HOME="$fake_home" PATH="$fake_bin:$clean_sys_path" DISPLAY=:0 /usr/bin/python3 "$proof_py" \
        --title "SysPy 3.9 Check" \
        --run "ver=echo ok" \
        --out "$sys_html" \
        --no-open >/dev/null 2>&1
    sys_rc=$?
    set -e
    check "/usr/bin/python3 (3.9+) runs proof.py cleanly" [ "$sys_rc" -eq 0 ]
    check "/usr/bin/python3 produces output HTML" [ -f "$sys_html" ]
fi

if [ "$failure_count" -ne 0 ]; then
    echo "$failure_count check(s) failed" >&2
    exit 1
fi
echo "all checks passed"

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
check "SVG attachment sandboxed as image data URI" file_contains "$out_html" "data:image/svg+xml;base64,"
check "SVG attachment is not inlined as raw markup" file_lacks "$out_html" "<circle cx=\"10\" cy=\"10\" r=\"8\" fill=\"#4f46e5\"/>"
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
check "default open stores HTML under OWO_HOME/artifacts/<slug>/index.html" [ -f "$fake_home/.owo/artifacts/strict-csp-proof/index.html" ]
check "default open invokes fake opener via artifact.sh" [ "$(cat "$opened_record" 2>/dev/null || true)" = "$fake_home/.owo/artifacts/strict-csp-proof/index.html" ]
check "literal summary rendered in HTML" file_contains "$fake_home/.owo/artifacts/strict-csp-proof/index.html" "Literal summary line"

# 3b. Symlinked artifact slug directory is refused fail-closed in both open and --no-open modes
sym_outside="$scratch/sym-outside"
mkdir -p "$sym_outside"
ln -s "$sym_outside" "$fake_home/.owo/artifacts/sym-proof"
set +e
run_proof --title "Sym Proof" --run "ok=echo ok" >/dev/null
sym_open_rc=$?
run_proof --title "Sym Proof" --run "ok=echo ok" --no-open >/dev/null
sym_noopen_rc=$?
set -e
check "default open refuses symlinked slug dir" [ "$sym_open_rc" -ne 0 ]
check "--no-open refuses symlinked slug dir" [ "$sym_noopen_rc" -ne 0 ]
check "symlinked slug target directory stays empty" [ ! -e "$sym_outside/index.html" ]
rm -f "$fake_home/.owo/artifacts/sym-proof"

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
expect_bad_args "malformed --expect-match missing =" --title "Bad" --run "ok=echo ok" --expect-match "no-equals" --no-open
expect_bad_args "--expect-match unknown label" --title "Bad" --run "ok=echo ok" --expect-match "missing=ok" --no-open
expect_bad_args "--allow-zero-tests unknown label" --title "Bad" --run "ok=echo ok" --allow-zero-tests "missing" --no-open
expect_bad_args "malformed --condition missing =" --title "Bad" --run "ok=echo ok" --condition "no-equals" --no-open
expect_bad_args "malformed --substitution missing =" --title "Bad" --run "ok=echo ok" --substitution "no-equals" --no-open

# 6b. Zero-test filter trap fails closed unless --allow-zero-tests names the label
zero_html="$scratch/zero-tests.html"
set +e
run_proof \
    --title "zero-tests" \
    --run "misspelled=printf 'running 0 tests\n\ntest result: ok. 0 passed; 0 failed\n'" \
    --out "$zero_html" \
    --no-open >/dev/null
zero_rc=$?
set -e
check "zero-test cargo-style output exits non-zero" [ "$zero_rc" -ne 0 ]
check "zero-test cargo-style output never renders PASS badge" file_lacks "$zero_html" "badge-pass\">PASS"
check "zero-test cargo-style output records FAIL" file_contains "$zero_html" "FAIL"

pytest_html="$scratch/pytest-zero.html"
set +e
run_proof \
    --title "pytest-zero" \
    --run "misspelled=printf 'collected 0 items\n'" \
    --out "$pytest_html" \
    --no-open >/dev/null
pytest_rc=$?
set -e
check "pytest collected 0 items exits non-zero" [ "$pytest_rc" -ne 0 ]

swift_html="$scratch/swift-zero.html"
set +e
run_proof \
    --title "swift-zero" \
    --run "misspelled=printf 'Executed 0 tests\n'" \
    --out "$swift_html" \
    --no-open >/dev/null
swift_rc=$?
set -e
check "Swift Executed 0 tests exits non-zero" [ "$swift_rc" -ne 0 ]

go_html="$scratch/go-zero.html"
set +e
run_proof \
    --title "go-zero" \
    --run "misspelled=printf '[no tests to run]\n'" \
    --out "$go_html" \
    --no-open >/dev/null
go_rc=$?
set -e
check "Go [no tests to run] exits non-zero" [ "$go_rc" -ne 0 ]

allow_html="$scratch/allow-zero.html"
set +e
run_proof \
    --title "allow-zero" \
    --run "empty-ok=printf 'running 0 tests\n'" \
    --allow-zero-tests "empty-ok" \
    --out "$allow_html" \
    --no-open >/dev/null
allow_rc=$?
set -e
check "--allow-zero-tests matching label exits 0" [ "$allow_rc" -eq 0 ]
check "--allow-zero-tests matching label renders PASS" file_contains "$allow_html" "PASS"

mention_html="$scratch/mention-zero.html"
set +e
run_proof \
    --title "mention-zero" \
    --run "suite=printf 'ok    pytest collected 0 items exits non-zero\nall checks passed\n'" \
    --out "$mention_html" \
    --no-open >/dev/null
mention_rc=$?
set -e
check "marker substring inside a passing transcript still exits 0" [ "$mention_rc" -eq 0 ]
check "marker substring inside a passing transcript renders PASS" file_contains "$mention_html" "PASS"

# 6c. --expect-match requires the named check output to match
match_ok_html="$scratch/match-ok.html"
set +e
run_proof \
    --title "match-ok" \
    --run "suite=printf 'running 3 tests\n'" \
    --expect-match "suite=running [1-9][0-9]* tests" \
    --out "$match_ok_html" \
    --no-open >/dev/null
match_ok_rc=$?
set -e
check "--expect-match hit exits 0" [ "$match_ok_rc" -eq 0 ]

match_bad_html="$scratch/match-bad.html"
set +e
run_proof \
    --title "match-bad" \
    --run "suite=printf 'running 3 tests\n'" \
    --expect-match "suite=executed_target_symbol" \
    --out "$match_bad_html" \
    --no-open >/dev/null
match_bad_rc=$?
set -e
check "--expect-match miss exits non-zero" [ "$match_bad_rc" -ne 0 ]
check "--expect-match miss never renders PASS badge" file_lacks "$match_bad_html" "badge-pass\">PASS"

# 6d. Plain-text secret scrubbing (split literals so CI privacy grep stays green)
secret_html="$scratch/plain-secret.html"
token_prefix="gh"
token_prefix="${token_prefix}p_"
pem_begin="-----BEGIN "
pem_begin="${pem_begin}RSA PRIVATE KEY-----"
pem_end="-----END "
pem_end="${pem_end}RSA PRIVATE KEY-----"
printf '%s%s\n%s\nleak-body\n%s\nAuthorization: Bearer plain-bearer-secret\n' \
    "$token_prefix" "LEAKTESTTOKEN1234567890" "$pem_begin" "$pem_end" > "$scratch/plain-secret.txt"
set +e
run_proof \
    --title "plain-secret" \
    --run "leak=cat \"$scratch/plain-secret.txt\"" \
    --attach "notes=$scratch/plain-secret.txt" \
    --out "$secret_html" \
    --no-open >/dev/null
secret_rc=$?
set -e
check "plain-text secret run still exits 0" [ "$secret_rc" -eq 0 ]
check "plain-text token prefix is scrubbed from HTML" file_lacks "$secret_html" "${token_prefix}LEAKTESTTOKEN1234567890"
check "plain-text PEM body is scrubbed from HTML" file_lacks "$secret_html" "leak-body"
check "plain-text Bearer value is scrubbed from HTML" file_lacks "$secret_html" "plain-bearer-secret"
check "plain-text scrub inserts REDACTED marker" file_contains "$secret_html" "[REDACTED]"

# 6d2. Principled credential-key matching preserves benign JSON keys while scrubbing real credentials & embedded secret values
cred_html="$scratch/cred-keys.html"
cat > "$scratch/cred-keys.json" <<EOF
{
  "decision_key": "adopt-v2-protocol",
  "key_metric": 42719,
  "token_budget": 8000,
  "authorization_model": "rbac-strict",
  "key_risk": "cache-skew",
  "input_tokens": 12345,
  "request_key": "req-9981",
  "decisionKey": "camel-decision",
  "token-budget": 9000,
  "authorizationModel": "abac-v1",
  "client_request_key": "client-req-77",
  "ssh_public_key": "pub-label-ok",
  "key_value": "benign-kv-ok",
  "cookie_policy": "lax-policy-ok",
  "test_pass": "all-green-ok",
  "nested_benign": {
    "token_budget": 4096,
    "api_key": "nested-api-secret"
  },
  "key": "raw-key-val",
  "key1": "raw-key1-val",
  "token": "raw-tok-val",
  "token1": "raw-tok1-val",
  "password": "raw-pw-val",
  "password_hash": "pw-hash-val",
  "passwords": ["pw-list-val"],
  "passwd": "raw-passwd-val",
  "passphrase": "raw-passphrase-val",
  "authorization": "raw-authz-val",
  "http_authorization": "http-authz-val",
  "authorization_header": "authz-hdr-val",
  "Set-Cookie": "session-cookie-val",
  "secret": {"nested": "raw-secret-nested"},
  "secret_key_base": "rails-secret-base",
  "secrets": ["multi-sec-val"],
  "proxy-authorization": "proxy-auth-kebab",
  "proxy_authorization": "proxy-auth-snake",
  "proxyAuthorization": "proxy-auth-camel",
  "bearer_token": "bearer-tok-val",
  "access_tokens": ["acc-toks-val"],
  "token_value": "tok-value-val",
  "refreshToken": "refresh-tok-val",
  "db_password": "db-pw-val",
  "userPassword": "user-pw-val",
  "root-passwd": "root-passwd-val",
  "sshPassphrase": "ssh-phrase-val",
  "webhook_secret": "wh-sec-val",
  "clientSecret": "cli-sec-val",
  "x-api-key": "xapi-kebab-val",
  "X-API-Key": "xapi-upper-val",
  "X-APIKEY": "xapikey-prefixed-val",
  "aws_secretkey": "aws-secretkey-val",
  "aws_access_key_id": "aws-akid-val",
  "private_key_pem": "priv-pem-val",
  "private_key_jwk": {"d": "jwk-d-secret"},
  "api_keys": ["multi-apikey-val"],
  "api_key1": "apikey-digit-val",
  "oauth2_key": "oauth2-key-val",
  "key_material": "raw-key-mat-val",
  "api_key": "api-key-val",
  "apiKey": "api-key-camel",
  "access_key": "access-key-val",
  "accessKey": "access-key-camel",
  "secret_key": "secret-key-val",
  "secretKey": "secret-key-camel",
  "private_key": "priv-key-val",
  "privateKey": "priv-key-camel",
  "signing_key": "sign-key-val",
  "signingKey": "sign-key-camel",
  "encryption_key": "enc-key-val",
  "encryptionKey": "enc-key-camel",
  "auth_key": "auth-key-val",
  "authKey": "auth-key-camel",
  "ssh_key": "ssh-key-val",
  "sshKey": "ssh-key-camel",
  "master_key": "master-key-val",
  "masterKey": "master-key-camel",
  "client_key": "client-key-val",
  "clientKey": "client-key-camel",
  "apikey": "compact-apikey-val",
  "aws_secret_access_key": "aws-sec-access-val"
}
EOF
"$py_bin" -c '
import json, sys
path, tok_prefix, pem_b, pem_e = sys.argv[1:5]
payload = {
    "decision_key": "Bearer hidden-bearer-in-benign",
    "key_metric": tok_prefix + "HIDDENBENIGN999",
    "request_key": "api_key=inline-api-secret",
    "key_risk": pem_b + "\nhidden-pem-body\n" + pem_e,
}
with open(path, "w", encoding="utf-8") as fh:
    json.dump(payload, fh)
' "$scratch/benign-with-secrets.json" "$token_prefix" "$pem_begin" "$pem_end"
set +e
run_proof \
    --title "cred-key-precision" \
    --run "benign-cmd=cat \"$scratch/cred-keys.json\"" \
    --attach "cred-file=$scratch/cred-keys.json" \
    --attach "benign-leaks=$scratch/benign-with-secrets.json" \
    --out "$cred_html" \
    --no-open >/dev/null
cred_rc=$?
set -e
check "credential-key precision proof exits 0" [ "$cred_rc" -eq 0 ]
for benign_val in \
    "adopt-v2-protocol" \
    "42719" \
    "8000" \
    "rbac-strict" \
    "cache-skew" \
    "12345" \
    "req-9981" \
    "camel-decision" \
    "9000" \
    "abac-v1" \
    "client-req-77" \
    "pub-label-ok" \
    "benign-kv-ok" \
    "lax-policy-ok" \
    "all-green-ok" \
    "4096"
do
    check "benign JSON field value preserved ($benign_val)" file_contains "$cred_html" "$benign_val"
done
for secret_val in \
    "nested-api-secret" \
    "raw-key-val" \
    "raw-key1-val" \
    "raw-tok-val" \
    "raw-tok1-val" \
    "raw-pw-val" \
    "pw-hash-val" \
    "pw-list-val" \
    "raw-passwd-val" \
    "raw-passphrase-val" \
    "raw-authz-val" \
    "http-authz-val" \
    "authz-hdr-val" \
    "session-cookie-val" \
    "raw-secret-nested" \
    "rails-secret-base" \
    "multi-sec-val" \
    "proxy-auth-kebab" \
    "proxy-auth-snake" \
    "proxy-auth-camel" \
    "bearer-tok-val" \
    "acc-toks-val" \
    "tok-value-val" \
    "refresh-tok-val" \
    "db-pw-val" \
    "user-pw-val" \
    "root-passwd-val" \
    "ssh-phrase-val" \
    "wh-sec-val" \
    "cli-sec-val" \
    "xapi-kebab-val" \
    "xapi-upper-val" \
    "xapikey-prefixed-val" \
    "aws-secretkey-val" \
    "aws-akid-val" \
    "priv-pem-val" \
    "jwk-d-secret" \
    "multi-apikey-val" \
    "apikey-digit-val" \
    "oauth2-key-val" \
    "raw-key-mat-val" \
    "api-key-val" \
    "api-key-camel" \
    "access-key-val" \
    "access-key-camel" \
    "secret-key-val" \
    "secret-key-camel" \
    "priv-key-val" \
    "priv-key-camel" \
    "sign-key-val" \
    "sign-key-camel" \
    "enc-key-val" \
    "enc-key-camel" \
    "auth-key-val" \
    "auth-key-camel" \
    "ssh-key-val" \
    "ssh-key-camel" \
    "master-key-val" \
    "master-key-camel" \
    "client-key-val" \
    "client-key-camel" \
    "compact-apikey-val" \
    "aws-sec-access-val" \
    "hidden-bearer-in-benign" \
    "${token_prefix}HIDDENBENIGN999" \
    "inline-api-secret" \
    "hidden-pem-body"
do
    check "credential or embedded secret value redacted ($secret_val)" file_lacks "$cred_html" "$secret_val"
done
check "Bearer scrub inside benign JSON preserves closing quote" file_contains "$cred_html" "Bearer [REDACTED]&quot;"
check "api_key scrub inside benign JSON preserves closing quote" file_contains "$cred_html" "api_key=[REDACTED]&quot;"

# 6d3. No JSON double-scrub corruption and full plain-text scrubbing on embedded quotes / mixed NDJSON+PEM
check "maybe_scrub_json_text keeps valid JSON on escaped quotes, trailing Bearer, and scrubs plain-text quotes & mixed NDJSON+PEM" "$py_bin" -c '
import importlib.util, json, sys
proof_path, tok_prefix, pem_b, pem_e = sys.argv[1:5]
spec = importlib.util.spec_from_file_location("proof_mod", proof_path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

# Escaped quotes and trailing Bearer/api_key= must stay valid JSON without secret leaks.
for payload in (
    {"decision_key": "Authorization: Bearer \"my-secret\"", "request_key": "api_key=\"sec123\""},
    {"note": "Bearer ", "other": "val"},
    {"note": "api_key=", "other": "val"},
    {"note": "api_key:\nnot-a-key"},
):
    scrubbed = mod.maybe_scrub_json_text(json.dumps(payload))
    parsed = json.loads(scrubbed)
    assert isinstance(parsed, dict), scrubbed
    assert "my-secret" not in scrubbed and "sec123" not in scrubbed, scrubbed

# Plain-text secrets containing mixed quotes must redact completely (no post-quote suffix leak).
for raw_line, leak in (
    ("api_key=\"abc\x27def\"", "def"),
    ("api_key=\x27abc\"def\x27", "def"),
    ("Authorization: Bearer tok\x27en123", "en123"),
    ("Bearer \"\"secret123", "secret123"),
):
    out = mod.scrub_plain_text(raw_line)
    assert leak not in out and "[REDACTED]" in out, (raw_line, out)

# Mixed NDJSON + multi-line PEM scrubs both without corrupting JSON lines.
mixed = "\n".join([
    json.dumps({"decision_key": "Bearer \"nd-sec\"", "api_key": "nd-key"}),
    pem_b,
    "mixed-pem-body",
    pem_e,
    json.dumps({"note": "Bearer ", "ok": True}),
])
mixed_out = mod.maybe_scrub_json_text(mixed)
assert "nd-sec" not in mixed_out and "nd-key" not in mixed_out and "mixed-pem-body" not in mixed_out, mixed_out
lines = mixed_out.splitlines()
assert json.loads(lines[0])["api_key"] == "[REDACTED]"
assert json.loads(lines[-1]) == {"note": "Bearer ", "ok": True}

# Secret prefix in a JSON dict key itself is scrubbed without corrupting JSON.
key_leak = mod.maybe_scrub_json_text(json.dumps({tok_prefix + "KEYLEAK99": "ok"}))
assert "KEYLEAK99" not in key_leak and json.loads(key_leak) == {"[REDACTED]": "ok"}
' "$proof_py" "$token_prefix" "$pem_begin" "$pem_end"

# 6e. Provenance header and dossier cards
prov_html="$scratch/provenance.html"
set +e
run_proof \
    --title "provenance" \
    --claim "zero-test filters fail closed" \
    --disproof "a misspelled filter still renders PASS" \
    --condition "cwd=worktree" \
    --substitution "fixture=live-suite" \
    --unverified "Windows runner not executed" \
    --run "ok=printf 'running 2 tests\n'" \
    --out "$prov_html" \
    --no-open >/dev/null
prov_rc=$?
set -e
check "provenance run exits 0" [ "$prov_rc" -eq 0 ]
full_sha="$(git rev-parse HEAD 2>/dev/null || true)"
if [ -n "$full_sha" ]; then
    check "header records full 40-char git SHA" file_contains "$prov_html" "$full_sha"
fi
check "claim card is rendered" file_contains "$prov_html" "zero-test filters fail closed"
check "disproof card is rendered" file_contains "$prov_html" "a misspelled filter still renders PASS"
check "condition card is rendered" file_contains "$prov_html" "cwd=worktree"
check "substitution card is rendered" file_contains "$prov_html" "fixture=live-suite"
check "unverified card is rendered" file_contains "$prov_html" "Windows runner not executed"
check "provenance HTML has zero script tags" file_lacks "$prov_html" "<script"

# Dirty-worktree badge uses a throwaway repo so the ticket worktree state cannot flake the check
dirty_repo="$scratch/dirty-repo"
mkdir -p "$dirty_repo"
git -C "$dirty_repo" init -q
git -C "$dirty_repo" config user.email "proof@example.test"
git -C "$dirty_repo" config user.name "proof"
printf 'clean\n' > "$dirty_repo/tracked.txt"
git -C "$dirty_repo" add tracked.txt
git -C "$dirty_repo" commit -q -m "init"
clean_html="$scratch/clean-tree.html"
set +e
( cd "$dirty_repo" && run_proof --title "clean-tree" --run "ok=echo ok" --out "$clean_html" --no-open >/dev/null )
clean_rc=$?
set -e
check "clean throwaway repo proof exits 0" [ "$clean_rc" -eq 0 ]
check "clean throwaway repo omits DIRTY WORKTREE badge" file_lacks "$clean_html" "DIRTY WORKTREE"
printf 'dirty\n' >> "$dirty_repo/tracked.txt"
dirty_html="$scratch/dirty-tree.html"
set +e
( cd "$dirty_repo" && run_proof --title "dirty-tree" --run "ok=echo ok" --out "$dirty_html" --no-open >/dev/null )
dirty_rc=$?
set -e
check "dirty throwaway repo proof exits 0" [ "$dirty_rc" -eq 0 ]
check "dirty throwaway repo renders DIRTY WORKTREE badge" file_contains "$dirty_html" "DIRTY WORKTREE"

# 6f. SVG sandbox still rejects script and cannot inject a script tag
svg_html="$scratch/svg-sandbox.html"
set +e
run_proof \
    --title "svg-sandbox" \
    --run "ok=echo ok" \
    --attach "fig=$scratch/diagram.svg" \
    --out "$svg_html" \
    --no-open >/dev/null
svg_rc=$?
set -e
check "sandboxed SVG proof exits 0" [ "$svg_rc" -eq 0 ]
check "sandboxed SVG uses img data URI" file_contains "$svg_html" "data:image/svg+xml;base64,"
check "sandboxed SVG HTML has zero script tags" file_lacks "$svg_html" "<script"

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

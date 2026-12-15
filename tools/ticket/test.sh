#!/usr/bin/env bash
# Hermetic tests for tools/ticket/ticket.sh against a fake `gh`.
# Run: bash tools/ticket/test.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"

cat > "$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_LOG"
[ -z "${FAKE_FAIL:-}" ] || exit 1
case "$*" in
  *"--json labels"*)
    cat "$FIXTURE/labels.txt"
    ;;
  *"api --paginate --slurp repos/"*"/issues/"*"/comments"*)
    cat "$FIXTURE/comments.json"
    ;;
  *"api -X PATCH repos/"*"/issues/comments/"*)
    cat > "$FIXTURE/patched_body.txt"
    printf '{"id": 9001}\n'
    ;;
  *"api repos/"*"/issues/"*"--jq .id"*)
    cat "$FIXTURE/blocker_id.txt"
    ;;
  *"api -X POST repos/"*"/dependencies/blocked_by"*)
    printf '{"ok": true}\n'
    ;;
  "api user"|"api repos/"*"/issues/"[0-9]*|"api repos/"*"/labels/owo-claim-"*|"api graphql "*)
    exec python3 "$CLAIM_FIXTURE" fake "$@"
    ;;
esac
EOF
chmod +x "$tmp/bin/gh"

export PRECLAIM=1 OWO_TICKET_RUN=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
export CLAIM_FIXTURE="$here/../ticket/test-ownership.py"
export PATH="$tmp/bin:$PATH" FIXTURE="$tmp" FAKE_LOG="$tmp/gh.log"
failures=0

reset_fixture() {
  : > "$FAKE_LOG"
  rm -f "$tmp/patched_body.txt"
  printf 'runbook:02-workspace\nready-for-agent\nenhancement\n' > "$tmp/labels.txt"
  printf '424242\n' > "$tmp/blocker_id.txt"
  cat > "$tmp/comments.json" <<'JSON'
[
  [
    {
      "id": 9001,
      "body": "## Plan\nFix it.\n\n## Rollout\n- [x] 1. Research and plan\n- [ ] 2. Workspace\n- [ ] 3. Implement\n- [ ] 12. Comment cleanup\n- [ ] 13. Human review\n"
    },
    {
      "id": 9002,
      "body": "2026-12-07 step 1: planned"
    }
  ]
]
JSON
}

expect() { # <name> <expected exit> <expected text in output, or ""> -- <args...>
  local name=$1 want=$2 text=$3 got out
  shift 4
  set +e
  out=$(bash "$here/ticket.sh" "$@" 2>&1)
  got=$?
  set -e
  if [ "$got" != "$want" ] || { [ -n "$text" ] && [[ "$out" != *"$text"* ]]; }; then
    echo "FAIL $name: exit $got (want $want), output: $out"
    failures=$((failures + 1))
  fi
}

assert_log_contains() {
  local name=$1 needle=$2
  if ! grep -qF -- "$needle" "$FAKE_LOG"; then
    echo "FAIL $name: '$needle' not found in gh log"
    failures=$((failures + 1))
  fi
}

assert_log_lacks() {
  local name=$1 needle=$2
  if grep -qF -- "$needle" "$FAKE_LOG"; then
    echo "FAIL $name: unexpected '$needle' in gh log"
    failures=$((failures + 1))
  fi
}

assert_file_contains() {
  local name=$1 file=$2 needle=$3
  if [ ! -f "$file" ] || ! grep -qF -- "$needle" "$file"; then
    echo "FAIL $name: '$needle' not found in $file"
    failures=$((failures + 1))
  fi
}

# 1. Ownership checks use a stateful fake with a real concurrent create race.
python3 "$CLAIM_FIXTURE"
reset_fixture
OWNERS=other expect "step refuses reassigned ticket" 2 "assigned to someone else" -- step 78 4
assert_log_lacks "foreign ticket is untouched" "issue edit"

# 2. step label swap (removes old runbook:* labels, keeps non-runbook labels, adds new)
reset_fixture
expect "step swaps runbook label" 0 "#78 -> runbook:04-reviews" -- step 78 4 --repo o/r
assert_log_contains "step removes old runbook label" "--remove-label runbook:02-workspace"
assert_log_contains "step adds target label" "--add-label runbook:04-reviews"
assert_log_lacks "step preserves non-runbook labels" "--remove-label enhancement"

# 3. step no-op when already at target
reset_fixture
expect "step no-op when already at target" 0 "already at runbook:02-workspace" -- step 78 2
assert_log_lacks "step no-op skips edit" "issue edit"

# 4. tick marks checkbox [x] and PATCHes comment 9001
reset_fixture
expect "tick marks step 2 done" 0 "ticked #78 step 2" -- tick 78 2 --repo o/r
assert_log_contains "tick patches comment 9001" "api -X PATCH repos/o/r/issues/comments/9001 -F body=@-"
assert_file_contains "tick checked step 2" "$tmp/patched_body.txt" "- [x] 2. Workspace"
assert_file_contains "tick kept step 3 unchecked" "$tmp/patched_body.txt" "- [ ] 3. Implement"
assert_file_contains "tick kept step 12 unchecked" "$tmp/patched_body.txt" "- [ ] 12. Comment cleanup"

# 5. tick with --na, --log, and --next in one call
reset_fixture
expect "tick --na --log --next" 0 "ticked #78 step 12 (n/a)" -- tick 78 12 --na "CI ratchet" --log "enforced in primary PR" --next 13 --repo o/r
assert_file_contains "tick --na marks [-]" "$tmp/patched_body.txt" "- [-] 12. Comment cleanup (n/a: CI ratchet)"
assert_log_contains "tick --log posts dated step comment" "step 12: enforced in primary PR"
assert_log_contains "tick --next advances label" "--add-label runbook:13-human-review"

# 6. tick does not confuse step 1 with step 12 or 13, and handles CRLF
reset_fixture
cat > "$tmp/comments.json" <<'JSON'
[
  {
    "id": 9001,
    "body": "## Plan\r\nFix.\r\n\r\n## Rollout\r\n- [ ] 1. Research and plan\r\n- [ ] 12. Comment cleanup\r\n"
  }
]
JSON
expect "tick step 1 with CRLF" 0 "ticked #78 step 1" -- tick 78 1
assert_file_contains "tick step 1 checked" "$tmp/patched_body.txt" "- [x] 1. Research and plan"
assert_file_contains "tick step 1 left 12 untouched" "$tmp/patched_body.txt" "- [ ] 12. Comment cleanup"

# 7. tick fails closed when ## Rollout is missing or step is missing
reset_fixture
printf '[{"id": 9001, "body": "no checklist here"}]\n' > "$tmp/comments.json"
expect "tick fails without Rollout" 1 "no ## Rollout" -- tick 78 2
assert_log_lacks "tick without Rollout never PATCHes" "PATCH"

reset_fixture
expect "tick fails on missing step in Rollout" 1 "step 9 not found" -- tick 78 9
assert_log_lacks "tick missing step never PATCHes" "PATCH"

# 8. block links native blocked_by dependency
reset_fixture
expect "block links blocker id" 0 "linked #78 blocked_by #77 (id 424242)" -- block 78 77 --repo o/r
assert_log_contains "block reads blocker id" "api repos/o/r/issues/77 --jq .id"
assert_log_contains "block posts dependency" "api -X POST repos/o/r/issues/78/dependencies/blocked_by -F issue_id=424242"

# 9. needs-human swaps ready-for-agent -> ready-for-human and comments
reset_fixture
expect "needs-human flags issue" 0 "flagged #78 needs-human" -- needs-human 78 "approve prod deploy" --repo o/r
assert_log_contains "needs-human swaps labels" "--remove-label ready-for-agent --add-label ready-for-human"
assert_log_contains "needs-human posts comment" "**Needs human:** approve prod deploy"

# 10. ensure-labels creates all 15 labels
reset_fixture
expect "ensure-labels creates 15 labels" 0 "ensured 15 runbook/triage labels" -- ensure-labels --repo o/r
assert_log_contains "ensure-labels creates 01-plan" "label create runbook:01-plan -R o/r --force"
assert_log_contains "ensure-labels creates 13-human-review" "label create runbook:13-human-review -R o/r --force"
assert_log_contains "ensure-labels creates ready-for-human" "label create ready-for-human -R o/r --force"

# 11. Regression tests for review findings: fences, suffixed Rollout, --na overwrite/un-tick, malformed JSON, trailing newline
reset_fixture
cat > "$tmp/comments.json" <<'JSON'
[
  {
    "id": 9000,
    "body": "Example:\n```\n## Rollout\n- [ ] 2. Fake\n```\n"
  },
  {
    "id": 9001,
    "body": "## Plan\nFix.\n\n## Rollout (Standard)\n- [-] 2. Workspace (n/a: old reason)\n"
  }
]
JSON
expect "tick ignores fenced Rollout and updates --na reason" 0 "ticked #78 step 2 (n/a)" -- tick 78 2 --na "new reason"
assert_log_contains "tick patched real comment 9001" "comments/9001"
assert_file_contains "tick replaced old n/a reason" "$tmp/patched_body.txt" "- [-] 2. Workspace (n/a: new reason)"
if grep -qF "old reason" "$tmp/patched_body.txt"; then
  echo "FAIL tick kept stale n/a reason"; failures=$((failures + 1))
fi
if [ "$(tail -c 1 "$tmp/patched_body.txt" | wc -l | tr -d '[:space:]')" != "1" ]; then
  echo "FAIL tick stripped trailing newline"; failures=$((failures + 1))
fi

# Un-ticking a prior [-] step removes stale (n/a: ...) suffix
expect "tick without --na strips stale n/a suffix" 0 "ticked #78 step 2" -- tick 78 2
assert_file_contains "tick marked [x] without n/a" "$tmp/patched_body.txt" "- [x] 2. Workspace"
if grep -qF "(n/a:" "$tmp/patched_body.txt"; then
  echo "FAIL tick left stale (n/a:) suffix"; failures=$((failures + 1))
fi

# Malformed JSON object / non-string body fails closed with exit 2
reset_fixture
printf '{"error": "bad"}\n' > "$tmp/comments.json"
expect "rejects non-list comments JSON" 2 "expected JSON list" -- tick 78 2
printf '[{"id": 9001, "body": 123}]\n' > "$tmp/comments.json"
expect "rejects non-string comment body" 2 "non-string comment body" -- tick 78 2

# 12. Fail-closed input validation (exit 2, zero gh calls)
reset_fixture
expect "rejects missing subcommand" 2 "usage:" --
expect "rejects unknown subcommand" 2 "usage:" -- bogus 78
expect "rejects non-numeric issue" 2 "must be a positive integer" -- claim abc
expect "rejects zero issue" 2 "must be a positive integer" -- claim 0
expect "rejects leading-zero issue 00" 2 "must be a positive integer" -- claim 00
expect "rejects leading-zero blocker 078" 2 "must be a positive integer" -- block 78 078
expect "rejects out-of-range step 0" 2 "step must be 1..13" -- step 78 0
expect "rejects out-of-range step 14" 2 "step must be 1..13" -- step 78 14
expect "rejects self-block" 2 "cannot block itself" -- block 78 78
expect "rejects traversal --repo" 2 "invalid --repo" -- claim 78 --repo ../evil/repo
expect "rejects empty --na" 2 "non-empty" -- tick 78 2 --na ""
expect "rejects multiline --na" 2 "single-line" -- tick 78 2 --na $'line1\nline2'
expect "rejects empty needs-human message" 2 "non-empty" -- needs-human 78 ""
if [ -s "$FAKE_LOG" ]; then
  echo "FAIL validation made unexpected gh calls: $(cat "$FAKE_LOG")"
  failures=$((failures + 1))
fi

# 13. Propagates gh failure
reset_fixture
FAKE_FAIL=1 expect "propagates gh failure on claim" 2 "Stop and inspect" -- claim 78

if [ "$failures" = 0 ]; then
  echo "all checks passed"
else
  echo "$failures failed"
  exit 1
fi

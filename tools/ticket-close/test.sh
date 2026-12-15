#!/usr/bin/env bash
# Checks ticket-close.sh against a fake `gh`. Run: bash tools/ticket-close/test.sh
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
  *"--json comments"*) cat "$FIXTURE/comments.txt" ;;
  *"--json labels"*) cat "$FIXTURE/labels.txt" ;;
  "api user"|"api repos/"*"/issues/"[0-9]*|"api repos/"*"/labels/owo-claim-"*|"api graphql "*)
    exec python3 "$CLAIM_FIXTURE" fake "$@"
    ;;
esac
EOF
chmod +x "$tmp/bin/gh"
export PRECLAIM=1 OWO_TICKET_RUN=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
export CLAIM_FIXTURE="$here/../ticket/test-ownership.py"
export PATH="$tmp/bin:$PATH" FIXTURE="$tmp" FAKE_LOG="$tmp/gh.log" OWO_HOME="$tmp/owo"
sep='<<<end-of-comment>>>'
failures=0

# Writes a plan with steps 1-12 ticked ("x"), plus a log line per step;
# arguments override one step each as <step>=<mark>, and "nolog=<step>" drops its log line.
fixture() {
  local marks=() nolog="" n arg
  for n in $(seq 1 12); do marks[n]=x; done
  for arg in "$@"; do
    case "$arg" in
      nolog=*) nolog="$nolog ${arg#nolog=} " ;;
      *) marks[${arg%%=*}]=${arg#*=} ;;
    esac
  done
  {
    printf '## Plan\nThe fix.\n\n## Rollout\n'
    for n in $(seq 1 13); do printf -- '- [%s] %s. Step\n' "${marks[n]:- }" "$n"; done
    printf '%s\n' "$sep"
    for n in $(seq 1 12); do
      case "$nolog" in *" $n "*) continue ;; esac
      printf '2026-12-01 step %s: done\n%s\n' "$n" "$sep"
    done
  } > "$tmp/comments.txt"
  printf 'runbook:13-human-review\nbug\n' > "$tmp/labels.txt"
  : > "$FAKE_LOG"
}

expect() { # <name> <expected exit> <expected text in output, or ""> -- <args...>
  local name=$1 want=$2 text=$3 got out
  shift 4
  set +e; out=$(bash "$here/ticket-close.sh" "$@" 2>&1); got=$?; set -e
  if [ "$got" != "$want" ] || { [ -n "$text" ] && [[ "$out" != *"$text"* ]]; }; then
    echo "FAIL $name: exit $got (want $want), output: $out"; failures=$((failures + 1))
  fi
}

closed() { grep -q "issue close" "$FAKE_LOG"; }

fixture
expect "all done closes" 0 "closed #7" -- 7 --repo o/r
closed || { echo "FAIL all done closes: no close call"; failures=$((failures + 1)); }
grep -q -- "deleteLabel" "$FAKE_LOG" || { echo "FAIL claim not released"; failures=$((failures + 1)); }
grep -q -- "--remove-label runbook:13-human-review" "$FAKE_LOG" || { echo "FAIL label not removed"; failures=$((failures + 1)); }
grep -q -- "--remove-label bug" "$FAKE_LOG" && { echo "FAIL removed a non-runbook label"; failures=$((failures + 1)); }

fixture 9=" "
expect "unticked step refuses" 1 "step 9: not ticked" -- 7
closed && { echo "FAIL unticked step still closed"; failures=$((failures + 1)); }

fixture nolog=10
expect "ticked but unlogged refuses" 1 "step 10: ticked but has no log comment" -- 7

fixture 9=- nolog=9
expect "n/a step needs no log" 0 "closed #7" -- 7

fixture
printf '## Review\n- [ ] 4 fix the nit\n%s\n' "$sep" >> "$tmp/comments.txt"
expect "checkboxes outside Rollout ignored" 0 "closed #7" -- 7

fixture
printf '%s\n' "$sep" > "$tmp/comments.txt"
expect "no Rollout refuses" 1 "no Rollout checklist" -- 7

fixture
OWNERS=other expect "close refuses reassignment" 2 "assigned to someone else" -- 7
closed && { echo "FAIL closed after reassignment"; failures=$((failures + 1)); }

fixture
expect "dry run doesn't close" 0 "would close #7" -- 7 --dry-run
closed && { echo "FAIL dry run closed"; failures=$((failures + 1)); }

expect "bad issue number" 2 "must be a number" -- abc
expect "unknown flag" 2 "usage" -- 7 --force

fixture
FAKE_FAIL=1 expect "gh failure" 2 "couldn't read" -- 7

# --- Ratchet harvesting tests ---
assert_file_contains() {
  local name=$1 file=$2 needle=$3
  if [ ! -f "$file" ] || ! grep -qF -- "$needle" "$file"; then
    echo "FAIL $name: '$needle' not found in $file"; failures=$((failures + 1))
  fi
}

assert_file_lacks() {
  local name=$1 file=$2 needle=$3
  if [ -f "$file" ] && grep -qF -- "$needle" "$file"; then
    echo "FAIL $name: unexpected '$needle' in $file"; failures=$((failures + 1))
  fi
}

# 1. No ratchet lines -> audit file is not created
rm -rf "$OWO_HOME"
fixture
expect "no ratchet lines leaves audits untouched" 0 "closed #7" -- 7 --repo o/r
if [ -e "$OWO_HOME/audits/o-r.md" ]; then
  echo "FAIL no ratchet lines: unexpectedly created $OWO_HOME/audits/o-r.md"; failures=$((failures + 1))
fi

# 2. Extracts ratchet-candidate: (bare, bulleted, CRLF) and step 6 bounce; ignores fences, prose, and ratchet: none
rm -rf "$OWO_HOME"
fixture
{
  printf '2026-12-07 step 4: fixed review findings\r\n'
  printf 'ratchet-candidate: missing CRLF strip -> add awk CRLF fixture\r\n'
  printf '  - ratchet-candidate: duplicate candidate -> dedupe in awk\n'
  printf '  - ratchet-candidate: duplicate candidate -> dedupe in awk\n'
  printf 'ratchet: none (one-off typo)\n'
  printf 'prose mentioning `ratchet-candidate:` should not trigger\n'
  printf '```\nratchet-candidate: inside fenced code -> ignore me\n```\n'
  printf '%s\n' "$sep"
  printf '2026-12-07 step 6: back to step 3, round 1 (lint failed on trailing space)\n'
  printf 'ratchet-candidate: trailing space -> enable whitespace lint\n'
  printf '%s\n' "$sep"
} >> "$tmp/comments.txt"
expect "harvests ratchet-candidate and step 6 bounce" 0 "closed #7" -- 7 --repo o/r
audit_file="$OWO_HOME/audits/o-r.md"
assert_file_contains "has Ratchet queue header" "$audit_file" "## Ratchet queue"
assert_file_contains "harvested CRLF candidate" "$audit_file" "- #7 | ratchet-candidate: missing CRLF strip -> add awk CRLF fixture"
assert_file_contains "harvested bulleted candidate" "$audit_file" "- #7 | ratchet-candidate: duplicate candidate -> dedupe in awk"
assert_file_contains "harvested step 6 bounce without date" "$audit_file" "- #7 | step 6: back to step 3, round 1 (lint failed on trailing space)"
assert_file_contains "harvested second candidate" "$audit_file" "- #7 | ratchet-candidate: trailing space -> enable whitespace lint"
assert_file_lacks "omits date prefix (RULE-021 safety)" "$audit_file" "2026-12-07"
assert_file_lacks "ignores ratchet: none" "$audit_file" "ratchet: none"
assert_file_lacks "ignores prose mention" "$audit_file" "prose mentioning"
assert_file_lacks "ignores fenced code block" "$audit_file" "inside fenced code"
dup_count=$(grep -cF -- "- #7 | ratchet-candidate: duplicate candidate -> dedupe in awk" "$audit_file")
if [ "$dup_count" != "1" ]; then
  echo "FAIL in-batch dedupe: expected 1 occurrence, got $dup_count"; failures=$((failures + 1))
fi

# 3. Re-running with same + new candidate deduplicates existing and inserts inside ## Ratchet queue before later sections
cat > "$audit_file" <<'EOF'
# o-r

## Ratchet queue

- #7 | ratchet-candidate: missing CRLF strip -> add awk CRLF fixture

## Audit log

- 2026-12-01 | clean-slate-audit | daily | 0 open issues
EOF
fixture
{
  printf 'ratchet-candidate: missing CRLF strip -> add awk CRLF fixture\n'
  printf 'ratchet-candidate: new class -> new lint\n'
  printf '%s\n' "$sep"
} >> "$tmp/comments.txt"
expect "idempotent insert before next section" 0 "closed #7" -- 7 --repo o/r
dup_count=$(grep -cF -- "- #7 | ratchet-candidate: missing CRLF strip -> add awk CRLF fixture" "$audit_file")
if [ "$dup_count" != "1" ]; then
  echo "FAIL cross-run dedupe: expected 1 occurrence, got $dup_count"; failures=$((failures + 1))
fi
assert_file_contains "appended new entry" "$audit_file" "- #7 | ratchet-candidate: new class -> new lint"
assert_file_contains "preserved Audit log section" "$audit_file" "- 2026-12-01 | clean-slate-audit | daily | 0 open issues"
# Verify new entry sits before ## Audit log
new_line=$(grep -nF -- "- #7 | ratchet-candidate: new class -> new lint" "$audit_file" | cut -d: -f1)
log_line=$(grep -nF -- "## Audit log" "$audit_file" | cut -d: -f1)
if [ "$new_line" -ge "$log_line" ]; then
  echo "FAIL section placement: new entry (line $new_line) must precede ## Audit log (line $log_line)"; failures=$((failures + 1))
fi

# 4. Existing audit file without ## Ratchet queue appends section cleanly
cat > "$audit_file" <<'EOF'
# o-r

- 2026-12-01 | clean-slate-audit | daily | 0 open issues
EOF
fixture
printf 'ratchet-candidate: bare except -> AST gate\n%s\n' "$sep" >> "$tmp/comments.txt"
expect "appends Ratchet queue to existing log" 0 "closed #7" -- 7 --repo o/r
assert_file_contains "kept prior log line" "$audit_file" "- 2026-12-01 | clean-slate-audit | daily | 0 open issues"
assert_file_contains "added Ratchet queue" "$audit_file" "## Ratchet queue"
assert_file_contains "added entry under Ratchet queue" "$audit_file" "- #7 | ratchet-candidate: bare except -> AST gate"

# 5. --dry-run does not write to audit file
rm -rf "$OWO_HOME"
fixture
printf 'ratchet-candidate: dry-run check -> never write\n%s\n' "$sep" >> "$tmp/comments.txt"
expect "dry run skips audit write" 0 "would harvest 1 ratchet" -- 7 --repo o/r --dry-run
if [ -e "$OWO_HOME/audits/o-r.md" ]; then
  echo "FAIL dry run wrote audit file"; failures=$((failures + 1))
fi

# 6. Failed Rollout check does not write to audit file (PROG-064)
rm -rf "$OWO_HOME"
fixture 9=" "
printf 'ratchet-candidate: unticked step -> must not write\n%s\n' "$sep" >> "$tmp/comments.txt"
expect "failed rollout skips audit write" 1 "step 9: not ticked" -- 7 --repo o/r
if [ -e "$OWO_HOME/audits/o-r.md" ]; then
  echo "FAIL failed rollout wrote audit file"; failures=$((failures + 1))
fi

# 7. Without --repo, derives <owner>-<repo>.md from git origin remote
rm -rf "$OWO_HOME"
mkdir -p "$tmp/fake-repo"
git -C "$tmp/fake-repo" init -q
git -C "$tmp/fake-repo" remote add origin "https://github.com/Acme-Org/widget.git"
fixture
printf 'ratchet-candidate: remote slug -> Acme-Org-widget.md\n%s\n' "$sep" >> "$tmp/comments.txt"
(cd "$tmp/fake-repo" && bash "$here/ticket-close.sh" 7 >/dev/null)
assert_file_contains "git remote derived audit file" "$OWO_HOME/audits/Acme-Org-widget.md" "- #7 | ratchet-candidate: remote slug -> Acme-Org-widget.md"

# 8. Unsafe --repo slugs rejected (fail closed)
rm -rf "$OWO_HOME"
fixture
printf 'ratchet-candidate: traversal -> reject\n%s\n' "$sep" >> "$tmp/comments.txt"
expect "unsafe repo traversal rejected" 2 "invalid" -- 7 --repo ../evil/repo
expect "leading slash repo rejected" 2 "invalid" -- 7 --repo /repo
expect "leading dash repo rejected" 2 "invalid" -- 7 --repo -owner/repo

# 9. Empty (0-byte) existing audit file still receives ratchet entries
rm -rf "$OWO_HOME"
mkdir -p "$OWO_HOME/audits"
: > "$OWO_HOME/audits/o-r.md"
fixture
printf 'ratchet-candidate: empty file -> write queue\n%s\n' "$sep" >> "$tmp/comments.txt"
expect "empty existing audit file writes entries" 0 "closed #7" -- 7 --repo o/r
assert_file_contains "0-byte file got header" "$OWO_HOME/audits/o-r.md" "## Ratchet queue"
assert_file_contains "0-byte file got entry" "$OWO_HOME/audits/o-r.md" "- #7 | ratchet-candidate: empty file -> write queue"

# 10. Existing audit file with CRLF line endings deduplicates and inserts cleanly
rm -rf "$OWO_HOME"
mkdir -p "$OWO_HOME/audits"
printf '# o-r\r\n\r\n## Ratchet queue\r\n\r\n- #7 | ratchet-candidate: crlf existing -> dedupe\r\n' > "$OWO_HOME/audits/o-r.md"
fixture
printf 'ratchet-candidate: crlf existing -> dedupe\nratchet-candidate: crlf new -> append\n%s\n' "$sep" >> "$tmp/comments.txt"
expect "CRLF audit file inserts cleanly" 0 "closed #7" -- 7 --repo o/r
assert_file_contains "CRLF file appended new entry" "$OWO_HOME/audits/o-r.md" "- #7 | ratchet-candidate: crlf new -> append"
dup_count=$(grep -cF -- "- #7 | ratchet-candidate: crlf existing -> dedupe" "$OWO_HOME/audits/o-r.md")
if [ "$dup_count" != "1" ]; then
  echo "FAIL CRLF dedupe: expected 1 occurrence, got $dup_count"; failures=$((failures + 1))
fi

# 11. Trailing slash on GitHub remote URL still derives <owner>-<repo>.md
rm -rf "$OWO_HOME"
git -C "$tmp/fake-repo" remote set-url origin "https://github.com/Acme-Org/widget/"
fixture
printf 'ratchet-candidate: trailing slash remote -> Acme-Org-widget.md\n%s\n' "$sep" >> "$tmp/comments.txt"
(cd "$tmp/fake-repo" && bash "$here/ticket-close.sh" 7 >/dev/null)
assert_file_contains "trailing-slash remote derived audit file" "$OWO_HOME/audits/Acme-Org-widget.md" "- #7 | ratchet-candidate: trailing slash remote -> Acme-Org-widget.md"

[ "$failures" = 0 ] && echo "all checks passed" || { echo "$failures failed"; exit 1; }

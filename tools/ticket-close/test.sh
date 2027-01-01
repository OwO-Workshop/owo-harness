#!/usr/bin/env bash
# Hermetic checks for ticket-close.sh against a real local bare git origin + fake `gh`.
# Run: bash tools/ticket-close/test.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
ticket_sh="$here/../ticket/ticket.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/bare" "$tmp/work" "$tmp/local-md/docs/agents"
git init --bare -q "$tmp/bare/origin.git"
git -C "$tmp/work" init -q
git -C "$tmp/work" config user.name "test"
git -C "$tmp/work" config user.email "test@localhost"
git -C "$tmp/work" remote add origin "$tmp/bare/origin.git"
printf 'init\n' > "$tmp/work/README.md"
git -C "$tmp/work" add README.md
git -C "$tmp/work" commit -q -m "init"
git -C "$tmp/work" branch -M main
git -C "$tmp/work" push -q -u origin main

cat > "$tmp/local-md/docs/agents/issue-tracker.md" <<'EOF'
# Issue tracker
Local markdown tracker in `.scratch/issues/`.
EOF

cat > "$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_LOG"
[ -z "${FAKE_FAIL:-}" ] || exit 1
case "$*" in
  *"api --paginate --slurp repos/"*"/issues/"*"/comments"*)
    cat "$FIXTURE/comments.json"
    exit 0
    ;;
  *"--json labels"*)
    cat "$FIXTURE/labels.txt"
    exit 0
    ;;
  *"pulls?state=open"*)
    printf '[[]]\n'
    exit 0
    ;;
  *"pulls?state=closed"*)
    printf '[[]]\n'
    exit 0
    ;;
  "api user")
    printf '{"login":"me"}\n'
    exit 0
    ;;
  "api repos/"*"/issues/"*)
    python3 - "$*" <<'PY'
import json, os, sys
num = int(sys.argv[1].rsplit("/", 1)[1].split()[0])
owners = [u for u in os.getenv("OWNERS", "me").split() if u]
print(json.dumps({
    "number": num,
    "state": "open",
    "title": f"Issue {num}",
    "html_url": f"https://github.com/o/r/issues/{num}",
    "user": {"login": "me"},
    "assignees": [{"login": u} for u in owners],
    "labels": [{"name": "runbook:13-human-review"}],
}))
PY
    exit 0
    ;;
  *"issue edit"*)
    [ -z "${FAIL_LABEL_REMOVE:-}" ] || { echo "mock label removal failed" >&2; exit 1; }
    exit 0
    ;;
  *"issue close"*)
    exit 0
    ;;
esac
EOF
chmod +x "$tmp/bin/gh"

export PATH="$tmp/bin:$PATH"
export FIXTURE="$tmp"
export FAKE_LOG="$tmp/gh.log"
export OWO_HOME="$tmp/owo"
export OWO_ACTOR="ck@host/close001"
export OWO_CLAIM_REMOTE="$tmp/bare/origin.git"
failures=0

clear_claims() {
  local ref
  while IFS= read -r ref; do
    [ -z "$ref" ] && continue
    git -C "$tmp/bare/origin.git" update-ref -d "$ref"
  done < <(git -C "$tmp/bare/origin.git" for-each-ref --format='%(refname)' refs/owo/claims)
}

get_claim_oid() {
  git -C "$tmp/bare/origin.git" rev-parse --verify -q "refs/owo/claims/$1" || true
}

claim_issue() {
  local num=${1:-7}
  clear_claims
  (cd "$tmp/work" && bash "$ticket_sh" claim "$num" --repo o/r >/dev/null)
  : > "$FAKE_LOG"
}

# Writes paginated comments JSON (split across 2 pages to verify pagination!)
# Arguments override steps as <step>=<mark>, "nolog=<step>", or "extra=<body_text>".
fixture() {
  python3 - "$tmp/comments.json" "$@" <<'PY'
import json, sys
out_path = sys.argv[1]
marks = {n: "x" for n in range(1, 13)}
nolog = set()
extras = []
for arg in sys.argv[2:]:
    if arg.startswith("nolog="):
        nolog.add(int(arg.split("=", 1)[1]))
    elif arg.startswith("extra="):
        extras.append(arg.split("=", 1)[1])
    elif "=" in arg:
        k, v = arg.split("=", 1)
        marks[int(k)] = v

plan_lines = ["## Plan", "The fix.", "", "## Rollout"]
for n in range(1, 14):
    plan_lines.append(f"- [{marks.get(n, ' ')}] {n}. Step")

page1 = [{"id": 1, "body": "\n".join(plan_lines)}]
page2 = []
cid = 2
for n in range(1, 13):
    if n in nolog:
        continue
    entry = {"id": cid, "body": f"2026-12-01 step {n}: done"}
    cid += 1
    if n <= 6:
        page1.append(entry)
    else:
        page2.append(entry)
for body in extras:
    page2.append({"id": cid, "body": body})
    cid += 1

with open(out_path, "w", encoding="utf-8") as fh:
    json.dump([page1, page2], fh)
PY
  printf 'runbook:13-human-review\nbug\n' > "$tmp/labels.txt"
  claim_issue 7
}

expect() { # <name> <expected exit> <expected text in output, or ""> -- <args...>
  local name=$1 want=$2 text=$3 got out
  shift 4
  set +e; out=$(cd "$tmp/work" && bash "$here/ticket-close.sh" "$@" 2>&1); got=$?; set -e
  if [ "$got" != "$want" ] || { [ -n "$text" ] && [[ "$out" != *"$text"* ]]; }; then
    echo "FAIL $name: exit $got (want $want), output: $out"; failures=$((failures + 1))
  fi
}

closed() { grep -q "issue close" "$FAKE_LOG"; }

# 1. Paginated comments (>1 page) close, remove runbook label, preserve bug label, release claim ref
fixture
expect "all done closes across paginated comments" 0 "closed #7" -- 7 --repo o/r
closed || { echo "FAIL all done closes: no close call"; failures=$((failures + 1)); }
grep -q -- "api --paginate --slurp repos/o/r/issues/7/comments" "$FAKE_LOG" || { echo "FAIL did not use paginated comments API"; failures=$((failures + 1)); }
if [ -n "$(get_claim_oid 7)" ]; then
  echo "FAIL claim ref was not released on close"; failures=$((failures + 1))
fi
grep -q -- "--remove-label runbook:13-human-review" "$FAKE_LOG" || { echo "FAIL label not removed"; failures=$((failures + 1)); }
grep -q -- "--remove-label bug" "$FAKE_LOG" && { echo "FAIL removed a non-runbook label"; failures=$((failures + 1)); }

# 2. Partial label removal failure STILL releases refs/owo/claims/<N>
fixture
FAIL_LABEL_REMOVE=1 expect "partial label failure exits 4" 4 "couldn't remove runbook:13-human-review" -- 7 --repo o/r
closed || { echo "FAIL partial label failure: issue not closed"; failures=$((failures + 1)); }
if [ -n "$(get_claim_oid 7)" ]; then
  echo "FAIL claim ref was NOT released after partial label removal failure"; failures=$((failures + 1))
fi

# 3. Rollout validation gates
fixture 9=" "
expect "unticked step refuses" 1 "step 9: not ticked" -- 7 --repo o/r
closed && { echo "FAIL unticked step still closed"; failures=$((failures + 1)); }

fixture nolog=10
expect "ticked but unlogged refuses" 1 "step 10: ticked but has no log comment" -- 7 --repo o/r

fixture 9=- nolog=9
expect "n/a step needs no log" 0 "closed #7" -- 7 --repo o/r

fixture "extra=## Review
- [ ] 4 fix the nit"
expect "checkboxes outside Rollout ignored" 0 "closed #7" -- 7 --repo o/r

fixture
printf '[[{"id": 1, "body": "no checklist"}]]\n' > "$tmp/comments.json"
expect "no Rollout refuses" 1 "no Rollout checklist" -- 7 --repo o/r

# 4. Ownership checks: unclaimed (3), reassigned (5), fenced after handoff (5)
fixture
clear_claims
expect "unclaimed refuses (exit 3)" 3 "unclaimed" -- 7 --repo o/r
closed && { echo "FAIL closed while unclaimed"; failures=$((failures + 1)); }

fixture
OWNERS=other expect "close refuses reassignment (exit 5)" 5 "reassigned" -- 7 --repo o/r
closed && { echo "FAIL closed after reassignment"; failures=$((failures + 1)); }

fixture
clear_claims
(cd "$tmp/work" && bash "$ticket_sh" claim 7 --driver "drv@host/00000001" --repo o/r >/dev/null)
(cd "$tmp/work" && bash "$ticket_sh" handoff 7 --driver "drv@host/00000001" --to "drv@host/00000001" --reason "merge train" --repo o/r >/dev/null)
: > "$FAKE_LOG"
expect "close refuses fenced old actor (exit 5)" 5 "claim lost" -- 7 --repo o/r
closed && { echo "FAIL closed after handoff fencing"; failures=$((failures + 1)); }

# 5. Dry run & input validation & local-markdown guardrail
fixture
expect "dry run doesn't close" 0 "would close #7" -- 7 --repo o/r --dry-run
closed && { echo "FAIL dry run closed"; failures=$((failures + 1)); }
if [ -z "$(get_claim_oid 7)" ]; then
  echo "FAIL dry run released claim ref"; failures=$((failures + 1))
fi

: > "$FAKE_LOG"
expect "bad issue number" 2 "positive integer" -- abc
expect "leading zero issue" 2 "positive integer" -- 07
expect "markdown path rejected" 2 "local markdown" -- docs/tickets/007.md
expect "unknown flag" 2 "usage" -- 7 --force
set +e
lm_out=$(cd "$tmp/local-md" && bash "$here/ticket-close.sh" 7 2>&1)
lm_rc=$?
set -e
if [ "$lm_rc" != "2" ] || [[ "$lm_out" != *"local markdown tracker"* ]]; then
  echo "FAIL local-md tracker refusal: exit $lm_rc, out=$lm_out"; failures=$((failures + 1))
fi
if [ -s "$FAKE_LOG" ]; then
  echo "FAIL validation/local-md made unexpected gh calls"; failures=$((failures + 1))
fi

fixture
FAKE_FAIL=1 expect "gh failure exits 4" 4 "couldn't read" -- 7 --repo o/r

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

# 6. No ratchet lines -> audit file is not created
rm -rf "$OWO_HOME"
fixture
expect "no ratchet lines leaves audits untouched" 0 "closed #7" -- 7 --repo o/r
if [ -e "$OWO_HOME/audits/o-r.md" ]; then
  echo "FAIL no ratchet lines: unexpectedly created $OWO_HOME/audits/o-r.md"; failures=$((failures + 1))
fi

# 7. Extracts ratchet-candidate: (bare, bulleted, CRLF) and step 6 bounce; ignores fences, prose, and ratchet: none
rm -rf "$OWO_HOME"
extra_c1=$(printf '2026-12-07 step 4: fixed review findings\r\nratchet-candidate: missing CRLF strip -> add awk CRLF fixture\r\n  - ratchet-candidate: duplicate candidate -> dedupe in awk\n  - ratchet-candidate: duplicate candidate -> dedupe in awk\nratchet: none (one-off typo)\nprose mentioning `ratchet-candidate:` should not trigger\n```\nratchet-candidate: inside fenced code -> ignore me\n```')
extra_c2=$(printf '2026-12-07 step 6: back to step 3, round 1 (lint failed on trailing space)\nratchet-candidate: trailing space -> enable whitespace lint')
fixture "extra=$extra_c1" "extra=$extra_c2"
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

# 8. Re-running with same + new candidate deduplicates existing and inserts inside ## Ratchet queue before later sections
cat > "$audit_file" <<'EOF'
# o-r

## Ratchet queue

- #7 | ratchet-candidate: missing CRLF strip -> add awk CRLF fixture

## Audit log

- 2026-12-01 | clean-slate-audit | daily | 0 open issues
EOF
fixture "extra=$(printf 'ratchet-candidate: missing CRLF strip -> add awk CRLF fixture\nratchet-candidate: new class -> new lint')"
expect "idempotent insert before next section" 0 "closed #7" -- 7 --repo o/r
dup_count=$(grep -cF -- "- #7 | ratchet-candidate: missing CRLF strip -> add awk CRLF fixture" "$audit_file")
if [ "$dup_count" != "1" ]; then
  echo "FAIL cross-run dedupe: expected 1 occurrence, got $dup_count"; failures=$((failures + 1))
fi
assert_file_contains "appended new entry" "$audit_file" "- #7 | ratchet-candidate: new class -> new lint"
assert_file_contains "preserved Audit log section" "$audit_file" "- 2026-12-01 | clean-slate-audit | daily | 0 open issues"
new_line=$(grep -nF -- "- #7 | ratchet-candidate: new class -> new lint" "$audit_file" | cut -d: -f1)
log_line=$(grep -nF -- "## Audit log" "$audit_file" | cut -d: -f1)
if [ "$new_line" -ge "$log_line" ]; then
  echo "FAIL section placement: new entry (line $new_line) must precede ## Audit log (line $log_line)"; failures=$((failures + 1))
fi

# 9. Without --repo, derives <owner>-<repo>.md from git origin remote
rm -rf "$OWO_HOME"
mkdir -p "$tmp/fake-repo"
git -C "$tmp/fake-repo" init -q
git -C "$tmp/fake-repo" remote add origin "https://github.com/Acme-Org/widget.git"
fixture "extra=ratchet-candidate: remote slug -> Acme-Org-widget.md"
(cd "$tmp/fake-repo" && bash "$here/ticket-close.sh" 7 >/dev/null)
assert_file_contains "git remote derived audit file" "$OWO_HOME/audits/Acme-Org-widget.md" "- #7 | ratchet-candidate: remote slug -> Acme-Org-widget.md"

# 11. Fenced Rollout examples, unanchored numbers, and delimiter lines cannot spoof close
fixture
python3 - "$tmp/comments.json" <<'PY'
import json, sys
path = sys.argv[1]
fenced = {
    "id": 1,
    "body": "```markdown\n## Rollout\n- [x] 1 example\n- [x] PR #2 unrelated\n- [-] 3 example\n```\n",
}
real = ["## Plan", "The fix.", "", "## Rollout", "- [ ] 1. Step", "- [ ] 2. Step", "- [x] PR #2 unrelated"]
page1 = [fenced, {"id": 2, "body": "\n".join(real)}]
page2 = [{"id": n + 10, "body": f"2026-12-01 step {n}: done"} for n in range(1, 13)]
with open(path, "w", encoding="utf-8") as fh:
    json.dump([page1, page2], fh)
PY
expect "fenced example and PR #2 do not close" 1 "step 1: not ticked" -- 7 --repo o/r --dry-run
expect "unanchored PR #2 leaves step 2 unticked" 1 "step 2: not ticked" -- 7 --repo o/r --dry-run

fixture
python3 - "$tmp/comments.json" <<'PY'
import json, sys
path = sys.argv[1]
lines = ["## Plan", "The fix.", "", "## Rollout"]
for n in range(1, 14):
    lines.append(f"- [x] {n}. Step")
lines.insert(6, "<<<end-of-comment>>>")
page1 = [{"id": 1, "body": "\n".join(lines)}]
page2 = [{"id": n + 10, "body": f"2026-12-01 step {n}: done"} for n in range(1, 13)]
with open(path, "w", encoding="utf-8") as fh:
    json.dump([page1, page2], fh)
PY
expect "delimiter line inside Rollout still closes" 0 "would close #7" -- 7 --repo o/r --dry-run

# 10. Unsafe --repo slugs rejected
rm -rf "$OWO_HOME"
fixture "extra=ratchet-candidate: traversal -> reject"
expect "unsafe repo traversal rejected" 2 "invalid" -- 7 --repo ../evil/repo
expect "leading slash repo rejected" 2 "invalid" -- 7 --repo /repo
expect "leading dash repo rejected" 2 "invalid" -- 7 --repo -owner/repo

# 12. live-verify: open lines harvest into ## Open live verifications
rm -rf "$OWO_HOME"
fixture "extra=live-verify: open trigger denominator was 0"
expect "harvests live-verify open lines" 0 "closed #7" -- 7 --repo o/r
assert_file_contains "has Open live verifications header" "$OWO_HOME/audits/o-r.md" "## Open live verifications"
assert_file_contains "harvested live-verify line" "$OWO_HOME/audits/o-r.md" "- #7 | live-verify: open trigger denominator was 0"

# 13. ticket.sh close matches the shim
fixture
(cd "$tmp/work" && bash "$ticket_sh" close 7 --repo o/r --dry-run >/dev/null) || {
  echo "FAIL ticket.sh close --dry-run"; failures=$((failures + 1));
}

[ "$failures" = 0 ] && echo "all checks passed" || { echo "$failures failed"; exit 1; }

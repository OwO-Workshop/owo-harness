#!/usr/bin/env bash
# Hermetic tests for tools/ticket/ticket.sh (Mechanism A: Git Ref CAS + GitHub
# pre-flight/projection) against a real local bare git origin + fake `gh` stub.
# Run: bash tools/ticket/test.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/work" "$tmp/bare" "$tmp/non-git" "$tmp/local-md/docs/agents" "$tmp/owo"
git init --bare -q "$tmp/bare/origin.git"
git -C "$tmp/work" init -q
git -C "$tmp/work" config user.name "test"
git -C "$tmp/work" config user.email "test@localhost"
git -C "$tmp/work" remote add origin "$tmp/bare/origin.git"
printf 'init\n' > "$tmp/work/README.md"
git -C "$tmp/work" add README.md
git -C "$tmp/work" commit -q -m "initial"
git -C "$tmp/work" branch -M main
git -C "$tmp/work" push -q -u origin main

cat > "$tmp/local-md/docs/agents/issue-tracker.md" <<'EOF'
# Issue tracker
This repo uses a local markdown tracker under `.scratch/issues/`.
EOF

cat > "$tmp/owo/machine.env" <<'EOF'
BRANCH_HANDLE=ck
EOF

cat > "$tmp/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_LOG"
[ -z "${FAKE_FAIL:-}" ] || exit 1

case "$*" in
  *"issue edit"*)
    [ -z "${FAKE_FAIL_EDIT:-}" ] || { echo "mock edit failed" >&2; exit 1; }
    exit 0
    ;;
  *"issue comment"*)
    [ -z "${FAKE_FAIL_COMMENT:-}" ] || { echo "mock comment failed" >&2; exit 1; }
    exit 0
    ;;
  *"issue create"*)
    printf 'https://github.com/o/r/issues/78\n'
    exit 0
    ;;
  *"label create"*)
    exit 0
    ;;
  *"--json labels"*)
    cat "$FIXTURE/labels.txt"
    exit 0
    ;;
  *"api --paginate --slurp repos/"*"/issues/"*"/comments"*)
    cat "$FIXTURE/comments.json"
    exit 0
    ;;
  *"api -X PATCH repos/"*"/issues/comments/"*)
    cat > "$FIXTURE/patched_body.txt"
    printf '{"id": 9001}\n'
    exit 0
    ;;
  *"api repos/"*"/issues/"*"--jq .id"*)
    cat "$FIXTURE/blocker_id.txt"
    exit 0
    ;;
  *"api -X POST repos/"*"/dependencies/blocked_by"*)
    printf '{"ok": true}\n'
    exit 0
    ;;
  "api user")
    printf '{"login":"%s"}\n' "${GH_LOGIN:-me}"
    exit 0
    ;;
  *"pulls?state=open"*)
    cat "$FIXTURE/pulls.json"
    exit 0
    ;;
  *"pulls?state=closed"*)
    if [ -f "$FIXTURE/closed_pulls.json" ]; then
      cat "$FIXTURE/closed_pulls.json"
    else
      printf '[[]]\n'
    fi
    exit 0
    ;;
  *"issues?state=closed&labels=ready-for-human&per_page=100"*"--paginate --slurp"*)
    [ -z "${FAIL_REVIEW_OWED:-}" ] || { echo "mock review-owed failed" >&2; exit 1; }
    if [ -n "${EMPTY_REVIEW_OWED:-}" ]; then
      printf '[]\n'
    elif [ -n "${ZERO_REVIEW_OWED:-}" ]; then
      printf '[[]]\n'
    elif [ -f "$FIXTURE/review_owed.json" ]; then
      cat "$FIXTURE/review_owed.json"
    else
      printf '[[]]\n'
    fi
    exit 0
    ;;
  *"issues?state=open"*)
    if [ -n "${EMPTY_RESPONSE:-}" ]; then
      printf '[]\n'
    else
      cat "$FIXTURE/open_issues.json"
    fi
    exit 0
    ;;
  "api repos/"*"/issues/"*)
    python3 - "$*" <<'PY'
import json, os, sys
arg = sys.argv[1]
num = int(arg.rsplit("/", 1)[1].split()[0])
state = os.getenv("ISSUE_STATE", "open")
owners = [u for u in os.getenv("ISSUE_OWNERS", "me").split() if u]
labels = [l for l in os.getenv("ISSUE_LABELS", "runbook:02-workspace ready-for-agent").split() if l]
author = os.getenv("ISSUE_AUTHOR", "me")
row = {
    "number": num,
    "state": state,
    "title": f"Issue {num}",
    "html_url": f"https://github.com/o/r/issues/{num}",
    "user": {"login": author},
    "assignees": [{"login": u} for u in owners],
    "labels": [{"name": l} for l in labels],
}
if os.getenv("ISSUE_IS_PR"):
    row["pull_request"] = {}
print(json.dumps(row))
PY
    exit 0
    ;;
esac
echo "unexpected gh args: $*" >&2
exit 1
EOF
chmod +x "$tmp/bin/gh"

export PATH="$tmp/bin:$PATH"
export FIXTURE="$tmp/fixture"
export FAKE_LOG="$tmp/gh.log"
export OWO_HOME="$tmp/owo"
export OWO_CLAIM_REMOTE="$tmp/bare/origin.git"
unset OWO_ACTOR OWO_ACTOR_TYPE OWO_CLAIM_TTL OWO_HANDLE || true

mkdir -p "$FIXTURE"
failures=0

reset_fixture() {
  : > "$FAKE_LOG"
  rm -f "$FIXTURE/patched_body.txt"
  printf 'runbook:02-workspace\nready-for-agent\nenhancement\n' > "$FIXTURE/labels.txt"
  printf '424242\n' > "$FIXTURE/blocker_id.txt"
  printf '[[]]\n' > "$FIXTURE/pulls.json"
  printf '[[]]\n' > "$FIXTURE/closed_pulls.json"
  cat > "$FIXTURE/open_issues.json" <<'JSON'
[
  [
    {
      "number": 78,
      "state": "open",
      "title": "Claim test issue",
      "html_url": "https://github.com/o/r/issues/78",
      "user": {"login": "me"},
      "assignees": [{"login": "me"}],
      "labels": [{"name": "runbook:02-workspace"}]
    },
    {
      "number": 80,
      "state": "open",
      "title": "Other author issue",
      "html_url": "https://github.com/o/r/issues/80",
      "user": {"login": "other"},
      "assignees": [],
      "labels": []
    }
  ],
  [
    {
      "number": 81,
      "state": "open",
      "title": "My PR",
      "html_url": "https://github.com/o/r/pull/81",
      "user": {"login": "me"},
      "assignees": [],
      "labels": [],
      "pull_request": {}
    }
  ]
]
JSON
  cat > "$FIXTURE/review_owed.json" <<'JSON'
[
  [
    {
      "number": 90,
      "state": "closed",
      "title": "My closed review-owed issue",
      "html_url": "https://github.com/o/r/issues/90",
      "user": {"login": "me"},
      "assignees": [{"login": "me"}],
      "labels": [{"name": "ready-for-human"}],
      "closed_at": "2026-12-05T12:00:00Z"
    }
  ],
  [
    {
      "number": 91,
      "state": "closed",
      "title": "Other author closed review-owed issue",
      "html_url": "https://github.com/o/r/issues/91",
      "user": {"login": "other"},
      "assignees": [],
      "labels": [{"name": "ready-for-human"}],
      "closed_at": "2026-12-06T12:00:00Z"
    },
    {
      "number": 92,
      "state": "closed",
      "title": "Closed PR labeled ready-for-human",
      "html_url": "https://github.com/o/r/pull/92",
      "user": {"login": "me"},
      "assignees": [],
      "labels": [{"name": "ready-for-human"}],
      "closed_at": "2026-12-06T13:00:00Z",
      "pull_request": {}
    }
  ]
]
JSON
  cat > "$FIXTURE/comments.json" <<'JSON'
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
  # Clear any claim refs from bare origin
  local ref
  while IFS= read -r ref; do
    [ -z "$ref" ] && continue
    git -C "$tmp/bare/origin.git" update-ref -d "$ref"
  done < <(git -C "$tmp/bare/origin.git" for-each-ref --format='%(refname)' refs/owo/claims)
}

seed_claim_ref() {
  # seed_claim_ref <issue> <json_payload>
  local issue=$1 json_body=$2 tree oid
  tree=$(git -C "$tmp/bare/origin.git" hash-object -t tree -w /dev/null)
  oid=$(GIT_AUTHOR_NAME=owo-ticket GIT_AUTHOR_EMAIL=owo-ticket@localhost \
        GIT_COMMITTER_NAME=owo-ticket GIT_COMMITTER_EMAIL=owo-ticket@localhost \
        git -C "$tmp/bare/origin.git" commit-tree "$tree" -m "$json_body")
  git -C "$tmp/bare/origin.git" update-ref "refs/owo/claims/$issue" "$oid"
  printf '%s\n' "$oid"
}

get_claim_oid() {
  git -C "$tmp/bare/origin.git" rev-parse --verify -q "refs/owo/claims/$1" || true
}

get_claim_json() {
  git -C "$tmp/bare/origin.git" log -1 --format=%B "refs/owo/claims/$1" 2>/dev/null || true
}

expect_in() { # <dir> <name> <want_exit> <want_text> -- <args...>
  local dir=$1 name=$2 want=$3 text=$4 got out
  shift 5
  set +e
  out=$(cd "$dir" && bash "$here/ticket.sh" "$@" 2>&1)
  got=$?
  set -e
  if [ "$got" != "$want" ] || { [ -n "$text" ] && [[ "$out" != *"$text"* ]]; }; then
    echo "FAIL $name: exit $got (want $want), output: $out"
    failures=$((failures + 1))
  fi
}

expect() { expect_in "$tmp/work" "$@"; }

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

assert_eq() {
  local name=$1 got=$2 want=$3
  if [ "$got" != "$want" ]; then
    echo "FAIL $name: got '$got' (want '$want')"
    failures=$((failures + 1))
  fi
}

# 1. Concurrent CAS race: 8 parallel claimers -> strictly 1 winner (exit 0), 7 losers (exit 3)
reset_fixture
race_out=$(python3 - "$here/ticket.sh" "$tmp/work" <<'PY'
import concurrent.futures, json, os, subprocess, sys

script, cwd = sys.argv[1], sys.argv[2]

def racer(i):
    env = {**os.environ, "OWO_ACTOR": f"ck@host/race000{i}"}
    proc = subprocess.run(
        ["bash", script, "claim", "78", "--repo", "o/r"],
        cwd=cwd, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE
    )
    return (i, proc.returncode, proc.stdout.strip(), proc.stderr.strip())

with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
    results = list(pool.map(racer, range(8)))

codes = sorted(r[1] for r in results)
assert codes == [0] + [3] * 7, f"expected 1 winner (0) and 7 conflicts (3), got {results}"
winner = [r for r in results if r[1] == 0][0]
print(f"ck@host/race000{winner[0]}")
PY
) || { echo "FAIL concurrent CAS race"; failures=$((failures + 1)); }
claim_payload=$(get_claim_json 78)
python3 - "$claim_payload" "$race_out" <<'PY' || { echo "FAIL claim JSON schema"; failures=$((failures + 1)); }
import json, sys
data = json.loads(sys.argv[1])
winner = sys.argv[2].strip()
expected_keys = {"v", "issue", "actor", "actor_type", "driver", "lease_epoch", "branch", "claimed_at", "expires_at", "gh_user"}
assert set(data.keys()) == expected_keys, data.keys()
assert data["v"] == 1
assert data["issue"] == 78
assert data["actor"] == winner
assert data["actor_type"] == "agent"
assert data["driver"] is None
assert data["lease_epoch"] == 1
assert data["branch"] == "main"
assert data["claimed_at"].endswith("Z")
assert data["expires_at"].endswith("Z")
assert data["gh_user"] == "me"
PY
assert_log_lacks "normal claim posts no audit comment" "issue comment"

# 2. Actor auto-resolution (zero boilerplate, uses BRANCH_HANDLE from machine.env, ADR-0002 safe)
reset_fixture
OWO_SESSION_ID="sess-auto-1" expect "auto-resolved actor claims without OWO_ACTOR" 0 "actor=ck@" -- claim 78 --repo o/r
OWO_SESSION_ID="sess-auto-1" expect "same session auto-verifies" 0 "verify OK #78" -- verify 78 --repo o/r
OWO_SESSION_ID="sess-auto-2" expect "different session is foreign conflict" 3 "actively claimed" -- claim 78 --repo o/r
expect "rejects path-like --actor" 2 "forbidden path" -- claim 78 --actor "/users/alice/dev" --repo o/r
expect "rejects traversal --actor" 2 "forbidden path" -- claim 78 --actor "../bad" --repo o/r

# 3. Human infinite TTL + --human rejected when OWO_ACTOR_TYPE=agent
reset_fixture
OWO_ACTOR_TYPE=agent expect "rejects --human when OWO_ACTOR_TYPE=agent" 2 "--human is forbidden" -- claim 78 --human --repo o/r
if [ -s "$FAKE_LOG" ]; then
  echo "FAIL --human rejection made unexpected gh calls"; failures=$((failures + 1))
fi
expect "rejects --human with --ttl" 2 "--ttl cannot be used with --human" -- claim 78 --human --ttl 30 --repo o/r
expect "human claim succeeds with indefinite TTL" 0 "type=human epoch=1 expires=indefinite" -- claim 78 --human --actor "alice@mbp/hum00001" --repo o/r
python3 - "$(get_claim_json 78)" <<'PY' || { echo "FAIL human claim JSON"; failures=$((failures + 1)); }
import json, sys
d = json.loads(sys.argv[1])
assert d["actor_type"] == "human" and d["expires_at"] is None, d
PY
OWO_ACTOR="bot@host/ag000001" expect "agent cannot steal human claim" 3 "actively claimed" -- claim 78 --repo o/r

# 4. Expired agent lease reclaim + old owner fenced with exit 5
reset_fixture
seed_claim_ref 78 '{"v":1,"issue":78,"actor":"stale@host/old00001","actor_type":"agent","driver":null,"lease_epoch":1,"branch":"ck/78-old","claimed_at":"2020-01-01T00:00:00Z","expires_at":"2020-01-01T01:00:00Z","gh_user":"me"}' >/dev/null
expect "who reports expired lease" 0 "status=expired" -- who 78 --repo o/r
OWO_ACTOR="stale@host/old00001" expect "expired owner fails step with exit 5" 5 "expired" -- step 78 3 --repo o/r
OWO_ACTOR="fresh@host/new00002" expect "new agent reclaims expired lease" 0 "epoch=2" -- claim 78 --repo o/r
OWO_ACTOR="stale@host/old00001" expect "old owner fenced on step (exit 5)" 5 "claim lost" -- step 78 3 --repo o/r
OWO_ACTOR="stale@host/old00001" expect "old owner fenced on tick (exit 5)" 5 "claim lost" -- tick 78 2 --repo o/r
OWO_ACTOR="stale@host/old00001" expect "old owner fenced on renew (exit 5)" 5 "claim lost" -- renew 78 --repo o/r
OWO_ACTOR="stale@host/old00001" expect "old owner fenced on release (exit 5)" 5 "claim lost" -- release 78 --repo o/r

# 5. --force --reason takeover and forced release post 1 GitHub audit comment
reset_fixture
OWO_ACTOR="bot-a@host/00000001" expect "bot-a claims #78" 0 "claimed #78" -- claim 78 --repo o/r
expect "--force without --reason rejected" 2 "--reason" -- claim 78 --force --actor "bot-b@host/00000002" --repo o/r
expect "--reason without --force rejected" 2 "--reason requires --force" -- claim 78 --reason "why" --actor "bot-b@host/00000002" --repo o/r
: > "$FAKE_LOG"
OWO_ACTOR="bot-b@host/00000002" expect "--force --reason takeover succeeds" 0 "epoch=2" -- claim 78 --force --reason "worker hung" --repo o/r
assert_log_contains "force takeover posts audit comment" "**Force claim takeover** on #78"
assert_log_contains "force takeover includes reason" "worker hung"
OWO_ACTOR="bot-a@host/00000001" expect "displaced owner fenced with exit 5" 5 "claim lost" -- step 78 4 --repo o/r
: > "$FAKE_LOG"
OWO_ACTOR="admin@host/00000003" expect "forced release succeeds" 0 "released #78" -- release 78 --force --reason "manual reset" --repo o/r
assert_log_contains "forced release posts audit comment" "**Force claim release** on #78"
assert_eq "forced release deletes ref" "$(get_claim_oid 78)" ""

# 6. Driver handoff increments lease_epoch, fences old subagent (exit 5), posts no GH comment
reset_fixture
OWO_ACTOR="wrk-a@host/00000001" expect "worker claims under driver" 0 "claimed #78" -- claim 78 --driver "drv@host/00000001" --repo o/r
: > "$FAKE_LOG"
oid_managed=$(get_claim_oid 78)
expect "unauthorized driver rejected on handoff" 3 "managed by driver" -- handoff 78 --driver "rogue@host/99999999" --to "rogue@host/99999999" --reason "hijack" --repo o/r
assert_eq "rejected wrong-driver handoff leaves ref unchanged" "$(get_claim_oid 78)" "$oid_managed"
expect "driver handoff succeeds" 0 "handed off #78 from=wrk-a@host/00000001 to=drv@host/00000001 driver=drv@host/00000001 epoch=2" -- handoff 78 --driver "drv@host/00000001" --to "drv@host/00000001" --reason "merge train" --repo o/r
assert_log_lacks "handoff posts no GH comment" "issue comment"
OWO_ACTOR="wrk-a@host/00000001" expect "old subagent fenced on step after handoff" 5 "claim lost" -- step 78 5 --repo o/r
OWO_ACTOR="wrk-a@host/00000001" expect "old subagent fenced on tick after handoff" 5 "claim lost" -- tick 78 2 --repo o/r
OWO_ACTOR="wrk-a@host/00000001" expect "old subagent fenced on renew after handoff" 5 "claim lost" -- renew 78 --repo o/r
OWO_ACTOR="wrk-a@host/00000001" expect "old subagent fenced on release after handoff" 5 "claim lost" -- release 78 --repo o/r
OWO_ACTOR="drv@host/00000001" expect "driver verifies ownership after handoff" 0 "verify OK #78" -- verify 78 --repo o/r

# 6b. Driverless handoff hijack rejected (distinct wording), owner --actor / --driver allowed, expired (5), closed/PR (2)
reset_fixture
OWO_ACTOR="wrk-a@host/00000001" expect "driverless claim succeeds" 0 "claimed #78" -- claim 78 --repo o/r
oid_driverless=$(get_claim_oid 78)
expect "rogue driverless handoff rejected with driverless wording (exit 3)" 3 "no recorded driver" -- handoff 78 --driver "rogue@host/99999999" --to "rogue@host/99999999" --reason "hijack" --repo o/r
assert_eq "rejected driverless handoff leaves ref unchanged" "$(get_claim_oid 78)" "$oid_driverless"
OWO_ACTOR="wrk-a@host/00000001" expect "legit owner still verifies after rejected rogue handoff" 0 "verify OK #78" -- verify 78 --repo o/r
expect "owner hands off driverless claim via --actor" 0 "handed off #78 from=wrk-a@host/00000001 to=drv@host/00000001 driver=drv@host/00000001 epoch=2" -- handoff 78 --driver "drv@host/00000001" --to "drv@host/00000001" --actor "wrk-a@host/00000001" --reason "delegate" --repo o/r
OWO_ACTOR="wrk-a@host/00000001" expect "old owner fenced after --actor handoff" 5 "claim lost" -- verify 78 --repo o/r

reset_fixture
OWO_ACTOR="wrk-a@host/00000001" expect "driverless claim for self-driver handoff" 0 "claimed #78" -- claim 78 --repo o/r
expect "owner hands off driverless claim via --driver <owner>" 0 "handed off #78 from=wrk-a@host/00000001 to=wrk-b@host/00000002 driver=wrk-a@host/00000001 epoch=2" -- handoff 78 --driver "wrk-a@host/00000001" --to "wrk-b@host/00000002" --reason "subagent" --repo o/r

reset_fixture
oid_exp=$(seed_claim_ref 78 '{"v":1,"issue":78,"actor":"wrk-a@host/00000001","actor_type":"agent","driver":"drv@host/00000001","lease_epoch":1,"branch":"main","claimed_at":"2020-01-01T00:00:00Z","expires_at":"2020-01-01T01:00:00Z","gh_user":"me"}')
expect "handoff rejects expired claim (exit 5)" 5 "expired" -- handoff 78 --driver "drv@host/00000001" --to "drv@host/00000001" --reason "late handoff" --repo o/r
assert_eq "expired handoff leaves ref unchanged" "$(get_claim_oid 78)" "$oid_exp"

oid_null_exp=$(seed_claim_ref 78 '{"v":1,"issue":78,"actor":"wrk-a@host/00000001","actor_type":"agent","driver":"drv@host/00000001","lease_epoch":1,"branch":"main","claimed_at":"2026-01-01T00:00:00Z","expires_at":null,"gh_user":"me"}')
expect "handoff fails closed on agent claim with null expires_at (exit 5)" 5 "expired" -- handoff 78 --driver "drv@host/00000001" --to "drv@host/00000001" --reason "null exp" --repo o/r
assert_eq "null expires_at handoff leaves ref unchanged" "$(get_claim_oid 78)" "$oid_null_exp"

reset_fixture
expect "human claim rejects handoff (exit 3)" 0 "type=human" -- claim 78 --human --actor "alice@mbp/hum00001" --repo o/r
expect "handoff refuses human-owned claim (exit 3)" 3 "claimed by a human" -- handoff 78 --driver "alice@mbp/hum00001" --to "wrk-b@host/00000002" --actor "alice@mbp/hum00001" --reason "delegate" --repo o/r

reset_fixture
OWO_ACTOR="wrk-a@host/00000001" expect "claim before close/PR handoff tests" 0 "claimed #78" -- claim 78 --driver "drv@host/00000001" --repo o/r
oid_open=$(get_claim_oid 78)
ISSUE_STATE=closed expect "handoff rejects closed issue (exit 2)" 2 "is closed" -- handoff 78 --driver "drv@host/00000001" --to "drv@host/00000001" --reason "after close" --repo o/r
assert_eq "closed-issue handoff leaves ref unchanged" "$(get_claim_oid 78)" "$oid_open"
ISSUE_IS_PR=1 expect "handoff rejects pull request (exit 2)" 2 "pull request" -- handoff 78 --driver "drv@host/00000001" --to "drv@host/00000001" --reason "pr target" --repo o/r
assert_eq "PR handoff leaves ref unchanged" "$(get_claim_oid 78)" "$oid_open"

# 7. step/tick: unclaimed/foreign exit 3, owner auto-renews lease via CAS, GitHub reassignment exit 5
reset_fixture
OWO_ACTOR="bot-a@host/00000001" expect "step on unclaimed ticket exits 3" 3 "unclaimed" -- step 78 4 --repo o/r
OWO_ACTOR="bot-a@host/00000001" expect "tick on unclaimed ticket exits 3" 3 "unclaimed" -- tick 78 2 --repo o/r
OWO_ACTOR="bot-a@host/00000001" expect "bot-a claims #78" 0 "claimed #78" -- claim 78 --ttl 15 --repo o/r
OWO_ACTOR="bot-b@host/00000002" expect "foreign step exits 3" 3 "claimed by bot-a" -- step 78 4 --repo o/r
OWO_ACTOR="bot-a@host/00000001" ISSUE_OWNERS=other expect "step refuses reassigned ticket (exit 5)" 5 "reassigned" -- step 78 4 --repo o/r
assert_log_lacks "reassigned ticket untouched" "issue edit"

oid_before=$(get_claim_oid 78)
exp_before=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["expires_at"])' "$(get_claim_json 78)")
: > "$FAKE_LOG"
OWO_ACTOR="bot-a@host/00000001" expect "step swaps runbook label and auto-renews" 0 "#78 -> runbook:04-reviews" -- step 78 4 --ttl 120 --repo o/r
assert_log_contains "step removes old runbook label" "--remove-label runbook:02-workspace"
assert_log_contains "step adds target label" "--add-label runbook:04-reviews"
assert_log_lacks "step preserves non-runbook labels" "--remove-label enhancement"
oid_after_step=$(get_claim_oid 78)
exp_after_step=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["expires_at"])' "$(get_claim_json 78)")
if [ "$oid_before" = "$oid_after_step" ] || [ "$exp_before" = "$exp_after_step" ]; then
  echo "FAIL step did not auto-renew lease (before=$exp_before after=$exp_after_step)"; failures=$((failures + 1))
fi

: > "$FAKE_LOG"
OWO_ACTOR="bot-a@host/00000001" expect "step no-op when already at target" 0 "already at runbook:02-workspace" -- step 78 2 --repo o/r
assert_log_lacks "step no-op skips edit" "issue edit"

: > "$FAKE_LOG"
OWO_ACTOR="bot-a@host/00000001" expect "tick marks step 2 done and auto-renews" 0 "ticked #78 step 2" -- tick 78 2 --ttl 240 --repo o/r
assert_log_contains "tick patches comment 9001" "api -X PATCH repos/o/r/issues/comments/9001 -F body=@-"
assert_file_contains "tick checked step 2" "$FIXTURE/patched_body.txt" "- [x] 2. Workspace"
assert_file_contains "tick kept step 3 unchecked" "$FIXTURE/patched_body.txt" "- [ ] 3. Implement"
assert_file_contains "tick kept step 12 unchecked" "$FIXTURE/patched_body.txt" "- [ ] 12. Comment cleanup"
oid_after_tick=$(get_claim_oid 78)
if [ "$oid_after_step" = "$oid_after_tick" ]; then
  echo "FAIL tick did not auto-renew lease"; failures=$((failures + 1))
fi

: > "$FAKE_LOG"
OWO_ACTOR="bot-a@host/00000001" expect "tick --na --log --next" 0 "ticked #78 step 12 (n/a)" -- tick 78 12 --na "CI ratchet" --log "enforced in primary PR" --next 13 --repo o/r
assert_file_contains "tick --na marks [-]" "$FIXTURE/patched_body.txt" "- [-] 12. Comment cleanup (n/a: CI ratchet)"
assert_log_contains "tick --log posts dated step comment" "step 12: enforced in primary PR"
assert_log_contains "tick --next advances label" "--add-label runbook:13-human-review"

# CRLF + step 1 vs 12 + fences + --na overwrite/un-tick + missing Rollout (exit 1) + malformed JSON (exit 4)
cat > "$FIXTURE/comments.json" <<'JSON'
[
  {"id": 9000, "body": "Example:\n```\n## Rollout\n- [ ] 2. Fake\n```\n"},
  {"id": 9001, "body": "## Plan\r\nFix.\r\n\r\n## Rollout (Standard)\r\n- [ ] 1. Plan\r\n- [-] 2. Workspace (n/a: old reason)\r\n- [ ] 12. Cleanup\r\n"}
]
JSON
OWO_ACTOR="bot-a@host/00000001" expect "tick ignores fence and updates --na" 0 "ticked #78 step 2 (n/a)" -- tick 78 2 --na "new reason" --repo o/r
assert_file_contains "tick replaced old n/a reason" "$FIXTURE/patched_body.txt" "- [-] 2. Workspace (n/a: new reason)"
OWO_ACTOR="bot-a@host/00000001" expect "tick strips stale n/a on normal tick" 0 "ticked #78 step 2" -- tick 78 2 --repo o/r
assert_file_contains "tick marked [x] without n/a" "$FIXTURE/patched_body.txt" "- [x] 2. Workspace"
OWO_ACTOR="bot-a@host/00000001" expect "tick step 1 leaves 12 untouched" 0 "ticked #78 step 1" -- tick 78 1 --repo o/r
assert_file_contains "tick checked step 1" "$FIXTURE/patched_body.txt" "- [x] 1. Plan"
assert_file_contains "tick left step 12 alone" "$FIXTURE/patched_body.txt" "- [ ] 12. Cleanup"

printf '[{"id": 9001, "body": "no checklist here"}]\n' > "$FIXTURE/comments.json"
OWO_ACTOR="bot-a@host/00000001" expect "tick fails without Rollout (exit 1)" 1 "no ## Rollout" -- tick 78 2 --repo o/r
printf '{"error": "bad"}\n' > "$FIXTURE/comments.json"
OWO_ACTOR="bot-a@host/00000001" expect "tick rejects non-list comments JSON (exit 4)" 4 "expected JSON list" -- tick 78 2 --repo o/r

# 8. block & needs-human (auto-releases claim ref + allows post-close unclaimed)
: > "$FAKE_LOG"
OWO_ACTOR="bot-a@host/00000001" expect "block links blocker id" 0 "linked #78 blocked_by #77 (id 424242)" -- block 78 77 --repo o/r
assert_log_contains "block posts dependency" "api -X POST repos/o/r/issues/78/dependencies/blocked_by -F issue_id=424242"

: > "$FAKE_LOG"
OWO_ACTOR="bot-a@host/00000001" expect "needs-human flags issue and auto-releases claim" 0 "flagged #78 needs-human" -- needs-human 78 "approve prod deploy" --repo o/r
assert_log_contains "needs-human swaps labels" "--remove-label ready-for-agent --add-label ready-for-human"
assert_log_contains "needs-human posts comment" "**Needs human:** approve prod deploy"
assert_eq "needs-human auto-released claim ref" "$(get_claim_oid 78)" ""
expect "who confirms #78 unclaimed (exit 1)" 1 "#78 unclaimed" -- who 78 --repo o/r

ISSUE_STATE=closed OWO_ACTOR="bot-a@host/00000001" expect "needs-human allowed on closed unclaimed issue" 0 "flagged #78 needs-human" -- needs-human 78 "review proof artifact" --repo o/r

# 9. Pre-flight guards: closed issue (2), ready-for-human (3), foreign assignee (3), open PR (3), unmerged remote branch (3), --adopt-existing (0)
reset_fixture
ISSUE_STATE=closed expect "claim refuses closed issue (exit 2)" 2 "is closed" -- claim 78 --actor "bot-a@host/00000001" --repo o/r
assert_eq "closed issue created no ref" "$(get_claim_oid 78)" ""

ISSUE_LABELS="ready-for-human" expect "agent claim refuses ready-for-human (exit 3)" 3 "ready-for-human" -- claim 78 --actor "bot-a@host/00000001" --repo o/r
assert_eq "ready-for-human created no ref" "$(get_claim_oid 78)" ""
ISSUE_LABELS="ready-for-human" expect "human claim allowed on ready-for-human" 0 "type=human" -- claim 78 --human --actor "alice@mbp/00000001" --repo o/r

reset_fixture
ISSUE_OWNERS="teammate" expect "claim refuses foreign GitHub assignee (exit 3)" 3 "assigned to another" -- claim 78 --actor "bot-a@host/00000001" --repo o/r
assert_eq "foreign assignee created no ref" "$(get_claim_oid 78)" ""

printf '[[{"number":99,"title":"WIP","body":"Refs #78","head":{"ref":"ck/78-wip"}}]]\n' > "$FIXTURE/pulls.json"
expect "claim refuses existing open PR (exit 3)" 3 "open PR(s)" -- claim 78 --actor "bot-a@host/00000001" --repo o/r
assert_eq "open PR created no ref" "$(get_claim_oid 78)" ""
expect "claim with --adopt-existing succeeds despite open PR" 0 "claimed #78" -- claim 78 --adopt-existing --actor "bot-a@host/00000001" --repo o/r

reset_fixture
git -C "$tmp/work" checkout -q -b ck/078-existing
printf 'wip\n' > "$tmp/work/wip.txt"
git -C "$tmp/work" add wip.txt
git -C "$tmp/work" commit -q -m "wip"
git -C "$tmp/work" push -q origin ck/078-existing
git -C "$tmp/work" checkout -q main
expect "claim refuses unmerged remote branch (exit 3)" 3 "unmerged remote branch" -- claim 78 --actor "bot-a@host/00000001" --repo o/r
assert_eq "unmerged branch created no ref" "$(get_claim_oid 78)" ""
expect "claim with --adopt-existing succeeds despite unmerged branch" 0 "claimed #78" -- claim 78 --adopt-existing --actor "bot-a@host/00000001" --repo o/r
git -C "$tmp/work" push -q origin :ck/078-existing
git -C "$tmp/work" branch -q -D ck/078-existing

# 10. Atomic rollback when post-CAS GitHub projection fails
reset_fixture
ISSUE_LABELS="" ISSUE_OWNERS="" FAKE_FAIL_EDIT=1 expect "post-CAS edit failure rolls back new ref (exit 4)" 4 "rolled back claim ref" -- claim 78 --actor "bot-a@host/00000001" --repo o/r
assert_eq "rollback deleted new claim ref" "$(get_claim_oid 78)" ""

prev_oid=$(seed_claim_ref 78 '{"v":1,"issue":78,"actor":"stale@host/old00001","actor_type":"agent","driver":null,"lease_epoch":1,"branch":"main","claimed_at":"2020-01-01T00:00:00Z","expires_at":"2020-01-01T01:00:00Z","gh_user":"me"}')
ISSUE_LABELS="" ISSUE_OWNERS="" FAKE_FAIL_EDIT=1 expect "post-CAS edit failure restores prior ref on reclaim (exit 4)" 4 "rolled back claim ref" -- claim 78 --actor "bot-b@host/00000002" --repo o/r
assert_eq "rollback restored prior oid" "$(get_claim_oid 78)" "$prev_oid"

# 11. Fail-closed exit 4 on GitHub API or Git transport error
reset_fixture
FAKE_FAIL=1 expect "gh failure exits 4" 4 "GitHub command failed" -- claim 78 --actor "bot-a@host/00000001" --repo o/r
OWO_CLAIM_REMOTE="/nonexistent/owo-missing-remote.git" expect "git transport failure exits 4" 4 "git" -- claim 78 --actor "bot-a@host/00000001" --repo o/r
EMPTY_RESPONSE=1 expect "empty survey pages exit 4" 4 "missing issue pages" -- survey --repo o/r

# 12. who --gc & read-only survey (1-RTT fetch, zero ref mutations, opt-in --include-review-owed)
reset_fixture
OWO_ACTOR="bot-a@host/00000001" expect "claim #78 for survey/who" 0 "claimed #78" -- claim 78 --repo o/r
closed_oid_99=$(seed_claim_ref 99 '{"v":1,"issue":99,"actor":"old@host/00000099","actor_type":"agent","driver":null,"lease_epoch":1,"branch":"main","claimed_at":"2026-12-01T00:00:00Z","expires_at":"2099-01-01T00:00:00Z","gh_user":"me"}')
: > "$FAKE_LOG"
survey_json=$(cd "$tmp/work" && OWO_ACTOR="other-viewer@host/00000009" bash "$here/ticket.sh" survey --repo o/r)
python3 - "$survey_json" <<'PY' || { echo "FAIL survey JSON check"; failures=$((failures + 1)); }
import json, sys
d = json.loads(sys.argv[1])
assert d["login"] == "me" and d["scope"] == "authored"
assert [i["number"] for i in d["issues"]] == [78]
assert [p["number"] for p in d["prs"]] == [81]
assert d["issues"][0]["blocked"] is True
assert d["issues"][0]["claim"]["actor"] == "bot-a@host/00000001"
assert d["issues"][0]["claim"]["expired"] is False
assert d["pruned_claims"] == [], d["pruned_claims"]
assert "review_owed" not in d, d
PY
assert_log_lacks "default survey issues zero closed-issue API calls" "state=closed"
assert_eq "survey leaves closed claim #99 intact" "$(get_claim_oid 99)" "$closed_oid_99"

survey_rev_json=$(cd "$tmp/work" && OWO_ACTOR="other-viewer@host/00000009" bash "$here/ticket.sh" survey --include-review-owed --repo o/r)
python3 - "$survey_rev_json" <<'PY' || { echo "FAIL survey --include-review-owed authored check"; failures=$((failures + 1)); }
import json, sys
d = json.loads(sys.argv[1])
assert d["pruned_claims"] == [], d["pruned_claims"]
assert [r["number"] for r in d["review_owed"]] == [90], d["review_owed"]
assert d["review_owed"][0]["author"] == "me"
assert d["review_owed"][0]["closed_at"] == "2026-12-05T12:00:00Z"
PY
assert_eq "survey --include-review-owed leaves closed claim #99 intact" "$(get_claim_oid 99)" "$closed_oid_99"

survey_rev_all_json=$(cd "$tmp/work" && OWO_ACTOR="other-viewer@host/00000009" bash "$here/ticket.sh" survey --include-others --include-review-owed --repo o/r)
python3 - "$survey_rev_all_json" <<'PY' || { echo "FAIL survey --include-others --include-review-owed check"; failures=$((failures + 1)); }
import json, sys
d = json.loads(sys.argv[1])
assert [r["number"] for r in d["review_owed"]] == [90, 91], d["review_owed"]
PY

survey_rev_zero_json=$(cd "$tmp/work" && ZERO_REVIEW_OWED=1 OWO_ACTOR="other-viewer@host/00000009" bash "$here/ticket.sh" survey --include-review-owed --repo o/r)
python3 - "$survey_rev_zero_json" <<'PY' || { echo "FAIL survey --include-review-owed queried empty check"; failures=$((failures + 1)); }
import json, sys
d = json.loads(sys.argv[1])
assert d["review_owed"] == [], d
PY

FAIL_REVIEW_OWED=1 expect "survey --include-review-owed fails closed on API error (exit 4)" 4 "GitHub command failed" -- survey --include-review-owed --repo o/r
EMPTY_REVIEW_OWED=1 expect "survey --include-review-owed fails closed on empty pages (exit 4)" 4 "missing closed ready-for-human" -- survey --include-review-owed --repo o/r

expect "who --gc prunes closed issue claim #99" 0 "pruned closed claims: #99" -- who --gc --repo o/r
assert_eq "who --gc deleted closed claim #99" "$(get_claim_oid 99)" ""

seed_claim_ref 98 '{"v":1,"issue":98,"actor":"old@host/00000098","actor_type":"agent","driver":null,"lease_epoch":1,"branch":"main","claimed_at":"2026-12-01T00:00:00Z","expires_at":"2099-01-01T00:00:00Z","gh_user":"me"}' >/dev/null
expect "who --gc prunes closed issue claim #98" 0 "pruned closed claims: #98" -- who --gc --repo o/r
assert_eq "who --gc deleted closed claim #98" "$(get_claim_oid 98)" ""

# 13. --repo works outside any git checkout via temp bare git-dir
reset_fixture
expect_in "$tmp/non-git" "claim works outside git checkout with --repo" 0 "claimed #78" -- claim 78 --actor "remote@host/00000001" --repo o/r
expect_in "$tmp/non-git" "who works outside git checkout with --repo" 0 "actor=remote@host/00000001" -- who 78 --repo o/r
expect_in "$tmp/non-git" "release works outside git checkout with --repo" 0 "released #78" -- release 78 --actor "remote@host/00000001" --repo o/r

# 14. ensure-labels + file
reset_fixture
expect "ensure-labels creates 15 labels" 0 "ensured 15 runbook/triage labels" -- ensure-labels --repo o/r
assert_log_contains "ensure-labels creates 01-plan" "label create runbook:01-plan -R o/r --force"
assert_log_contains "ensure-labels creates 13-human-review" "label create runbook:13-human-review -R o/r --force"
assert_log_contains "ensure-labels creates ready-for-human" "label create ready-for-human -R o/r --force"
expect "file creates and verifies issue" 0 "https://github.com/o/r/issues/78" -- file --title "one" --body "details" --repo o/r

# 15. Local markdown single-actor boundary guardrail & input validation (exit 2, ZERO gh calls, ZERO lockfiles)
reset_fixture
expect "rejects markdown file path on claim" 2 "local markdown" -- claim docs/tickets/001.md
expect "rejects .md id on step" 2 "local markdown" -- step 001.md 2
expect_in "$tmp/local-md" "local-md repo refuses claim (exit 2)" 2 "local markdown tracker" -- claim 78
expect_in "$tmp/local-md" "local-md repo refuses survey (exit 2)" 2 "local markdown tracker" -- survey
expect_in "$tmp/local-md" "local-md repo refuses who (exit 2)" 2 "local markdown tracker" -- who
expect_in "$tmp/local-md" "local-md repo refuses ensure-labels (exit 2)" 2 "local markdown tracker" -- ensure-labels
expect_in "$tmp/local-md" "local-md repo refuses step (exit 2)" 2 "local markdown tracker" -- step 78 2
expect "rejects missing subcommand" 2 "usage:" --
expect "rejects unknown subcommand" 2 "usage:" -- bogus 78
expect "rejects non-numeric issue" 2 "must be a positive integer" -- claim abc
expect "rejects zero issue" 2 "must be a positive integer" -- claim 0
expect "rejects leading-zero issue" 2 "must be a positive integer" -- claim 00
expect "rejects leading-zero blocker" 2 "must be a positive integer" -- block 78 078
expect "rejects out-of-range step 0" 2 "step must be 1..13" -- step 78 0
expect "rejects out-of-range step 14" 2 "step must be 1..13" -- step 78 14
expect "rejects out-of-range ttl 4" 2 "between 5 and 480" -- claim 78 --ttl 4
expect "rejects out-of-range ttl 481" 2 "between 5 and 480" -- claim 78 --ttl 481
expect "rejects self-block" 2 "cannot block itself" -- block 78 78
expect "rejects traversal --repo" 2 "invalid --repo" -- claim 78 --repo ../evil/repo
expect "rejects empty --na" 2 "non-empty" -- tick 78 2 --na ""
expect "rejects multiline --na" 2 "single-line" -- tick 78 2 --na $'line1\nline2'
expect "rejects empty needs-human message" 2 "non-empty" -- needs-human 78 ""
if [ -s "$FAKE_LOG" ]; then
  echo "FAIL validation/local-md made unexpected gh calls: $(cat "$FAKE_LOG")"
  failures=$((failures + 1))
fi
# Explicit --repo overrides local-md directory check to target GitHub explicitly
expect_in "$tmp/local-md" "explicit --repo overrides local-md check" 0 "claimed #78" -- claim 78 --actor "bot-a@host/00000001" --repo o/r

# 16. Structured --json output on claim, handoff, renew, verify, release (agent + human indefinite TTL)
reset_fixture
claim_json=$(cd "$tmp/work" && bash "$here/ticket.sh" claim 78 --actor "wrk-j@host/00000001" --driver "drv-j@host/00000001" --ttl 30 --json --repo o/r)
python3 - "$claim_json" <<'PY' || { echo "FAIL claim --json contract"; failures=$((failures + 1)); }
import json, sys
d = json.loads(sys.argv[1])
assert d["action"] == "claim" and d["status"] == "claimed", d
assert d["issue"] == 78 and d["actor"] == "wrk-j@host/00000001", d
assert d["actor_type"] == "agent" and d["driver"] == "drv-j@host/00000001", d
assert d["lease_epoch"] == 1 and isinstance(d["expires_at"], str) and d["expires_at"].endswith("Z"), d
assert d["branch"] == "main" and d["gh_user"] == "me", d
PY

verify_json=$(cd "$tmp/work" && bash "$here/ticket.sh" verify 78 --actor "wrk-j@host/00000001" --json --repo o/r)
python3 - "$verify_json" <<'PY' || { echo "FAIL verify --json contract"; failures=$((failures + 1)); }
import json, sys
d = json.loads(sys.argv[1])
assert d["action"] == "verify" and d["status"] == "ok", d
assert d["issue"] == 78 and d["actor"] == "wrk-j@host/00000001", d
assert d["actor_type"] == "agent" and d["driver"] == "drv-j@host/00000001", d
assert d["lease_epoch"] == 1 and isinstance(d["expires_at"], str) and d["expires_at"].endswith("Z"), d
assert d["branch"] == "main", d
PY

renew_json=$(cd "$tmp/work" && bash "$here/ticket.sh" renew 78 --actor "wrk-j@host/00000001" --ttl 90 --json --repo o/r)
python3 - "$renew_json" "$claim_json" <<'PY' || { echo "FAIL renew --json contract"; failures=$((failures + 1)); }
import json, sys
d = json.loads(sys.argv[1])
prev = json.loads(sys.argv[2])
assert d["action"] == "renew" and d["status"] == "renewed", d
assert d["issue"] == 78 and d["actor"] == "wrk-j@host/00000001", d
assert d["lease_epoch"] == 1 and isinstance(d["expires_at"], str) and d["expires_at"].endswith("Z"), d
assert d["expires_at"] != prev["expires_at"], (d["expires_at"], prev["expires_at"])
PY

handoff_json=$(cd "$tmp/work" && bash "$here/ticket.sh" handoff 78 --driver "drv-j@host/00000001" --to "drv-j@host/00000001" --reason "Mode 2 merge train" --ttl 60 --json --repo o/r)
python3 - "$handoff_json" <<'PY' || { echo "FAIL handoff --json contract"; failures=$((failures + 1)); }
import json, sys
d = json.loads(sys.argv[1])
assert d["action"] == "handoff" and d["status"] == "handed_off", d
assert d["issue"] == 78 and d["actor"] == "drv-j@host/00000001", d
assert d["from_actor"] == "wrk-j@host/00000001" and d["to_actor"] == "drv-j@host/00000001", d
assert d["actor_type"] == "agent" and d["driver"] == "drv-j@host/00000001", d
assert d["lease_epoch"] == 2 and isinstance(d["expires_at"], str) and d["expires_at"].endswith("Z"), d
assert d["branch"] == "main", d
PY

release_json=$(cd "$tmp/work" && bash "$here/ticket.sh" release 78 --actor "drv-j@host/00000001" --json --repo o/r)
python3 - "$release_json" <<'PY' || { echo "FAIL release --json contract"; failures=$((failures + 1)); }
import json, sys
d = json.loads(sys.argv[1])
assert d["action"] == "release" and d["status"] == "released", d
assert d["issue"] == 78 and d["actor"] == "drv-j@host/00000001", d
assert d["lease_epoch"] == 2 and isinstance(d["expires_at"], str) and d["expires_at"].endswith("Z"), d
assert d["branch"] == "main", d
PY

# Human indefinite lease emits expires_at: null on claim/renew/verify/release --json
human_claim_json=$(cd "$tmp/work" && bash "$here/ticket.sh" claim 78 --human --actor "alice@mbp/hum00002" --json --repo o/r)
human_renew_json=$(cd "$tmp/work" && bash "$here/ticket.sh" renew 78 --actor "alice@mbp/hum00002" --json --repo o/r)
human_verify_json=$(cd "$tmp/work" && bash "$here/ticket.sh" verify 78 --actor "alice@mbp/hum00002" --json --repo o/r)
human_release_json=$(cd "$tmp/work" && bash "$here/ticket.sh" release 78 --actor "alice@mbp/hum00002" --json --repo o/r)
python3 - "$human_claim_json" "$human_renew_json" "$human_verify_json" "$human_release_json" <<'PY' || { echo "FAIL human --json contract"; failures=$((failures + 1)); }
import json, sys
for raw, expected_action in zip(sys.argv[1:], ("claim", "renew", "verify", "release")):
    d = json.loads(raw)
    assert d["action"] == expected_action, d
    assert d["issue"] == 78 and d["actor"] == "alice@mbp/hum00002", d
    assert d["actor_type"] == "human" and d["lease_epoch"] == 1 and d["expires_at"] is None, d
PY

# Edge branches for --json: verify --renew, release --if-owned (unclaimed & foreign),
# release --force, verify --allow-closed-unclaimed, envelope overwrite protection, and error empty stdout.
reset_fixture
claim_edge_json=$(cd "$tmp/work" && bash "$here/ticket.sh" claim 78 --actor "wrk-e@host/00000001" --ttl 15 --json --repo o/r)
verify_renew_json=$(cd "$tmp/work" && bash "$here/ticket.sh" verify 78 --actor "wrk-e@host/00000001" --renew --ttl 120 --json --repo o/r)
release_foreign_noop_json=$(cd "$tmp/work" && bash "$here/ticket.sh" release 78 --actor "other@host/00000002" --if-owned --json --repo o/r)
release_force_json=$(cd "$tmp/work" && bash "$here/ticket.sh" release 78 --actor "admin@host/00000003" --force --reason "audit reset" --json --repo o/r)
release_unclaimed_noop_json=$(cd "$tmp/work" && bash "$here/ticket.sh" release 78 --actor "wrk-e@host/00000001" --if-owned --json --repo o/r)
closed_unclaimed_json=$(cd "$tmp/work" && ISSUE_STATE=closed bash "$here/ticket.sh" verify 78 --actor "wrk-e@host/00000001" --allow-closed-unclaimed --json --repo o/r)
python3 - "$claim_edge_json" "$verify_renew_json" "$release_foreign_noop_json" "$release_force_json" "$release_unclaimed_noop_json" "$closed_unclaimed_json" <<'PY' || { echo "FAIL --json edge branches"; failures=$((failures + 1)); }
import json, sys
c, vr, rfn, rf, run, cu = (json.loads(s) for s in sys.argv[1:])
assert vr["action"] == "verify" and vr["status"] == "ok" and vr["renewed"] is True, vr
assert vr["expires_at"] != c["expires_at"], (vr["expires_at"], c["expires_at"])
assert rfn["action"] == "release" and rfn["status"] == "noop" and rfn["lease_epoch"] is None, rfn
assert rf["action"] == "release" and rf["status"] == "released" and rf["forced"] is True and rf["released_by"] == "admin@host/00000003", rf
assert run["action"] == "release" and run["status"] == "noop" and run["lease_epoch"] is None, run
assert cu["action"] == "verify" and cu["status"] == "closed_unclaimed" and cu["actor"] is None and cu["lease_epoch"] is None, cu
PY

# Stored ref payload with spoofed status/action cannot overwrite CLI envelope fields.
seed_claim_ref 78 '{"v":1,"issue":78,"actor":"wrk-e@host/00000001","actor_type":"agent","driver":null,"lease_epoch":1,"branch":"main","claimed_at":"2026-12-01T00:00:00Z","expires_at":"2099-01-01T00:00:00Z","gh_user":"me","status":"spoof","action":"bogus"}' >/dev/null
spoof_verify_json=$(cd "$tmp/work" && bash "$here/ticket.sh" verify 78 --actor "wrk-e@host/00000001" --json --repo o/r)
python3 - "$spoof_verify_json" <<'PY' || { echo "FAIL --json envelope overwrite guard"; failures=$((failures + 1)); }
import json, sys
d = json.loads(sys.argv[1])
assert d["action"] == "verify" and d["status"] == "ok", d
PY

# Non-zero exit with --json emits empty stdout (errors go to stderr only).
set +e
err_stdout=$(cd "$tmp/work" && bash "$here/ticket.sh" claim 78 --actor "intruder@host/00000009" --json --repo o/r 2>/dev/null)
err_rc=$?
set -e
assert_eq "--json conflict exits 3" "$err_rc" "3"
assert_eq "--json conflict emits empty stdout" "$err_stdout" ""

# 17. Merged-PR claim conflict, takeover forensics, durable handoff, file contract/idempotency
reset_fixture
printf '[[{"number":88,"title":"Landed","body":"Refs #78","merged_at":"2026-12-01T00:00:00Z","merge_commit_sha":"abc123def456","head":{"ref":"ck/78-landed"}}]]\n' > "$FIXTURE/closed_pulls.json"
expect "claim refuses merged PR (exit 3)" 3 "merged PR" -- claim 78 --actor "bot-a@host/00000001" --repo o/r
expect "merged-PR conflict names PR number" 3 "#88" -- claim 78 --actor "bot-a@host/00000001" --repo o/r
expect "merged-PR conflict names merge SHA" 3 "abc123def456" -- claim 78 --actor "bot-a@host/00000001" --repo o/r
assert_eq "merged PR created no ref" "$(get_claim_oid 78)" ""
expect "claim --adopt-existing succeeds despite merged PR" 0 "claimed #78" -- claim 78 --adopt-existing --actor "bot-a@host/00000001" --repo o/r
expect "adopt-existing prints takeover forensics" 0 "takeover-forensics:" -- claim 78 --adopt-existing --actor "bot-a@host/00000001" --repo o/r

reset_fixture
seed_claim_ref 78 '{"v":1,"issue":78,"actor":"stale@host/old00001","actor_type":"agent","driver":null,"lease_epoch":1,"branch":"ck/78-old","claimed_at":"2020-01-01T00:00:00Z","expires_at":"2020-01-01T01:00:00Z","gh_user":"me"}' >/dev/null
printf '[[{"number":88,"title":"Landed","body":"Refs #78","merged_at":"2026-12-01T00:00:00Z","merge_commit_sha":"abc123def456","head":{"ref":"ck/78-landed"}}]]\n' > "$FIXTURE/closed_pulls.json"
OWO_ACTOR="fresh@host/new00002" expect "expired reclaim refuses merged PR (exit 3)" 3 "abc123def456" -- claim 78 --repo o/r
printf '[[]]\n' > "$FIXTURE/closed_pulls.json"
OWO_ACTOR="fresh@host/new00002" expect "expired reclaim without merged PR prints forensics" 0 "takeover-forensics:" -- claim 78 --repo o/r

reset_fixture
OWO_ACTOR="bot-b@host/00000002" expect "force takeover prints forensics" 0 "takeover-forensics:" -- claim 78 --force --reason "worker hung" --actor "bot-b@host/00000002" --repo o/r

reset_fixture
OWO_ACTOR="wrk-a@host/00000001" expect "worker claims for durable handoff" 0 "claimed #78" -- claim 78 --driver "drv@host/00000001" --repo o/r
: > "$FAKE_LOG"
expect "handoff persists reason without GH comment" 0 "handed off #78" -- handoff 78 --driver "drv@host/00000001" --to "drv@host/00000001" --reason "merge train" --check "bash tools/ticket/test.sh" --decision "stop at PR-ready" --repo o/r
assert_log_lacks "durable handoff posts no GH comment" "issue comment"
python3 - "$(get_claim_json 78)" <<'PY' || { echo "FAIL handoff payload fields"; failures=$((failures + 1)); }
import json, sys
d = json.loads(sys.argv[1])
assert d["handoff_reason"] == "merge train", d
assert d["handoff_check"] == "bash tools/ticket/test.sh", d
assert d["handoff_decision"] == "stop at PR-ready", d
PY
expect "who surfaces handoff reason" 0 "handoff_reason=merge train" -- who 78 --repo o/r

reset_fixture
expect "file --check-contract rejects missing sections" 2 "Outcome" -- file --title "one" --body "details" --check-contract --repo o/r
expect "file without contract still succeeds" 0 "https://github.com/o/r/issues/78" -- file --title "one" --body "details" --repo o/r
contract_body=$(printf '## Outcome\nDone.\n\n## Scope\nTicket tools.\n\n## Acceptance\nClaim fails.\n\n## Evidence\nbash tools/ticket/test.sh\n')
expect "file --check-contract accepts complete body" 0 "https://github.com/o/r/issues/78" -- file --title "one" --body "$contract_body" --check-contract --repo o/r

reset_fixture
python3 - "$FIXTURE/open_issues.json" <<'PY'
import json, sys
path = sys.argv[1]
pages = json.load(open(path, encoding="utf-8"))
pages[0][0]["title"] = "Idempotent ticket"
pages[0][0]["body"] = "hello\n<!-- owo-idem:wave3-212 -->\n"
json.dump(pages, open(path, "w", encoding="utf-8"))
PY
expect "file --idempotency-key returns existing URL on matching title" 0 "https://github.com/o/r/issues/78" -- file --title "Idempotent ticket" --body "hello" --idempotency-key "wave3-212" --repo o/r
assert_log_lacks "idempotent file skips create" "issue create"
expect "file --idempotency-key exits 3 on title mismatch" 3 "title" -- file --title "Different title" --body "hello" --idempotency-key "wave3-212" --repo o/r

reset_fixture
OWO_ACTOR="bot-a@host/00000001" expect "claim for needs-human extras" 0 "claimed #78" -- claim 78 --repo o/r
: > "$FAKE_LOG"
OWO_ACTOR="bot-a@host/00000001" expect "needs-human accepts owner and missing-obs" 0 "flagged #78 needs-human" -- needs-human 78 "approve prod deploy" --owner "christian" --missing-obs "deploy window" --summary "wait for human" --verify-cmd "gh issue view 78" --repo o/r
assert_log_contains "needs-human comment includes owner" "owner: christian"
assert_log_contains "needs-human comment includes missing-obs" "missing-obs: deploy window"

reset_fixture
expect "claim rejects undocumented --include-others" 2 "unrecognized" -- claim 78 --include-others --actor "bot-a@host/00000001" --repo o/r

if [ "$failures" = 0 ]; then
  echo "all checks passed"
else
  echo "$failures failed"
  exit 1
fi

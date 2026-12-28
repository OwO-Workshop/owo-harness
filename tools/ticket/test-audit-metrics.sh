#!/usr/bin/env bash
# Offline checks for tools/ticket/audit-metrics.py. No network.
# Run: bash tools/ticket/test-audit-metrics.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$here/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failures=0

fail() { echo "FAIL $1"; failures=$((failures + 1)); }

git_init() {
  local dir=$1
  mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" config user.name "test"
  git -C "$dir" config user.email "test@localhost"
  printf 'init\n' > "$dir/README.md"
  git -C "$dir" add README.md
  git -C "$dir" commit -q -m "initial"
}

commit_n() {
  local dir=$1 n=$2 i
  for i in $(seq 1 "$n"); do
    printf 'c%s\n' "$i" >> "$dir/README.md"
    git -C "$dir" add README.md
    git -C "$dir" commit -q -m "commit $i"
  done
}

revert_n() {
  local dir=$1 n=$2 i
  for i in $(seq 1 "$n"); do
    printf 'r%s\n' "$i" >> "$dir/README.md"
    git -C "$dir" add README.md
    git -C "$dir" commit -q -m "Revert \"commit $i\""
  done
}

metrics() {
  python3 "$here/audit-metrics.py" "$@"
}

# 1. Clean ok
git_init "$tmp/clean"
commit_n "$tmp/clean" 9
mkdir -p "$tmp/audits"
cat > "$tmp/audits/demo.md" <<'EOF'
# demo

## Ratchet queue

- #1 | ratchet-candidate: unique class -> one lint
EOF
out=$(metrics --repo-dir "$tmp/clean" --audit-dir "$tmp/audits" --project demo --merged-prs 10 --json)
python3 - "$out" <<'PY' || fail "clean ok payload"
import json, sys
d = json.loads(sys.argv[1])
assert d["quality_gate"] == "ok", d
assert d["revert_rate_30d"] == 0.0, d
assert d["reverts_7d"] == 0, d
assert d["repeat_classes_ge3"] == [], d
PY

# 2. 7d revert breach (>= 2)
git_init "$tmp/reverts7"
commit_n "$tmp/reverts7" 3
revert_n "$tmp/reverts7" 2
out=$(metrics --repo-dir "$tmp/reverts7" --audit-dir "$tmp/audits" --project demo --merged-prs 10 --json)
python3 - "$out" <<'PY' || fail "7d revert breach"
import json, sys
d = json.loads(sys.argv[1])
assert d["reverts_7d"] >= 2, d
assert d["quality_gate"] == "pause_dispatch", d
PY

# 3. 30d >10% revert-rate breach
git_init "$tmp/rate"
commit_n "$tmp/rate" 8
revert_n "$tmp/rate" 2
out=$(metrics --repo-dir "$tmp/rate" --audit-dir "$tmp/audits" --project demo --merged-prs 10 --json)
python3 - "$out" <<'PY' || fail "30d revert-rate breach"
import json, sys
d = json.loads(sys.argv[1])
assert d["revert_rate_30d"] > 0.10, d
assert d["quality_gate"] == "pause_dispatch", d
PY

# 4. >=3 repeat-class breach
git_init "$tmp/repeat"
commit_n "$tmp/repeat" 2
cat > "$tmp/audits/repeat.md" <<'EOF'
# repeat

## Ratchet queue

- #1 | ratchet-candidate: same class -> lint a
- #2 | ratchet-candidate: same class -> lint b
- #3 | ratchet-candidate: same class -> lint c
- #4 | step 6: back to step 3, round 1
- #5 | step 6: back to step 3, round 2
EOF
out=$(metrics --repo-dir "$tmp/repeat" --audit-dir "$tmp/audits" --project repeat --merged-prs 10 --json)
python3 - "$out" <<'PY' || fail "repeat-class breach"
import json, sys
d = json.loads(sys.argv[1])
assert "same class" in d["repeat_classes_ge3"], d
assert "step 6: back to step 3" in d["repeat_classes_ge2"], d
assert d["quality_gate"] == "pause_dispatch", d
PY

# 5. --all-projects cross-repo detection
cat > "$tmp/audits/other.md" <<'EOF'
# other

## Ratchet queue

- #9 | ratchet-candidate: same class -> lint z
EOF
out=$(metrics --repo-dir "$tmp/repeat" --audit-dir "$tmp/audits" --project repeat --merged-prs 10 --all-projects --json)
python3 - "$out" <<'PY' || fail "cross-project class"
import json, sys
d = json.loads(sys.argv[1])
classes = {row["class"]: row["projects"] for row in d["cross_project_classes"]}
assert "same class" in classes, d
assert set(classes["same class"]) >= {"repeat", "other"}, d
PY

# 6. Failed git read returns explicit unknown, never 0
mkdir -p "$tmp/not-git"
set +e
out=$(metrics --repo-dir "$tmp/not-git" --audit-dir "$tmp/audits" --project demo --merged-prs 10 --json)
rc=$?
set -e
[ "$rc" = 0 ] || fail "failed git read should still emit JSON"
python3 - "$out" <<'PY' || fail "failed git read unknown"
import json, sys
d = json.loads(sys.argv[1])
assert d["merged_prs_30d"] is None, d
assert d["revert_rate_30d"] is None, d
assert d["quality_gate"] == "unknown", d
assert d["reverts_30d"] is None, d
assert d["revert_rate_30d"] != 0, d
PY

# 7. Omitted denominator is unknown, never 0
out=$(metrics --repo-dir "$tmp/clean" --audit-dir "$tmp/audits" --project demo --json)
python3 - "$out" <<'PY' || fail "omitted denominator unknown"
import json, sys
d = json.loads(sys.argv[1])
assert d["merged_prs_30d"] is None, d
assert d["revert_rate_30d"] is None, d
assert d["quality_gate"] == "unknown", d
PY

# 8. Invalid args emit 3-part stderr JSON
set +e
err=$(metrics --window-days nope --json 2>&1 >/dev/null)
rc=$?
set -e
[ "$rc" != 0 ] || fail "invalid --window-days should exit nonzero"
python3 - "$err" <<'PY' || fail "invalid args JSON error"
import json, sys
d = json.loads(sys.argv[1])
for key in ("code", "summary", "cause", "remediation_hint"):
    assert key in d and d[key], d
PY

# 9. scripts/ci.sh --check-python accepts the new module
bash "$repo_root/scripts/ci.sh" --check-python "$here/audit-metrics.py" >/dev/null \
  || fail "ci.sh --check-python audit-metrics.py"

if [ "$failures" = 0 ]; then
  echo "all checks passed"
else
  echo "$failures failed"
  exit 1
fi

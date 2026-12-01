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
esac
EOF
chmod +x "$tmp/bin/gh"
export PATH="$tmp/bin:$PATH" FIXTURE="$tmp" FAKE_LOG="$tmp/gh.log"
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
expect "dry run doesn't close" 0 "would close #7" -- 7 --dry-run
closed && { echo "FAIL dry run closed"; failures=$((failures + 1)); }

expect "bad issue number" 2 "must be a number" -- abc
expect "unknown flag" 2 "usage" -- 7 --force

fixture
FAKE_FAIL=1 expect "gh failure" 2 "couldn't read" -- 7

[ "$failures" = 0 ] && echo "all checks passed" || { echo "$failures failed"; exit 1; }

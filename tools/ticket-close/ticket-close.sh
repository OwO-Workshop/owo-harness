#!/usr/bin/env bash
# Closes a ticket-runbook issue once Rollout steps 1-12 are each ticked and
# logged, or marked n/a, then removes its runbook step labels. Step 13 runs it.
set -euo pipefail

usage() { echo "usage: ticket-close.sh <issue> [--repo <owner/repo>] [--dry-run]" >&2; exit 2; }

[ $# -ge 1 ] || usage
issue=$1; shift
case "$issue" in ''|*[!0-9]*) echo "ticket-close: issue must be a number, got '$issue'" >&2; exit 2 ;; esac
repo_args=(); dry_run=no
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) [ $# -ge 2 ] || usage; repo_args=(-R "$2"); shift 2 ;;
    --dry-run) dry_run=yes; shift ;;
    *) usage ;;
  esac
done

sep='<<<end-of-comment>>>'
comments=$(gh issue view "$issue" ${repo_args[@]+"${repo_args[@]}"} --json comments --jq ".comments[].body + \"\n$sep\"") \
  || { echo "ticket-close: couldn't read the comments of #$issue" >&2; exit 2; }
labels=$(gh issue view "$issue" ${repo_args[@]+"${repo_args[@]}"} --json labels --jq '.labels[].name') \
  || { echo "ticket-close: couldn't read the labels of #$issue" >&2; exit 2; }

# One line per reason the issue can't close yet; empty means it can.
problems=$(printf '%s\n' "$comments" | awk -v sep="$sep" '
  $0 == sep { in_rollout = 0; next }
  /^## / { in_rollout = ($0 ~ /^## Rollout/); if (in_rollout) found = 1; next }
  in_rollout && /^[ \t]*- \[[ xX-]\]/ {
    line = $0; sub(/^[ \t]*- \[/, "", line)
    mark = substr(line, 1, 1); rest = substr(line, 3)
    if (match(rest, /[0-9]+/)) { n = substr(rest, RSTART, RLENGTH) + 0; if (!(n in tick)) tick[n] = mark }
  }
  /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] step [0-9]+:/ { split($3, a, ":"); logged[a[1] + 0] = 1 }
  END {
    if (!found) { print "no Rollout checklist found in any comment"; exit }
    for (n = 1; n <= 12; n++) {
      if (!(n in tick)) print "step " n ": not in the Rollout checklist"
      else if (tick[n] == " ") print "step " n ": not ticked"
      else if (tick[n] != "-" && !(n in logged)) print "step " n ": ticked but has no log comment"
    }
  }')

if [ -n "$problems" ]; then
  echo "ticket-close: #$issue stays open:" >&2
  printf '%s\n' "$problems" | sed 's/^/  /' >&2
  exit 1
fi

step_labels=$(printf '%s\n' "$labels" | grep '^runbook:' || true)
removed=$(printf '%s' "${step_labels:-none}" | tr '\n' ' ')
if [ "$dry_run" = yes ]; then echo "would close #$issue and remove step labels: $removed"; exit 0; fi

gh issue close "$issue" ${repo_args[@]+"${repo_args[@]}"} >/dev/null || { echo "ticket-close: couldn't close #$issue" >&2; exit 2; }
printf '%s\n' "$step_labels" | while IFS= read -r label; do
  [ -z "$label" ] && continue
  gh issue edit "$issue" ${repo_args[@]+"${repo_args[@]}"} --remove-label "$label" >/dev/null \
    || { echo "ticket-close: closed #$issue but couldn't remove $label" >&2; exit 2; }
done
echo "closed #$issue; removed step labels: $removed"

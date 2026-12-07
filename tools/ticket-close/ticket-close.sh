#!/usr/bin/env bash
# Closes a ticket-runbook issue once Rollout steps 1-12 are each ticked and
# logged, or marked n/a, harvests ratchet-candidate and Step-6 bounce lines
# into $OWO_HOME/audits/<project>.md, then removes its runbook step labels.
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../lib/owo-home.sh
. "$script_dir/../lib/owo-home.sh"

usage() { echo "usage: ticket-close.sh <issue> [--repo <owner/repo>] [--dry-run]" >&2; exit 2; }

[ $# -ge 1 ] || usage
issue=$1; shift
case "$issue" in ''|*[!0-9]*) echo "ticket-close: issue must be a number, got '$issue'" >&2; exit 2 ;; esac
repo_args=(); repo_slug_input=""; dry_run=no
while [ $# -gt 0 ]; do
  case "$1" in
    --repo)
      [ $# -ge 2 ] || usage
      repo_slug_input=$2
      case "$repo_slug_input" in
        */*/*|*..*|.*|*/.*|*/|*[^A-Za-z0-9._/-]*)
          echo "ticket-close: invalid --repo '$repo_slug_input' (expected owner/repo)" >&2; exit 2 ;;
        */*) ;;
        *)
          echo "ticket-close: invalid --repo '$repo_slug_input' (expected owner/repo)" >&2; exit 2 ;;
      esac
      repo_args=(-R "$repo_slug_input")
      shift 2
      ;;
    --dry-run) dry_run=yes; shift ;;
    *) usage ;;
  esac
done

resolve_project_slug() {
  local slug="" origin_url="" repo_root=""
  if [ -n "$repo_slug_input" ]; then
    slug="${repo_slug_input//\//-}"
  else
    origin_url=$(git config --get remote.origin.url 2>/dev/null || true)
    if [ -n "$origin_url" ]; then
      origin_url="${origin_url%.git}"
      slug=$(printf '%s' "$origin_url" | LC_ALL=C sed -nE 's#.*github\.com[:/]([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)$#\1-\2#p')
    fi
    if [ -z "$slug" ]; then
      repo_root=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
      slug=$(basename -- "$repo_root" | LC_ALL=C sed -E 's/[^A-Za-z0-9._-]+/-/g; s/^[.-]+//; s/[.-]+$//')
    fi
  fi
  case "$slug" in
    ''|*..*|.*|*/*) echo "ticket-close: invalid project slug '$slug'" >&2; return 1 ;;
  esac
  printf '%s' "$slug"
}

append_ratchet_entries() {
  local audit_file=$1 project_slug=$2 entries=$3
  local audit_dir entries_file unique_file out_file
  audit_dir=$(dirname "$audit_file")
  mkdir -p "$audit_dir"

  if [ ! -f "$audit_file" ]; then
    out_file=$(mktemp "$audit_dir/.ratchet.XXXXXX")
    printf '# %s\n\n## Ratchet queue\n\n%s\n' "$project_slug" "$entries" > "$out_file"
    mv "$out_file" "$audit_file"
    return 0
  fi

  entries_file=$(mktemp "$audit_dir/.ratchet-in.XXXXXX")
  unique_file=$(mktemp "$audit_dir/.ratchet-uniq.XXXXXX")
  out_file=$(mktemp "$audit_dir/.ratchet-out.XXXXXX")
  printf '%s\n' "$entries" > "$entries_file"

  awk 'NR == FNR { existing[$0] = 1; next } !($0 in existing) { print }' "$audit_file" "$entries_file" > "$unique_file"
  if [ ! -s "$unique_file" ]; then
    rm -f "$entries_file" "$unique_file" "$out_file"
    return 0
  fi

  if grep -qE '^## Ratchet queue[[:space:]]*$' "$audit_file"; then
    awk '
      NR == FNR { add[++n] = $0; next }
      /^## Ratchet queue[ \t]*$/ { in_q = 1; blanks = 0; seen_item = 0; print; next }
      in_q && /^[ \t]*$/ { blanks++; next }
      in_q && /^## / {
        if (seen_item == 0) print ""
        for (i = 1; i <= n; i++) print add[i]
        print ""
        in_q = 0; inserted = 1
        print; next
      }
      in_q {
        for (b = 0; b < blanks; b++) print ""
        blanks = 0; seen_item = 1
        print; next
      }
      { print }
      END {
        if (in_q && !inserted) {
          if (seen_item == 0) print ""
          for (i = 1; i <= n; i++) print add[i]
        }
      }' "$unique_file" "$audit_file" > "$out_file"
  else
    {
      cat "$audit_file"
      printf '\n## Ratchet queue\n\n'
      cat "$unique_file"
    } > "$out_file"
  fi

  mv "$out_file" "$audit_file"
  rm -f "$entries_file" "$unique_file"
}

sep='<<<end-of-comment>>>'
comments=$(gh issue view "$issue" ${repo_args[@]+"${repo_args[@]}"} --json comments --jq ".comments[].body + \"\n$sep\"") \
  || { echo "ticket-close: couldn't read the comments of #$issue" >&2; exit 2; }
labels=$(gh issue view "$issue" ${repo_args[@]+"${repo_args[@]}"} --json labels --jq '.labels[].name') \
  || { echo "ticket-close: couldn't read the labels of #$issue" >&2; exit 2; }

# One line per reason the issue can't close yet; empty means it can.
problems=$(printf '%s\n' "$comments" | awk -v sep="$sep" '
  { sub(/\r$/, "") }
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

# Harvest ratchet-candidate and Step-6 bounce lines without date prefixes (so RULE-021 daily checks never false-match).
ratchet_entries=$(printf '%s\n' "$comments" | awk -v sep="$sep" -v issue="$issue" '
  { sub(/\r$/, "") }
  $0 == sep { in_fence = 0; next }
  /^[ \t]*```/ { in_fence = !in_fence; next }
  in_fence { next }
  {
    line = $0
    sub(/[ \t]+$/, "", line)
    if (line ~ /^[ \t]*([-*][ \t]+)?ratchet-candidate:[ \t]*[^ \t]/) {
      sub(/^[ \t]*([-*][ \t]+)?/, "", line)
      entry = "- #" issue " | " line
      if (!(entry in seen)) { seen[entry] = 1; print entry }
      next
    }
    if (line ~ /^[ \t]*([-*][ \t]+)?([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9][ \t]+)?step 6: back to step 3/) {
      sub(/^[ \t]*([-*][ \t]+)?([0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9][ \t]+)?/, "", line)
      entry = "- #" issue " | " line
      if (!(entry in seen)) { seen[entry] = 1; print entry }
      next
    }
  }')

step_labels=$(printf '%s\n' "$labels" | grep '^runbook:' || true)
removed=$(printf '%s' "${step_labels:-none}" | tr '\n' ' ')
ratchet_count=0
project_slug=""
if [ -n "$ratchet_entries" ]; then
  ratchet_count=$(printf '%s\n' "$ratchet_entries" | wc -l | tr -d '[:space:]')
  project_slug=$(resolve_project_slug) || exit 2
fi

if [ "$dry_run" = yes ]; then
  if [ "$ratchet_count" -gt 0 ]; then
    echo "would harvest $ratchet_count ratchet entry/entries into $OWO_HOME/audits/${project_slug}.md; would close #$issue and remove step labels: $removed"
  else
    echo "would close #$issue and remove step labels: $removed"
  fi
  exit 0
fi

if [ "$ratchet_count" -gt 0 ]; then
  append_ratchet_entries "$OWO_HOME/audits/${project_slug}.md" "$project_slug" "$ratchet_entries"
fi

gh issue close "$issue" ${repo_args[@]+"${repo_args[@]}"} >/dev/null || { echo "ticket-close: couldn't close #$issue" >&2; exit 2; }
printf '%s\n' "$step_labels" | while IFS= read -r label; do
  [ -z "$label" ] && continue
  gh issue edit "$issue" ${repo_args[@]+"${repo_args[@]}"} --remove-label "$label" >/dev/null \
    || { echo "ticket-close: closed #$issue but couldn't remove $label" >&2; exit 2; }
done
echo "closed #$issue; removed step labels: $removed"

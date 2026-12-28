#!/usr/bin/env bash
# Closes a ticket-runbook issue once Rollout steps 1-12 are each ticked and
# logged, or marked n/a, harvests ratchet-candidate and Step-6 bounce lines
# into $OWO_HOME/audits/<project>.md, removes its runbook step labels, and
# releases its Git ref claim (refs/owo/claims/<N>).
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=../lib/owo-home.sh
. "$script_dir/../lib/owo-home.sh"

tmp_ratchet=""
cleanup_tmp() { if [ -n "$tmp_ratchet" ]; then rm -f "$tmp_ratchet"; fi; }
trap cleanup_tmp EXIT

usage() { echo "usage: ticket-close.sh <issue> [--actor <id>] [--repo <owner/repo>] [--dry-run]" >&2; exit 2; }

[ $# -ge 1 ] || usage
issue=$1; shift
case "$issue" in
  */*|*.md|*.MD)
    echo "ticket-close: '$issue' looks like a local markdown ticket path; close local markdown tickets directly" >&2
    exit 2
    ;;
  ''|0*|*[!0-9]*)
    echo "ticket-close: issue must be a positive integer, got '$issue'" >&2
    exit 2
    ;;
esac

repo_args=(); repo_slug_input=""; dry_run=no; actor_args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --repo)
      [ $# -ge 2 ] || usage
      repo_slug_input=$2
      if [[ ! "$repo_slug_input" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*/[A-Za-z0-9_][A-Za-z0-9._-]*$ || "$repo_slug_input" == *..* ]]; then
        echo "ticket-close: invalid --repo '$repo_slug_input' (expected owner/repo)" >&2; exit 2
      fi
      repo_args=(-R "$repo_slug_input")
      shift 2
      ;;
    --actor)
      [ $# -ge 2 ] || usage
      actor_args=(--actor "$2")
      shift 2
      ;;
    --dry-run) dry_run=yes; shift ;;
    *) usage ;;
  esac
done

ownership="$script_dir/../ticket/ownership.py"
claim_repo="{owner}/{repo}"
if [ -n "$repo_slug_input" ]; then claim_repo=$repo_slug_input; fi

python3 "$ownership" check-tracker --repo "$claim_repo"

resolve_project_slug() {
  local slug="" origin_url="" repo_root=""
  if [ -n "$repo_slug_input" ]; then
    slug="${repo_slug_input//\//-}"
  else
    origin_url=$(git config --get remote.origin.url 2>/dev/null || true)
    if [ -n "$origin_url" ]; then
      origin_url="${origin_url%/}"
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
  local audit_dir
  audit_dir=$(dirname "$audit_file")
  mkdir -p "$audit_dir"

  if [ ! -s "$audit_file" ]; then
    tmp_ratchet=$(mktemp "$audit_dir/.ratchet.XXXXXX")
    printf '# %s\n\n## Ratchet queue\n\n%s\n' "$project_slug" "$entries" > "$tmp_ratchet"
    mv "$tmp_ratchet" "$audit_file"
    tmp_ratchet=""
    return 0
  fi

  tmp_ratchet=$(mktemp "$audit_dir/.ratchet.XXXXXX")
  printf '%s\n' "$entries" | awk '
    NR == FNR {
      sub(/\r$/, "")
      lines[++total] = $0
      existing[$0] = 1
      next
    }
    {
      sub(/\r$/, "")
      if (!($0 in existing) && !($0 in queued)) {
        queued[$0] = 1
        add[++n] = $0
      }
    }
    END {
      if (n == 0) exit
      in_q = 0; inserted = 0; blanks = 0; seen_item = 0
      for (i = 1; i <= total; i++) {
        line = lines[i]
        if (!in_q && line ~ /^## Ratchet queue[ \t]*$/) {
          in_q = 1; blanks = 0; seen_item = 0
          print line
        } else if (in_q && line ~ /^[ \t]*$/) {
          blanks++
        } else if (in_q && line ~ /^## /) {
          if (seen_item == 0) print ""
          for (j = 1; j <= n; j++) print add[j]
          print ""
          in_q = 0; inserted = 1
          print line
        } else if (in_q) {
          for (b = 0; b < blanks; b++) print ""
          blanks = 0; seen_item = 1
          print line
        } else {
          print line
        }
      }
      if (in_q && !inserted) {
        if (seen_item == 0) print ""
        for (j = 1; j <= n; j++) print add[j]
      } else if (!inserted) {
        print ""
        print "## Ratchet queue"
        print ""
        for (j = 1; j <= n; j++) print add[j]
      }
    }' "$audit_file" - > "$tmp_ratchet"

  if [ -s "$tmp_ratchet" ]; then
    mv "$tmp_ratchet" "$audit_file"
  else
    rm -f "$tmp_ratchet"
  fi
  tmp_ratchet=""
}

comments_json=$(gh api --paginate --slurp "repos/${claim_repo}/issues/${issue}/comments") \
  || { echo "ticket-close: couldn't read the comments of #$issue" >&2; exit 4; }
rollout_py="$script_dir/../ticket/rollout.py"

labels=$(gh issue view "$issue" ${repo_args[@]+"${repo_args[@]}"} --json labels --jq '.labels[].name') \
  || { echo "ticket-close: couldn't read the labels of #$issue" >&2; exit 4; }

# One line per reason the issue can't close yet; empty means it can.
inspect_rc=0
inspect_out=$(printf '%s' "$comments_json" | python3 "$rollout_py" inspect-close "$issue") || inspect_rc=$?
if [ "$inspect_rc" -eq 1 ]; then
  echo "ticket-close: #$issue stays open:" >&2
  printf '%s\n' "$inspect_out" | sed 's/^/  /' >&2
  exit 1
fi
if [ "$inspect_rc" -ne 0 ]; then
  exit "$inspect_rc"
fi
ratchet_entries=$inspect_out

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

python3 "$ownership" verify "$issue" --repo "$claim_repo" ${actor_args[@]+"${actor_args[@]}"} >/dev/null

if [ "$ratchet_count" -gt 0 ]; then
  append_ratchet_entries "$OWO_HOME/audits/${project_slug}.md" "$project_slug" "$ratchet_entries" \
    || { echo "ticket-close: couldn't update $OWO_HOME/audits/${project_slug}.md" >&2; exit 2; }
fi

gh issue close "$issue" ${repo_args[@]+"${repo_args[@]}"} >/dev/null \
  || { echo "ticket-close: couldn't close #$issue" >&2; exit 4; }

label_failed=""
if [ -n "$step_labels" ]; then
  while IFS= read -r label; do
    [ -z "$label" ] && continue
    if ! gh issue edit "$issue" ${repo_args[@]+"${repo_args[@]}"} --remove-label "$label" >/dev/null; then
      echo "ticket-close: closed #$issue but couldn't remove $label" >&2
      label_failed=yes
    fi
  done <<< "$step_labels"
fi

# Always release the Git ref claim after closing, even if label removal partially failed.
release_rc=0
python3 "$ownership" release "$issue" --repo "$claim_repo" ${actor_args[@]+"${actor_args[@]}"} >/dev/null || release_rc=$?

if [ -n "$label_failed" ]; then
  exit 4
fi
if [ "$release_rc" -ne 0 ]; then
  exit "$release_rc"
fi
echo "closed #$issue; removed step labels: $removed"

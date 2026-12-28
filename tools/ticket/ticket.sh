#!/usr/bin/env bash
# Mechanical GitHub issue operations for ticket-runbook (Git Ref CAS claims,
# step-label swap, Rollout checkbox tick, blocked_by link, needs-human, ensure-labels).
set -euo pipefail

STEP_LABELS=(
  ""
  "runbook:01-plan"
  "runbook:02-workspace"
  "runbook:03-implement"
  "runbook:04-reviews"
  "runbook:05-cleanup"
  "runbook:06-test"
  "runbook:07-pr"
  "runbook:08-sign-off"
  "runbook:09-deploy"
  "runbook:10-monitor"
  "runbook:11-teardown"
  "runbook:12-comment-cleanup"
  "runbook:13-human-review"
)

usage() {
  cat >&2 <<'EOF'
usage:
  ticket.sh survey [--include-others] [--repo <owner/repo>]
  ticket.sh file --title <title> --body <body> [--check-contract] [--idempotency-key <key>] [--repo <owner/repo>]
  ticket.sh claim <issue> [--ttl <5..480>] [--human] [--actor <id>] [--driver <id>] [--force --reason <why>] [--adopt-existing] [--json] [--repo <owner/repo>]
  ticket.sh handoff <issue> --driver <id> --to <actor> --reason <why> [--check <cmd>] [--decision <text>] [--summary <text>] [--verify-cmd <cmd>] [--ttl <5..480>] [--json] [--repo <owner/repo>]
  ticket.sh renew <issue> [--ttl <5..480>] [--actor <id>] [--json] [--repo <owner/repo>]
  ticket.sh release <issue> [--actor <id>] [--force --reason <why>] [--json] [--repo <owner/repo>]
  ticket.sh verify <issue> [--actor <id>] [--json] [--repo <owner/repo>]
  ticket.sh who [<issue>] [--gc] [--json] [--repo <owner/repo>]
  ticket.sh step <issue> <1..13> [--actor <id>] [--ttl <5..480>] [--repo <owner/repo>]
  ticket.sh tick <issue> <1..13> [--na <reason>] [--log <message>] [--next <1..13>] [--actor <id>] [--ttl <5..480>] [--repo <owner/repo>]
  ticket.sh block <issue> <blocker> [--actor <id>] [--repo <owner/repo>]
  ticket.sh needs-human <issue> <message> [--owner <who>] [--missing-obs <what>] [--summary <text>] [--verify-cmd <cmd>] [--actor <id>] [--repo <owner/repo>]
  ticket.sh close <issue> [--actor <id>] [--repo <owner/repo>] [--dry-run]
  ticket.sh ensure-labels [--repo <owner/repo>]
EOF
  exit 2
}

validate_issue() {
  local val=$1 label=${2:-issue}
  case "$val" in
    */*|*.md|*.MD)
      echo "ticket: $label '$val' looks like a local markdown ticket path; local markdown trackers stay single-actor without Git ref claims" >&2
      exit 2
      ;;
    ''|0*|*[!0-9]*)
      echo "ticket: $label must be a positive integer, got '$val'" >&2
      exit 2
      ;;
  esac
}

validate_repo() {
  local slug=$1
  if [[ ! "$slug" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*/[A-Za-z0-9_][A-Za-z0-9._-]*$ || "$slug" == *..* ]]; then
    echo "ticket: invalid --repo '$slug' (expected owner/repo)" >&2
    exit 2
  fi
}

step_label() {
  case "$1" in
    1|2|3|4|5|6|7|8|9|10|11|12|13) echo "${STEP_LABELS[$1]}" ;;
    *) echo "ticket: step must be 1..13, got '$1'" >&2; exit 2 ;;
  esac
}

repo_args=()
repo_api="{owner}/{repo}"
actor_args=()
ttl_args=()

set_repo() {
  validate_repo "$1"
  repo_args=(-R "$1")
  repo_api="$1"
}

ticket_dir="$(cd "$(dirname "$0")" && pwd)"
ownership="$ticket_dir/ownership.py"
rollout_py="$ticket_dir/rollout.py"

verify_claim() {
  local issue=$1; shift
  python3 "$ownership" verify "$issue" --repo "$repo_api" \
    ${actor_args[@]+"${actor_args[@]}"} "$@" >/dev/null
}

swap_step_label() {
  local issue=$1 step=$2 target labels label has_target=no
  local edit_args=()
  target=$(step_label "$step")
  labels=$(gh issue view "$issue" ${repo_args[@]+"${repo_args[@]}"} --json labels --jq '.labels[].name') \
    || { echo "ticket: couldn't read labels of #$issue" >&2; exit 4; }
  while IFS= read -r label; do
    [ -z "$label" ] && continue
    if [ "$label" = "$target" ]; then
      has_target=yes
    elif [[ "$label" == runbook:* ]]; then
      edit_args+=(--remove-label "$label")
    fi
  done <<< "$labels"
  if [ "$has_target" = no ]; then
    edit_args+=(--add-label "$target")
  fi
  if [ "${#edit_args[@]}" -eq 0 ]; then
    echo "#$issue already at $target"
    return 0
  fi
  gh issue edit "$issue" ${repo_args[@]+"${repo_args[@]}"} "${edit_args[@]}" >/dev/null \
    || { echo "ticket: couldn't update step label on #$issue" >&2; exit 4; }
  echo "#$issue -> $target"
}

cmd_step() {
  [ $# -ge 2 ] || usage
  local issue=$1 step=$2; shift 2
  validate_issue "$issue"
  step_label "$step" >/dev/null
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) [ $# -ge 2 ] || usage; set_repo "$2"; shift 2 ;;
      --actor) [ $# -ge 2 ] || usage; actor_args=(--actor "$2"); shift 2 ;;
      --ttl) [ $# -ge 2 ] || usage; ttl_args=(--ttl "$2"); shift 2 ;;
      *) usage ;;
    esac
  done
  verify_claim "$issue" --renew ${ttl_args[@]+"${ttl_args[@]}"}
  swap_step_label "$issue" "$step"
}

cmd_tick() {
  [ $# -ge 2 ] || usage
  local issue=$1 step=$2; shift 2
  validate_issue "$issue"
  step_label "$step" >/dev/null
  local na_reason="" log_msg="" next_step=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --na)
        [ $# -ge 2 ] || usage
        [ -n "$2" ] || { echo "ticket: --na requires a non-empty reason" >&2; exit 2; }
        case "$2" in *$'\n'*|*$'\r'*) echo "ticket: --na reason must be single-line" >&2; exit 2 ;; esac
        na_reason=$2; shift 2
        ;;
      --log)
        [ $# -ge 2 ] || usage
        [ -n "$2" ] || { echo "ticket: --log requires a non-empty message" >&2; exit 2; }
        log_msg=$2; shift 2
        ;;
      --next)
        [ $# -ge 2 ] || usage
        step_label "$2" >/dev/null
        next_step=$2; shift 2
        ;;
      --actor)
        [ $# -ge 2 ] || usage
        actor_args=(--actor "$2"); shift 2
        ;;
      --ttl)
        [ $# -ge 2 ] || usage
        ttl_args=(--ttl "$2"); shift 2
        ;;
      --repo)
        [ $# -ge 2 ] || usage
        set_repo "$2"; shift 2
        ;;
      *) usage ;;
    esac
  done

  verify_claim "$issue" --renew ${ttl_args[@]+"${ttl_args[@]}"}
  local comments_json
  comments_json=$(gh api --paginate --slurp "repos/${repo_api}/issues/${issue}/comments") \
    || { echo "ticket: couldn't read comments of #$issue" >&2; exit 4; }

  local updated_out comment_id new_body
  updated_out=$(printf '%s' "$comments_json" | python3 "$rollout_py" tick "$issue" "$step" "$na_reason") || exit $?

  comment_id=${updated_out%%$'\n'*}
  new_body=${updated_out#*$'\n'}
  new_body=${new_body%X}
  case "$comment_id" in
    ''|0*|*[!0-9]*) echo "ticket: invalid comment id '$comment_id'" >&2; exit 4 ;;
  esac

  printf '%s' "$new_body" | gh api -X PATCH "repos/${repo_api}/issues/comments/${comment_id}" -F "body=@-" >/dev/null \
    || { echo "ticket: couldn't patch Rollout comment $comment_id on #$issue" >&2; exit 4; }

  if [ -n "$log_msg" ]; then
    local today
    today=$(date +%Y-%m-%d)
    gh issue comment "$issue" ${repo_args[@]+"${repo_args[@]}"} --body "${today} step ${step}: ${log_msg}" >/dev/null \
      || { echo "ticket: ticked step $step but couldn't post log comment on #$issue" >&2; exit 4; }
  fi

  if [ -n "$next_step" ]; then
    swap_step_label "$issue" "$next_step" >/dev/null
  fi

  if [ -n "$na_reason" ]; then
    echo "ticked #$issue step $step (n/a)"
  else
    echo "ticked #$issue step $step"
  fi
}

cmd_block() {
  [ $# -ge 2 ] || usage
  local issue=$1 blocker=$2; shift 2
  validate_issue "$issue" "issue"
  validate_issue "$blocker" "blocker"
  if [ "$issue" = "$blocker" ]; then
    echo "ticket: issue #$issue cannot block itself" >&2
    exit 2
  fi
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) [ $# -ge 2 ] || usage; set_repo "$2"; shift 2 ;;
      --actor) [ $# -ge 2 ] || usage; actor_args=(--actor "$2"); shift 2 ;;
      *) usage ;;
    esac
  done
  verify_claim "$issue"
  local blocker_id
  blocker_id=$(gh api "repos/${repo_api}/issues/${blocker}" --jq .id) \
    || { echo "ticket: couldn't resolve database id for #$blocker" >&2; exit 4; }
  case "$blocker_id" in
    ''|0*|*[!0-9]*) echo "ticket: invalid blocker database id '$blocker_id'" >&2; exit 4 ;;
  esac
  gh api -X POST "repos/${repo_api}/issues/${issue}/dependencies/blocked_by" -F "issue_id=${blocker_id}" >/dev/null \
    || { echo "ticket: couldn't link #$issue blocked_by #$blocker" >&2; exit 4; }
  echo "linked #$issue blocked_by #$blocker (id $blocker_id)"
}

cmd_needs_human() {
  [ $# -ge 2 ] || usage
  local issue=$1 message=$2; shift 2
  validate_issue "$issue"
  [ -n "$message" ] || { echo "ticket: needs-human requires a non-empty message" >&2; exit 2; }
  local owner="" missing_obs="" summary="" verify_cmd=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) [ $# -ge 2 ] || usage; set_repo "$2"; shift 2 ;;
      --actor) [ $# -ge 2 ] || usage; actor_args=(--actor "$2"); shift 2 ;;
      --owner) [ $# -ge 2 ] || usage; owner=$2; shift 2 ;;
      --missing-obs) [ $# -ge 2 ] || usage; missing_obs=$2; shift 2 ;;
      --summary) [ $# -ge 2 ] || usage; summary=$2; shift 2 ;;
      --verify-cmd) [ $# -ge 2 ] || usage; verify_cmd=$2; shift 2 ;;
      *) usage ;;
    esac
  done
  verify_claim "$issue" --allow-closed-unclaimed
  local labels edit_args=(--add-label ready-for-human)
  labels=$(gh issue view "$issue" ${repo_args[@]+"${repo_args[@]}"} --json labels --jq '.labels[].name') \
    || { echo "ticket: couldn't read labels of #$issue" >&2; exit 4; }
  if grep -qxF "ready-for-agent" <<< "$labels"; then
    edit_args=(--remove-label ready-for-agent --add-label ready-for-human)
  fi
  local comment="**Needs human:** ${message}"
  [ -n "$owner" ] && comment="${comment}"$'\n'"owner: ${owner}"
  [ -n "$missing_obs" ] && comment="${comment}"$'\n'"missing-obs: ${missing_obs}"
  [ -n "$summary" ] && comment="${comment}"$'\n'"summary: ${summary}"
  [ -n "$verify_cmd" ] && comment="${comment}"$'\n'"verify-cmd: ${verify_cmd}"
  gh issue edit "$issue" ${repo_args[@]+"${repo_args[@]}"} "${edit_args[@]}" >/dev/null \
    || { echo "ticket: couldn't swap labels on #$issue" >&2; exit 4; }
  gh issue comment "$issue" ${repo_args[@]+"${repo_args[@]}"} --body "$comment" >/dev/null \
    || { echo "ticket: swapped labels but couldn't post needs-human comment on #$issue" >&2; exit 4; }
  python3 "$ownership" release "$issue" --if-owned --repo "$repo_api" \
    ${actor_args[@]+"${actor_args[@]}"} >/dev/null
  echo "flagged #$issue needs-human"
}

cmd_ensure_labels() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) [ $# -ge 2 ] || usage; set_repo "$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  python3 "$ownership" check-tracker --repo "$repo_api"
  local label
  for label in "${STEP_LABELS[@]:1}" ready-for-agent ready-for-human; do
    gh label create "$label" ${repo_args[@]+"${repo_args[@]}"} --force >/dev/null \
      || { echo "ticket: couldn't create label $label" >&2; exit 4; }
  done
  echo "ensured 15 runbook/triage labels"
}

cmd_close() {
  [ $# -ge 1 ] || usage
  local issue=$1; shift
  validate_issue "$issue"
  local dry_run=no repo_slug_input=""
  actor_args=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) [ $# -ge 2 ] || usage; set_repo "$2"; repo_slug_input=$2; shift 2 ;;
      --actor) [ $# -ge 2 ] || usage; actor_args=(--actor "$2"); shift 2 ;;
      --dry-run) dry_run=yes; shift ;;
      *) usage ;;
    esac
  done

  # shellcheck source=../lib/owo-home.sh
  . "$ticket_dir/../lib/owo-home.sh"
  python3 "$ownership" check-tracker --repo "$repo_api"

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
      ''|*..*|.*|*/*) echo "ticket: invalid project slug '$slug'" >&2; return 1 ;;
    esac
    printf '%s' "$slug"
  }

  append_audit_section() {
    local audit_file=$1 project_slug=$2 heading=$3 entries=$4
    local audit_dir tmp_audit
    audit_dir=$(dirname "$audit_file")
    mkdir -p "$audit_dir"
    if [ ! -s "$audit_file" ]; then
      tmp_audit=$(mktemp "$audit_dir/.ratchet.XXXXXX")
      printf '# %s\n\n%s\n\n%s\n' "$project_slug" "$heading" "$entries" > "$tmp_audit"
      mv "$tmp_audit" "$audit_file"
      return 0
    fi
    tmp_audit=$(mktemp "$audit_dir/.ratchet.XXXXXX")
    printf '%s\n' "$entries" | awk -v heading="$heading" '
      NR == FNR { sub(/\r$/, ""); lines[++total] = $0; existing[$0] = 1; next }
      {
        sub(/\r$/, "")
        if (!($0 in existing) && !($0 in queued)) { queued[$0] = 1; add[++n] = $0 }
      }
      END {
        if (n == 0) exit
        in_q = 0; inserted = 0; blanks = 0; seen_item = 0
        for (i = 1; i <= total; i++) {
          line = lines[i]
          if (!in_q && line == heading) { in_q = 1; blanks = 0; seen_item = 0; print line }
          else if (in_q && line ~ /^[ \t]*$/) { blanks++ }
          else if (in_q && line ~ /^## /) {
            if (seen_item == 0) print ""
            for (j = 1; j <= n; j++) print add[j]
            print ""
            in_q = 0; inserted = 1
            print line
          } else if (in_q) {
            for (b = 0; b < blanks; b++) print ""
            blanks = 0; seen_item = 1
            print line
          } else { print line }
        }
        if (in_q && !inserted) {
          if (seen_item == 0) print ""
          for (j = 1; j <= n; j++) print add[j]
        } else if (!inserted) {
          print ""
          print heading
          print ""
          for (j = 1; j <= n; j++) print add[j]
        }
      }' "$audit_file" - > "$tmp_audit"
    if [ -s "$tmp_audit" ]; then
      mv "$tmp_audit" "$audit_file"
    else
      rm -f "$tmp_audit"
    fi
  }

  local comments_json labels
  comments_json=$(gh api --paginate --slurp "repos/${repo_api}/issues/${issue}/comments") \
    || { echo "ticket: couldn't read the comments of #$issue" >&2; exit 4; }
  labels=$(gh issue view "$issue" ${repo_args[@]+"${repo_args[@]}"} --json labels --jq '.labels[].name') \
    || { echo "ticket: couldn't read the labels of #$issue" >&2; exit 4; }

  local inspect_rc=0 inspect_out
  inspect_out=$(printf '%s' "$comments_json" | python3 "$rollout_py" inspect-close "$issue") || inspect_rc=$?
  if [ "$inspect_rc" -eq 1 ]; then
    echo "ticket: #$issue stays open:" >&2
    printf '%s\n' "$inspect_out" | sed 's/^/  /' >&2
    exit 1
  fi
  if [ "$inspect_rc" -ne 0 ]; then
    exit "$inspect_rc"
  fi
  local ratchet_entries=$inspect_out
  local live_entries
  live_entries=$(COMMENTS_JSON="$comments_json" python3 - "$issue" <<'PY'
import json, os, re, sys
issue = sys.argv[1]
raw = json.loads(os.environ["COMMENTS_JSON"])
comments = []
for item in raw if isinstance(raw, list) else []:
    if isinstance(item, list):
        comments.extend(x for x in item if isinstance(x, dict))
    elif isinstance(item, dict):
        comments.append(item)
seen = set()
fence = re.compile(r"^[ \t]*" + chr(96) * 3)
bullet = re.compile(r"^[ \t]*([-*][ \t]+)?")
for comment in comments:
    body = comment.get("body") or ""
    if not isinstance(body, str):
        continue
    in_fence = False
    for raw_line in body.replace("\r\n", "\n").split("\n"):
        if fence.match(raw_line):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        harvest = bullet.sub("", raw_line).rstrip()
        if harvest.startswith("live-verify: open"):
            entry = f"- #{issue} | {harvest}"
            if entry not in seen:
                seen.add(entry)
                print(entry)
PY
  )

  local step_labels removed ratchet_count=0 live_count=0 project_slug=""
  step_labels=$(printf '%s\n' "$labels" | grep '^runbook:' || true)
  removed=$(printf '%s' "${step_labels:-none}" | tr '\n' ' ')
  if [ -n "$ratchet_entries" ] || [ -n "$live_entries" ]; then
    project_slug=$(resolve_project_slug) || exit 2
  fi
  if [ -n "$ratchet_entries" ]; then
    ratchet_count=$(printf '%s\n' "$ratchet_entries" | wc -l | tr -d '[:space:]')
  fi
  if [ -n "$live_entries" ]; then
    live_count=$(printf '%s\n' "$live_entries" | wc -l | tr -d '[:space:]')
  fi

  if [ "$dry_run" = yes ]; then
    if [ "$ratchet_count" -gt 0 ] || [ "$live_count" -gt 0 ]; then
      echo "would harvest $ratchet_count ratchet entry/entries and $live_count live-verify entry/entries into $OWO_HOME/audits/${project_slug}.md; would close #$issue and remove step labels: $removed"
    else
      echo "would close #$issue and remove step labels: $removed"
    fi
    exit 0
  fi

  python3 "$ownership" verify "$issue" --repo "$repo_api" ${actor_args[@]+"${actor_args[@]}"} >/dev/null

  if [ "$ratchet_count" -gt 0 ]; then
    append_audit_section "$OWO_HOME/audits/${project_slug}.md" "$project_slug" "## Ratchet queue" "$ratchet_entries" \
      || { echo "ticket: couldn't update $OWO_HOME/audits/${project_slug}.md" >&2; exit 2; }
  fi
  if [ "$live_count" -gt 0 ]; then
    append_audit_section "$OWO_HOME/audits/${project_slug}.md" "$project_slug" "## Open live verifications" "$live_entries" \
      || { echo "ticket: couldn't update $OWO_HOME/audits/${project_slug}.md" >&2; exit 2; }
  fi

  gh issue close "$issue" ${repo_args[@]+"${repo_args[@]}"} >/dev/null \
    || { echo "ticket: couldn't close #$issue" >&2; exit 4; }

  local label_failed=""
  if [ -n "$step_labels" ]; then
    local label
    while IFS= read -r label; do
      [ -z "$label" ] && continue
      if ! gh issue edit "$issue" ${repo_args[@]+"${repo_args[@]}"} --remove-label "$label" >/dev/null; then
        echo "ticket: closed #$issue but couldn't remove $label" >&2
        label_failed=yes
      fi
    done <<< "$step_labels"
  fi

  local release_rc=0
  python3 "$ownership" release "$issue" --repo "$repo_api" ${actor_args[@]+"${actor_args[@]}"} >/dev/null || release_rc=$?

  if [ -n "$label_failed" ]; then
    exit 4
  fi
  if [ "$release_rc" -ne 0 ]; then
    exit "$release_rc"
  fi
  echo "closed #$issue; removed step labels: $removed"
}

[ $# -ge 1 ] || usage
subcmd=$1; shift
case "$subcmd" in
  survey|file|claim|handoff|renew|release|verify|who) exec python3 "$ownership" "$subcmd" "$@" ;;
  step) cmd_step "$@" ;;
  tick) cmd_tick "$@" ;;
  block) cmd_block "$@" ;;
  needs-human) cmd_needs_human "$@" ;;
  close) cmd_close "$@" ;;
  ensure-labels) cmd_ensure_labels "$@" ;;
  -h|--help) usage ;;
  *) usage ;;
esac

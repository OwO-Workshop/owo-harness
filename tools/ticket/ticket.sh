#!/usr/bin/env bash
# Mechanical GitHub issue operations for ticket-runbook (claim, step-label
# swap, Rollout checkbox tick, blocked_by link, needs-human, ensure-labels).
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage:
  ticket.sh claim <issue> [--repo <owner/repo>]
  ticket.sh step <issue> <1..13> [--repo <owner/repo>]
  ticket.sh tick <issue> <1..13> [--na <reason>] [--log <message>] [--next <1..13>] [--repo <owner/repo>]
  ticket.sh block <issue> <blocker> [--repo <owner/repo>]
  ticket.sh needs-human <issue> <message> [--repo <owner/repo>]
  ticket.sh ensure-labels [--repo <owner/repo>]
EOF
  exit 2
}

validate_issue() {
  local val=$1 label=${2:-issue}
  case "$val" in
    ''|0|*[!0-9]*) echo "ticket: $label must be a positive integer, got '$val'" >&2; exit 2 ;;
  esac
}

validate_step() {
  local val=$1
  case "$val" in
    1|2|3|4|5|6|7|8|9|10|11|12|13) ;;
    *) echo "ticket: step must be 1..13, got '$val'" >&2; exit 2 ;;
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
    1) echo "runbook:01-plan" ;;
    2) echo "runbook:02-workspace" ;;
    3) echo "runbook:03-implement" ;;
    4) echo "runbook:04-reviews" ;;
    5) echo "runbook:05-cleanup" ;;
    6) echo "runbook:06-test" ;;
    7) echo "runbook:07-pr" ;;
    8) echo "runbook:08-sign-off" ;;
    9) echo "runbook:09-deploy" ;;
    10) echo "runbook:10-monitor" ;;
    11) echo "runbook:11-teardown" ;;
    12) echo "runbook:12-comment-cleanup" ;;
    13) echo "runbook:13-human-review" ;;
    *) echo "ticket: step must be 1..13, got '$1'" >&2; exit 2 ;;
  esac
}

repo_args=()
repo_api="{owner}/{repo}"

set_repo() {
  validate_repo "$1"
  repo_args=(-R "$1")
  repo_api="$1"
}

swap_step_label() {
  local issue=$1 step=$2 target labels label has_target=no
  local edit_args=()
  target=$(step_label "$step")
  labels=$(gh issue view "$issue" ${repo_args[@]+"${repo_args[@]}"} --json labels --jq '.labels[].name') \
    || { echo "ticket: couldn't read labels of #$issue" >&2; exit 2; }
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
    || { echo "ticket: couldn't update step label on #$issue" >&2; exit 2; }
  echo "#$issue -> $target"
}

cmd_claim() {
  [ $# -ge 1 ] || usage
  local issue=$1; shift
  validate_issue "$issue"
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) [ $# -ge 2 ] || usage; set_repo "$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  gh issue edit "$issue" ${repo_args[@]+"${repo_args[@]}"} --add-assignee @me --add-label runbook:01-plan >/dev/null \
    || { echo "ticket: couldn't claim #$issue" >&2; exit 2; }
  echo "claimed #$issue (runbook:01-plan)"
}

cmd_step() {
  [ $# -ge 2 ] || usage
  local issue=$1 step=$2; shift 2
  validate_issue "$issue"
  validate_step "$step"
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) [ $# -ge 2 ] || usage; set_repo "$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  swap_step_label "$issue" "$step"
}

cmd_tick() {
  [ $# -ge 2 ] || usage
  local issue=$1 step=$2; shift 2
  validate_issue "$issue"
  validate_step "$step"
  local na_reason="" has_na=no log_msg="" has_log=no next_step=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --na)
        [ $# -ge 2 ] || usage
        [ -n "$2" ] || { echo "ticket: --na requires a non-empty reason" >&2; exit 2; }
        has_na=yes; na_reason=$2; shift 2
        ;;
      --log)
        [ $# -ge 2 ] || usage
        [ -n "$2" ] || { echo "ticket: --log requires a non-empty message" >&2; exit 2; }
        has_log=yes; log_msg=$2; shift 2
        ;;
      --next)
        [ $# -ge 2 ] || usage
        validate_step "$2"
        next_step=$2; shift 2
        ;;
      --repo)
        [ $# -ge 2 ] || usage
        set_repo "$2"; shift 2
        ;;
      *) usage ;;
    esac
  done

  local comments_json
  comments_json=$(gh api --paginate --slurp "repos/${repo_api}/issues/${issue}/comments") \
    || { echo "ticket: couldn't read comments of #$issue" >&2; exit 2; }

  local updated_out comment_id new_body py_rc=0 py_script
  py_script=$(cat <<'PY'
import json
import re
import sys

issue, step, has_na, na_reason = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]

try:
    raw = json.load(sys.stdin)
except json.JSONDecodeError as err:
    sys.stderr.write(f"ticket: invalid comments JSON for #{issue}: {err}\n")
    sys.exit(2)

comments = []
if isinstance(raw, list):
    for item in raw:
        if isinstance(item, list):
            comments.extend(item)
        elif isinstance(item, dict):
            comments.append(item)

step_re = re.compile(rf"^([ \t]*- \[)[ xX-](\][ \t]*{re.escape(step)}(?![0-9]).*)$")
rollout_comment = None

for comment in comments:
    body = comment.get("body") or ""
    lines = body.replace("\r\n", "\n").split("\n")
    if any(re.match(r"^## Rollout[ \t]*$", line) for line in lines):
        rollout_comment = (comment.get("id"), lines)
        break

if rollout_comment is None:
    sys.stderr.write(f"ticket: no ## Rollout checklist found on #{issue}\n")
    sys.exit(1)

cid, lines = rollout_comment
if not isinstance(cid, int) or cid <= 0:
    sys.stderr.write(f"ticket: invalid Rollout comment id on #{issue}: {cid!r}\n")
    sys.exit(2)

in_rollout = False
matched = False
mark = "-" if has_na == "yes" else "x"

for idx, line in enumerate(lines):
    if re.match(r"^## ", line):
        in_rollout = bool(re.match(r"^## Rollout[ \t]*$", line))
        continue
    if in_rollout:
        m = step_re.match(line)
        if m:
            suffix = m.group(2)
            if has_na == "yes" and "(n/a:" not in suffix:
                suffix = f"{suffix} (n/a: {na_reason})"
            lines[idx] = f"{m.group(1)}{mark}{suffix}"
            matched = True
            break

if not matched:
    sys.stderr.write(f"ticket: step {step} not found in ## Rollout on #{issue}\n")
    sys.exit(1)

sys.stdout.write(f"{cid}\n" + "\n".join(lines))
PY
  )
  set +e
  updated_out=$(printf '%s' "$comments_json" | python3 -c "$py_script" "$issue" "$step" "$has_na" "$na_reason")
  py_rc=$?
  set -e
  if [ "$py_rc" -ne 0 ]; then
    exit "$py_rc"
  fi

  comment_id=${updated_out%%$'\n'*}
  new_body=${updated_out#*$'\n'}
  case "$comment_id" in
    ''|*[!0-9]*) echo "ticket: invalid comment id '$comment_id'" >&2; exit 2 ;;
  esac

  printf '%s' "$new_body" | gh api -X PATCH "repos/${repo_api}/issues/comments/${comment_id}" -F "body=@-" >/dev/null \
    || { echo "ticket: couldn't patch Rollout comment $comment_id on #$issue" >&2; exit 2; }

  if [ "$has_log" = yes ]; then
    local today
    today=$(date +%Y-%m-%d)
    gh issue comment "$issue" ${repo_args[@]+"${repo_args[@]}"} --body "${today} step ${step}: ${log_msg}" >/dev/null \
      || { echo "ticket: ticked step $step but couldn't post log comment on #$issue" >&2; exit 2; }
  fi

  if [ -n "$next_step" ]; then
    swap_step_label "$issue" "$next_step" >/dev/null
  fi

  if [ "$has_na" = yes ]; then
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
      *) usage ;;
    esac
  done
  local blocker_id
  blocker_id=$(gh api "repos/${repo_api}/issues/${blocker}" --jq .id) \
    || { echo "ticket: couldn't resolve database id for #$blocker" >&2; exit 2; }
  case "$blocker_id" in
    ''|0|*[!0-9]*) echo "ticket: invalid blocker database id '$blocker_id'" >&2; exit 2 ;;
  esac
  gh api -X POST "repos/${repo_api}/issues/${issue}/dependencies/blocked_by" -F "issue_id=${blocker_id}" >/dev/null \
    || { echo "ticket: couldn't link #$issue blocked_by #$blocker" >&2; exit 2; }
  echo "linked #$issue blocked_by #$blocker (id $blocker_id)"
}

cmd_needs_human() {
  [ $# -ge 2 ] || usage
  local issue=$1 message=$2; shift 2
  validate_issue "$issue"
  [ -n "$message" ] || { echo "ticket: needs-human requires a non-empty message" >&2; exit 2; }
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) [ $# -ge 2 ] || usage; set_repo "$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  local labels edit_args=(--add-label ready-for-human)
  labels=$(gh issue view "$issue" ${repo_args[@]+"${repo_args[@]}"} --json labels --jq '.labels[].name') \
    || { echo "ticket: couldn't read labels of #$issue" >&2; exit 2; }
  if printf '%s\n' "$labels" | grep -qxF "ready-for-agent"; then
    edit_args=(--remove-label ready-for-agent --add-label ready-for-human)
  fi
  gh issue edit "$issue" ${repo_args[@]+"${repo_args[@]}"} "${edit_args[@]}" >/dev/null \
    || { echo "ticket: couldn't swap labels on #$issue" >&2; exit 2; }
  gh issue comment "$issue" ${repo_args[@]+"${repo_args[@]}"} --body "**Needs human:** ${message}" >/dev/null \
    || { echo "ticket: swapped labels but couldn't post needs-human comment on #$issue" >&2; exit 2; }
  echo "flagged #$issue needs-human"
}

cmd_ensure_labels() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) [ $# -ge 2 ] || usage; set_repo "$2"; shift 2 ;;
      *) usage ;;
    esac
  done
  local n label
  for n in 1 2 3 4 5 6 7 8 9 10 11 12 13; do
    label=$(step_label "$n")
    gh label create "$label" ${repo_args[@]+"${repo_args[@]}"} --force >/dev/null \
      || { echo "ticket: couldn't create label $label" >&2; exit 2; }
  done
  for label in ready-for-agent ready-for-human; do
    gh label create "$label" ${repo_args[@]+"${repo_args[@]}"} --force >/dev/null \
      || { echo "ticket: couldn't create label $label" >&2; exit 2; }
  done
  echo "ensured 15 runbook/triage labels"
}

[ $# -ge 1 ] || usage
subcmd=$1; shift
case "$subcmd" in
  claim) cmd_claim "$@" ;;
  step) cmd_step "$@" ;;
  tick) cmd_tick "$@" ;;
  block) cmd_block "$@" ;;
  needs-human) cmd_needs_human "$@" ;;
  ensure-labels) cmd_ensure_labels "$@" ;;
  -h|--help) usage ;;
  *) usage ;;
esac

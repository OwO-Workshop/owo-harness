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
  ticket.sh file --title <title> --body <body> [--repo <owner/repo>]
  ticket.sh claim <issue> [--ttl <5..480>] [--human] [--actor <id>] [--driver <id>] [--force --reason <why>] [--adopt-existing] [--json] [--repo <owner/repo>]
  ticket.sh handoff <issue> --driver <id> --to <actor> --reason <why> [--ttl <5..480>] [--json] [--repo <owner/repo>]
  ticket.sh renew <issue> [--ttl <5..480>] [--actor <id>] [--json] [--repo <owner/repo>]
  ticket.sh release <issue> [--actor <id>] [--force --reason <why>] [--json] [--repo <owner/repo>]
  ticket.sh verify <issue> [--actor <id>] [--json] [--repo <owner/repo>]
  ticket.sh who [<issue>] [--gc] [--json] [--repo <owner/repo>]
  ticket.sh step <issue> <1..13> [--actor <id>] [--ttl <5..480>] [--repo <owner/repo>]
  ticket.sh tick <issue> <1..13> [--na <reason>] [--log <message>] [--next <1..13>] [--actor <id>] [--ttl <5..480>] [--repo <owner/repo>]
  ticket.sh block <issue> <blocker> [--actor <id>] [--repo <owner/repo>]
  ticket.sh needs-human <issue> <message> [--actor <id>] [--repo <owner/repo>]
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

ownership="$(cd "$(dirname "$0")" && pwd)/ownership.py"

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

  local updated_out comment_id new_body py_script
  py_script=$(cat <<'PY'
import json
import re
import sys

issue, step, na_reason = sys.argv[1], sys.argv[2], sys.argv[3]

try:
    raw = json.load(sys.stdin)
except json.JSONDecodeError as err:
    sys.stderr.write(f"ticket: invalid comments JSON for #{issue}: {err}\n")
    sys.exit(4)

if not isinstance(raw, list):
    sys.stderr.write(f"ticket: expected JSON list of comments for #{issue}\n")
    sys.exit(4)

comments = []
for item in raw:
    if isinstance(item, list):
        for entry in item:
            if not isinstance(entry, dict):
                sys.stderr.write(f"ticket: invalid comment entry for #{issue}\n")
                sys.exit(4)
            comments.append(entry)
    elif isinstance(item, dict):
        comments.append(item)
    else:
        sys.stderr.write(f"ticket: invalid comment entry for #{issue}\n")
        sys.exit(4)

step_re = re.compile(rf"^([ \t]*- \[)[ xX-](\][ \t]*{re.escape(step)}(?![0-9]).*)$")
na_suffix_re = re.compile(r"[ \t]+\(n/a:.*\)$")
rollout_comment = None

for comment in comments:
    body = comment.get("body")
    if body is None:
        body = ""
    if not isinstance(body, str):
        sys.stderr.write(f"ticket: non-string comment body on #{issue}\n")
        sys.exit(4)
    lines = body.replace("\r\n", "\n").split("\n")
    in_fence = False
    for line in lines:
        if re.match(r"^[ \t]*```", line):
            in_fence = not in_fence
            continue
        if not in_fence and re.match(r"^## Rollout", line):
            rollout_comment = (comment.get("id"), lines)
            break
    if rollout_comment is not None:
        break

if rollout_comment is None:
    sys.stderr.write(f"ticket: no ## Rollout checklist found on #{issue}\n")
    sys.exit(1)

cid, lines = rollout_comment
if isinstance(cid, bool) or not isinstance(cid, int) or cid <= 0:
    sys.stderr.write(f"ticket: invalid Rollout comment id on #{issue}: {cid!r}\n")
    sys.exit(4)

in_rollout = False
in_fence = False
matched = False
mark = "-" if na_reason else "x"

for idx, line in enumerate(lines):
    if re.match(r"^[ \t]*```", line):
        in_fence = not in_fence
        continue
    if in_fence:
        continue
    if re.match(r"^## ", line):
        in_rollout = bool(re.match(r"^## Rollout", line))
        continue
    if in_rollout:
        m = step_re.match(line)
        if m:
            suffix = na_suffix_re.sub("", m.group(2))
            if na_reason:
                suffix = f"{suffix} (n/a: {na_reason})"
            lines[idx] = f"{m.group(1)}{mark}{suffix}"
            matched = True
            break

if not matched:
    sys.stderr.write(f"ticket: step {step} not found in ## Rollout on #{issue}\n")
    sys.exit(1)

# Trailing 'X' sentinel preserves trailing newlines across bash $() capture.
sys.stdout.write(f"{cid}\n" + "\n".join(lines) + "X")
PY
  )
  updated_out=$(printf '%s' "$comments_json" | python3 -c "$py_script" "$issue" "$step" "$na_reason") || exit $?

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
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) [ $# -ge 2 ] || usage; set_repo "$2"; shift 2 ;;
      --actor) [ $# -ge 2 ] || usage; actor_args=(--actor "$2"); shift 2 ;;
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
  gh issue edit "$issue" ${repo_args[@]+"${repo_args[@]}"} "${edit_args[@]}" >/dev/null \
    || { echo "ticket: couldn't swap labels on #$issue" >&2; exit 4; }
  gh issue comment "$issue" ${repo_args[@]+"${repo_args[@]}"} --body "**Needs human:** ${message}" >/dev/null \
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

[ $# -ge 1 ] || usage
subcmd=$1; shift
case "$subcmd" in
  survey|file|claim|handoff|renew|release|verify|who) exec python3 "$ownership" "$subcmd" "$@" ;;
  step) cmd_step "$@" ;;
  tick) cmd_tick "$@" ;;
  block) cmd_block "$@" ;;
  needs-human) cmd_needs_human "$@" ;;
  ensure-labels) cmd_ensure_labels "$@" ;;
  -h|--help) usage ;;
  *) usage ;;
esac

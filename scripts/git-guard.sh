#!/bin/bash
# PreToolUse guard enforcing RULE-033 (<handle>/<slug> branches), RULE-035 (no direct commit/push to main/master),
# ticket-close.sh for runbook:* issues, and Refs #<n> for PR autoclose keywords. Supports Claude Code ("claude") and Antigravity ("agy") payloads.
# Fails closed on malformed JSON or errors; exits 0 with zero stdout when allowed (zero-token hot path).
set -euo pipefail

explicit_mode=""
if [ "$#" -gt 1 ]; then
    echo "git-guard.sh: usage: git-guard.sh [claude|agy]" >&2
    exit 2
elif [ "$#" -eq 1 ]; then
    case "$1" in
        claude|agy)
            explicit_mode="$1"
            ;;
        *)
            echo "git-guard.sh: invalid mode '$1' (expected claude or agy)" >&2
            exit 2
            ;;
    esac
fi

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
default_root="$(CDPATH='' cd -- "$script_dir/.." && pwd)"

if [ -f "$default_root/tools/lib/owo-home.sh" ]; then
    # shellcheck disable=SC1091
    . "$default_root/tools/lib/owo-home.sh" || OWO_HOME="${OWO_HOME:-}"
fi

export PYTHONDONTWRITEBYTECODE=1
exec python3 -B "$script_dir/lib/git_guard.py" "$explicit_mode" "${OWO_HOME:-}"

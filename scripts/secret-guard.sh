#!/bin/bash
# PreToolUse guard enforcing RULE-036 (never see a key) and RULE-039 (read-only reference repos + plugin root).
# Supports both Claude Code ("claude") and Antigravity ("agy") payloads; fails closed on malformed JSON or errors.
set -euo pipefail

explicit_mode=""
if [ "$#" -gt 1 ]; then
    echo "secret-guard.sh: usage: secret-guard.sh [claude|agy]" >&2
    exit 2
elif [ "$#" -eq 1 ]; then
    case "$1" in
        claude|agy)
            explicit_mode="$1"
            ;;
        *)
            echo "secret-guard.sh: invalid mode '$1' (expected claude or agy)" >&2
            exit 2
            ;;
    esac
fi

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
default_root="$(CDPATH='' cd -- "$script_dir/.." && pwd)"
plugin_root="${CLAUDE_PLUGIN_ROOT:-${CODEX_PLUGIN_ROOT:-${PLUGIN_ROOT:-$default_root}}}"
while [ "${#plugin_root}" -gt 1 ] && [ "${plugin_root%"/"}" != "$plugin_root" ]; do
    plugin_root="${plugin_root%/}"
done

if [ -f "$default_root/tools/lib/owo-home.sh" ]; then
    # shellcheck disable=SC1091
    . "$default_root/tools/lib/owo-home.sh" || OWO_HOME="${OWO_HOME:-}"
fi

export PYTHONDONTWRITEBYTECODE=1
exec python3 -B "$script_dir/lib/secret_guard.py" "$explicit_mode" "$plugin_root" "${OWO_HOME:-}"

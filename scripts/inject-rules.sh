#!/bin/bash
# Injects expanded rules/AGENTS.md into Claude/Codex SessionStart or SubagentStart hooks.
# Asserts the expanded payload stays strictly under 9800 characters and fails closed on symlinks.
set -euo pipefail

if [ "$#" -ne 1 ]; then
    echo "inject-rules.sh: usage: inject-rules.sh <SessionStart|SubagentStart>" >&2
    exit 2
fi

event_name="$1"
case "$event_name" in
    SessionStart|SubagentStart)
        ;;
    *)
        echo "inject-rules.sh: invalid hook event '$event_name' (expected SessionStart or SubagentStart)" >&2
        exit 2
        ;;
esac

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
default_root="$(CDPATH='' cd -- "$script_dir/.." && pwd)"
plugin_root="${CLAUDE_PLUGIN_ROOT:-${CODEX_PLUGIN_ROOT:-${PLUGIN_ROOT:-$default_root}}}"
while [ "${#plugin_root}" -gt 1 ] && [ "${plugin_root%"/"}" != "$plugin_root" ]; do
    plugin_root="${plugin_root%/}"
done

exec python3 "$script_dir/lib/inject_rules.py" "$event_name" "$plugin_root"

#!/bin/bash
# Injects expanded rules/AGENTS.md into Claude/Codex SessionStart or SubagentStart hooks.
# Asserts the expanded payload stays strictly under 9800 characters.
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
plugin_root="${CLAUDE_PLUGIN_ROOT:-${PLUGIN_ROOT:-$default_root}}"
while [ "${#plugin_root}" -gt 1 ] && [ "${plugin_root%"/"}" != "$plugin_root" ]; do
    plugin_root="${plugin_root%/}"
done

exec python3 - "$event_name" "$plugin_root" <<'PY'
import json
import os
import re
import sys

MAX_EXPANDED_CHARS = 9800
WORKFLOW_SECTION_RE = re.compile(r"(?ms)^## Workflow[ \t]*(?:\n|\Z).*?(?=^#{1,2} |\Z)")


def strip_driver_workflow(text: str) -> str:
    stripped = WORKFLOW_SECTION_RE.sub("", text)
    return re.sub(r"\n{3,}", "\n\n", stripped)


event_name = sys.argv[1]
plugin_root = sys.argv[2]
rules_path = os.path.join(plugin_root, "rules", "AGENTS.md")

try:
    with open(rules_path, "r", encoding="utf-8") as fh:
        raw_rules = fh.read()
except (OSError, UnicodeDecodeError) as exc:
    sys.stderr.write(f"inject-rules.sh: failed to read {rules_path}: {exc}\n")
    sys.exit(1)

selected_rules = strip_driver_workflow(raw_rules) if event_name == "SubagentStart" else raw_rules
expanded_rules = selected_rules.replace("__PLUGIN_ROOT__", plugin_root)
if len(expanded_rules) >= MAX_EXPANDED_CHARS:
    sys.stderr.write(
        f"inject-rules.sh: expanded {rules_path} is {len(expanded_rules)} chars "
        f"(must be < {MAX_EXPANDED_CHARS} chars)\n"
    )
    sys.exit(1)

payload = {
    "hookSpecificOutput": {
        "hookEventName": event_name,
        "additionalContext": expanded_rules,
    }
}
sys.stdout.write(json.dumps(payload, separators=(",", ":")) + "\n")
PY

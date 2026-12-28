#!/usr/bin/env python3
"""Expand rules/AGENTS.md for Claude/Codex SessionStart or SubagentStart hooks. """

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

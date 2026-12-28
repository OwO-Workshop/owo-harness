#!/usr/bin/env python3
"""Expand rules/AGENTS.md for Claude/Codex SessionStart or SubagentStart hooks. """

import errno
import json
import os
import re
import stat
import sys

MAX_EXPANDED_CHARS = 9800
WORKFLOW_SECTION_RE = re.compile(r"(?ms)^## Workflow[ \t]*(?:\n|\Z).*?(?=^#{1,2} |\Z)")


def fail(msg: str) -> None:
    sys.stderr.write(f"inject-rules.sh: {msg}\n")
    sys.exit(1)


def strip_driver_workflow(text: str) -> str:
    stripped = WORKFLOW_SECTION_RE.sub("", text)
    return re.sub(r"\n{3,}", "\n\n", stripped)


def read_rules(plugin_root: str) -> tuple[str, str]:
    rules_dir = os.path.join(plugin_root, "rules")
    rules_path = os.path.join(rules_dir, "AGENTS.md")
    dir_fd = fd = -1
    try:
        dir_fd = os.open(rules_dir, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        fd = os.open("AGENTS.md", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dir_fd)
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            fail(f"refusing non-regular rules file: {rules_path}")
        with os.fdopen(fd, "r", encoding="utf-8", closefd=False) as fh:
            return rules_path, fh.read()
    except (OSError, UnicodeDecodeError) as exc:
        if isinstance(exc, OSError) and (
            exc.errno in (errno.ELOOP, getattr(errno, "EMLINK", errno.ELOOP))
            or (exc.errno == errno.ENOTDIR and os.path.islink(rules_dir))
        ):
            fail(f"refusing symlinked rules path: {rules_path}")
        fail(f"failed to read {rules_path}: {exc}")
    finally:
        for open_fd in (fd, dir_fd):
            if open_fd >= 0:
                os.close(open_fd)
    raise AssertionError("unreachable")


event_name = sys.argv[1]
plugin_root = sys.argv[2]
rules_path, raw_rules = read_rules(plugin_root)

selected_rules = strip_driver_workflow(raw_rules) if event_name == "SubagentStart" else raw_rules
expanded_rules = selected_rules.replace("__PLUGIN_ROOT__", plugin_root)
if not expanded_rules.strip():
    fail(f"expanded {rules_path} is empty")
if "__PLUGIN_ROOT__" in expanded_rules:
    fail(f"unexpanded __PLUGIN_ROOT__ placeholder in {rules_path}")
if len(expanded_rules) >= MAX_EXPANDED_CHARS:
    fail(
        f"expanded {rules_path} is {len(expanded_rules)} chars "
        f"(must be < {MAX_EXPANDED_CHARS} chars)"
    )

payload = {
    "hookSpecificOutput": {
        "hookEventName": event_name,
        "additionalContext": expanded_rules,
    }
}
sys.stdout.write(json.dumps(payload, separators=(",", ":")) + "\n")

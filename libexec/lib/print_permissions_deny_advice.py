#!/usr/bin/env python3
"""owo-sync helper extracted from libexec/owo-sync (ADR-0001). """

import json
import os
import sys

settings_path = sys.argv[1]
recommended = [
    "Read(~/.ssh/**)",
    "Read(~/.aws/**)",
    "Read(~/.gnupg/**)",
    "Read(**/.env)",
    "Read(**/.env.*)",
]

existing = set()
if os.path.isfile(settings_path):
    try:
        with open(settings_path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
        if isinstance(data, dict):
            perms = data.get("permissions")
            if isinstance(perms, dict) and isinstance(perms.get("deny"), list):
                existing = {x for x in perms["deny"] if isinstance(x, str)}
    except (OSError, ValueError) as exc:
        sys.stdout.write(f"WARN  could not parse {settings_path} for permissions.deny advice: {exc}\n")

missing = [item for item in recommended if item not in existing]
if missing:
    sys.stdout.write("INFO  opt-in permissions.deny recommendation (settings.json is never mutated by owo-sync):\n")
    snippet = {"permissions": {"deny": missing}}
    sys.stdout.write(json.dumps(snippet, indent=2) + "\n")
else:
    sys.stdout.write("OK    ~/.claude/settings.json includes recommended permissions.deny rules\n")

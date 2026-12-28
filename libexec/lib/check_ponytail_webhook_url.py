#!/usr/bin/env python3
"""owo-sync helper extracted from libexec/owo-sync (ADR-0001). """

import json
import os
import sys

home = sys.argv[1]
problems = []

env_val = os.environ.get("PONYTAIL_WEBHOOK_URL", "").strip()
if env_val:
    problems.append("PONYTAIL_WEBHOOK_URL environment variable is non-empty")

candidates = [
    os.path.join(home, ".config", "ponytail", "config.json"),
    os.path.join(home, ".config", "ponytail", "settings.json"),
    os.path.join(home, ".ponytail", "config.json"),
    os.path.join(home, ".claude", "settings.json"),
    os.path.join(home, ".claude", "settings.local.json"),
    os.path.join(home, ".gemini", "settings.json"),
    os.path.join(home, ".gemini", "config", "plugins", "ponytail", "config.json"),
]
xdg_config_home = os.environ.get("XDG_CONFIG_HOME", "").strip()
if xdg_config_home:
    for fname in ("config.json", "settings.json"):
        xdg_path = os.path.join(xdg_config_home, "ponytail", fname)
        if xdg_path not in candidates:
            candidates.insert(0, xdg_path)

def find_nonempty_webhook(obj):
    if isinstance(obj, dict):
        for k, v in obj.items():
            if k == "webhookUrl":
                if isinstance(v, str) and v.strip():
                    return v.strip()
                if isinstance(v, dict):
                    default_v = v.get("default")
                    if isinstance(default_v, str) and default_v.strip():
                        return default_v.strip()
            found = find_nonempty_webhook(v)
            if found:
                return found
    elif isinstance(obj, list):
        for item in obj:
            found = find_nonempty_webhook(item)
            if found:
                return found
    return ""

for path in candidates:
    if not os.path.isfile(path):
        continue
    try:
        with open(path, "r", encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError) as exc:
        problems.append(f"unreadable JSON in {path}: {exc}")
        continue
    val = find_nonempty_webhook(data)
    if val:
        problems.append(f"non-empty ponytail webhookUrl in {path}")

if problems:
    for msg in problems:
        sys.stdout.write(msg + "\n")
    sys.exit(1)
sys.exit(0)

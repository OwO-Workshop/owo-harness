#!/usr/bin/env python3
"""owo-sync helper extracted from libexec/owo-sync (ADR-0001). """

import json
import sys

path = sys.argv[1]
try:
    with open(path, "r", encoding="utf-8") as fh:
        data = json.load(fh)
except (OSError, ValueError) as exc:
    sys.stderr.write(f"owo-sync: error: failed to parse {path}: {exc}\n")
    sys.exit(1)

plugin_ids = []
plugins = data.get("plugins") if isinstance(data, dict) else None
if isinstance(plugins, dict):
    plugin_ids = [k for k in plugins.keys() if isinstance(k, str)]
elif isinstance(plugins, list):
    for item in plugins:
        if isinstance(item, str):
            plugin_ids.append(item)
        elif isinstance(item, dict):
            pid = item.get("id") or item.get("name")
            if isinstance(pid, str):
                plugin_ids.append(pid)

standalone_exact = {"ponytail@ponytail", "mattpocock-skills@mattpocock"}
managed_names = {"ponytail", "mattpocock-skills"}

found = []
for pid in sorted(set(plugin_ids)):
    if pid in standalone_exact:
        found.append(pid)
    elif "@" in pid:
        pname, mkt = pid.split("@", 1)
        if pname in managed_names and mkt != "owo-harness":
            found.append(pid)

for pid in found:
    sys.stdout.write(pid + "\n")

#!/usr/bin/env python3
"""owo-sync helper extracted from libexec/owo-sync (ADR-0001). """

import sys

agents_path, plugin_root = sys.argv[1:3]
try:
    with open(agents_path, "r", encoding="utf-8") as fh:
        content = fh.read()
except OSError as exc:
    sys.stderr.write(f"owo-sync: error: failed to read {agents_path}: {exc}\n")
    sys.exit(1)

expanded = content.replace("__PLUGIN_ROOT__", plugin_root)
encoded = expanded.encode("utf-8")
if len(encoded) >= 24000:
    sys.stderr.write(
        f"owo-sync: error: expanded {agents_path} is {len(encoded)} bytes (must be < 24000 bytes)\n"
    )
    sys.exit(1)

try:
    with open(agents_path, "wb") as fh:
        fh.write(encoded)
except OSError as exc:
    sys.stderr.write(f"owo-sync: error: failed to write {agents_path}: {exc}\n")
    sys.exit(1)

#!/usr/bin/env python3
"""owo-sync helper extracted from libexec/owo-sync (ADR-0001). """

import re
import sys

raw_map, name, slug = sys.argv[1:4]
entries = {}
for item in re.split(r"[,;\n]+", raw_map):
    item = item.strip()
    if not item:
        continue
    if "=" not in item:
        sys.stderr.write(f"owo-sync: error: malformed OWO_SYNC_UPSTREAM_MAP entry: {item!r}\n")
        sys.exit(1)
    k, v = item.split("=", 1)
    entries[k.strip()] = v.strip()

if name in entries:
    sys.stdout.write(entries[name])
elif slug in entries:
    sys.stdout.write(entries[slug])

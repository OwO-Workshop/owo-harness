#!/usr/bin/env python3
"""owo-sync helper extracted from libexec/owo-sync (ADR-0001). """

import json
import re
import sys

src_path, dst_path, updates_raw = sys.argv[1:4]
sha_re = re.compile(r"^[0-9a-fA-F]{40}$")

updates = {}
for line in updates_raw.splitlines():
    line = line.strip()
    if not line:
        continue
    name, new_sha = line.split("\t", 1)
    if not sha_re.match(new_sha):
        sys.stderr.write(f"owo-sync: error: invalid new sha for {name}: {new_sha!r}\n")
        sys.exit(1)
    updates[name] = new_sha

try:
    with open(src_path, "r", encoding="utf-8") as fh:
        data = json.load(fh)
except (OSError, ValueError) as exc:
    sys.stderr.write(f"owo-sync: error: failed to parse {src_path}: {exc}\n")
    sys.exit(1)

applied = 0
for entry in data.get("plugins", []):
    if not isinstance(entry, dict):
        continue
    name = entry.get("name")
    if name in updates and isinstance(entry.get("source"), dict):
        entry["source"]["sha"] = updates[name]
        applied += 1

if applied != len(updates):
    sys.stderr.write(f"owo-sync: error: expected to update {len(updates)} plugin(s), updated {applied}\n")
    sys.exit(1)

try:
    with open(dst_path, "w", encoding="utf-8") as fh:
        json.dump(data, fh, indent=2)
        fh.write("\n")
except OSError as exc:
    sys.stderr.write(f"owo-sync: error: failed to write {dst_path}: {exc}\n")
    sys.exit(1)

#!/usr/bin/env python3
"""owo-sync helper extracted from libexec/owo-sync (ADR-0001). """

import json
import sys

src_path, dst_path = sys.argv[1:3]
try:
    with open(src_path, "r", encoding="utf-8") as fh:
        data = json.load(fh)
except (OSError, json.JSONDecodeError) as exc:
    sys.stderr.write(f"owo-sync: error: failed to read {src_path}: {exc}\n")
    sys.exit(1)

if not isinstance(data, dict):
    sys.stderr.write(f"owo-sync: error: {src_path} must be a JSON object\n")
    sys.exit(1)

out = {}
for key in ("name", "version", "description", "skills", "agents", "rules", "logo"):
    if key in data and data[key] is not None:
        out[key] = data[key]

author = data.get("author")
if isinstance(author, dict):
    author_name = author.get("name")
    if isinstance(author_name, str) and author_name:
        out["author"] = author_name
elif isinstance(author, str) and author:
    out["author"] = author

try:
    with open(dst_path, "w", encoding="utf-8") as fh:
        json.dump(out, fh, indent=2, sort_keys=True)
        fh.write("\n")
except OSError as exc:
    sys.stderr.write(f"owo-sync: error: failed to write {dst_path}: {exc}\n")
    sys.exit(1)

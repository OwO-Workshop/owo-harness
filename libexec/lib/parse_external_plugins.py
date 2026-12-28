#!/usr/bin/env python3
"""owo-sync helper extracted from libexec/owo-sync (ADR-0001). """

import json
import re
import sys

path = sys.argv[1]
try:
    with open(path, "r", encoding="utf-8") as fh:
        data = json.load(fh)
except (OSError, ValueError) as exc:
    sys.stderr.write(f"owo-sync: error: failed to parse {path}: {exc}\n")
    sys.exit(1)

if not isinstance(data, dict) or not isinstance(data.get("plugins"), list):
    sys.stderr.write(f"owo-sync: error: invalid marketplace schema in {path}: missing plugins list\n")
    sys.exit(1)

name_re = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
repo_re = re.compile(r"^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$")
sha_re = re.compile(r"^[0-9a-fA-F]{40}$")

for entry in data["plugins"]:
    if not isinstance(entry, dict):
        continue
    src = entry.get("source")
    if not isinstance(src, dict) or src.get("source") != "github":
        continue
    name = entry.get("name", "")
    repo = src.get("repo", "")
    ref = src.get("ref", "")
    sha = src.get("sha", "")
    if not isinstance(name, str) or not name_re.match(name):
        sys.stderr.write(f"owo-sync: error: invalid plugin name in {path}: {name!r}\n")
        sys.exit(1)
    if not isinstance(repo, str) or not repo_re.match(repo):
        sys.stderr.write(f"owo-sync: error: invalid github repo for {name}: {repo!r}\n")
        sys.exit(1)
    if not isinstance(ref, str) or not ref or ref.startswith("-") or any(c.isspace() for c in ref):
        sys.stderr.write(f"owo-sync: error: invalid git ref for {name}: {ref!r}\n")
        sys.exit(1)
    if not isinstance(sha, str) or not sha_re.match(sha):
        sys.stderr.write(f"owo-sync: error: invalid 40-char sha for {name}: {sha!r}\n")
        sys.exit(1)
    sys.stdout.write(f"{name}\t{repo}\t{ref}\t{sha}\n")

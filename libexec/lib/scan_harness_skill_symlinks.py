#!/usr/bin/env python3
"""owo-sync helper extracted from libexec/owo-sync (ADR-0001). """

import os
import sys
from pathlib import Path

skills_dir, owo_home, repo_dir, mode, backup_tsv = sys.argv[1:6]

def is_under(path_str, prefix_str):
    if not path_str or not prefix_str:
        return False
    try:
        common = os.path.commonpath([path_str, prefix_str])
    except ValueError:
        return False
    return common == prefix_str and path_str != prefix_str

def has_segment_pair(path_str, first, second):
    parts = Path(path_str).parts
    for i in range(len(parts) - 2):
        if parts[i] == first and parts[i + 1] == second:
            return True
    return False

prefixes = []
for base in (os.path.join(owo_home, "harness", "skills"), os.path.join(repo_dir, "skills")):
    if not base:
        continue
    norm = os.path.normpath(base)
    real = os.path.realpath(base)
    for p in (norm, real):
        if p and p not in prefixes:
            prefixes.append(p)

def matches_harness_skill(entry_path, raw_target):
    unresolved = os.path.normpath(
        raw_target if os.path.isabs(raw_target) else os.path.join(os.path.dirname(entry_path), raw_target)
    )
    resolved = os.path.realpath(entry_path)
    for candidate in (unresolved, resolved):
        if any(is_under(candidate, pref) for pref in prefixes):
            return True
        if has_segment_pair(candidate, "harness", "skills"):
            return True
        if has_segment_pair(candidate, "owo-harness", "skills"):
            return True
    return False

try:
    entries = sorted(os.listdir(skills_dir))
except OSError as exc:
    sys.stderr.write(f"owo-sync: error: failed to list {skills_dir}: {exc}\n")
    sys.exit(1)

for name in entries:
    entry_path = os.path.join(skills_dir, name)
    if not os.path.islink(entry_path):
        continue
    try:
        raw_target = os.readlink(entry_path)
    except OSError as exc:
        sys.stderr.write(f"owo-sync: error: failed to readlink {entry_path}: {exc}\n")
        sys.exit(1)
    if not matches_harness_skill(entry_path, raw_target):
        continue
    if mode == "list":
        sys.stdout.write(f"{entry_path}\t{raw_target}\n")
    elif mode == "dry-run":
        sys.stdout.write(f"owo-sync: [dry-run] would prune harness skill symlink: {entry_path} -> {raw_target}\n")
    elif mode == "prune":
        if backup_tsv:
            if "\n" in entry_path or "\t" in entry_path or "\n" in raw_target:
                sys.stderr.write(
                    f"owo-sync: warn: skipping backup record for unusual symlink path: {entry_path!r}\n"
                )
            else:
                try:
                    fd = os.open(backup_tsv, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
                    with os.fdopen(fd, "a", encoding="utf-8") as fh:
                        fh.write(f"{entry_path}\t{raw_target}\n")
                except OSError as exc:
                    sys.stderr.write(f"owo-sync: error: failed to record pruned symlink in {backup_tsv}: {exc}\n")
                    sys.exit(1)
        try:
            os.unlink(entry_path)
        except OSError as exc:
            sys.stderr.write(f"owo-sync: error: failed to unlink {entry_path}: {exc}\n")
            sys.exit(1)
        sys.stdout.write(f"owo-sync: pruned harness skill symlink: {entry_path}\n")
    else:
        sys.stderr.write(f"owo-sync: error: unsupported scan mode: {mode}\n")
        sys.exit(1)

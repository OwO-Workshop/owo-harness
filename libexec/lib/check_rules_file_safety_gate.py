#!/usr/bin/env python3
"""owo-sync helper extracted from libexec/owo-sync (ADR-0001). """

import difflib
import os
import sys

target_path, personal_path, harness_path = sys.argv[1:4]

def read_lines(path):
    if not path or not os.path.isfile(path):
        return []
    with open(path, "r", encoding="utf-8") as fh:
        return [line.rstrip("\r\n") for line in fh]

try:
    target_lines = read_lines(target_path)
    personal_lines = read_lines(personal_path)
    harness_lines = read_lines(harness_path)
except OSError as exc:
    sys.stderr.write(f"owo-sync: error: failed reading rules file: {exc}\n")
    sys.exit(1)

target_text = "\n".join(target_lines).strip()
personal_text = "\n".join(personal_lines).strip()

if target_text == personal_text:
    sys.exit(0)

personal_set = {line.strip() for line in personal_lines if line.strip()}
harness_set = {line.strip() for line in harness_lines if line.strip()}

has_harness_marker = any(
    line.strip() == "# Master context" or "RULE-001" in line
    for line in target_lines
)

def fail_custom(unknown_lines, personal_slice=None):
    sys.stderr.write(
        f"owo-sync: error: refusing to overwrite {target_path}: unrecognized custom lines not present in {personal_path}\n"
    )
    if personal_slice is not None:
        diff_lines = list(
            difflib.unified_diff(
                personal_lines,
                personal_slice,
                fromfile=personal_path,
                tofile=f"{target_path} (personal section)",
                lineterm="",
            )
        )
        for dline in diff_lines[:60]:
            sys.stderr.write(f"  {dline}\n")
        if len(diff_lines) > 60:
            sys.stderr.write(f"  ... ({len(diff_lines) - 60} more diff line(s))\n")
    else:
        for uline in unknown_lines[:15]:
            sys.stderr.write(f"  + {uline}\n")
        if len(unknown_lines) > 15:
            sys.stderr.write(f"  ... ({len(unknown_lines) - 15} more line(s))\n")
    sys.stderr.write(
        f"Note: {target_path} may simply be stale compared to {personal_path}.\n"
        f"Review the diff above, merge any lines you want to keep into {personal_path}, and then re-run:\n"
        f"  owo-sync --migrate --accept-personal\n"
    )
    sys.exit(2)

if not has_harness_marker:
    unknown = [line for line in target_lines if line.strip() and line.strip() not in personal_set]
    if unknown:
        fail_custom(unknown, target_lines)
    sys.exit(0)

# Contains concatenated harness rules. Locate where trailing personal rules begin.
first_personal_heading = ""
for line in personal_lines:
    stripped = line.strip()
    if stripped:
        if stripped.startswith("#"):
            first_personal_heading = stripped
        break

split_idx = None
for idx, line in enumerate(target_lines):
    stripped = line.strip()
    if first_personal_heading and stripped == first_personal_heading:
        split_idx = idx
        break
    if stripped == "## My rules":
        split_idx = idx
        break

if split_idx is not None:
    trailing = target_lines[split_idx:]
    unknown = [line for line in trailing if line.strip() and line.strip() not in personal_set]
    if unknown:
        fail_custom(unknown, trailing)
    sys.exit(0)

# No personal heading marker found. Check if target starts with current harness rules or ends at legacy <scratchpad> line.
if harness_lines and target_lines[:len(harness_lines)] == harness_lines:
    trailing = target_lines[len(harness_lines):]
    unknown = [line for line in trailing if line.strip() and line.strip() not in personal_set]
    if unknown:
        fail_custom(unknown, trailing)
    sys.exit(0)

scratchpad_idx = None
for idx, line in enumerate(target_lines):
    if "<scratchpad>" in line and "session scratch folder" in line:
        scratchpad_idx = idx

if scratchpad_idx is not None:
    trailing = target_lines[scratchpad_idx + 1:]
    unknown = [line for line in trailing if line.strip() and line.strip() not in personal_set]
    if unknown:
        fail_custom(unknown, trailing)
    sys.exit(0)

# Fallback: every non-empty line must be recognized in either harness or personal rules.
def normalize_home(text):
    return text.replace("~/context", "$OWO_HOME").replace("$HOME/context", "$OWO_HOME")

known_norm = {normalize_home(s) for s in (personal_set | harness_set)}
unknown = [
    line for line in target_lines
    if line.strip() and normalize_home(line.strip()) not in known_norm
]
if unknown:
    fail_custom(unknown)
sys.exit(0)

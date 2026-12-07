#!/usr/bin/env bash
# Zero-dependency comment and lint-suppression ratchet (cleanup-comments skill).
# Counts non-docstring comments and lint suppressions across a scope and fails if either exceeds its ceiling.
set -euo pipefail

usage() {
    cat >&2 <<'EOF'
Usage: comment-ratchet.sh [--max-comments N] [--max-suppressions M] <path>...

Enforces per-scope ceilings on non-docstring comments and lint suppressions.
Docstrings (///, //!, /** ... */, Python triple-quoted docstrings) and tool
metadata (shebangs, SPDX-License-Identifier) are excluded.
EOF
    exit 2
}

max_comments=0
max_suppressions=0
targets=()

while [ $# -gt 0 ]; do
    case "$1" in
        --max-comments)
            [ $# -ge 2 ] || usage
            max_comments="$2"
            shift 2
            ;;
        --max-suppressions)
            [ $# -ge 2 ] || usage
            max_suppressions="$2"
            shift 2
            ;;
        -h|--help)
            usage
            ;;
        --)
            shift
            while [ $# -gt 0 ]; do
                targets+=("$1")
                shift
            done
            ;;
        -*)
            echo "comment-ratchet: unknown option: $1" >&2
            usage
            ;;
        *)
            targets+=("$1")
            shift
            ;;
    esac
done

case "$max_comments" in ''|*[!0-9]*) echo "comment-ratchet: --max-comments must be a non-negative integer" >&2; exit 2 ;; esac
case "$max_suppressions" in ''|*[!0-9]*) echo "comment-ratchet: --max-suppressions must be a non-negative integer" >&2; exit 2 ;; esac
[ ${#targets[@]} -gt 0 ] || usage

exec python3 - "$max_comments" "$max_suppressions" "${targets[@]}" <<'PY'
import os
import re
import sys

max_comments = int(sys.argv[1])
max_suppressions = int(sys.argv[2])
raw_targets = sys.argv[3:]

C_STYLE_EXTS = {".rs", ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".go"}
HASH_STYLE_EXTS = {".py", ".sh", ".bash", ".zsh"}
SKIP_DIRS = {".git", "node_modules", "target", "dist", "build", "__pycache__", ".venv", "venv"}

SUPPRESSION_RE = re.compile(
    r"#!?\[allow\(|eslint-disable|@ts-(?:ignore|expect-error|nocheck)\b|"
    r"#\s*(?:noqa\b|type:\s*ignore\b|pylint:\s*disable=|shellcheck\s+disable=)|//\s*nolint\b"
)
SPDX_RE = re.compile(r"SPDX-License-Identifier:")


def collect_files(paths):
    files = []
    for raw in paths:
        if not os.path.exists(raw):
            print(f"comment-ratchet: path not found: {raw}", file=sys.stderr)
            sys.exit(2)
        if os.path.isfile(raw):
            ext = os.path.splitext(raw)[1].lower()
            if ext in C_STYLE_EXTS or ext in HASH_STYLE_EXTS:
                files.append(raw)
        else:
            for dirpath, dirnames, filenames in os.walk(raw):
                dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
                for name in sorted(filenames):
                    ext = os.path.splitext(name)[1].lower()
                    if ext in C_STYLE_EXTS or ext in HASH_STYLE_EXTS:
                        files.append(os.path.join(dirpath, name))
    return sorted(set(files))


def find_unquoted_token(line, token):
    in_quote = None
    escaped = False
    i = 0
    n = len(line)
    tlen = len(token)
    while i < n:
        ch = line[i]
        if in_quote:
            if escaped:
                escaped = False
            elif ch == "\\" and in_quote != "`":
                escaped = True
            elif ch == in_quote:
                in_quote = None
            i += 1
            continue
        if ch in ("'", '"', "`"):
            in_quote = ch
            i += 1
            continue
        if line[i : i + tlen] == token:
            return i
        i += 1
    return -1


def scan_c_style(path, lines, comments, suppressions):
    in_block = False
    in_doc_block = False
    for line_no, raw in enumerate(lines, 1):
        if SUPPRESSION_RE.search(raw):
            suppressions.append((path, line_no, raw.strip()))
            continue
        if SPDX_RE.search(raw):
            continue
        if in_block:
            end_idx = raw.find("*/")
            if not in_doc_block:
                comments.append((path, line_no, raw.strip()))
            if end_idx != -1:
                in_block = False
                in_doc_block = False
            continue

        slash_idx = find_unquoted_token(raw, "//")
        block_idx = find_unquoted_token(raw, "/*")

        if block_idx != -1 and (slash_idx == -1 or block_idx < slash_idx):
            rest = raw[block_idx:]
            is_doc = rest.startswith("/**") and not rest.startswith("/***")
            if not is_doc:
                comments.append((path, line_no, rest.strip()))
            if "*/" not in rest[2:]:
                in_block = True
                in_doc_block = is_doc
            continue

        if slash_idx != -1:
            rest = raw[slash_idx:]
            if rest.startswith("///") or rest.startswith("//!"):
                continue
            comments.append((path, line_no, rest.strip()))


def scan_hash_style(path, lines, comments, suppressions):
    is_python = path.lower().endswith(".py")
    in_triple = None
    for line_no, raw in enumerate(lines, 1):
        stripped = raw.strip()
        if line_no == 1 and stripped.startswith("#!"):
            continue
        if SPDX_RE.search(raw):
            continue
        if is_python:
            if in_triple:
                if in_triple in raw:
                    in_triple = None
                continue
            for delim in ('"""', "'''"):
                if stripped.startswith(delim):
                    if stripped.count(delim) == 1:
                        in_triple = delim
                    break
            else:
                pass
            if in_triple or stripped.startswith(('"""', "'''")):
                continue

        if SUPPRESSION_RE.search(raw):
            suppressions.append((path, line_no, stripped))
            continue

        hash_idx = find_unquoted_token(raw, "#")
        if hash_idx != -1:
            comments.append((path, line_no, raw[hash_idx:].strip()))


files = collect_files(raw_targets)
comments = []
suppressions = []

for path in files:
    try:
        with open(path, "r", encoding="utf-8") as fh:
            lines = fh.readlines()
    except OSError as exc:
        print(f"comment-ratchet: failed to read {path}: {exc}", file=sys.stderr)
        sys.exit(2)
    ext = os.path.splitext(path)[1].lower()
    if ext in C_STYLE_EXTS:
        scan_c_style(path, lines, comments, suppressions)
    else:
        scan_hash_style(path, lines, comments, suppressions)

print(
    f"comment-ratchet: {len(comments)}/{max_comments} comments, "
    f"{len(suppressions)}/{max_suppressions} suppressions across {len(files)} file(s)"
)

failed = False
if len(comments) > max_comments:
    failed = True
    print(
        f"FAIL: non-docstring comments ({len(comments)}) exceed ceiling ({max_comments}):",
        file=sys.stderr,
    )
    for path, line_no, text in comments:
        print(f"  {path}:{line_no}: comment: {text}", file=sys.stderr)

if len(suppressions) > max_suppressions:
    failed = True
    print(
        f"FAIL: lint suppressions ({len(suppressions)}) exceed ceiling ({max_suppressions}):",
        file=sys.stderr,
    )
    for path, line_no, text in suppressions:
        print(f"  {path}:{line_no}: suppression: {text}", file=sys.stderr)

if failed:
    print(
        "Remediation: run cleanup-comments — delete tautologies/excuses, move decisions into docstrings or ADRs, "
        "and raise the ceiling by 1 only for a verified Keep-list comment.",
        file=sys.stderr,
    )
    sys.exit(1)
PY

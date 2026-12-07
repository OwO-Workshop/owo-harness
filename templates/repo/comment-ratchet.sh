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
import io
import os
import re
import sys
import tokenize

max_comments = int(sys.argv[1])
max_suppressions = int(sys.argv[2])
raw_targets = sys.argv[3:]

C_STYLE_EXTS = {".rs", ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".go"}
SHELL_EXTS = {".sh", ".bash", ".zsh"}
PYTHON_EXTS = {".py"}
ALL_EXTS = C_STYLE_EXTS | SHELL_EXTS | PYTHON_EXTS
SKIP_DIRS = {".git", "node_modules", "target", "dist", "build", "__pycache__", ".venv", "venv"}

COMMENT_SUPPRESSION_RE = re.compile(
    r"eslint-disable|@ts-(?:ignore|expect-error|nocheck)\b|"
    r"(?:noqa\b|type:\s*ignore\b|pylint:\s*disable=|shellcheck\s+disable=|nolint\b)"
)
RUST_ALLOW_RE = re.compile(r"#!?\[allow\(")
SPDX_RE = re.compile(r"SPDX-License-Identifier:")
SHELL_COMMENT_PRE = set(" \t;|&()")


def collect_files(paths):
    files = []
    for raw in paths:
        if not os.path.exists(raw):
            print(f"comment-ratchet: path not found: {raw}", file=sys.stderr)
            sys.exit(2)
        if os.path.isfile(raw):
            if os.path.splitext(raw)[1].lower() in ALL_EXTS:
                files.append(raw)
        else:
            for dirpath, dirnames, filenames in os.walk(raw):
                dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
                for name in sorted(filenames):
                    if os.path.splitext(name)[1].lower() in ALL_EXTS:
                        files.append(os.path.join(dirpath, name))
    return sorted(set(files))


def scan_c_style(path, text, comments, suppressions):
    is_rust = path.lower().endswith(".rs")
    in_block = False
    in_doc_block = False
    block_start_line = 0
    block_parts = []

    def finish_block():
        if in_doc_block:
            return
        snippet = " ".join(p for p in block_parts if p).strip()
        if not snippet or SPDX_RE.search(snippet):
            return
        if COMMENT_SUPPRESSION_RE.search(snippet):
            suppressions.append((path, block_start_line, snippet))
        else:
            comments.append((path, block_start_line, snippet))

    for line_no, raw in enumerate(text.splitlines(), 1):
        i = 0
        n = len(raw)
        in_quote = None
        escaped = False
        code_parts = []
        line_comments = []

        while i < n:
            if in_block:
                end_idx = raw.find("*/", i)
                chunk = raw[i:] if end_idx == -1 else raw[i : end_idx + 2]
                block_parts.append(chunk.strip())
                if end_idx == -1:
                    i = n
                else:
                    finish_block()
                    in_block = False
                    in_doc_block = False
                    block_parts = []
                    i = end_idx + 2
                continue

            ch = raw[i]
            if in_quote:
                if escaped:
                    escaped = False
                elif ch == "\\":
                    escaped = True
                elif ch == in_quote:
                    in_quote = None
                i += 1
                continue

            if ch == '"' or (not is_rust and ch in ("'", "`")):
                in_quote = ch
                i += 1
                continue

            if is_rust and ch == "'":
                # Skip Rust char literals like '\'' or 'a' without mistaking lifetimes ('a) for strings.
                if i + 2 < n and raw[i + 1] == "\\" and i + 3 < n and raw[i + 3] == "'":
                    i += 4
                    continue
                if i + 2 < n and raw[i + 1] != "\\" and raw[i + 2] == "'":
                    i += 3
                    continue
                code_parts.append(ch)
                i += 1
                continue

            if ch == "/" and i + 1 < n and raw[i + 1] == "/":
                rest = raw[i:].strip()
                if not (rest.startswith("///") or rest.startswith("//!")):
                    line_comments.append(rest)
                break

            if ch == "/" and i + 1 < n and raw[i + 1] == "*":
                rest = raw[i:]
                is_doc = rest.startswith("/**") and not rest.startswith("/***")
                end_idx = raw.find("*/", i + 2)
                if end_idx == -1:
                    in_block = True
                    in_doc_block = is_doc
                    block_start_line = line_no
                    block_parts = [rest.strip()]
                    break
                if not is_doc:
                    line_comments.append(raw[i : end_idx + 2].strip())
                i = end_idx + 2
                continue

            code_parts.append(ch)
            i += 1

        code_only = "".join(code_parts)
        if is_rust and RUST_ALLOW_RE.search(code_only):
            suppressions.append((path, line_no, raw.strip()))

        for snippet in line_comments:
            if not snippet or SPDX_RE.search(snippet):
                continue
            if COMMENT_SUPPRESSION_RE.search(snippet):
                suppressions.append((path, line_no, snippet))
            else:
                comments.append((path, line_no, snippet))

    if in_block:
        finish_block()


def scan_python(path, text, comments, suppressions):
    try:
        tokens = tokenize.generate_tokens(io.StringIO(text).readline)
        for tok_type, tok_str, (line_no, _), _, _ in tokens:
            if tok_type != tokenize.COMMENT:
                continue
            snippet = tok_str.strip()
            if line_no == 1 and snippet.startswith("#!"):
                continue
            if SPDX_RE.search(snippet):
                continue
            if COMMENT_SUPPRESSION_RE.search(snippet):
                suppressions.append((path, line_no, snippet))
            else:
                comments.append((path, line_no, snippet))
    except tokenize.TokenError as exc:
        print(f"comment-ratchet: failed to tokenize {path}: {exc}", file=sys.stderr)
        sys.exit(2)


def scan_shell(path, text, comments, suppressions):
    for line_no, raw in enumerate(text.splitlines(), 1):
        if line_no == 1 and raw.lstrip().startswith("#!"):
            continue
        in_quote = None
        escaped = False
        comment_idx = -1
        for i, ch in enumerate(raw):
            if in_quote == "'":
                if ch == "'":
                    in_quote = None
                continue
            if in_quote == '"':
                if escaped:
                    escaped = False
                elif ch == "\\":
                    escaped = True
                elif ch == '"':
                    in_quote = None
                continue
            if escaped:
                escaped = False
                continue
            if ch == "\\":
                escaped = True
                continue
            if ch in ("'", '"'):
                in_quote = ch
                continue
            if ch == "#" and (i == 0 or raw[i - 1] in SHELL_COMMENT_PRE):
                comment_idx = i
                break

        if comment_idx == -1:
            continue
        snippet = raw[comment_idx:].strip()
        if SPDX_RE.search(snippet):
            continue
        if COMMENT_SUPPRESSION_RE.search(snippet):
            suppressions.append((path, line_no, snippet))
        else:
            comments.append((path, line_no, snippet))


files = collect_files(raw_targets)
comments = []
suppressions = []

for path in files:
    try:
        with open(path, "r", encoding="utf-8") as fh:
            text = fh.read()
    except (OSError, UnicodeDecodeError) as exc:
        print(f"comment-ratchet: failed to read {path}: {exc}", file=sys.stderr)
        sys.exit(2)
    ext = os.path.splitext(path)[1].lower()
    if ext in C_STYLE_EXTS:
        scan_c_style(path, text, comments, suppressions)
    elif ext in PYTHON_EXTS:
        scan_python(path, text, comments, suppressions)
    else:
        scan_shell(path, text, comments, suppressions)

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
        "Remediation: run cleanup-comments - delete tautologies/excuses, move decisions into docstrings or ADRs, "
        "and raise the ceiling by 1 only for a verified Keep-list comment.",
        file=sys.stderr,
    )
    sys.exit(1)
PY

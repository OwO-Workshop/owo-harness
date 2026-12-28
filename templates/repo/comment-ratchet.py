#!/usr/bin/env python3
"""Zero-dependency comment, lint-suppression, and shortcut ratchet (Python 3.9+)."""

from __future__ import annotations

import argparse
import io
import json
import os
import re
import sys
import tokenize
from typing import Dict, List, Optional, Sequence, Tuple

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
SHORTCUT_MARK_RE = re.compile(r"\b(shortcut|ponytail)\s*:", re.IGNORECASE)
SHORTCUT_FORM_RE = re.compile(
    r"\b(shortcut|ponytail)\s*:\s*([^,\n]+?)\s*,\s*(\S.*)$",
    re.IGNORECASE,
)
UNBOUNDED_LIMIT_RE = re.compile(r"^(unbounded|forever|none|n/?a|-)$", re.IGNORECASE)

Hit = Tuple[str, int, str]


class RatchetError(Exception):
    """CLI or IO failure that maps to exit 2."""

    def __init__(self, code: str, summary: str, cause: str, hint: str) -> None:
        super().__init__(summary)
        self.code = code
        self.summary = summary
        self.cause = cause
        self.hint = hint


def collect_files(paths: Sequence[str]) -> List[str]:
    files: List[str] = []
    for raw in paths:
        if not os.path.exists(raw):
            raise RatchetError(
                "path_not_found",
                "path not found: %s" % raw,
                "the ratchet cannot scan a missing path",
                "pass an existing file or directory",
            )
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


def scan_c_style(path: str, text: str, comments: List[Hit], suppressions: List[Hit]) -> None:
    is_rust = path.lower().endswith(".rs")
    in_block = False
    in_doc_block = False
    block_start_line = 0
    block_parts: List[str] = []

    def finish_block() -> None:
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
        code_parts: List[str] = []
        line_comments: List[str] = []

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


def scan_python(path: str, text: str, comments: List[Hit], suppressions: List[Hit]) -> None:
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
        raise RatchetError(
            "tokenize_error",
            "failed to tokenize %s" % path,
            str(exc),
            "fix the Python syntax so the ratchet can read comments",
        )


def scan_shell(path: str, text: str, comments: List[Hit], suppressions: List[Hit]) -> None:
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


def comment_body(snippet: str) -> str:
    body = snippet.strip()
    for prefix in ("///", "//!", "//", "/*", "#"):
        if body.startswith(prefix):
            body = body[len(prefix) :].strip()
            break
    if body.endswith("*/"):
        body = body[:-2].strip()
    return body


def classify_shortcut(snippet: str) -> Optional[str]:
    body = comment_body(snippet)
    if not SHORTCUT_MARK_RE.search(body):
        return None
    match = SHORTCUT_FORM_RE.search(body)
    if match is None:
        return "malformed shortcut marker; use `(shortcut|ponytail): <limit>, <when to upgrade>`"
    limit = match.group(2).strip()
    upgrade = match.group(3).strip()
    if not limit or UNBOUNDED_LIMIT_RE.match(limit) or not upgrade:
        return "unbounded shortcut marker; name a concrete limit and the upgrade path"
    return ""


def parse_args(argv: Sequence[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Enforce comment, suppression, and optional shortcut ceilings."
    )
    parser.add_argument("--max-comments", type=int, default=0)
    parser.add_argument("--max-suppressions", type=int, default=0)
    parser.add_argument("--max-shortcuts", type=int, default=0)
    parser.add_argument("--check-shortcuts", action="store_true")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("targets", nargs="+")
    return parser.parse_args(list(argv))


def emit_json(payload: Dict[str, object]) -> None:
    json.dump(payload, sys.stdout, indent=2, sort_keys=True)
    sys.stdout.write("\n")


def error_payload(err: RatchetError) -> Dict[str, object]:
    return {
        "ok": False,
        "rule": "comment-ratchet",
        "error": {
            "code": err.code,
            "summary": err.summary,
            "cause": err.cause,
            "remediation_hint": err.hint,
        },
    }


def main(argv: Sequence[str]) -> int:
    wants_json = "--json" in argv
    try:
        args = parse_args(argv)
    except SystemExit as exc:
        if wants_json:
            emit_json(
                {
                    "ok": False,
                    "rule": "comment-ratchet",
                    "error": {
                        "code": "cli_error",
                        "summary": "invalid comment-ratchet arguments",
                        "cause": "argparse rejected the command line",
                        "remediation_hint": "pass --max-comments N --max-suppressions M <path>...",
                    },
                }
            )
            return 2
        raise exc

    if args.max_comments < 0 or args.max_suppressions < 0 or args.max_shortcuts < 0:
        err = RatchetError(
            "invalid_ceiling",
            "ceilings must be non-negative integers",
            "a negative --max-* value was provided",
            "pass --max-comments, --max-suppressions, and --max-shortcuts as integers >= 0",
        )
        if args.json:
            emit_json(error_payload(err))
        else:
            print("comment-ratchet: %s" % err.summary, file=sys.stderr)
        return 2

    comments: List[Hit] = []
    suppressions: List[Hit] = []
    try:
        files = collect_files(args.targets)
        for path in files:
            try:
                with open(path, "r", encoding="utf-8") as fh:
                    text = fh.read()
            except (OSError, UnicodeDecodeError) as exc:
                raise RatchetError(
                    "read_error",
                    "failed to read %s" % path,
                    str(exc),
                    "fix file permissions or encoding and rerun the ratchet",
                )
            ext = os.path.splitext(path)[1].lower()
            if ext in C_STYLE_EXTS:
                scan_c_style(path, text, comments, suppressions)
            elif ext in PYTHON_EXTS:
                scan_python(path, text, comments, suppressions)
            else:
                scan_shell(path, text, comments, suppressions)
    except RatchetError as err:
        if args.json:
            emit_json(error_payload(err))
        else:
            print("comment-ratchet: %s" % err.summary, file=sys.stderr)
        return 2

    shortcuts: List[Hit] = []
    malformed: List[Hit] = []
    if args.check_shortcuts:
        for hit in comments:
            verdict = classify_shortcut(hit[2])
            if verdict is None:
                continue
            if verdict:
                malformed.append((hit[0], hit[1], verdict + ": " + hit[2]))
            else:
                shortcuts.append(hit)

    hints: List[str] = []
    if len(comments) < args.max_comments:
        hints.append(
            "ratchet --max-comments down to %d (actual %d < ceiling %d)"
            % (len(comments), len(comments), args.max_comments)
        )
    if len(suppressions) < args.max_suppressions:
        hints.append(
            "ratchet --max-suppressions down to %d (actual %d < ceiling %d)"
            % (len(suppressions), len(suppressions), args.max_suppressions)
        )
    if args.check_shortcuts and len(shortcuts) < args.max_shortcuts:
        hints.append(
            "ratchet --max-shortcuts down to %d (actual %d < ceiling %d)"
            % (len(shortcuts), len(shortcuts), args.max_shortcuts)
        )

    violations: List[Dict[str, object]] = []
    if len(comments) > args.max_comments:
        violations.append(
            {
                "code": "comment_ceiling",
                "file": "",
                "line": 0,
                "summary": "non-docstring comments exceed ceiling",
                "cause": "%d comments > %d" % (len(comments), args.max_comments),
                "remediation_hint": "run cleanup-comments and lower the comment count",
            }
        )
    if len(suppressions) > args.max_suppressions:
        violations.append(
            {
                "code": "suppression_ceiling",
                "file": "",
                "line": 0,
                "summary": "lint suppressions exceed ceiling",
                "cause": "%d suppressions > %d" % (len(suppressions), args.max_suppressions),
                "remediation_hint": "remove unjustified suppressions or fix the underlying lint",
            }
        )
    if args.check_shortcuts and len(shortcuts) > args.max_shortcuts:
        violations.append(
            {
                "code": "shortcut_ceiling",
                "file": "",
                "line": 0,
                "summary": "shortcut markers exceed ceiling",
                "cause": "%d shortcuts > %d" % (len(shortcuts), args.max_shortcuts),
                "remediation_hint": "retire shortcuts or raise the ceiling only with a Keep-list upgrade path",
            }
        )
    for path, line_no, text in malformed:
        violations.append(
            {
                "code": "malformed_shortcut",
                "file": path,
                "line": line_no,
                "summary": "malformed or unbounded shortcut marker",
                "cause": text,
                "remediation_hint": "rewrite as `(shortcut|ponytail): <limit>, <when to upgrade>`",
            }
        )

    ok = not violations
    if args.json:
        emit_json(
            {
                "ok": ok,
                "rule": "comment-ratchet",
                "comments": len(comments),
                "suppressions": len(suppressions),
                "shortcuts": len(shortcuts),
                "ceilings": {
                    "comments": args.max_comments,
                    "suppressions": args.max_suppressions,
                    "shortcuts": args.max_shortcuts,
                },
                "hints": hints,
                "violations": violations,
            }
        )
        return 0 if ok else 1

    print(
        "comment-ratchet: %d/%d comments, %d/%d suppressions across %d file(s)"
        % (len(comments), args.max_comments, len(suppressions), args.max_suppressions, len(files))
    )
    if args.check_shortcuts:
        print(
            "comment-ratchet: %d/%d shortcuts" % (len(shortcuts), args.max_shortcuts)
        )
    for hint in hints:
        print(hint)
    if ok:
        return 0

    if len(comments) > args.max_comments:
        print(
            "FAIL: non-docstring comments (%d) exceed ceiling (%d):"
            % (len(comments), args.max_comments),
            file=sys.stderr,
        )
        for path, line_no, text in comments:
            print("  %s:%d: comment: %s" % (path, line_no, text), file=sys.stderr)
    if len(suppressions) > args.max_suppressions:
        print(
            "FAIL: lint suppressions (%d) exceed ceiling (%d):"
            % (len(suppressions), args.max_suppressions),
            file=sys.stderr,
        )
        for path, line_no, text in suppressions:
            print("  %s:%d: suppression: %s" % (path, line_no, text), file=sys.stderr)
    if args.check_shortcuts and len(shortcuts) > args.max_shortcuts:
        print(
            "FAIL: shortcuts (%d) exceed ceiling (%d):" % (len(shortcuts), args.max_shortcuts),
            file=sys.stderr,
        )
    for path, line_no, text in malformed:
        print("FAIL: %s:%d: %s" % (path, line_no, text), file=sys.stderr)
    print(
        "Remediation: run cleanup-comments - delete tautologies/excuses, move decisions into docstrings or ADRs, "
        "and raise the ceiling by 1 only for a verified Keep-list comment.",
        file=sys.stderr,
    )
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

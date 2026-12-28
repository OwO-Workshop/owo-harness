#!/usr/bin/env python3
"""Shared ## Rollout parser for ticket.sh tick and ticket.sh close.

Owns comment-page flattening, fence-aware checklist parsing, tick mutation,
close validation, ratchet harvest, and live-verify harvest. Stdlib only.
"""

from __future__ import annotations

import argparse
import json
import re
import sys

FENCE_RE = re.compile(r"^[ \t]*```")
HEADING_RE = re.compile(r"^## ")
ROLLOUT_HEADING_RE = re.compile(r"^## Rollout")
NA_SUFFIX_RE = re.compile(r"[ \t]+\(n/a:.*\)$")
CLOSE_STEP_RE = re.compile(r"^[ \t]*- \[([ xX-])\][ \t]*([0-9]+)(?![0-9])")
LOG_RE = re.compile(r"^([0-9]{4}-[0-9]{2}-[0-9]{2}) step ([0-9]+):")
STEP6_RE = re.compile(
    r"^([0-9]{4}-[0-9]{2}-[0-9]{2}[ \t]+)?step 6: back to step 3"
)
BULLET_PREFIX_RE = re.compile(r"^[ \t]*([-*][ \t]+)?")


class RolloutError(Exception):
    """Structured error carrying the CLI exit code."""

    def __init__(self, code: int, message: str):
        super().__init__(message)
        self.code = code
        self.message = message


def flatten_comments(raw, issue: str, tool: str) -> list[dict]:
    """Flattens `gh api --paginate --slurp` comment pages into a list of dicts."""
    if not isinstance(raw, list):
        raise RolloutError(4, f"{tool}: expected JSON list of comments for #{issue}")
    comments: list[dict] = []
    for item in raw:
        if isinstance(item, list):
            for entry in item:
                if not isinstance(entry, dict):
                    raise RolloutError(4, f"{tool}: invalid comment entry for #{issue}")
                comments.append(entry)
        elif isinstance(item, dict):
            comments.append(item)
        else:
            raise RolloutError(4, f"{tool}: invalid comment entry for #{issue}")
    return comments


def load_comments(raw_text: str, issue: str, tool: str) -> list[dict]:
    """Parses comments JSON from stdin text."""
    try:
        raw = json.loads(raw_text)
    except json.JSONDecodeError as err:
        raise RolloutError(4, f"{tool}: invalid comments JSON for #{issue}: {err}") from err
    return flatten_comments(raw, issue, tool)


def comment_body(comment: dict, issue: str, tool: str) -> str:
    """Returns a comment body string, treating JSON null as empty."""
    body = comment.get("body")
    if body is None:
        return ""
    if not isinstance(body, str):
        raise RolloutError(4, f"{tool}: non-string comment body on #{issue}")
    return body


def split_lines(body: str) -> list[str]:
    """Splits a comment body into lines, normalizing CRLF."""
    return body.replace("\r\n", "\n").split("\n")


def find_rollout_comment(comments: list[dict], issue: str, tool: str):
    """Returns (comment_id, lines) for the first unfenced ## Rollout comment."""
    for comment in comments:
        lines = split_lines(comment_body(comment, issue, tool))
        in_fence = False
        for line in lines:
            if FENCE_RE.match(line):
                in_fence = not in_fence
                continue
            if not in_fence and ROLLOUT_HEADING_RE.match(line):
                cid = comment.get("id")
                if isinstance(cid, bool) or not isinstance(cid, int) or cid <= 0:
                    raise RolloutError(
                        4, f"{tool}: invalid Rollout comment id on #{issue}: {cid!r}"
                    )
                return cid, lines
    return None


def tick_comment(comments: list[dict], issue: str, step: str, na_reason: str):
    """Ticks one Rollout step in the first real checklist comment.

    Returns (comment_id, new_body). Raises RolloutError on missing checklist/step.
    """
    found = find_rollout_comment(comments, issue, "ticket")
    if found is None:
        raise RolloutError(1, f"ticket: no ## Rollout checklist found on #{issue}")
    cid, lines = found
    step_re = re.compile(
        rf"^([ \t]*- \[)[ xX-](\][ \t]*{re.escape(step)}(?![0-9]).*)$"
    )
    in_rollout = False
    in_fence = False
    matched = False
    mark = "-" if na_reason else "x"
    new_lines = list(lines)
    for idx, line in enumerate(new_lines):
        if FENCE_RE.match(line):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        if HEADING_RE.match(line):
            in_rollout = bool(ROLLOUT_HEADING_RE.match(line))
            continue
        if in_rollout:
            match = step_re.match(line)
            if match:
                suffix = NA_SUFFIX_RE.sub("", match.group(2))
                if na_reason:
                    suffix = f"{suffix} (n/a: {na_reason})"
                new_lines[idx] = f"{match.group(1)}{mark}{suffix}"
                matched = True
                break
    if not matched:
        raise RolloutError(1, f"ticket: step {step} not found in ## Rollout on #{issue}")
    return cid, "\n".join(new_lines)


def inspect_close(comments: list[dict], issue: str) -> tuple[list[str], list[str]]:
    """Returns (problems, ratchet_entries) for ticket-close validation."""
    ticks: dict[int, str] = {}
    logged: set[int] = set()
    found_rollout = False
    ratchet_entries: list[str] = []
    seen_ratchet: set[str] = set()

    for comment in comments:
        lines = split_lines(comment_body(comment, issue, "ticket-close"))
        in_fence = False
        in_rollout = False
        for raw_line in lines:
            line = raw_line[:-1] if raw_line.endswith("\r") else raw_line
            if FENCE_RE.match(line):
                in_fence = not in_fence
                continue
            if in_fence:
                continue
            if HEADING_RE.match(line):
                in_rollout = bool(ROLLOUT_HEADING_RE.match(line))
                if in_rollout:
                    found_rollout = True
                continue
            if in_rollout:
                match = CLOSE_STEP_RE.match(line)
                if match:
                    mark = match.group(1)
                    step_n = int(match.group(2))
                    if step_n not in ticks:
                        ticks[step_n] = mark
            log_match = LOG_RE.match(line)
            if log_match:
                logged.add(int(log_match.group(2)))
            harvest = BULLET_PREFIX_RE.sub("", line).rstrip()
            harvested = False
            if re.match(r"^ratchet-candidate:[ \t]*[^ \t]", harvest):
                harvested = True
            elif STEP6_RE.match(harvest):
                harvest = re.sub(
                    r"^[0-9]{4}-[0-9]{2}-[0-9]{2}[ \t]+", "", harvest
                )
                harvested = True
            if harvested:
                entry = f"- #{issue} | {harvest}"
                if entry not in seen_ratchet:
                    seen_ratchet.add(entry)
                    ratchet_entries.append(entry)

    problems: list[str] = []
    if not found_rollout:
        problems.append("no Rollout checklist found in any comment")
        return problems, ratchet_entries
    for step_n in range(1, 13):
        if step_n not in ticks:
            problems.append(f"step {step_n}: not in the Rollout checklist")
        elif ticks[step_n] == " ":
            problems.append(f"step {step_n}: not ticked")
        elif ticks[step_n] != "-" and step_n not in logged:
            problems.append(f"step {step_n}: ticked but has no log comment")
    return problems, ratchet_entries


def harvest_live_verify(comments: list[dict], issue: str) -> list[str]:
    """Returns unique live-verify: open lines outside fences."""
    entries: list[str] = []
    seen: set[str] = set()
    for comment in comments:
        lines = split_lines(comment_body(comment, issue, "ticket-close"))
        in_fence = False
        for raw_line in lines:
            line = raw_line[:-1] if raw_line.endswith("\r") else raw_line
            if FENCE_RE.match(line):
                in_fence = not in_fence
                continue
            if in_fence:
                continue
            harvest = BULLET_PREFIX_RE.sub("", line).rstrip()
            if harvest.startswith("live-verify: open"):
                entry = f"- #{issue} | {harvest}"
                if entry not in seen:
                    seen.add(entry)
                    entries.append(entry)
    return entries


def cmd_tick(issue: str, step: str, na_reason: str) -> int:
    """Reads comments JSON on stdin and writes the patched Rollout comment."""
    comments = load_comments(sys.stdin.read(), issue, "ticket")
    cid, new_body = tick_comment(comments, issue, step, na_reason)
    sys.stdout.write(f"{cid}\n{new_body}X")
    return 0


def cmd_inspect_close(issue: str) -> int:
    """Reads comments JSON on stdin; prints problems or harvested ratchet lines."""
    comments = load_comments(sys.stdin.read(), issue, "ticket-close")
    problems, ratchet_entries = inspect_close(comments, issue)
    if problems:
        sys.stdout.write("\n".join(problems) + "\n")
        return 1
    if ratchet_entries:
        sys.stdout.write("\n".join(ratchet_entries) + "\n")
    return 0


def cmd_harvest_live(issue: str) -> int:
    """Reads comments JSON on stdin; prints harvested live-verify lines."""
    comments = load_comments(sys.stdin.read(), issue, "ticket-close")
    entries = harvest_live_verify(comments, issue)
    if entries:
        sys.stdout.write("\n".join(entries) + "\n")
    return 0


def parse_args(argv: list[str]) -> argparse.Namespace:
    """Parses rollout.py subcommands."""
    parser = argparse.ArgumentParser(description="Shared ticket Rollout parser")
    sub = parser.add_subparsers(dest="cmd", required=True)
    tick = sub.add_parser("tick")
    tick.add_argument("issue")
    tick.add_argument("step")
    tick.add_argument("na_reason", nargs="?", default="")
    inspect = sub.add_parser("inspect-close")
    inspect.add_argument("issue")
    harvest_live = sub.add_parser("harvest-live")
    harvest_live.add_argument("issue")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    """CLI entry point."""
    args = parse_args(sys.argv[1:] if argv is None else argv)
    try:
        if args.cmd == "tick":
            return cmd_tick(args.issue, args.step, args.na_reason)
        if args.cmd == "harvest-live":
            return cmd_harvest_live(args.issue)
        return cmd_inspect_close(args.issue)
    except RolloutError as err:
        sys.stderr.write(err.message + "\n")
        return err.code


if __name__ == "__main__":
    raise SystemExit(main())

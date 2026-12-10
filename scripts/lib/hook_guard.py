#!/usr/bin/env python3
"""Shared PreToolUse hook guard helpers for secret-guard and git-guard.

Handles fail-closed stdin reading, JSON payload validation, Claude/Agy mode
detection, allow/deny JSON emission, and top-level exception framing.
"""

from __future__ import annotations

import json
import os
import sys

MAX_STDIN_BYTES = 1_048_576
SHELL_TOOLS = {"Bash", "run_command"}


class GuardError(Exception):
    """Raised when a guard encounters an unsafe or unparseable state (fail-closed)."""


def emit_allow(mode: str | None = None, *, emit_claude_empty_json: bool = False) -> None:
    """Emits the neutral allow response and exits 0.

    Antigravity PreToolUse treats "{}" (missing decision) as deny; empty stdout
    (exit 0) is neutral pass-through that preserves the Antigravity permission model.
    """
    if emit_claude_empty_json and mode != "agy":
        sys.stdout.write("{}\n")
    sys.exit(0)


def emit_deny(mode: str, reason: str) -> None:
    """Emits a Claude Code or Antigravity deny payload and exits 0."""
    if mode == "agy":
        payload: dict = {"decision": "deny", "reason": reason}
    else:
        payload = {
            "hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": "deny",
                "permissionDecisionReason": reason,
            }
        }
    sys.stdout.write(json.dumps(payload, separators=(",", ":")) + "\n")
    sys.exit(0)


def normalize_owo_home(raw: str) -> str:
    """Normalizes OWO_HOME without stripping a bare root '/'."""
    return raw.rstrip("/") or ("/" if raw == "/" else "")


def read_hook_payload(
    explicit_mode: str,
    guard_name: str,
    active_mode: list[str],
    *,
    allow_apply_patch_str: bool = False,
) -> tuple[str, dict, str, dict, str]:
    """Reads and validates a PreToolUse hook JSON payload from stdin (fail-closed).

    Returns `(mode, payload, tool_name, tool_args, cwd)`.
    """
    fallback_mode = active_mode[0]
    raw_bytes = sys.stdin.buffer.read(MAX_STDIN_BYTES + 1)
    if len(raw_bytes) > MAX_STDIN_BYTES:
        emit_deny(
            fallback_mode,
            f"{guard_name}: hook payload exceeds {MAX_STDIN_BYTES} bytes (fail-closed)",
        )
    try:
        raw_stdin = raw_bytes.decode("utf-8")
    except UnicodeDecodeError as exc:
        emit_deny(
            fallback_mode,
            f"{guard_name}: non-UTF-8 hook payload ({exc}) (fail-closed)",
        )

    if not raw_stdin.strip():
        emit_deny(fallback_mode, f"{guard_name}: empty hook payload (fail-closed)")

    try:
        payload = json.loads(raw_stdin)
    except json.JSONDecodeError as exc:
        emit_deny(fallback_mode, f"{guard_name}: malformed JSON payload ({exc}) (fail-closed)")

    if not isinstance(payload, dict):
        emit_deny(fallback_mode, f"{guard_name}: hook payload must be a JSON object (fail-closed)")

    if explicit_mode:
        mode = explicit_mode
    elif "toolCall" in payload:
        mode = "agy"
    else:
        mode = "claude"
    active_mode[0] = mode

    if mode == "agy":
        tool_call = payload.get("toolCall")
        if not isinstance(tool_call, dict):
            emit_deny(mode, f"{guard_name}: missing or invalid toolCall object (fail-closed)")
        tool_name = tool_call.get("name", "")
        tool_args = tool_call.get("args", {})
    else:
        tool_name = payload.get("tool_name", "")
        tool_args = payload.get("tool_input", {})

    if allow_apply_patch_str and tool_name == "apply_patch" and isinstance(tool_args, str):
        tool_args = {"input": tool_args}

    if not isinstance(tool_name, str) or not isinstance(tool_args, dict):
        emit_deny(mode, f"{guard_name}: invalid tool name or arguments object (fail-closed)")

    cwd = payload.get("cwd")
    if not isinstance(cwd, str) or not cwd:
        cwd = os.getcwd()

    return mode, payload, tool_name, tool_args, cwd


def run_guard(main_fn, active_mode: list[str], guard_name: str) -> None:
    """Runs `main_fn` with fail-closed GuardError and unexpected-exception handling."""
    try:
        main_fn()
    except GuardError as exc:
        emit_deny(active_mode[0], str(exc))
    except Exception as exc:
        emit_deny(active_mode[0], f"{guard_name}: unexpected error ({exc}) (fail-closed)")

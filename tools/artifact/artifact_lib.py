#!/usr/bin/env python3
"""Stdlib helpers for tools/artifact/artifact.sh.

Subcommands:
  find-tomllib-python
  parse-harness-toml <path>
  parse-config-json <json>
  open-in-control <owo-cli> <target-file>
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys

TOMLLIB_CANDIDATES = (
    "python3",
    "python3.14",
    "python3.13",
    "python3.12",
    "python3.11",
    "/opt/homebrew/bin/python3",
    "/opt/homebrew/bin/python3.14",
    "/opt/homebrew/bin/python3.13",
    "/opt/homebrew/bin/python3.12",
    "/opt/homebrew/bin/python3.11",
    "/usr/local/bin/python3",
    "/usr/local/bin/python3.14",
    "/usr/local/bin/python3.13",
    "/usr/local/bin/python3.12",
    "/usr/local/bin/python3.11",
)

SECURITY_OR_TIMEOUT = (
    "timeout",
    "timed out",
    "resource temporarily unavailable",
    "would block",
    "wouldblock",
    "eagain",
    "ewouldblock",
    "unexpected eof",
    "unexpected end of file",
    "broken pipe",
    "connection reset",
    "read frame",
    "write frame",
    "peerauth",
    "peer_auth",
    "pty_ancestry_denied",
    "approval_required",
    "secret_rejected",
    "forbidden",
    "symlink",
    "insecure",
    "permission denied",
    "unauthorized",
    "policy",
    "uid mismatch",
    "artifact unavailable",
)
OFFLINE_MARKERS = (
    "service_unavailable",
    "unavailable:",
    "connection refused",
    "no such file or directory",
    "start the target service",
    "no registered service",
    "not registered",
    "was not found",
    "is offline",
)


def _safe_text(val: str) -> bool:
    return "\n" not in val and "\r" not in val and "\0" not in val


def find_tomllib_python() -> str | None:
    """Returns a Python interpreter that can import tomllib, or None."""
    for candidate in TOMLLIB_CANDIDATES:
        resolved = candidate if os.path.isabs(candidate) else shutil.which(candidate)
        if not resolved:
            continue
        try:
            proc = subprocess.run(
                [resolved, "-c", "import tomllib"],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
        except OSError:
            continue
        if proc.returncode == 0:
            return resolved
    return None


def parse_harness_toml(path: str) -> int:
    """Emits allowlisted KEY=VALUE lines from a schema_version=1 harness.toml.

    Fail-closed private-file checks match harness-core::fs_guard: non-symlink
    parent, 0600 regular file, <= 64 KiB, and post-open (dev, ino, uid).
    """
    try:
        import tomllib
    except ImportError:
        return 0
    import stat

    max_bytes = 65536
    parent = os.path.dirname(path) or "."
    euid = os.geteuid()
    try:
        dir_st = os.lstat(parent)
        if (
            not stat.S_ISDIR(dir_st.st_mode)
            or dir_st.st_uid != euid
            or (dir_st.st_mode & 0o022) != 0
        ):
            return 0
        listed = os.lstat(path)
        if (
            not stat.S_ISREG(listed.st_mode)
            or listed.st_uid != euid
            or (listed.st_mode & 0o077) != 0
            or listed.st_size > max_bytes
        ):
            return 0
        flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
        fd = os.open(path, flags)
        try:
            opened = os.fstat(fd)
            if (
                not stat.S_ISREG(opened.st_mode)
                or opened.st_dev != listed.st_dev
                or opened.st_ino != listed.st_ino
                or opened.st_uid != euid
                or (opened.st_mode & 0o077) != 0
                or opened.st_size > max_bytes
            ):
                return 0
            chunks = []
            total = 0
            while total <= max_bytes:
                chunk = os.read(fd, max_bytes + 1 - total)
                if not chunk:
                    break
                chunks.append(chunk)
                total += len(chunk)
            if total > max_bytes:
                return 0
            data = tomllib.loads(b"".join(chunks).decode("utf-8"))
        finally:
            os.close(fd)
    except (OSError, UnicodeDecodeError, tomllib.TOMLDecodeError):
        return 0

    schema_version = data.get("schema_version")
    if isinstance(schema_version, bool) or schema_version != 1:
        return 0

    workspace = data.get("workspace")
    if isinstance(workspace, dict):
        auto_exec = workspace.get("auto_execute_in_zone_b")
        if auto_exec is not None and not isinstance(auto_exec, bool):
            return 0

    def emit(key: str, val: str) -> None:
        if _safe_text(val):
            sys.stdout.write(f"{key}={val}\n")

    if isinstance(workspace, dict) and isinstance(workspace.get("owo_home"), str):
        emit("OWO_HOME", workspace["owo_home"])

    artifact = data.get("artifact")
    if isinstance(artifact, dict):
        if isinstance(artifact.get("opener"), str):
            emit("OPENER", artifact["opener"])
        if isinstance(artifact.get("history_dir"), str):
            emit("HISTORY_DIR", artifact["history_dir"])
        dedup = artifact.get("dedup_window_secs")
        if isinstance(dedup, int) and not isinstance(dedup, bool):
            emit("DEDUP", str(dedup))
        strict_csp = artifact.get("strict_csp")
        if isinstance(strict_csp, bool):
            emit("STRICT_CSP", "true" if strict_csp else "false")
    return 0


def parse_config_json(raw: str) -> int:
    """Emits allowlisted keys from `owo config get` JSON."""
    try:
        data = json.loads(raw)
    except (ValueError, TypeError):
        return 0
    if not isinstance(data, dict):
        return 0
    cfg = data.get("config") if isinstance(data.get("config"), dict) else data

    def lookup(section: str, field: str):
        dotted = f"{section}.{field}"
        if dotted in cfg:
            return cfg[dotted]
        sub = cfg.get(section)
        return sub.get(field) if isinstance(sub, dict) else None

    for section, field, env_key, kind in (
        ("workspace", "owo_home", "OWO_HOME", "str"),
        ("artifact", "opener", "OWO_ARTIFACT_OPENER", "str"),
        ("artifact", "history_dir", "OWO_ARTIFACT_HISTORY_DIR", "str"),
        ("artifact", "dedup_window_secs", "OWO_ARTIFACT_DEDUP_WINDOW_SECS", "int"),
        ("artifact", "strict_csp", "OWO_ARTIFACT_STRICT_CSP", "bool"),
    ):
        val = lookup(section, field)
        if kind == "str" and isinstance(val, str):
            out = val
        elif kind == "int" and isinstance(val, int) and not isinstance(val, bool):
            out = str(val)
        elif kind == "bool" and isinstance(val, bool):
            out = "true" if val else "false"
        else:
            continue
        if _safe_text(out):
            sys.stdout.write(f"{env_key}={out}\n")
    return 0


def open_in_control(owo_cli: str, target_file: str) -> int:
    """Opens a local HTML artifact through OwO Control.

    Returns 0 when confirmed, 2 when owod/ptyd is offline, and 1 otherwise.
    """
    abs_path = os.path.abspath(target_file)
    payload = json.dumps({"path": abs_path})
    try:
        proc = subprocess.run(
            [owo_cli, "ptyd", "artifact_open", "--json", payload],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
    except OSError:
        return 2

    if proc.returncode == 0:
        try:
            reply = json.loads(proc.stdout)
        except ValueError:
            sys.stderr.write("Invalid artifact response from OwO Control\n")
            return 1
        if (
            isinstance(reply, dict)
            and reply.get("opened") is True
            and reply.get("path") == abs_path
        ):
            return 0
        sys.stderr.write("OwO Control did not confirm the requested file\n")
        return 1

    err_lower = (proc.stderr or "").lower()
    if (
        proc.returncode != 124
        and not any(tok in err_lower for tok in SECURITY_OR_TIMEOUT)
        and any(tok in err_lower for tok in OFFLINE_MARKERS)
    ):
        return 2

    if proc.stderr:
        sys.stderr.write(proc.stderr)
    return 1


def main(argv: list[str] | None = None) -> int:
    """CLI entry point."""
    args = sys.argv[1:] if argv is None else argv
    if not args:
        sys.stderr.write(
            "usage: artifact_lib.py find-tomllib-python | parse-harness-toml <path> | "
            "parse-config-json <json> | open-in-control <owo-cli> <target>\n"
        )
        return 2
    cmd = args[0]
    if cmd == "find-tomllib-python":
        found = find_tomllib_python()
        if not found:
            return 1
        sys.stdout.write(found + "\n")
        return 0
    if cmd == "parse-harness-toml":
        if len(args) != 2:
            return 2
        return parse_harness_toml(args[1])
    if cmd == "parse-config-json":
        if len(args) != 2:
            return 2
        return parse_config_json(args[1])
    if cmd == "open-in-control":
        if len(args) != 3:
            return 2
        return open_in_control(args[1], args[2])
    sys.stderr.write(f"artifact_lib.py: unknown command {cmd}\n")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())

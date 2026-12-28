#!/usr/bin/env python3
"""Fail-closed Claude/Codex marketplace and plugin helpers for owo-sync."""

from __future__ import annotations

import json
import os
import subprocess
import sys


PLUGIN_ID = "owo-harness@owo-harness"
MARKETPLACE_NAME = "owo-harness"
UNTRACKED_PATHS = (
    "hooks/",
    "scripts/",
    "skills/",
    "rules/",
    ".claude-plugin/",
    ".codex-plugin/",
    ".agents/",
    ".opencode/",
    ".pi/",
    "plugin.json",
    "hooks.json",
    "package.json",
)


def die(message: str, code: int = 1) -> None:
    sys.stderr.write(f"owo-sync: error: {message}\n")
    sys.exit(code)


def run_host(argv: list[str]) -> subprocess.CompletedProcess[str]:
    try:
        return subprocess.run(
            argv,
            check=False,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
    except OSError as exc:
        die(f"failed to execute {argv[0]}: {exc}", 2)


def real_path(path: str) -> str:
    return os.path.realpath(path)


def load_json_text(text: str, label: str) -> object:
    try:
        return json.loads(text)
    except ValueError as exc:
        die(f"invalid JSON from {label}: {exc}", 2)
        raise


def marketplace_entries(host: str) -> list[dict]:
    if host == "claude":
        proc = run_host(["claude", "plugin", "marketplace", "list", "--json"])
        if proc.returncode != 0:
            die(f"claude plugin marketplace list --json failed: {proc.stderr.strip()}", 2)
        data = load_json_text(proc.stdout or "[]", "claude marketplace list")
        if not isinstance(data, list):
            die("claude marketplace list --json did not return a list", 2)
        return [item for item in data if isinstance(item, dict)]
    if host == "codex":
        proc = run_host(["codex", "plugin", "marketplace", "list", "--json"])
        if proc.returncode != 0:
            die(f"codex plugin marketplace list --json failed: {proc.stderr.strip()}", 2)
        data = load_json_text(proc.stdout or "{}", "codex marketplace list")
        if not isinstance(data, dict) or not isinstance(data.get("marketplaces"), list):
            die("codex marketplace list --json missing marketplaces list", 2)
        return [item for item in data["marketplaces"] if isinstance(item, dict)]
    die(f"unsupported host: {host}", 2)
    return []


def marketplace_path(host: str, entry: dict) -> str:
    if host == "claude":
        for key in ("path", "installLocation"):
            value = entry.get(key)
            if isinstance(value, str) and value:
                return value
        return ""
    root = entry.get("root")
    if isinstance(root, str) and root:
        return root
    source = entry.get("marketplaceSource")
    if isinstance(source, dict):
        value = source.get("source")
        if isinstance(value, str) and value:
            return value
    return ""


def cmd_marketplace_status(host: str, repo_dir: str) -> None:
    expected = real_path(repo_dir)
    for entry in marketplace_entries(host):
        name = entry.get("name")
        if name != MARKETPLACE_NAME:
            continue
        recorded = marketplace_path(host, entry)
        if not recorded:
            print(f"conflict:missing-path")
            sys.exit(3)
        if real_path(recorded) != expected:
            print(f"conflict:{recorded}")
            sys.exit(3)
        print("owned")
        return
    print("missing")


def plugin_records(host: str) -> list[dict]:
    if host == "claude":
        proc = run_host(["claude", "plugin", "list", "--json"])
        if proc.returncode != 0:
            die(f"claude plugin list --json failed: {proc.stderr.strip()}", 2)
        data = load_json_text(proc.stdout or "[]", "claude plugin list")
        if not isinstance(data, list):
            die("claude plugin list --json did not return a list", 2)
        return [item for item in data if isinstance(item, dict)]
    if host == "codex":
        proc = run_host(["codex", "plugin", "list", "--json"])
        if proc.returncode != 0:
            die(f"codex plugin list --json failed: {proc.stderr.strip()}", 2)
        data = load_json_text(proc.stdout or "{}", "codex plugin list")
        if not isinstance(data, dict) or not isinstance(data.get("installed"), list):
            die("codex plugin list --json missing installed list", 2)
        return [item for item in data["installed"] if isinstance(item, dict)]
    die(f"unsupported host: {host}", 2)
    return []


def find_plugin(host: str) -> dict | None:
    for item in plugin_records(host):
        ident = item.get("id") if host == "claude" else item.get("pluginId")
        name = item.get("name")
        if ident == PLUGIN_ID or name == "owo-harness":
            return item
    return None


def plugin_snapshot(host: str) -> dict:
    item = find_plugin(host)
    if item is None:
        return {"installed": False, "enabled": False, "version": ""}
    enabled = item.get("enabled")
    version = item.get("version")
    return {
        "installed": True,
        "enabled": enabled is not False,
        "version": version if isinstance(version, str) else "",
    }


def cmd_plugin_status(host: str) -> None:
    json.dump(plugin_snapshot(host), sys.stdout, separators=(",", ":"))
    sys.stdout.write("\n")


def cmd_plugin_field(host: str, field: str) -> None:
    snap = plugin_snapshot(host)
    if field not in snap:
        die(f"unknown plugin field: {field}", 2)
    value = snap[field]
    if isinstance(value, bool):
        print("1" if value else "0")
        return
    print(value)


def cmd_read_back(host: str, expect_version: str, expect_enabled: str) -> None:
    snap = plugin_snapshot(host)
    want_enabled = expect_enabled == "true"
    if not snap["installed"]:
        die(f"{host} read-back failed: {PLUGIN_ID} is not installed")
    if bool(snap["enabled"]) != want_enabled:
        die(
            f"{host} read-back failed: enabled={snap['enabled']} expected {want_enabled}"
        )
    if expect_version and snap["version"] != expect_version:
        die(
            f"{host} read-back failed: version {snap['version']!r} expected {expect_version!r}"
        )
    print("ok")


def cmd_untracked(repo_dir: str) -> None:
    git_dir = os.path.join(repo_dir, ".git")
    if not os.path.exists(git_dir):
        return
    try:
        proc = subprocess.run(
            [
                "git",
                "-C",
                repo_dir,
                "ls-files",
                "--others",
                "--exclude-standard",
                "--",
                *UNTRACKED_PATHS,
            ],
            check=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
    except (OSError, subprocess.CalledProcessError) as exc:
        die(f"failed to list untracked plugin files in {repo_dir}: {exc}", 2)
        return
    stray = [line for line in proc.stdout.splitlines() if line]
    if stray:
        sys.stderr.write(
            "owo-sync: error: untracked plugin files refuse sync "
            "(pass --allow-dirty to override):\n"
        )
        for path in stray:
            sys.stderr.write(f"  {path}\n")
        sys.exit(1)


def cmd_plugin_version(repo_dir: str, host: str) -> None:
    candidates = []
    if host == "claude":
        candidates.append(os.path.join(repo_dir, ".claude-plugin", "plugin.json"))
    else:
        candidates.append(os.path.join(repo_dir, ".codex-plugin", "plugin.json"))
    candidates.append(os.path.join(repo_dir, "plugin.json"))
    last_error = "no plugin manifest found"
    for path in candidates:
        if not os.path.isfile(path):
            continue
        try:
            with open(path, encoding="utf-8") as fh:
                data = json.load(fh)
        except (OSError, ValueError) as exc:
            last_error = f"failed to read {path}: {exc}"
            continue
        version = data.get("version") if isinstance(data, dict) else None
        if isinstance(version, str) and version:
            print(version)
            return
        last_error = f"missing version in {path}"
    die(last_error, 2)


def cmd_json_ok(mode: str, message: str) -> None:
    json.dump({"ok": True, "mode": mode, "message": message}, sys.stdout)
    sys.stdout.write("\n")


def cmd_json_error(code: str, summary: str, cause: str, hint: str) -> None:
    json.dump(
        {
            "ok": False,
            "error": {
                "code": code,
                "summary": summary[:120],
                "cause": cause,
                "remediation_hint": hint,
                "retryable": False,
            },
        },
        sys.stdout,
    )
    sys.stdout.write("\n")


def usage() -> None:
    sys.stderr.write(
        "usage: sync_hosts.py marketplace-status|plugin-status|plugin-field|read-back|"
        "untracked|plugin-version|json-ok|json-error ...\n"
    )
    sys.exit(2)


def main(argv: list[str]) -> None:
    if len(argv) < 2:
        usage()
    cmd = argv[1]
    if cmd == "marketplace-status":
        host = ""
        repo = ""
        idx = 2
        while idx < len(argv):
            if argv[idx] == "--host" and idx + 1 < len(argv):
                host = argv[idx + 1]
                idx += 2
                continue
            if argv[idx] == "--repo" and idx + 1 < len(argv):
                repo = argv[idx + 1]
                idx += 2
                continue
            usage()
        if not host or not repo:
            usage()
        cmd_marketplace_status(host, repo)
        return
    if cmd == "plugin-status":
        host = ""
        idx = 2
        while idx < len(argv):
            if argv[idx] == "--host" and idx + 1 < len(argv):
                host = argv[idx + 1]
                idx += 2
                continue
            usage()
        if not host:
            usage()
        cmd_plugin_status(host)
        return
    if cmd == "plugin-field":
        host = ""
        field = ""
        idx = 2
        while idx < len(argv):
            if argv[idx] == "--host" and idx + 1 < len(argv):
                host = argv[idx + 1]
                idx += 2
                continue
            if argv[idx] == "--field" and idx + 1 < len(argv):
                field = argv[idx + 1]
                idx += 2
                continue
            usage()
        if not host or not field:
            usage()
        cmd_plugin_field(host, field)
        return
    if cmd == "read-back":
        host = ""
        version = ""
        enabled = "true"
        idx = 2
        while idx < len(argv):
            if argv[idx] == "--host" and idx + 1 < len(argv):
                host = argv[idx + 1]
                idx += 2
                continue
            if argv[idx] == "--expect-version" and idx + 1 < len(argv):
                version = argv[idx + 1]
                idx += 2
                continue
            if argv[idx] == "--expect-enabled" and idx + 1 < len(argv):
                enabled = argv[idx + 1]
                idx += 2
                continue
            usage()
        if not host:
            usage()
        cmd_read_back(host, version, enabled)
        return
    if cmd == "untracked" and len(argv) == 3:
        cmd_untracked(argv[2])
        return
    if cmd == "plugin-version":
        host = ""
        repo = ""
        idx = 2
        while idx < len(argv):
            if argv[idx] == "--host" and idx + 1 < len(argv):
                host = argv[idx + 1]
                idx += 2
                continue
            if argv[idx] == "--repo" and idx + 1 < len(argv):
                repo = argv[idx + 1]
                idx += 2
                continue
            usage()
        if not host or not repo:
            usage()
        cmd_plugin_version(repo, host)
        return
    if cmd == "json-ok" and len(argv) == 4:
        cmd_json_ok(argv[2], argv[3])
        return
    if cmd == "json-error" and len(argv) == 6:
        cmd_json_error(argv[2], argv[3], argv[4], argv[5])
        return
    usage()


if __name__ == "__main__":
    main(sys.argv)

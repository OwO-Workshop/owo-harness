#!/usr/bin/env python3
"""Fail-closed Claude/Codex marketplace and plugin helpers for owo-sync."""

from __future__ import annotations

import errno
import json
import os
import re
import stat
import subprocess
import sys


PLUGIN_ID = "owo-harness@owo-harness"
MARKETPLACE_NAME = "owo-harness"
SHA40_RE = re.compile(r"\A[0-9a-fA-F]{40}\Z")
PLUGIN_NAME_RE = re.compile(r"\A[A-Za-z0-9][A-Za-z0-9._-]*\Z")
NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)
NONBLOCK = getattr(os, "O_NONBLOCK", 0)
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


class SyncHostError(Exception):
    """Fail-closed validation or I/O error raised by sync_hosts helpers."""


def die(message: str, code: int = 1) -> None:
    sys.stderr.write(f"owo-sync: error: {message}\n")
    sys.exit(code)


def _refuse_symlink_path(path: str) -> None:
    try:
        st = os.lstat(path)
    except OSError as exc:
        if exc.errno == errno.ENOENT:
            return
        raise SyncHostError(f"failed to inspect {path}: {exc}") from exc
    if stat.S_ISLNK(st.st_mode):
        raise SyncHostError(f"refusing symlink path: {path}")


def _read_regular_json(path: str, label: str, required: bool = False) -> object | None:
    try:
        st = os.lstat(path)
    except OSError as exc:
        if exc.errno == errno.ENOENT and not required:
            return None
        raise SyncHostError(f"failed to inspect {label} ({path}): {exc}") from exc
    if stat.S_ISLNK(st.st_mode):
        raise SyncHostError(f"refusing symlink {label}: {path}")
    if not stat.S_ISREG(st.st_mode):
        raise SyncHostError(f"{label} must be a regular file: {path}")
    fd = -1
    try:
        fd = os.open(path, os.O_RDONLY | NOFOLLOW | NONBLOCK)
        fst = os.fstat(fd)
        if not stat.S_ISREG(fst.st_mode):
            raise SyncHostError(f"{label} must be a regular file: {path}")
        fh = os.fdopen(fd, "r", encoding="utf-8")
        fd = -1
        with fh:
            return json.load(fh)
    except SyncHostError:
        raise
    except (OSError, ValueError) as exc:
        raise SyncHostError(f"invalid or unreadable {label} ({path}): {exc}") from exc
    finally:
        if fd >= 0:
            os.close(fd)


def read_pinned_companions(repo_dir: str) -> list[tuple[str, str, str]]:
    mkt_dir = os.path.join(repo_dir, ".claude-plugin")
    _refuse_symlink_path(mkt_dir)
    mkt_path = os.path.join(mkt_dir, "marketplace.json")
    data = _read_regular_json(mkt_path, "marketplace.json", required=True)
    if not isinstance(data, dict) or not isinstance(data.get("plugins"), list):
        raise SyncHostError(f"invalid marketplace schema in {mkt_path}: missing plugins list")
    companions: list[tuple[str, str, str]] = []
    seen_names: set[str] = set()
    for entry in data["plugins"]:
        if not isinstance(entry, dict):
            continue
        src = entry.get("source")
        if not isinstance(src, dict) or src.get("source") != "github":
            continue
        name = entry.get("name", "")
        sha = src.get("sha", "")
        if not isinstance(name, str) or not PLUGIN_NAME_RE.match(name):
            raise SyncHostError(f"invalid plugin name in {mkt_path}: {name!r}")
        if name in seen_names:
            raise SyncHostError(f"duplicate pinned companion plugin {name!r} in {mkt_path}")
        if not isinstance(sha, str) or not SHA40_RE.match(sha):
            raise SyncHostError(f"invalid 40-char sha for {name!r} in {mkt_path}: {sha!r}")
        seen_names.add(name)
        companions.append((name, f"{name}@{MARKETPLACE_NAME}", sha.lower()))
    return companions


def read_claude_installed_plugins(home_dir: str) -> dict[str, list[dict]] | None:
    claude_dir = os.path.join(home_dir, ".claude")
    plugins_dir = os.path.join(claude_dir, "plugins")
    installed_path = os.path.join(plugins_dir, "installed_plugins.json")
    _refuse_symlink_path(claude_dir)
    _refuse_symlink_path(plugins_dir)
    data = _read_regular_json(installed_path, "installed_plugins.json", required=False)
    if data is None:
        return None
    if not isinstance(data, dict) or "plugins" not in data:
        raise SyncHostError(f"invalid installed_plugins.json ({installed_path}): missing 'plugins' field")
    plugins = data["plugins"]
    records_by_id: dict[str, list[dict]] = {}
    if isinstance(plugins, dict):
        for pid, val in plugins.items():
            if not isinstance(pid, str) or not pid:
                raise SyncHostError(f"invalid plugin key in {installed_path}: {pid!r}")
            if isinstance(val, list):
                for item in val:
                    if not isinstance(item, dict):
                        raise SyncHostError(f"invalid plugin record for {pid!r} in {installed_path}")
                records_by_id[pid] = list(val)
            elif isinstance(val, dict):
                records_by_id[pid] = [val]
            else:
                raise SyncHostError(f"invalid plugin entry for {pid!r} in {installed_path}")
    elif isinstance(plugins, list):
        for item in plugins:
            if isinstance(item, str) and item:
                records_by_id.setdefault(item, []).append({})
            elif isinstance(item, dict):
                pid = item.get("id") or item.get("name")
                if not isinstance(pid, str) or not pid:
                    raise SyncHostError(f"invalid plugin entry in {installed_path}: missing id/name")
                records_by_id.setdefault(pid, []).append(item)
            else:
                raise SyncHostError(f"invalid plugin list item in {installed_path}")
    else:
        raise SyncHostError(f"invalid installed_plugins.json ({installed_path}): 'plugins' must be object or list")
    return records_by_id


def _record_scope(rec: dict) -> str:
    scope = rec.get("scope")
    if scope is None:
        return "user"
    if isinstance(scope, str) and scope:
        return scope
    return "unknown"


def _read_claude_disabled_user_plugins(home_dir: str) -> set[str]:
    settings_path = os.path.join(home_dir, ".claude", "settings.json")
    _refuse_symlink_path(settings_path)
    try:
        data = _read_regular_json(settings_path, "settings.json", required=False)
    except SyncHostError:
        # Fail closed toward checking SHAs when settings.json is malformed;
        # print_permissions_deny_advice reports settings.json parse warnings separately.
        return set()
    if not isinstance(data, dict):
        return set()
    enabled_plugins = data.get("enabledPlugins")
    if not isinstance(enabled_plugins, dict):
        return set()
    return {
        pid
        for pid, enabled in enabled_plugins.items()
        if isinstance(pid, str) and enabled is False
    }


def evaluate_companion_sha(records: list[dict] | None, expected_sha: str) -> tuple[str, str]:
    if not records:
        return ("missing_sha", "")
    normalized: list[str] = []
    for rec in records:
        raw = rec.get("gitCommitSha")
        if not isinstance(raw, str) or not SHA40_RE.match(raw):
            return ("missing_sha", raw if isinstance(raw, str) else "")
        normalized.append(raw.lower())
    for sha in normalized:
        if sha != expected_sha:
            return ("mismatch", sha)
    return ("match", normalized[0])


def claude_user_plugin_enabled_map() -> dict[str, bool]:
    by_id: dict[str, list[dict]] = {}
    for item in plugin_records("claude"):
        ident = item.get("id")
        if not isinstance(ident, str) or not ident:
            continue
        if _record_scope(item) != "user":
            continue
        by_id.setdefault(ident, []).append(item)
    return {
        ident: all(it.get("enabled") is not False for it in items)
        for ident, items in by_id.items()
    }


def resolve_home_dir(home_dir: str) -> str:
    resolved = home_dir or os.environ.get("HOME", "")
    if not resolved:
        raise SyncHostError("HOME is not set")
    return resolved


def cmd_validate_claude_installed(home_dir: str) -> None:
    try:
        read_claude_installed_plugins(resolve_home_dir(home_dir))
    except SyncHostError as exc:
        die(str(exc), 1)


def cmd_claude_companion_plan(repo_dir: str, home_dir: str) -> None:
    try:
        companions = read_pinned_companions(repo_dir)
        records_by_id = read_claude_installed_plugins(resolve_home_dir(home_dir))
    except SyncHostError as exc:
        die(str(exc), 1)
    user_enabled_map = claude_user_plugin_enabled_map()
    for _name, pid, expected_sha in companions:
        all_records = records_by_id.get(pid) if records_by_id is not None else None
        if pid in user_enabled_map:
            user_records = (
                [r for r in all_records if _record_scope(r) == "user"]
                if all_records is not None
                else None
            )
            status, actual = evaluate_companion_sha(user_records, expected_sha)
            if status == "missing_sha":
                actual_token = "invalid" if actual else "missing"
            else:
                actual_token = actual
            if not user_enabled_map[pid]:
                print(f"disabled\t{pid}\t{expected_sha}\t{actual_token}")
            elif status == "match":
                print(f"match\t{pid}\t{expected_sha}\t{actual_token}")
            else:
                print(f"refresh\t{pid}\t{expected_sha}\t{actual_token}")
        if all_records:
            non_user_by_scope: dict[str, list[dict]] = {}
            for rec in all_records:
                scope = _record_scope(rec)
                if scope != "user":
                    non_user_by_scope.setdefault(scope, []).append(rec)
            for scope in sorted(non_user_by_scope):
                s_status, _s_actual = evaluate_companion_sha(non_user_by_scope[scope], expected_sha)
                if s_status != "match":
                    scope_token = scope if PLUGIN_NAME_RE.match(scope) else "non-user"
                    print(f"warn_scope\t{pid}\t{expected_sha}\t{scope_token}")


def cmd_claude_companion_read_back(repo_dir: str, home_dir: str, plugin_id: str) -> None:
    try:
        companions = read_pinned_companions(repo_dir)
        expected_map = {pid: sha for _name, pid, sha in companions}
        if plugin_id not in expected_map:
            raise SyncHostError(f"{plugin_id!r} is not a pinned companion plugin in marketplace.json")
        expected_sha = expected_map[plugin_id]
        records_by_id = read_claude_installed_plugins(resolve_home_dir(home_dir))
    except SyncHostError as exc:
        die(str(exc), 1)
    if records_by_id is None:
        die(f"claude companion read-back failed for {plugin_id!r}: installed_plugins.json is missing")
    all_records = records_by_id.get(plugin_id)
    user_records = (
        [r for r in all_records if _record_scope(r) == "user"]
        if all_records is not None
        else None
    )
    status, actual = evaluate_companion_sha(user_records, expected_sha)
    if status != "match":
        shown = actual if actual else "<missing>"
        die(
            f"claude companion read-back failed for {plugin_id}: "
            f"gitCommitSha {shown!r} expected {expected_sha!r}"
        )
    user_enabled_map = claude_user_plugin_enabled_map()
    if plugin_id not in user_enabled_map:
        die(f"claude companion read-back failed for {plugin_id}: plugin is not installed")
    if not user_enabled_map[plugin_id]:
        die(f"claude companion read-back failed for {plugin_id}: plugin is disabled after install")
    print("ok")


def cmd_claude_companion_doctor(repo_dir: str, home_dir: str) -> None:
    try:
        companions = read_pinned_companions(repo_dir)
    except SyncHostError as exc:
        print(f"FAIL  could not inspect marketplace.json companion pins: {exc}")
        sys.exit(1)
    try:
        resolved_home = resolve_home_dir(home_dir)
        records_by_id = read_claude_installed_plugins(resolved_home)
    except SyncHostError as exc:
        print(f"FAIL  could not inspect installed_plugins.json: {exc}")
        sys.exit(1)
    if records_by_id is None:
        print("OK    no installed Claude companion plugins to verify")
        return
    try:
        disabled_user_plugins = _read_claude_disabled_user_plugins(resolved_home)
    except SyncHostError as exc:
        print(f"FAIL  could not inspect settings.json: {exc}")
        sys.exit(1)
    checked = 0
    failed = 0
    for _name, pid, expected_sha in companions:
        records = records_by_id.get(pid)
        if not records:
            continue
        user_records = [r for r in records if _record_scope(r) == "user"]
        non_user_by_scope: dict[str, list[dict]] = {}
        for rec in records:
            scope = _record_scope(rec)
            if scope != "user":
                non_user_by_scope.setdefault(scope, []).append(rec)
        if user_records:
            checked += 1
            status, actual = evaluate_companion_sha(user_records, expected_sha)
            if pid in disabled_user_plugins:
                if status == "match":
                    print(f"OK    Claude companion plugin {pid} SHA matches pinned {expected_sha} (disabled)")
                else:
                    shown = actual if actual else "<missing>"
                    print(
                        f"OK    Claude companion plugin {pid} is disabled "
                        f"(SHA refresh skipped; installed {shown!r}, pinned {expected_sha})"
                    )
            elif status == "match":
                print(f"OK    Claude companion plugin {pid} SHA matches pinned {expected_sha}")
            elif status == "missing_sha":
                detail = f" ({actual!r})" if actual else ""
                print(
                    f"FAIL  Claude companion plugin {pid} missing or invalid gitCommitSha{detail}, "
                    f"expected {expected_sha} (run owo-sync)"
                )
                failed += 1
            else:
                print(
                    f"FAIL  Claude companion plugin {pid} SHA mismatch: "
                    f"installed {actual}, expected {expected_sha} (run owo-sync)"
                )
                failed += 1
        for scope in sorted(non_user_by_scope):
            checked += 1
            safe_scope = scope if PLUGIN_NAME_RE.match(scope) else repr(scope)
            status, actual = evaluate_companion_sha(non_user_by_scope[scope], expected_sha)
            if status == "match":
                print(f"OK    Claude companion plugin {pid} ({safe_scope} scope) SHA matches pinned {expected_sha}")
            elif status == "missing_sha":
                detail = f" ({actual!r})" if actual else ""
                print(
                    f"FAIL  Claude companion plugin {pid} ({safe_scope} scope) missing or invalid "
                    f"gitCommitSha{detail}, expected {expected_sha} "
                    f"(reinstall with --scope {safe_scope} in its project)"
                )
                failed += 1
            else:
                print(
                    f"FAIL  Claude companion plugin {pid} ({safe_scope} scope) SHA mismatch: "
                    f"installed {actual}, expected {expected_sha} "
                    f"(reinstall with --scope {safe_scope} in its project)"
                )
                failed += 1
    if checked == 0:
        print("OK    no installed Claude companion plugins to verify")
    if failed > 0:
        sys.exit(1)


def run_host(argv: list[str]) -> subprocess.CompletedProcess[str]:
    try:
        return subprocess.run(
            argv,
            check=False,
            stdin=subprocess.DEVNULL,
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
        "untracked|plugin-version|validate-claude-installed|claude-companion-plan|"
        "claude-companion-read-back|claude-companion-doctor|json-ok|json-error ...\n"
    )
    sys.exit(2)


def _parse_flags(args: list[str], allowed: set[str]) -> dict[str, str]:
    parsed: dict[str, str] = {}
    idx = 0
    while idx < len(args):
        flag = args[idx]
        if flag in allowed and idx + 1 < len(args):
            parsed[flag] = args[idx + 1]
            idx += 2
            continue
        usage()
    return parsed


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
    if cmd == "validate-claude-installed":
        flags = _parse_flags(argv[2:], {"--home"})
        cmd_validate_claude_installed(flags.get("--home", ""))
        return
    if cmd == "claude-companion-plan":
        flags = _parse_flags(argv[2:], {"--repo", "--home"})
        repo = flags.get("--repo", "")
        if not repo:
            usage()
        cmd_claude_companion_plan(repo, flags.get("--home", ""))
        return
    if cmd == "claude-companion-read-back":
        flags = _parse_flags(argv[2:], {"--repo", "--home", "--plugin"})
        repo = flags.get("--repo", "")
        plugin_id = flags.get("--plugin", "")
        if not repo or not plugin_id:
            usage()
        cmd_claude_companion_read_back(repo, flags.get("--home", ""), plugin_id)
        return
    if cmd == "claude-companion-doctor":
        flags = _parse_flags(argv[2:], {"--repo", "--home"})
        repo = flags.get("--repo", "")
        if not repo:
            usage()
        cmd_claude_companion_doctor(repo, flags.get("--home", ""))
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

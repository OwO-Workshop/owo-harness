#!/usr/bin/env python3
"""Deterministic 30-day revert-rate, repeat-finding, and quality-gate metrics.

Stdlib only. Zero network calls unless --gh is passed. Failed reads emit
explicit unknown/null values, never a silent zero.
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
import os
import re
import subprocess
import sys
from pathlib import Path

REVERT_GREP = "^Revert"
RATCHET_RE = re.compile(r"ratchet-candidate:\s*(.+)$")
STEP6_RE = re.compile(r"step 6: back to step 3")
BULLET_RE = re.compile(r"^[ \t]*([-*][ \t]+)?")
ISSUE_PREFIX_RE = re.compile(r"^- #\d+ \| ")
RATE_PAUSE = 0.10
REVERTS_7D_PAUSE = 2
REPEAT_GE3 = 3
REPEAT_GE2 = 2


class MetricsError(Exception):
    """Structured CLI error with a nonzero exit code."""

    def __init__(self, code: int, payload: dict):
        super().__init__(payload.get("summary", "audit-metrics error"))
        self.code = code
        self.payload = payload


def emit_error(code: str, summary: str, cause: str, hint: str, exit_code: int = 2) -> None:
    payload = {
        "code": code,
        "summary": summary,
        "cause": cause,
        "remediation_hint": hint,
    }
    sys.stderr.write(json.dumps(payload, sort_keys=True) + "\n")
    raise SystemExit(exit_code)


def resolve_owo_home() -> Path:
    explicit = os.getenv("OWO_HOME", "").strip()
    if explicit:
        return Path(explicit)
    home = os.getenv("HOME", "").strip()
    if not home:
        emit_error(
            "missing_home",
            "OWO_HOME and HOME are unset",
            "audit-metrics needs an audit directory",
            "set OWO_HOME or pass --audit-dir",
        )
    owo = Path(home) / ".owo"
    if owo.exists():
        return owo
    legacy = Path(home) / "context"
    if legacy.exists():
        return legacy
    return owo


def run_git(repo_dir: Path, args: list[str]) -> subprocess.CompletedProcess[str]:
    try:
        return subprocess.run(
            ["git", "-C", str(repo_dir), *args],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
    except OSError as err:
        raise MetricsError(
            4,
            {
                "code": "git_exec_failed",
                "summary": "could not execute git",
                "cause": str(err),
                "remediation_hint": "install git and pass a readable --repo-dir",
            },
        ) from err


def count_reverts(repo_dir: Path, days: int) -> int | None:
    proc = run_git(
        repo_dir,
        [
            "log",
            f"--since={days} days ago",
            f"--grep={REVERT_GREP}",
            "--pretty=format:%H",
        ],
    )
    if proc.returncode != 0:
        return None
    lines = [line for line in proc.stdout.splitlines() if line.strip()]
    return len(lines)


def derive_project_slug(repo_dir: Path, explicit: str | None) -> str:
    if explicit:
        if ".." in explicit or "/" in explicit or explicit.startswith("."):
            emit_error(
                "invalid_project",
                "invalid --project slug",
                explicit,
                "pass a slug like OwO-Workshop-owo-harness",
            )
        return explicit
    proc = run_git(repo_dir, ["config", "--get", "remote.origin.url"])
    if proc.returncode == 0 and proc.stdout.strip():
        url = proc.stdout.strip().rstrip("/")
        if url.endswith(".git"):
            url = url[:-4]
        match = re.search(r"github\.com[:/]([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)$", url)
        if match:
            return f"{match.group(1)}-{match.group(2)}"
    return re.sub(r"[^A-Za-z0-9._-]+", "-", repo_dir.name).strip(".-") or "project"


def normalize_class(line: str) -> str | None:
    text = BULLET_RE.sub("", line).rstrip()
    text = ISSUE_PREFIX_RE.sub("", text)
    ratchet = RATCHET_RE.search(text)
    if ratchet:
        body = ratchet.group(1).strip()
        klass = body.split("->", 1)[0].strip()
        return klass or None
    if STEP6_RE.search(text):
        return "step 6: back to step 3"
    return None


def read_audit_classes(path: Path) -> list[str] | None:
    if not path.exists():
        return []
    try:
        text = path.read_text(encoding="utf-8")
    except OSError:
        return None
    classes: list[str] = []
    in_queue = False
    for raw in text.splitlines():
        line = raw[:-1] if raw.endswith("\r") else raw
        if line.startswith("## "):
            in_queue = line.strip() == "## Ratchet queue"
            continue
        if not in_queue:
            continue
        klass = normalize_class(line)
        if klass:
            classes.append(klass)
    return classes


def count_classes(classes: list[str]) -> dict[str, int]:
    counts: dict[str, int] = {}
    for klass in classes:
        counts[klass] = counts.get(klass, 0) + 1
    return counts


def gh_merged_pr_count(repo_dir: Path, days: int) -> int | None:
    proc_remote = run_git(repo_dir, ["config", "--get", "remote.origin.url"])
    if proc_remote.returncode != 0:
        return None
    url = proc_remote.stdout.strip()
    match = re.search(r"github\.com[:/]([A-Za-z0-9._-]+/[A-Za-z0-9._-]+?)(?:\.git)?/?$", url)
    if not match:
        return None
    slug = match.group(1)
    try:
        proc = subprocess.run(
            [
                "gh",
                "api",
                f"repos/{slug}/pulls?state=closed&per_page=100",
                "--paginate",
                "--slurp",
            ],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
    except OSError:
        return None
    if proc.returncode != 0:
        return None
    try:
        raw = json.loads(proc.stdout)
    except json.JSONDecodeError:
        return None
    pages = raw if isinstance(raw, list) else []
    count = 0
    cutoff = datetime.now(timezone.utc).timestamp() - (days * 86400)
    for page in pages:
        rows = page if isinstance(page, list) else [page]
        for row in rows:
            if not isinstance(row, dict) or not row.get("merged_at"):
                continue
            merged_at = str(row.get("merged_at"))
            try:
                stamp = datetime.fromisoformat(merged_at.replace("Z", "+00:00")).timestamp()
            except ValueError:
                return None
            if stamp >= cutoff:
                count += 1
    return count


def quality_gate(
    revert_rate: float | None,
    reverts_7d: int | None,
    repeat_ge3: list[str] | None,
    git_ok: bool,
    audit_ok: bool,
) -> tuple[str, list[str]]:
    reasons: list[str] = []
    if not git_ok or reverts_7d is None:
        return "unknown", ["git revert read failed"]
    if not audit_ok or repeat_ge3 is None:
        return "unknown", ["audit ratchet read failed"]
    if revert_rate is None:
        # 7d and repeat-class triggers can still fire without a denominator.
        if reverts_7d >= REVERTS_7D_PAUSE:
            reasons.append(f"reverts_7d {reverts_7d} >= {REVERTS_7D_PAUSE}")
        if repeat_ge3:
            reasons.append("repeat_classes_ge3 is non-empty")
        if reasons:
            return "pause_dispatch", reasons
        return "unknown", ["merged PR denominator omitted or unreadable"]
    if revert_rate > RATE_PAUSE:
        reasons.append(f"revert_rate_30d {revert_rate} > {RATE_PAUSE}")
    if reverts_7d >= REVERTS_7D_PAUSE:
        reasons.append(f"reverts_7d {reverts_7d} >= {REVERTS_7D_PAUSE}")
    if repeat_ge3:
        reasons.append("repeat_classes_ge3 is non-empty")
    if reasons:
        return "pause_dispatch", reasons
    return "ok", []


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(prog="audit-metrics.py", add_help=True)
    parser.add_argument("--repo-dir", default=".")
    parser.add_argument("--audit-dir", default=None)
    parser.add_argument("--project", default=None)
    parser.add_argument("--all-projects", action="store_true")
    parser.add_argument("--merged-prs", default=None)
    parser.add_argument("--gh", action="store_true")
    parser.add_argument("--window-days", default="30")
    parser.add_argument("--json", action="store_true")
    try:
        return parser.parse_args(argv)
    except SystemExit as err:
        if err.code == 0:
            raise
        emit_error(
            "invalid_args",
            "invalid audit-metrics arguments",
            "argparse rejected the command line",
            "run python3 tools/ticket/audit-metrics.py --help",
        )
        raise


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    try:
        window_days = int(args.window_days)
    except (TypeError, ValueError):
        emit_error(
            "invalid_window_days",
            "invalid --window-days",
            str(args.window_days),
            "pass a positive integer such as 30",
        )
    if window_days <= 0:
        emit_error(
            "invalid_window_days",
            "invalid --window-days",
            str(window_days),
            "pass a positive integer such as 30",
        )

    repo_dir = Path(args.repo_dir).resolve()
    audit_dir = Path(args.audit_dir).resolve() if args.audit_dir else resolve_owo_home() / "audits"
    project = derive_project_slug(repo_dir, args.project)

    git_probe = run_git(repo_dir, ["rev-parse", "--is-inside-work-tree"])
    git_ok = git_probe.returncode == 0 and git_probe.stdout.strip() == "true"
    reverts_30d = count_reverts(repo_dir, window_days) if git_ok else None
    reverts_7d = count_reverts(repo_dir, 7) if git_ok else None
    if reverts_30d is None or reverts_7d is None:
        git_ok = False

    merged_prs: int | None
    if args.merged_prs is not None:
        try:
            merged_prs = int(args.merged_prs)
        except ValueError:
            emit_error(
                "invalid_merged_prs",
                "invalid --merged-prs",
                str(args.merged_prs),
                "pass a non-negative integer denominator",
            )
        if merged_prs < 0:
            emit_error(
                "invalid_merged_prs",
                "invalid --merged-prs",
                str(merged_prs),
                "pass a non-negative integer denominator",
            )
    elif args.gh:
        merged_prs = gh_merged_pr_count(repo_dir, window_days)
    else:
        merged_prs = None

    revert_rate: float | None
    if not git_ok or reverts_30d is None or merged_prs is None:
        revert_rate = None
        merged_out: int | None = merged_prs if merged_prs is not None and git_ok else None
        reverts_out: int | None = reverts_30d if git_ok else None
    elif merged_prs == 0:
        revert_rate = None
        merged_out = 0
        reverts_out = reverts_30d
    else:
        revert_rate = reverts_30d / merged_prs
        merged_out = merged_prs
        reverts_out = reverts_30d

    audit_path = audit_dir / f"{project}.md"
    classes = read_audit_classes(audit_path)
    audit_ok = classes is not None
    counts = count_classes(classes or [])
    repeat_ge2 = sorted(k for k, n in counts.items() if n >= REPEAT_GE2)
    repeat_ge3 = sorted(k for k, n in counts.items() if n >= REPEAT_GE3)

    cross_project: list[dict] = []
    if args.all_projects:
        seen: dict[str, set[str]] = {}
        if audit_dir.is_dir():
            for path in sorted(audit_dir.glob("*.md")):
                other = read_audit_classes(path)
                if other is None:
                    audit_ok = False
                    continue
                for klass in set(other):
                    seen.setdefault(klass, set()).add(path.stem)
        elif not audit_dir.exists():
            pass
        else:
            audit_ok = False
        cross_project = [
            {"class": klass, "projects": sorted(projects)}
            for klass, projects in sorted(seen.items())
            if len(projects) >= 2
        ]

    gate, reasons = quality_gate(
        revert_rate,
        reverts_7d if git_ok else None,
        repeat_ge3 if audit_ok else None,
        git_ok,
        audit_ok,
    )

    payload = {
        "project": project,
        "window_days": window_days,
        "reverts_30d": reverts_out if git_ok else None,
        "reverts_7d": reverts_7d if git_ok else None,
        "merged_prs_30d": merged_out if git_ok or merged_prs is not None else None,
        "revert_rate_30d": revert_rate,
        "repeat_classes_ge2": repeat_ge2 if audit_ok else None,
        "repeat_classes_ge3": repeat_ge3 if audit_ok else None,
        "cross_project_classes": cross_project if args.all_projects else [],
        "quality_gate": gate,
        "reasons": reasons,
    }
    if not git_ok:
        payload["merged_prs_30d"] = None
        payload["revert_rate_30d"] = None
        payload["reverts_30d"] = None
        payload["reverts_7d"] = None

    if args.json:
        print(json.dumps(payload, sort_keys=True))
    else:
        print(f"project={project} window_days={window_days}")
        print(f"reverts_30d={payload['reverts_30d']} reverts_7d={payload['reverts_7d']}")
        print(f"merged_prs_30d={payload['merged_prs_30d']} revert_rate_30d={payload['revert_rate_30d']}")
        print(f"repeat_classes_ge2={payload['repeat_classes_ge2']}")
        print(f"repeat_classes_ge3={payload['repeat_classes_ge3']}")
        print(f"quality_gate={gate} reasons={reasons}")
        if args.all_projects:
            print(f"cross_project_classes={cross_project}")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except MetricsError as err:
        sys.stderr.write(json.dumps(err.payload, sort_keys=True) + "\n")
        raise SystemExit(err.code)

#!/usr/bin/env python3
"""Enforce PROG-030 exact version pins and PROG-034 single lockfile in CI.

Python 3.11+ stdlib only (tomllib, json, re, pathlib, subprocess).

Usage:
    python3 check-pins-and-lockfiles.py [--root <dir>]

Prints `<file>: <dep-or-dir> -> <positive fix> (PROG-030|PROG-034)` and exits 1
on any violation. Exits 0 when every manifest and lockfile complies.
"""

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tomllib
from typing import Dict, Iterable, List, Optional, Set, Tuple

SKIP_DIRS: Set[str] = {".git", ".owo-spec", "target", "node_modules", ".venv", "venv"}

CARGO_EXACT_RE = re.compile(
    r"^=\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$"
)
JS_EXACT_RE = re.compile(
    r"^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$"
)
REQ_EXACT_RE = re.compile(
    r"^[A-Za-z0-9][A-Za-z0-9._-]*(?:\[[^\]]+\])?\s*==\s*[A-Za-z0-9][A-Za-z0-9._+!-]*$"
)

CARGO_DEP_SECTIONS = ("dependencies", "dev-dependencies", "build-dependencies")
JS_DEP_SECTIONS = (
    "dependencies",
    "devDependencies",
    "optionalDependencies",
    "peerDependencies",
)
JS_LOCKFILES = (
    "package-lock.json",
    "pnpm-lock.yaml",
    "yarn.lock",
    "bun.lock",
    "bun.lockb",
)

PIP_OPTION_PREFIXES = (
    "-r",
    "--requirement",
    "-c",
    "--constraint",
    "-i",
    "--index-url",
    "--extra-index-url",
    "-f",
    "--find-links",
    "--trusted-host",
    "--no-binary",
    "--only-binary",
    "--prefer-binary",
    "--require-hashes",
    "--pre",
    "--no-index",
    "--use-feature",
    "--hash",
    "--no-deps",
)


def is_git_worktree(cwd: Path) -> bool:
    try:
        proc = subprocess.run(
            ["git", "rev-parse", "--is-inside-work-tree"],
            cwd=cwd,
            capture_output=True,
            text=True,
            check=False,
        )
    except OSError:
        return False
    return proc.returncode == 0 and proc.stdout.strip() == "true"


def discover_files(root: Optional[Path]) -> Tuple[Path, Set[Path]]:
    if root is None:
        base = Path.cwd().resolve()
        if is_git_worktree(base):
            try:
                raw = subprocess.check_output(["git", "ls-files", "-z"], cwd=base)
            except (OSError, subprocess.CalledProcessError) as exc:
                raise RuntimeError(f"git ls-files failed in {base}: {exc}") from exc
            files: Set[Path] = set()
            for entry in raw.split(b"\0"):
                if not entry:
                    continue
                try:
                    decoded = entry.decode("utf-8")
                except UnicodeDecodeError as exc:
                    raise RuntimeError(
                        f"git ls-files returned non-UTF-8 path in {base}: {exc}"
                    ) from exc
                if any(part in SKIP_DIRS for part in Path(decoded).parts[:-1]):
                    continue
                candidate = (base / decoded).resolve()
                if candidate.is_file():
                    files.add(candidate)
            return base, files
    else:
        base = root.resolve()
        if not base.exists() or not base.is_dir():
            raise RuntimeError(f"--root path is not an existing directory: {root}")

    def raise_walk_error(exc: OSError) -> None:
        raise RuntimeError(f"failed to walk {base}: {exc}") from exc

    walked: Set[Path] = set()
    for dirpath, dirnames, filenames in os.walk(base, onerror=raise_walk_error):
        dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIRS)
        current = Path(dirpath)
        for name in filenames:
            candidate = (current / name).resolve()
            if candidate.is_file():
                walked.add(candidate)
    return base, walked


def display_path(path: Path, base: Path) -> str:
    try:
        rel = path.relative_to(base)
        return "." if str(rel) == "." else rel.as_posix()
    except ValueError:
        return path.as_posix()


def iter_cargo_dep_tables(data: Dict[str, object]) -> Iterable[Tuple[str, Dict[str, object]]]:
    for section in CARGO_DEP_SECTIONS:
        table = data.get(section)
        if isinstance(table, dict):
            yield section, table

    workspace = data.get("workspace")
    if isinstance(workspace, dict):
        ws_deps = workspace.get("dependencies")
        if isinstance(ws_deps, dict):
            yield "workspace.dependencies", ws_deps

    targets = data.get("target")
    if isinstance(targets, dict):
        for cfg_key, cfg_table in targets.items():
            if not isinstance(cfg_table, dict):
                continue
            for section in CARGO_DEP_SECTIONS:
                table = cfg_table.get(section)
                if isinstance(table, dict):
                    yield f"target.{cfg_key}.{section}", table


def check_cargo_spec(rel_file: str, section: str, name: str, spec: object) -> List[str]:
    label = f"{section}.{name}"
    if isinstance(spec, str):
        if CARGO_EXACT_RE.match(spec):
            return []
        return [
            f"{rel_file}: {label} -> pin version with exact '=x.y.z' instead of '{spec}' (PROG-030)"
        ]

    if not isinstance(spec, dict):
        return [
            f"{rel_file}: {label} -> declare an exact '=x.y.z' version, path, workspace = true, or git + rev (PROG-030)"
        ]

    violations: List[str] = []
    version = spec.get("version")
    if version is not None and not (
        isinstance(version, str) and CARGO_EXACT_RE.match(version)
    ):
        violations.append(
            f"{rel_file}: {label} -> pin version with exact '=x.y.z' instead of '{version}' (PROG-030)"
        )

    if spec.get("workspace") is True:
        return violations

    if "git" in spec:
        rev = spec.get("rev")
        if not isinstance(rev, str) or not rev.strip():
            violations.append(
                f"{rel_file}: {label} -> pin git dependency with an explicit rev = \"<commit-sha>\" (PROG-030)"
            )
        return violations

    if "path" in spec:
        path_val = spec.get("path")
        if not isinstance(path_val, str) or not path_val.strip():
            violations.append(
                f"{rel_file}: {label} -> provide a non-empty path or exact '=x.y.z' version (PROG-030)"
            )
        return violations

    if version is None:
        violations.append(
            f"{rel_file}: {label} -> pin version with exact '=x.y.z' instead of 'None' (PROG-030)"
        )
    return violations


def find_ancestor_lockfiles(
    manifest_dir: Path, base: Path, known_files: Set[Path], names: Tuple[str, ...]
) -> List[str]:
    current = manifest_dir
    while True:
        found = [name for name in names if (current / name) in known_files]
        if found:
            return found
        if current == base or current.parent == current:
            return []
        current = current.parent


def check_cargo_manifest(manifest: Path, base: Path, known_files: Set[Path]) -> List[str]:
    rel_file = display_path(manifest, base)
    try:
        with manifest.open("rb") as fh:
            data = tomllib.load(fh)
    except (OSError, tomllib.TOMLDecodeError) as exc:
        raise RuntimeError(f"{rel_file}: failed to parse TOML: {exc}") from exc

    violations: List[str] = []
    for section, table in iter_cargo_dep_tables(data):
        for dep_name, spec in sorted(table.items()):
            violations.extend(check_cargo_spec(rel_file, section, dep_name, spec))

    if not find_ancestor_lockfiles(manifest.parent, base, known_files, ("Cargo.lock",)):
        rel_dir = display_path(manifest.parent, base)
        violations.append(
            f"{rel_file}: {rel_dir} -> commit a Cargo.lock in this directory or its workspace root (PROG-034)"
        )

    return violations


def check_package_json(manifest: Path, base: Path, known_files: Set[Path]) -> List[str]:
    rel_file = display_path(manifest, base)
    try:
        with manifest.open("r", encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise RuntimeError(f"{rel_file}: failed to parse JSON: {exc}") from exc

    if not isinstance(data, dict):
        raise RuntimeError(f"{rel_file}: expected JSON object at top level")

    violations: List[str] = []
    has_deps = False

    for section in JS_DEP_SECTIONS:
        table = data.get(section)
        if not isinstance(table, dict) or not table:
            continue
        has_deps = True
        for dep_name, spec in sorted(table.items()):
            if isinstance(spec, str) and (
                spec.startswith("workspace:")
                or spec.startswith("file:")
                or JS_EXACT_RE.match(spec)
            ):
                continue
            violations.append(
                f"{rel_file}: {section}.{dep_name} -> pin to an exact version like '1.2.3' (or workspace:/file:) instead of '{spec}' (PROG-030)"
            )

    rel_dir = display_path(manifest.parent, base)
    local_locks = [
        name for name in JS_LOCKFILES if (manifest.parent / name) in known_files
    ]
    if len(local_locks) > 1:
        violations.append(
            f"{rel_file}: {rel_dir} -> keep only one JS/TS lockfile (found: {', '.join(local_locks)}) (PROG-034)"
        )
    elif has_deps and len(local_locks) == 0:
        ancestor_locks = find_ancestor_lockfiles(
            manifest.parent, base, known_files, JS_LOCKFILES
        )
        if len(ancestor_locks) == 0:
            violations.append(
                f"{rel_file}: {rel_dir} -> commit exactly one JS/TS lockfile ({', '.join(JS_LOCKFILES)}) (PROG-034)"
            )
        elif len(ancestor_locks) > 1:
            violations.append(
                f"{rel_file}: {rel_dir} -> keep only one JS/TS lockfile (found: {', '.join(ancestor_locks)}) (PROG-034)"
            )

    return violations


def iter_logical_requirement_lines(text: str) -> Iterable[str]:
    buffer = ""
    for raw_line in text.splitlines():
        if not buffer and raw_line.lstrip().startswith("#"):
            continue
        stripped = raw_line.rstrip()
        if stripped.endswith("\\"):
            buffer += stripped[:-1] + " "
            continue
        combined = buffer + raw_line
        buffer = ""
        cleaned = combined.split("#", 1)[0].strip()
        if cleaned:
            yield cleaned
    if buffer.strip():
        cleaned = buffer.split("#", 1)[0].strip()
        if cleaned:
            yield cleaned


def is_pip_option_line(line: str) -> bool:
    first_token = line.split(None, 1)[0]
    option_name = first_token.split("=", 1)[0]
    return option_name in PIP_OPTION_PREFIXES


def check_requirements_txt(req_file: Path, base: Path) -> List[str]:
    rel_file = display_path(req_file, base)
    try:
        text = req_file.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        raise RuntimeError(f"{rel_file}: failed to read file: {exc}") from exc

    violations: List[str] = []
    for line in iter_logical_requirement_lines(text):
        if is_pip_option_line(line):
            continue
        req_part = line.split(";", 1)[0]
        req_part = re.sub(r"\s+--hash(?:=|\s+)\S+", "", req_part).strip()
        if not REQ_EXACT_RE.match(req_part):
            violations.append(
                f"{rel_file}: {line} -> pin requirement with exact '==<version>' (PROG-030)"
            )
    return violations


def run_audit(root: Optional[Path]) -> List[str]:
    base, known_files = discover_files(root)
    violations: List[str] = []

    for path in sorted(known_files):
        name = path.name
        if name == "Cargo.toml":
            violations.extend(check_cargo_manifest(path, base, known_files))
        elif name == "package.json":
            violations.extend(check_package_json(path, base, known_files))
        elif name.startswith("requirements") and name.endswith(".txt"):
            violations.extend(check_requirements_txt(path, base))

    return violations


def parse_args(argv: Optional[List[str]] = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Enforce PROG-030 exact version pins and PROG-034 single lockfile."
    )
    parser.add_argument(
        "--root",
        type=Path,
        default=None,
        help="Directory to walk instead of default '.' / git ls-files.",
    )
    return parser.parse_args(argv)


def main(argv: Optional[List[str]] = None) -> int:
    args = parse_args(argv)
    try:
        violations = run_audit(args.root)
    except RuntimeError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1

    if violations:
        for line in violations:
            print(line, file=sys.stderr)
        return 1

    return 0


if __name__ == "__main__":
    sys.exit(main())

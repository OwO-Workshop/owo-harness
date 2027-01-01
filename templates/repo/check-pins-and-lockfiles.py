#!/usr/bin/env python3
"""Enforce PROG-030 exact version pins and PROG-034 single lockfile in CI.

Python 3.11+ stdlib only (tomllib, json, re, pathlib, subprocess).

Usage:
    python3 check-pins-and-lockfiles.py [--root <dir>] [--exclude-dir <dir>] [--json]

Prints `<file>: <dep-or-dir> -> <positive fix> (PROG-030|PROG-034)` and exits 1
on any violation. Exits 0 when every manifest, workflow, toolchain pin, and
lockfile complies. `--json` writes one object with `ok` and `violations`.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
try:
    import tomllib
except ModuleNotFoundError:
    tomllib = None
from typing import Dict, Iterable, List, Optional, Sequence, Set, Tuple

DEFAULT_SKIP_DIRS: Set[str] = {
    ".git",
    ".owo-spec",
    "target",
    "node_modules",
    ".venv",
    "venv",
}

CARGO_EXACT_RE = re.compile(
    r"^=\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$"
)
JS_EXACT_RE = re.compile(
    r"^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$"
)
REQ_EXACT_RE = re.compile(
    r"^[A-Za-z0-9][A-Za-z0-9._-]*(?:\[[^\]]+\])?\s*==\s*[A-Za-z0-9][A-Za-z0-9._+!-]*$"
)
SHA40_RE = re.compile(r"^[0-9a-f]{40}$")
SHA40_ANYCASE_RE = re.compile(r"^[0-9a-fA-F]{40}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
USES_LINE_RE = re.compile(r"""^\s*(?:-\s*)?uses:\s*['"]?([^'"\s#]+)['"]?""")
RUST_CHANNEL_RE = re.compile(
    r"^(?:\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?|nightly-\d{4}-\d{2}-\d{2})$"
)
EXACT_TOOL_VERSION_RE = re.compile(r"^v?\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$")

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
PY_LOCKFILES = (
    "uv.lock",
    "poetry.lock",
    "pdm.lock",
    "Pipfile.lock",
)
WORKFLOW_SUFFIXES = {".yml", ".yaml"}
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

Violation = Dict[str, str]


def make_violation(
    file: str,
    item: str,
    hint: str,
    prog: str,
    code: str,
    cause: str,
) -> Violation:
    human = f"{file}: {item} -> {hint} ({prog})"
    return {
        "code": code,
        "file": file,
        "summary": f"{item} failed {prog}",
        "cause": cause,
        "remediation_hint": hint,
        "human": human,
    }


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


def discover_files(
    root: Optional[Path], skip_dirs: Set[str]
) -> Tuple[Path, Set[Path]]:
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
                if any(part in skip_dirs for part in Path(decoded).parts[:-1]):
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
        dirnames[:] = sorted(d for d in dirnames if d not in skip_dirs)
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


def check_cargo_spec(
    rel_file: str, section: str, name: str, spec: object
) -> List[Violation]:
    label = f"{section}.{name}"
    if isinstance(spec, str):
        if CARGO_EXACT_RE.match(spec):
            return []
        return [
            make_violation(
                rel_file,
                label,
                f"pin version with exact '=x.y.z' instead of '{spec}'",
                "PROG-030",
                "unpinned_cargo",
                f"Cargo dependency '{label}' uses '{spec}'",
            )
        ]

    if not isinstance(spec, dict):
        return [
            make_violation(
                rel_file,
                label,
                "declare an exact '=x.y.z' version, path, workspace = true, or git + rev",
                "PROG-030",
                "unpinned_cargo",
                f"Cargo dependency '{label}' is not an exact pin, path, workspace, or git+rev table",
            )
        ]

    violations: List[Violation] = []
    version = spec.get("version")
    if version is not None and not (
        isinstance(version, str) and CARGO_EXACT_RE.match(version)
    ):
        violations.append(
            make_violation(
                rel_file,
                label,
                f"pin version with exact '=x.y.z' instead of '{version}'",
                "PROG-030",
                "unpinned_cargo",
                f"Cargo dependency '{label}' uses version '{version}'",
            )
        )

    if spec.get("workspace") is True:
        return violations

    if "git" in spec:
        rev = spec.get("rev")
        if not isinstance(rev, str) or not rev.strip():
            violations.append(
                make_violation(
                    rel_file,
                    label,
                    'pin git dependency with an explicit rev = "<40-char-commit-sha>"',
                    "PROG-030",
                    "unpinned_cargo_git",
                    f"Cargo git dependency '{label}' has no rev",
                )
            )
        elif not SHA40_ANYCASE_RE.match(rev.strip()):
            violations.append(
                make_violation(
                    rel_file,
                    label,
                    f"pin git dependency rev to a 40-char commit SHA instead of '{rev}'",
                    "PROG-030",
                    "short_cargo_git_rev",
                    f"Cargo git dependency '{label}' uses rev '{rev}'",
                )
            )
        return violations

    if "path" in spec:
        path_val = spec.get("path")
        if not isinstance(path_val, str) or not path_val.strip():
            violations.append(
                make_violation(
                    rel_file,
                    label,
                    "provide a non-empty path or exact '=x.y.z' version",
                    "PROG-030",
                    "invalid_cargo_path",
                    f"Cargo dependency '{label}' has an empty path",
                )
            )
        return violations

    if version is None:
        violations.append(
            make_violation(
                rel_file,
                label,
                "pin version with exact '=x.y.z' instead of 'None'",
                "PROG-030",
                "unpinned_cargo",
                f"Cargo dependency '{label}' has no version",
            )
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


def check_cargo_manifest(
    manifest: Path, base: Path, known_files: Set[Path]
) -> List[Violation]:
    rel_file = display_path(manifest, base)
    try:
        with manifest.open("rb") as fh:
            data = tomllib.load(fh)
    except (OSError, tomllib.TOMLDecodeError) as exc:
        raise RuntimeError(f"{rel_file}: failed to parse TOML: {exc}") from exc

    violations: List[Violation] = []
    for section, table in iter_cargo_dep_tables(data):
        for dep_name, spec in sorted(table.items()):
            violations.extend(check_cargo_spec(rel_file, section, dep_name, spec))

    if not find_ancestor_lockfiles(manifest.parent, base, known_files, ("Cargo.lock",)):
        rel_dir = display_path(manifest.parent, base)
        violations.append(
            make_violation(
                rel_file,
                rel_dir,
                "commit a Cargo.lock in this directory or its workspace root",
                "PROG-034",
                "missing_lockfile",
                f"{rel_dir} has a Cargo.toml and no Cargo.lock",
            )
        )

    return violations


def check_package_json(
    manifest: Path, base: Path, known_files: Set[Path]
) -> List[Violation]:
    rel_file = display_path(manifest, base)
    try:
        with manifest.open("r", encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise RuntimeError(f"{rel_file}: failed to parse JSON: {exc}") from exc

    if not isinstance(data, dict):
        raise RuntimeError(f"{rel_file}: expected JSON object at top level")

    violations: List[Violation] = []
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
                make_violation(
                    rel_file,
                    f"{section}.{dep_name}",
                    f"pin to an exact version like '1.2.3' (or workspace:/file:) instead of '{spec}'",
                    "PROG-030",
                    "unpinned_js",
                    f"package.json dependency '{section}.{dep_name}' uses '{spec}'",
                )
            )

    rel_dir = display_path(manifest.parent, base)
    local_locks = [
        name for name in JS_LOCKFILES if (manifest.parent / name) in known_files
    ]
    if len(local_locks) > 1:
        violations.append(
            make_violation(
                rel_file,
                rel_dir,
                f"keep only one JS/TS lockfile (found: {', '.join(local_locks)})",
                "PROG-034",
                "duplicate_lockfile",
                f"{rel_dir} has multiple JS/TS lockfiles",
            )
        )
    elif has_deps and len(local_locks) == 0:
        ancestor_locks = find_ancestor_lockfiles(
            manifest.parent, base, known_files, JS_LOCKFILES
        )
        if len(ancestor_locks) == 0:
            violations.append(
                make_violation(
                    rel_file,
                    rel_dir,
                    f"commit exactly one JS/TS lockfile ({', '.join(JS_LOCKFILES)})",
                    "PROG-034",
                    "missing_lockfile",
                    f"{rel_dir} has package.json dependencies and no JS/TS lockfile",
                )
            )
        elif len(ancestor_locks) > 1:
            violations.append(
                make_violation(
                    rel_file,
                    rel_dir,
                    f"keep only one JS/TS lockfile (found: {', '.join(ancestor_locks)})",
                    "PROG-034",
                    "duplicate_lockfile",
                    f"{rel_dir} inherits multiple JS/TS lockfiles",
                )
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


def check_requirements_txt(req_file: Path, base: Path) -> List[Violation]:
    rel_file = display_path(req_file, base)
    try:
        text = req_file.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        raise RuntimeError(f"{rel_file}: failed to read file: {exc}") from exc

    violations: List[Violation] = []
    for line in iter_logical_requirement_lines(text):
        if is_pip_option_line(line):
            continue
        req_part = line.split(";", 1)[0]
        req_part = re.sub(r"\s+--hash(?:=|\s+)\S+", "", req_part).strip()
        if not REQ_EXACT_RE.match(req_part):
            violations.append(
                make_violation(
                    rel_file,
                    line,
                    "pin requirement with exact '==<version>'",
                    "PROG-030",
                    "unpinned_python",
                    f"requirement '{line}' is not an exact == pin",
                )
            )
    return violations


def is_workflow_file(path: Path, base: Path) -> bool:
    if path.suffix not in WORKFLOW_SUFFIXES:
        return False
    try:
        rel = path.relative_to(base)
    except ValueError:
        return False
    parts = rel.parts
    return (
        len(parts) >= 3
        and parts[0] == ".github"
        and parts[1] == "workflows"
        and len(parts) == 3
    )


def check_workflow_file(workflow: Path, base: Path) -> List[Violation]:
    rel_file = display_path(workflow, base)
    try:
        text = workflow.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        raise RuntimeError(f"{rel_file}: failed to read file: {exc}") from exc

    violations: List[Violation] = []
    for line_no, raw_line in enumerate(text.splitlines(), start=1):
        stripped = raw_line.lstrip()
        if not stripped or stripped.startswith("#"):
            continue
        match = USES_LINE_RE.match(raw_line)
        if not match:
            continue
        ref = match.group(1)
        location = f"{rel_file}:{line_no}"
        if ref.startswith("./") or ref.startswith(".\\"):
            continue
        if ref.startswith("docker://"):
            digest_sep = "@sha256:"
            if digest_sep not in ref:
                violations.append(
                    make_violation(
                        rel_file,
                        f"{location}: uses {ref}",
                        "pin docker action to docker://<image>@sha256:<64hex>",
                        "PROG-030",
                        "unpinned_docker_action",
                        f"{location} uses floating docker ref '{ref}'",
                    )
                )
                continue
            digest = ref.rsplit(digest_sep, 1)[1]
            if not SHA256_RE.match(digest):
                violations.append(
                    make_violation(
                        rel_file,
                        f"{location}: uses {ref}",
                        "pin docker action to docker://<image>@sha256:<64hex>",
                        "PROG-030",
                        "unpinned_docker_action",
                        f"{location} uses docker digest '{digest}'",
                    )
                )
            continue
        if "@" not in ref:
            violations.append(
                make_violation(
                    rel_file,
                    f"{location}: uses {ref}",
                    "pin build action to a 40-char commit SHA with a version comment like @<40hex> # v4",
                    "PROG-030",
                    "unpinned_action",
                    f"{location} uses '{ref}' with no commit SHA",
                )
            )
            continue
        sha = ref.rsplit("@", 1)[1]
        if not SHA40_RE.match(sha):
            violations.append(
                make_violation(
                    rel_file,
                    f"{location}: uses {ref}",
                    "pin build action to a 40-char commit SHA with a version comment like @<40hex> # v4",
                    "PROG-030",
                    "unpinned_action",
                    f"{location} uses mutable or short ref '{ref}'",
                )
            )
    return violations


def read_first_content_line(path: Path, rel_file: str) -> str:
    try:
        text = path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        raise RuntimeError(f"{rel_file}: failed to read file: {exc}") from exc
    for raw_line in text.splitlines():
        stripped = raw_line.strip()
        if stripped and not stripped.startswith("#"):
            return stripped
    return ""


def check_rust_channel(rel_file: str, channel: str) -> List[Violation]:
    if RUST_CHANNEL_RE.match(channel):
        return []
    return [
        make_violation(
            rel_file,
            f"channel {channel}",
            "pin Rust channel to X.Y.Z or nightly-YYYY-MM-DD instead of a floating name",
            "PROG-030",
            "unpinned_toolchain",
            f"{rel_file} uses floating Rust channel '{channel}'",
        )
    ]


def check_rust_toolchain_toml(path: Path, base: Path) -> List[Violation]:
    rel_file = display_path(path, base)
    try:
        with path.open("rb") as fh:
            data = tomllib.load(fh)
    except (OSError, tomllib.TOMLDecodeError) as exc:
        raise RuntimeError(f"{rel_file}: failed to parse TOML: {exc}") from exc
    toolchain = data.get("toolchain")
    channel = ""
    if isinstance(toolchain, dict):
        raw_channel = toolchain.get("channel")
        if isinstance(raw_channel, str):
            channel = raw_channel.strip()
    if not channel:
        return [
            make_violation(
                rel_file,
                "channel",
                "set toolchain.channel to X.Y.Z or nightly-YYYY-MM-DD",
                "PROG-030",
                "unpinned_toolchain",
                f"{rel_file} has no toolchain.channel",
            )
        ]
    return check_rust_channel(rel_file, channel)


def check_plain_toolchain_file(path: Path, base: Path, kind: str) -> List[Violation]:
    rel_file = display_path(path, base)
    value = read_first_content_line(path, rel_file)
    if kind == "rust":
        if not value:
            return [
                make_violation(
                    rel_file,
                    "channel",
                    "pin rust-toolchain to X.Y.Z or nightly-YYYY-MM-DD",
                    "PROG-030",
                    "unpinned_toolchain",
                    f"{rel_file} has no channel",
                )
            ]
        return check_rust_channel(rel_file, value)
    if EXACT_TOOL_VERSION_RE.match(value):
        return []
    tool = "Node" if kind == "node" else "Python"
    return [
        make_violation(
            rel_file,
            value or kind,
            f"pin {tool} to an exact X.Y.Z version",
            "PROG-030",
            "unpinned_toolchain",
            f"{rel_file} uses floating {tool} version '{value}'",
        )
    ]


def iter_pyproject_requirement_strings(data: Dict[str, object]) -> Iterable[Tuple[str, str]]:
    project = data.get("project")
    if not isinstance(project, dict):
        return
    deps = project.get("dependencies")
    if isinstance(deps, list):
        for item in deps:
            if isinstance(item, str):
                yield "project.dependencies", item
    optional = project.get("optional-dependencies")
    if isinstance(optional, dict):
        for extra, items in optional.items():
            if not isinstance(items, list):
                continue
            for item in items:
                if isinstance(item, str):
                    yield f"project.optional-dependencies.{extra}", item


def check_pyproject(
    manifest: Path, base: Path, known_files: Set[Path]
) -> List[Violation]:
    rel_file = display_path(manifest, base)
    try:
        with manifest.open("rb") as fh:
            data = tomllib.load(fh)
    except (OSError, tomllib.TOMLDecodeError) as exc:
        raise RuntimeError(f"{rel_file}: failed to parse TOML: {exc}") from exc

    violations: List[Violation] = []
    for section, req in iter_pyproject_requirement_strings(data):
        req_part = req.split(";", 1)[0].strip()
        if not REQ_EXACT_RE.match(req_part):
            violations.append(
                make_violation(
                    rel_file,
                    f"{section} {req}",
                    "pin requirement with exact '==<version>'",
                    "PROG-030",
                    "unpinned_python",
                    f"{rel_file} requirement '{req}' is not an exact == pin",
                )
            )

    rel_dir = display_path(manifest.parent, base)
    local_locks = [
        name for name in PY_LOCKFILES if (manifest.parent / name) in known_files
    ]
    if len(local_locks) == 0:
        violations.append(
            make_violation(
                rel_file,
                rel_dir,
                f"commit exactly one Python lockfile ({', '.join(PY_LOCKFILES)})",
                "PROG-034",
                "missing_lockfile",
                f"{rel_dir} has pyproject.toml and no Python lockfile",
            )
        )
    elif len(local_locks) > 1:
        violations.append(
            make_violation(
                rel_file,
                rel_dir,
                f"keep only one Python lockfile (found: {', '.join(local_locks)})",
                "PROG-034",
                "duplicate_lockfile",
                f"{rel_dir} has multiple Python lockfiles",
            )
        )
    return violations


def run_audit(root: Optional[Path], skip_dirs: Set[str]) -> List[Violation]:
    base, known_files = discover_files(root, skip_dirs)
    violations: List[Violation] = []

    for path in sorted(known_files):
        name = path.name
        if name == "Cargo.toml":
            violations.extend(check_cargo_manifest(path, base, known_files))
        elif name == "package.json":
            violations.extend(check_package_json(path, base, known_files))
        elif name.startswith("requirements") and name.endswith(".txt"):
            violations.extend(check_requirements_txt(path, base))
        elif name == "pyproject.toml":
            violations.extend(check_pyproject(path, base, known_files))
        elif name == "rust-toolchain.toml":
            violations.extend(check_rust_toolchain_toml(path, base))
        elif name == "rust-toolchain":
            violations.extend(check_plain_toolchain_file(path, base, "rust"))
        elif name in {".nvmrc", ".node-version"}:
            violations.extend(check_plain_toolchain_file(path, base, "node"))
        elif name == ".python-version":
            violations.extend(check_plain_toolchain_file(path, base, "python"))
        elif is_workflow_file(path, base):
            violations.extend(check_workflow_file(path, base))

    return violations


class CheckerArgumentParser(argparse.ArgumentParser):
    """Keeps `--json` failures on a single stdout object."""

    def __init__(self, json_requested: bool) -> None:
        super().__init__(
            description="Enforce PROG-030 exact version pins and PROG-034 single lockfile."
        )
        self.json_requested = json_requested

    def error(self, message: str) -> None:
        if self.json_requested:
            json.dump(
                {
                    "ok": False,
                    "violations": [
                        {
                            "code": "invalid_arguments",
                            "file": "",
                            "summary": "checker arguments are invalid",
                            "cause": message,
                            "remediation_hint": "pass --help and use only --root, --exclude-dir, and --json",
                        }
                    ],
                },
                sys.stdout,
            )
            sys.stdout.write("\n")
            raise SystemExit(2)
        super().error(message)


def parse_args(argv: Optional[Sequence[str]] = None) -> argparse.Namespace:
    raw_argv = list(sys.argv[1:] if argv is None else argv)
    parser = CheckerArgumentParser(json_requested="--json" in raw_argv)
    parser.add_argument(
        "--root",
        type=Path,
        default=None,
        help="Directory to walk instead of default '.' / git ls-files.",
    )
    parser.add_argument(
        "--exclude-dir",
        action="append",
        default=[],
        help="Directory name to skip; repeatable. Defaults still skip .owo-spec.",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Write one JSON object with ok and violations to stdout.",
    )
    return parser.parse_args(raw_argv)


def public_violation(item: Violation) -> Dict[str, str]:
    return {
        "code": item["code"],
        "file": item["file"],
        "summary": item["summary"],
        "cause": item["cause"],
        "remediation_hint": item["remediation_hint"],
    }


def main(argv: Optional[Sequence[str]] = None) -> int:
    args = parse_args(argv)
    if tomllib is None:
        py_version = f"{sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro}"
        hint = "Install or select Python 3.11+ (which includes stdlib tomllib) and rerun."
        if args.json:
            json.dump(
                {
                    "ok": False,
                    "violations": [
                        {
                            "code": "unsupported_python",
                            "file": "",
                            "summary": "Python 3.11+ is required (stdlib tomllib unavailable)",
                            "cause": f"Python {py_version} does not include stdlib tomllib",
                            "remediation_hint": hint,
                            "retryable": False,
                        }
                    ],
                },
                sys.stdout,
            )
            sys.stdout.write("\n")
            return 2
        print(
            f"error: Python 3.11+ is required (found Python {py_version} without stdlib tomllib). {hint}",
            file=sys.stderr,
        )
        return 2
    skip_dirs = set(DEFAULT_SKIP_DIRS)
    skip_dirs.update(args.exclude_dir)
    try:
        violations = run_audit(args.root, skip_dirs)
    except RuntimeError as exc:
        if args.json:
            json.dump(
                {
                    "ok": False,
                    "violations": [
                        {
                            "code": "checker_error",
                            "file": "",
                            "summary": "checker failed",
                            "cause": str(exc),
                            "remediation_hint": "fix the unreadable or invalid file and rerun",
                        }
                    ],
                },
                sys.stdout,
            )
            sys.stdout.write("\n")
            return 1
        print(f"error: {exc}", file=sys.stderr)
        return 1

    if args.json:
        json.dump(
            {
                "ok": not violations,
                "violations": [public_violation(item) for item in violations],
            },
            sys.stdout,
        )
        sys.stdout.write("\n")
        return 1 if violations else 0

    if violations:
        for item in violations:
            print(item["human"], file=sys.stderr)
        return 1

    return 0


if __name__ == "__main__":
    sys.exit(main())

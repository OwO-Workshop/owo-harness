#!/usr/bin/env python3
"""Enforce PROG-037 one-way unit dependencies in CI (Python 3.9+ stdlib only).

Usage:
    python3 check-unit-graph.py --lang rust-workspace|python --units <dir> --core <unit>[,<unit>]
        [--confine <dep>=<owner>[,<owner>]] [--json]

Exits 0 when every unit depends only on --core units and the unit graph is acyclic.
Exits nonzero and prints a PROG-037 remediation hint for violations.
--confine fails when a tracked unit outside the owner list depends on a third-party package.
--json emits one object on stdout for pass, violation, and CLI/parse errors.
"""

import argparse
import ast
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from typing import Dict, List, Optional, Sequence, Set, Tuple

REMEDIATION_HINT = "route cross-unit calls through a seam or shared core (PROG-037)"
CONFINE_HINT = (
    "confine third-party dependency `{dep}` to `{owners}` and expose domain types "
    "across the seam (PROG-029, PROG-102)"
)
RULE_NAME = "check-unit-graph"

Edge = Tuple[str, str, str, int]
Violation = Dict[str, object]


def normalize_name(name: str) -> str:
    return name.strip().replace("-", "_")


def format_display_path(path: Path) -> str:
    try:
        return str(path.resolve().relative_to(Path.cwd().resolve()))
    except ValueError:
        return str(path)


def find_cycles(edges: Sequence[Edge]) -> List[Tuple[List[str], str, int]]:
    adjacency: Dict[str, Dict[str, Tuple[str, int]]] = {}
    for source, target, display_file, line_no in edges:
        if source == target:
            continue
        targets = adjacency.setdefault(source, {})
        if target not in targets:
            targets[target] = (display_file, line_no)

    nodes = sorted(set(adjacency.keys()) | {t for d in adjacency.values() for t in d})
    visiting: Set[str] = set()
    visited: Set[str] = set()
    stack: List[str] = []
    stack_index: Dict[str, int] = {}
    seen_cycles: Set[Tuple[str, ...]] = set()
    found: List[Tuple[List[str], str, int]] = []

    def dfs(node: str) -> None:
        visiting.add(node)
        stack_index[node] = len(stack)
        stack.append(node)

        for neighbor in sorted(adjacency.get(node, {}).keys()):
            if neighbor not in visiting and neighbor not in visited:
                dfs(neighbor)
            elif neighbor in visiting:
                cycle_nodes = stack[stack_index[neighbor] :]
                min_pos = min(range(len(cycle_nodes)), key=lambda idx: cycle_nodes[idx])
                canonical = tuple(cycle_nodes[min_pos:] + cycle_nodes[:min_pos])
                if canonical not in seen_cycles:
                    seen_cycles.add(canonical)
                    first_edge = adjacency[canonical[0]][canonical[1]]
                    found.append((list(canonical) + [canonical[0]], first_edge[0], first_edge[1]))

        stack.pop()
        del stack_index[node]
        visiting.remove(node)
        visited.add(node)

    for node in nodes:
        if node not in visited:
            dfs(node)

    return found


def make_violation(
    code: str,
    file_name: str,
    line_no: int,
    summary: str,
    cause: str,
    remediation_hint: str,
    text: str,
) -> Violation:
    return {
        "code": code,
        "file": file_name,
        "line": line_no,
        "summary": summary,
        "cause": cause,
        "remediation_hint": remediation_hint,
        "text": text,
    }


def collect_violations(edges: Sequence[Edge], core_units: Set[str]) -> List[Violation]:
    violations: List[Violation] = []
    seen_edge_lines: Set[Tuple[str, int, str, str]] = set()

    for source, target, display_file, line_no in edges:
        if source == target:
            continue
        if target not in core_units:
            key = (display_file, line_no, source, target)
            if key not in seen_edge_lines:
                seen_edge_lines.add(key)
                text = f"{display_file}:{line_no} {source}->{target} -> {REMEDIATION_HINT}"
                violations.append(
                    make_violation(
                        "sibling_import",
                        display_file,
                        line_no,
                        f"{source} depends on sibling unit {target}",
                        text,
                        REMEDIATION_HINT,
                        text,
                    )
                )

    for cycle_path, display_file, line_no in find_cycles(edges):
        cycle_label = "->".join(cycle_path)
        text = f"{display_file}:{line_no} cycle {cycle_label} -> {REMEDIATION_HINT}"
        violations.append(
            make_violation(
                "cycle",
                display_file,
                line_no,
                f"unit cycle {cycle_label}",
                text,
                REMEDIATION_HINT,
                text,
            )
        )

    return violations


def find_toml_dependency_line(manifest_path: Path, dep_names: Sequence[str]) -> int:
    try:
        lines = manifest_path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeDecodeError) as exc:
        print(
            f"warning: could not read {format_display_path(manifest_path)} for line lookup: {exc}",
            file=sys.stderr,
        )
        return 1

    unique_names = list(dict.fromkeys(name for name in dep_names if name))
    key_patterns = [
        re.compile(r'^\s*["\']?' + re.escape(name) + r'["\']?\s*(?:=|\.)')
        for name in unique_names
    ]
    package_patterns = [
        re.compile(r'package\s*=\s*["\']' + re.escape(name) + r'["\']')
        for name in unique_names
    ]
    subtable_patterns = [
        re.compile(
            r'^\s*\[\s*(?:[\w.-]+\.)?(?:dev-|build-)?dependencies\.'
            + r'["\']?'
            + re.escape(name)
            + r'["\']?\s*\]'
        )
        for name in unique_names
    ]
    section_re = re.compile(r"^\s*\[([^\]]+)\]")
    in_deps_section = False

    for idx, line in enumerate(lines, start=1):
        stripped = line.split("#", 1)[0]
        section_match = section_re.match(stripped)
        if section_match:
            if any(p.match(stripped) for p in subtable_patterns):
                return idx
            header = section_match.group(1).strip()
            in_deps_section = header.endswith("dependencies")
            continue
        if in_deps_section and (
            any(p.search(stripped) for p in key_patterns)
            or any(p.search(stripped) for p in package_patterns)
        ):
            return idx
    return 1


def find_nearest_cargo_toml(start_dir: Path) -> Path:
    resolved = start_dir.resolve()
    for directory in (resolved, *resolved.parents):
        candidate = directory / "Cargo.toml"
        if candidate.is_file():
            return candidate
    return start_dir / "Cargo.toml"


def parse_confine_flags(raw_flags: Sequence[str]) -> Tuple[Dict[str, Set[str]], Optional[str]]:
    confined: Dict[str, Set[str]] = {}
    for raw in raw_flags:
        if "=" not in raw:
            return {}, "invalid --confine %r; expected <dep>=<owner>[,<owner>]" % raw
        dep, owners_raw = raw.split("=", 1)
        dep_norm = normalize_name(dep)
        owners = {normalize_name(part) for part in owners_raw.split(",") if part.strip()}
        if not dep_norm or not owners:
            return {}, "invalid --confine %r; expected <dep>=<owner>[,<owner>]" % raw
        confined.setdefault(dep_norm, set()).update(owners)
    return confined, None


def confine_hint(dep: str, owners: Set[str]) -> str:
    owner_label = ",".join(sorted(owners))
    return CONFINE_HINT.format(dep=dep, owners=owner_label)


def rust_confine_violations(
    metadata: Dict[str, object],
    units_dir: Path,
    confined: Dict[str, Set[str]],
) -> List[Violation]:
    if not confined:
        return []
    violations: List[Violation] = []
    workspace_member_ids = set(metadata.get("workspace_members", []))  # type: ignore[arg-type]
    for pkg in metadata.get("packages", []):  # type: ignore[union-attr]
        if pkg.get("id") not in workspace_member_ids:
            continue
        pkg_name = str(pkg["name"])
        pkg_norm = normalize_name(pkg_name)
        manifest_path = Path(pkg["manifest_path"]).resolve()
        try:
            rel = manifest_path.parent.relative_to(units_dir)
        except ValueError:
            continue
        dir_norm = normalize_name(rel.parts[0]) if rel.parts else pkg_norm
        display_manifest = format_display_path(manifest_path)
        for dep in pkg.get("dependencies", []):
            if dep.get("path"):
                continue
            dep_name = str(dep.get("name") or "")
            dep_norm = normalize_name(dep_name)
            owners = confined.get(dep_norm)
            if owners is None:
                continue
            if pkg_norm in owners or dir_norm in owners:
                continue
            line_no = find_toml_dependency_line(manifest_path, [dep_name, dep_name.replace("_", "-")])
            hint = confine_hint(dep_name, owners)
            text = f"{display_manifest}:{line_no} {pkg_name} depends on {dep_name} -> {hint}"
            violations.append(
                make_violation(
                    "unconfined_dependency",
                    display_manifest,
                    line_no,
                    f"{pkg_name} imports unconfined dependency {dep_name}",
                    text,
                    hint,
                    text,
                )
            )
    return violations


def python_root_imports(node: ast.AST) -> List[str]:
    roots: List[str] = []
    if isinstance(node, ast.Import):
        for alias in node.names:
            roots.append(alias.name.split(".")[0])
    elif isinstance(node, ast.ImportFrom) and (node.level or 0) == 0 and node.module:
        roots.append(node.module.split(".")[0])
    return roots


def python_confine_violations(units_dir: Path, confined: Dict[str, Set[str]]) -> Tuple[List[Violation], Optional[str]]:
    if not confined:
        return [], None
    try:
        entries = list(units_dir.iterdir())
    except OSError as exc:
        return [], f"failed to read --units directory {units_dir}: {exc}"
    unit_dirs = sorted(
        entry
        for entry in entries
        if entry.is_dir() and not entry.name.startswith(".") and entry.name != "__pycache__"
    )
    violations: List[Violation] = []
    for unit_dir in unit_dirs:
        unit_norm = normalize_name(unit_dir.name)
        walk_errors: List[OSError] = []
        py_files: List[Path] = []
        for root, dirs, files in os.walk(unit_dir, onerror=walk_errors.append):
            dirs[:] = sorted(d for d in dirs if not d.startswith(".") and d != "__pycache__")
            for filename in sorted(files):
                if filename.endswith(".py"):
                    py_files.append(Path(root) / filename)
        if walk_errors:
            return [], f"failed to traverse {format_display_path(unit_dir)}: {walk_errors[0]}"
        for py_file in py_files:
            try:
                source = py_file.read_text(encoding="utf-8")
                tree = ast.parse(source, filename=str(py_file))
            except (OSError, UnicodeDecodeError, SyntaxError) as exc:
                return [], f"failed to parse {format_display_path(py_file)}: {exc}"
            display_file = format_display_path(py_file)
            for node in ast.walk(tree):
                if not isinstance(node, (ast.Import, ast.ImportFrom)):
                    continue
                line_no = getattr(node, "lineno", 1)
                for root_name in python_root_imports(node):
                    dep_norm = normalize_name(root_name)
                    owners = confined.get(dep_norm)
                    if owners is None or unit_norm in owners:
                        continue
                    hint = confine_hint(root_name, owners)
                    text = f"{display_file}:{line_no} {unit_dir.name} imports {root_name} -> {hint}"
                    violations.append(
                        make_violation(
                            "unconfined_dependency",
                            display_file,
                            line_no,
                            f"{unit_dir.name} imports unconfined dependency {root_name}",
                            text,
                            hint,
                            text,
                        )
                    )
    return violations, None


def check_rust_workspace(units_dir: Path, core_norms: Set[str]) -> Tuple[List[Violation], Optional[str]]:
    try:
        proc = subprocess.run(
            ["cargo", "metadata", "--no-deps", "--format-version", "1"],
            cwd=str(units_dir),
            capture_output=True,
            text=True,
            check=False,
        )
    except FileNotFoundError:
        return [], "cargo not found on PATH; required for --lang rust-workspace"
    except OSError as exc:
        return [], f"failed to run cargo metadata: {exc}"

    if proc.returncode != 0:
        stderr_text = proc.stderr.strip()
        if "cyclic package dependency" in stderr_text.lower():
            lines = stderr_text.splitlines()
            cycle_line = next(
                (line for line in lines if "cyclic package dependency" in line.lower()),
                lines[0],
            )
            manifest = format_display_path(find_nearest_cargo_toml(units_dir))
            text = f"{manifest}:1 cycle ({cycle_line}) -> {REMEDIATION_HINT}"
            return [
                make_violation(
                    "cycle",
                    manifest,
                    1,
                    "cargo reported a cyclic package dependency",
                    cycle_line,
                    REMEDIATION_HINT,
                    text,
                )
            ], None
        return [], f"cargo metadata failed (exit {proc.returncode}): {stderr_text}"

    try:
        metadata = json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        return [], f"failed to parse cargo metadata JSON: {exc}"

    workspace_member_ids = set(metadata.get("workspace_members", []))
    tracked_by_norm: Dict[str, Tuple[str, Path, bool]] = {}
    tracked_by_dir: Dict[Path, str] = {}
    units_under_dir = 0

    for pkg in metadata.get("packages", []):
        if pkg.get("id") not in workspace_member_ids:
            continue
        pkg_name = str(pkg["name"])
        pkg_norm = normalize_name(pkg_name)
        manifest_path = Path(pkg["manifest_path"]).resolve()
        pkg_dir = manifest_path.parent

        dir_norm: Optional[str] = None
        try:
            rel = pkg_dir.relative_to(units_dir)
            dir_norm = normalize_name(rel.parts[0]) if rel.parts else pkg_norm
            units_under_dir += 1
        except ValueError:
            dir_norm = None

        is_core = pkg_norm in core_norms or (dir_norm is not None and dir_norm in core_norms)
        if dir_norm is not None or is_core:
            tracked_by_norm[pkg_norm] = (pkg_name, manifest_path, is_core)
            tracked_by_dir[pkg_dir] = pkg_norm

    if units_under_dir == 0:
        return [], f"no Cargo workspace members found under --units {units_dir}"

    core_units = {name for name, _, is_core in tracked_by_norm.values() if is_core}
    edges: List[Edge] = []

    for pkg in metadata.get("packages", []):
        if pkg.get("id") not in workspace_member_ids:
            continue
        src_norm = normalize_name(str(pkg["name"]))
        if src_norm not in tracked_by_norm:
            continue
        src_name, src_manifest, _ = tracked_by_norm[src_norm]
        display_manifest = format_display_path(src_manifest)

        for dep in pkg.get("dependencies", []):
            dep_path_raw = dep.get("path")
            if not dep_path_raw:
                continue
            dep_dir = Path(str(dep_path_raw)).resolve()
            dst_norm = tracked_by_dir.get(dep_dir)
            if dst_norm is None or dst_norm == src_norm:
                continue
            dst_name = tracked_by_norm[dst_norm][0]
            dep_raw_name = str(dep["name"])
            candidate_names = [dep_raw_name, dep_raw_name.replace("_", "-"), normalize_name(dep_raw_name)]
            if dep.get("rename"):
                candidate_names.insert(0, str(dep["rename"]))
            line_no = find_toml_dependency_line(src_manifest, candidate_names)
            edges.append((src_name, dst_name, display_manifest, line_no))

    return collect_violations(edges, core_units), None


def build_python_package_prefixes(units_dir: Path) -> List[Tuple[str, ...]]:
    prefixes: List[Tuple[str, ...]] = [(units_dir.name,)]
    chain: List[str] = [units_dir.name]
    current = units_dir.parent
    while (current / "__init__.py").is_file():
        chain.insert(0, current.name)
        prefixes.append(tuple(chain))
        if current.parent == current:
            break
        current = current.parent
    return prefixes


def match_prefixed_parts(
    parts: Sequence[str],
    prefixes: Sequence[Tuple[str, ...]],
    unit_names: Set[str],
    imported_names: Optional[Sequence[str]] = None,
) -> List[str]:
    matched: List[str] = []
    if parts and parts[0] in unit_names:
        return [parts[0]]
    parts_tuple = tuple(parts)
    for prefix in prefixes:
        prefix_len = len(prefix)
        if parts_tuple[:prefix_len] != prefix:
            continue
        if len(parts_tuple) > prefix_len and parts_tuple[prefix_len] in unit_names:
            matched.append(parts_tuple[prefix_len])
        elif len(parts_tuple) == prefix_len and imported_names is not None:
            for alias_name in imported_names:
                if alias_name in unit_names:
                    matched.append(alias_name)
    return matched


def resolve_python_targets(
    node: ast.AST,
    pkg_parts: Sequence[str],
    prefixes: Sequence[Tuple[str, ...]],
    unit_names: Set[str],
) -> List[str]:
    if isinstance(node, ast.Import):
        targets: List[str] = []
        for alias in node.names:
            targets.extend(match_prefixed_parts(alias.name.split("."), prefixes, unit_names))
        return targets

    if isinstance(node, ast.ImportFrom):
        level = node.level or 0
        alias_names = [alias.name for alias in node.names]
        if level == 0:
            if not node.module:
                return []
            return match_prefixed_parts(node.module.split("."), prefixes, unit_names, alias_names)

        up = level - 1
        if up == len(pkg_parts):
            if node.module:
                first = node.module.split(".")[0]
                return [first] if first in unit_names else []
            return [name for name in alias_names if name in unit_names]
        if up == len(pkg_parts) + 1 and node.module:
            return match_prefixed_parts(node.module.split("."), [(prefixes[0][0],)], unit_names, alias_names)

    return []


def check_python_units(units_dir: Path, core_norms: Set[str]) -> Tuple[List[Violation], Optional[str]]:
    try:
        entries = list(units_dir.iterdir())
    except OSError as exc:
        return [], f"failed to read --units directory {units_dir}: {exc}"

    unit_dirs = sorted(
        entry
        for entry in entries
        if entry.is_dir() and not entry.name.startswith(".") and entry.name != "__pycache__"
    )
    if not unit_dirs:
        return [], f"no unit directories found under --units {units_dir}"

    unit_names = {entry.name for entry in unit_dirs}
    core_units = {name for name in unit_names if normalize_name(name) in core_norms}
    prefixes = build_python_package_prefixes(units_dir)
    edges: List[Edge] = []

    for unit_dir in unit_dirs:
        unit_name = unit_dir.name
        py_files: List[Path] = []
        walk_errors: List[OSError] = []

        for root, dirs, files in os.walk(unit_dir, onerror=walk_errors.append):
            dirs[:] = sorted(d for d in dirs if not d.startswith(".") and d != "__pycache__")
            for filename in sorted(files):
                if filename.endswith(".py"):
                    py_files.append(Path(root) / filename)

        if walk_errors:
            return [], f"failed to traverse {format_display_path(unit_dir)}: {walk_errors[0]}"

        for py_file in py_files:
            try:
                source = py_file.read_text(encoding="utf-8")
                tree = ast.parse(source, filename=str(py_file))
            except (OSError, UnicodeDecodeError, SyntaxError) as exc:
                return [], f"failed to parse {format_display_path(py_file)}: {exc}"

            rel_parts = py_file.relative_to(units_dir).parts
            pkg_parts = list(rel_parts[:-1])
            display_file = format_display_path(py_file)

            import_nodes = [
                node
                for node in ast.walk(tree)
                if isinstance(node, (ast.Import, ast.ImportFrom))
            ]
            import_nodes.sort(key=lambda n: (getattr(n, "lineno", 1), getattr(n, "col_offset", 0)))

            for node in import_nodes:
                line_no = getattr(node, "lineno", 1)
                for target in resolve_python_targets(node, pkg_parts, prefixes, unit_names):
                    if target != unit_name:
                        edges.append((unit_name, target, display_file, line_no))

    return collect_violations(edges, core_units), None


def parse_args(argv: Sequence[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Enforce PROG-037 one-way unit dependencies in CI."
    )
    parser.add_argument(
        "--lang",
        required=True,
        choices=("rust-workspace", "python"),
        help="Workspace or package layout to inspect.",
    )
    parser.add_argument(
        "--units",
        required=True,
        help="Directory containing unit subdirectories or crates.",
    )
    parser.add_argument(
        "--core",
        required=True,
        help="Comma-separated list of shared core unit names.",
    )
    parser.add_argument(
        "--confine",
        action="append",
        default=[],
        help="Repeatable <dep>=<owner>[,<owner>] third-party confinement rule.",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Emit one JSON object on stdout.",
    )
    return parser.parse_args(argv)


def emit_json(payload: Dict[str, object]) -> None:
    json.dump(payload, sys.stdout, indent=2, sort_keys=True)
    sys.stdout.write("\n")


def json_error(code: str, summary: str, cause: str, hint: str) -> Dict[str, object]:
    return {
        "ok": False,
        "rule": RULE_NAME,
        "error": {
            "code": code,
            "summary": summary,
            "cause": cause,
            "remediation_hint": hint,
        },
    }


def public_violation(item: Violation) -> Dict[str, object]:
    return {
        "code": item["code"],
        "file": item["file"],
        "line": item["line"],
        "summary": item["summary"],
        "cause": item["cause"],
        "remediation_hint": item["remediation_hint"],
    }


def load_rust_metadata(units_dir: Path) -> Tuple[Optional[Dict[str, object]], Optional[str]]:
    try:
        proc = subprocess.run(
            ["cargo", "metadata", "--no-deps", "--format-version", "1"],
            cwd=str(units_dir),
            capture_output=True,
            text=True,
            check=False,
        )
    except FileNotFoundError:
        return None, "cargo not found on PATH; required for --lang rust-workspace"
    except OSError as exc:
        return None, f"failed to run cargo metadata: {exc}"
    if proc.returncode != 0:
        return None, f"cargo metadata failed (exit {proc.returncode}): {proc.stderr.strip()}"
    try:
        return json.loads(proc.stdout), None
    except json.JSONDecodeError as exc:
        return None, f"failed to parse cargo metadata JSON: {exc}"


def main(argv: Sequence[str]) -> int:
    wants_json = "--json" in argv
    try:
        args = parse_args(argv)
    except SystemExit as exc:
        if wants_json:
            emit_json(
                json_error(
                    "cli_error",
                    "invalid check-unit-graph arguments",
                    "argparse rejected the command line",
                    "pass --lang rust-workspace|python --units <dir> --core <unit>",
                )
            )
            return 2
        code = exc.code
        return int(code) if isinstance(code, int) else 2

    def fail_cli(code: str, summary: str, cause: str, hint: str) -> int:
        if args.json:
            emit_json(json_error(code, summary, cause, hint))
        else:
            print(f"error: {summary}", file=sys.stderr)
        return 2

    units_dir = Path(args.units).resolve()
    if not units_dir.is_dir():
        return fail_cli(
            "missing_units",
            f"--units directory does not exist: {args.units}",
            str(units_dir),
            "pass an existing --units directory",
        )

    core_norms = {normalize_name(part) for part in args.core.split(",") if part.strip()}
    if not core_norms:
        return fail_cli(
            "missing_core",
            "--core must name at least one unit",
            args.core,
            "pass --core with one or more shared unit names",
        )

    confined, confine_error = parse_confine_flags(args.confine)
    if confine_error is not None:
        return fail_cli(
            "invalid_confine",
            confine_error,
            confine_error,
            "pass --confine <dep>=<owner>[,<owner>]",
        )

    if args.lang == "rust-workspace":
        violations, error = check_rust_workspace(units_dir, core_norms)
    else:
        violations, error = check_python_units(units_dir, core_norms)

    if error is not None:
        return fail_cli("check_error", error, error, "fix the workspace or units tree and rerun")

    if confined:
        if args.lang == "rust-workspace":
            metadata, meta_error = load_rust_metadata(units_dir)
            if meta_error is not None or metadata is None:
                return fail_cli(
                    "check_error",
                    meta_error or "cargo metadata missing",
                    meta_error or "cargo metadata missing",
                    "install cargo and rerun --lang rust-workspace",
                )
            violations.extend(rust_confine_violations(metadata, units_dir, confined))
        else:
            confine_violations, confine_scan_error = python_confine_violations(units_dir, confined)
            if confine_scan_error is not None:
                return fail_cli(
                    "check_error",
                    confine_scan_error,
                    confine_scan_error,
                    "fix the Python units tree and rerun",
                )
            violations.extend(confine_violations)

    if args.json:
        emit_json(
            {
                "ok": not violations,
                "rule": RULE_NAME,
                "violations": [public_violation(item) for item in violations],
            }
        )
        return 0 if not violations else 1

    if violations:
        for item in violations:
            print(item["text"])
        return 1

    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

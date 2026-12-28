#!/usr/bin/env python3
"""ADR-0001 override governance ratchet linter for owo-harness.

Enforces the three structural ceilings pinned in `scripts/override-ceiling.json`:
1. `tools/monitor/src/main.rs` total LOC.
2. Inline Python LOC embedded in production executable scripts, including `libexec/*`.
3. Closed file allowlist for hand-rolled TOML parsers.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys

RUST_HAND_ROLLED_TOML_RE = re.compile(
    r"^\s*(?:pub(?:\([^)]*\))?\s+)?fn\s+(?:"
    r"strip_(?:toml|inline)_comment[A-Za-z0-9_]*"
    r"|parse_(?:toml_[A-Za-z0-9_]*|harness_toml)"
    r"|(?:parse|extract)_[A-Za-z0-9_]*toml[A-Za-z0-9_]*"
    r"|extract_[A-Za-z0-9_]*settings[A-Za-z0-9_]*"
    r"|extract_logging_settings"
    r"|unquote_toml_[A-Za-z0-9_]*"
    r")\s*\(",
    re.MULTILINE,
)
SHELL_TOML_PARSER_FN_RE = re.compile(
    r"^\s*[A-Za-z0-9_]*parse[A-Za-z0-9_]*toml[A-Za-z0-9_]*\s*\(\s*\)\s*\{",
    re.MULTILINE | re.IGNORECASE,
)
TOMLLIB_IMPORT_RE = re.compile(r"\bimport\s+tomllib\b|\bfrom\s+tomllib\s+import\b")
INLINE_PY_C_START_RE = re.compile(r"\bpython3\b[^\n]*\s-c\s+'")
INLINE_PY_HEREDOC_START_RE = re.compile(r"\bpython3\b[^\n]*<<-?\s*['\"]?([A-Za-z0-9_]+)['\"]?")
INLINE_PY_TAG_HEREDOC_RE = re.compile(r"<<-?\s*['\"]?(PY|PYTHON)['\"]?(?![A-Za-z0-9_])")
INLINE_PY_C_VAR_RE = re.compile(r"\bpython3\b[^\n]*\s-c\s+\"\$[A-Za-z_][A-Za-z0-9_]*\"")

SKIP_DIRS = {".git", ".owo-spec", "target", "node_modules"}
SHELL_SHEBANG_RE = re.compile(rb"^#!.*\b(?:ba)?sh\b")


def _consume_heredoc(lines: list[str], idx: int, delim: str) -> tuple[int, int]:
    """Counts body lines of a heredoc starting after `idx` and returns (loc, next_idx)."""
    total = 0
    idx += 1
    n = len(lines)
    while idx < n and lines[idx].strip() != delim:
        total += 1
        idx += 1
    return total, idx + 1


def count_inline_python_loc(source: str) -> int:
    """Counts inline Python in shell scripts, including smuggled heredocs and `-c \"$var\"`."""
    lines = source.splitlines()
    total = 0
    idx = 0
    n = len(lines)
    while idx < n:
        line = lines[idx]
        stripped = line.lstrip()
        if stripped.startswith("#"):
            idx += 1
            continue

        tag_match = INLINE_PY_TAG_HEREDOC_RE.search(line)
        if tag_match:
            loc, idx = _consume_heredoc(lines, idx, tag_match.group(1))
            total += loc
            continue

        heredoc_match = INLINE_PY_HEREDOC_START_RE.search(line)
        if heredoc_match:
            loc, idx = _consume_heredoc(lines, idx, heredoc_match.group(1))
            total += loc
            continue

        if INLINE_PY_C_VAR_RE.search(line):
            total += 1
            idx += 1
            continue

        c_match = INLINE_PY_C_START_RE.search(line)
        if c_match:
            remainder = line[c_match.end():]
            if "'" in remainder:
                total += 1
                idx += 1
                continue
            idx += 1
            while idx < n:
                if lines[idx].startswith("'") or re.match(r"^\s*'(?:\s|$)", lines[idx]):
                    break
                total += 1
                idx += 1
            idx += 1
            continue

        idx += 1
    return total


def is_test_script(path: pathlib.Path) -> bool:
    """True for test harness scripts that may embed fixture Python."""
    name = path.name
    return name.startswith("test") or name.endswith("-test.sh") or name == "test.sh"


def is_production_executable_script(path: pathlib.Path, repo_root: pathlib.Path) -> bool:
    """True for production shell scripts, including extensionless `libexec/*` files."""
    if not path.is_file() or is_test_script(path):
        return False
    rel_parts = path.relative_to(repo_root).parts
    if any(part in SKIP_DIRS for part in rel_parts):
        return False
    if path.suffix == ".sh":
        return True
    if path.suffix:
        return False
    try:
        header = path.read_bytes()[:96]
    except OSError:
        return False
    if SHELL_SHEBANG_RE.search(header.splitlines()[0] if header else b""):
        return True
    return len(rel_parts) >= 2 and rel_parts[0] == "libexec"


def find_production_executable_scripts(repo_root: pathlib.Path) -> list[pathlib.Path]:
    """Returns sorted production executable scripts under `repo_root`."""
    found: list[pathlib.Path] = []
    for path in sorted(repo_root.rglob("*")):
        if is_production_executable_script(path, repo_root):
            found.append(path)
    return found


def find_hand_rolled_toml_parsers(repo_root: pathlib.Path) -> list[str]:
    """Returns sorted repo-relative paths containing hand-rolled TOML parsers."""
    found: list[str] = []
    for path in sorted(repo_root.rglob("*")):
        if not path.is_file():
            continue
        rel_parts = path.relative_to(repo_root).parts
        if any(part in SKIP_DIRS for part in rel_parts):
            continue
        suffix = path.suffix
        if suffix not in (".rs", ".sh"):
            continue
        if suffix == ".sh" and (path.name.startswith("test") or path.name.endswith("-test.sh")):
            continue
        try:
            text = path.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError):
            continue
        rel_posix = path.relative_to(repo_root).as_posix()
        if suffix == ".rs" and RUST_HAND_ROLLED_TOML_RE.search(text):
            found.append(rel_posix)
        elif (
            suffix == ".sh"
            and SHELL_TOML_PARSER_FN_RE.search(text)
            and not TOMLLIB_IMPORT_RE.search(text)
        ):
            found.append(rel_posix)
    return found


def validate_non_neg_int(config: dict, key: str, config_path: pathlib.Path) -> int | None:
    """Validates that `config[key]` is a non-negative integer (excluding bool)."""
    value = config.get(key)
    if isinstance(value, bool) or not isinstance(value, int) or value < 0:
        print(
            f"error: invalid `{key}` in {config_path} (expected non-negative int)",
            file=sys.stderr,
        )
        return None
    return value


def validate_string(config: dict, key: str, config_path: pathlib.Path) -> str | None:
    """Validates that `config[key]` is a non-empty string."""
    value = config.get(key)
    if not isinstance(value, str) or not value:
        print(
            f"error: invalid `{key}` in {config_path} (expected non-empty string)",
            file=sys.stderr,
        )
        return None
    return value


def validate_string_list(config: dict, key: str, config_path: pathlib.Path) -> list[str] | None:
    """Validates that `config[key]` is a list of non-empty strings."""
    value = config.get(key)
    if not isinstance(value, list) or not all(isinstance(item, str) and item for item in value):
        print(
            f"error: invalid `{key}` in {config_path} (expected list of non-empty strings)",
            file=sys.stderr,
        )
        return None
    return value


def measure_loc(repo_root: pathlib.Path, rel_path: str) -> int | None:
    """Returns line count of `repo_root / rel_path`, or None on error."""
    full_path = repo_root / rel_path
    if not full_path.is_file():
        print(f"error: tracked file missing: {rel_path}", file=sys.stderr)
        return None
    try:
        return len(full_path.read_text(encoding="utf-8").splitlines())
    except (OSError, UnicodeDecodeError) as err:
        print(f"error: failed to read {rel_path}: {err}", file=sys.stderr)
        return None


def parse_args(argv: list[str]) -> argparse.Namespace:
    """Parses CLI flags for `--repo-root` and `--config`."""
    default_root = pathlib.Path(__file__).resolve().parent.parent
    parser = argparse.ArgumentParser(description="ADR-0001 override governance ratchet gate.")
    parser.add_argument(
        "--repo-root",
        type=pathlib.Path,
        default=default_root,
        help="Repository root to check.",
    )
    parser.add_argument(
        "--config",
        type=pathlib.Path,
        default=None,
        help="Path to override-ceiling.json (defaults to <repo-root>/scripts/override-ceiling.json).",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    """Runs all three ADR-0001 override governance ratchet checks."""
    args = parse_args(sys.argv[1:] if argv is None else argv)
    repo_root = args.repo_root.resolve()
    config_path = (
        args.config.resolve()
        if args.config is not None
        else (repo_root / "scripts" / "override-ceiling.json")
    )

    try:
        config = json.loads(config_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as err:
        print(f"error: failed to read {config_path}: {err}", file=sys.stderr)
        return 2

    if not isinstance(config, dict):
        print(f"error: {config_path} must contain a JSON object", file=sys.stderr)
        return 2

    monitor_path = validate_string(config, "monitor_main_path", config_path)
    max_monitor = validate_non_neg_int(config, "max_monitor_main_loc", config_path)
    guard_paths = validate_string_list(config, "inline_python_guard_paths", config_path)
    max_inline_py = validate_non_neg_int(config, "max_inline_python_guard_loc", config_path)
    toml_allowlist = validate_string_list(config, "hand_rolled_toml_parser_allowlist", config_path)

    if any(
        val is None
        for val in (
            monitor_path,
            max_monitor,
            guard_paths,
            max_inline_py,
            toml_allowlist,
        )
    ):
        return 2

    assert monitor_path is not None and max_monitor is not None
    assert guard_paths is not None and max_inline_py is not None
    assert toml_allowlist is not None

    monitor_loc = measure_loc(repo_root, monitor_path)
    if monitor_loc is None:
        return 2

    inline_py_total = 0
    scanned_scripts = find_production_executable_scripts(repo_root)
    scanned_rel = {path.relative_to(repo_root).as_posix() for path in scanned_scripts}
    for rel_path in guard_paths:
        if rel_path not in scanned_rel and not (repo_root / rel_path).is_file():
            print(f"error: guard file missing: {rel_path}", file=sys.stderr)
            return 2
    for full_path in scanned_scripts:
        rel_path = full_path.relative_to(repo_root).as_posix()
        try:
            source = full_path.read_text(encoding="utf-8")
        except (OSError, UnicodeDecodeError) as err:
            print(f"error: failed to read {rel_path}: {err}", file=sys.stderr)
            return 2
        inline_py_total += count_inline_python_loc(source)

    found_toml = find_hand_rolled_toml_parsers(repo_root)
    toml_allow_set = set(toml_allowlist)

    errors: list[str] = []
    hints: list[str] = []

    def check_ceiling(label: str, key: str, actual: int, limit: int) -> None:
        if actual > limit:
            errors.append(f"{label} ceiling breach: {actual} exceeds {key} ({limit})")
        elif actual < limit:
            hints.append(f"ratchet-down hint: lower {key} from {limit} to {actual}")

    check_ceiling(monitor_path, "max_monitor_main_loc", monitor_loc, max_monitor)
    check_ceiling(
        "inline-python-guards", "max_inline_python_guard_loc", inline_py_total, max_inline_py
    )

    for rel_path in found_toml:
        if rel_path not in toml_allow_set:
            errors.append(
                f"hand-rolled TOML parser allowlist breach: `{rel_path}` "
                f"(not in hand_rolled_toml_parser_allowlist)"
            )
    found_toml_set = set(found_toml)
    for rel_path in toml_allowlist:
        if rel_path not in found_toml_set:
            hints.append(
                f"ratchet-down hint: remove `{rel_path}` from hand_rolled_toml_parser_allowlist"
            )

    if errors:
        print("override-ratchet failed (ADR-0001):", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print(
        f"override-ratchet ok: monitor_main={monitor_loc}/{max_monitor}, "
        f"inline_py_guards={inline_py_total}/{max_inline_py}, "
        f"toml_parsers={len(found_toml)}/{len(toml_allowlist)} allowlisted"
    )
    for hint in hints:
        print(f"  {hint}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

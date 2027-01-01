#!/usr/bin/env python3
"""Stdlib helpers for tools/artifact/artifact.sh.

Subcommands:
  find-tomllib-python
  parse-harness-toml <path>
  parse-config-json <json>
  open-in-control <owo-cli> <target-file>
  check-strict-csp <file>
  validate-bundle <dir> [--check-csp|--no-csp]
  install-dir <staged-bundle> <dest-dir> <stage-root>
  write-url-index <dest-dir> <title> <timestamp> <url>
"""

from __future__ import annotations

import fcntl
import html.parser
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile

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

_CSP_SCAN_EXTS = frozenset((".html", ".htm", ".css", ".svg"))
_HREF_FETCH_TAGS = frozenset(
    (
        "link",
        "base",
        "image",
        "use",
        "feimage",
        "script",
        "animate",
        "set",
        "mpath",
        "pattern",
        "lineargradient",
        "radialgradient",
        "filter",
        "mask",
        "clippath",
    )
)
_CSS_COMMENT_RE = re.compile(r"/\*.*?(?:\*/|$)", re.DOTALL)
_CSS_HEX_ESC_RE = re.compile(r"\\([0-9a-fA-F]{1,6})[ \t\r\n\f]?")
_CSS_CHAR_ESC_RE = re.compile(r"\\([^\r\n\f0-9a-fA-F])")
_CSS_IMPORT_RE = re.compile(r"@import\s*['\"]\s*(?:https?:)?//", re.IGNORECASE)
_CSS_URL_RE = re.compile(r"\burl\(\s*['\"]?\s*(?:https?:)?//", re.IGNORECASE)
_CSS_IMAGE_SET_RE = re.compile(r"\bimage-set\([^)]*['\"]\s*(?:https?:)?//", re.IGNORECASE)
_DATA_URI_RE = re.compile(r"data:[^\s,]+,[^\s,]*", re.IGNORECASE)
_REFRESH_URL_RE = re.compile(r"(?:^|[;\s])url\s*=\s*['\"]?([^'\"\s;]+)", re.IGNORECASE)
_PI_HREF_RE = re.compile(r"""\bhref\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s?>]+))""", re.IGNORECASE)
_PY3_VERSION_RE = re.compile(r"python3\.(\d+)")


def _safe_text(val: str) -> bool:
    return "\n" not in val and "\r" not in val and "\0" not in val


def _tomllib_candidates() -> list[str]:
    """Builds Python interpreter candidates, including versioned Homebrew/local installs."""
    candidates: list[str] = ["python3"]
    versioned: list[tuple[int, str]] = []
    for directory in ("/opt/homebrew/bin", "/usr/local/bin"):
        candidates.append(os.path.join(directory, "python3"))
        try:
            entries = os.listdir(directory)
        except OSError:
            continue
        for name in entries:
            match = _PY3_VERSION_RE.fullmatch(name)
            if match and int(match.group(1)) >= 11:
                versioned.append((int(match.group(1)), os.path.join(directory, name)))
    for _, path in sorted(versioned, reverse=True):
        candidates.append(path)
    for minor in range(15, 10, -1):
        candidates.append(f"python3.{minor}")
    return candidates


def find_tomllib_python() -> str | None:
    """Returns the resolved path of a Python interpreter with stdlib tomllib, or None."""
    seen: set[str] = set()
    for candidate in _tomllib_candidates():
        resolved = candidate if os.path.isabs(candidate) else shutil.which(candidate)
        if not resolved or resolved in seen or not os.path.isfile(resolved):
            continue
        seen.add(resolved)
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


def _is_external_url(raw: str) -> bool:
    """True when a URL attribute value targets an external http(s) or protocol-relative origin."""
    cleaned = re.sub(r"[\r\n\t]+", "", raw).strip().lower()
    return cleaned.startswith(("http://", "https://", "//"))


def _srcset_has_external(raw: str) -> bool:
    """True when any srcset candidate points to an external origin."""
    cleaned = _DATA_URI_RE.sub("data:inline", raw)
    for candidate in cleaned.split(","):
        parts = candidate.strip().split()
        if parts and _is_external_url(parts[0]):
            return True
    return False


def _unescape_css(text: str) -> str:
    def _decode_hex(match: re.Match) -> str:
        code = int(match.group(1), 16)
        return chr(code) if 0 < code <= 0x10FFFF else ""

    text = _CSS_HEX_ESC_RE.sub(_decode_hex, text)
    return _CSS_CHAR_ESC_RE.sub(r"\1", text)


def _css_has_external(css_text: str) -> bool:
    """True when CSS initiates an external @import, url(), or image-set() fetch."""
    stripped = _CSS_COMMENT_RE.sub(" ", css_text)
    normalized = _unescape_css(stripped)
    return bool(
        _CSS_IMPORT_RE.search(normalized)
        or _CSS_URL_RE.search(normalized)
        or _CSS_IMAGE_SET_RE.search(normalized)
    )


class _StrictCspHtmlParser(html.parser.HTMLParser):
    """Inspects HTML/SVG markup for external network resource fetches."""

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.violation: str | None = None
        self._in_style = False
        self._style_chunks: list[str] = []

    def _check_tag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if self.violation is not None:
            return
        lower_tag = tag.lower()
        attr_map: dict[str, str] = {}
        for raw_name, raw_val in attrs:
            name = raw_name.lower()
            val = "" if raw_val is None else raw_val
            if name not in attr_map:
                attr_map[name] = val
            if name == "src" and _is_external_url(val):
                self.violation = f"<{lower_tag} src>"
                return
            if name == "srcset" and _srcset_has_external(val):
                self.violation = f"<{lower_tag} srcset>"
                return
            if name == "style" and _css_has_external(val):
                self.violation = f"<{lower_tag} style>"
                return
            if name in ("href", "xlink:href") and lower_tag in _HREF_FETCH_TAGS:
                if _is_external_url(val):
                    self.violation = f"<{lower_tag} {name}>"
                    return
            if lower_tag == "object" and name == "data" and _is_external_url(val):
                self.violation = "<object data>"
                return
            if lower_tag == "video" and name == "poster" and _is_external_url(val):
                self.violation = "<video poster>"
                return
        if lower_tag == "meta" and attr_map.get("http-equiv", "").strip().lower() == "refresh":
            content = attr_map.get("content", "")
            match = _REFRESH_URL_RE.search(content)
            if match and _is_external_url(match.group(1)):
                self.violation = "<meta http-equiv=refresh>"

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        self._check_tag(tag, attrs)
        if tag.lower() == "style":
            self._in_style = True
            self._style_chunks = []

    def handle_startendtag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        self._check_tag(tag, attrs)

    def handle_endtag(self, tag: str) -> None:
        if tag.lower() == "style" and self._in_style:
            self._in_style = False
            if self.violation is None and _css_has_external("".join(self._style_chunks)):
                self.violation = "<style>"
            self._style_chunks = []

    def handle_data(self, data: str) -> None:
        if self._in_style and self.violation is None:
            self._style_chunks.append(data)

    def handle_pi(self, data: str) -> None:
        if self.violation is not None:
            return
        if data.lstrip().lower().startswith("xml-stylesheet"):
            for match in _PI_HREF_RE.finditer(data):
                href = match.group(1) or match.group(2) or match.group(3) or ""
                if _is_external_url(href):
                    self.violation = "<?xml-stylesheet?>"
                    return


def check_strict_csp_file(path: str) -> int:
    """Validates one HTML/CSS/SVG file has zero external resource fetches.

    Reads raw bytes via latin-1 so arbitrary non-UTF-8 bytes never truncate scanning,
    and fails closed on unreadable files.
    """
    try:
        with open(path, "rb") as handle:
            raw = handle.read()
    except OSError as err:
        sys.stderr.write(f"artifact: cannot read {path} for strict_csp check: {err}\n")
        return 1

    text = raw.decode("latin-1")
    ext = os.path.splitext(path)[1].lower()
    violation: str | None = None
    if ext == ".css":
        if _css_has_external(text):
            violation = "css external fetch"
    else:
        parser = _StrictCspHtmlParser()
        parser.feed(text)
        parser.close()
        if parser.violation is not None:
            violation = parser.violation
        elif parser._in_style and _css_has_external("".join(parser._style_chunks)):
            violation = "<style>"

    if violation is not None:
        sys.stderr.write(
            f"artifact: artifact violates strict_csp: external network resource fetch ({violation}) "
            f"detected in {path} - inline or bundle local assets, or set artifact.strict_csp = false\n"
        )
        return 1
    return 0


def validate_bundle(root: str, check_csp: bool) -> int:
    """Validates a directory bundle fail-closed without following symlinks."""
    try:
        root_st = os.lstat(root)
    except OSError as err:
        sys.stderr.write(f"artifact: invalid artifact directory: {root}: {err}\n")
        return 1
    if stat.S_ISLNK(root_st.st_mode) or not stat.S_ISDIR(root_st.st_mode):
        sys.stderr.write(
            f"artifact: invalid artifact directory: {root} - symlinks are not allowed for artifact bundles\n"
        )
        return 1

    index_path = os.path.join(root, "index.html")
    try:
        index_st = os.lstat(index_path)
    except OSError:
        sys.stderr.write(f"artifact: artifact directory missing regular index.html: {root}\n")
        return 1
    if stat.S_ISLNK(index_st.st_mode) or not stat.S_ISREG(index_st.st_mode):
        sys.stderr.write(f"artifact: artifact directory missing regular index.html: {root}\n")
        return 1

    stack = [root]
    while stack:
        current = stack.pop()
        try:
            with os.scandir(current) as it:
                entries = sorted(it, key=lambda item: item.name)
        except OSError as err:
            sys.stderr.write(f"artifact: artifact bundle contains unreadable directory: {current}: {err}\n")
            return 1
        for entry in entries:
            try:
                if entry.is_symlink():
                    sys.stderr.write(
                        f"artifact: artifact bundle contains symlink (refused fail-closed): {entry.path}\n"
                    )
                    return 1
                st = entry.stat(follow_symlinks=False)
            except OSError as err:
                sys.stderr.write(f"artifact: cannot inspect bundle entry {entry.path}: {err}\n")
                return 1
            if stat.S_ISDIR(st.st_mode):
                stack.append(entry.path)
            elif stat.S_ISREG(st.st_mode):
                flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
                try:
                    fd = os.open(entry.path, flags)
                    os.close(fd)
                except OSError as err:
                    sys.stderr.write(
                        f"artifact: artifact bundle contains unreadable file: {entry.path}: {err}\n"
                    )
                    return 1
                if check_csp and os.path.splitext(entry.name)[1].lower() in _CSP_SCAN_EXTS:
                    if check_strict_csp_file(entry.path) != 0:
                        return 1
            else:
                sys.stderr.write(
                    f"artifact: artifact bundle contains non-regular file (refused fail-closed): {entry.path}\n"
                )
                return 1
    return 0


def _ensure_owner_writable_tree(root: str) -> None:
    """Adds owner write/read/exec bits on staged regular files and directories (never symlinks)."""
    st = os.lstat(root)
    if stat.S_ISDIR(st.st_mode):
        os.chmod(root, st.st_mode | 0o700)
    stack = [root]
    while stack:
        current = stack.pop()
        with os.scandir(current) as it:
            for entry in it:
                if entry.is_symlink():
                    continue
                est = entry.stat(follow_symlinks=False)
                if stat.S_ISDIR(est.st_mode):
                    os.chmod(entry.path, est.st_mode | 0o700)
                    stack.append(entry.path)
                elif stat.S_ISREG(est.st_mode):
                    os.chmod(entry.path, est.st_mode | 0o600)


def _open_artifact_lock(artifact_dir: str) -> int:
    lock_path = os.path.join(artifact_dir, ".artifact.lock")
    flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(lock_path, flags, 0o600)
    fcntl.flock(fd, fcntl.LOCK_EX)
    return fd


def install_staged_dir(staged_bundle: str, dest_dir: str, stage_root: str) -> int:
    """Swaps a validated staged directory into dest_dir under an exclusive flock.

    Returns 0 on success, 1 on clean failure (safe to remove stage_root), or 3 if
    swap and rollback both failed (caller must preserve stage_root/prev).
    """
    artifact_dir = os.path.dirname(dest_dir) or "."
    try:
        _ensure_owner_writable_tree(staged_bundle)
    except OSError as err:
        sys.stderr.write(f"artifact: could not prepare staged folder {staged_bundle}: {err}\n")
        return 1

    try:
        lock_fd = _open_artifact_lock(artifact_dir)
    except OSError as err:
        sys.stderr.write(f"artifact: could not lock {artifact_dir}: {err}\n")
        return 1

    try:
        if os.path.islink(dest_dir):
            sys.stderr.write(f"artifact: refusing to overwrite symlinked artifact destination: {dest_dir}\n")
            return 1
        if os.path.lexists(dest_dir) and not os.path.isdir(dest_dir):
            sys.stderr.write(f"artifact: refusing to overwrite non-directory artifact destination: {dest_dir}\n")
            return 1

        prev_dir = os.path.join(stage_root, "prev")
        had_prev = False
        if os.path.isdir(dest_dir):
            try:
                os.rename(dest_dir, prev_dir)
                had_prev = True
            except OSError as err:
                sys.stderr.write(f"artifact: could not replace {dest_dir}: {err}\n")
                return 1

        try:
            os.rename(staged_bundle, dest_dir)
        except OSError as err:
            if had_prev:
                try:
                    os.rename(prev_dir, dest_dir)
                except OSError as rb_err:
                    sys.stderr.write(
                        f"artifact: could not install {dest_dir} ({err}) and rollback failed ({rb_err}); "
                        f"previous artifact preserved at {prev_dir}\n"
                    )
                    return 3
            sys.stderr.write(f"artifact: could not install artifact at {dest_dir}: {err}\n")
            return 1
        return 0
    finally:
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
        finally:
            os.close(lock_fd)


def _format_markdown_link(title: str, url: str) -> str:
    escaped_title = title.replace("\\", "\\\\").replace("[", "\\[").replace("]", "\\]")
    formatted_url = f"<{url}>" if ("(" in url or ")" in url) else url
    return f"[{escaped_title}]({formatted_url})"


def write_url_index(dest_dir: str, title: str, timestamp: str, url: str) -> int:
    """Atomically writes <dest_dir>/index.md under flock without wiping sibling local HTML."""
    artifact_dir = os.path.dirname(dest_dir) or "."
    try:
        lock_fd = _open_artifact_lock(artifact_dir)
    except OSError as err:
        sys.stderr.write(f"artifact: could not lock {artifact_dir}: {err}\n")
        return 1

    tmp_path: str | None = None
    try:
        if os.path.islink(dest_dir):
            sys.stderr.write(f"artifact: refusing to write through symlinked artifact folder: {dest_dir}\n")
            return 1
        if os.path.lexists(dest_dir) and not os.path.isdir(dest_dir):
            sys.stderr.write(f"artifact: artifact destination exists and is not a directory: {dest_dir}\n")
            return 1
        if not os.path.lexists(dest_dir):
            os.mkdir(dest_dir)

        index_md = os.path.join(dest_dir, "index.md")
        if os.path.islink(index_md):
            sys.stderr.write(f"artifact: refusing to overwrite symlinked {index_md}\n")
            return 1

        content = f"# {title}\n\nOpened: {timestamp}\n\n{_format_markdown_link(title, url)}\n"
        fd, tmp_path = tempfile.mkstemp(prefix=".index.md.", dir=dest_dir)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                handle.write(content)
            os.chmod(tmp_path, 0o644)
            os.replace(tmp_path, index_md)
            tmp_path = None
        finally:
            if tmp_path is not None:
                try:
                    os.unlink(tmp_path)
                except OSError:
                    pass
        return 0
    except OSError as err:
        sys.stderr.write(f"artifact: could not write index.md in {dest_dir}: {err}\n")
        return 1
    finally:
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
        finally:
            os.close(lock_fd)


def main(argv: list[str] | None = None) -> int:
    """CLI entry point."""
    args = sys.argv[1:] if argv is None else argv
    if not args:
        sys.stderr.write(
            "usage: artifact_lib.py find-tomllib-python | parse-harness-toml <path> | "
            "parse-config-json <json> | open-in-control <owo-cli> <target> | "
            "check-strict-csp <file> | validate-bundle <dir> [--check-csp|--no-csp] | "
            "install-dir <staged> <dest> <stage-root> | "
            "write-url-index <dest-dir> <title> <timestamp> <url>\n"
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
    if cmd == "check-strict-csp":
        if len(args) != 2:
            return 2
        return check_strict_csp_file(args[1])
    if cmd == "validate-bundle":
        if len(args) not in (2, 3):
            return 2
        check_csp = True
        if len(args) == 3:
            if args[2] == "--no-csp":
                check_csp = False
            elif args[2] != "--check-csp":
                return 2
        return validate_bundle(args[1], check_csp)
    if cmd == "install-dir":
        if len(args) != 4:
            return 2
        return install_staged_dir(args[1], args[2], args[3])
    if cmd == "write-url-index":
        if len(args) != 5:
            return 2
        return write_url_index(args[1], args[2], args[3], args[4])
    sys.stderr.write(f"artifact_lib.py: unknown command {cmd}\n")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())

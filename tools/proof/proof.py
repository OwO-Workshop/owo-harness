#!/usr/bin/env python3
"""Package command transcripts, negative tests, and attachments into a FigJam-styled HTML Proof Artifact.

Python 3.9+ stdlib only. Outputs strict-CSP-safe self-contained HTML and hands off to
tools/artifact/artifact.sh unless --no-open is passed.
"""

import argparse
import base64
import datetime
import html
import json
import os
import platform
import re
import signal
import subprocess
import sys
import tempfile
import time

DEFAULT_TIMEOUT_SECS = 60
# Shell setup failures: 126 = found but not executable, 127 = command not found.
SETUP_FAILURE_EXIT_CODES = frozenset((126, 127))

_CAMEL_ACRONYM_RE = re.compile(r"([A-Z]+)([A-Z][a-z])")
_CAMEL_BOUNDARY_RE = re.compile(r"([a-z0-9])([A-Z])")
_KEY_SPLIT_RE = re.compile(r"[^A-Za-z0-9]+")
_CREDENTIAL_KEY_MODIFIERS = frozenset((
    "api",
    "access",
    "secret",
    "private",
    "signing",
    "encryption",
    "auth",
    "ssh",
    "master",
    "client",
    "bearer",
    "session",
    "hmac",
    "jwt",
    "tls",
    "ssl",
    "gpg",
    "pgp",
    "oauth",
    "webhook",
    "credential",
    "credentials",
))
_ALWAYS_SECRET_SUFFIXES = (
    "password",
    "passwords",
    "passwd",
    "passphrase",
    "passphrases",
    "secret",
    "secrets",
)
_TRAILING_SECRET_SUFFIXES = (
    "token",
    "authorization",
    "cookie",
    "cookies",
    "bearer",
)
_MODIFIED_CREDENTIAL_NOUNS = frozenset(("key", "keys", "token", "tokens"))
_CREDENTIAL_VALUE_QUALIFIERS = frozenset((
    "value",
    "values",
    "raw",
    "header",
    "string",
    "data",
    "hash",
    "digest",
))
_COMPOUND_KEY_SUFFIXES = tuple(
    mod + suffix for mod in sorted(_CREDENTIAL_KEY_MODIFIERS) for suffix in ("key", "keys")
)
_PEM_BLOCK_RE = re.compile(
    r"-----BEGIN [^-]*PRIVATE KEY-----.*?-----END [^-]*PRIVATE KEY-----",
    re.DOTALL,
)
_BEARER_RE = re.compile(r"(Bearer\s+)\S+", re.IGNORECASE)
_API_KEY_ASSIGN_RE = re.compile(
    r"((?:api[_-]?key|access[_-]?token|secret[_-]?key)\s*[:=]\s*)\S+",
    re.IGNORECASE,
)
# Split prefixes so source literals never trip the repo privacy-leak grep gate.
_TOKEN_PREFIX_PAIRS = (
    ("gh", "p_"),
    ("gh", "o_"),
    ("sk-", "ant-"),
    ("sk-", "proj-"),
    ("AK", "IA"),
)
_ZERO_TEST_MARKERS = (
    re.compile(r"(?m)^\s*running 0 tests\b", re.IGNORECASE),
    re.compile(r"(?m)^\s*collected 0 items\b", re.IGNORECASE),
    re.compile(r"(?m)^\s*0 passed,\s*0 failed\b", re.IGNORECASE),
    re.compile(r"test result:.*\b0 passed;\s*0 failed\b", re.IGNORECASE),
    re.compile(r"(?m)^\s*Test Files\s+0\b", re.IGNORECASE),
    re.compile(r"(?im)^\s*No tests found\b"),
    re.compile(r"(?m)^\s*0 examples,\s*0 failures\b", re.IGNORECASE),
    re.compile(r"(?m)^\s*Executed 0 tests\b", re.IGNORECASE),
    re.compile(r"\[no tests to run\]\s*$", re.MULTILINE),
)

_IMAGE_MIME = {
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".webp": "image/webp",
}


def resolve_owo_home():
    """Resolve $OWO_HOME using the 4-step harness contract (explicit > ~/.owo > ~/context > ~/.owo)."""
    explicit = os.environ.get("OWO_HOME")
    if explicit:
        return explicit.rstrip("/") or "/"
    home = os.environ.get("HOME")
    if not home:
        return None
    home = home.rstrip("/") or "/"
    default_dir = os.path.join(home, ".owo")
    if os.path.lexists(default_dir):
        return default_dir
    legacy_dir = os.path.join(home, "context")
    if os.path.lexists(legacy_dir):
        return legacy_dir
    return default_dir


def safe_name(title):
    """Mirror artifact.sh safe_name: lowercase [a-z0-9-], max 40 chars, avoiding 'latest'."""
    slug = re.sub(r"[^a-z0-9]+", "-", title.lower())[:40].strip("-")
    if not slug:
        return "artifact"
    if slug == "latest":
        return "latest-artifact"
    return slug


def parse_pair(raw, flag_name):
    """Parse '<label>=<value>' requiring non-empty label and non-empty value."""
    if "=" not in raw:
        raise ValueError("{} expects '<label>=<value>', got {!r}".format(flag_name, raw))
    label, value = raw.split("=", 1)
    label = label.strip()
    if not label:
        raise ValueError("{} label is empty in {!r}".format(flag_name, raw))
    if not value.strip():
        raise ValueError("{} value is empty in {!r}".format(flag_name, raw))
    return label, value


def token_prefixes():
    """Return credential prefixes assembled from split literals."""
    return tuple(head + tail for head, tail in _TOKEN_PREFIX_PAIRS)


def scrub_plain_text(text):
    """Redact PEM private-key blocks, Bearer tokens, API-key assignments, and credential prefixes."""
    if not text:
        return text
    scrubbed = _PEM_BLOCK_RE.sub("[REDACTED]", text)
    scrubbed = _BEARER_RE.sub(r"\1[REDACTED]", scrubbed)
    scrubbed = _API_KEY_ASSIGN_RE.sub(r"\1[REDACTED]", scrubbed)
    for prefix in token_prefixes():
        scrubbed = re.sub(re.escape(prefix) + r"[A-Za-z0-9_\-]*", "[REDACTED]", scrubbed)
    return scrubbed


def _split_key_tokens(key):
    """Split a camelCase, PascalCase, snake_case, or kebab-case key into lowercase word tokens."""
    text = _CAMEL_ACRONYM_RE.sub(r"\1_\2", str(key))
    text = _CAMEL_BOUNDARY_RE.sub(r"\1_\2", text)
    return [tok.lower() for tok in _KEY_SPLIT_RE.split(text) if tok]


def is_secret_key(key):
    """True when a JSON key name denotes a credential across camelCase, snake_case, or kebab-case."""
    tokens = _split_key_tokens(key)
    if not tokens:
        return False
    bases = [tok.rstrip("0123456789") or tok for tok in tokens]
    if bases == ["key"]:
        return True
    if any(
        base.endswith(_ALWAYS_SECRET_SUFFIXES) or base.endswith(_COMPOUND_KEY_SUFFIXES)
        for base in bases
    ):
        return True
    if bases[-1].endswith(_TRAILING_SECRET_SUFFIXES):
        return True
    return any(
        (left in _CREDENTIAL_KEY_MODIFIERS and right in _MODIFIED_CREDENTIAL_NOUNS)
        or (left in ("token", "authorization") and right in _CREDENTIAL_VALUE_QUALIFIERS)
        or (left == "key" and right in ("pem", "material"))
        for left, right in zip(bases, bases[1:])
    )


def scrub_json_value(value):
    """Recursively redact values whose dict key denotes a credential; scrub surviving strings and keys."""
    if isinstance(value, dict):
        return {
            (scrub_plain_text(k) if isinstance(k, str) else k): (
                "[REDACTED]" if is_secret_key(k) else scrub_json_value(v)
            )
            for k, v in value.items()
        }
    if isinstance(value, list):
        return [scrub_json_value(item) for item in value]
    if isinstance(value, str):
        return scrub_plain_text(value)
    return value


def maybe_scrub_json_text(text):
    """Scrub JSON/NDJSON secret keys and values, applying plain-text scrubbing to non-JSON runs."""
    stripped = text.lstrip("\ufeff").strip()
    if not stripped:
        return text
    if stripped[0] in ("{", "["):
        try:
            parsed = json.loads(stripped)
            return json.dumps(scrub_json_value(parsed), indent=2)
        except ValueError:
            pass
    lines = text.splitlines()
    if len(lines) <= 1:
        return scrub_plain_text(text)
    out_lines = []
    plain_run = []
    changed = False

    def flush_plain():
        if plain_run:
            out_lines.append(scrub_plain_text("\n".join(plain_run)))
            plain_run.clear()

    for line in lines:
        s = line.lstrip("\ufeff").strip()
        if s and s[0] in ("{", "["):
            try:
                parsed_line = json.loads(s)
                flush_plain()
                out_lines.append(json.dumps(scrub_json_value(parsed_line)))
                changed = True
                continue
            except ValueError:
                pass
        plain_run.append(line)
    if not changed:
        return scrub_plain_text(text)
    flush_plain()
    return "\n".join(out_lines)


def looks_like_zero_tests(text):
    """True when command output matches a known zero-executed test signature."""
    if not text:
        return False
    return any(marker.search(text) for marker in _ZERO_TEST_MARKERS)


def _git_output(args):
    """Return stripped git stdout, or None when git is unavailable or fails."""
    try:
        proc = subprocess.run(
            ["git"] + list(args),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            errors="replace",
            timeout=5,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    return proc.stdout.strip()


def get_git_provenance():
    """Capture full HEAD SHA, dirty-tree state, and host/OS/toolchain summary."""
    sha = _git_output(["rev-parse", "HEAD"]) or "unknown"
    porcelain = _git_output(["status", "--porcelain"])
    dirty = bool(porcelain)
    return {
        "sha": sha,
        "dirty": dirty,
        "os": platform.system() or "unknown",
        "release": platform.release() or "unknown",
        "arch": platform.machine() or "unknown",
        "python": platform.python_version(),
    }


def is_setup_or_crash(exit_code):
    """True when the shell never ran a real check: missing binary, not executable, or signal crash."""
    if exit_code is None:
        return True
    if exit_code < 0:
        return True
    return exit_code in SETUP_FAILURE_EXIT_CODES


def run_command(label, cmd, expect_fail, expected_status=None):
    """Execute one shell command in its own process group with bounded timeout and return a result dict."""
    start = time.monotonic()
    timed_out = False
    exit_code = None
    stdout = ""
    stderr = ""
    try:
        proc = subprocess.Popen(
            cmd,
            shell=True,
            start_new_session=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            errors="replace",
        )
        try:
            stdout, stderr = proc.communicate(timeout=DEFAULT_TIMEOUT_SECS)
            exit_code = proc.returncode
        except subprocess.TimeoutExpired:
            timed_out = True
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except OSError:
                proc.kill()
            stdout, err_part = proc.communicate()
            stderr = (err_part + "\n" if err_part else "") + "Timed out after {}s".format(DEFAULT_TIMEOUT_SECS)
    except OSError as exc:
        stderr = "Failed to start command: {}".format(exc)
    duration_ms = int(round((time.monotonic() - start) * 1000))

    if expect_fail:
        passed = (
            (not timed_out)
            and (exit_code is not None)
            and (exit_code != 0)
            and (not is_setup_or_crash(exit_code))
        )
        if expected_status is not None:
            passed = passed and (exit_code == expected_status)
    else:
        passed = (not timed_out) and (exit_code == 0)

    raw_combined = "{}\n{}".format(stdout or "", stderr or "")
    return {
        "label": label,
        "cmd": cmd,
        "expect_fail": expect_fail,
        "expected_status": expected_status,
        "exit_code": exit_code,
        "timed_out": timed_out,
        "duration_ms": duration_ms,
        "passed": passed,
        "guard_fail": "",
        "raw_combined": raw_combined,
        "stdout": maybe_scrub_json_text(stdout),
        "stderr": maybe_scrub_json_text(stderr),
    }


def apply_output_guards(result, allow_zero_labels, expect_matches):
    """Fail a check when zero tests ran or an --expect-match regex misses."""
    combined = result.get("raw_combined") or ""
    if (not result["expect_fail"]) and looks_like_zero_tests(combined):
        if result["label"] not in allow_zero_labels:
            result["passed"] = False
            result["guard_fail"] = "zero tests executed"
    for label, pattern in expect_matches:
        if label != result["label"]:
            continue
        if pattern.search(combined) is None:
            result["passed"] = False
            miss = "expect-match missed /{}/".format(pattern.pattern)
            result["guard_fail"] = (
                "{}; {}".format(result["guard_fail"], miss) if result["guard_fail"] else miss
            )
    return result


def load_attachment(label, path):
    """Read and classify an attachment by extension into a renderable dict."""
    ext = os.path.splitext(path)[1].lower()
    if ext in _IMAGE_MIME:
        with open(path, "rb") as fh:
            encoded = base64.b64encode(fh.read()).decode("ascii")
        return {
            "label": label,
            "path": path,
            "kind": "image",
            "data_uri": "data:{};base64,{}".format(_IMAGE_MIME[ext], encoded),
        }
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        raw = fh.read()
    if ext == ".svg":
        start = raw.lower().find("<svg")
        if start == -1:
            raise ValueError("SVG attachment missing <svg> element: {}".format(path))
        cleaned = raw[start:].strip()
        if "<script" in cleaned.lower():
            raise ValueError("SVG attachment must not contain <script>: {}".format(path))
        encoded = base64.b64encode(cleaned.encode("utf-8")).decode("ascii")
        return {
            "label": label,
            "path": path,
            "kind": "image",
            "data_uri": "data:image/svg+xml;base64,{}".format(encoded),
        }
    if ext == ".json":
        try:
            parsed = json.loads(raw.lstrip("\ufeff"))
        except ValueError as exc:
            raise ValueError("invalid JSON attachment {}: {}".format(path, exc))
        return {
            "label": label,
            "path": path,
            "kind": "text",
            "content": json.dumps(scrub_json_value(parsed), indent=2),
        }
    return {"label": label, "path": path, "kind": "text", "content": scrub_plain_text(raw)}


def format_duration(duration_ms):
    if duration_ms < 1000:
        return "{} ms".format(duration_ms)
    return "{:.2f} s".format(duration_ms / 1000.0)


def render_run_card(item):
    status_text = "PASS" if item["passed"] else "FAIL"
    status_cls = "pass" if item["passed"] else "fail"
    mode_tag = "expect-fail" if item["expect_fail"] else "run"
    exit_label = "timeout" if item["timed_out"] else "exit {}".format(item["exit_code"])
    parts = [
        '<article class="card card-{}">'.format(status_cls),
        '  <div class="card-head">',
        '    <div class="card-title"><span class="badge badge-{}">{}</span> <span class="tag">{}</span> {}</div>'.format(
            status_cls, status_text, mode_tag, html.escape(item["label"], quote=True)
        ),
        '    <div class="meta-inline">{} &middot; {}</div>'.format(
            html.escape(exit_label, quote=True), html.escape(format_duration(item["duration_ms"]), quote=True)
        ),
        "  </div>",
        '  <div class="cmd"><code>$ {}</code></div>'.format(html.escape(item["cmd"], quote=True)),
    ]
    if item.get("guard_fail"):
        parts.append(
            '  <div class="empty">{}</div>'.format(html.escape(item["guard_fail"], quote=True))
        )
    if item["stdout"]:
        parts.append('  <div class="stream-label">stdout</div>')
        parts.append("  <pre><code>{}</code></pre>".format(html.escape(item["stdout"], quote=True)))
    if item["stderr"]:
        parts.append('  <div class="stream-label">stderr</div>')
        parts.append('  <pre class="stderr"><code>{}</code></pre>'.format(html.escape(item["stderr"], quote=True)))
    if not item["stdout"] and not item["stderr"]:
        parts.append('  <div class="empty">(no output)</div>')
    parts.append("</article>")
    return "\n".join(parts)


def render_attachment_card(att):
    escaped_label = html.escape(att["label"], quote=True)
    escaped_path = html.escape(att["path"], quote=True)
    parts = [
        '<article class="card card-attach">',
        '  <div class="card-head">',
        '    <div class="card-title"><span class="tag">attach</span> {}</div>'.format(escaped_label),
        '    <div class="meta-inline">{}</div>'.format(escaped_path),
        "  </div>",
    ]
    if att["kind"] == "image":
        parts.append(
            '  <div class="media-frame"><img src="{}" alt="{}" /></div>'.format(
                att["data_uri"], escaped_label
            )
        )
    else:
        parts.append("  <pre><code>{}</code></pre>".format(html.escape(att["content"], quote=True)))
    parts.append("</article>")
    return "\n".join(parts)


def render_dossier_cards(entries):
    """Render claim/disproof/condition/substitution/unverified cards as strict-CSP HTML."""
    if not entries:
        return ""
    cards = []
    for kind, text in entries:
        cards.append(
            '<article class="card card-dossier">'
            '<div class="card-head"><div class="card-title"><span class="tag">{}</span></div></div>'
            '<p class="summary-text">{}</p>'
            "</article>".format(html.escape(kind, quote=True), html.escape(text, quote=True))
        )
    return '<section class="board-section"><h2>Evidence Dossier</h2>\n{}\n</section>'.format(
        "\n".join(cards)
    )


def render_html(title, summary_text, provenance, generated_at, results, attachments, dossier_entries):
    """Build a self-contained, strict-CSP-safe FigJam-styled HTML Proof Artifact."""
    total = len(results)
    passed_count = sum(1 for r in results if r["passed"])
    all_passed = total > 0 and passed_count == total
    overall_cls = "pass" if all_passed else "fail"
    overall_text = "PASS" if all_passed else "FAIL"
    escaped_title = html.escape(title, quote=True)

    summary_block = ""
    if summary_text:
        summary_block = (
            '<section class="sticky-note">'
            "<h2>Summary</h2>"
            '<p class="summary-text">{}</p>'
            "</section>"
        ).format(html.escape(summary_text, quote=True))

    dossier_block = render_dossier_cards(dossier_entries)

    checks_block = ""
    if results:
        cards_html = "\n".join(render_run_card(r) for r in results)
        checks_block = '<section class="board-section"><h2>Verification Checks</h2>\n{}\n</section>'.format(
            cards_html
        )

    attachments_block = ""
    if attachments:
        att_html = "\n".join(render_attachment_card(a) for a in attachments)
        attachments_block = '<section class="board-section"><h2>Attachments</h2>\n{}\n</section>'.format(
            att_html
        )

    dirty_badge = ""
    if provenance.get("dirty"):
        dirty_badge = '<span class="badge badge-dirty">DIRTY WORKTREE</span>'

    host_summary = "{} {} {}".format(
        provenance.get("os") or "unknown",
        provenance.get("release") or "unknown",
        provenance.get("arch") or "unknown",
    )

    return """<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>{title}</title>
<style>
  :root {{
    --bg: #f8f7f4;
    --dot: #d6d3cd;
    --ink: #1f2328;
    --muted: #59636e;
    --card: #ffffff;
    --border: #e2dfd7;
    --pass-bg: #e6f7ed;
    --pass-fg: #166534;
    --pass-bd: #86efac;
    --fail-bg: #fde8e8;
    --fail-fg: #991b1b;
    --fail-bd: #fca5a5;
    --note-bg: #fef9c3;
    --note-bd: #fde047;
    --tag-bg: #ede9fe;
    --tag-fg: #5b21b6;
    --dirty-bg: #fef3c7;
    --dirty-fg: #92400e;
    --dirty-bd: #f59e0b;
  }}
  * {{ box-sizing: border-box; }}
  body {{
    margin: 0;
    padding: 28px 20px 48px;
    color: var(--ink);
    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Helvetica, Arial, sans-serif;
    background-color: var(--bg);
    background-image: radial-gradient(var(--dot) 1px, transparent 1px);
    background-size: 18px 18px;
    line-height: 1.5;
  }}
  .canvas {{ max-width: 960px; margin: 0 auto; }}
  .hero {{
    background: var(--card);
    border: 2px solid var(--border);
    border-radius: 16px;
    padding: 20px 24px;
    box-shadow: 0 4px 14px rgba(15, 23, 42, 0.06);
    margin-bottom: 20px;
  }}
  .hero-top {{
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
  }}
  h1 {{ margin: 0; font-size: 1.5rem; }}
  h2 {{ margin: 0 0 12px; font-size: 1.05rem; color: var(--muted); text-transform: uppercase; letter-spacing: 0.04em; }}
  .meta {{ display: flex; flex-wrap: wrap; gap: 14px; margin-top: 10px; font-size: 0.85rem; color: var(--muted); }}
  .badge {{
    display: inline-block;
    padding: 3px 10px;
    border-radius: 999px;
    font-size: 0.78rem;
    font-weight: 700;
    letter-spacing: 0.04em;
  }}
  .badge-pass {{ background: var(--pass-bg); color: var(--pass-fg); border: 1px solid var(--pass-bd); }}
  .badge-fail {{ background: var(--fail-bg); color: var(--fail-fg); border: 1px solid var(--fail-bd); }}
  .badge-dirty {{ background: var(--dirty-bg); color: var(--dirty-fg); border: 1px solid var(--dirty-bd); }}
  .tag {{
    display: inline-block;
    padding: 2px 8px;
    border-radius: 999px;
    font-size: 0.75rem;
    font-weight: 600;
    background: var(--tag-bg);
    color: var(--tag-fg);
  }}
  .sticky-note {{
    background: var(--note-bg);
    border: 1.5px solid var(--note-bd);
    border-radius: 14px;
    padding: 16px 20px;
    box-shadow: 0 3px 10px rgba(15, 23, 42, 0.05);
    margin-bottom: 20px;
  }}
  .summary-text {{ margin: 0; white-space: pre-wrap; }}
  .board-section {{ margin-top: 22px; }}
  .card {{
    background: var(--card);
    border: 1.5px solid var(--border);
    border-radius: 14px;
    padding: 16px 18px;
    margin-bottom: 14px;
    box-shadow: 0 2px 8px rgba(15, 23, 42, 0.04);
  }}
  .card-pass {{ border-left: 5px solid var(--pass-bd); }}
  .card-fail {{ border-left: 5px solid var(--fail-bd); }}
  .card-attach {{ border-left: 5px solid #c4b5fd; }}
  .card-dossier {{ border-left: 5px solid #93c5fd; }}
  .card-head {{
    display: flex;
    flex-wrap: wrap;
    align-items: center;
    justify-content: space-between;
    gap: 8px;
    margin-bottom: 10px;
  }}
  .card-title {{ font-weight: 600; display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }}
  .meta-inline {{ font-size: 0.82rem; color: var(--muted); font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }}
  .cmd {{
    background: #f4f3ef;
    border-radius: 8px;
    padding: 8px 10px;
    margin-bottom: 10px;
    font-size: 0.85rem;
    overflow-x: auto;
  }}
  .stream-label {{ font-size: 0.75rem; font-weight: 600; color: var(--muted); margin: 8px 0 4px; text-transform: uppercase; }}
  pre {{
    margin: 0;
    padding: 10px 12px;
    background: #1e242b;
    color: #eef2f6;
    border-radius: 8px;
    overflow-x: auto;
    font-size: 0.82rem;
    line-height: 1.45;
  }}
  pre.stderr {{ background: #2c1b1d; color: #fecaca; }}
  code {{ font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }}
  .empty {{ font-size: 0.82rem; color: var(--muted); font-style: italic; }}
  .media-frame img {{ max-width: 100%; height: auto; border-radius: 8px; border: 1px solid var(--border); }}
</style>
</head>
<body>
<main class="canvas">
  <header class="hero">
    <div class="hero-top">
      <h1>{title}</h1>
      <span class="badge badge-{overall_cls}">{overall_text} ({passed}/{total})</span>
    </div>
    <div class="meta">
      <span>git: <code>{git_sha}</code></span>
      {dirty_badge}
      <span>host: <code>{host_summary}</code></span>
      <span>python: <code>{python_version}</code></span>
      <span>generated: <code>{generated_at}</code></span>
      <span>attachments: <code>{att_count}</code></span>
    </div>
  </header>
  {summary_block}
  {dossier_block}
  {checks_block}
  {attachments_block}
</main>
</body>
</html>
""".format(
        title=escaped_title,
        overall_cls=overall_cls,
        overall_text=overall_text,
        passed=passed_count,
        total=total,
        git_sha=html.escape(provenance.get("sha") or "unknown", quote=True),
        dirty_badge=dirty_badge,
        host_summary=html.escape(host_summary, quote=True),
        python_version=html.escape(provenance.get("python") or "unknown", quote=True),
        generated_at=html.escape(generated_at, quote=True),
        att_count=len(attachments),
        summary_block=summary_block,
        dossier_block=dossier_block,
        checks_block=checks_block,
        attachments_block=attachments_block,
    )


def build_parser():
    parser = argparse.ArgumentParser(
        prog="proof.py",
        description="Package command runs, fail-closed checks, and attachments into a strict-CSP FigJam HTML Proof Artifact.",
    )
    parser.add_argument("--title", required=True, help="Artifact title (required)")
    parser.add_argument("--summary", default=None, help="Summary text or path to a text file")
    parser.add_argument("--run", action="append", default=[], metavar="LABEL=CMD", help="Command expected to exit 0")
    parser.add_argument(
        "--expect-fail",
        action="append",
        default=[],
        metavar="LABEL=CMD",
        help="Command expected to exit non-zero (fail-closed check). Exit 126, 127, and signal crashes fail.",
    )
    parser.add_argument(
        "--expect-fail-status",
        action="append",
        default=[],
        metavar="LABEL=CODE",
        help="Require --expect-fail LABEL to exit with CODE (repeatable)",
    )
    parser.add_argument(
        "--allow-zero-tests",
        action="append",
        default=[],
        metavar="LABEL",
        help="Allow a named check label to pass when output shows zero executed tests",
    )
    parser.add_argument(
        "--expect-match",
        action="append",
        default=[],
        metavar="LABEL=REGEX",
        help="Require the named check output to match REGEX (repeatable)",
    )
    parser.add_argument("--claim", action="append", default=[], help="Scoped claim card (repeatable)")
    parser.add_argument("--disproof", action="append", default=[], help="Observation that would refute the claim")
    parser.add_argument(
        "--condition",
        action="append",
        default=[],
        metavar="KEY=VALUE",
        help="Record a tested condition as KEY=VALUE (repeatable)",
    )
    parser.add_argument(
        "--substitution",
        action="append",
        default=[],
        metavar="SIM=REAL",
        help="Record a simulator/stub substitution as SIM=REAL (repeatable)",
    )
    parser.add_argument(
        "--unverified",
        action="append",
        default=[],
        metavar="TEXT",
        help="Record an unverified gap (repeatable)",
    )
    parser.add_argument("--attach", action="append", default=[], metavar="LABEL=PATH", help="File to embed")
    parser.add_argument("--out", default=None, help="Output HTML path (default: $OWO_HOME/artifacts/<slug>/index.html)")
    parser.add_argument("--no-open", action="store_true", help="Write HTML only; do not invoke artifact.sh")
    return parser


def resolve_summary(raw_summary):
    if raw_summary is None:
        return ""
    if os.path.isfile(raw_summary):
        with open(raw_summary, "r", encoding="utf-8", errors="replace") as fh:
            return fh.read().strip()
    return raw_summary


def open_via_artifact_sh(title, out_path):
    script_dir = os.path.dirname(os.path.realpath(__file__))
    artifact_sh = os.path.normpath(os.path.join(script_dir, "..", "artifact", "artifact.sh"))
    if not os.path.isfile(artifact_sh):
        sys.stderr.write("proof: artifact.sh not found at {}\n".format(artifact_sh))
        return 1
    try:
        proc = subprocess.run(
            ["bash", artifact_sh, "open", title, out_path],
            timeout=DEFAULT_TIMEOUT_SECS,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        sys.stderr.write("proof: failed to invoke artifact.sh: {}\n".format(exc))
        return 1
    return proc.returncode


def collect_dossier_entries(args):
    """Validate and collect dossier flags into (kind, text) pairs."""
    entries = []
    for text in args.claim:
        if not str(text).strip():
            raise ValueError("--claim must not be empty")
        entries.append(("claim", text))
    for text in args.disproof:
        if not str(text).strip():
            raise ValueError("--disproof must not be empty")
        entries.append(("disproof", text))
    for raw in args.condition:
        key, value = parse_pair(raw, "--condition")
        entries.append(("condition", "{}={}".format(key, value)))
    for raw in args.substitution:
        sim, real = parse_pair(raw, "--substitution")
        entries.append(("substitution", "{}={}".format(sim, real)))
    for text in args.unverified:
        if not str(text).strip():
            raise ValueError("--unverified must not be empty")
        entries.append(("unverified", text))
    return entries


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)

    title = args.title.strip()
    if not title:
        sys.stderr.write("proof: --title must not be empty\n")
        return 2

    try:
        run_specs = [parse_pair(item, "--run") for item in args.run]
        fail_specs = [parse_pair(item, "--expect-fail") for item in args.expect_fail]
        status_specs = [parse_pair(item, "--expect-fail-status") for item in args.expect_fail_status]
        match_specs = [parse_pair(item, "--expect-match") for item in args.expect_match]
        attach_specs = [parse_pair(item, "--attach") for item in args.attach]
        dossier_entries = collect_dossier_entries(args)
    except ValueError as exc:
        sys.stderr.write("proof: {}\n".format(exc))
        return 2

    expected_status_by_label = {}
    fail_labels = {label for label, _ in fail_specs}
    check_labels = {label for label, _ in run_specs} | fail_labels
    for label, raw_code in status_specs:
        if label not in fail_labels:
            sys.stderr.write("proof: --expect-fail-status label {!r} has no matching --expect-fail\n".format(label))
            return 2
        try:
            code = int(raw_code, 10)
        except ValueError:
            sys.stderr.write("proof: --expect-fail-status code must be an integer, got {!r}\n".format(raw_code))
            return 2
        if code <= 0:
            sys.stderr.write("proof: --expect-fail-status code must be a positive exit status, got {}\n".format(code))
            return 2
        expected_status_by_label[label] = code

    allow_zero_labels = set()
    for raw_label in args.allow_zero_tests:
        label = raw_label.strip()
        if not label:
            sys.stderr.write("proof: --allow-zero-tests label must not be empty\n")
            return 2
        if label not in check_labels:
            sys.stderr.write("proof: --allow-zero-tests label {!r} has no matching --run or --expect-fail\n".format(label))
            return 2
        allow_zero_labels.add(label)

    expect_matches = []
    for label, raw_regex in match_specs:
        if label not in check_labels:
            sys.stderr.write("proof: --expect-match label {!r} has no matching --run or --expect-fail\n".format(label))
            return 2
        try:
            compiled = re.compile(raw_regex)
        except re.error as exc:
            sys.stderr.write("proof: --expect-match regex is invalid: {}\n".format(exc))
            return 2
        expect_matches.append((label, compiled))

    for _, path in attach_specs:
        if not os.path.isfile(path):
            sys.stderr.write("proof: attachment not found: {}\n".format(path))
            return 2

    temp_stage = None
    if args.out:
        out_path = args.out
    else:
        owo_home = resolve_owo_home()
        if not owo_home:
            sys.stderr.write("proof: cannot determine output path (OWO_HOME and HOME unset); pass --out\n")
            return 2
        if args.no_open:
            out_path = os.path.join(owo_home, "artifacts", safe_name(title), "index.html")
        else:
            temp_stage = tempfile.TemporaryDirectory(prefix="owo-proof-")
            out_path = os.path.join(temp_stage.name, "index.html")

    try:
        try:
            summary_text = scrub_plain_text(resolve_summary(args.summary))
        except OSError as exc:
            sys.stderr.write("proof: failed to read --summary: {}\n".format(exc))
            return 1

        provenance = get_git_provenance()
        generated_at = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

        results = []
        for label, cmd in run_specs:
            results.append(
                apply_output_guards(
                    run_command(label, cmd, expect_fail=False),
                    allow_zero_labels,
                    expect_matches,
                )
            )
        for label, cmd in fail_specs:
            results.append(
                apply_output_guards(
                    run_command(
                        label,
                        cmd,
                        expect_fail=True,
                        expected_status=expected_status_by_label.get(label),
                    ),
                    allow_zero_labels,
                    expect_matches,
                )
            )

        attachments = []
        try:
            for label, path in attach_specs:
                attachments.append(load_attachment(label, path))
        except (OSError, ValueError) as exc:
            sys.stderr.write("proof: failed to load attachment: {}\n".format(exc))
            return 1

        doc = render_html(
            title,
            summary_text,
            provenance,
            generated_at,
            results,
            attachments,
            dossier_entries,
        )

        try:
            parent = os.path.dirname(out_path)
            if parent:
                if os.path.islink(parent):
                    raise OSError("refusing to write through symlinked directory: {}".format(parent))
                os.makedirs(parent, exist_ok=True)
            if os.path.islink(out_path):
                raise OSError("refusing to overwrite symlinked file: {}".format(out_path))
            flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC | getattr(os, "O_NOFOLLOW", 0)
            fd = os.open(out_path, flags, 0o644)
            with os.fdopen(fd, "w", encoding="utf-8") as fh:
                fh.write(doc)
        except OSError as exc:
            sys.stderr.write("proof: failed to write {}: {}\n".format(out_path, exc))
            return 1

        all_passed = bool(results) and all(r["passed"] for r in results)
        if not results:
            sys.stderr.write("proof: at least one --run or --expect-fail check is required\n")

        if args.no_open:
            sys.stdout.write("{}\n".format(out_path))
            return 0 if all_passed else 1

        open_rc = open_via_artifact_sh(title, out_path)
        if open_rc != 0:
            return open_rc
        return 0 if all_passed else 1
    finally:
        if temp_stage is not None:
            temp_stage.cleanup()


if __name__ == "__main__":
    sys.exit(main())

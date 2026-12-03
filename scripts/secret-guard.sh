#!/bin/bash
# PreToolUse guard enforcing RULE-036 (never see a key) and RULE-039 (read-only reference repos + plugin root).
# Supports both Claude Code ("claude") and Antigravity ("agy") payloads; fails closed on malformed JSON.
set -euo pipefail

explicit_mode=""
if [ "$#" -gt 1 ]; then
    echo "secret-guard.sh: usage: secret-guard.sh [claude|agy]" >&2
    exit 2
elif [ "$#" -eq 1 ]; then
    case "$1" in
        claude|agy)
            explicit_mode="$1"
            ;;
        *)
            echo "secret-guard.sh: invalid mode '$1' (expected claude or agy)" >&2
            exit 2
            ;;
    esac
fi

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
default_root="$(CDPATH='' cd -- "$script_dir/.." && pwd)"
plugin_root="${CLAUDE_PLUGIN_ROOT:-${PLUGIN_ROOT:-$default_root}}"
while [ "${#plugin_root}" -gt 1 ] && [ "${plugin_root%"/"}" != "$plugin_root" ]; do
    plugin_root="${plugin_root%/}"
done

if [ -f "$default_root/tools/lib/owo-home.sh" ]; then
    # shellcheck disable=SC1091
    . "$default_root/tools/lib/owo-home.sh"
fi

exec python3 -c '
import fnmatch
import json
import os
import re
import shlex
import sys

explicit_mode = sys.argv[1]
plugin_root = sys.argv[2]
env_owo_home = sys.argv[3]

WRITE_TOOLS = {
    "Write",
    "Edit",
    "MultiEdit",
    "NotebookEdit",
    "write_file",
    "edit_file",
    "replace_file_content",
    "multi_replace_file_content",
}

SHELL_TOOLS = {"Bash", "run_command"}

ENV_ALLOWLIST = {".env.example", ".env.sample", ".env.template"}

SECRET_EXT_PATTERNS = ("*.pem", "*.p12", "*.p8", "*.key")


def resolve_owo_home(home_dir, explicit_owo):
    if explicit_owo:
        return explicit_owo.rstrip("/") or "/"
    if home_dir:
        owo_default = os.path.join(home_dir, ".owo")
        if os.path.exists(owo_default) or os.path.islink(owo_default):
            return owo_default
        legacy_context = os.path.join(home_dir, "context")
        if os.path.exists(legacy_context) or os.path.islink(legacy_context):
            return legacy_context
        return owo_default
    return ""


def emit_allow():
    sys.stdout.write("{}\n")
    sys.exit(0)


def emit_deny(mode, reason):
    if mode == "agy":
        payload = {"decision": "deny", "reason": reason}
    else:
        payload = {
            "hookSpecificOutput": {
                "hookEventName": "PreToolUse",
                "permissionDecision": "deny",
                "permissionDecisionReason": reason,
            }
        }
    sys.stdout.write(json.dumps(payload, separators=(",", ":")) + "\n")
    sys.exit(0)


def dir_variants(path_str):
    variants = []
    if not path_str:
        return variants
    norm = os.path.normpath(path_str)
    variants.append(norm)
    try:
        real = os.path.realpath(norm)
        if real not in variants:
            variants.append(real)
    except OSError:
        pass
    return variants


def is_under_any(candidate, dirs):
    for directory in dirs:
        d = directory.rstrip("/")
        if not d:
            continue
        if candidate == d or candidate.startswith(d + "/"):
            return True
    return False


def expand_vars(raw_text, home_dir, owo_home):
    text = raw_text
    if owo_home:
        text = text.replace("${OWO_HOME}", owo_home).replace("$OWO_HOME", owo_home)
    if home_dir:
        text = text.replace("${HOME}", home_dir).replace("$HOME", home_dir)
        if text == "~":
            text = home_dir
        elif text.startswith("~/"):
            text = home_dir.rstrip("/") + text[1:]
    return text


def path_candidates(raw_path, cwd, home_dir, owo_home):
    expanded = expand_vars(raw_path, home_dir, owo_home)
    if not os.path.isabs(expanded):
        logical = os.path.normpath(os.path.join(cwd, expanded))
    else:
        logical = os.path.normpath(expanded)
    candidates = [logical]
    try:
        real = os.path.realpath(logical)
        if real not in candidates:
            candidates.append(real)
    except OSError:
        pass
    return candidates


def load_extra_patterns(owo_home, home_dir):
    if not owo_home:
        return [], None
    deny_file = os.path.join(owo_home, "extensions", "secret-deny.txt")
    if not os.path.exists(deny_file) and not os.path.islink(deny_file):
        return [], None
    patterns = []
    try:
        with open(deny_file, "r", encoding="utf-8") as fh:
            for raw_line in fh:
                line = raw_line.strip()
                if not line or line.startswith("#"):
                    continue
                patterns.append(expand_vars(line, home_dir, owo_home))
    except OSError as exc:
        return [], f"secret-guard: unable to read {deny_file} ({exc}); failing closed (RULE-036)"
    return patterns, None


def matches_extra_pattern(candidate, pattern):
    base = os.path.basename(candidate)
    if "/" not in pattern:
        return fnmatch.fnmatch(base, pattern) or fnmatch.fnmatch(candidate, pattern)

    if pattern.endswith("/**"):
        prefix = pattern[:-3]
        if prefix.startswith("**/"):
            segment = prefix[3:]
            if segment and (f"/{segment}/" in candidate or candidate.endswith(f"/{segment}")):
                return True
        elif os.path.isabs(prefix):
            if is_under_any(candidate, dir_variants(prefix)):
                return True

    if fnmatch.fnmatch(candidate, pattern):
        return True
    if pattern.startswith("**/"):
        tail = pattern[3:]
        if fnmatch.fnmatch(candidate, "*/" + tail) or fnmatch.fnmatch(base, tail):
            return True
    if os.path.isabs(pattern) and not any(ch in pattern for ch in "*?["):
        if is_under_any(candidate, dir_variants(pattern)):
            return True
    return False


def check_secret_path(raw_path, cwd, home_dir, owo_home, extra_patterns):
    if not raw_path or not isinstance(raw_path, str):
        return None
    candidates = path_candidates(raw_path, cwd, home_dir, owo_home)

    sensitive_home_dirs = []
    if home_dir:
        for rel in (".ssh", ".aws", ".gnupg"):
            sensitive_home_dirs.extend(dir_variants(os.path.join(home_dir, rel)))

    creds_dirs = dir_variants(os.path.join(owo_home, "credentials")) if owo_home else []
    allowed_cred_files = set()
    if owo_home:
        for rel in ("credentials/README.md", "credentials/boxes/connection-guide.md"):
            for variant in dir_variants(os.path.join(owo_home, rel)):
                allowed_cred_files.add(variant)

    for candidate in candidates:
        if is_under_any(candidate, sensitive_home_dirs):
            return f"Blocked access to protected credential path {raw_path!r} (RULE-036)"

        base = os.path.basename(candidate)
        if base == ".env" or (base.startswith(".env.") and base not in ENV_ALLOWLIST):
            return f"Blocked access to environment secret {raw_path!r} (RULE-036)"

        if any(fnmatch.fnmatch(base, pat) for pat in SECRET_EXT_PATTERNS):
            return f"Blocked access to key/certificate file {raw_path!r} (RULE-036)"

        if "id_rsa" in base or "id_ed25519" in base:
            return f"Blocked access to SSH key file {raw_path!r} (RULE-036)"

        if base == "credentials.json" or fnmatch.fnmatch(base, "service-account*.json"):
            return f"Blocked access to credential JSON {raw_path!r} (RULE-036)"

        if is_under_any(candidate, creds_dirs) and candidate not in allowed_cred_files:
            return f"Blocked access to $OWO_HOME/credentials secret {raw_path!r} (RULE-036)"

        for pat in extra_patterns:
            if matches_extra_pattern(candidate, pat):
                return f"Blocked access matching local secret-deny rule {pat!r} (RULE-036)"

    return None


def check_readonly_write(raw_path, cwd, home_dir, owo_home, root_dir):
    if not raw_path or not isinstance(raw_path, str):
        return None
    candidates = path_candidates(raw_path, cwd, home_dir, owo_home)
    repo_dirs = dir_variants(os.path.join(owo_home, "repos")) if owo_home else []
    plugin_dirs = dir_variants(root_dir) if root_dir else []

    for candidate in candidates:
        if is_under_any(candidate, repo_dirs):
            return f"Blocked write to read-only reference repo {raw_path!r} (RULE-039)"
        if is_under_any(candidate, plugin_dirs):
            return f"Blocked write to immutable plugin root {raw_path!r} (RULE-039)"
    return None


def extract_shell_tokens(command_text):
    tokens = []
    rough_parts = re.split(r"(?:&&|\|\||[|;\n`()]|\$\(|[<>]{1,2})", command_text)
    for part in rough_parts:
        part = part.strip()
        if not part:
            continue
        try:
            sub_tokens = shlex.split(part, posix=True)
        except ValueError:
            sub_tokens = part.split()
        for tok in sub_tokens:
            tokens.append(tok)
            if "=" in tok and not tok.startswith("="):
                _, rhs = tok.split("=", 1)
                if rhs:
                    tokens.append(rhs)
    return tokens


def extract_path_args(tool_name, tool_args):
    if tool_name in ("Grep", "grep_search"):
        keys = ("path", "Path", "SearchPath", "glob")
    elif tool_name in ("Glob", "find_by_name"):
        keys = ("path", "Path", "SearchDirectory", "pattern", "Pattern")
    else:
        keys = ("file_path", "path", "Path", "AbsolutePath", "TargetFile")
    found = []
    for key in keys:
        val = tool_args.get(key)
        if isinstance(val, str) and val.strip():
            found.append(val.strip())
    if tool_name in ("Grep", "grep_search", "Glob", "find_by_name"):
        includes = tool_args.get("Includes")
        if isinstance(includes, list):
            for item in includes:
                if isinstance(item, str) and item.strip():
                    found.append(item.strip())
    return found


def main():
    raw_stdin = sys.stdin.read()
    fallback_mode = explicit_mode if explicit_mode else "claude"

    if not raw_stdin.strip():
        emit_deny(fallback_mode, "secret-guard: empty hook payload (fail-closed)")

    try:
        payload = json.loads(raw_stdin)
    except json.JSONDecodeError as exc:
        emit_deny(fallback_mode, f"secret-guard: malformed JSON payload ({exc}) (fail-closed)")

    if not isinstance(payload, dict):
        emit_deny(fallback_mode, "secret-guard: hook payload must be a JSON object (fail-closed)")

    if explicit_mode:
        mode = explicit_mode
    elif "toolCall" in payload:
        mode = "agy"
    else:
        mode = "claude"

    home_dir = os.environ.get("HOME", "").rstrip("/")
    owo_home = resolve_owo_home(home_dir, env_owo_home)
    cwd = payload.get("cwd")
    if not isinstance(cwd, str) or not cwd:
        cwd = os.getcwd()

    extra_patterns, extra_err = load_extra_patterns(owo_home, home_dir)
    if extra_err:
        emit_deny(mode, extra_err)

    if mode == "agy":
        tool_call = payload.get("toolCall")
        if not isinstance(tool_call, dict):
            emit_deny(mode, "secret-guard: missing or invalid toolCall object (fail-closed)")
        tool_name = tool_call.get("name", "")
        tool_args = tool_call.get("args", {})
    else:
        tool_name = payload.get("tool_name", "")
        tool_args = payload.get("tool_input", {})

    if not isinstance(tool_name, str) or not isinstance(tool_args, dict):
        emit_deny(mode, "secret-guard: invalid tool name or arguments object (fail-closed)")

    if tool_name in SHELL_TOOLS:
        cmd_cwd = tool_args.get("Cwd")
        effective_cwd = cmd_cwd if isinstance(cmd_cwd, str) and cmd_cwd else cwd
        command_text = tool_args.get("command") or tool_args.get("CommandLine") or ""
        if not isinstance(command_text, str):
            emit_deny(mode, "secret-guard: shell command must be a string (fail-closed)")
        for token in extract_shell_tokens(command_text):
            if token.startswith("-") and "=" not in token:
                continue
            reason = check_secret_path(token, effective_cwd, home_dir, owo_home, extra_patterns)
            if reason:
                emit_deny(mode, reason)
        emit_allow()

    for candidate_path in extract_path_args(tool_name, tool_args):
        reason = check_secret_path(candidate_path, cwd, home_dir, owo_home, extra_patterns)
        if reason:
            emit_deny(mode, reason)
        if tool_name in WRITE_TOOLS:
            write_reason = check_readonly_write(
                candidate_path, cwd, home_dir, owo_home, plugin_root
            )
            if write_reason:
                emit_deny(mode, write_reason)

    emit_allow()


main()
' "$explicit_mode" "$plugin_root" "${OWO_HOME:-}"

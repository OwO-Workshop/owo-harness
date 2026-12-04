#!/bin/bash
# PreToolUse guard enforcing RULE-036 (never see a key) and RULE-039 (read-only reference repos + plugin root).
# Supports both Claude Code ("claude") and Antigravity ("agy") payloads; fails closed on malformed JSON or errors.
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
plugin_root="${CLAUDE_PLUGIN_ROOT:-${CODEX_PLUGIN_ROOT:-${PLUGIN_ROOT:-$default_root}}}"
while [ "${#plugin_root}" -gt 1 ] && [ "${plugin_root%"/"}" != "$plugin_root" ]; do
    plugin_root="${plugin_root%/}"
done

if [ -f "$default_root/tools/lib/owo-home.sh" ]; then
    # shellcheck disable=SC1091
    . "$default_root/tools/lib/owo-home.sh" || OWO_HOME="${OWO_HOME:-}"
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

MAX_STDIN_BYTES = 1_048_576

WRITE_TOOLS = {
    "Write",
    "Edit",
    "MultiEdit",
    "NotebookEdit",
    "write_file",
    "write_to_file",
    "edit_file",
    "replace_file_content",
    "multi_replace_file_content",
    "apply_patch",
}

SHELL_TOOLS = {"Bash", "run_command"}

ENV_ALLOWLIST = {".env.example", ".env.sample", ".env.template"}

UNCONDITIONAL_SECRET_EXT_PATTERNS = ("*.pem", "*.p12", "*.p8")

TILDE_SENSITIVE_DIR_RE = re.compile(
    r"^~[^/]*/(\.ssh|\.aws|\.gnupg)(?:/|$)",
    re.IGNORECASE,
)

APPLY_PATCH_LINE_RE = re.compile(
    r"^\*\*\*\s+(?:(?:Update|Add|Delete|Move to)\s+File|Move to):\s*(.+?)\s*$",
    re.MULTILINE,
)

RULE_036_HINT = "RULE-036 — use a scoped script; see tools/secret-access/README.md"


class GuardError(Exception):
    pass


def rule_036_reason(detail):
    return f"{detail} ({RULE_036_HINT})"


def emit_allow(mode):
    # Antigravity PreToolUse treats "{}" (missing decision) as deny; empty stdout
    # (exit 0) is neutral pass-through that preserves the Antigravity permission model.
    if mode != "agy":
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
    except (OSError, ValueError) as exc:
        raise GuardError(
            f"secret-guard: failed to resolve path {norm!r} ({exc}) (fail-closed)"
        ) from exc
    if real not in variants:
        variants.append(real)
    return variants


def is_under_any(candidate, dirs):
    cand_lower = candidate.lower()
    for directory in dirs:
        d = directory.rstrip("/").lower()
        if not d:
            continue
        if cand_lower == d or cand_lower.startswith(d + "/"):
            return True
    return False


def expand_vars(raw_text, home_dir, owo_home):
    text = raw_text
    if owo_home:
        text = text.replace("${OWO_HOME}", owo_home).replace("$OWO_HOME", owo_home)
    if home_dir:
        text = text.replace("${HOME}", home_dir).replace("$HOME", home_dir)
    if text.startswith("~"):
        text = os.path.expanduser(text)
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
    except (OSError, ValueError) as exc:
        raise GuardError(
            f"secret-guard: failed to resolve path {logical!r} ({exc}) (fail-closed)"
        ) from exc
    if real not in candidates:
        candidates.append(real)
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
                expanded = expand_vars(line, home_dir, owo_home)
                pat_lower = expanded.lower()
                abs_prefix_dirs = None
                if pat_lower.endswith("/**"):
                    prefix_raw = expanded[:-3]
                    if os.path.isabs(prefix_raw):
                        abs_prefix_dirs = [d.lower() for d in dir_variants(prefix_raw)]
                elif os.path.isabs(expanded) and not any(ch in expanded for ch in "*?["):
                    abs_prefix_dirs = [d.lower() for d in dir_variants(expanded)]
                patterns.append((expanded, pat_lower, abs_prefix_dirs))
    except (OSError, UnicodeDecodeError) as exc:
        return [], rule_036_reason(
            f"secret-guard: unable to read {deny_file} ({exc}); failing closed"
        )
    return patterns, None


def matches_extra_pattern(candidate, pattern_entry):
    pattern, pat_lower, abs_prefix_dirs = pattern_entry
    cand_lower = candidate.lower()
    base_lower = os.path.basename(cand_lower)

    if "/" not in pat_lower:
        return fnmatch.fnmatchcase(base_lower, pat_lower) or fnmatch.fnmatchcase(
            cand_lower, pat_lower
        )

    if pat_lower.endswith("/**"):
        prefix_lower = pat_lower[:-3]
        if abs_prefix_dirs is not None:
            if is_under_any(cand_lower, abs_prefix_dirs):
                return True
        else:
            if prefix_lower.startswith("**/"):
                segment = prefix_lower[3:]
            else:
                segment = prefix_lower
                while segment.startswith("./"):
                    segment = segment[2:]
            segment = segment.strip("/")
            if segment and (f"/{segment}/" in cand_lower or cand_lower.endswith(f"/{segment}")):
                return True

    if fnmatch.fnmatchcase(cand_lower, pat_lower):
        return True
    if pat_lower.startswith("**/"):
        tail = pat_lower[3:]
        if fnmatch.fnmatchcase(cand_lower, "*/" + tail) or fnmatch.fnmatchcase(base_lower, tail):
            return True
    if abs_prefix_dirs is not None and not pat_lower.endswith("/**"):
        if is_under_any(cand_lower, abs_prefix_dirs):
            return True
    return False


def build_guard_context(home_dir, owo_home, root_dir, extra_patterns):
    sensitive_home_dirs = []
    if home_dir:
        for rel in (".ssh", ".aws", ".gnupg"):
            for variant in dir_variants(os.path.join(home_dir, rel)):
                sensitive_home_dirs.append(variant.lower())

    creds_dirs = (
        [v.lower() for v in dir_variants(os.path.join(owo_home, "credentials"))]
        if owo_home
        else []
    )
    allowed_cred_files = set()
    if owo_home:
        for rel in ("credentials/README.md", "credentials/boxes/connection-guide.md"):
            for variant in dir_variants(os.path.join(owo_home, rel)):
                allowed_cred_files.add(variant.lower())

    repo_dirs = (
        [v.lower() for v in dir_variants(os.path.join(owo_home, "repos"))]
        if owo_home
        else []
    )
    plugin_dirs = [v.lower() for v in dir_variants(root_dir)] if root_dir else []

    return {
        "home_dir": home_dir,
        "owo_home": owo_home,
        "sensitive_home_dirs": sensitive_home_dirs,
        "creds_dirs": creds_dirs,
        "allowed_cred_files": allowed_cred_files,
        "repo_dirs": repo_dirs,
        "plugin_dirs": plugin_dirs,
        "extra_patterns": extra_patterns,
    }


def is_env_secret_base(base_lower):
    if base_lower in ENV_ALLOWLIST:
        return False
    if base_lower == ".env":
        return True
    return base_lower.startswith(".env") and len(base_lower) > 4 and base_lower[4] in (".", "*", "?", "[")


def check_secret_path(raw_path, cwd, ctx, is_shell=False):
    if not raw_path or not isinstance(raw_path, str):
        return None

    if TILDE_SENSITIVE_DIR_RE.match(raw_path):
        return rule_036_reason(f"Blocked access to protected credential path {raw_path!r}")

    if is_shell:
        stripped_rel = raw_path
        while stripped_rel.startswith("./"):
            stripped_rel = stripped_rel[2:]
        if stripped_rel.lower().startswith((".ssh/", ".aws/", ".gnupg/")):
            return rule_036_reason(f"Blocked access to protected credential path {raw_path!r}")

    candidates = path_candidates(raw_path, cwd, ctx["home_dir"], ctx["owo_home"])
    exists_on_disk = any(os.path.lexists(c) for c in candidates) if is_shell else False
    has_whitespace = any(ch.isspace() for ch in raw_path)

    for candidate in candidates:
        cand_lower = candidate.lower()
        if is_under_any(cand_lower, ctx["sensitive_home_dirs"]):
            return rule_036_reason(f"Blocked access to protected credential path {raw_path!r}")

        base_lower = os.path.basename(cand_lower)
        if is_env_secret_base(base_lower):
            return rule_036_reason(f"Blocked access to environment secret {raw_path!r}")

        if any(fnmatch.fnmatchcase(base_lower, pat) for pat in UNCONDITIONAL_SECRET_EXT_PATTERNS):
            return rule_036_reason(f"Blocked access to key/certificate file {raw_path!r}")

        if fnmatch.fnmatchcase(base_lower, "*.key"):
            if not is_shell:
                return rule_036_reason(f"Blocked access to key/certificate file {raw_path!r}")
            if ("/" in raw_path and base_lower != ".key") or exists_on_disk:
                return rule_036_reason(f"Blocked access to key/certificate file {raw_path!r}")

        if "id_rsa" in base_lower or "id_ed25519" in base_lower:
            if not is_shell or not has_whitespace or exists_on_disk:
                return rule_036_reason(f"Blocked access to SSH key file {raw_path!r}")

        if base_lower == "credentials.json" or fnmatch.fnmatchcase(
            base_lower, "service-account*.json"
        ):
            return rule_036_reason(f"Blocked access to credential JSON {raw_path!r}")

        if is_under_any(cand_lower, ctx["creds_dirs"]) and cand_lower not in ctx["allowed_cred_files"]:
            return rule_036_reason(f"Blocked access to $OWO_HOME/credentials secret {raw_path!r}")

        for pat_entry in ctx["extra_patterns"]:
            if matches_extra_pattern(cand_lower, pat_entry):
                return rule_036_reason(
                    f"Blocked access matching local secret-deny rule {pat_entry[0]!r}"
                )

    return None


def check_readonly_write(raw_path, cwd, ctx):
    if not raw_path or not isinstance(raw_path, str):
        return None
    candidates = path_candidates(raw_path, cwd, ctx["home_dir"], ctx["owo_home"])
    for candidate in candidates:
        cand_lower = candidate.lower()
        if is_under_any(cand_lower, ctx["repo_dirs"]):
            return f"Blocked write to read-only reference repo {raw_path!r} (RULE-039)"
        if is_under_any(cand_lower, ctx["plugin_dirs"]):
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


def extract_apply_patch_paths(tool_args):
    found = []
    for key in ("input", "patch", "raw_input", "diff", "content"):
        if key not in tool_args:
            continue
        val = tool_args[key]
        if not isinstance(val, str):
            raise GuardError(
                f"secret-guard: apply_patch field {key!r} must be a string (fail-closed)"
            )
        for match in APPLY_PATCH_LINE_RE.finditer(val):
            target = match.group(1).strip()
            if target:
                found.append(target)
    return found


def extract_path_args(tool_name, tool_args, cwd):
    if tool_name == "apply_patch":
        found = extract_apply_patch_paths(tool_args)
        for key in ("file_path", "path", "Path", "AbsolutePath", "TargetFile"):
            val = tool_args.get(key)
            if isinstance(val, str) and val.strip():
                found.append(val.strip())
        return found

    if tool_name in ("Grep", "grep_search"):
        path_keys = ("path", "Path", "SearchPath")
        extra_keys = ("glob",)
    elif tool_name in ("Glob", "find_by_name"):
        path_keys = ("path", "Path", "SearchDirectory")
        extra_keys = ("pattern", "Pattern")
    else:
        path_keys = (
            "file_path",
            "notebook_path",
            "path",
            "Path",
            "AbsolutePath",
            "TargetFile",
        )
        extra_keys = ()

    found = []
    has_explicit_search_dir = False
    for key in path_keys:
        val = tool_args.get(key)
        if isinstance(val, str) and val.strip():
            found.append(val.strip())
            has_explicit_search_dir = True
    for key in extra_keys:
        val = tool_args.get(key)
        if isinstance(val, str) and val.strip():
            found.append(val.strip())

    if tool_name in ("Grep", "grep_search", "Glob", "find_by_name"):
        if not has_explicit_search_dir and cwd:
            found.append(cwd)
        includes = tool_args.get("Includes")
        if isinstance(includes, list):
            for item in includes:
                if isinstance(item, str) and item.strip():
                    found.append(item.strip())
    return found


active_mode = [explicit_mode if explicit_mode else "claude"]


def main():
    fallback_mode = active_mode[0]
    raw_bytes = sys.stdin.buffer.read(MAX_STDIN_BYTES + 1)
    if len(raw_bytes) > MAX_STDIN_BYTES:
        emit_deny(
            fallback_mode,
            f"secret-guard: hook payload exceeds {MAX_STDIN_BYTES} bytes (fail-closed)",
        )
    try:
        raw_stdin = raw_bytes.decode("utf-8")
    except UnicodeDecodeError as exc:
        emit_deny(
            fallback_mode,
            f"secret-guard: non-UTF-8 hook payload ({exc}) (fail-closed)",
        )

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
    active_mode[0] = mode

    home_dir = os.environ.get("HOME", "").rstrip("/")
    owo_home = env_owo_home.rstrip("/") or ("/" if env_owo_home == "/" else "")
    cwd = payload.get("cwd")
    if not isinstance(cwd, str) or not cwd:
        cwd = os.getcwd()

    extra_patterns, extra_err = load_extra_patterns(owo_home, home_dir)
    if extra_err:
        emit_deny(mode, extra_err)

    ctx = build_guard_context(home_dir, owo_home, plugin_root, extra_patterns)

    if mode == "agy":
        tool_call = payload.get("toolCall")
        if not isinstance(tool_call, dict):
            emit_deny(mode, "secret-guard: missing or invalid toolCall object (fail-closed)")
        tool_name = tool_call.get("name", "")
        tool_args = tool_call.get("args", {})
    else:
        tool_name = payload.get("tool_name", "")
        tool_args = payload.get("tool_input", {})

    if tool_name == "apply_patch" and isinstance(tool_args, str):
        tool_args = {"input": tool_args}

    if not isinstance(tool_name, str) or not isinstance(tool_args, dict):
        emit_deny(mode, "secret-guard: invalid tool name or arguments object (fail-closed)")

    if tool_name in SHELL_TOOLS:
        cmd_cwd = tool_args.get("Cwd")
        effective_cwd = cmd_cwd if isinstance(cmd_cwd, str) and cmd_cwd else cwd
        command_text = tool_args.get("command") or tool_args.get("CommandLine") or ""
        if not isinstance(command_text, str):
            emit_deny(mode, "secret-guard: shell command must be a string (fail-closed)")
        for token in extract_shell_tokens(command_text):
            if token.startswith("-"):
                if len(token) > 2 and token[1].isalpha():
                    suffix = token[2:]
                    suffix_lower = suffix.lower()
                    if (
                        any(ch in suffix for ch in ("/", ".", "~", "$"))
                        or "id_rsa" in suffix_lower
                        or "id_ed25519" in suffix_lower
                    ):
                        reason = check_secret_path(suffix, effective_cwd, ctx, is_shell=True)
                        if reason:
                            emit_deny(mode, reason)
                continue
            reason = check_secret_path(token, effective_cwd, ctx, is_shell=True)
            if reason:
                emit_deny(mode, reason)
        emit_allow(mode)

    for candidate_path in extract_path_args(tool_name, tool_args, cwd):
        reason = check_secret_path(candidate_path, cwd, ctx, is_shell=False)
        if reason:
            emit_deny(mode, reason)
        if tool_name in WRITE_TOOLS:
            write_reason = check_readonly_write(candidate_path, cwd, ctx)
            if write_reason:
                emit_deny(mode, write_reason)

    emit_allow(mode)


try:
    main()
except GuardError as exc:
    emit_deny(active_mode[0], str(exc))
except Exception as exc:
    emit_deny(active_mode[0], f"secret-guard: unexpected error ({exc}) (fail-closed)")
' "$explicit_mode" "$plugin_root" "${OWO_HOME:-}"

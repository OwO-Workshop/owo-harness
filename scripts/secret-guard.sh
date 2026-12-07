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


def readonly_target_kind(raw_path, cwd, ctx):
    if not raw_path or not isinstance(raw_path, str):
        return None
    candidates = path_candidates(raw_path, cwd, ctx["home_dir"], ctx["owo_home"])
    for candidate in candidates:
        cand_lower = candidate.lower()
        if is_under_any(cand_lower, ctx["repo_dirs"]):
            return "repo"
        if is_under_any(cand_lower, ctx["plugin_dirs"]):
            return "plugin"
    return None


def check_readonly_write(raw_path, cwd, ctx):
    kind = readonly_target_kind(raw_path, cwd, ctx)
    if kind == "repo":
        return (
            f"Blocked write to read-only reference repo {raw_path!r} "
            f"(RULE-039 — read-only inspection is allowed, or update with: "
            f"git -C \"$OWO_HOME/repos/<repo>\" pull -q --ff-only)"
        )
    if kind == "plugin":
        return (
            f"Blocked write to immutable plugin root {raw_path!r} "
            f"(RULE-039 — read-only inspection is allowed; "
            f"edit the source checkout and run owo-sync instead)"
        )
    return None


ENV_ASSIGN_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$")
CMD_SUB_RE = re.compile(r"\$\(([^()]+)\)|`([^`]+)`")
CHMOD_SYM_FLAG_RE = re.compile(r"^-[rwxXstugo]+$")
SHELL_KEYWORDS = {"{", "}", "!", "if", "then", "elif", "else", "do", "exec", "builtin"}
COMMAND_WRAPPERS = {"env", "command", "nohup", "time", "nice", "timeout", "sudo"}
ALWAYS_MUTATE_COMMANDS = {
    "rm",
    "rmdir",
    "unlink",
    "shred",
    "mkdir",
    "touch",
    "truncate",
    "setfattr",
    "setfacl",
    "mkfifo",
    "mknod",
    "mv",
    "tee",
    "sponge",
    "ed",
    "ex",
    "vi",
    "vim",
    "nvim",
    "nano",
    "emacs",
}
MODE_FIRST_MUTATE_COMMANDS = {"chmod", "chown", "chgrp", "chflags"}
DEST_ONLY_MUTATE_COMMANDS = {"cp", "ln", "install", "rsync"}
SHELL_INTERPRETERS = {"sh", "bash", "zsh", "dash", "ksh"}
GIT_GLOBAL_VALUE_FLAGS = {
    "-c",
    "--config-env",
    "--namespace",
    "--super-prefix",
    "--exec-path",
}
GIT_READONLY_SUBCOMMANDS = {
    "status",
    "log",
    "diff",
    "show",
    "rev-parse",
    "rev-list",
    "ls-files",
    "ls-tree",
    "ls-remote",
    "describe",
    "blame",
    "shortlog",
    "grep",
    "cat-file",
    "merge-base",
    "name-rev",
    "for-each-ref",
    "show-ref",
    "check-ignore",
    "diff-index",
    "diff-files",
    "diff-tree",
    "verify-commit",
    "verify-tag",
    "count-objects",
    "fsck",
    "help",
    "version",
}
GIT_PULL_FORBIDDEN_FLAGS = {
    "--ff",
    "--no-ff",
    "--no-ff-only",
    "--rebase",
    "--squash",
    "--edit",
    "--allow-unrelated-histories",
}
MULTI_CHAR_OPS = ("&>>", "<<<", "&&", "||", ">>", ">|", "&>", ">&", "<&", "<<", "<>")
SINGLE_CHAR_OPS = set(";|&()\n<>`")
OUTPUT_REDIRECT_OPS = {">", ">>", ">|", "&>", "&>>", "<>"}


def tokenize_shell(command_text):
    # Minimal POSIX-aware lexer that preserves quote vs operator distinction,
    # keeps unquoted $VAR/${VAR} intact, handles word-boundary # comments, and
    # emits consecutive operators separately (e.g. ";\n", "&&(").
    tokens = []
    n = len(command_text)
    i = 0
    while i < n:
        ch = command_text[i]
        if ch in " \t\r":
            i += 1
            continue
        if ch == "#":
            while i < n and command_text[i] != "\n":
                i += 1
            continue
        matched_op = None
        for op in MULTI_CHAR_OPS:
            if command_text.startswith(op, i):
                matched_op = op
                break
        if matched_op is not None:
            tokens.append(("op", matched_op, False))
            i += len(matched_op)
            continue
        if ch in SINGLE_CHAR_OPS:
            tokens.append(("op", ch, False))
            i += 1
            continue

        buf = []
        expandable = False
        while i < n:
            c = command_text[i]
            if c in " \t\r" or c in SINGLE_CHAR_OPS:
                break
            if c == "\\":
                expandable = True
                if i + 1 < n:
                    buf.append(command_text[i + 1])
                    i += 2
                else:
                    raise ValueError("trailing backslash")
                continue
            if c == chr(39):
                i += 1
                start = i
                end = command_text.find(chr(39), i)
                if end == -1:
                    raise ValueError("unclosed single quote")
                buf.append(command_text[start:end])
                i = end + 1
                continue
            if c == "\"":
                expandable = True
                i += 1
                while i < n and command_text[i] != "\"":
                    if command_text[i] == "\\" and i + 1 < n and command_text[i + 1] in ("\"", "\\", "$", "`", "\n"):
                        buf.append(command_text[i + 1])
                        i += 2
                    else:
                        buf.append(command_text[i])
                        i += 1
                if i >= n:
                    raise ValueError("unclosed double quote")
                i += 1
                continue
            expandable = True
            buf.append(c)
            i += 1
        tokens.append(("word", "".join(buf), expandable))
    return tokens


def resolve_dir_path(base_cwd, target, home_dir, owo_home):
    if not target:
        return base_cwd
    expanded = expand_vars(target, home_dir, owo_home)
    if os.path.isabs(expanded):
        return os.path.normpath(expanded)
    return os.path.normpath(os.path.join(base_cwd, expanded))


def is_short_flag_with(tok, letter):
    return tok.startswith("-") and not tok.startswith("--") and len(tok) > 1 and letter in tok[1:]


def extract_non_flag_args(args, value_flags=()):
    positional = []
    after_double_dash = False
    i = 0
    while i < len(args):
        tok = args[i]
        if after_double_dash:
            positional.append(tok)
            i += 1
            continue
        if tok == "--":
            after_double_dash = True
            i += 1
            continue
        if tok in value_flags:
            i += 2
            continue
        if tok.startswith("-") and tok != "-":
            i += 1
            continue
        positional.append(tok)
        i += 1
    return positional


def unwrap_command(tokens, seg_cwd, ctx):
    idx = 0
    eff_cwd = seg_cwd
    env_vars = {}
    while idx < len(tokens):
        tok = tokens[idx]
        if tok in SHELL_KEYWORDS:
            idx += 1
            continue
        m = ENV_ASSIGN_RE.match(tok)
        if m:
            env_vars[m.group(1)] = m.group(2)
            idx += 1
            continue
        base = os.path.basename(tok)
        if base in COMMAND_WRAPPERS:
            idx += 1
            while idx < len(tokens):
                arg = tokens[idx]
                if arg == "--":
                    idx += 1
                    break
                if base == "env":
                    em = ENV_ASSIGN_RE.match(arg)
                    if em:
                        env_vars[em.group(1)] = em.group(2)
                        idx += 1
                        continue
                    if arg in ("-C", "--chdir") and idx + 1 < len(tokens):
                        eff_cwd = resolve_dir_path(eff_cwd, tokens[idx + 1], ctx["home_dir"], ctx["owo_home"])
                        idx += 2
                        continue
                    if arg.startswith("--chdir="):
                        eff_cwd = resolve_dir_path(eff_cwd, arg.split("=", 1)[1], ctx["home_dir"], ctx["owo_home"])
                        idx += 1
                        continue
                if arg.startswith("-"):
                    idx += 1
                    if base in ("env", "nice", "sudo", "timeout") and arg in ("-u", "-n", "-k", "-s"):
                        idx += 1
                    continue
                if base == "timeout" and re.fullmatch(r"[0-9]+(?:\.[0-9]+)?[smhd]?", arg):
                    idx += 1
                    continue
                break
            continue
        break
    return tokens[idx:], eff_cwd, env_vars


def is_git_readonly_invocation(subcmd, sub_args):
    if subcmd in GIT_READONLY_SUBCOMMANDS:
        return True
    if subcmd == "branch":
        mutating = {
            "-d",
            "-D",
            "-m",
            "-M",
            "-c",
            "-C",
            "-f",
            "-l",
            "--create-reflog",
            "--force",
            "--delete",
            "--move",
            "--copy",
            "--edit-description",
            "--set-upstream-to",
            "--unset-upstream",
        }
        if any(a in mutating or a.startswith("--set-upstream-to=") for a in sub_args):
            return False
        pos = extract_non_flag_args(
            sub_args,
            value_flags=("--contains", "--no-contains", "--merged", "--no-merged", "--points-at", "--sort", "--format"),
        )
        return len(pos) == 0 or "--list" in sub_args
    if subcmd == "tag":
        if any(
            a in ("-d", "--delete", "-a", "-s", "-u", "-f", "--force", "-m")
            or a.startswith(("-m", "--message="))
            for a in sub_args
        ):
            return False
        pos = extract_non_flag_args(
            sub_args,
            value_flags=("--contains", "--no-contains", "--merged", "--no-merged", "--points-at", "--sort", "--format"),
        )
        return len(pos) == 0 or "-l" in sub_args or "--list" in sub_args or "-v" in sub_args or "--verify" in sub_args
    if subcmd == "remote":
        pos = extract_non_flag_args(sub_args)
        return len(pos) == 0 or pos[0] in ("show", "get-url")
    if subcmd == "config":
        readonly_flags = {"--get", "--get-all", "--get-regexp", "--get-urlmatch", "--list", "-l", "--show-origin", "--show-scope"}
        mutating_flags = {"--add", "--replace-all", "--unset", "--unset-all", "--rename-section", "--remove-section", "--edit", "-e"}
        if any(a in mutating_flags for a in sub_args):
            return False
        return any(a in readonly_flags for a in sub_args)
    if subcmd == "stash":
        pos = extract_non_flag_args(sub_args)
        return len(pos) > 0 and pos[0] in ("list", "show")
    if subcmd == "worktree":
        pos = extract_non_flag_args(sub_args)
        return len(pos) > 0 and pos[0] == "list"
    if subcmd == "submodule":
        pos = extract_non_flag_args(sub_args)
        return len(pos) == 0 or pos[0] == "status"
    if subcmd == "symbolic-ref":
        if any(a in ("-d", "--delete") for a in sub_args):
            return False
        pos = extract_non_flag_args(sub_args)
        return len(pos) <= 1
    return False


def is_allowed_repo_git_pull(sub_args):
    if "--ff-only" not in sub_args:
        return False
    for arg in sub_args:
        if (
            arg in GIT_PULL_FORBIDDEN_FLAGS
            or arg.startswith("--rebase=")
            or is_short_flag_with(arg, "r")
            or is_short_flag_with(arg, "e")
        ):
            return False
    return True


def check_git_segment(args, seg_cwd, env_vars, ctx):
    git_cwd = seg_cwd
    extra_targets = []
    for env_key in ("GIT_DIR", "GIT_WORK_TREE"):
        if env_vars.get(env_key):
            extra_targets.append((env_vars[env_key], seg_cwd))

    i = 0
    while i < len(args):
        tok = args[i]
        if tok == "-C" and i + 1 < len(args):
            git_cwd = resolve_dir_path(git_cwd, args[i + 1], ctx["home_dir"], ctx["owo_home"])
            i += 2
            continue
        if tok.startswith("-C") and len(tok) > 2:
            git_cwd = resolve_dir_path(git_cwd, tok[2:], ctx["home_dir"], ctx["owo_home"])
            i += 1
            continue
        if tok in ("--git-dir", "--work-tree") and i + 1 < len(args):
            extra_targets.append((args[i + 1], git_cwd))
            i += 2
            continue
        if tok.startswith("--git-dir="):
            extra_targets.append((tok.split("=", 1)[1], git_cwd))
            i += 1
            continue
        if tok.startswith("--work-tree="):
            extra_targets.append((tok.split("=", 1)[1], git_cwd))
            i += 1
            continue
        if tok in GIT_GLOBAL_VALUE_FLAGS and i + 1 < len(args):
            i += 2
            continue
        if tok.startswith("-"):
            i += 1
            continue
        break

    if i >= len(args):
        return None

    subcmd = args[i]
    sub_args = args[i + 1 :]

    # Check --output=<file> / --output <file> even on read-only git subcommands (diff/log/show).
    for idx, arg in enumerate(sub_args):
        if arg == "--output" and idx + 1 < len(sub_args):
            reason = check_readonly_write(sub_args[idx + 1], git_cwd, ctx)
            if reason:
                return reason
        elif arg.startswith("--output="):
            reason = check_readonly_write(arg.split("=", 1)[1], git_cwd, ctx)
            if reason:
                return reason

    if subcmd == "clone":
        pos = extract_non_flag_args(sub_args, value_flags=("-b", "--branch", "-o", "--origin", "--depth", "-c", "--config", "--reference", "--separate-git-dir"))
        dest = pos[1] if len(pos) >= 2 else git_cwd
        return check_readonly_write(dest, git_cwd, ctx)

    if subcmd == "init":
        pos = extract_non_flag_args(sub_args, value_flags=("-b", "--initial-branch", "--separate-git-dir", "--template"))
        dest = pos[0] if pos else git_cwd
        return check_readonly_write(dest, git_cwd, ctx)

    if subcmd == "worktree":
        pos = extract_non_flag_args(sub_args, value_flags=("-b", "-B", "--orphan", "--reason"))
        if len(pos) >= 2 and pos[0] == "add":
            reason = check_readonly_write(pos[1], git_cwd, ctx)
            if reason:
                return reason

    targets = [(git_cwd, seg_cwd)] + extra_targets
    for target, base_cwd in targets:
        kind = readonly_target_kind(target, base_cwd, ctx)
        if kind is None:
            continue
        if is_git_readonly_invocation(subcmd, sub_args):
            continue
        if kind == "repo" and subcmd == "pull" and is_allowed_repo_git_pull(sub_args):
            continue
        return check_readonly_write(target, base_cwd, ctx)
    return None


def extract_target_dir_flags(args):
    targets = []
    i = 0
    while i < len(args):
        tok = args[i]
        if tok in ("-t", "--target-directory") and i + 1 < len(args):
            targets.append(args[i + 1])
            i += 2
            continue
        if tok.startswith("--target-directory="):
            targets.append(tok.split("=", 1)[1])
            i += 1
            continue
        i += 1
    return targets


def check_dest_only_command(cmd, args, seg_cwd, ctx):
    targets = extract_target_dir_flags(args)
    if targets:
        for t in targets:
            reason = check_readonly_write(t, seg_cwd, ctx)
            if reason:
                return reason
        return None

    value_flags = ("-S", "--suffix")
    if cmd == "install":
        value_flags = value_flags + ("-m", "-o", "-g")
    pos = extract_non_flag_args(args, value_flags=value_flags)
    if cmd == "install" and any(a in ("-d", "--directory") for a in args):
        candidates = pos
    elif cmd == "rsync" and "--remove-source-files" in args:
        candidates = pos
    elif len(pos) >= 2:
        candidates = [pos[-1]]
    elif cmd == "ln" and len(pos) == 1:
        candidates = [seg_cwd]
    else:
        candidates = []

    for target in candidates:
        reason = check_readonly_write(target, seg_cwd, ctx)
        if reason:
            return reason
    return None


def check_command_segment(seg_tokens, seg_cwd, ctx, depth, pipe_inputs=()):
    if not seg_tokens:
        return None

    # Check output redirections (using explicit op vs word distinction) and collect command argv.
    cmd_words = []
    i = 0
    while i < len(seg_tokens):
        kind, val, expandable = seg_tokens[i]
        if kind == "op":
            if val == "<&":
                i += 2
                continue
            if val == ">&":
                if i + 1 < len(seg_tokens) and seg_tokens[i + 1][0] == "word":
                    target = seg_tokens[i + 1][1]
                    if target != "-" and not target.isdigit():
                        reason = check_readonly_write(target, seg_cwd, ctx)
                        if reason:
                            return reason
                    i += 2
                    continue
                i += 1
                continue
            if val in OUTPUT_REDIRECT_OPS:
                if i + 1 < len(seg_tokens) and seg_tokens[i + 1][0] == "word":
                    target = seg_tokens[i + 1][1]
                    if not target.startswith("&"):
                        reason = check_readonly_write(target, seg_cwd, ctx)
                        if reason:
                            return reason
                    i += 2
                    continue
                i += 1
                continue
            if val in ("<", "<<", "<<<"):
                i += 2
                continue
            i += 1
            continue

        # Drop bare fd digit immediately preceding a redirection operator (e.g. "2" before ">" or ">&").
        if (
            val.isdigit()
            and i + 1 < len(seg_tokens)
            and seg_tokens[i + 1][0] == "op"
            and (seg_tokens[i + 1][1] in OUTPUT_REDIRECT_OPS or seg_tokens[i + 1][1] in (">&", "<&", "<"))
        ):
            i += 1
            continue

        cmd_words.append(val)
        i += 1

    # Recursively inspect command substitutions in unquoted/double-quoted tokens (skip single-quoted literals).
    if depth < 5:
        for kind, val, expandable in seg_tokens:
            if kind == "word" and expandable:
                for match in CMD_SUB_RE.finditer(val):
                    inner = match.group(1) if match.group(1) is not None else match.group(2)
                    if inner:
                        reason = check_shell_readonly_writes(inner, seg_cwd, ctx, depth + 1)
                        if reason:
                            return reason

    cmd_words, eff_cwd, env_vars = unwrap_command(cmd_words, seg_cwd, ctx)
    if not cmd_words:
        return None

    cmd = os.path.basename(cmd_words[0])
    args = cmd_words[1:]

    if cmd == "xargs" and depth < 5:
        inner_args = []
        j = 0
        while j < len(args):
            a = args[j]
            if a in ("-I", "-J", "-L", "-n", "-P", "-d", "-E", "-s", "-a") and j + 1 < len(args):
                j += 2
                continue
            if a.startswith("-"):
                j += 1
                continue
            inner_args = args[j:]
            break
        if inner_args:
            synthesized = [("word", tok, True) for tok in (inner_args + list(pipe_inputs))]
            return check_command_segment(synthesized, eff_cwd, ctx, depth + 1)
        return None

    if cmd in SHELL_INTERPRETERS and depth < 5:
        for idx, arg in enumerate(args):
            if is_short_flag_with(arg, "c") and idx + 1 < len(args):
                reason = check_shell_readonly_writes(args[idx + 1], eff_cwd, ctx, depth + 1)
                if reason:
                    return reason
        return None

    if cmd == "eval" and args and depth < 5:
        return check_shell_readonly_writes(" ".join(args), eff_cwd, ctx, depth + 1)

    if cmd == "git":
        return check_git_segment(args, eff_cwd, env_vars, ctx)

    if cmd in ALWAYS_MUTATE_COMMANDS:
        if cmd == "mv":
            for t in extract_target_dir_flags(args):
                reason = check_readonly_write(t, eff_cwd, ctx)
                if reason:
                    return reason
        for target in extract_non_flag_args(args, value_flags=("-t", "--target-directory") if cmd == "mv" else ()):
            reason = check_readonly_write(target, eff_cwd, ctx)
            if reason:
                return reason
        return None

    if cmd in MODE_FIRST_MUTATE_COMMANDS:
        has_mode_flag = any(
            a == "--reference" or a.startswith("--reference=") or CHMOD_SYM_FLAG_RE.match(a)
            for a in args
        )
        pos = extract_non_flag_args(args, value_flags=("--reference",))
        targets = pos if (has_mode_flag or len(pos) == 1) else pos[1:]
        for target in targets:
            reason = check_readonly_write(target, eff_cwd, ctx)
            if reason:
                return reason
        return None

    if cmd in DEST_ONLY_MUTATE_COMMANDS:
        return check_dest_only_command(cmd, args, eff_cwd, ctx)

    if cmd == "dd":
        for arg in args:
            if arg.startswith("of="):
                reason = check_readonly_write(arg[3:], eff_cwd, ctx)
                if reason:
                    return reason
        return None

    if cmd == "sed":
        in_place = any(
            a == "--in-place" or a.startswith("--in-place=") or is_short_flag_with(a, "i")
            for a in args
        )
        if in_place:
            for target in extract_non_flag_args(args, value_flags=("-e", "-f")):
                if target:
                    reason = check_readonly_write(target, eff_cwd, ctx)
                    if reason:
                        return reason
        return None

    if cmd == "find":
        roots = []
        j = 0
        while j < len(args) and args[j] in ("-H", "-L", "-P"):
            j += 1
        while j < len(args):
            a = args[j]
            if a.startswith("-") or a in ("(", "!", ","):
                break
            roots.append(a)
            j += 1
        if not roots:
            roots = [eff_cwd]
        if "-delete" in args:
            for root in roots:
                reason = check_readonly_write(root, eff_cwd, ctx)
                if reason:
                    return reason
        for idx, a in enumerate(args):
            if a in ("-fprint", "-fprintf", "-fls") and idx + 1 < len(args):
                reason = check_readonly_write(args[idx + 1], eff_cwd, ctx)
                if reason:
                    return reason
            if a in ("-exec", "-execdir", "-ok", "-okdir") and depth < 5:
                inner_template = []
                k = idx + 1
                while k < len(args) and args[k] not in (";", "+"):
                    inner_template.append(args[k])
                    k += 1
                for root in roots:
                    inner = [("word", root if tok == "{}" else tok, True) for tok in inner_template]
                    reason = check_command_segment(inner, eff_cwd, ctx, depth + 1)
                    if reason:
                        return reason
        return None

    return None


def check_shell_readonly_writes(command_text, cwd, ctx, depth=0):
    if not command_text:
        return None
    if not ctx["repo_dirs"] and not ctx["plugin_dirs"]:
        return None

    try:
        tokens = tokenize_shell(command_text)
    except ValueError:
        # Fail-closed when malformed shell quoting references a read-only dir or runs inside one.
        for tok in extract_shell_tokens(command_text):
            reason = check_readonly_write(tok, cwd, ctx)
            if reason:
                return reason
        return check_readonly_write(cwd, cwd, ctx)

    seg_cwd = cwd
    cwd_stack = []
    current = []
    prev_pipe_words = ()

    def flush_segment(is_pipe=False):
        nonlocal seg_cwd, current, prev_pipe_words
        if not current:
            if not is_pipe:
                prev_pipe_words = ()
            return None
        seg = current
        current = []
        reason = check_command_segment(seg, seg_cwd, ctx, depth, pipe_inputs=prev_pipe_words)
        if reason:
            return reason
        raw_words = [val for kind, val, _ in seg if kind == "word"]
        unwrapped, eff_cwd, _ = unwrap_command(raw_words, seg_cwd, ctx)
        if unwrapped and os.path.basename(unwrapped[0]) == "cd":
            pos = extract_non_flag_args(unwrapped[1:])
            if not pos:
                if ctx["home_dir"]:
                    seg_cwd = ctx["home_dir"]
            elif pos[0] != "-":
                seg_cwd = resolve_dir_path(eff_cwd, pos[0], ctx["home_dir"], ctx["owo_home"])
        prev_pipe_words = tuple(raw_words[1:]) if is_pipe else ()
        return None

    for tok in tokens:
        kind, val, _ = tok
        if kind == "op":
            if val == "|":
                reason = flush_segment(is_pipe=True)
                if reason:
                    return reason
            elif val in (";", "&&", "||", "&", "\n", "`"):
                reason = flush_segment(is_pipe=False)
                if reason:
                    return reason
            elif val == "(":
                reason = flush_segment(is_pipe=False)
                if reason:
                    return reason
                cwd_stack.append(seg_cwd)
            elif val == ")":
                reason = flush_segment(is_pipe=False)
                if reason:
                    return reason
                if cwd_stack:
                    seg_cwd = cwd_stack.pop()
            else:
                current.append(tok)
        else:
            current.append(tok)

    return flush_segment(is_pipe=False)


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
        readonly_reason = check_shell_readonly_writes(command_text, effective_cwd, ctx)
        if readonly_reason:
            emit_deny(mode, readonly_reason)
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

#!/bin/bash
# PreToolUse guard enforcing RULE-033 (<handle>/<slug> branches), RULE-035 (no direct commit/push to main/master),
# and ticket-close.sh for runbook:* issues. Supports Claude Code ("claude") and Antigravity ("agy") payloads.
# Fails closed on malformed JSON or errors; exits 0 with zero stdout when allowed (zero-token hot path).
set -euo pipefail

explicit_mode=""
if [ "$#" -gt 1 ]; then
    echo "git-guard.sh: usage: git-guard.sh [claude|agy]" >&2
    exit 2
elif [ "$#" -eq 1 ]; then
    case "$1" in
        claude|agy)
            explicit_mode="$1"
            ;;
        *)
            echo "git-guard.sh: invalid mode '$1' (expected claude or agy)" >&2
            exit 2
            ;;
    esac
fi

script_dir="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
default_root="$(CDPATH='' cd -- "$script_dir/.." && pwd)"

if [ -f "$default_root/tools/lib/owo-home.sh" ]; then
    # shellcheck disable=SC1091
    . "$default_root/tools/lib/owo-home.sh" || OWO_HOME="${OWO_HOME:-}"
fi

exec python3 -c '
import json
import os
import re
import shlex
import subprocess
import sys

explicit_mode = sys.argv[1]
env_owo_home = sys.argv[2]

MAX_STDIN_BYTES = 1_048_576
SHELL_TOOLS = {"Bash", "run_command"}
PROTECTED_BRANCHES = {"main", "master"}
CMD_SEPARATORS = {";", "&&", "||", "|", "&", "\n", "(", ")"}
WRAPPER_CMDS = {"command", "exec", "builtin", "time", "nohup", "nice"}
GIT_GLOBAL_VALUE_FLAGS = {
    "-C",
    "-c",
    "--git-dir",
    "--work-tree",
    "--namespace",
    "--super-prefix",
    "--config-env",
    "--exec-path",
}
GIT_PUSH_VALUE_FLAGS = {"--repo", "--receive-pack", "--exec", "-o", "--push-option"}
GIT_BRANCH_READONLY_OR_SKIP_FLAGS = {
    "-l",
    "--list",
    "-a",
    "--all",
    "-r",
    "--remotes",
    "--show-current",
    "-d",
    "-D",
    "--delete",
    "-u",
    "--set-upstream-to",
    "--unset-upstream",
    "--edit-description",
    "--contains",
    "--no-contains",
    "--merged",
    "--no-merged",
    "--points-at",
}
GIT_BRANCH_VALUE_FLAGS = {
    "--format",
    "--sort",
    "--abbrev",
    "--color",
    "--column",
    "--contains",
    "--no-contains",
    "--merged",
    "--no-merged",
    "--points-at",
    "-u",
    "--set-upstream-to",
}
ISSUE_URL_RE = re.compile(r"^https?://[^/]+/([^/]+/[^/]+)/issues/(\d+)(?:[/?#].*)?$")
ENV_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
HANDLE_LINE_RE = re.compile(r"^(?:export\s+)?BRANCH_HANDLE\s*=\s*(.+)$")


class GuardError(Exception):
    pass


def emit_allow():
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


def load_branch_handle(owo_home):
    if not owo_home:
        return None
    env_file = os.path.join(owo_home, "machine.env")
    if not os.path.exists(env_file) and not os.path.islink(env_file):
        return None
    handle = None
    try:
        with open(env_file, "r", encoding="utf-8") as fh:
            for raw_line in fh:
                line = raw_line.strip()
                if not line or line.startswith("#"):
                    continue
                match = HANDLE_LINE_RE.match(line)
                if not match:
                    continue
                val = match.group(1).strip()
                if len(val) >= 2 and val[0] == val[-1] and val[0] in ("\"", "\x27"):
                    val = val[1:-1]
                else:
                    val = val.split("#", 1)[0].strip()
                handle = val if val else None
    except (OSError, UnicodeDecodeError) as exc:
        raise GuardError(
            f"git-guard: unable to read {env_file} ({exc}) (fail-closed)"
        ) from exc
    return handle


def is_valid_handle_branch(branch, handle):
    prefix = f"{handle}/"
    if not branch.startswith(prefix):
        return False
    slug = branch[len(prefix):]
    return bool(slug) and not slug.endswith("/") and not any(ch.isspace() for ch in slug)


def handle_hint(handle):
    return f"{handle}/<slug>" if handle else "<handle>/<slug>"


def split_shell_commands(command_text):
    segments = []
    current = []
    try:
        lexer = shlex.shlex(command_text, posix=True, punctuation_chars=";&|\n()")
        lexer.commenters = ""
        lexer.whitespace = " \t\r"
        lexer.whitespace_split = True
        for tok in lexer:
            if tok in CMD_SEPARATORS:
                if current:
                    segments.append(current)
                    current = []
            else:
                current.append(tok)
        if current:
            segments.append(current)
        return segments
    except ValueError:
        rough_parts = re.split(r"(?:&&|\|\||[|;\n()])", command_text)
        for part in rough_parts:
            part = part.strip()
            if not part:
                continue
            try:
                toks = shlex.split(part, posix=True)
            except ValueError:
                toks = part.split()
            if toks:
                segments.append(toks)
        return segments


def strip_command_wrappers(tokens):
    idx = 0
    n = len(tokens)
    while idx < n:
        tok = tokens[idx]
        if ENV_ASSIGN_RE.match(tok):
            idx += 1
            continue
        base = os.path.basename(tok)
        if base == "env":
            idx += 1
            while idx < n:
                t = tokens[idx]
                if t == "--":
                    idx += 1
                    break
                if t in ("-u", "--unset", "-C", "--chdir", "-S", "--split-string"):
                    idx += 2
                    continue
                if t.startswith("-") or ENV_ASSIGN_RE.match(t):
                    idx += 1
                    continue
                break
            continue
        if base in WRAPPER_CMDS:
            idx += 1
            while idx < n and tokens[idx].startswith("-"):
                if tokens[idx] == "--":
                    idx += 1
                    break
                idx += 1
            continue
        break
    return tokens[idx:]


def parse_git_invocation(args, cwd):
    git_cwd = cwd
    git_dir = None
    work_tree = None
    idx = 0
    n = len(args)
    while idx < n:
        tok = args[idx]
        if tok == "--":
            idx += 1
            break
        if not tok.startswith("-"):
            break
        if tok in GIT_GLOBAL_VALUE_FLAGS:
            val = args[idx + 1] if idx + 1 < n else ""
            if tok == "-C" and val:
                git_cwd = os.path.normpath(os.path.join(git_cwd, os.path.expanduser(val)))
            elif tok == "--git-dir" and val:
                git_dir = val
            elif tok == "--work-tree" and val:
                work_tree = val
            idx += 2
            continue
        if tok.startswith("-C") and len(tok) > 2:
            git_cwd = os.path.normpath(os.path.join(git_cwd, os.path.expanduser(tok[2:])))
            idx += 1
            continue
        if tok.startswith("--git-dir="):
            git_dir = tok.split("=", 1)[1]
            idx += 1
            continue
        if tok.startswith("--work-tree="):
            work_tree = tok.split("=", 1)[1]
            idx += 1
            continue
        idx += 1
    if idx >= n:
        return None, [], git_cwd, git_dir, work_tree
    return args[idx], args[idx + 1 :], git_cwd, git_dir, work_tree


def run_git_query(git_args, git_cwd, git_dir):
    cmd = ["git"]
    if git_cwd:
        cmd.extend(["-C", git_cwd])
    if git_dir:
        cmd.extend(["--git-dir", git_dir])
    cmd.extend(git_args)
    try:
        return subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None


def git_current_branch(git_cwd, git_dir):
    res = run_git_query(["symbolic-ref", "--quiet", "--short", "HEAD"], git_cwd, git_dir)
    if res is not None and res.returncode == 0:
        return res.stdout.strip()
    return None


def is_local_tag(ref_name, git_cwd, git_dir):
    res = run_git_query(["show-ref", "--verify", "--quiet", f"refs/tags/{ref_name}"], git_cwd, git_dir)
    return res is not None and res.returncode == 0


def check_git_commit(git_cwd, git_dir, handle):
    branch = git_current_branch(git_cwd, git_dir)
    if branch in PROTECTED_BRANCHES:
        hint = handle_hint(handle)
        return (
            f"Blocked git commit on \x27{branch}\x27 (RULE-035). "
            f"Create a feature branch first: git switch -c {hint}"
        )
    return None


def check_git_push(sub_args, git_cwd, git_dir, handle):
    hint = handle_hint(handle)
    is_delete = False
    positionals = []
    idx = 0
    n = len(sub_args)
    while idx < n:
        tok = sub_args[idx]
        if tok == "--":
            positionals.extend(sub_args[idx + 1 :])
            break
        if tok in ("--mirror", "--all"):
            return (
                f"Blocked \x27git push {tok}\x27 (RULE-035). "
                f"Push a single feature branch and open a PR instead: git push -u origin {hint} && gh pr create"
            )
        if tok in ("-d", "--delete"):
            is_delete = True
            idx += 1
            continue
        if tok in GIT_PUSH_VALUE_FLAGS:
            idx += 2
            continue
        if tok.startswith("-"):
            idx += 1
            continue
        positionals.append(tok)
        idx += 1

    refspecs = positionals[1:] if len(positionals) >= 2 else []
    if not refspecs:
        branch = git_current_branch(git_cwd, git_dir)
        if branch in PROTECTED_BRANCHES:
            return (
                f"Blocked direct git push to \x27{branch}\x27 (RULE-035). "
                f"Push a feature branch and open a PR instead: git push -u origin {hint} && gh pr create"
            )
        if handle and branch and not is_valid_handle_branch(branch, handle):
            return (
                f"Blocked git push of branch \x27{branch}\x27 outside \x27{handle}/<slug>\x27 (RULE-033). "
                f"Rename or create a branch under your handle: git switch -c {handle}/<slug> && git push -u origin {handle}/<slug>"
            )
        return None

    for spec in refspecs:
        raw = spec.lstrip("+")
        has_colon = ":" in raw
        if has_colon:
            _, dst = raw.split(":", 1)
            target = dst
        else:
            target = raw
        if not target:
            continue
        if target.startswith("refs/tags/"):
            continue
        if target.startswith("refs/heads/"):
            target = target[len("refs/heads/"):]
        if target == "HEAD":
            target = git_current_branch(git_cwd, git_dir) or ""
        if target in PROTECTED_BRANCHES:
            action = "delete" if (is_delete or (has_colon and raw.startswith(":"))) else "push to"
            return (
                f"Blocked direct git {action} \x27{target}\x27 (RULE-035). "
                f"Push a feature branch and open a PR instead: git push -u origin {hint} && gh pr create"
            )
        if handle and target and not is_valid_handle_branch(target, handle):
            if not is_delete and not has_colon and is_local_tag(target, git_cwd, git_dir):
                continue
            return (
                f"Blocked git push to branch \x27{target}\x27 outside \x27{handle}/<slug>\x27 (RULE-033). "
                f"Push to \x27{handle}/<slug>\x27 instead: git push -u origin {handle}/<slug>"
            )
    return None


def check_branch_name(name, handle):
    if not handle or not name:
        return None
    if not is_valid_handle_branch(name, handle):
        return (
            f"Blocked branch \x27{name}\x27 outside \x27{handle}/<slug>\x27 (RULE-033). "
            f"Create a branch under your handle instead: git switch -c {handle}/<slug>"
        )
    return None


def check_git_checkout(sub_args, handle):
    if not handle:
        return None
    idx = 0
    n = len(sub_args)
    while idx < n:
        tok = sub_args[idx]
        if tok == "--":
            break
        if tok in ("-b", "-B", "--orphan"):
            if idx + 1 < n:
                return check_branch_name(sub_args[idx + 1], handle)
            return None
        if (tok.startswith("-b") or tok.startswith("-B")) and len(tok) > 2:
            return check_branch_name(tok[2:], handle)
        idx += 1
    return None


def check_git_switch(sub_args, handle):
    if not handle:
        return None
    idx = 0
    n = len(sub_args)
    while idx < n:
        tok = sub_args[idx]
        if tok == "--":
            break
        if tok in ("-c", "-C", "--create", "--force-create", "--orphan"):
            if idx + 1 < n:
                return check_branch_name(sub_args[idx + 1], handle)
            return None
        for prefix in ("--create=", "--force-create=", "--orphan="):
            if tok.startswith(prefix):
                return check_branch_name(tok[len(prefix):], handle)
        if (tok.startswith("-c") or tok.startswith("-C")) and len(tok) > 2:
            return check_branch_name(tok[2:], handle)
        idx += 1
    return None


def check_git_branch(sub_args, handle):
    if not handle:
        return None
    is_rename_or_copy = False
    positionals = []
    idx = 0
    n = len(sub_args)
    while idx < n:
        tok = sub_args[idx]
        if tok == "--":
            positionals.extend(sub_args[idx + 1 :])
            break
        if tok in GIT_BRANCH_READONLY_OR_SKIP_FLAGS:
            return None
        if any(
            tok.startswith(p)
            for p in (
                "--set-upstream-to=",
                "--contains=",
                "--no-contains=",
                "--merged=",
                "--no-merged=",
                "--points-at=",
            )
        ):
            return None
        if tok in ("-m", "-M", "--move", "-c", "-C", "--copy"):
            is_rename_or_copy = True
            idx += 1
            continue
        if tok in GIT_BRANCH_VALUE_FLAGS:
            idx += 2
            continue
        if tok.startswith("-"):
            idx += 1
            continue
        positionals.append(tok)
        idx += 1

    if not positionals:
        return None
    target = positionals[-1] if is_rename_or_copy else positionals[0]
    return check_branch_name(target, handle)


def check_git_worktree(sub_args, handle):
    if not handle or not sub_args or sub_args[0] != "add":
        return None
    idx = 1
    n = len(sub_args)
    while idx < n:
        tok = sub_args[idx]
        if tok == "--":
            break
        if tok in ("-b", "-B"):
            if idx + 1 < n:
                return check_branch_name(sub_args[idx + 1], handle)
            return None
        if (tok.startswith("-b") or tok.startswith("-B")) and len(tok) > 2:
            return check_branch_name(tok[2:], handle)
        idx += 1
    return None


def check_gh_issue_close(args, cwd):
    if len(args) < 2 or args[0] != "issue" or args[1] != "close":
        return None
    repo = None
    issue_arg = None
    idx = 2
    n = len(args)
    while idx < n:
        tok = args[idx]
        if tok in ("-R", "--repo"):
            if idx + 1 < n:
                repo = args[idx + 1]
            idx += 2
            continue
        if tok.startswith("--repo="):
            repo = tok.split("=", 1)[1]
            idx += 1
            continue
        if tok in ("-c", "--comment", "-r", "--reason"):
            idx += 2
            continue
        if tok.startswith("-"):
            idx += 1
            continue
        if issue_arg is None:
            issue_arg = tok
        idx += 1

    if not issue_arg:
        return None

    issue_num = None
    url_match = ISSUE_URL_RE.match(issue_arg)
    if url_match:
        if repo is None:
            repo = url_match.group(1)
        issue_num = url_match.group(2)
    else:
        cleaned = issue_arg.lstrip("#")
        if cleaned.isdigit():
            issue_num = cleaned

    if not issue_num:
        return None

    close_cmd = f"tools/ticket-close/ticket-close.sh {issue_num}"
    if repo:
        close_cmd = f"{close_cmd} --repo {repo}"

    view_cmd = ["gh", "issue", "view", issue_num]
    if repo:
        view_cmd.extend(["--repo", repo])
    view_cmd.extend(["--json", "labels", "--jq", ".labels[].name"])

    try:
        res = subprocess.run(
            view_cmd,
            cwd=cwd,
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        return (
            f"Blocked bare \x27gh issue close {issue_num}\x27: unable to verify runbook:* labels ({exc}). "
            f"Close runbook tickets with: {close_cmd}"
        )

    if res.returncode != 0:
        err_msg = (res.stderr or res.stdout or f"exit {res.returncode}").strip().splitlines()[0]
        return (
            f"Blocked bare \x27gh issue close {issue_num}\x27: unable to verify runbook:* labels ({err_msg}). "
            f"Close runbook tickets with: {close_cmd}"
        )

    runbook_labels = [
        line.strip()
        for line in res.stdout.splitlines()
        if line.strip().startswith("runbook:")
    ]
    if runbook_labels:
        joined = ", ".join(runbook_labels)
        return (
            f"Blocked bare \x27gh issue close {issue_num}\x27: issue #{issue_num} carries {joined}. "
            f"Close it with: {close_cmd}"
        )
    return None


def inspect_command(command_text, effective_cwd, handle):
    current_cwd = effective_cwd
    for raw_tokens in split_shell_commands(command_text):
        tokens = strip_command_wrappers(raw_tokens)
        if not tokens:
            continue
        cmd_base = os.path.basename(tokens[0])
        if cmd_base == "cd":
            if len(tokens) == 1:
                current_cwd = os.path.expanduser("~")
            elif tokens[1] != "-":
                target = os.path.expanduser(tokens[1])
                current_cwd = (
                    os.path.normpath(target)
                    if os.path.isabs(target)
                    else os.path.normpath(os.path.join(current_cwd, target))
                )
            continue

        if cmd_base == "git":
            subcmd, sub_args, git_cwd, git_dir, _ = parse_git_invocation(tokens[1:], current_cwd)
            if subcmd == "commit":
                reason = check_git_commit(git_cwd, git_dir, handle)
                if reason:
                    return reason
            elif subcmd == "push":
                reason = check_git_push(sub_args, git_cwd, git_dir, handle)
                if reason:
                    return reason
            elif subcmd == "checkout":
                reason = check_git_checkout(sub_args, handle)
                if reason:
                    return reason
            elif subcmd == "switch":
                reason = check_git_switch(sub_args, handle)
                if reason:
                    return reason
            elif subcmd == "branch":
                reason = check_git_branch(sub_args, handle)
                if reason:
                    return reason
            elif subcmd == "worktree":
                reason = check_git_worktree(sub_args, handle)
                if reason:
                    return reason
            continue

        if cmd_base == "gh":
            reason = check_gh_issue_close(tokens[1:], current_cwd)
            if reason:
                return reason

    return None


active_mode = [explicit_mode if explicit_mode else "claude"]


def main():
    fallback_mode = active_mode[0]
    raw_bytes = sys.stdin.buffer.read(MAX_STDIN_BYTES + 1)
    if len(raw_bytes) > MAX_STDIN_BYTES:
        emit_deny(
            fallback_mode,
            f"git-guard: hook payload exceeds {MAX_STDIN_BYTES} bytes (fail-closed)",
        )
    try:
        raw_stdin = raw_bytes.decode("utf-8")
    except UnicodeDecodeError as exc:
        emit_deny(
            fallback_mode,
            f"git-guard: non-UTF-8 hook payload ({exc}) (fail-closed)",
        )

    if not raw_stdin.strip():
        emit_deny(fallback_mode, "git-guard: empty hook payload (fail-closed)")

    try:
        payload = json.loads(raw_stdin)
    except json.JSONDecodeError as exc:
        emit_deny(fallback_mode, f"git-guard: malformed JSON payload ({exc}) (fail-closed)")

    if not isinstance(payload, dict):
        emit_deny(fallback_mode, "git-guard: hook payload must be a JSON object (fail-closed)")

    if explicit_mode:
        mode = explicit_mode
    elif "toolCall" in payload:
        mode = "agy"
    else:
        mode = "claude"
    active_mode[0] = mode

    if mode == "agy":
        tool_call = payload.get("toolCall")
        if not isinstance(tool_call, dict):
            emit_deny(mode, "git-guard: missing or invalid toolCall object (fail-closed)")
        tool_name = tool_call.get("name", "")
        tool_args = tool_call.get("args", {})
    else:
        tool_name = payload.get("tool_name", "")
        tool_args = payload.get("tool_input", {})

    if not isinstance(tool_name, str) or not isinstance(tool_args, dict):
        emit_deny(mode, "git-guard: invalid tool name or arguments object (fail-closed)")

    if tool_name not in SHELL_TOOLS:
        emit_allow()

    cwd = payload.get("cwd")
    if not isinstance(cwd, str) or not cwd:
        cwd = os.getcwd()
    cmd_cwd = tool_args.get("Cwd")
    effective_cwd = cmd_cwd if isinstance(cmd_cwd, str) and cmd_cwd else cwd

    command_text = tool_args.get("command")
    if command_text is None:
        command_text = tool_args.get("CommandLine")
    if command_text is None:
        command_text = ""
    if not isinstance(command_text, str):
        emit_deny(mode, "git-guard: shell command must be a string (fail-closed)")

    if not command_text.strip():
        emit_allow()

    owo_home = env_owo_home.rstrip("/") or ("/" if env_owo_home == "/" else "")
    handle = load_branch_handle(owo_home)
    reason = inspect_command(command_text, effective_cwd, handle)
    if reason:
        emit_deny(mode, reason)

    emit_allow()


try:
    main()
except GuardError as exc:
    emit_deny(active_mode[0], str(exc))
except Exception as exc:
    emit_deny(active_mode[0], f"git-guard: unexpected error ({exc}) (fail-closed)")
' "$explicit_mode" "${OWO_HOME:-}"

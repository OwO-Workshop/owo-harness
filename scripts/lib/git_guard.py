#!/usr/bin/env python3
"""PreToolUse guard enforcing RULE-033, RULE-035, ticket-close, and PR autoclose (invoked by scripts/git-guard.sh)."""

import os
import re
import shlex
import subprocess
import sys

from hook_guard import (
    GuardError,
    SHELL_TOOLS,
    emit_allow,
    emit_deny,
    normalize_owo_home,
    read_hook_payload,
    run_guard,
)

explicit_mode = sys.argv[1]
env_owo_home = sys.argv[2]

PROTECTED_BRANCHES = {"main", "master"}
SEP_CHARS = set(";&|\n()")
SHELL_PREFIX_KEYWORDS = {"then", "do", "else", "elif", "!", "{", "}"}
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
GIT_BRANCH_SKIP_FLAGS = {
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
    "--format",
    "--sort",
    "--abbrev",
    "--color",
    "--column",
}
ISSUE_URL_RE = re.compile(r"^https?://[^/]+/([^/]+/[^/]+)/issues/(\d+)(?:[/?#].*)?$")
ENV_ASSIGN_RE = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$")
HANDLE_LINE_RE = re.compile(r"^(?:export\s+)?BRANCH_HANDLE\s*=\s*(.+)$")
HEREDOC_START_RE = re.compile(r"<<(-?)\s*([\"\x27]?)([A-Za-z_][A-Za-z0-9_]*)\2(?:\s|$)")
AUTOCLOSE_RE = re.compile(
    r"(?i)(?:fix(?:e[sd])?|close[sd]?|resolve[sd]?)\s+#(\d+)"
)
FENCED_BLOCK_RE = re.compile(r"(```|~~~).*?\1", re.DOTALL)
SECRET_BODY_FILE_RE = re.compile(
    r"(^|/)(\.ssh|\.aws|\.gnupg|credentials)(/|$)|"
    r"(^|/)\.env(\.|$)|"
    r"(id_rsa|id_ed25519)|"
    r"\.(pem|p12|p8|key)$",
    re.IGNORECASE,
)
GH_VALUE_FLAGS = {
    "-R",
    "--repo",
    "-b",
    "--body",
    "-F",
    "--body-file",
    "-t",
    "--title",
    "-a",
    "--assignee",
    "-B",
    "--base",
    "-H",
    "--head",
    "-l",
    "--label",
    "-m",
    "--milestone",
    "-p",
    "--project",
    "-r",
    "--reviewer",
    "-T",
    "--template",
}
MAX_BODY_FILE_BYTES = 1_048_576


def format_deny(what, cause, fix):
    return f"What: {what} Cause: {cause} Fix: {fix}"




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
                q_match = re.match(r"^\"([^\"]*)\"(?:\s+#.*)?$", val) or re.match(
                    r"^\x27([^\x27]*)\x27(?:\s+#.*)?$", val
                )
                if q_match:
                    val = q_match.group(1)
                else:
                    val = val.split("#", 1)[0].strip()
                handle = val if val else None
    except (OSError, UnicodeDecodeError) as exc:
        raise GuardError(
            format_deny(
                f"git-guard could not read {env_file}.",
                f"{exc} (fail-closed).",
                "repair $OWO_HOME/machine.env and retry.",
            )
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


def strip_heredocs_and_comments(command_text):
    out_lines = []
    pending_delims = []
    for line in command_text.splitlines():
        if pending_delims:
            strip_tabs, delim = pending_delims[0]
            candidate = line.lstrip("\t") if strip_tabs else line
            if candidate == delim:
                pending_delims.pop(0)
            continue
        if line.lstrip().startswith("#"):
            continue
        for m in HEREDOC_START_RE.finditer(line):
            pending_delims.append((m.group(1) == "-", m.group(3)))
        out_lines.append(line)
    return "\n".join(out_lines)


def split_shell_items(command_text):
    cleaned = strip_heredocs_and_comments(command_text)
    items = []
    current = []
    try:
        lexer = shlex.shlex(cleaned, posix=True, punctuation_chars=";&|\n()")
        lexer.commenters = ""
        lexer.whitespace = " \t\r"
        lexer.whitespace_split = True
        raw_tokens = list(lexer)
    except ValueError:
        for part in re.split(r"(?:&&|\|\||[|;\n()])", cleaned):
            part = part.strip()
            if not part or part.startswith("#"):
                continue
            try:
                toks = shlex.split(part, posix=True)
            except ValueError:
                toks = part.split()
            if toks:
                items.append(("cmd", toks))
        return items

    i = 0
    n = len(raw_tokens)
    while i < n:
        tok = raw_tokens[i]
        if tok == "&" and current and (current[-1].endswith(">") or current[-1].endswith("<")):
            current.pop()
            i += 2
            continue
        if tok and all(ch in SEP_CHARS for ch in tok):
            if current:
                items.append(("cmd", current))
                current = []
            for ch in tok:
                if ch in ("(", ")"):
                    items.append(("scope", ch))
            i += 1
            continue
        if "`" in tok:
            stripped = tok.strip("`")
            if stripped:
                current.append(stripped)
            i += 1
            continue
        current.append(tok)
        i += 1
    if current:
        items.append(("cmd", current))
    return items


def strip_command_wrappers(tokens):
    env_vars = {}
    env_cwd = None
    work = list(tokens)
    idx = 0
    while idx < len(work):
        tok = work[idx]
        if tok in SHELL_PREFIX_KEYWORDS:
            idx += 1
            continue
        assign = ENV_ASSIGN_RE.match(tok)
        if assign:
            env_vars[assign.group(1)] = assign.group(2)
            idx += 1
            continue
        base = os.path.basename(tok)
        if base == "env":
            idx += 1
            while idx < len(work):
                t = work[idx]
                if t == "--":
                    idx += 1
                    break
                if t in ("-C", "--chdir") and idx + 1 < len(work):
                    env_cwd = work[idx + 1]
                    idx += 2
                    continue
                if t.startswith("-C") and len(t) > 2:
                    env_cwd = t[2:]
                    idx += 1
                    continue
                if t.startswith("--chdir="):
                    env_cwd = t.split("=", 1)[1]
                    idx += 1
                    continue
                if t in ("-S", "--split-string") and idx + 1 < len(work):
                    try:
                        expanded = shlex.split(work[idx + 1], posix=True)
                    except ValueError:
                        expanded = work[idx + 1].split()
                    work = work[:idx] + expanded + work[idx + 2 :]
                    continue
                if t in ("-u", "--unset"):
                    idx += 2
                    continue
                env_m = ENV_ASSIGN_RE.match(t)
                if env_m:
                    env_vars[env_m.group(1)] = env_m.group(2)
                    idx += 1
                    continue
                if t.startswith("-"):
                    idx += 1
                    continue
                break
            continue
        if base in WRAPPER_CMDS:
            idx += 1
            while idx < len(work) and work[idx].startswith("-"):
                if work[idx] == "--":
                    idx += 1
                    break
                idx += 1
            continue
        break
    return work[idx:], env_vars, env_cwd


def parse_git_invocation(args, cwd, default_git_dir=None):
    git_cwd = cwd
    git_dir = default_git_dir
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
        idx += 1
    if idx >= n:
        return None, [], git_cwd, git_dir
    return args[idx], args[idx + 1 :], git_cwd, git_dir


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


def resolve_branch(git_cwd, git_dir, pending_branches):
    key = (git_cwd, git_dir)
    if key in pending_branches:
        return pending_branches[key]
    res = run_git_query(["symbolic-ref", "--quiet", "--short", "HEAD"], git_cwd, git_dir)
    if res is not None and res.returncode == 0:
        return res.stdout.strip()
    return None


def is_local_tag(ref_name, git_cwd, git_dir):
    res = run_git_query(["show-ref", "--verify", "--quiet", f"refs/tags/{ref_name}"], git_cwd, git_dir)
    return res is not None and res.returncode == 0


def check_branch_name(name, handle):
    if not handle or not name:
        return None
    if not is_valid_handle_branch(name, handle):
        return format_deny(
            f"blocked branch '{name}' outside '{handle}/<slug>'.",
            "RULE-033 requires <handle>/<slug> branches.",
            f"git switch -c {handle}/<slug>",
        )
    return None


def check_git_commit(git_cwd, git_dir, handle, pending_branches):
    branch = resolve_branch(git_cwd, git_dir, pending_branches)
    if branch in PROTECTED_BRANCHES:
        hint = handle_hint(handle)
        return format_deny(
            f"blocked git commit on '{branch}'.",
            "RULE-035 forbids committing on main/master.",
            f"git switch -c {hint}",
        )
    return None


def check_git_push(sub_args, git_cwd, git_dir, handle, pending_branches):
    hint = handle_hint(handle)
    is_delete = False
    is_tags = False
    has_repo_flag = False
    positionals = []
    idx = 0
    n = len(sub_args)
    while idx < n:
        tok = sub_args[idx]
        if tok == "--":
            positionals.extend(sub_args[idx + 1 :])
            break
        if tok in ("--mirror", "--all", "--branches"):
            return format_deny(
                f"blocked 'git push {tok}'.",
                "RULE-035 forbids pushing every branch to a protected remote.",
                f"git push -u origin {hint} && gh pr create --body \"Refs #<n>\"",
            )
        if tok in ("-d", "--delete"):
            is_delete = True
            idx += 1
            continue
        if tok == "--tags":
            is_tags = True
            idx += 1
            continue
        if tok == "--repo":
            has_repo_flag = True
            idx += 2
            continue
        if tok.startswith("--repo="):
            has_repo_flag = True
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

    refspecs = positionals if has_repo_flag else (positionals[1:] if len(positionals) >= 2 else [])
    if not refspecs:
        if is_tags:
            return None
        branch = resolve_branch(git_cwd, git_dir, pending_branches)
        if branch in PROTECTED_BRANCHES:
            return format_deny(
                f"blocked direct git push to '{branch}'.",
                "RULE-035 forbids pushing main/master.",
                f"git push -u origin {hint} && gh pr create --body \"Refs #<n>\"",
            )
        if handle and branch and not is_valid_handle_branch(branch, handle):
            return (
                format_deny(
                    f"blocked git push of branch '{branch}' outside '{handle}/<slug>'.",
                    "RULE-033 requires <handle>/<slug> branches.",
                    f"git switch -c {handle}/<slug> && git push -u origin {handle}/<slug>",
                )
            )
        return None

    for spec in refspecs:
        raw = spec.lstrip("+")
        has_colon = ":" in raw
        target = raw.split(":", 1)[1] if has_colon else raw
        if not target or target.startswith("refs/tags/"):
            continue
        if target.startswith("refs/heads/"):
            target = target[len("refs/heads/"):]
        if target in ("HEAD", "@"):
            target = resolve_branch(git_cwd, git_dir, pending_branches) or ""
        if target in PROTECTED_BRANCHES:
            action = "delete" if (is_delete or (has_colon and raw.startswith(":"))) else "push to"
            return format_deny(
                f"blocked direct git {action} '{target}'.",
                "RULE-035 forbids pushing or deleting main/master.",
                f"git push -u origin {hint} && gh pr create --body \"Refs #<n>\"",
            )
        if handle and target and not is_valid_handle_branch(target, handle):
            if not has_colon and is_local_tag(target, git_cwd, git_dir):
                continue
            return (
                format_deny(
                    f"blocked git push to branch '{target}' outside '{handle}/<slug>'.",
                    "RULE-033 requires <handle>/<slug> branches.",
                    f"git push -u origin {handle}/<slug>",
                )
            )
    return None


def extract_flag_branch(sub_args, short_chars, long_flags):
    idx = 0
    n = len(sub_args)
    while idx < n:
        tok = sub_args[idx]
        if tok == "--":
            break
        if tok in long_flags:
            return sub_args[idx + 1] if idx + 1 < n else None
        for lf in long_flags:
            if tok.startswith(lf + "="):
                return tok[len(lf) + 1 :]
        if tok.startswith("-") and not tok.startswith("--") and len(tok) >= 2:
            for pos, ch in enumerate(tok[1:], start=1):
                if ch in short_chars:
                    rest = tok[pos + 1 :]
                    if rest:
                        return rest
                    return sub_args[idx + 1] if idx + 1 < n else None
        idx += 1
    return None


def first_positional(sub_args):
    idx = 0
    n = len(sub_args)
    while idx < n:
        tok = sub_args[idx]
        if tok == "--":
            return None
        if tok.startswith("-"):
            idx += 1
            continue
        return tok
    return None


def check_git_checkout_or_switch(subcmd, sub_args, git_cwd, git_dir, handle, pending_branches):
    if subcmd == "checkout":
        created = extract_flag_branch(sub_args, "bB", ("--orphan",))
    else:
        created = extract_flag_branch(sub_args, "cC", ("--create", "--force-create", "--orphan"))
    if created is not None:
        reason = check_branch_name(created, handle)
        if reason:
            return reason
        pending_branches[(git_cwd, git_dir)] = created
        return None
    switched = first_positional(sub_args)
    if switched:
        pending_branches[(git_cwd, git_dir)] = switched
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
        if tok.split("=", 1)[0] in GIT_BRANCH_SKIP_FLAGS:
            return None
        if tok in ("-m", "-M", "--move", "-c", "-C", "--copy"):
            is_rename_or_copy = True
            idx += 1
            continue
        if tok.startswith("-") and not tok.startswith("--") and any(c in tok[1:] for c in "lardDuv"):
            return None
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
    add_args = sub_args[1:]
    created = extract_flag_branch(add_args, "bB", ())
    if created is not None:
        return check_branch_name(created, handle)
    if any(t in ("-d", "--detach") for t in add_args):
        return None
    positionals = [t for t in add_args if not t.startswith("-")]
    if len(positionals) == 1:
        implicit = os.path.basename(os.path.normpath(positionals[0]))
        if implicit and implicit not in (".", ".."):
            return check_branch_name(implicit, handle)
    return None


def check_gh_issue_close(args, cwd, default_repo=None):
    if len(args) < 2 or args[0] != "issue" or args[1] != "close":
        return None
    repo = default_repo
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
        if tok.startswith("-R") and len(tok) > 2:
            repo = tok[2:]
            idx += 1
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
        return format_deny(
            f"blocked bare 'gh issue close {issue_num}'.",
            f"unable to verify runbook:* labels ({exc}) (fail-closed).",
            close_cmd,
        )

    if res.returncode != 0:
        err_msg = (res.stderr.strip() or res.stdout.strip() or f"exit {res.returncode}").splitlines()[0]
        return format_deny(
            f"blocked bare 'gh issue close {issue_num}'.",
            f"unable to verify runbook:* labels ({err_msg}) (fail-closed).",
            close_cmd,
        )

    runbook_labels = [
        line.strip()
        for line in res.stdout.splitlines()
        if line.strip().startswith("runbook:")
    ]
    if runbook_labels:
        joined = ", ".join(runbook_labels)
        return format_deny(
            f"blocked bare 'gh issue close {issue_num}'.",
            f"issue #{issue_num} carries {joined}.",
            close_cmd,
        )
    return None


def parse_gh_repo_and_body(args, default_repo=None):
    repo = default_repo
    body = None
    body_file = None
    idx = 0
    n = len(args)
    while idx < n:
        tok = args[idx]
        if tok in ("-R", "--repo"):
            if idx + 1 < n:
                repo = args[idx + 1]
            idx += 2
            continue
        if tok.startswith("-R") and len(tok) > 2 and not tok.startswith("--"):
            repo = tok[2:]
            idx += 1
            continue
        if tok.startswith("--repo="):
            repo = tok.split("=", 1)[1]
            idx += 1
            continue
        if tok in ("-b", "--body"):
            if idx + 1 < n:
                body = args[idx + 1]
            idx += 2
            continue
        if tok.startswith("--body="):
            body = tok.split("=", 1)[1]
            idx += 1
            continue
        if tok in ("-F", "--body-file"):
            if idx + 1 < n:
                body_file = args[idx + 1]
            idx += 2
            continue
        if tok.startswith("--body-file="):
            body_file = tok.split("=", 1)[1]
            idx += 1
            continue
        if tok.startswith("-F") and len(tok) > 2 and not tok.startswith("--"):
            body_file = tok[2:]
            idx += 1
            continue
        if tok in GH_VALUE_FLAGS:
            idx += 2
            continue
        idx += 1
    return repo, body, body_file


def strip_fenced_blocks(text):
    return FENCED_BLOCK_RE.sub(" ", text)


def autoclose_issue_numbers(text):
    if not text:
        return []
    cleaned = strip_fenced_blocks(text)
    seen = []
    for match in AUTOCLOSE_RE.finditer(cleaned):
        issue_num = match.group(1)
        if issue_num not in seen:
            seen.append(issue_num)
    return seen


def is_secret_body_file(path_str, cwd):
    if not path_str or path_str == "-":
        return True
    expanded = os.path.expanduser(path_str)
    candidate = expanded if os.path.isabs(expanded) else os.path.normpath(os.path.join(cwd, expanded))
    lowered = candidate.replace("\\", "/").lower()
    return bool(SECRET_BODY_FILE_RE.search(lowered) or SECRET_BODY_FILE_RE.search(path_str.lower()))


def read_body_file(path_str, cwd):
    if path_str == "-":
        return None, "stdin body files are not inspected on the hot path"
    if is_secret_body_file(path_str, cwd):
        return None, "secret body-file paths are not read"
    expanded = os.path.expanduser(path_str)
    candidate = expanded if os.path.isabs(expanded) else os.path.normpath(os.path.join(cwd, expanded))
    try:
        size = os.path.getsize(candidate)
        if size > MAX_BODY_FILE_BYTES:
            return None, f"body file exceeds {MAX_BODY_FILE_BYTES} bytes"
        with open(candidate, "r", encoding="utf-8") as fh:
            return fh.read(), None
    except (OSError, UnicodeDecodeError) as exc:
        return None, str(exc)


def lookup_runbook_labels(issue_num, repo, cwd):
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
        return None, str(exc)
    if res.returncode != 0:
        err_msg = (res.stderr.strip() or res.stdout.strip() or f"exit {res.returncode}").splitlines()[0]
        return None, err_msg
    labels = [
        line.strip()
        for line in res.stdout.splitlines()
        if line.strip().startswith("runbook:")
    ]
    return labels, None


def check_gh_pr_autoclose(args, cwd, default_repo=None):
    idx = 0
    n = len(args)
    while idx < n:
        tok = args[idx]
        if tok in ("-R", "--repo"):
            idx += 2
            continue
        if tok.startswith("-R") and len(tok) > 2 and not tok.startswith("--"):
            idx += 1
            continue
        if tok.startswith("--repo="):
            idx += 1
            continue
        if tok in ("--hostname",):
            idx += 2
            continue
        if tok.startswith("--hostname="):
            idx += 1
            continue
        if tok.startswith("-"):
            idx += 1
            continue
        break
    rest = args[idx:]
    if len(rest) < 2 or rest[0] != "pr" or rest[1] not in ("create", "edit"):
        return None

    repo, body, body_file = parse_gh_repo_and_body(args, default_repo=default_repo)
    texts = []
    if isinstance(body, str) and body:
        texts.append(body)
    if body_file:
        file_text, err = read_body_file(body_file, cwd)
        if err:
            return format_deny(
                f"blocked 'gh pr {rest[1]}' with --body-file {body_file!r}.",
                f"{err} (fail-closed).",
                'gh pr create --body "Refs #<n>"',
            )
        texts.append(file_text)

    issue_nums = []
    for text in texts:
        for issue_num in autoclose_issue_numbers(text):
            if issue_num not in issue_nums:
                issue_nums.append(issue_num)
    if not issue_nums:
        return None

    for issue_num in issue_nums:
        labels, err = lookup_runbook_labels(issue_num, repo, cwd)
        refs_hint = f'gh pr {rest[1]} --body "Refs #{issue_num}"'
        if repo:
            refs_hint = f"{refs_hint} --repo {repo}"
        if err:
            return format_deny(
                f"blocked 'gh pr {rest[1]}' autoclose of #{issue_num}.",
                f"unable to verify runbook:* labels ({err}) (fail-closed).",
                refs_hint,
            )
        if labels:
            joined = ", ".join(labels)
            return format_deny(
                f"blocked 'gh pr {rest[1]}' autoclose of #{issue_num}.",
                f"issue #{issue_num} carries {joined}; GitHub would close it before Step 13.",
                refs_hint,
            )
    return None


def inspect_command(command_text, effective_cwd, owo_home):
    cwd_stack = [effective_cwd]
    pending_branches = {}
    handle_loaded = False
    handle = None

    def get_handle():
        nonlocal handle_loaded, handle
        if not handle_loaded:
            handle = load_branch_handle(owo_home)
            handle_loaded = True
        return handle

    for kind, item in split_shell_items(command_text):
        if kind == "scope":
            if item == "(":
                cwd_stack.append(cwd_stack[-1])
            elif item == ")" and len(cwd_stack) > 1:
                cwd_stack.pop()
            continue

        tokens, env_vars, env_cwd = strip_command_wrappers(item)
        if not tokens:
            continue
        cmd_base = os.path.basename(tokens[0])
        current_cwd = cwd_stack[-1]
        if env_cwd:
            target = os.path.expanduser(env_cwd)
            current_cwd = (
                os.path.normpath(target)
                if os.path.isabs(target)
                else os.path.normpath(os.path.join(current_cwd, target))
            )

        if cmd_base == "cd":
            cd_args = []
            skip_flags = True
            for t in tokens[1:]:
                if skip_flags and t == "--":
                    skip_flags = False
                    continue
                if skip_flags and t.startswith("-") and t != "-":
                    continue
                skip_flags = False
                cd_args.append(t)
            if not cd_args:
                cwd_stack[-1] = os.path.expanduser("~")
            elif cd_args[0] != "-":
                target = os.path.expanduser(cd_args[0])
                cwd_stack[-1] = (
                    os.path.normpath(target)
                    if os.path.isabs(target)
                    else os.path.normpath(os.path.join(current_cwd, target))
                )
            continue

        reason = None
        if cmd_base == "git":
            h = get_handle()
            subcmd, sub_args, git_cwd, git_dir = parse_git_invocation(
                tokens[1:], current_cwd, default_git_dir=env_vars.get("GIT_DIR")
            )
            if subcmd == "commit":
                reason = check_git_commit(git_cwd, git_dir, h, pending_branches)
            elif subcmd == "push":
                reason = check_git_push(sub_args, git_cwd, git_dir, h, pending_branches)
            elif subcmd in ("checkout", "switch"):
                reason = check_git_checkout_or_switch(
                    subcmd, sub_args, git_cwd, git_dir, h, pending_branches
                )
            elif subcmd == "branch":
                reason = check_git_branch(sub_args, h)
            elif subcmd == "worktree":
                reason = check_git_worktree(sub_args, h)
        elif cmd_base == "gh":
            gh_repo = env_vars.get("GH_REPO")
            reason = check_gh_issue_close(tokens[1:], current_cwd, default_repo=gh_repo)
            if not reason:
                reason = check_gh_pr_autoclose(tokens[1:], current_cwd, default_repo=gh_repo)

        if reason:
            return reason

    return None


active_mode = [explicit_mode if explicit_mode else "claude"]




def main():
    mode, _payload, tool_name, tool_args, cwd = read_hook_payload(
        explicit_mode, "git-guard", active_mode
    )

    if tool_name not in SHELL_TOOLS:
        emit_allow()

    cmd_cwd = tool_args.get("Cwd")
    effective_cwd = cmd_cwd if isinstance(cmd_cwd, str) and cmd_cwd else cwd

    command_text = tool_args.get("command")
    if command_text is None:
        command_text = tool_args.get("CommandLine")
    if command_text is None:
        command_text = ""
    if not isinstance(command_text, str):
        emit_deny(
            mode,
            format_deny(
                "blocked shell command.",
                "git-guard requires a string command (fail-closed).",
                "retry with a string command payload.",
            ),
        )

    if not command_text.strip():
        emit_allow()

    owo_home = normalize_owo_home(env_owo_home)
    reason = inspect_command(command_text, effective_cwd, owo_home)
    if reason:
        emit_deny(mode, reason)

    emit_allow()


run_guard(main, active_mode, "git-guard")

"""Multi-actor GitHub ticket claiming via Git Ref CAS (refs/owo/claims/<N>) + GitHub pre-flight/projection."""

import argparse
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile

EXIT_OK = 0
EXIT_NOT_FOUND = 1
EXIT_INVALID = 2
EXIT_CONFLICT = 3
EXIT_TRANSPORT = 4
EXIT_LOST = 5

MIN_TTL_MINS = 5
MAX_TTL_MINS = 480
DEFAULT_TTL_MINS = 60

CLAIM_REF_PREFIX = "refs/owo/claims/"
REPO_SLUG_RE = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9._-]*/[A-Za-z0-9_][A-Za-z0-9._-]*$")
ISSUE_RE = re.compile(r"^[1-9][0-9]*$")
ACTOR_RE = re.compile(r"^[a-z0-9][a-z0-9._@/-]{0,95}$")
FORBIDDEN_PATH_RE = re.compile(r"(^|/)(users|home|volumes)/", re.IGNORECASE)
GITHUB_REMOTE_RE = re.compile(
    r"^(?:https?://(?:[^@/\s]+@)?github\.com/|ssh://git@github\.com/|git@github\.com:)"
    r"([A-Za-z0-9._-]+/[A-Za-z0-9._-]+?)(?:\.git)?/?$",
    re.IGNORECASE,
)
LOCAL_TRACKER_POS_RE = re.compile(
    r"\b(?:local\s+markdown|markdown\s+(?:issue\s+)?tracker|local\s+(?:issue\s+)?tracker|"
    r"file[- ]based\s+tracker|\.scratch/(?:issues|tickets))\b",
    re.IGNORECASE,
)
GITHUB_TRACKER_PRIMARY_RE = re.compile(r"\btracker\s*:\s*github\b", re.IGNORECASE)
GITHUB_MENTION_RE = re.compile(r"\b(?:gh\s+issue|github\s+issues?)\b", re.IGNORECASE)
MARKDOWN_MENTION_RE = re.compile(r"\bmarkdown\b|\.md\b", re.IGNORECASE)


class TicketError(Exception):
    """Structured error carrying the exact CLI exit code."""

    def __init__(self, code, message):
        super().__init__(message)
        self.code = code
        self.message = message


def utc_now():
    return datetime.now(timezone.utc).replace(microsecond=0)


def format_iso(dt):
    return dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_iso(raw):
    if not isinstance(raw, str) or not raw:
        return None
    text = raw.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(text)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc)


def validate_issue(raw, label="issue"):
    if not isinstance(raw, str) or not ISSUE_RE.fullmatch(raw):
        if isinstance(raw, str) and ("/" in raw or raw.lower().endswith(".md")):
            raise TicketError(
                EXIT_INVALID,
                f"{label} '{raw}' looks like a local markdown ticket path; "
                "local markdown trackers stay single-actor without Git ref claims",
            )
        raise TicketError(EXIT_INVALID, f"{label} must be a positive integer, got '{raw}'")
    return int(raw)


def validate_repo(slug):
    if not isinstance(slug, str) or not REPO_SLUG_RE.fullmatch(slug) or ".." in slug:
        raise TicketError(EXIT_INVALID, f"invalid --repo '{slug}' (expected owner/repo)")
    return slug


def validate_single_line(value, flag):
    if not isinstance(value, str) or not value.strip():
        raise TicketError(EXIT_INVALID, f"{flag} requires a non-empty value")
    if "\n" in value or "\r" in value:
        raise TicketError(EXIT_INVALID, f"{flag} must be single-line")
    return value.strip()


def validate_actor(raw, flag="--actor"):
    if not isinstance(raw, str) or not raw.strip():
        raise TicketError(EXIT_INVALID, f"{flag} requires a non-empty actor id")
    cleaned = raw.strip().lower()
    if ".." in cleaned or "//" in cleaned or cleaned.startswith("/") or FORBIDDEN_PATH_RE.search(cleaned):
        raise TicketError(EXIT_INVALID, f"{flag} '{raw}' contains a forbidden path or traversal")
    if not ACTOR_RE.fullmatch(cleaned):
        raise TicketError(
            EXIT_INVALID,
            f"{flag} '{raw}' must match [a-z0-9._@/-] (1..96 chars, starting with alphanumeric)",
        )
    return cleaned


def sanitize_token(raw, fallback):
    if not raw:
        return fallback
    cleaned = re.sub(r"[^a-z0-9._-]+", "-", raw.strip().lower()).strip(".-")
    return cleaned[:32] if cleaned else fallback


def resolve_owo_home():
    explicit = os.getenv("OWO_HOME", "").strip()
    if explicit:
        return Path(explicit)
    home = os.getenv("HOME", "").strip()
    if not home:
        return None
    home_path = Path(home)
    for candidate in (home_path / ".owo", home_path / "context"):
        if candidate.exists() or candidate.is_symlink():
            return candidate
    return home_path / ".owo"


def read_machine_env_handle():
    owo_home = resolve_owo_home()
    if owo_home is None:
        return ""
    env_file = owo_home / "machine.env"
    if not env_file.is_file():
        return ""
    try:
        lines = env_file.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return ""
    for line in lines:
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        if stripped.startswith("export "):
            stripped = stripped[7:].strip()
        if "=" not in stripped:
            continue
        key, val = stripped.split("=", 1)
        if key.strip() == "BRANCH_HANDLE":
            val = val.strip()
            if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
                val = val[1:-1]
            return val.strip()
    return ""


def resolve_session_id():
    for var in (
        "OWO_SESSION_ID",
        "CLAUDE_SESSION_ID",
        "CODEX_SESSION_ID",
        "ANTIGRAVITY_CONVERSATION_ID",
        "TERM_SESSION_ID",
        "TMUX_PANE",
        "WINDOWID",
        "SSH_TTY",
    ):
        val = os.getenv(var, "").strip()
        if val:
            return hashlib.sha256(f"{var}:{val}".encode("utf-8")).hexdigest()[:8]
    try:
        sid = os.getsid(0)
        seed = f"sid:{sid}"
    except (AttributeError, OSError):
        seed = f"ppid:{os.getppid()}"
    return hashlib.sha256(seed.encode("utf-8")).hexdigest()[:8]


def resolve_actor(explicit_actor=None):
    if explicit_actor is not None:
        return validate_actor(explicit_actor, "--actor")
    env_actor = os.getenv("OWO_ACTOR", "").strip()
    if env_actor:
        return validate_actor(env_actor, "OWO_ACTOR")
    raw_handle = (
        os.getenv("OWO_HANDLE", "").strip()
        or read_machine_env_handle()
        or os.getenv("USER", "").strip()
        or os.getenv("LOGNAME", "").strip()
    )
    handle = sanitize_token(raw_handle, "actor")
    try:
        raw_host = socket.gethostname().split(".")[0]
    except OSError:
        raw_host = "local"
    host = sanitize_token(raw_host, "local")
    sess8 = resolve_session_id()
    return validate_actor(f"{handle}@{host}/{sess8}", "actor")


def resolve_actor_type(human_flag):
    env_type = os.getenv("OWO_ACTOR_TYPE", "").strip().lower()
    if env_type and env_type not in ("agent", "human"):
        raise TicketError(EXIT_INVALID, f"OWO_ACTOR_TYPE must be 'agent' or 'human', got '{env_type}'")
    if human_flag:
        if env_type == "agent":
            raise TicketError(EXIT_INVALID, "--human is forbidden when OWO_ACTOR_TYPE=agent")
        return "human"
    return env_type or "agent"


def resolve_ttl(explicit_ttl, actor_type):
    if actor_type == "human":
        if explicit_ttl is not None:
            raise TicketError(EXIT_INVALID, "--ttl cannot be used with --human (human claims are indefinite)")
        return None
    raw = explicit_ttl if explicit_ttl is not None else os.getenv("OWO_CLAIM_TTL", "").strip()
    if not raw:
        return DEFAULT_TTL_MINS
    try:
        ttl = int(str(raw).strip())
    except ValueError as err:
        raise TicketError(EXIT_INVALID, f"--ttl must be an integer between {MIN_TTL_MINS} and {MAX_TTL_MINS}") from err
    if ttl < MIN_TTL_MINS or ttl > MAX_TTL_MINS:
        raise TicketError(EXIT_INVALID, f"--ttl must be between {MIN_TTL_MINS} and {MAX_TTL_MINS} minutes, got {ttl}")
    return ttl


def check_local_markdown_tracker(explicit_repo):
    """Refuse local-markdown repos without touching git or gh unless --repo explicitly targets GitHub."""
    if explicit_repo:
        return
    cur = Path.cwd().resolve()
    while True:
        tracker = cur / "docs" / "agents" / "issue-tracker.md"
        if tracker.is_file():
            try:
                text = tracker.read_text(encoding="utf-8", errors="replace")
            except OSError:
                text = ""
            is_local = (
                bool(LOCAL_TRACKER_POS_RE.search(text)) and not bool(GITHUB_TRACKER_PRIMARY_RE.search(text))
            ) or (
                bool(MARKDOWN_MENTION_RE.search(text)) and not bool(GITHUB_MENTION_RE.search(text))
            )
            if is_local:
                raise TicketError(
                    EXIT_INVALID,
                    "local markdown tracker detected in docs/agents/issue-tracker.md; "
                    "local markdown trackers stay single-actor without Git ref claims "
                    "(pass --repo <owner/repo> to target GitHub explicitly)",
                )
            return
        if (cur / ".git").exists():
            return
        if cur.parent == cur:
            return
        cur = cur.parent


def run_cmd(cmd, *, input_text=None, env=None, cwd=None):
    try:
        return subprocess.run(
            cmd,
            input=input_text,
            env=env,
            cwd=cwd,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
    except OSError as err:
        raise TicketError(EXIT_TRANSPORT, f"failed to execute {cmd[0]}: {err}") from err


def gh_run(*args, payload=None):
    proc = run_cmd(
        ["gh", *args],
        input_text=json.dumps(payload) if payload is not None else None,
    )
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip().splitlines()
        hint = f": {detail[0]}" if detail else ""
        raise TicketError(EXIT_TRANSPORT, f"GitHub command failed (gh {args[0]}){hint}")
    return proc.stdout.strip()


def gh_api(*args, payload=None):
    out = gh_run("api", *args, payload=payload)
    if not out:
        raise TicketError(EXIT_TRANSPORT, f"empty GitHub API response for {args[0]}")
    try:
        return json.loads(out)
    except json.JSONDecodeError as err:
        raise TicketError(EXIT_TRANSPORT, f"invalid JSON from GitHub API ({args[0]}): {err}") from err


def extract_github_slug(remote_url):
    m = GITHUB_REMOTE_RE.match(remote_url.strip())
    return m.group(1) if m else None


def flatten_pages(raw, context):
    if not isinstance(raw, list):
        raise TicketError(EXIT_TRANSPORT, f"unexpected GitHub response for {context}")
    items = []
    for entry in raw:
        if isinstance(entry, list):
            for row in entry:
                if not isinstance(row, dict):
                    raise TicketError(EXIT_TRANSPORT, f"invalid entry in {context}")
                items.append(row)
        elif isinstance(entry, dict):
            items.append(entry)
        else:
            raise TicketError(EXIT_TRANSPORT, f"invalid page in {context}")
    return items


def owners(issue_row):
    return [
        person["login"]
        for person in (issue_row.get("assignees") or [])
        if isinstance(person, dict) and isinstance(person.get("login"), str) and person.get("login")
    ]


def label_names(issue_row):
    return [
        lbl["name"]
        for lbl in (issue_row.get("labels") or [])
        if isinstance(lbl, dict) and isinstance(lbl.get("name"), str) and lbl.get("name")
    ]


def issue_author(issue_row):
    user = issue_row.get("user")
    if isinstance(user, dict) and isinstance(user.get("login"), str):
        return user["login"]
    return ""


def is_claim_expired(claim, now=None):
    if claim.get("actor_type") == "human":
        return False
    exp_raw = claim.get("expires_at")
    if exp_raw is None:
        return True
    exp_dt = parse_iso(exp_raw)
    if exp_dt is None:
        return True
    now_dt = now or utc_now()
    return now_dt >= exp_dt


class GitClaimStore:
    """Isolated temp bare git store for race-free atomic CAS on refs/owo/claims/<N>."""

    def __init__(self, explicit_repo):
        self.explicit_repo = explicit_repo
        self.cwd_repo_root = None
        self.current_branch = None
        self.remote_url = None
        self.use_gh_credential = False
        self._tmpdir = None
        self.git_dir = None
        self._empty_tree = None
        self._resolve_remote()

    def _resolve_remote(self):
        override = os.getenv("OWO_CLAIM_REMOTE", "").strip()
        cwd_origin = None
        cwd_branch = None
        top = run_cmd(["git", "rev-parse", "--show-toplevel"])
        if top.returncode == 0:
            self.cwd_repo_root = top.stdout.strip()
            url_proc = run_cmd(["git", "config", "--get", "remote.origin.url"])
            if url_proc.returncode == 0 and url_proc.stdout.strip():
                raw_url = url_proc.stdout.strip()
                # Resolve relative local paths against repo root so temp bare dir finds them.
                if "://" not in raw_url and not raw_url.startswith("git@") and not os.path.isabs(raw_url):
                    candidate = Path(self.cwd_repo_root) / raw_url
                    if candidate.exists():
                        raw_url = str(candidate.resolve())
                cwd_origin = raw_url
            br_proc = run_cmd(["git", "symbolic-ref", "--short", "HEAD"])
            if br_proc.returncode == 0 and br_proc.stdout.strip():
                cwd_branch = br_proc.stdout.strip()

        if override:
            self.remote_url = override
            self.current_branch = cwd_branch
            self.use_gh_credential = override.startswith("https://github.com/")
            return

        if not self.explicit_repo:
            if not cwd_origin:
                raise TicketError(
                    EXIT_TRANSPORT,
                    "not inside a git repository with an 'origin' remote (pass --repo <owner/repo>)",
                )
            self.remote_url = cwd_origin
            self.current_branch = cwd_branch
            return

        if cwd_origin:
            cwd_slug = extract_github_slug(cwd_origin)
            if cwd_slug and cwd_slug.lower() == self.explicit_repo.lower():
                self.remote_url = cwd_origin
                self.current_branch = cwd_branch
                return

        self.remote_url = f"https://github.com/{self.explicit_repo}.git"
        self.use_gh_credential = True
        self.current_branch = None

    def __enter__(self):
        self._tmpdir = tempfile.TemporaryDirectory(prefix="owo-claim-git-")
        self.git_dir = self._tmpdir.name
        init = run_cmd(["git", "init", "--bare", "-q", self.git_dir])
        if init.returncode != 0:
            raise TicketError(EXIT_TRANSPORT, f"git init --bare failed: {init.stderr.strip()}")
        add = self._git("remote", "add", "origin", self.remote_url)
        if add.returncode != 0:
            raise TicketError(EXIT_TRANSPORT, f"git remote add origin failed: {add.stderr.strip()}")
        return self

    def __exit__(self, exc_type, exc, tb):
        if self._tmpdir is not None:
            self._tmpdir.cleanup()
            self._tmpdir = None

    def _git(self, *args, input_text=None, env=None):
        cmd = ["git", "--git-dir", self.git_dir]
        if self.use_gh_credential:
            cmd += ["-c", "credential.helper=", "-c", "credential.helper=!gh auth git-credential"]
        cmd.extend(args)
        return run_cmd(cmd, input_text=input_text, env=env)

    def _empty_tree_oid(self):
        if self._empty_tree is None:
            proc = self._git("hash-object", "-t", "tree", "-w", "/dev/null")
            if proc.returncode != 0:
                raise TicketError(EXIT_TRANSPORT, f"git hash-object failed: {proc.stderr.strip()}")
            self._empty_tree = proc.stdout.strip()
        return self._empty_tree

    def fetch_all_claims(self):
        proc = self._git(
            "fetch",
            "--no-tags",
            "--prune",
            "origin",
            f"+{CLAIM_REF_PREFIX}*:{CLAIM_REF_PREFIX}*",
        )
        if proc.returncode != 0:
            raise TicketError(EXIT_TRANSPORT, f"git fetch claims failed: {proc.stderr.strip()}")
        refs_proc = self._git("for-each-ref", "--format=%(refname) %(objectname)", CLAIM_REF_PREFIX.rstrip("/"))
        if refs_proc.returncode != 0:
            raise TicketError(EXIT_TRANSPORT, f"git for-each-ref failed: {refs_proc.stderr.strip()}")
        claims = {}
        for line in refs_proc.stdout.splitlines():
            if not line.strip():
                continue
            refname, oid = line.split(" ", 1)
            suffix = refname[len(CLAIM_REF_PREFIX):]
            if not ISSUE_RE.fullmatch(suffix):
                continue
            issue_num = int(suffix)
            payload = self.read_payload(oid)
            if payload is not None:
                claims[issue_num] = (oid, payload)
        return claims

    def fetch_claim(self, issue):
        ref = f"{CLAIM_REF_PREFIX}{issue}"
        ls = self._git("ls-remote", "origin", ref)
        if ls.returncode != 0:
            raise TicketError(EXIT_TRANSPORT, f"git ls-remote failed: {ls.stderr.strip()}")
        oid = None
        for line in ls.stdout.splitlines():
            parts = line.split()
            if len(parts) >= 2 and parts[1] == ref:
                oid = parts[0]
                break
        if oid is None:
            return None, None
        fetch = self._git("fetch", "--no-tags", "origin", f"+{ref}:{ref}")
        if fetch.returncode != 0:
            # Handle race where ref disappeared between ls-remote and fetch.
            if "couldn't find remote ref" in fetch.stderr.lower():
                return None, None
            raise TicketError(EXIT_TRANSPORT, f"git fetch {ref} failed: {fetch.stderr.strip()}")
        rev = self._git("rev-parse", "--verify", ref)
        if rev.returncode != 0 or not rev.stdout.strip():
            raise TicketError(EXIT_TRANSPORT, f"git rev-parse {ref} failed: {rev.stderr.strip()}")
        oid = rev.stdout.strip()
        payload = self.read_payload(oid)
        if payload is None:
            raise TicketError(EXIT_TRANSPORT, f"corrupt claim payload at {ref} ({oid})")
        return oid, payload

    def read_payload(self, oid):
        proc = self._git("log", "-1", "--format=%B", oid)
        if proc.returncode != 0:
            return None
        try:
            data = json.loads(proc.stdout.strip())
        except json.JSONDecodeError:
            return None
        return data if isinstance(data, dict) else None

    def ancestor_actors(self, oid):
        proc = self._git("log", "--format=%B%x1e", oid)
        if proc.returncode != 0:
            return set()
        found = set()
        for chunk in proc.stdout.split("\x1e"):
            text = chunk.strip()
            if not text:
                continue
            try:
                data = json.loads(text)
            except json.JSONDecodeError:
                continue
            if isinstance(data, dict) and isinstance(data.get("actor"), str):
                found.add(data["actor"])
        return found

    def create_claim_commit(self, payload, parent_oid=None):
        tree = self._empty_tree_oid()
        body = json.dumps(payload, separators=(",", ":"), sort_keys=False)
        env = dict(os.environ)
        ts = payload["claimed_at"]
        env.update(
            GIT_AUTHOR_NAME="owo-ticket",
            GIT_AUTHOR_EMAIL="owo-ticket@localhost",
            GIT_COMMITTER_NAME="owo-ticket",
            GIT_COMMITTER_EMAIL="owo-ticket@localhost",
            GIT_AUTHOR_DATE=ts,
            GIT_COMMITTER_DATE=ts,
        )
        cmd = ["commit-tree", tree]
        if parent_oid:
            cmd += ["-p", parent_oid]
        cmd += ["-m", body]
        proc = self._git(*cmd, env=env)
        if proc.returncode != 0:
            raise TicketError(EXIT_TRANSPORT, f"git commit-tree failed: {proc.stderr.strip()}")
        return proc.stdout.strip()

    def cas_push(self, issue, new_oid, expected_oid, *, conflict_code=EXIT_CONFLICT):
        ref = f"{CLAIM_REF_PREFIX}{issue}"
        lease = f"--force-with-lease={ref}:{expected_oid or ''}"
        refspec = f"{new_oid}:{ref}" if new_oid else f":{ref}"
        proc = self._git("push", "--porcelain", lease, "origin", refspec)
        if proc.returncode == 0:
            return
        combined = f"{proc.stdout}\n{proc.stderr}".lower()
        porcelain_rejected = any(line.startswith("!\t") for line in proc.stdout.splitlines())
        cas_tokens = (
            "stale info",
            "fetch first",
            "non-fast-forward",
            "cannot lock ref",
            "failed to lock",
            "already exists",
            "atomic push failed",
        )
        if porcelain_rejected and any(tok in combined for tok in cas_tokens):
            raise TicketError(conflict_code, f"CAS conflict on {ref} (modified concurrently)")
        if any(tok in combined for tok in ("stale info", "cannot lock ref", "failed to lock")):
            raise TicketError(conflict_code, f"CAS conflict on {ref} (modified concurrently)")
        detail = (proc.stderr or proc.stdout).strip().splitlines()
        hint = f": {detail[0]}" if detail else ""
        raise TicketError(EXIT_TRANSPORT, f"git push {ref} failed{hint}")

    def find_unmerged_remote_branches(self, issue):
        proc = self._git("ls-remote", "--heads", "origin")
        if proc.returncode != 0:
            raise TicketError(EXIT_TRANSPORT, f"git ls-remote --heads failed: {proc.stderr.strip()}")
        branch_re = re.compile(rf"^[^/]+/0*{issue}(?:-|$)")
        heads = {}
        for line in proc.stdout.splitlines():
            parts = line.split()
            if len(parts) >= 2 and parts[1].startswith("refs/heads/"):
                name = parts[1][len("refs/heads/"):]
                heads[name] = parts[0]
        default_oids = {heads[name] for name in ("main", "master") if name in heads}
        matches = []
        for name, oid in sorted(heads.items()):
            if not branch_re.match(name):
                continue
            if oid in default_oids:
                continue
            if self.cwd_repo_root and self._is_merged_locally(oid, default_oids):
                continue
            matches.append(name)
        return matches

    def _is_merged_locally(self, branch_oid, default_oids):
        for def_oid in default_oids:
            res = run_cmd(["git", "-C", self.cwd_repo_root, "merge-base", "--is-ancestor", branch_oid, def_oid])
            if res.returncode == 0:
                return True
        return False


def find_conflicting_open_prs(root, issue):
    raw = gh_api(f"{root}/pulls?state=open&per_page=100", "--paginate", "--slurp")
    prs = flatten_pages(raw, "open pull requests")
    branch_re = re.compile(rf"^[^/]+/0*{issue}(?:-|$)")
    ref_re = re.compile(rf"(?i)\b(?:refs?|closes?|fixes?|resolves?)\s+#{issue}\b")
    matches = []
    for pr in prs:
        head_ref = (pr.get("head") or {}).get("ref") or ""
        title = pr.get("title") or ""
        body = pr.get("body") or ""
        if branch_re.match(head_ref) or ref_re.search(title) or ref_re.search(body):
            matches.append((pr.get("number"), head_ref))
    return matches


def find_merged_prs(root, issue):
    raw = gh_api(f"{root}/pulls?state=closed&per_page=100", "--paginate", "--slurp")
    prs = flatten_pages(raw, "closed pull requests")
    branch_re = re.compile(rf"^[^/]+/0*{issue}(?:-|$)")
    ref_re = re.compile(rf"(?i)\b(?:refs?|closes?|fixes?|resolves?)\s+#{issue}\b")
    matches = []
    for pr in prs:
        if not pr.get("merged_at"):
            continue
        head_ref = (pr.get("head") or {}).get("ref") or ""
        title = pr.get("title") or ""
        body = pr.get("body") or ""
        if branch_re.match(head_ref) or ref_re.search(title) or ref_re.search(body):
            matches.append(
                {
                    "number": pr.get("number"),
                    "head_ref": head_ref,
                    "merge_commit_sha": pr.get("merge_commit_sha") or "",
                }
            )
    return matches


def format_merged_pr_conflict(issue, merged):
    parts = []
    for row in merged:
        sha = row.get("merge_commit_sha") or "unknown"
        parts.append(f"#{row.get('number')} ({sha})")
    return f"#{issue} has merged PR(s) {', '.join(parts)}; pass --adopt-existing or --force --reason to claim"


def emit_takeover_forensics(issue, existing, open_prs, merged_prs, branches):
    prev_actor = (existing or {}).get("actor") or "-"
    prev_branch = (existing or {}).get("branch") or "-"
    prev_expires = (existing or {}).get("expires_at") or "-"
    open_desc = ",".join(f"#{n}" for n, _ref in open_prs) or "-"
    merged_desc = ",".join(
        f"#{row.get('number')}@{row.get('merge_commit_sha') or 'unknown'}" for row in merged_prs
    ) or "-"
    branch_desc = ",".join(branches) or "-"
    summary = {
        "issue": issue,
        "previous_actor": prev_actor,
        "previous_branch": prev_branch,
        "previous_expires_at": prev_expires,
        "open_prs": [{"number": n, "head_ref": ref} for n, ref in open_prs],
        "merged_prs": merged_prs,
        "remote_branches": branches,
    }
    print(
        "takeover-forensics: "
        f"issue=#{issue} previous_actor={prev_actor} previous_branch={prev_branch} "
        f"previous_expires_at={prev_expires} open_prs={open_desc} "
        f"merged_prs={merged_desc} remote_branches={branch_desc}",
        file=sys.stderr,
    )
    return summary


def get_gh_user():
    data = gh_api("user")
    login = data.get("login") if isinstance(data, dict) else None
    if not isinstance(login, str) or not login:
        raise TicketError(EXIT_TRANSPORT, "missing GitHub user login")
    return login


def get_issue(root, issue):
    row = gh_api(f"{root}/issues/{issue}")
    if not isinstance(row, dict) or "state" not in row:
        raise TicketError(EXIT_TRANSPORT, f"invalid GitHub issue response for #{issue}")
    return row


def gc_closed_claims(store, claims, open_issue_numbers):
    pruned = []
    for issue_num, (oid, _payload) in sorted(claims.items()):
        if issue_num in open_issue_numbers:
            continue
        try:
            store.cas_push(issue_num, None, oid, conflict_code=EXIT_CONFLICT)
            pruned.append(issue_num)
        except TicketError:
            # Best-effort GC: leave untouched if modified concurrently or transport hiccup.
            continue
    return pruned


def format_claim_line(issue_num, payload, *, expired, state="open"):
    status = "closed" if state != "open" else ("expired" if expired else "active")
    exp = payload.get("expires_at") or "indefinite"
    branch = payload.get("branch") or "-"
    driver = payload.get("driver") or "-"
    line = (
        f"#{issue_num} status={status} actor={payload.get('actor')} "
        f"type={payload.get('actor_type')} epoch={payload.get('lease_epoch')} "
        f"expires={exp} gh_user={payload.get('gh_user')} branch={branch} driver={driver}"
    )
    if payload.get("handoff_reason"):
        line += f" handoff_reason={payload.get('handoff_reason')}"
    if payload.get("handoff_check"):
        line += f" handoff_check={payload.get('handoff_check')}"
    if payload.get("handoff_decision"):
        line += f" handoff_decision={payload.get('handoff_decision')}"
    return line


def cmd_survey(args, explicit_repo, root):
    check_local_markdown_tracker(explicit_repo)
    my_actor = resolve_actor()
    login = get_gh_user()
    raw = gh_api(f"{root}/issues?state=open&per_page=100", "--paginate", "--slurp")
    if not isinstance(raw, list) or not raw:
        raise TicketError(EXIT_TRANSPORT, "missing issue pages from GitHub")
    rows = flatten_pages(raw, "open issues")

    review_owed_rows = None
    if args.include_review_owed:
        raw_review = gh_api(
            f"{root}/issues?state=closed&labels=ready-for-human&per_page=100",
            "--paginate",
            "--slurp",
        )
        if not isinstance(raw_review, list) or not raw_review:
            raise TicketError(EXIT_TRANSPORT, "missing closed ready-for-human issue pages from GitHub")
        review_owed_rows = flatten_pages(raw_review, "closed ready-for-human issues")

    now = utc_now()
    with GitClaimStore(explicit_repo) as store:
        claims = store.fetch_all_claims()

    result = {
        "login": login,
        "actor": my_actor,
        "scope": "all" if args.include_others else "authored",
        "issues": [],
        "prs": [],
        # survey stays strictly read-only to match MCP read-only policy; closed-claim GC lives in `who --gc`.
        "pruned_claims": [],
    }
    for row in rows:
        author = issue_author(row)
        if not args.include_others and author != login:
            continue
        assigned = owners(row)
        labels = label_names(row)
        num = row.get("number")
        if isinstance(num, bool) or not isinstance(num, int) or num <= 0:
            raise TicketError(EXIT_TRANSPORT, "invalid issue number in open issues")
        kind = "prs" if "pull_request" in row else "issues"
        claim_info = None
        active_foreign_claim = False
        if kind == "issues" and num in claims:
            _oid, payload = claims[num]
            expired = is_claim_expired(payload, now)
            claim_info = {**payload, "expired": expired}
            if not expired and payload.get("actor") != my_actor:
                active_foreign_claim = True
        blocked = (
            bool(set(assigned) - {login})
            or ("ready-for-human" in labels)
            or active_foreign_claim
        )
        entry = {
            "number": num,
            "title": row.get("title", ""),
            "url": row.get("html_url", ""),
            "author": author,
            "assignees": assigned,
            "labels": labels,
            "blocked": blocked,
        }
        if kind == "issues":
            entry["claim"] = claim_info
        result[kind].append(entry)
    if review_owed_rows is not None:
        review_owed = []
        for row in review_owed_rows:
            if "pull_request" in row:
                continue
            author = issue_author(row)
            if not args.include_others and author != login:
                continue
            num = row.get("number")
            if isinstance(num, bool) or not isinstance(num, int) or num <= 0:
                raise TicketError(EXIT_TRANSPORT, "invalid issue number in closed ready-for-human issues")
            review_owed.append(
                {
                    "number": num,
                    "title": row.get("title", ""),
                    "url": row.get("html_url", ""),
                    "author": author,
                    "assignees": owners(row),
                    "labels": label_names(row),
                    "closed_at": row.get("closed_at"),
                }
            )
        result["review_owed"] = review_owed
    print(json.dumps(result))


def section_nonempty(body, heading):
    lines = body.replace("\r\n", "\n").split("\n")
    collecting = False
    collected = []
    for line in lines:
        if line.startswith("## "):
            if collecting:
                break
            collecting = line.strip() == heading
            continue
        if collecting:
            collected.append(line)
    return any(part.strip() for part in collected)


def cmd_file(args, explicit_repo, flags, root):
    check_local_markdown_tracker(explicit_repo)
    body = args.body
    if args.check_contract:
        missing = [
            heading
            for heading in ("## Outcome", "## Scope", "## Acceptance", "## Evidence")
            if not section_nonempty(body, heading)
        ]
        if missing:
            raise TicketError(
                EXIT_INVALID,
                "file --check-contract requires non-empty " + ", ".join(missing),
            )
    elif "## Acceptance" not in body or "## Verification" not in body:
        print(
            "ticket: hint: body is missing ## Acceptance or ## Verification; pass --check-contract to enforce the ticket contract",
            file=sys.stderr,
        )

    login = get_gh_user()
    if args.idempotency_key:
        key = validate_single_line(args.idempotency_key, "--idempotency-key")
        if not re.fullmatch(r"[A-Za-z0-9._:-]{1,80}", key):
            raise TicketError(EXIT_INVALID, "--idempotency-key must match [A-Za-z0-9._:-]{1,80}")
        marker = f"<!-- owo-idem:{key} -->"
        raw = gh_api(f"{root}/issues?state=open&per_page=100", "--paginate", "--slurp")
        rows = flatten_pages(raw, "open issues")
        for row in rows:
            if "pull_request" in row:
                continue
            author = (row.get("user") or {}).get("login", "")
            if author != login:
                continue
            existing_body = row.get("body") or ""
            if marker not in existing_body:
                continue
            url = row.get("html_url") or ""
            if (row.get("title") or "") == args.title:
                print(url, flush=True)
                return
            raise TicketError(
                EXIT_CONFLICT,
                f"idempotency key {key} already used by #{row.get('number')} with a different title",
            )
        if marker not in body:
            body = body.rstrip() + "\n\n" + marker + "\n"

    url = gh_run("issue", "create", *flags, "--title", args.title, "--body", body, "--assignee", login)
    print(url, flush=True)
    number = url.rsplit("/", 1)[-1]
    if not ISSUE_RE.fullmatch(number):
        raise TicketError(EXIT_TRANSPORT, "could not verify created issue number; inspect GitHub before retrying")
    created = get_issue(root, int(number))
    if (created.get("user") or {}).get("login") != login or owners(created) != [login] or created.get("html_url") != url:
        raise TicketError(EXIT_TRANSPORT, "verify author and assignee on the filed ticket")


def cmd_claim(args, explicit_repo, flags, root):
    issue = validate_issue(args.issue)
    check_local_markdown_tracker(explicit_repo)
    my_actor = resolve_actor(args.actor)
    actor_type = resolve_actor_type(args.human)
    ttl = resolve_ttl(args.ttl, actor_type)
    driver = validate_actor(args.driver, "--driver") if args.driver is not None else None
    if args.force:
        reason = validate_single_line(args.reason, "--reason")
    elif args.reason is not None:
        raise TicketError(EXIT_INVALID, "--reason requires --force")
    else:
        reason = None

    gh_user = get_gh_user()
    row = get_issue(root, issue)
    if "pull_request" in row:
        raise TicketError(EXIT_INVALID, f"#{issue} is a pull request, not an issue")
    if str(row.get("state", "")).lower() != "open":
        raise TicketError(EXIT_INVALID, f"#{issue} is closed")

    labels = label_names(row)
    assigned = owners(row)
    if "ready-for-human" in labels and actor_type != "human" and not args.force:
        raise TicketError(EXIT_CONFLICT, f"#{issue} is labeled ready-for-human (human-owned)")
    foreign_assignees = [u for u in assigned if u != gh_user]
    if foreign_assignees and not args.force:
        raise TicketError(EXIT_CONFLICT, f"#{issue} is assigned to another GitHub user: {', '.join(foreign_assignees)}")

    open_prs = find_conflicting_open_prs(root, issue)
    merged_prs = find_merged_prs(root, issue)
    if not args.adopt_existing and not args.force:
        if open_prs:
            pr_desc = ", ".join(f"#{n} ({ref})" if ref else f"#{n}" for n, ref in open_prs)
            raise TicketError(
                EXIT_CONFLICT,
                f"#{issue} has open PR(s) {pr_desc}; pass --adopt-existing to claim",
            )
        if merged_prs:
            raise TicketError(EXIT_CONFLICT, format_merged_pr_conflict(issue, merged_prs))

    now = utc_now()
    forensics = None
    with GitClaimStore(explicit_repo) as store:
        branches = store.find_unmerged_remote_branches(issue)
        if not args.adopt_existing and not args.force:
            if branches:
                raise TicketError(
                    EXIT_CONFLICT,
                    f"#{issue} has unmerged remote branch(es) {', '.join(branches)}; pass --adopt-existing to claim",
                )

        observed_oid, existing = store.fetch_claim(issue)
        prev_actor = None
        expired_takeover = False
        if existing is None:
            lease_epoch = 1
        elif existing.get("actor") == my_actor:
            prev_actor = my_actor
            base_epoch = int(existing.get("lease_epoch", 1))
            expired_takeover = is_claim_expired(existing, now)
            lease_epoch = base_epoch + 1 if (args.force or expired_takeover) else base_epoch
        else:
            prev_actor = existing.get("actor")
            expired = is_claim_expired(existing, now)
            if not args.force and not expired:
                exp_label = existing.get("expires_at") or "indefinite"
                raise TicketError(
                    EXIT_CONFLICT,
                    f"#{issue} is actively claimed by {prev_actor} "
                    f"({existing.get('actor_type')}, epoch {existing.get('lease_epoch')}, expires {exp_label})",
                )
            expired_takeover = expired
            lease_epoch = int(existing.get("lease_epoch", 1)) + 1

        if args.adopt_existing or args.force or expired_takeover:
            forensics = emit_takeover_forensics(issue, existing, open_prs, merged_prs, branches)

        claimed_at_iso = format_iso(now)
        expires_at_iso = format_iso(now + timedelta(minutes=ttl)) if ttl is not None else None
        payload = {
            "v": 1,
            "issue": issue,
            "actor": my_actor,
            "actor_type": actor_type,
            "driver": driver,
            "lease_epoch": lease_epoch,
            "branch": store.current_branch,
            "claimed_at": claimed_at_iso,
            "expires_at": expires_at_iso,
            "gh_user": gh_user,
        }
        new_oid = store.create_claim_commit(payload, parent_oid=observed_oid)
        store.cas_push(issue, new_oid, observed_oid, conflict_code=EXIT_CONFLICT)

        # Post-CAS GitHub projection with atomic CAS rollback on failure.
        try:
            edit_args = []
            if gh_user not in assigned:
                edit_args += ["--add-assignee", gh_user]
            if args.force:
                for foreign in foreign_assignees:
                    edit_args += ["--remove-assignee", foreign]
                if "ready-for-human" in labels and actor_type == "agent":
                    edit_args += ["--remove-label", "ready-for-human"]
            if not any(lbl.startswith("runbook:") for lbl in labels):
                edit_args += ["--add-label", "runbook:01-plan"]
            if edit_args:
                gh_run("issue", "edit", str(issue), *flags, *edit_args)
            if args.force:
                prev_note = f"`{prev_actor}`" if prev_actor else "none"
                comment = (
                    f"**Force claim takeover** on #{issue} by `{my_actor}` "
                    f"(epoch {lease_epoch}, previous: {prev_note}): {reason}"
                )
                gh_run("issue", "comment", str(issue), *flags, "--body", comment)
        except TicketError as proj_err:
            try:
                store.cas_push(issue, observed_oid, new_oid, conflict_code=EXIT_LOST)
            except TicketError as rb_err:
                raise TicketError(
                    EXIT_TRANSPORT,
                    f"GitHub projection failed ({proj_err.message}) and rollback failed ({rb_err.message})",
                ) from proj_err
            raise TicketError(
                EXIT_TRANSPORT,
                f"GitHub projection failed ({proj_err.message}); rolled back claim ref for #{issue}",
            ) from proj_err

    if args.json:
        out = {**payload, "action": "claim", "status": "claimed", "issue": issue}
        if forensics is not None:
            out["takeover_forensics"] = forensics
        print(json.dumps(out))
        return
    exp_label = expires_at_iso or "indefinite"
    print(f"claimed #{issue} actor={my_actor} type={actor_type} epoch={lease_epoch} expires={exp_label}")


def cmd_handoff(args, explicit_repo, root):
    issue = validate_issue(args.issue)
    check_local_markdown_tracker(explicit_repo)
    driver = validate_actor(args.driver, "--driver")
    to_actor = validate_actor(args.to, "--to")
    reason = validate_single_line(args.reason, "--reason")
    check = None
    if args.check is not None or args.verify_cmd is not None:
        if args.check is not None and args.verify_cmd is not None and args.check != args.verify_cmd:
            raise TicketError(EXIT_INVALID, "--check and --verify-cmd must match when both are set")
        check = validate_single_line(args.check or args.verify_cmd, "--check")
    decision = None
    if args.decision is not None or args.summary is not None:
        if args.decision is not None and args.summary is not None and args.decision != args.summary:
            raise TicketError(EXIT_INVALID, "--decision and --summary must match when both are set")
        decision = validate_single_line(args.decision or args.summary, "--decision")
    ttl = resolve_ttl(args.ttl, "agent")
    caller_actor = resolve_actor(args.actor) if args.actor is not None else None

    row = get_issue(root, issue)
    if "pull_request" in row:
        raise TicketError(EXIT_INVALID, f"#{issue} is a pull request, not an issue")
    if str(row.get("state", "")).lower() != "open":
        raise TicketError(EXIT_INVALID, f"#{issue} is closed")

    now = utc_now()
    with GitClaimStore(explicit_repo) as store:
        observed_oid, existing = store.fetch_claim(issue)
        if existing is None:
            raise TicketError(EXIT_LOST, f"#{issue} has no active claim to hand off")
        if existing.get("actor_type") == "human":
            raise TicketError(EXIT_CONFLICT, f"#{issue} is claimed by a human ({existing.get('actor')}); use --force on claim")
        recorded_driver = existing.get("driver")
        has_driver = isinstance(recorded_driver, str) and bool(recorded_driver.strip())
        current_actor = existing.get("actor")
        if not isinstance(current_actor, str) or not current_actor.strip():
            raise TicketError(EXIT_TRANSPORT, f"corrupt claim payload for #{issue}: missing actor")
        raw_epoch = existing.get("lease_epoch", 1)
        if isinstance(raw_epoch, bool) or not isinstance(raw_epoch, int) or raw_epoch < 1:
            raise TicketError(EXIT_TRANSPORT, f"corrupt claim payload for #{issue}: invalid lease_epoch")
        authorized = (
            (has_driver and recorded_driver == driver)
            or current_actor == driver
            or (caller_actor is not None and current_actor == caller_actor)
        )
        if not authorized:
            if not has_driver:
                raise TicketError(
                    EXIT_CONFLICT,
                    f"#{issue} has no recorded driver (claimed by '{current_actor}'); "
                    "only the current owner may hand it off, or use claim --force --reason",
                )
            raise TicketError(
                EXIT_CONFLICT,
                f"#{issue} is managed by driver '{recorded_driver}', not '{driver}'",
            )
        if is_claim_expired(existing, now):
            raise TicketError(
                EXIT_LOST,
                f"claim lost: lease on #{issue} expired at {existing.get('expires_at')}; re-claim first",
            )
        new_epoch = raw_epoch + 1
        claimed_at_iso = format_iso(now)
        expires_at_iso = format_iso(now + timedelta(minutes=ttl))
        payload = {
            "v": 1,
            "issue": issue,
            "actor": to_actor,
            "actor_type": "agent",
            "driver": driver,
            "lease_epoch": new_epoch,
            "branch": existing.get("branch"),
            "claimed_at": claimed_at_iso,
            "expires_at": expires_at_iso,
            "gh_user": existing.get("gh_user"),
            "handoff_reason": reason,
        }
        if check:
            payload["handoff_check"] = check
        if decision:
            payload["handoff_decision"] = decision
        new_oid = store.create_claim_commit(payload, parent_oid=observed_oid)
        store.cas_push(issue, new_oid, observed_oid, conflict_code=EXIT_LOST)

    if args.json:
        print(
            json.dumps(
                {
                    **payload,
                    "action": "handoff",
                    "status": "handed_off",
                    "from_actor": current_actor,
                    "to_actor": to_actor,
                    "issue": issue,
                }
            )
        )
        return
    print(
        f"handed off #{issue} from={current_actor} to={to_actor} "
        f"driver={driver} epoch={new_epoch} expires={expires_at_iso}"
    )


def cmd_renew(args, explicit_repo):
    issue = validate_issue(args.issue)
    check_local_markdown_tracker(explicit_repo)
    my_actor = resolve_actor(args.actor)
    ttl = resolve_ttl(args.ttl, "agent") if args.ttl is not None else resolve_ttl(None, "agent")

    now = utc_now()
    with GitClaimStore(explicit_repo) as store:
        observed_oid, existing = store.fetch_claim(issue)
        if existing is None:
            raise TicketError(EXIT_LOST, f"claim lost: #{issue} is unclaimed")
        if existing.get("actor") != my_actor:
            raise TicketError(
                EXIT_LOST,
                f"claim lost: #{issue} is now owned by {existing.get('actor')} (epoch {existing.get('lease_epoch')})",
            )
        if existing.get("actor_type") == "human":
            if args.json:
                print(json.dumps({**existing, "action": "renew", "status": "renewed", "issue": issue}))
                return
            print(f"renewed #{issue} actor={my_actor} epoch={existing.get('lease_epoch')} expires=indefinite")
            return
        if is_claim_expired(existing, now):
            raise TicketError(
                EXIT_LOST,
                f"claim lost: lease on #{issue} expired at {existing.get('expires_at')}; re-claim first",
            )
        expires_at_iso = format_iso(now + timedelta(minutes=ttl))
        payload = {**existing, "expires_at": expires_at_iso}
        new_oid = store.create_claim_commit(payload, parent_oid=observed_oid)
        store.cas_push(issue, new_oid, observed_oid, conflict_code=EXIT_LOST)

    if args.json:
        print(json.dumps({**payload, "action": "renew", "status": "renewed", "issue": issue}))
        return
    print(f"renewed #{issue} actor={my_actor} epoch={existing.get('lease_epoch')} expires={expires_at_iso}")


def cmd_release(args, explicit_repo, flags):
    issue = validate_issue(args.issue)
    check_local_markdown_tracker(explicit_repo)
    my_actor = resolve_actor(args.actor)
    if args.force:
        reason = validate_single_line(args.reason, "--reason")
    elif args.reason is not None:
        raise TicketError(EXIT_INVALID, "--reason requires --force")
    else:
        reason = None

    with GitClaimStore(explicit_repo) as store:
        observed_oid, existing = store.fetch_claim(issue)
        owner_actor = existing.get("actor") if existing is not None else None
        if args.if_owned and (existing is None or (not args.force and owner_actor != my_actor)):
            if args.json:
                print(
                    json.dumps(
                        {
                            "action": "release",
                            "status": "noop",
                            "issue": issue,
                            "actor": my_actor,
                            "actor_type": None,
                            "driver": None,
                            "lease_epoch": None,
                            "expires_at": None,
                            "branch": None,
                        }
                    )
                )
            return
        if existing is None:
            if args.force:
                raise TicketError(EXIT_NOT_FOUND, f"#{issue} is not claimed")
            raise TicketError(EXIT_LOST, f"claim lost: #{issue} is already unclaimed")
        if not args.force and owner_actor != my_actor:
            raise TicketError(
                EXIT_LOST,
                f"claim lost: #{issue} is owned by {owner_actor} (epoch {existing.get('lease_epoch')})",
            )
        store.cas_push(issue, None, observed_oid, conflict_code=EXIT_LOST)

    if args.force:
        comment = (
            f"**Force claim release** on #{issue} by `{my_actor}` "
            f"(released `{owner_actor}`, epoch {existing.get('lease_epoch')}): {reason}"
        )
        gh_run("issue", "comment", str(issue), *flags, "--body", comment)

    if args.json:
        print(
            json.dumps(
                {
                    **existing,
                    "action": "release",
                    "status": "released",
                    "issue": issue,
                    "released_by": my_actor,
                    "forced": bool(args.force),
                }
            )
        )
        return
    print(f"released #{issue} actor={owner_actor} epoch={existing.get('lease_epoch')}")


def cmd_verify(args, explicit_repo, root):
    issue = validate_issue(args.issue)
    check_local_markdown_tracker(explicit_repo)
    my_actor = resolve_actor(args.actor)
    ttl = resolve_ttl(args.ttl, "agent") if args.renew else None

    now = utc_now()
    verified_payload = None
    renewed_claim = False
    with GitClaimStore(explicit_repo) as store:
        observed_oid, existing = store.fetch_claim(issue)
        if existing is None:
            if args.allow_closed_unclaimed:
                row = get_issue(root, issue)
                if str(row.get("state", "")).lower() == "closed":
                    if args.json:
                        print(
                            json.dumps(
                                {
                                    "action": "verify",
                                    "status": "closed_unclaimed",
                                    "issue": issue,
                                    "actor": None,
                                    "actor_type": None,
                                    "driver": None,
                                    "lease_epoch": None,
                                    "expires_at": None,
                                    "branch": None,
                                }
                            )
                        )
                        return
                    print(f"verify OK #{issue} (closed, unclaimed)")
                    return
            raise TicketError(EXIT_CONFLICT, f"#{issue} is unclaimed; run 'ticket.sh claim {issue}' first")

        owner_actor = existing.get("actor")
        if owner_actor != my_actor:
            ancestors = store.ancestor_actors(observed_oid)
            if my_actor in ancestors:
                raise TicketError(
                    EXIT_LOST,
                    f"claim lost: #{issue} was fenced to {owner_actor} (epoch {existing.get('lease_epoch')})",
                )
            raise TicketError(
                EXIT_CONFLICT,
                f"#{issue} is claimed by {owner_actor} (epoch {existing.get('lease_epoch')})",
            )

        if is_claim_expired(existing, now):
            raise TicketError(
                EXIT_LOST,
                f"claim lost: lease on #{issue} expired at {existing.get('expires_at')}",
            )

        gh_user = get_gh_user()
        row = get_issue(root, issue)
        if "pull_request" in row:
            raise TicketError(EXIT_INVALID, f"#{issue} is a pull request, not an issue")
        state = str(row.get("state", "")).lower()
        if state != "open" and not args.allow_closed_unclaimed:
            raise TicketError(EXIT_INVALID, f"#{issue} is closed")
        foreign = [u for u in owners(row) if u != gh_user]
        if foreign:
            raise TicketError(EXIT_LOST, f"claim lost: #{issue} was reassigned on GitHub to {', '.join(foreign)}")

        verified_payload = existing
        if args.renew and existing.get("actor_type") == "agent":
            expires_at_iso = format_iso(now + timedelta(minutes=ttl))
            payload = {**existing, "expires_at": expires_at_iso}
            new_oid = store.create_claim_commit(payload, parent_oid=observed_oid)
            store.cas_push(issue, new_oid, observed_oid, conflict_code=EXIT_LOST)
            verified_payload = payload
            renewed_claim = True

    if args.json:
        print(
            json.dumps(
                {
                    **verified_payload,
                    "action": "verify",
                    "status": "ok",
                    "renewed": renewed_claim,
                    "issue": issue,
                }
            )
        )
        return
    print(f"verify OK #{issue} actor={my_actor} epoch={verified_payload.get('lease_epoch')}")


def cmd_who(args, explicit_repo, root):
    target_issue = validate_issue(args.issue) if args.issue is not None else None
    check_local_markdown_tracker(explicit_repo)
    now = utc_now()

    with GitClaimStore(explicit_repo) as store:
        claims = store.fetch_all_claims()
        if target_issue is not None:
            if target_issue not in claims:
                if args.json:
                    print(json.dumps({"issue": target_issue, "claimed": False}))
                else:
                    print(f"#{target_issue} unclaimed")
                raise TicketError(EXIT_NOT_FOUND, "")
            oid, payload = claims[target_issue]
            expired = is_claim_expired(payload, now)
            state = "open"
            if args.gc:
                row = get_issue(root, target_issue)
                state = str(row.get("state", "open")).lower()
                if state != "open":
                    store.cas_push(target_issue, None, oid, conflict_code=EXIT_CONFLICT)
                    if args.json:
                        print(json.dumps({"issue": target_issue, "claimed": False, "pruned": True}))
                    else:
                        print(f"#{target_issue} pruned (closed)")
                    return
            if args.json:
                print(json.dumps({"issue": target_issue, "claimed": True, "expired": expired, **payload}))
            else:
                print(format_claim_line(target_issue, payload, expired=expired, state=state))
            return

        raw = gh_api(f"{root}/issues?state=open&per_page=100", "--paginate", "--slurp")
        rows = flatten_pages(raw, "open issues")
        open_issue_nums = {
            row["number"] for row in rows if "pull_request" not in row and isinstance(row.get("number"), int)
        }
        pruned = gc_closed_claims(store, claims, open_issue_nums) if args.gc else []

    entries = []
    for num, (_oid, payload) in sorted(claims.items()):
        if num in pruned:
            continue
        state = "open" if num in open_issue_nums else "closed"
        expired = is_claim_expired(payload, now)
        entries.append({"issue": num, "state": state, "expired": expired, **payload})

    if args.json:
        print(json.dumps({"claims": entries, "pruned_claims": pruned}))
        return
    if not entries and not pruned:
        print("no active claims")
        return
    for item in entries:
        print(format_claim_line(item["issue"], item, expired=item["expired"], state=item["state"]))
    if pruned:
        print(f"pruned closed claims: {', '.join(f'#{n}' for n in pruned)}")


def build_parser():
    parser = argparse.ArgumentParser(prog="ticket.sh", add_help=True)
    sub = parser.add_subparsers(dest="command", required=True)

    p_check = sub.add_parser("check-tracker")
    p_check.add_argument("--repo", default=None)

    p_survey = sub.add_parser("survey")
    p_survey.add_argument("--include-others", action="store_true")
    p_survey.add_argument("--include-review-owed", action="store_true")
    p_survey.add_argument("--repo", default=None)

    p_file = sub.add_parser("file")
    p_file.add_argument("--title", required=True)
    p_file.add_argument("--body", required=True)
    p_file.add_argument("--check-contract", action="store_true")
    p_file.add_argument("--idempotency-key", default=None)
    p_file.add_argument("--repo", default=None)

    p_claim = sub.add_parser("claim")
    p_claim.add_argument("issue")
    p_claim.add_argument("--ttl", default=None)
    p_claim.add_argument("--human", action="store_true")
    p_claim.add_argument("--actor", default=None)
    p_claim.add_argument("--driver", default=None)
    p_claim.add_argument("--force", action="store_true")
    p_claim.add_argument("--reason", default=None)
    p_claim.add_argument("--adopt-existing", action="store_true")
    p_claim.add_argument("--json", action="store_true")
    p_claim.add_argument("--repo", default=None)

    p_handoff = sub.add_parser("handoff")
    p_handoff.add_argument("issue")
    p_handoff.add_argument("--driver", required=True)
    p_handoff.add_argument("--to", required=True)
    p_handoff.add_argument("--reason", required=True)
    p_handoff.add_argument("--check", default=None)
    p_handoff.add_argument("--decision", default=None)
    p_handoff.add_argument("--summary", default=None)
    p_handoff.add_argument("--verify-cmd", default=None)
    p_handoff.add_argument("--ttl", default=None)
    p_handoff.add_argument("--actor", default=None)
    p_handoff.add_argument("--json", action="store_true")
    p_handoff.add_argument("--repo", default=None)

    p_renew = sub.add_parser("renew")
    p_renew.add_argument("issue")
    p_renew.add_argument("--ttl", default=None)
    p_renew.add_argument("--actor", default=None)
    p_renew.add_argument("--json", action="store_true")
    p_renew.add_argument("--repo", default=None)

    p_release = sub.add_parser("release")
    p_release.add_argument("issue")
    p_release.add_argument("--actor", default=None)
    p_release.add_argument("--force", action="store_true")
    p_release.add_argument("--reason", default=None)
    p_release.add_argument("--if-owned", action="store_true")
    p_release.add_argument("--json", action="store_true")
    p_release.add_argument("--repo", default=None)

    p_verify = sub.add_parser("verify")
    p_verify.add_argument("issue")
    p_verify.add_argument("--actor", default=None)
    p_verify.add_argument("--ttl", default=None)
    p_verify.add_argument("--renew", action="store_true")
    p_verify.add_argument("--allow-closed-unclaimed", action="store_true")
    p_verify.add_argument("--json", action="store_true")
    p_verify.add_argument("--repo", default=None)

    p_who = sub.add_parser("who")
    p_who.add_argument("issue", nargs="?", default=None)
    p_who.add_argument("--gc", action="store_true")
    p_who.add_argument("--json", action="store_true")
    p_who.add_argument("--repo", default=None)

    return parser


def main():
    parser = build_parser()
    args = parser.parse_args()

    explicit_repo = None
    if args.repo is not None and args.repo != "{owner}/{repo}":
        explicit_repo = validate_repo(args.repo)
    flags = ["-R", explicit_repo] if explicit_repo else []
    root = f"repos/{explicit_repo or '{owner}/{repo}'}"

    if args.command == "check-tracker":
        check_local_markdown_tracker(explicit_repo)
        return
    if args.command == "survey":
        cmd_survey(args, explicit_repo, root)
    elif args.command == "file":
        cmd_file(args, explicit_repo, flags, root)
    elif args.command == "claim":
        cmd_claim(args, explicit_repo, flags, root)
    elif args.command == "handoff":
        cmd_handoff(args, explicit_repo, root)
    elif args.command == "renew":
        cmd_renew(args, explicit_repo)
    elif args.command == "release":
        cmd_release(args, explicit_repo, flags)
    elif args.command == "verify":
        cmd_verify(args, explicit_repo, root)
    elif args.command == "who":
        cmd_who(args, explicit_repo, root)


if __name__ == "__main__":
    try:
        main()
    except TicketError as err:
        if err.message:
            print(f"ticket: {err.message}", file=sys.stderr)
        sys.exit(err.code)
    except SystemExit:
        raise
    except (ValueError, KeyError, TypeError, OSError) as err:
        print(f"ticket: {err}", file=sys.stderr)
        sys.exit(EXIT_INVALID)

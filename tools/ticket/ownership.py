"""Author scope, verified filing and exclusive, per-run ticket ownership."""
import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import uuid


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def gh(*args, payload=None):
    return subprocess.run(["gh", *args], check=True, text=True, stdout=subprocess.PIPE,
                          input=json.dumps(payload) if payload else None).stdout.strip()


def api(*args, **kwargs):
    return json.loads(gh("api", *args, **kwargs))


def owners(row):
    return [person["login"] for person in row["assignees"]]


def survey(root, login, wide):
    pages = api(root + "/issues?state=open&per_page=100", "--paginate", "--slurp")
    require(isinstance(pages, list) and pages, "missing issue pages")
    result = {"login": login, "scope": "all" if wide else "authored", "issues": [], "prs": []}
    for page in pages:
        require(isinstance(page, list), "invalid issue page")
        for row in page:
            author = row["user"]["login"]
            if not wide and author != login:
                continue
            assigned = owners(row)
            labels = [entry["name"] for entry in row["labels"]]
            kind = "prs" if "pull_request" in row else "issues"
            result[kind].append(dict(number=row["number"], title=row["title"], url=row["html_url"],
                                     author=author, assignees=assigned, labels=labels,
                                     blocked=bool(set(assigned) - {login}) or
                                     any(label.startswith("owo-claim-") for label in labels)))
    print(json.dumps(result))


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("survey", "file", "claim", "verify", "release", "run-id"):
        sub = commands.add_parser(name)
        sub.add_argument("--repo", default="{owner}/{repo}")
        if name in ("survey", "claim"):
            sub.add_argument("--include-others", action="store_true")
        if name in ("claim", "verify", "release"):
            sub.add_argument("issue")
        if name == "file":
            sub.add_argument("--title", required=True)
            sub.add_argument("--body", required=True)
    args = parser.parse_args()
    if args.command == "run-id":
        print(uuid.uuid4().hex)
        return
    repo = args.repo
    explicit = repo != "{owner}/{repo}"
    if explicit:
        require(re.fullmatch(r"[\w][\w.-]*/[\w][\w.-]*", repo) and ".." not in repo, "invalid --repo")
    flags = ["-R", repo] if explicit else []
    root = "repos/" + repo
    if hasattr(args, "issue"):
        require(re.fullmatch("[1-9][0-9]*", args.issue), "issue must be a positive integer")
    login = api("user")["login"]
    require(isinstance(login, str) and login, "missing GitHub identity")
    if args.command == "survey":
        survey(root, login, args.include_others)
        return
    if args.command == "file":
        url = gh("issue", "create", *flags, "--title", args.title, "--body", args.body,
                 "--assignee", login)
        print(url, flush=True)
        number = url.rsplit("/", 1)[-1]
        require(number.isdecimal(), "check issue creation before retrying")
        created = api(root + "/issues/" + number)
        require(created["user"]["login"] == login and owners(created) == [login] and
                created["html_url"] == url, "verify author and assignee on the filed ticket")
        return

    run = os.getenv("OWO_TICKET_RUN", "")
    require(re.fullmatch("[a-f0-9]{32}", run), "set OWO_TICKET_RUN with ticket.sh run-id")
    marker = login + ":" + hashlib.sha256(run.encode()).hexdigest()[:48]
    label = "owo-claim-" + args.issue
    if args.command == "release":
        lock = api(root + "/labels/" + label)
        require(lock["description"] == marker, "another run owns the claim")
        # Delete that immutable node only. A delayed release cannot remove its successor.
        response = api("graphql", "-f", "query=mutation($id:ID!){deleteLabel(input:{id:$id}){clientMutationId}}",
                       "-f", "id=" + lock["node_id"])
        require(not response.get("errors") and response["data"]["deleteLabel"] is not None,
                "claim release unconfirmed")
        return

    def read():
        row = api(root + "/issues/" + args.issue)
        require("pull_request" not in row and row["state"] == "open", "expected an open issue")
        require(owners(row) in ([], [login]), "assigned to someone else")
        return row

    row = read()
    if args.command == "claim":
        require(args.include_others or row["user"]["login"] == login, "different author")
        # GitHub's create-only unique name is the arbitration point, even across machines.
        api(root + "/labels", "-X", "POST", "--input", "-",
            payload={"name": label, "description": marker, "color": "d4c5f9"})
        row = read()
        add = ["--add-label", label]
        if not any(item["name"].startswith("runbook:") for item in row["labels"]):
            add += ["--add-label", "runbook:01-plan"]
        gh("issue", "edit", args.issue, *flags, "--add-assignee", login, *add)
        row = read()
    require(owners(row) == [login] and any(item["name"] == label and item["description"] == marker
                                          for item in row["labels"]), "not owned by this run")
    print(f"{args.command} OK #{args.issue} @{login}")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, TypeError, OSError, subprocess.CalledProcessError) as error:
        reason = "GitHub command failed" if isinstance(error, subprocess.CalledProcessError) else str(error)
        print(f"ticket: {reason}. Stop and inspect GitHub before retrying.", file=sys.stderr)
        sys.exit(2)

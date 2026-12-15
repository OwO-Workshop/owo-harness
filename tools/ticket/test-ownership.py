"""Offline GitHub fixtures for ticket ownership and exclusive claims."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
RUN = "a" * 32
OTHER = "b" * 32


def marker(run):
    return "me:" + hashlib.sha256(run.encode()).hexdigest()[:48]


def fixture(args):
    # A real exclusive file creation models GitHub's unique repository label.
    path = Path("claim.json")
    if os.getenv("PRECLAIM"):
        num = args[1].split("-")[-1] if "/labels/" in args[1] else args[1].split("/")[-1]
        claim = {"name": "owo-claim-" + num, "node_id": "L_old", "description": marker(RUN)}
    else:
        claim = json.loads(path.read_text()) if path.exists() else None
    labels = [claim] if claim else []
    assignees = [{"login": name} for name in os.getenv("OWNERS", "me").split()]
    row = dict(number=78, state="open", user={"login": "me"}, title="Example",
               assignees=assignees, labels=labels, html_url="https://github.com/o/r/issues/78")
    endpoint = args[1] if len(args) > 1 else ""
    if endpoint == "user":
        return {"login": "me"}
    if endpoint.endswith("/issues?state=open&per_page=100"):
        if os.getenv("EMPTY_RESPONSE"):
            return []
        return [[row, dict(row, number=80, user={"login": "other"})],
                [dict(row, number=81, pull_request={}),
                 dict(row, number=82, pull_request={}, user={"login": "other"})]]
    if "/issues/" in endpoint:
        row["number"] = int(endpoint.rsplit("/", 1)[1])
        if os.getenv("FOREIGN"):
            row["user"]["login"] = "them"
        return row
    if endpoint.endswith("/labels"):
        assert "--input" in args
        data = json.load(sys.stdin)
        with path.open("x") as f:
            json.dump(dict(data, node_id="L_1"), f)
        return data
    if "/labels/owo-claim-" in endpoint:
        return claim
    if endpoint == "graphql":
        assert "deleteLabel" in str(args) and claim["node_id"] in str(args)
        if not os.getenv("PRECLAIM"):
            path.unlink()
        return {"data": {"deleteLabel": {"clientMutationId": None}}}
    if endpoint == "create":
        assert args[args.index("--assignee") + 1] == "me"
        print(row["html_url"])
        sys.exit()
    if endpoint == "edit":
        sys.exit()
    raise AssertionError(args)


def tests():
    with tempfile.TemporaryDirectory() as tmp:
        os.chdir(tmp)
        gh = Path("gh")
        gh.write_text(f'#!/bin/sh\nexec python3 "{__file__}" fake "$@"\n')
        gh.chmod(0o755)
        os.environ["PATH"] = tmp + ":" + os.environ["PATH"]

        def start(*args, run=RUN, **extra):
            return subprocess.Popen(["bash", HERE / "ticket.sh", *args, "--repo", "o/r"],
                                    env={**os.environ, "PRECLAIM": "", "OWO_TICKET_RUN": run, **extra},
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

        def check(*args, rc=0, **extra):
            proc = start(*args, **extra)
            out, err = proc.communicate()
            assert proc.returncode == rc, (args, proc.returncode, err)
            return out

        check("survey", EMPTY_RESPONSE="1", rc=2)
        mine = json.loads(check("survey", OWNERS="them"))
        assert [item["number"] for item in mine["issues"]] == [78]
        assert [item["number"] for item in mine["prs"]] == [81]
        assert mine["issues"][0]["blocked"]
        wide = json.loads(check("survey", "--include-others"))
        assert len(wide["issues"]) == len(wide["prs"]) == 2
        check("file", "--title", "one", "--body", "details")
        check("file", "--title", "two", "--body", "details", OWNERS="", rc=2)
        for opts in ({"OWNERS": "them"}, {"OWNERS": "me them"}, {"FOREIGN": "1"}, {"run": ""}):
            check("claim", "78", rc=2, **opts)
            assert not Path("claim.json").exists()
        racers = [start("claim", "78", run=r) for r in (RUN, OTHER)]
        for proc in racers:
            proc.communicate()
        assert sorted(p.returncode for p in racers) == [0, 2]
        winner, loser = (RUN, OTHER) if racers[0].returncode == 0 else (OTHER, RUN)
        assert winner not in Path("claim.json").read_text()
        check("verify", "78", run=loser, rc=2)
        check("verify", "78", run=winner, OWNERS="other", rc=2)
        check("release", "78", run=loser, rc=2)
        check("release", "78", run=winner)
        check("claim", "78", run=loser)
        check("verify", "78", run=winner, rc=2)
        check("release", "78", run=loser)
        check("claim", "78", "--include-others", FOREIGN="1")
        check("release", "78")
        print("ownership checks passed")


if __name__ == "__main__":
    if sys.argv[1:2] == ["fake"]:
        print(json.dumps(fixture(sys.argv[2:])))
    else:
        tests()

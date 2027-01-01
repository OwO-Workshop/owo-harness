#!/usr/bin/env python3
"""Zero-dep Python 3.9 stateful PBT for tools/ticket/ownership.py."""

import contextlib
from datetime import datetime, timedelta, timezone
import io
import json
import os
import random
import subprocess
import tempfile
import unittest
from unittest import mock

import ownership

ACTORS = ("wrk-a@host/00000001", "wrk-b@host/00000002")
DRIVERS = (None, "drv-1@host/00000010", "drv-2@host/00000020")
ISSUES = (78, 79)
PARSER = ownership.build_parser()
SHRINK_EXCS = (AssertionError, TypeError, KeyError, ValueError, subprocess.CalledProcessError)


def shrink_trace(ops, fails):
    """Deterministically shrinks a failing op sequence via prefix search + single-drop."""
    best = list(ops)
    lo, hi = 1, len(best)
    while lo < hi:
        mid = (lo + hi) // 2
        if fails(best[:mid]):
            hi = mid
        else:
            lo = mid + 1
    best = best[:lo]
    changed = True
    while changed and len(best) > 1:
        changed = False
        for i in range(len(best)):
            cand = best[:i] + best[i + 1 :]
            if fails(cand):
                best = cand
                changed = True
                break
    return best


class SimHarness:
    """Real local bare Git origin + virtual clock + in-memory GitHub seam."""

    def __init__(self):
        self._tmp = tempfile.TemporaryDirectory(prefix="owo-pbt-")
        self.bare = os.path.join(self._tmp.name, "origin.git")
        subprocess.run(["git", "init", "--bare", "-q", self.bare], check=True)
        self.now = datetime(2027, 1, 1, 0, 0, 0, tzinfo=timezone.utc)
        self.issues = {
            n: {"number": n, "state": "open", "is_pr": False, "labels": ["runbook:02-workspace"]}
            for n in ISSUES
        }
        self.review_queries = 0
        self.gh_comments = 0

    def close(self):
        self._tmp.cleanup()

    def remote_refs(self):
        out = subprocess.check_output(
            ["git", "--git-dir", self.bare, "for-each-ref", "--format=%(refname) %(objectname)", "refs/owo/claims"],
            text=True,
        )
        return dict(line.split(" ", 1) for line in out.splitlines() if line.strip())

    def read_claim(self, num):
        out = subprocess.check_output(
            ["git", "--git-dir", self.bare, "log", "-1", "--format=%B", f"refs/owo/claims/{num}"],
            text=True,
        )
        return json.loads(out)

    def _row(self, item):
        row = {
            "number": item["number"], "state": item["state"], "title": f"Issue {item['number']}",
            "html_url": f"https://github.com/o/r/issues/{item['number']}", "user": {"login": "me"},
            "assignees": [{"login": "me"}], "labels": [{"name": lbl} for lbl in item["labels"]],
        }
        if item["is_pr"]:
            row["pull_request"] = {}
        return row

    def _gh_api(self, *args, payload=None):
        path = args[0]
        if path == "user":
            return {"login": "me"}
        if "pulls?state=" in path:
            return [[]]
        if "issues?state=open&per_page=100" in path and "--paginate" in args and "--slurp" in args:
            return [[self._row(v) for v in self.issues.values() if v["state"] == "open"]]
        if "issues?state=closed&labels=ready-for-human&per_page=100" in path and "--paginate" in args and "--slurp" in args:
            self.review_queries += 1
            rows = [self._row(v) for v in self.issues.values() if v["state"] == "closed" and "ready-for-human" in v["labels"]]
            return [rows]
        if "/issues/" in path:
            return self._row(self.issues[int(path.rsplit("/", 1)[1])])
        raise AssertionError(f"unexpected gh_api: {args}")

    def _gh_run(self, *args, payload=None):
        if args[:2] == ("issue", "comment"):
            self.gh_comments += 1
        return ""

    def _dispatch(self, op):
        kind = op[0]
        if kind == "claim":
            _, num, actor, drv, ttl, human = op
            argv = ["claim", str(num), "--actor", actor, "--repo", "o/r"]
            if human:
                argv.append("--human")
            else:
                argv += ["--ttl", str(ttl)]
            if drv is not None:
                argv += ["--driver", drv]
            ownership.cmd_claim(PARSER.parse_args(argv), "o/r", ["-R", "o/r"], "repos/o/r")
        elif kind == "handoff":
            _, num, drv, to_act, caller = op
            argv = ["handoff", str(num), "--driver", drv, "--to", to_act, "--reason", "x", "--ttl", "60", "--repo", "o/r"]
            if caller is not None:
                argv += ["--actor", caller]
            ownership.cmd_handoff(PARSER.parse_args(argv), "o/r", "repos/o/r")
        elif kind == "renew":
            ownership.cmd_renew(PARSER.parse_args(["renew", str(op[1]), "--actor", op[2], "--ttl", str(op[3]), "--repo", "o/r"]), "o/r")
        elif kind == "release":
            ownership.cmd_release(PARSER.parse_args(["release", str(op[1]), "--actor", op[2], "--repo", "o/r"]), "o/r", ["-R", "o/r"])
        elif kind == "verify":
            ownership.cmd_verify(PARSER.parse_args(["verify", str(op[1]), "--actor", op[2], "--repo", "o/r"]), "o/r", "repos/o/r")
        elif kind == "survey":
            argv = ["survey", "--repo", "o/r"] + (["--include-review-owed"] if op[1] else [])
            ownership.cmd_survey(PARSER.parse_args(argv), "o/r", "repos/o/r")
        elif kind == "who_gc":
            ownership.cmd_who(PARSER.parse_args(["who", "--gc", "--repo", "o/r"]), "o/r", "repos/o/r")

    def run_trace(self, ops, w=None):
        model = {n: None for n in ISSUES}
        ancestors = {n: set() for n in ISSUES}
        witnesses = w if w is not None else {}

        def hit(name):
            witnesses[name] = witnesses.get(name, 0) + 1

        def expired(claim):
            return claim is not None and claim["exp"] is not None and self.now >= claim["exp"]

        env = {**os.environ, "OWO_CLAIM_REMOTE": self.bare, "OWO_ACTOR": ACTORS[0]}
        env.pop("OWO_ACTOR_TYPE", None)
        with mock.patch.dict(os.environ, env, clear=True), \
             mock.patch.object(ownership, "utc_now", side_effect=lambda: self.now), \
             mock.patch.object(ownership, "gh_api", side_effect=self._gh_api), \
             mock.patch.object(ownership, "gh_run", side_effect=self._gh_run):
            for idx, op in enumerate(ops):
                kind = op[0]
                if kind == "advance":
                    self.now += timedelta(minutes=op[1])
                    continue
                if kind in ("close", "reopen"):
                    closed = kind == "close"
                    self.issues[op[1]]["state"] = "closed" if closed else "open"
                    self.issues[op[1]]["labels"] = ["ready-for-human"] if closed else ["runbook:02-workspace"]
                    continue
                if kind == "toggle_pr":
                    self.issues[op[1]]["is_pr"] = op[2]
                    continue

                refs0, comments0, revq0 = self.remote_refs(), self.gh_comments, self.review_queries
                out, err_buf, rc, msg = io.StringIO(), io.StringIO(), ownership.EXIT_OK, ""
                try:
                    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err_buf):
                        self._dispatch(op)
                except ownership.TicketError as err:
                    rc, msg = err.code, err.message

                refs1 = self.remote_refs()
                ctx = f"step {idx} op={op} rc={rc} msg={msg!r}"
                if kind == "claim":
                    _, num, actor, drv, ttl, human = op
                    item, cur = self.issues[num], model[num]
                    if item["is_pr"] or item["state"] != "open":
                        want = ownership.EXIT_INVALID
                    elif cur is None or cur["actor"] == actor or expired(cur):
                        want = ownership.EXIT_OK
                    else:
                        want = ownership.EXIT_CONFLICT
                    assert rc == want, f"{ctx} want={want}"
                    if want == ownership.EXIT_OK:
                        epoch = 1 if cur is None else (cur["epoch"] if cur["actor"] == actor and not expired(cur) else cur["epoch"] + 1)
                        hit("claim_fresh" if cur is None else ("expired_reclaim" if cur["actor"] != actor else "claim_self"))
                        exp = None if human else self.now + timedelta(minutes=ttl)
                        model[num] = {"actor": actor, "driver": drv, "epoch": epoch, "exp": exp, "human": human}
                        ancestors[num].add(actor)
                        saved = self.read_claim(num)
                        assert saved["actor"] == actor and saved["driver"] == drv and saved["lease_epoch"] == epoch, f"{ctx} {saved}"
                    else:
                        assert refs1 == refs0, f"rejected claim mutated refs: {ctx}"
                elif kind == "handoff":
                    _, num, drv, to_act, caller = op
                    item, cur = self.issues[num], model[num]
                    if item["is_pr"] or item["state"] != "open":
                        want = ownership.EXIT_INVALID
                        hit("handoff_pr_denied" if item["is_pr"] else "handoff_closed_denied")
                    elif cur is None:
                        want = ownership.EXIT_LOST
                    elif cur["human"]:
                        want = ownership.EXIT_CONFLICT
                        hit("handoff_human_denied")
                    else:
                        auth = (bool(cur["driver"]) and cur["driver"] == drv) or cur["actor"] == drv or (caller is not None and cur["actor"] == caller)
                        if not auth:
                            want = ownership.EXIT_CONFLICT
                            if cur["driver"]:
                                hit("handoff_wrong_driver_denied")
                                assert "managed by driver" in msg, f"wrong-driver wording: {ctx}"
                            else:
                                hit("handoff_driverless_denied")
                                assert "no recorded driver" in msg and "managed by driver" not in msg, f"driverless wording: {ctx}"
                        elif expired(cur):
                            want = ownership.EXIT_LOST
                            hit("handoff_expired_denied")
                        else:
                            want = ownership.EXIT_OK
                    assert rc == want and self.gh_comments == comments0, f"{ctx} want={want}"
                    if want == ownership.EXIT_OK:
                        hit("handoff_driverless_owner_ok" if not cur["driver"] else "handoff_ok")
                        model[num] = {"actor": to_act, "driver": drv, "epoch": cur["epoch"] + 1, "exp": self.now + timedelta(minutes=60), "human": False}
                        ancestors[num].add(to_act)
                        saved = self.read_claim(num)
                        assert saved["actor"] == to_act and saved["driver"] == drv and saved["lease_epoch"] == model[num]["epoch"], f"{ctx} {saved}"
                    else:
                        assert refs1 == refs0, f"rejected handoff mutated refs: {ctx}"
                elif kind == "renew":
                    _, num, actor, ttl = op
                    cur = model[num]
                    want = ownership.EXIT_OK if (cur and cur["actor"] == actor and not expired(cur)) else ownership.EXIT_LOST
                    assert rc == want, f"{ctx} want={want}"
                    if want == ownership.EXIT_OK:
                        hit("renew_ok")
                        if not cur["human"]:
                            cur["exp"] = self.now + timedelta(minutes=ttl)
                            assert self.read_claim(num)["expires_at"] == ownership.format_iso(cur["exp"]), ctx
                    else:
                        assert refs1 == refs0, ctx
                elif kind == "release":
                    _, num, actor = op
                    cur = model[num]
                    want = ownership.EXIT_OK if (cur and cur["actor"] == actor) else ownership.EXIT_LOST
                    assert rc == want, f"{ctx} want={want}"
                    if want == ownership.EXIT_OK:
                        hit("release_ok")
                        model[num], ancestors[num] = None, set()
                    else:
                        assert refs1 == refs0, ctx
                elif kind == "verify":
                    _, num, actor = op
                    item, cur = self.issues[num], model[num]
                    if cur is None:
                        want = ownership.EXIT_CONFLICT
                    elif cur["actor"] != actor:
                        want = ownership.EXIT_LOST if actor in ancestors[num] else ownership.EXIT_CONFLICT
                        if want == ownership.EXIT_LOST:
                            hit("verify_fenced")
                    elif expired(cur):
                        want = ownership.EXIT_LOST
                    elif item["is_pr"] or item["state"] != "open":
                        want = ownership.EXIT_INVALID
                    else:
                        want = ownership.EXIT_OK
                    assert rc == want and refs1 == refs0, f"{ctx} want={want}"
                elif kind == "survey":
                    assert rc == ownership.EXIT_OK and refs1 == refs0, f"survey mutated refs: {refs0} -> {refs1}"
                    data = json.loads(out.getvalue())
                    assert data["pruned_claims"] == [], data
                    if any(model[n] and self.issues[n]["state"] == "closed" for n in ISSUES):
                        hit("survey_preserved_closed_claim")
                    if op[1]:
                        assert self.review_queries == revq0 + 1
                        want_nums = sorted(n for n, v in self.issues.items() if v["state"] == "closed" and not v["is_pr"] and "ready-for-human" in v["labels"])
                        assert sorted(r["number"] for r in data["review_owed"]) == want_nums, data
                    else:
                        assert self.review_queries == revq0 and "review_owed" not in data, data
                elif kind == "who_gc":
                    assert rc == ownership.EXIT_OK, ctx
                    for n in ISSUES:
                        if model[n] and (self.issues[n]["state"] != "open" or self.issues[n]["is_pr"]):
                            hit("who_gc_pruned")
                            model[n], ancestors[n] = None, set()
                            assert f"refs/owo/claims/{n}" not in refs1
                        elif model[n]:
                            assert f"refs/owo/claims/{n}" in refs1


def gen_sequence(seed, length=18):
    rng = random.Random(seed)
    ops = []
    for _ in range(length):
        num = 78 if rng.random() < 0.88 else 79
        r = rng.random()
        if r < 0.24:
            drv = rng.choice((None, None, DRIVERS[1], DRIVERS[2]))
            ops.append(("claim", num, rng.choice(ACTORS), drv, 15, rng.random() < 0.20))
        elif r < 0.48:
            drv = rng.choice((DRIVERS[1], DRIVERS[2], ACTORS[0]))
            to_act = rng.choice(ACTORS + (DRIVERS[1],))
            caller = rng.choice((None, None, ACTORS[0], ACTORS[1]))
            ops.append(("handoff", num, drv, to_act, caller))
        elif r < 0.54:
            ops.append(("renew", num, rng.choice(ACTORS), 60))
        elif r < 0.59:
            ops.append(("release", num, rng.choice(ACTORS)))
        elif r < 0.68:
            ops.append(("verify", num, rng.choice(ACTORS)))
        elif r < 0.78:
            ops.append(("advance", 65))
        elif r < 0.85:
            ops.append(("close", num))
        elif r < 0.89:
            ops.append(("reopen", num))
        elif r < 0.93:
            ops.append(("toggle_pr", num, rng.choice((True, False))))
        elif r < 0.975:
            ops.append(("survey", rng.choice((False, True))))
        else:
            ops.append(("who_gc",))
    return ops


class OwnershipPbtTests(unittest.TestCase):
    def _check_trace(self, trace, witnesses=None):
        sim = SimHarness()
        try:
            sim.run_trace(trace, w=witnesses)
        finally:
            sim.close()

    def _run_with_shrink(self, seed, ops, witnesses):
        try:
            self._check_trace(ops, witnesses)
        except SHRINK_EXCS as exc:
            def fails(cand):
                try:
                    self._check_trace(cand)
                    return False
                except SHRINK_EXCS:
                    return True

            minimal = shrink_trace(ops, fails)
            self.fail(f"seed={seed} failed ({exc}); shrunk {len(ops)}->{len(minimal)}: {minimal}")

    def test_seeded_random_sequences_preserve_invariants_and_reachability(self):
        witnesses = {}
        for seed in range(1, 10):
            self._run_with_shrink(seed, gen_sequence(seed), witnesses)
        required = (
            "claim_fresh", "handoff_ok", "handoff_driverless_denied",
            "handoff_wrong_driver_denied", "handoff_driverless_owner_ok",
            "handoff_human_denied", "handoff_expired_denied",
            "handoff_closed_denied", "handoff_pr_denied",
            "survey_preserved_closed_claim", "renew_ok", "release_ok",
            "verify_fenced", "expired_reclaim", "who_gc_pruned",
        )
        missing = [k for k in required if witnesses.get(k, 0) <= 0]
        self.assertEqual(missing, [], f"zero random reachability witnesses: {missing}; got={witnesses}")

    def test_deterministic_shrinker_minimizes_real_planted_regressions(self):
        # Planted regression 1: driverless handoff bypass shrinks through SimHarness to 2 ops.
        padded_handoff = [
            ("advance", 10),
            ("claim", 79, ACTORS[1], DRIVERS[1], 60, False),
            ("claim", 78, ACTORS[0], None, 60, False),
            ("survey", False),
            ("handoff", 78, DRIVERS[1], ACTORS[1], None),
            ("release", 79, ACTORS[1]),
        ]
        real_handoff = ownership.cmd_handoff

        def buggy_handoff(args, explicit_repo, root):
            if args.actor is None:
                args = ownership.argparse.Namespace(**{**vars(args), "actor": ACTORS[0]})
            return real_handoff(args, explicit_repo, root)

        cache1 = {}

        def fails_bug1(cand):
            key = tuple(cand)
            if key not in cache1:
                with mock.patch.object(ownership, "cmd_handoff", side_effect=buggy_handoff):
                    try:
                        self._check_trace(cand)
                        cache1[key] = False
                    except SHRINK_EXCS:
                        cache1[key] = True
            return cache1[key]

        min1 = shrink_trace(padded_handoff, fails_bug1)
        self.assertEqual(min1, shrink_trace(padded_handoff, fails_bug1))
        self.assertEqual(min1, [("claim", 78, ACTORS[0], None, 60, False), ("handoff", 78, DRIVERS[1], ACTORS[1], None)])

        # Planted regression 2: survey running gc_closed_claims shrinks through SimHarness to 3 ops.
        padded_survey = [
            ("claim", 79, ACTORS[1], DRIVERS[1], 60, False),
            ("claim", 78, ACTORS[0], DRIVERS[1], 60, False),
            ("renew", 78, ACTORS[0], 60),
            ("close", 78),
            ("survey", False),
            ("release", 79, ACTORS[1]),
        ]
        real_survey = ownership.cmd_survey

        def buggy_survey(args, explicit_repo, root):
            raw = ownership.gh_api(f"{root}/issues?state=open&per_page=100", "--paginate", "--slurp")
            open_nums = {r["number"] for r in ownership.flatten_pages(raw, "open") if "pull_request" not in r}
            with ownership.GitClaimStore(explicit_repo) as store:
                ownership.gc_closed_claims(store, store.fetch_all_claims(), open_nums)
            return real_survey(args, explicit_repo, root)

        cache2 = {}

        def fails_bug2(cand):
            key = tuple(cand)
            if key not in cache2:
                with mock.patch.object(ownership, "cmd_survey", side_effect=buggy_survey):
                    try:
                        self._check_trace(cand)
                        cache2[key] = False
                    except SHRINK_EXCS:
                        cache2[key] = True
            return cache2[key]

        min2 = shrink_trace(padded_survey, fails_bug2)
        self.assertEqual(min2, shrink_trace(padded_survey, fails_bug2))
        self.assertEqual(min2, [("claim", 78, ACTORS[0], DRIVERS[1], 60, False), ("close", 78), ("survey", False)])


if __name__ == "__main__":
    unittest.main()

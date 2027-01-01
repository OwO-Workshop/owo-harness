#!/usr/bin/env python3
"""Zero-dep Python 3.9 stateful PBT for tools/ticket/ownership.py."""

from __future__ import annotations

import argparse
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

ACTORS = ("wrk-a@host/00000001", "wrk-b@host/00000002", "rogue@host/00000099")
DRIVERS = (None, "drv-1@host/00000010", "drv-2@host/00000020")
ISSUES = (78, 79)


def _ns(**kw):
    base = dict(
        issue=None, ttl=None, human=False, actor=None, driver=None, force=False, reason=None,
        adopt_existing=False, json=False, repo="o/r", to=None, check=None, decision=None,
        summary=None, verify_cmd=None, if_owned=False, renew=False, allow_closed_unclaimed=False,
        gc=False, include_others=False, include_review_owed=False,
    )
    base.update(kw)
    return argparse.Namespace(**base)


def shrink_trace(ops, fails):
    """Deterministically shrinks a failing op sequence via prefix binary search + drop."""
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
                best, changed = cand, True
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
        if "issues?state=open" in path:
            return [[self._row(v) for v in self.issues.values() if v["state"] == "open"]]
        if "issues?state=closed&labels=ready-for-human" in path:
            self.review_queries += 1
            return [[self._row(v) for v in self.issues.values() if v["state"] == "closed" and "ready-for-human" in v["labels"]]]
        if "/issues/" in path:
            return self._row(self.issues[int(path.rsplit("/", 1)[1])])
        raise AssertionError(f"unexpected gh_api: {args}")

    def _gh_run(self, *args, payload=None):
        if args[:2] == ("issue", "comment"):
            self.gh_comments += 1
        return ""

    def run_trace(self, ops, w=None):
        model = {n: None for n in ISSUES}
        ancestors = {n: set() for n in ISSUES}
        w = w if w is not None else {}
        hit = lambda k: w.__setitem__(k, w.get(k, 0) + 1)
        expired = lambda c: c is not None and self.now >= c["exp"]

        env = {**os.environ, "OWO_CLAIM_REMOTE": self.bare, "OWO_ACTOR": ACTORS[0]}
        env.pop("OWO_ACTOR_TYPE", None)
        with mock.patch.dict(os.environ, env, clear=True), \
             mock.patch.object(ownership, "utc_now", side_effect=lambda: self.now), \
             mock.patch.object(ownership, "gh_api", side_effect=self._gh_api), \
             mock.patch.object(ownership, "gh_run", side_effect=self._gh_run):
            for idx, op in enumerate(ops):
                kind = op[0]
                if kind == "advance":
                    self.now += timedelta(minutes=op[1]); continue
                if kind in ("close", "reopen"):
                    self.issues[op[1]]["state"] = "closed" if kind == "close" else "open"
                    self.issues[op[1]]["labels"] = ["ready-for-human"] if kind == "close" else ["runbook:02-workspace"]
                    continue
                if kind == "toggle_pr":
                    self.issues[op[1]]["is_pr"] = op[2]; continue

                refs0, comments0, revq0 = self.remote_refs(), self.gh_comments, self.review_queries
                out, err_buf, rc, msg = io.StringIO(), io.StringIO(), ownership.EXIT_OK, ""
                try:
                    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err_buf):
                        if kind == "claim":
                            ownership.cmd_claim(_ns(issue=str(op[1]), actor=op[2], driver=op[3], ttl=str(op[4])), "o/r", ["-R", "o/r"], "repos/o/r")
                        elif kind == "handoff":
                            ownership.cmd_handoff(_ns(issue=str(op[1]), driver=op[2], to=op[3], reason="x", ttl="60", actor=op[4]), "o/r", "repos/o/r")
                        elif kind == "renew":
                            ownership.cmd_renew(_ns(issue=str(op[1]), actor=op[2], ttl=str(op[3])), "o/r")
                        elif kind == "release":
                            ownership.cmd_release(_ns(issue=str(op[1]), actor=op[2]), "o/r", ["-R", "o/r"])
                        elif kind == "verify":
                            ownership.cmd_verify(_ns(issue=str(op[1]), actor=op[2]), "o/r", "repos/o/r")
                        elif kind == "survey":
                            ownership.cmd_survey(_ns(include_review_owed=op[1]), "o/r", "repos/o/r")
                        elif kind == "who_gc":
                            ownership.cmd_who(_ns(gc=True), "o/r", "repos/o/r")
                except ownership.TicketError as err:
                    rc, msg = err.code, err.message

                refs1 = self.remote_refs()
                ctx = f"step {idx} op={op} rc={rc} msg={msg!r}"
                if kind == "claim":
                    _, num, actor, drv, ttl = op
                    item, cur = self.issues[num], model[num]
                    want = ownership.EXIT_INVALID if (item["is_pr"] or item["state"] != "open") else (
                        ownership.EXIT_OK if (cur is None or cur["actor"] == actor or expired(cur)) else ownership.EXIT_CONFLICT
                    )
                    assert rc == want, f"{ctx} want={want}"
                    if want == ownership.EXIT_OK:
                        epoch = 1 if cur is None else (cur["epoch"] if cur["actor"] == actor and not expired(cur) else cur["epoch"] + 1)
                        hit("claim_fresh" if cur is None else ("expired_reclaim" if cur["actor"] != actor else "claim_self"))
                        model[num] = {"actor": actor, "driver": drv, "epoch": epoch, "exp": self.now + timedelta(minutes=ttl)}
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
                    else:
                        auth = (bool(cur["driver"]) and cur["driver"] == drv) or cur["actor"] == drv or (caller is not None and cur["actor"] == caller)
                        if not auth:
                            want = ownership.EXIT_CONFLICT
                            hit("handoff_driverless_denied" if not cur["driver"] else "handoff_wrong_driver_denied")
                            assert ("managed by driver" in msg) == bool(cur["driver"]), f"error wording mismatch: {ctx}"
                        elif expired(cur):
                            want = ownership.EXIT_LOST
                            hit("handoff_expired_denied")
                        else:
                            want = ownership.EXIT_OK
                    assert rc == want and self.gh_comments == comments0, f"{ctx} want={want}"
                    if want == ownership.EXIT_OK:
                        hit("handoff_driverless_owner_ok" if not cur["driver"] else "handoff_ok")
                        model[num] = {"actor": to_act, "driver": drv, "epoch": cur["epoch"] + 1, "exp": self.now + timedelta(minutes=60)}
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
                        cur["exp"] = self.now + timedelta(minutes=ttl)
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
                        if model[n] and self.issues[n]["state"] == "closed":
                            hit("who_gc_pruned")
                            model[n], ancestors[n] = None, set()
                            assert f"refs/owo/claims/{n}" not in refs1
                        elif model[n]:
                            assert f"refs/owo/claims/{n}" in refs1


def gen_sequence(seed, length=22):
    rng = random.Random(seed)
    ops = []
    for _ in range(length):
        n, r = rng.choice(ISSUES), rng.random()
        if r < 0.24:
            ops.append(("claim", n, rng.choice(ACTORS), rng.choice(DRIVERS), rng.choice((15, 60))))
        elif r < 0.48:
            ops.append(("handoff", n, rng.choice(DRIVERS[1:] + ACTORS[:1]), rng.choice(ACTORS), rng.choice((None, ACTORS[0], ACTORS[1]))))
        elif r < 0.58:
            ops.append(("renew", n, rng.choice(ACTORS), 60))
        elif r < 0.66:
            ops.append(("release", n, rng.choice(ACTORS)))
        elif r < 0.74:
            ops.append(("verify", n, rng.choice(ACTORS)))
        elif r < 0.82:
            ops.append(("advance", rng.choice((30, 90))))
        elif r < 0.88:
            ops.append(("close", n))
        elif r < 0.92:
            ops.append(("reopen", n))
        elif r < 0.95:
            ops.append(("toggle_pr", n, rng.choice((True, False))))
        elif r < 0.98:
            ops.append(("survey", rng.choice((False, True))))
        else:
            ops.append(("who_gc",))
    return ops


class OwnershipPbtTests(unittest.TestCase):
    def _run_with_shrink(self, seed, ops, w):
        def check(trace, witnesses=None):
            sim = SimHarness()
            try:
                sim.run_trace(trace, w=witnesses)
            finally:
                sim.close()

        try:
            check(ops, w)
        except (AssertionError, TypeError, KeyError) as exc:
            def fails(cand):
                try:
                    check(cand)
                    return False
                except (AssertionError, TypeError, KeyError):
                    return True

            minimal = shrink_trace(ops, fails)
            self.fail(f"seed={seed} failed ({exc}); shrunk {len(ops)}->{len(minimal)}: {minimal}")

    def test_stateful_sequences_preserve_invariants_and_reachability(self):
        w = {}
        guided = [
            ("claim", 78, ACTORS[0], None, 30),
            ("handoff", 78, DRIVERS[1], ACTORS[2], None),
            ("handoff", 78, DRIVERS[1], ACTORS[1], ACTORS[0]),
            ("verify", 78, ACTORS[0]),
            ("handoff", 78, DRIVERS[2], ACTORS[2], None),
            ("handoff", 78, DRIVERS[1], ACTORS[0], None),
            ("renew", 78, ACTORS[0], 30),
            ("advance", 60),
            ("handoff", 78, DRIVERS[1], ACTORS[1], None),
            ("claim", 78, ACTORS[1], DRIVERS[1], 60),
            ("close", 78),
            ("handoff", 78, DRIVERS[1], ACTORS[0], None),
            ("survey", False),
            ("survey", True),
            ("who_gc",),
            ("reopen", 78),
            ("claim", 78, ACTORS[0], DRIVERS[1], 60),
            ("toggle_pr", 78, True),
            ("handoff", 78, DRIVERS[1], ACTORS[1], None),
            ("toggle_pr", 78, False),
            ("release", 78, ACTORS[0]),
        ]
        self._run_with_shrink("guided-0", guided, w)
        for seed in range(1, 7):
            self._run_with_shrink(seed, gen_sequence(seed), w)
        required = (
            "claim_fresh", "handoff_ok", "handoff_driverless_denied",
            "handoff_wrong_driver_denied", "handoff_driverless_owner_ok",
            "handoff_expired_denied", "handoff_closed_denied", "handoff_pr_denied",
            "survey_preserved_closed_claim", "renew_ok", "release_ok",
            "verify_fenced", "expired_reclaim", "who_gc_pruned",
        )
        missing = [k for k in required if w.get(k, 0) <= 0]
        self.assertEqual(missing, [], f"zero reachability witnesses: {missing}; got={w}")

    def test_deterministic_shrinker_minimizes_failing_trace(self):
        padded = [
            ("advance", 10), ("claim", 79, ACTORS[1], DRIVERS[1], 60),
            ("claim", 78, ACTORS[0], None, 60), ("survey", False),
            ("renew", 79, ACTORS[1], 60), ("handoff", 78, DRIVERS[1], ACTORS[2], None),
            ("release", 79, ACTORS[1]),
        ]

        def planted_hijack(trace):
            driverless = set()
            for op in trace:
                if op[0] == "claim" and op[3] is None:
                    driverless.add(op[1])
                elif op[0] == "handoff" and op[1] in driverless and op[4] is None:
                    return True
            return False

        a = shrink_trace(padded, planted_hijack)
        self.assertEqual(a, shrink_trace(padded, planted_hijack))
        self.assertEqual(a, [("claim", 78, ACTORS[0], None, 60), ("handoff", 78, DRIVERS[1], ACTORS[2], None)])


if __name__ == "__main__":
    unittest.main()

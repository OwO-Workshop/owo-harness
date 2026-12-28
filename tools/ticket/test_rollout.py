#!/usr/bin/env python3
"""Unit tests for tools/ticket/rollout.py."""

from __future__ import annotations

import json
import unittest

import rollout


def pages(*comments):
    """Builds a two-page slurped comments payload."""
    mid = max(1, len(comments) // 2)
    return [list(comments[:mid]), list(comments[mid:])]


class FlattenTests(unittest.TestCase):
    def test_flattens_paginated_list_of_lists(self):
        raw = pages({"id": 1, "body": "a"}, {"id": 2, "body": "b"}, {"id": 3, "body": "c"})
        flat = rollout.flatten_comments(raw, "7", "ticket")
        self.assertEqual([c["id"] for c in flat], [1, 2, 3])

    def test_rejects_non_list(self):
        with self.assertRaises(rollout.RolloutError) as ctx:
            rollout.flatten_comments({"id": 1}, "7", "ticket")
        self.assertEqual(ctx.exception.code, 4)


class TickTests(unittest.TestCase):
    def test_ignores_fenced_rollout_example(self):
        comments = [
            {
                "id": 1,
                "body": "Example:\n```\n## Rollout\n- [ ] 2. Fake\n```\n",
            },
            {
                "id": 2,
                "body": "## Plan\nFix.\n\n## Rollout\n- [ ] 2. Workspace\n",
            },
        ]
        cid, body = rollout.tick_comment(comments, "7", "2", "")
        self.assertEqual(cid, 2)
        self.assertIn("- [x] 2. Workspace", body)
        self.assertIn("- [ ] 2. Fake", comments[0]["body"])

    def test_na_is_idempotent_and_replaceable(self):
        comments = [
            {
                "id": 9,
                "body": "## Rollout\n- [-] 12. Cleanup (n/a: old reason)\n",
            }
        ]
        _, body = rollout.tick_comment(comments, "7", "12", "new reason")
        self.assertIn("- [-] 12. Cleanup (n/a: new reason)", body)
        comments[0]["body"] = body
        _, body = rollout.tick_comment(comments, "7", "12", "")
        self.assertIn("- [x] 12. Cleanup", body)
        self.assertNotIn("n/a:", body)

    def test_step_1_does_not_match_step_12(self):
        comments = [
            {"id": 3, "body": "## Rollout\n- [ ] 1. Plan\n- [ ] 12. Cleanup\n"}
        ]
        _, body = rollout.tick_comment(comments, "7", "1", "")
        self.assertIn("- [x] 1. Plan", body)
        self.assertIn("- [ ] 12. Cleanup", body)


class InspectCloseTests(unittest.TestCase):
    def _complete_logs(self):
        return [{"id": n + 10, "body": f"2026-12-01 step {n}: done"} for n in range(1, 13)]

    def test_fenced_example_does_not_complete_real_checklist(self):
        fenced = {
            "id": 1,
            "body": (
                "```markdown\n## Rollout\n- [x] 1 example\n"
                "- [x] PR #2 unrelated\n- [-] 3 example\n```\n"
            ),
        }
        real_lines = [
            "## Rollout",
            "- [ ] 1. Plan",
            "- [ ] 2. Workspace",
            "- [x] PR #2 unrelated",
        ]
        comments = [fenced, {"id": 2, "body": "\n".join(real_lines)}]
        comments.extend(self._complete_logs())
        problems, _ = rollout.inspect_close(comments, "7")
        self.assertIn("step 1: not ticked", problems)
        self.assertIn("step 2: not ticked", problems)
        self.assertIn("step 3: not in the Rollout checklist", problems)

    def test_unanchored_pr_number_is_not_step_2(self):
        lines = ["## Rollout"]
        for n in range(1, 14):
            mark = "x" if n != 2 else " "
            lines.append(f"- [{mark}] {n}. Step")
        lines.append("- [x] PR #2 unrelated")
        comments = [{"id": 1, "body": "\n".join(lines)}]
        comments.extend(self._complete_logs())
        problems, _ = rollout.inspect_close(comments, "7")
        self.assertEqual(problems, ["step 2: not ticked"])

    def test_delimiter_line_inside_comment_does_not_truncate(self):
        lines = ["## Rollout"]
        for n in range(1, 14):
            lines.append(f"- [x] {n}. Step")
        lines.insert(6, "<<<end-of-comment>>>")
        comments = [{"id": 1, "body": "\n".join(lines)}]
        comments.extend(self._complete_logs())
        problems, _ = rollout.inspect_close(comments, "7")
        self.assertEqual(problems, [])

    def test_harvests_ratchet_lines_outside_fences(self):
        comments = [
            {
                "id": 1,
                "body": "## Rollout\n"
                + "\n".join(f"- [x] {n}. Step" for n in range(1, 14)),
            },
            {
                "id": 2,
                "body": (
                    "ratchet-candidate: missing fence -> track fences\n"
                    "```\nratchet-candidate: inside fence -> ignore\n```\n"
                    "2026-12-07 step 6: back to step 3, round 1\n"
                ),
            },
        ]
        comments.extend(self._complete_logs())
        problems, entries = rollout.inspect_close(comments, "7")
        self.assertEqual(problems, [])
        self.assertIn("- #7 | ratchet-candidate: missing fence -> track fences", entries)
        self.assertIn("- #7 | step 6: back to step 3, round 1", entries)
        self.assertTrue(all("inside fence" not in entry for entry in entries))

    def test_harvests_live_verify_lines_outside_fences(self):
        comments = [
            {
                "id": 1,
                "body": (
                    "live-verify: open trigger denominator was 0\n"
                    "```\nlive-verify: open inside fence\n```\n"
                    "- live-verify: open second observation\n"
                    "live-verify: open trigger denominator was 0\n"
                ),
            }
        ]
        entries = rollout.harvest_live_verify(comments, "7")
        self.assertEqual(
            entries,
            [
                "- #7 | live-verify: open trigger denominator was 0",
                "- #7 | live-verify: open second observation",
            ],
        )


class LoadTests(unittest.TestCase):
    def test_load_comments_round_trip(self):
        raw = json.dumps([[{"id": 1, "body": "## Rollout\n- [ ] 1. Plan\n"}]])
        comments = rollout.load_comments(raw, "7", "ticket")
        self.assertEqual(comments[0]["id"], 1)


if __name__ == "__main__":
    unittest.main()

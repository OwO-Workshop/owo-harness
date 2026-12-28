#!/usr/bin/env python3
"""Unit tests for tools/artifact/artifact_lib.py."""

from __future__ import annotations

import io
import json
import os
import subprocess
import tempfile
import unittest
from unittest import mock

import artifact_lib


class ParseHarnessTomlTests(unittest.TestCase):
    def _write(self, text: str) -> str:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        os.chmod(directory.name, 0o700)
        path = os.path.join(directory.name, "harness.toml")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        os.chmod(path, 0o600)
        return path

    def _parse(self, path: str) -> str:
        py_bin = artifact_lib.find_tomllib_python()
        if py_bin is None:
            self.skipTest("no Python with tomllib")
        proc = subprocess.run(
            [py_bin, artifact_lib.__file__, "parse-harness-toml", path],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout

    def test_emits_allowlisted_keys(self):
        path = self._write(
            "schema_version = 1\n"
            "[workspace]\n"
            'owo_home = "/tmp/owo-home"\n'
            "[artifact]\n"
            'opener = "browser"\n'
            'history_dir = "/tmp/hist"\n'
            "dedup_window_secs = 0\n"
            "strict_csp = false\n"
        )
        out = self._parse(path)
        self.assertIn("OWO_HOME=/tmp/owo-home\n", out)
        self.assertIn("OPENER=browser\n", out)
        self.assertIn("HISTORY_DIR=/tmp/hist\n", out)
        self.assertIn("DEDUP=0\n", out)
        self.assertIn("STRICT_CSP=false\n", out)

    def test_rejects_wrong_schema_and_zone_b(self):
        path = self._write("schema_version = 2\n[workspace]\nowo_home = \"/tmp/x\"\n")
        self.assertEqual(self._parse(path), "")

        path = self._write(
            "schema_version = 1\n[workspace]\nauto_execute_in_zone_b = true\n"
            'owo_home = "/tmp/x"\n'
        )
        self.assertIn("OWO_HOME=/tmp/x\n", self._parse(path))

        path = self._write(
            "schema_version = 1\n[workspace]\nauto_execute_in_zone_b = \"yes\"\n"
            'owo_home = "/tmp/x"\n'
        )
        self.assertEqual(self._parse(path), "")


class ParseConfigJsonTests(unittest.TestCase):
    def test_reads_nested_and_dotted_keys(self):
        raw = json.dumps(
            {
                "config": {
                    "workspace.owo_home": "/tmp/from-config",
                    "artifact": {"strict_csp": False, "dedup_window_secs": 0},
                }
            }
        )
        buf = io.StringIO()
        with mock.patch("sys.stdout", buf):
            rc = artifact_lib.parse_config_json(raw)
        self.assertEqual(rc, 0)
        out = buf.getvalue()
        self.assertIn("OWO_HOME=/tmp/from-config\n", out)
        self.assertIn("OWO_ARTIFACT_STRICT_CSP=false\n", out)
        self.assertIn("OWO_ARTIFACT_DEDUP_WINDOW_SECS=0\n", out)

    def test_invalid_json_emits_nothing(self):
        buf = io.StringIO()
        with mock.patch("sys.stdout", buf):
            rc = artifact_lib.parse_config_json("{")
        self.assertEqual(rc, 0)
        self.assertEqual(buf.getvalue(), "")


class OpenInControlTests(unittest.TestCase):
    def test_confirmed_open_returns_zero(self):
        target = tempfile.NamedTemporaryFile(delete=False)
        target.close()
        self.addCleanup(lambda: os.unlink(target.name))
        abs_path = os.path.abspath(target.name)
        reply = json.dumps({"opened": True, "path": abs_path})
        proc = mock.Mock(returncode=0, stdout=reply, stderr="")
        with mock.patch("artifact_lib.subprocess.run", return_value=proc):
            rc = artifact_lib.open_in_control("owo", target.name)
        self.assertEqual(rc, 0)

    def test_offline_marker_returns_two(self):
        proc = mock.Mock(returncode=1, stdout="", stderr="connection refused")
        with mock.patch("artifact_lib.subprocess.run", return_value=proc):
            rc = artifact_lib.open_in_control("owo", "/tmp/x.html")
        self.assertEqual(rc, 2)

    def test_timeout_fails_closed(self):
        proc = mock.Mock(returncode=1, stdout="", stderr="timed out")
        with mock.patch("artifact_lib.subprocess.run", return_value=proc):
            rc = artifact_lib.open_in_control("owo", "/tmp/x.html")
        self.assertEqual(rc, 1)


class FindTomllibTests(unittest.TestCase):
    def test_returns_candidate_or_none(self):
        found = artifact_lib.find_tomllib_python()
        if found is not None:
            self.assertTrue(found == "python3" or os.path.isabs(found) or os.path.exists(found))


if __name__ == "__main__":
    unittest.main()

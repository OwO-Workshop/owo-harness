#!/usr/bin/env python3
"""Unit tests for tools/artifact/artifact_lib.py."""

from __future__ import annotations

import io
import json
import os
import stat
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
    def test_returns_resolved_candidate_or_none(self):
        found = artifact_lib.find_tomllib_python()
        if found is not None:
            self.assertTrue(os.path.isabs(found) and os.path.isfile(found))

    def test_falls_back_from_python39_to_versioned_homebrew(self):
        fake_39 = "/usr/bin/python3"
        fake_314 = "/opt/homebrew/bin/python3.14"

        def fake_run(cmd, **_kwargs):
            return mock.Mock(returncode=0 if cmd[0] == fake_314 else 1)

        with (
            mock.patch.object(artifact_lib, "_tomllib_candidates", return_value=["python3", fake_314]),
            mock.patch("artifact_lib.shutil.which", return_value=fake_39),
            mock.patch("artifact_lib.os.path.isfile", return_value=True),
            mock.patch("artifact_lib.subprocess.run", side_effect=fake_run),
        ):
            self.assertEqual(artifact_lib.find_tomllib_python(), fake_314)


class StrictCspTests(unittest.TestCase):
    def _write_bytes(self, name: str, data: bytes) -> str:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        path = os.path.join(directory.name, name)
        with open(path, "wb") as handle:
            handle.write(data)
        return path

    def test_rejects_html_css_svg_and_non_utf8_bypasses(self):
        bad_cases = (
            ("base.html", b'<html><head><base href="https://cdn.example.com/"></head></html>'),
            ("adj.html", b'<html><script type="text/javascript"src="https://cdn.example.com/a.js"></script></html>'),
            ("gt.html", b'<html><img alt="a > b" src="https://cdn.example.com/x.png"></html>'),
            ("space.html", b'<html><script src=" https://cdn.example.com/a.js"></script></html>'),
            ("nonutf8.html", b'\xff<script src="https://cdn.example.com/a.js"></script>'),
            ("entity.html", b'<html><script src="&#x68;ttps://cdn.example.com/a.js"></script></html>'),
            ("obj.html", b'<html><object data="https://cdn.example.com/a.swf"></object></html>'),
            ("video.html", b'<html><video poster="https://cdn.example.com/p.jpg"></video></html>'),
            ("refresh.html", b'<html><meta http-equiv="refresh" content="0;url=https://evil.example/"></html>'),
            ("inline_style.html", b'<html><div style="background:url(//cdn.example.com/a.png)"></div></html>'),
            ("nospace.css", b'@import"https://cdn.example.com/a.css";'),
            ("comment.css", b'@import/*c*/"https://cdn.example.com/a.css";'),
            ("urlcomment.css", b'body { background: url(/**/"https://cdn.example.com/bg.png"); }'),
            ("escape.css", b'body { background: url("\\68 ttps://cdn.example.com/bg.png"); }'),
            ("img.svg", b'<svg xmlns="http://www.w3.org/2000/svg"><image href="https://cdn.example.com/a.png"/></svg>'),
            ("pi.svg", b'<?xml-stylesheet type="text/css" href="https://cdn.example.com/a.css"?><svg/>'),
        )
        for name, data in bad_cases:
            path = self._write_bytes(name, data)
            err = io.StringIO()
            with mock.patch("sys.stderr", err):
                rc = artifact_lib.check_strict_csp_file(path)
            self.assertEqual(rc, 1, f"expected strict_csp failure for {name}")
            self.assertIn("strict_csp", err.getvalue())

    def test_allows_local_relative_assets_and_links(self):
        good_cases = (
            (
                "index.html",
                b'<html><head><link rel="stylesheet" href="./css/style.css">'
                b'<script src="./js/app.js"></script></head>'
                b'<body><img src="assets/logo.png"><div data-src="https://example.com/x"></div>'
                b'<a href="https://example.com/?src=https://a">ok</a></body></html>',
            ),
            (
                "style.css",
                b'@import "./tokens.css"; body { background: url("../assets/bg.png"); } '
                b'/* https://example.com comment */',
            ),
            (
                "icon.svg",
                b'<svg xmlns="http://www.w3.org/2000/svg"><circle cx="4" cy="4" r="3"/></svg>',
            ),
        )
        for name, data in good_cases:
            path = self._write_bytes(name, data)
            err = io.StringIO()
            with mock.patch("sys.stderr", err):
                rc = artifact_lib.check_strict_csp_file(path)
            self.assertEqual(rc, 0, f"unexpected strict_csp failure for {name}: {err.getvalue()}")

    def test_unreadable_file_fails_closed(self):
        path = self._write_bytes("secret.html", b"<html></html>")
        os.chmod(path, 0o000)
        self.addCleanup(lambda: os.chmod(path, 0o600))
        err = io.StringIO()
        with mock.patch("sys.stderr", err):
            rc = artifact_lib.check_strict_csp_file(path)
        if os.geteuid() != 0:
            self.assertEqual(rc, 1)


class ValidateBundleAndInstallTests(unittest.TestCase):
    def test_operator_named_dir_and_fifo_and_dir_index_fail_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            # Directory literally named '!' (BSD/GNU find operator) must still be validated.
            bang_dir = os.path.join(tmp, "!")
            os.mkdir(bang_dir)
            with open(os.path.join(bang_dir, "index.html"), "w", encoding="utf-8") as fh:
                fh.write('<script src="https://cdn.example.com/a.js"></script>')
            err = io.StringIO()
            with mock.patch("sys.stderr", err):
                self.assertEqual(artifact_lib.validate_bundle(bang_dir, True), 1)
            self.assertIn("strict_csp", err.getvalue())

            # FIFO special file refused fail-closed.
            fifo_dir = os.path.join(tmp, "fifo-bundle")
            os.mkdir(fifo_dir)
            with open(os.path.join(fifo_dir, "index.html"), "w", encoding="utf-8") as fh:
                fh.write("<html></html>")
            os.mkfifo(os.path.join(fifo_dir, "pipe"))
            err = io.StringIO()
            with mock.patch("sys.stderr", err):
                self.assertEqual(artifact_lib.validate_bundle(fifo_dir, True), 1)
            self.assertIn("non-regular", err.getvalue())

            # Directory named index.html refused fail-closed.
            dir_idx = os.path.join(tmp, "dir-index")
            os.makedirs(os.path.join(dir_idx, "index.html"))
            err = io.StringIO()
            with mock.patch("sys.stderr", err):
                self.assertEqual(artifact_lib.validate_bundle(dir_idx, True), 1)
            self.assertIn("index.html", err.getvalue())

    def test_install_normalizes_readonly_permissions(self):
        with tempfile.TemporaryDirectory() as tmp:
            stage_root = os.path.join(tmp, ".stage.1")
            staged = os.path.join(stage_root, "bundle")
            os.makedirs(staged)
            idx = os.path.join(staged, "index.html")
            with open(idx, "w", encoding="utf-8") as fh:
                fh.write("<html></html>")
            os.chmod(idx, 0o444)
            os.chmod(staged, 0o555)
            dest = os.path.join(tmp, "ro-bundle")
            self.assertEqual(artifact_lib.install_staged_dir(staged, dest, stage_root), 0)
            self.assertTrue(bool(os.stat(dest).st_mode & stat.S_IWUSR))
            self.assertTrue(bool(os.stat(os.path.join(dest, "index.html")).st_mode & stat.S_IWUSR))

    def test_write_url_index_escapes_brackets_and_preserves_index_html(self):
        with tempfile.TemporaryDirectory() as tmp:
            dest = os.path.join(tmp, "critical-doc")
            os.mkdir(dest)
            idx_html = os.path.join(dest, "index.html")
            with open(idx_html, "w", encoding="utf-8") as fh:
                fh.write("<html>keep me</html>")
            rc = artifact_lib.write_url_index(
                dest,
                "[critical] Fix",
                "2027-01-01T00:00:00Z",
                "https://en.wikipedia.org/wiki/Foo_(bar)",
            )
            self.assertEqual(rc, 0)
            with open(os.path.join(dest, "index.md"), encoding="utf-8") as fh:
                md = fh.read()
            self.assertIn("# [critical] Fix", md)
            self.assertIn(r"[\[critical\] Fix](<https://en.wikipedia.org/wiki/Foo_(bar)>)", md)
            self.assertTrue(os.path.isfile(idx_html))


if __name__ == "__main__":
    unittest.main()

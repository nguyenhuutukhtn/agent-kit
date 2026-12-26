import os
import tempfile
import unittest
from contextlib import redirect_stdout
from io import StringIO
from unittest import mock

from agentkit import drift


def put(root, rel, text="x"):
    path = os.path.join(root, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


class DriftTest(unittest.TestCase):
    def setUp(self):
        t = tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.src = os.path.join(t.name, "src")
        self.bin = os.path.join(t.name, "bin")
        self.share = os.path.join(t.name, "share")
        for root, rel in ((self.src, "bin/agent-x"), (self.src, "lib/a.py"), (self.src, "agentkit/m.py"),
                          (self.src, "share/p/q.md"), (self.src, "hooks/h.sh"), (self.src, "USER.md")):
            put(root, rel)
        put(self.src, "agentkit/tests/t.py")  # tests are never installed
        put(self.bin, "agent-x")
        for rel in ("lib/a.py", "agentkit/m.py", "share/p/q.md", "hooks/h.sh", "USER.md"):
            put(self.share, rel)
        put(self.share, "source", self.src + "\n")

    def run_cli(self, mode, env=None):
        out = StringIO()
        with mock.patch.dict(os.environ, env or {}, clear=False), redirect_stdout(out):
            if not env or "AGENT_KIT_SOURCE" not in env:
                os.environ.pop("AGENT_KIT_SOURCE", None)
            drift.main([mode, "--bin", self.bin, "--share", self.share])
        return out.getvalue()

    def run_cli_args(self, mode, *extra):
        out = StringIO()
        with mock.patch.dict(os.environ, {}, clear=False), redirect_stdout(out):
            os.environ.pop("AGENT_KIT_SOURCE", None)
            drift.main([mode, "--bin", self.bin, "--share", self.share, *extra])
        return out.getvalue()

    def drifted(self):
        return {a: v for a, v in drift.check(self.src, self.bin, self.share).items() if v}

    def test_clean(self):
        self.assertEqual(self.drifted(), {})
        self.assertEqual(self.run_cli("orient"), "")

    def test_missing_and_differs(self):
        os.remove(os.path.join(self.share, "lib/a.py"))
        put(self.share, "USER.md", "old")
        self.assertEqual(self.drifted(), {"lib": [("a.py", "missing")], "USER.md": [("USER.md", "differs")]})
        self.assertEqual(self.run_cli("orient"), "install drift: 2 files (lib, USER.md); re-run install.sh\n")
        self.assertIn("WARN installed lib copies (1 files) differ — re-run install.sh", self.run_cli("doctor"))

    def test_doctor_one_line_per_area(self):
        put(self.src, "lib/b.py")
        put(self.src, "lib/c.py")
        put(self.share, "lib/a.py", "old")
        out = self.run_cli("doctor").splitlines()
        self.assertEqual(len(out), len(drift.AREAS))
        self.assertEqual(out[1], "WARN installed lib copies (3 files) differ — re-run install.sh")
        self.assertEqual(out[0], "ok installed bin matches checkout")
        self.assertEqual(sum(l.startswith("WARN") for l in out), 1)
        out = self.run_cli_args("doctor", "--verbose")
        self.assertIn("  lib/b.py missing", out)

    def test_unreadable(self):
        os.remove(os.path.join(self.bin, "agent-x"))
        os.mkdir(os.path.join(self.bin, "agent-x"))  # a directory is not a file: reported missing
        self.assertEqual(self.drifted(), {"bin": [("agent-x", "missing")]})
        with mock.patch("builtins.open", side_effect=OSError):
            self.assertEqual(drift._compare(os.path.join(self.src, "USER.md"), os.path.join(self.share, "USER.md")), "unreadable")

    def test_extra_installed_file_is_not_drift(self):
        put(self.bin, "agent-old")
        put(self.share, "lib/extra.py")
        put(self.share, "share/p/extra.md")
        self.assertEqual(self.drifted(), {})

    def test_missing_source_file_is_silent(self):
        os.remove(os.path.join(self.share, "source"))
        os.remove(os.path.join(self.share, "USER.md"))
        self.assertEqual(self.run_cli("orient"), "")

    def test_doctor_missing_source_warns(self):
        os.remove(os.path.join(self.share, "source"))
        out = self.run_cli("doctor", {"AGENT_KIT_SOURCE": os.path.join(self.share, "nope")})
        self.assertIn("WARN installed source copy", out)
        self.assertNotIn("ok installed", out)

    def test_source_override(self):
        other = os.path.join(os.path.dirname(self.src), "other")
        put(other, "USER.md", "new")
        os.remove(os.path.join(self.share, "source"))
        out = self.run_cli("orient", {"AGENT_KIT_SOURCE": other})
        self.assertEqual(out, "install drift: 1 files (USER.md); re-run install.sh\n")


if __name__ == "__main__":
    unittest.main()

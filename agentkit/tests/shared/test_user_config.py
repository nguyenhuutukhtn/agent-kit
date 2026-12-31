"""``~/.config/agent-kit/repos.toml``: per-repo ``pm.pm_dir``/``pm.briefs_dir`` keyed by the origin URL."""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

CONFIG = Path(__file__).resolve().parents[3] / "lib" / "config.py"
URL = "git@example.com:owner/repo.git"


class UserConfigTest(unittest.TestCase):
    """``config.py`` run against a fake HOME and repo."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.top = os.path.realpath(self.tmp.name)
        self.home = os.path.join(self.top, "home")
        self.repo = os.path.join(self.top, "repo")
        os.makedirs(os.path.join(self.home, ".config", "agent-kit"))
        subprocess.run(["git", "init", "-q", self.repo], check=True)
        self.git("remote", "add", "origin", URL)
        Path(self.repo, ".agent-kit.toml").write_text('[pm]\npm_dir = "docs"\n', encoding="utf-8")

    def git(self, *args: str) -> None:
        subprocess.run(["git", "-C", self.repo, *args], check=True)

    def user_file(self, text: str) -> None:
        Path(self.home, ".config", "agent-kit", "repos.toml").write_text(text, encoding="utf-8")

    def config(self, key: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(CONFIG), key],
            cwd=self.repo,
            env={**{k: v for k, v in os.environ.items() if k != "AGENT_KIT_REPOS"}, "HOME": self.home},
            capture_output=True,
            text=True,
            check=False,
        )

    def assert_paths(self, pm_dir: str, briefs_dir: str) -> None:
        for key, want in (("pm.pm_dir", pm_dir), ("pm.briefs_dir", briefs_dir)):
            got = self.config(key)
            self.assertEqual((got.returncode, got.stdout.strip()), (0, want), got.stderr)

    def assert_default(self):
        docs = os.path.join(self.repo, "docs")
        self.assert_paths(docs, os.path.join(docs, "tasks"))

    def test_absolute_entry_overrides_repo_config(self):
        hub = os.path.join(self.top, "hub")
        self.user_file(f'["{URL}"]\npm.pm_dir = "{hub}"\n')
        self.assert_paths(hub, os.path.join(hub, "tasks"))

    def test_home_relative_entry(self):
        self.user_file(f'["{URL}"]\npm.pm_dir = "~/hub"\npm.briefs_dir = "~/briefs"\n')
        self.assert_paths(os.path.join(self.home, "hub"), os.path.join(self.home, "briefs"))

    def test_entry_for_another_origin(self):
        self.user_file('["git@example.com:other/repo.git"]\npm.pm_dir = "/hub"\n')
        self.assert_default()

    def test_no_origin(self):
        self.user_file(f'["{URL}"]\npm.pm_dir = "/hub"\n')
        self.git("remote", "remove", "origin")
        self.assert_default()

    def test_no_file(self):
        self.assert_default()

    def test_bad_file_names_itself(self):
        for text in (
            "[broken",
            f'["{URL}"]\nrepo.base_branch = "x"\n',
            f'["{URL}"]\npm.max_workers = 1\n',
            f'["{URL}"]\npm.pm_dir = "relative"\n',
            f'["{URL}"]\npm.pm_dir = 1\n',
            'pm_dir = "/hub"\n',
        ):
            with self.subTest(text=text):
                self.user_file(text)
                got = self.config("pm.pm_dir")
                self.assertNotEqual(got.returncode, 0)
                self.assertIn("repos.toml", got.stderr)
                self.assertNotIn("Traceback", got.stderr)


if __name__ == "__main__":
    unittest.main()

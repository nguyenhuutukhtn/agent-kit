"""Unit tests for agentkit.supervisor.netcheck: NET_HOME setup, request claim, PATH guard, and runner."""

from __future__ import annotations

import contextlib
import io
import os
import sys
import tempfile
import unittest

from agentkit.supervisor import netcheck


class NetcheckTest(unittest.TestCase):
    """Supervisor netcheck environment, request claim, PATH check, and execution."""

    def setUp(self) -> None:
        """Create temporary directories for netcheck tests."""
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = self.temporary.name

    def test_setup_net_home_prunes_and_links_approved_caches(self) -> None:
        """NET_HOME removes unexpected items, keeps approved cache links, and refuses symlink HOME."""
        real_home = os.path.join(self.root, "real-home")
        playwright_source = os.path.join(real_home, ".cache", "ms-playwright")
        gradle_source = os.path.join(real_home, ".gradle")
        os.makedirs(playwright_source)
        os.makedirs(gradle_source)

        net_home = os.path.join(self.root, "netcheck-home")
        os.makedirs(os.path.join(net_home, ".cache", "junk-dir"))
        os.makedirs(os.path.join(net_home, "extra-dir"))
        with open(os.path.join(net_home, "stray.txt"), "w", encoding="utf-8") as handle:
            handle.write("x")
        with open(os.path.join(net_home, ".cache", "stray.txt"), "w", encoding="utf-8") as handle:
            handle.write("y")

        netcheck.setup_net_home(real_home, net_home)
        self.assertEqual(sorted(os.listdir(net_home)), [".cache", ".gradle"])
        self.assertEqual(os.listdir(os.path.join(net_home, ".cache")), ["ms-playwright"])
        self.assertEqual(os.readlink(os.path.join(net_home, ".cache", "ms-playwright")), playwright_source)
        self.assertEqual(os.readlink(os.path.join(net_home, ".gradle")), gradle_source)
        self.assertEqual(os.stat(net_home).st_mode & 0o777, 0o700)
        self.assertEqual(os.stat(os.path.join(net_home, ".cache")).st_mode & 0o777, 0o700)

        symlink_home = os.path.join(self.root, "symlink-home")
        os.symlink(net_home, symlink_home)
        with self.assertRaises(SystemExit) as raised:
            netcheck.setup_net_home(real_home, symlink_home)
        self.assertIn("refusing symlink netcheck HOME", str(raised.exception))

    def test_claim_net_request_moves_plain_file_and_refuses_links(self) -> None:
        """Request claim returns 1 when absent, 0 for regular files, and 2 for hardlinks."""
        logs_directory = os.path.join(self.root, "logs")
        private_directory = os.path.join(self.root, "private")
        os.makedirs(logs_directory)
        os.makedirs(private_directory)
        flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0)
        logs_descriptor = os.open(logs_directory, flags)
        self.addCleanup(os.close, logs_descriptor)

        claimed = os.path.join(private_directory, "netreq")
        self.assertEqual(netcheck.claim_net_request(logs_descriptor, "R.netreq", claimed), 1)

        request_path = os.path.join(logs_directory, "R.netreq")
        with open(request_path, "w", encoding="utf-8") as handle:
            handle.write("1\ncheck\n")
        self.assertEqual(netcheck.claim_net_request(logs_descriptor, "R.netreq", claimed), 0)
        self.assertFalse(os.path.exists(request_path))
        with open(claimed, encoding="utf-8") as handle:
            self.assertEqual(handle.read(), "1\ncheck\n")
        os.unlink(claimed)

        outside = os.path.join(self.root, "outside.txt")
        with open(outside, "w", encoding="utf-8") as handle:
            handle.write("secret\n")
        os.link(outside, request_path)
        capture = io.StringIO()
        with contextlib.redirect_stderr(capture):
            status = netcheck.claim_net_request(logs_descriptor, "R.netreq", claimed)
        self.assertEqual(status, 2)
        self.assertFalse(os.path.exists(claimed))
        self.assertIn("refusing request build/logs/R.netreq", capture.getvalue())

    def test_path_contains_repo_detects_direct_and_symlinked_entries(self) -> None:
        """PATH guard rejects directories inside repo (directly or via symlink) and allows outside."""
        repo = os.path.join(self.root, "repo")
        inside_bin = os.path.join(repo, "bin")
        outside_bin = os.path.join(self.root, "outside-bin")
        os.makedirs(inside_bin)
        os.makedirs(outside_bin)
        symlink_to_inside = os.path.join(self.root, "link-bin")
        os.symlink(inside_bin, symlink_to_inside)

        self.assertFalse(netcheck.path_contains_repo(repo, f"{outside_bin}{os.pathsep}/usr/bin"))
        self.assertTrue(netcheck.path_contains_repo(repo, f"{outside_bin}{os.pathsep}{repo}"))
        self.assertTrue(netcheck.path_contains_repo(repo, f"{outside_bin}{os.pathsep}{inside_bin}"))
        self.assertTrue(netcheck.path_contains_repo(repo, f"{outside_bin}{os.pathsep}{symlink_to_inside}"))

    def test_run_net_check_scrubs_env_caps_tail_and_handles_timeout_and_missing(self) -> None:
        """Netcheck runs in scrubbed env, keeps last 200 lines, returns 124 on timeout, 127 on ENOENT."""
        repo = os.path.join(self.root, "repo")
        os.makedirs(repo)
        output = os.path.join(self.root, "out.txt")
        script = (
            f'"{sys.executable}" -c '
            '"import os; '
            'print(\\"env=\\" + \\",\\".join(sorted(os.environ))); '
            '[print(f\\"line {index}\\") for index in range(250)]; '
            'raise SystemExit(7)"'
        )
        request = netcheck.NetCheckRequest(
            root=repo,
            command=script,
            timeout=10,
            output=output,
            path=os.environ.get("PATH", "/usr/bin:/bin"),
            home=os.path.join(self.root, "net-home"),
            lang="C.UTF-8",
            term="xterm",
            repo=repo,
        )
        status = netcheck.run_net_check(request)
        self.assertEqual(status, 7)
        with open(output, encoding="utf-8") as handle:
            lines = handle.read().splitlines()
        self.assertEqual(len(lines), 200)
        self.assertEqual(lines[0], "line 50")
        self.assertEqual(lines[-1], "line 249")

        missing_request = netcheck.NetCheckRequest(
            root=repo,
            command="/no/such/binary-for-netcheck",
            timeout=5,
            output=output,
            path="/usr/bin:/bin",
            home=os.path.join(self.root, "net-home"),
            lang="C.UTF-8",
            term="xterm",
            repo=repo,
        )
        self.assertEqual(netcheck.run_net_check(missing_request), 127)
        with open(output, encoding="utf-8") as handle:
            self.assertIn("netcheck:", handle.read())

        timeout_request = netcheck.NetCheckRequest(
            root=repo,
            command=f'"{sys.executable}" -c "import time; time.sleep(10)"',
            timeout=1,
            output=output,
            path="/usr/bin:/bin",
            home=os.path.join(self.root, "net-home"),
            lang="C.UTF-8",
            term="xterm",
            repo=repo,
        )
        self.assertEqual(netcheck.run_net_check(timeout_request), 124)


if __name__ == "__main__":
    unittest.main()

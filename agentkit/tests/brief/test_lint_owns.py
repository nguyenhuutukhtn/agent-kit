"""Unit tests for Owns lint regression and suite-map row checks."""

from __future__ import annotations

import os
import tempfile
import unittest
from types import SimpleNamespace
from typing import Any, cast
from unittest import mock

from agentkit.brief import checks
from agentkit.brief.git_ref import Ref
from agentkit.brief.owns import owns_paths_with_new


class _OwnsHost:
    """Minimal lint host for exercising Owns checks without git."""

    def __init__(self, root: str = "") -> None:
        """Initialise fake host state for ``root``.

        Args:
            root: repository root directory.
        """
        self.args = SimpleNamespace(root=root)
        self.repo_rel = [""]
        self.worktrees: dict[str, str] = {}
        self.refs: list[Ref] = [cast(Any, SimpleNamespace(valid=True))]
        self.owns: list[str] = []
        self.split_acceptance: str | None = None
        self.findings: list[tuple[str, str, str]] = []

    def error(self, field: str, text: str) -> None:
        """Record a lint error.

        Args:
            field: finding field.
            text: finding message.
        """
        self.findings.append(("error", field, text))

    def warn(self, field: str, text: str) -> None:
        """Record a lint warning.

        Args:
            field: finding field.
            text: finding message.
        """
        self.findings.append(("warn", field, text))

    def verify_suites(self, text: str) -> set[str] | None:
        """Return no Verify suites.

        Args:
            text: full markdown brief text.
        """
        return None

    def refs_for_repo(self, index: int) -> list[Ref]:
        """Return no refs for repository ``index``.

        Args:
            index: 0-based repository index.
        """
        return []

    def worktree_in(self, wt: str, path: str) -> str | None:
        """Return no worktree path.

        Args:
            wt: worktree directory.
            path: repo-relative path.
        """
        return None

    def workspace_root_path(self, path: str) -> bool:
        """Return False (no workspace root file).

        Args:
            path: workspace-relative path.
        """
        return False

    def task_refs(self) -> list[Ref]:
        """Return no task refs."""
        return []

    def owns_names_file(self, path: str) -> bool:
        """Return False so fixtures are not classified as single-file Owns.

        Args:
            path: repo-relative Owns path.
        """
        return False

    def path_state(self, path: str) -> str:
        """Return ``'ok'`` so existence checks stay quiet.

        Args:
            path: repo-relative Owns path.
        """
        return "ok"

    def worktree_has(self, path: str) -> bool:
        """Return False (no task worktree).

        Args:
            path: repo-relative Owns path.
        """
        return False

    def has_existing_ancestor_dir(self, path: str, allow_root: bool = False) -> bool:
        """Return False (no existing ancestor).

        Args:
            path: repo-relative Owns path.
            allow_root: whether the repository root counts.
        """
        return False

    def stripped_forms(self, path: str) -> list[tuple[int, str]]:
        """Return the repository-relative candidate form.

        Args:
            path: repo-relative Owns path.
        """
        return [(0, path)]


class TestOwnsLintChecks(unittest.TestCase):
    """Tests for parser-drop detection and suite-map coverage warnings."""

    def test_forced_parser_drop_is_an_owns_error(self) -> None:
        host = _OwnsHost()
        with mock.patch.object(checks, "owns_paths_with_new", return_value=[("kept.py", False)]):
            checks.check_owns(host, "Owns: `kept.py`, `dropped.py`\n")
        self.assertEqual(host.findings, [("error", "Owns", "dropped.py is missing from the parsed Owns paths")])

    def test_owns_map_rows_warn_for_unmapped_and_new_paths(self) -> None:
        with tempfile.TemporaryDirectory() as root:
            os.makedirs(os.path.join(root, "test"))
            with open(os.path.join(root, "test", "suite-map.txt"), "w", encoding="utf-8") as handle:
                handle.write("mapped.py mapped-suite\n")
            host = _OwnsHost(root)
            host.owns = [path for path, _ in owns_paths_with_new("`mapped.py`, `unmapped.py`, `new.py` (new)")]
            checks.check_owns_map_rows(host)
        self.assertEqual(
            host.findings,
            [
                ("warn", "Owns", "unmapped.py has no test/suite-map.txt row; the check will run every suite"),
                ("warn", "Owns", "new.py has no test/suite-map.txt row; the check will run every suite"),
            ],
        )


if __name__ == "__main__":
    unittest.main()

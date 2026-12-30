"""Brief linter orchestrator coordinating refs, worktrees and check modules."""

from __future__ import annotations

import os
import posixpath
import re
from typing import Any

import agentkit.brief.checks as checks
import agentkit.brief.verify_checks as verify_checks
from agentkit.brief.checks import (
    BUG_REQUIRED_SECTIONS,
    TESTER_DIRS,
    TESTER_DISALLOWED,
    TESTER_EXTS,
    TESTER_ID_RE,
    TODO_RE,
)
from agentkit.brief.git_ref import Ref, git, load_worktrees, workspace_root_path, worktree_in
from agentkit.brief.markdown import header_segment, legacy_tooling_warnings, section_text, unfenced, unwrap_backticks
from agentkit.brief.owns import counted_owns
from agentkit.brief.shell import parse_read_only_token, runs_check, skip_package_flags, tokenize_segment
from agentkit.shared.paths import looks_like_new_file

BASE_RE = re.compile(r"^(origin/)?[A-Za-z0-9._/-]+$")

__all__ = [
    "BASE_RE",
    "BUG_REQUIRED_SECTIONS",
    "TESTER_DIRS",
    "TESTER_DISALLOWED",
    "TESTER_EXTS",
    "TESTER_ID_RE",
    "TODO_RE",
    "LintError",
    "Linter",
]


class LintError(Exception):
    """Raised on fatal brief lint errors."""


class Linter:
    """Stateful brief linter collecting errors and warnings for one brief file."""

    def __init__(self, args: Any) -> None:
        """Initialise linter state from parsed CLI arguments.

        Args:
            args: namespace with ``root``, ``mode``, ``repo``, ``brief``, ``id``,
                ``base_branch``, ``branch_prefix``, and optional ``worktree``.
        """
        self.args = args
        self.findings: list[tuple[str, str, str]] = []
        self.workspace = args.mode == "workspace"
        self.repo_rel: list[str] = list(args.repo)
        if self.workspace:
            self.repos = [os.path.join(args.root, repo) for repo in self.repo_rel]
        else:
            self.repos = [args.root]
            self.repo_rel = [""]
        self.worktrees = self.load_worktrees()
        self.verify_wt = ""
        self.verify_refs: list[Ref] = []
        self.refs: list[Ref] = []
        self.parent_refs: list[Ref] = []
        self.parent_id = ""
        self.owns: list[str] = []
        self.size_reason = ""
        self.size_hint = ""
        self.reported = False
        self.split_acceptance: str | None = None

    def error(self, field: str, text: str) -> None:
        """Record an error finding for ``field``.

        Args:
            field: brief header or section name.
            text: diagnostic message.
        """
        self.findings.append(("error", field, text))

    def warn(self, field: str, text: str) -> None:
        """Record a warning finding for ``field``.

        Args:
            field: brief header or section name.
            text: diagnostic message.
        """
        self.findings.append(("warn", field, text))

    def report(self) -> int:
        """Print findings and summary line, returning 1 if any error occurred.

        Returns:
            Exit code 1 when errors exist, otherwise 0.
        """
        if not self.reported:
            self.reported = True
            if self.size_reason:
                field = "split accepted" if self.split_acceptance else "split before launch"
                reason = self.size_reason + (f" ({self.split_acceptance})" if self.split_acceptance else "")
                self.findings.append(("warn", field, reason))
        errors = sum(1 for level, _, _ in self.findings if level == "error")
        warnings = sum(1 for level, _, _ in self.findings if level == "warn")
        for level, field, text in self.findings:
            print(f"{level}: {field}: {text}")
        if self.size_hint:
            print(self.size_hint)
        print(f"lint: {errors} errors, {warnings} warnings")
        return 1 if errors else 0

    def run(self, text: str) -> int:
        """Run all lint checks against ``text`` and print the report.

        Args:
            text: full markdown brief contents.

        Returns:
            Exit code 0 on clean/warnings-only lint, or 1 on errors.
        """
        size = (header_segment(text, "Size") or "").strip().upper()
        checks.check_lane_and_split(self, text, size)
        checks.check_stages(self, text)
        checks.check_consumers(self, text)
        body_sections = "\n".join(section_text(unfenced(text), name) or "" for name in ("Input", "Output"))
        self.findings += [("warn", "Output", message) for message in legacy_tooling_warnings(body_sections)]
        checks.check_bug(self, text)
        self.size_reason = checks.size_warning(text, size)
        checks.check_owns_size(self, text, size)
        if size == "L":
            self.size_hint = "hint: Size L with one Owns set stays one chain; set a 150 min cap"
        if self.check_base(text) is None or not self.check_parent(text):
            return self.report()
        checks.check_tester(self, text)
        checks.check_owns(self, text)
        checks.check_owns_map_rows(self)
        checks.check_read_only(self, text)
        verify_checks.check_verify(self, text)
        checks.check_output_report(self, text)
        checks.check_mapped_suites(self, text)
        return self.report()

    def mapped_suites(self, path: str) -> list[str]:
        """Return named test suites mapped to ``path`` by ``test/suite-map.txt``.

        Args:
            path: repo-relative Owns path or glob pattern.

        Returns:
            Ordered list of existing suite basenames.
        """
        return checks.mapped_suites(self.args.root, path)

    def verify_suites(self, text: str) -> set[str] | None:
        """Return suite names run via ``bash/sh`` in Verify, or ``None`` on parse error.

        Args:
            text: full markdown brief text.

        Returns:
            Set of suite basenames, or ``None``.
        """
        return verify_checks.verify_suites(self, text)

    def raw_base(self, text: str) -> str:
        """Return the unwrapped ``Base:`` header value, or empty string if absent.

        Args:
            text: full markdown brief text.

        Returns:
            Unwrapped base branch string.
        """
        value = header_segment(text, "Base")
        return unwrap_backticks(value) if value is not None else ""

    def check_base(self, text: str) -> str | None:
        """Validate the Base branch name and resolve git base refs for every repo.

        Args:
            text: full markdown brief text.

        Returns:
            Normalised base branch name, or ``None`` on error.
        """
        if self.workspace and not self.repos:
            self.error("Repo", "workspace brief requires Repo")
            return None
        raw = self.raw_base(text)
        if not raw:
            if self.workspace:
                self.error("Base", "workspace brief requires a Base header")
                return None
            raw = self.args.base_branch
        judge = re.sub(r"(?<!/)@[^@/]+$", "", raw)
        if not BASE_RE.match(judge):
            self.error("Base", f"{raw} is not a valid branch name")
            return None
        if judge.startswith("origin/"):
            judge = judge[len("origin/") :]
        self.start_refs(judge)
        return judge

    def start_refs(self, base: str) -> None:
        """Initialise and resolve base ``Ref`` objects for all target repositories.

        Args:
            base: normalised base branch name.
        """
        self.refs = [Ref(repo, base) for repo in self.repos] if base else []
        for ref in self.refs:
            ref.resolve()
            if not ref.valid:
                label = (
                    os.path.basename(ref.repo) if not self.workspace else ref.repo[len(self.args.root) :].lstrip("/")
                )
                self.error("Base", f"{ref.name} does not exist in {label}")

    def _resolve_parent_ref(self, repo: str, parent_branch: str) -> Ref:
        parent_ref = Ref(repo, "", name="refs/heads/" + parent_branch)
        parent_ref.resolve()
        if not parent_ref.valid and "origin" in git(repo, "remote").stdout.split():
            remote_ref = Ref(repo, "", name="refs/remotes/origin/" + parent_branch)
            remote_ref.resolve()
            if remote_ref.valid:
                return remote_ref
        return parent_ref

    def check_parent(self, text: str) -> bool:
        """Validate the optional ``Parent:`` header and resolve parent branch refs.

        Args:
            text: full markdown brief text.

        Returns:
            True when Parent is absent, ``none``, or resolves cleanly; False on error.
        """
        raw = header_segment(text, "Parent")
        if raw is None or not any(ref.valid for ref in self.refs):
            return True
        value = unwrap_backticks(raw)
        if not value:
            self.error("Parent", "Parent header is empty")
            return False
        if value.lower() == "none":
            return True
        if not BASE_RE.match(value) or ".." in value.split("/"):
            self.error("Parent", f"{value} is not a valid parent task ID")
            return False
        self.parent_id = value
        parent_branch = self.args.branch_prefix + value
        self.parent_refs = [self._resolve_parent_ref(repo, parent_branch) for repo in self.repos]
        if not any(pref.valid for pref in self.parent_refs):
            self.error("Parent", f"branch {parent_branch} does not exist")
            return False
        return True

    def task_refs(self) -> list[Ref]:
        """Return resolved task branch refs for all target repositories.

        Returns:
            List of resolved ``Ref`` objects matching ``refs/heads/<prefix><id>``.
        """
        task_id = self.args.id or os.path.splitext(os.path.basename(self.args.brief))[0]
        result: list[Ref] = []
        for ref in self.refs:
            task_ref = Ref(ref.repo, "", name="refs/heads/" + self.args.branch_prefix + task_id)
            task_ref.resolve()
            result.append(task_ref)
        return result

    def refs_for_repo(self, index: int) -> list[Ref]:
        """Return ordered refs for repository ``index`` (parent first, then base).

        Args:
            index: 0-based index into ``self.refs``.

        Returns:
            List of valid ``Ref`` instances.
        """
        ordered: list[Ref] = []
        if index < len(self.parent_refs) and self.parent_refs[index].valid:
            ordered.append(self.parent_refs[index])
        if self.refs[index].valid:
            ordered.append(self.refs[index])
        return ordered

    def owns_names_file(self, path: str) -> bool:
        """Return True for an existing file or a non-directory path whose name looks like a file.

        Args:
            path: repo-relative path from ``Owns:``.

        Returns:
            True when ``path`` names a single file.
        """
        full = self.worktree_file(path)
        return self.owns_is_file(path) or (
            not self.path_exists(path, "tree") and not (full and os.path.isdir(full)) and looks_like_new_file(path)
        )

    def owns_is_file(self, path: str) -> bool:
        """Return True when ``path`` exists as a blob on a ref or regular file in a worktree.

        Args:
            path: repo-relative path to check.

        Returns:
            True if ``path`` is a file.
        """
        if self.path_exists(path, "blob"):
            return True
        full = self.worktree_file(path)
        return full is not None and os.path.isfile(full)

    def has_existing_ancestor_dir(self, path: str, allow_root: bool = False) -> bool:
        """Return True when an ancestor directory of ``path`` exists on a valid ref.

        Args:
            path: repo-relative path to inspect.
            allow_root: whether the repository root counts as an existing ancestor.

        Returns:
            True when an existing ancestor directory is found.
        """
        if not path or path.startswith("/") or ".." in path.split("/"):
            return False
        for index, candidate in self.stripped_forms(path):
            if not candidate or candidate.startswith("/") or ".." in candidate.split("/"):
                continue
            for ref in self.refs_for_repo(index):
                if self._ref_has_ancestor(ref, candidate, allow_root):
                    return True
        return False

    def _ref_has_ancestor(self, ref: Ref, candidate: str, allow_root: bool) -> bool:
        parent = posixpath.dirname(candidate)
        while parent not in ("", "."):
            if ref.kind(parent) == "tree":
                return True
            next_parent = posixpath.dirname(parent)
            if next_parent == parent:
                break
            parent = next_parent
        return allow_root and ref.valid

    def stripped_forms(self, path: str) -> list[tuple[int, str]]:
        """Return candidate ``(repo_index, relative_path)`` pairs to try for ``path``.

        Args:
            path: path written in the brief.

        Returns:
            Ordered list of ``(repo_index, candidate_path)`` pairs.
        """
        forms: list[tuple[int, str]] = []
        if self.workspace:
            for index, repo in enumerate(self.repo_rel):
                if repo and (path == repo or path.startswith(repo + "/")):
                    stripped = path[len(repo) + 1 :] if path != repo else "."
                    if stripped:
                        forms.append((index, stripped))
        for index in range(len(self.refs)):
            forms.append((index, path))
        return forms

    def path_state(self, path: str) -> str:
        """Return ``'ok'`` if ``path`` exists on a ref, ``'parent'`` if only its parent does, else ``''``.

        Args:
            path: repo-relative path to inspect.

        Returns:
            One of ``"ok"``, ``"parent"``, or ``""``.
        """
        state = ""
        for index, candidate in self.stripped_forms(path):
            for ref in self.refs_for_repo(index):
                if ref.kind(candidate) in ("blob", "tree"):
                    return "ok"
                parent = posixpath.dirname(candidate) or "."
                if parent == "." or ref.kind(parent) == "tree":
                    state = "parent"
        return state

    def path_exists(self, path: str, kind: str | None = None) -> bool:
        """Return True when ``path`` exists on a ref, optionally filtered by git kind.

        Args:
            path: repo-relative path to inspect.
            kind: optional git object kind filter.

        Returns:
            True if a matching entry exists.
        """
        if path in ("", "."):
            return kind in (None, "tree")
        for index, candidate in self.stripped_forms(path):
            for ref in self.refs_for_repo(index):
                if candidate == "." and kind in (None, "tree"):
                    return True
                found = ref.kind(candidate)
                if found and (kind is None or found == kind):
                    return True
        return False

    def load_worktrees(self) -> dict[str, str]:
        """Load task worktree paths per repo (key ``""`` in repo mode) for a started task.

        Returns:
            Mapping of relative repo path to existing worktree directory.
        """
        task_id = self.args.id or os.path.splitext(os.path.basename(self.args.brief))[0]
        worktree = getattr(self.args, "worktree", "") or ""
        return load_worktrees(self.args.root, self.workspace, task_id, worktree)

    def worktree_in(self, wt: str, path: str) -> str | None:
        """Resolve ``path`` inside worktree ``wt``, returning ``None`` if absent or escaping.

        Args:
            wt: worktree directory path.
            path: repo-relative path.

        Returns:
            Existing path inside ``wt``, or ``None``.
        """
        return worktree_in(wt, path)

    def worktree_file(self, path: str) -> str | None:
        """Return the absolute path of ``path`` inside the task worktree, or ``None``.

        Args:
            path: repo-relative or workspace-prefixed path.

        Returns:
            Existing path inside a worktree, or ``None``.
        """
        if not self.worktrees:
            return None
        for index, candidate in self.stripped_forms(path):
            full = self.worktree_in(self.worktrees.get(self.repo_rel[index], ""), candidate)
            if full is not None:
                return full
        return None

    def worktree_has(self, path: str) -> bool:
        """Return True when ``path`` exists inside the task worktree.

        Args:
            path: repo-relative or workspace-prefixed path.

        Returns:
            True when found in a task worktree.
        """
        return self.worktree_file(path) is not None

    def workspace_root_path(self, path: str) -> bool:
        """Return True when ``path`` exists inside the workspace root directory.

        Args:
            path: candidate path relative to the workspace root.

        Returns:
            True in workspace mode when ``path`` resolves inside ``self.args.root``.
        """
        return workspace_root_path(self.args.root, self.workspace, path)

    def owns_covers(self, path: str) -> bool:
        """Return True when ``path`` matches or shares a directory prefix with an Owns entry.

        Args:
            path: repo-relative path to check.

        Returns:
            True when covered by ``self.owns``.
        """
        return checks.owns_covers(self.owns, path)

    def counted_owns(self, owns: str) -> tuple[list[str], list[str]]:
        """Split Owns paths into counted and excluded paths.

        Args:
            owns: raw ``Owns:`` header value.

        Returns:
            Tuple of ``(counted_paths, excluded_paths)``.
        """
        return counted_owns(owns)

    def read_only_token(self, token: str, tail: str) -> tuple[str | None, int | None, int | None]:
        """Parse a Read-only token into ``(path, start, end)``.

        Args:
            token: trimmed text inside a backtick span.
            tail: text following the backtick span.

        Returns:
            Tuple of ``(path, start_line, end_line)``.
        """
        return parse_read_only_token(token, tail)

    @staticmethod
    def runs_check(command: str, check: str) -> bool:
        """Return True when ``check`` matches ``command`` or any segment of it.

        Args:
            command: Verify command string.
            check: configured ``repo.check`` string.

        Returns:
            True if any normalised segment matches ``check``.
        """
        return runs_check(command, check)

    def tokens(self, segment: str) -> list[str]:
        """Tokenise a shell segment with ``shlex.split``.

        Args:
            segment: shell command segment.

        Returns:
            List of shell words, or empty list on parse error.
        """
        return tokenize_segment(segment)

    def skip_package_flags(self, words: list[str], index: int) -> int:
        """Advance past package-manager flags including path/scope values.

        Args:
            words: argument list following the package manager.
            index: starting index.

        Returns:
            Index of the first non-flag word.
        """
        return skip_package_flags(words, index)

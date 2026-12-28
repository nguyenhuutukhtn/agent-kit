"""Lint checks for the ``## Verify`` section of an agent-kit brief."""

from __future__ import annotations

import json
import os
import posixpath
import re
import shutil
import subprocess
from typing import Any, Protocol, cast

import agentkit.brief.shell as shell
from agentkit.brief.git_ref import Ref, git, worktree_in
from agentkit.brief.markdown import header_segment
from agentkit.brief.verify_runner import load_brief_module

_WHOLE_SUITE_HINT = (
    "Verify runs the feature tests only: list the suite-map tests for the Owns paths "
    "(the full suite runs once at `agent-task check`); a rare exception is `Verify-full: yes — <reason>`"
)


class VerifyHost(Protocol):
    """Linter state and callbacks used by Verify section checks."""

    args: Any
    workspace: bool
    repo_rel: list[str]
    worktrees: dict[str, str]
    refs: list[Ref]
    parent_id: str
    verify_refs: list[Ref]
    verify_wt: str

    def error(self, field: str, text: str) -> None:
        """Record a lint error finding.

        Args:
            field: brief header or section name.
            text: diagnostic message.
        """
        ...

    def refs_for_repo(self, index: int) -> list[Ref]:
        """Return ordered refs (parent then base) for repository ``index``.

        Args:
            index: 0-based repository index.
        """
        ...

    def owns_covers(self, path: str) -> bool:
        """Return True when ``path`` is covered by the brief's Owns entries.

        Args:
            path: repo-relative path to check.
        """
        ...


def kit_config(root: str, key: str) -> str:
    """Query ``agent-kit config <key>`` in ``root``, returning ``""`` on failure.

    Args:
        root: repository or workspace root directory.
        key: dotted configuration key.

    Returns:
        Trimmed config value string, or empty string if unavailable.
    """
    try:
        done = subprocess.run(
            ["agent-kit", "config", key],
            cwd=root,
            capture_output=True,
            text=True,
            timeout=20,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    return done.stdout.strip() if done.returncode == 0 else ""


def verify_suites(host: VerifyHost, text: str) -> set[str] | None:
    """Return suite names run via ``bash/sh test/<name>.sh`` in Verify, or ``None`` on parse error.

    Args:
        host: linter instance providing workspace and repo metadata.
        text: full markdown brief text.

    Returns:
        Set of suite basenames referenced by Verify commands, or ``None`` if Verify fails to parse.
    """
    brief_lib = load_brief_module()
    try:
        if host.workspace and len(host.repo_rel) > 1:
            pairs = cast(
                "list[tuple[str, str]]",
                brief_lib.verify_spec(text, {repo: repo for repo in host.repo_rel}, must_exist=False),
            )
            commands = [command for command, _ in pairs]
        else:
            commands = cast("tuple[list[str], str]", brief_lib.verify_spec(text, host.args.root, must_exist=False))[0]
    except brief_lib.BriefError:
        return None
    found: set[str] = set()
    for command in commands:
        found.update(_suites_in_command(command))
    return found


def _suites_in_command(command: str) -> set[str]:
    """Extract suite names from shell segments invoking ``bash/sh test/<suite>.sh``."""
    found: set[str] = set()
    for segment in shell.split_segments(command):
        words = shell.tokenize_segment(shell.clean_segment(segment))
        while words and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", words[0]):
            words = words[1:]
        if len(words) > 1 and words[0] in ("bash", "sh"):
            rest = [word for word in words[1:] if not word.startswith("-")]
            match = re.fullmatch(r"(?:\./)?test/([\w.-]+)\.sh", rest[0]) if rest else None
            if match:
                found.add(match.group(1))
    return found


def verify_full_allowed(host: VerifyHost, text: str) -> bool:
    """Validate optional ``Verify-full: yes — <reason>`` header and return whether it allows full-suite Verify.

    Args:
        host: linter instance used to record header format errors.
        text: full markdown brief text.

    Returns:
        True when a valid ``Verify-full: yes — <reason>`` header is present.
    """
    value = header_segment(text, "Verify-full")
    if value is None:
        return False
    match = re.fullmatch(r"yes(?:\s+(?:—|-)\s+(.+?))?\s*", value.strip())
    if not match:
        host.error("Verify-full", "must be `yes — <reason>`")
        return False
    reason = match.group(1) or header_segment(text, "Reason")
    if not reason or not reason.strip():
        host.error("Verify-full", "Verify-full: yes needs a reason (`yes — <reason>`)")
        return False
    return True


def check_whole_suite(host: VerifyHost, command: str) -> None:
    """Reject Verify commands that run the entire test suite instead of feature suites.

    Args:
        host: linter instance used to record errors and query repo config.
        command: single Verify command line.
    """
    check = kit_config(host.args.root, "repo.check")
    if shell.SUITE_GLOB.search(command):
        host.error("Verify", "whole-suite Verify (loop or glob over all test files): " + _WHOLE_SUITE_HINT)
    elif shell.FULL_CHECK.search(command) or (check and shell.runs_check(command, check)):
        host.error("Verify", "whole-suite Verify (full-check command): " + _WHOLE_SUITE_HINT)


def check_suite_count(host: VerifyHost, suite_files: dict[str, set[str]]) -> None:
    """Reject Verify groups listing more suite files than ``verify.max_suites`` (default 4).

    Args:
        host: linter instance used to record errors and query config.
        suite_files: mapping of Verify cwd to set of suite file paths found in its commands.
    """
    configured = kit_config(host.args.root, "verify.max_suites")
    limit = int(configured) if configured.isdigit() and int(configured) > 0 else 4
    for files in suite_files.values():
        if len(files) > limit:
            host.error(
                "Verify",
                f"whole-suite Verify ({len(files)} suite files, max {limit}): " + _WHOLE_SUITE_HINT,
            )


def verify_path_exists(host: VerifyHost, path: str, kind: str | None = None) -> bool:
    """Check whether ``path`` exists in the active Verify worktree, refs, or ignored local disk path.

    Args:
        host: linter instance carrying active ``verify_refs`` and ``verify_wt``.
        path: repo-relative path to probe.
        kind: optional git object kind filter (e.g. ``"tree"``).

    Returns:
        True if the path exists with a matching kind.
    """
    if path in ("", "."):
        return any(ref.valid for ref in host.verify_refs) and kind in (None, "tree")
    if host.verify_wt:  # a known task worktree is authoritative for existence
        wt_full = worktree_in(host.verify_wt, path)
        if wt_full is None:
            return False
        return kind != "tree" or os.path.isdir(wt_full)
    for ref in host.verify_refs:
        found = ref.kind(path)
        if found and (kind is None or found == kind):
            return True
    return _ignored_disk_path_exists(host, path, kind)


def _ignored_disk_path_exists(host: VerifyHost, path: str, kind: str | None) -> bool:
    """Allow git-ignored directories/files on disk (such as build artefacts) during Verify checks."""
    primary = host.verify_refs[0] if host.verify_refs else None
    if primary is None or not primary.valid or path.startswith("/") or ".." in path.split("/"):
        return False
    disk_path = os.path.join(primary.repo, *path.split("/"))
    exists = os.path.isdir(disk_path) if kind == "tree" else os.path.exists(disk_path)
    if not exists:
        return False
    ignored = git(primary.repo, "check-ignore", "-q", "--", path)
    return ignored.returncode == 0


def check_command_path(host: VerifyHost, head: str, cwd: str) -> None:
    """Check that a slash-containing executable path exists or is covered by Owns.

    Args:
        host: linter instance.
        head: command path token containing ``/``.
        cwd: current repo-relative working directory.
    """
    relative = shell.normalise_path(cwd, head) if not head.startswith("/") else head
    if any(part == "node_modules" for part in relative.split("/")):
        return
    if head.startswith("/") and os.access(relative, os.X_OK):
        return
    if not verify_path_exists(host, relative) and not host.owns_covers(relative):
        host.error("Verify", f"{head} does not exist")


def package_scripts(host: VerifyHost, cwd: str) -> dict[str, Any] | None:
    """Read the ``scripts`` table from ``package.json`` at ``cwd`` on the worktree or Verify refs.

    Args:
        host: linter instance.
        cwd: repo-relative directory holding ``package.json``.

    Returns:
        Dictionary of npm/pnpm/yarn scripts, or ``None`` if ``package.json`` is missing or invalid.
    """
    path = posixpath.join(cwd, "package.json") if cwd not in ("", ".") else "package.json"
    text = _read_verify_text(host, path)
    if text is None:
        return None
    try:
        value: object = json.loads(text)
    except ValueError:
        return None
    if not isinstance(value, dict):
        return {}
    scripts: object = cast("dict[str, object]", value).get("scripts")
    return cast("dict[str, Any]", scripts) if isinstance(scripts, dict) else {}


def _read_verify_text(host: VerifyHost, path: str) -> str | None:
    """Read a text file from the active Verify worktree or Verify refs."""
    full = worktree_in(host.verify_wt, path)
    if full is not None and os.path.isfile(full):
        try:
            with open(full, encoding="utf-8", errors="replace") as handle:
                return handle.read()
        except (OSError, UnicodeError):
            return None
    if not host.verify_wt:
        for ref in host.verify_refs:
            text = ref.show(path)
            if text is not None:
                return text
    return None


def _resolve_package_cwd(head: str, words: list[str], cwd: str) -> str | None:
    """Resolve package-manager directory flag; return ``None`` when workspace filtering skips script check."""
    directory_flags = {"pnpm": ("-C", "--dir"), "npm": ("--prefix",), "yarn": ("--cwd",)}.get(head, ())
    package_cwd = cwd
    index = 0
    while index < len(words) and words[index].startswith("-") and words[index] != "--":
        word = words[index]
        flag, equals, value = word.partition("=")
        if flag in ("--filter", "-F", "--workspace"):
            return None
        if flag in directory_flags:
            if not equals and index + 1 < len(words):
                value = words[index + 1]
            if value:
                package_cwd = shell.normalise_path(cwd, value)
        index += 2 if word in shell.PACKAGE_VALUE_FLAGS else 1
    return package_cwd


def check_package(host: VerifyHost, head: str, words: list[str], cwd: str) -> None:
    """Check that a ``pnpm``/``npm``/``yarn`` script invocation exists in ``package.json``.

    Args:
        host: linter instance.
        head: package manager binary name.
        words: argument words after ``head``.
        cwd: current repo-relative working directory.
    """
    if any(word in ("exec", "dlx", "install") for word in words):
        return
    package_cwd = _resolve_package_cwd(head, words, cwd)
    if package_cwd is None:
        return
    index = shell.skip_package_flags(words, 0)
    if index >= len(words):
        return
    sub = words[index]
    if sub in shell.PACKAGE_SKIP:
        return
    if sub == "run":
        index = shell.skip_package_flags(words, index + 1)
        if index >= len(words):
            return
        sub = words[index]
    scripts = package_scripts(host, package_cwd)
    label = f"{head} run {sub}" if "run" in words[: index + 1] else f"{head} {sub}"
    if scripts is None:
        host.error("Verify", f"no package.json at {package_cwd} for {label}")
    elif sub not in scripts:
        host.error("Verify", f"{label}: package.json has no script {sub}")


def check_interpreter(host: VerifyHost, words: list[str], cwd: str) -> None:
    """Check that a script file passed to ``bash``/``sh``/``node``/``python3`` exists or is in Owns.

    Args:
        host: linter instance.
        words: argument words after the interpreter binary.
        cwd: current repo-relative working directory.
    """
    index = 0
    while index < len(words):
        word = words[index]
        if word in ("-m", "--module", "-e", "-c", "--eval", "--command"):
            return  # module name or inline code needs no script file
        if word in ("-o", "-r", "--require", "-p", "--print"):
            index += 2
            continue
        if word.startswith("-"):
            index += 1
            continue
        if any(char in word for char in shell.META_CHARS):
            return
        path = shell.normalise_path(cwd, word)
        if not verify_path_exists(host, path) and not host.owns_covers(path):
            host.error("Verify", f"{word} does not exist and is not in Owns")
        return


def _check_cd_target(host: VerifyHost, words: list[str], cwd: str) -> str:
    """Validate a ``cd`` command segment and return the resulting working directory."""
    target = words[1] if len(words) > 1 else ""
    if not target or target.startswith("-"):
        return cwd
    if target.startswith("/"):
        if not os.path.isdir(target):
            host.error("Verify", f"cd {target} does not exist")
        return cwd
    resolved = shell.normalise_path(cwd, target)
    if not verify_path_exists(host, resolved, kind="tree"):
        host.error("Verify", f"cd {target} does not exist")
    return resolved


def check_segment(host: VerifyHost, segment: str, cwd: str) -> str:
    """Check one shell command segment and return the cwd subsequent segments run in.

    Args:
        host: linter instance.
        segment: single shell command segment.
        cwd: current repo-relative working directory.

    Returns:
        Updated repo-relative working directory.
    """
    cleaned = shell.clean_segment(segment)
    if not cleaned or "$(" in cleaned:
        return cwd
    words = shell.tokenize_segment(cleaned)
    index = 0
    while index < len(words) and (words[index] in ("!", "(") or re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", words[index])):
        index += 1
    words = words[index:]
    if not words:
        return cwd
    head = words[0]
    if head == "cd":
        return _check_cd_target(host, words, cwd)
    if head in ("pnpm", "npm", "yarn"):
        check_package(host, head, words[1:], cwd)
    elif head in ("bash", "sh", "node", "python3", "python"):
        check_interpreter(host, words[1:], cwd)
    elif "/" in head:
        check_command_path(host, head, cwd)
    elif head not in shell.BASH_KEYWORDS and not shutil.which(head):
        host.error("Verify", f"unknown command {head}")
    return cwd


def _build_verify_ref_groups(host: VerifyHost) -> list[list[Ref]]:
    """Build per-repo ref lookup chains (task HEAD when checked out, parent, base)."""
    task_id = host.args.id or os.path.splitext(os.path.basename(host.args.brief))[0]
    task_branch = host.args.branch_prefix + task_id
    groups: list[list[Ref]] = []
    for index, base_ref in enumerate(host.refs):
        refs = host.refs_for_repo(index) if host.parent_id else [base_ref]
        branch = git(base_ref.repo, "symbolic-ref", "--quiet", "--short", "HEAD")
        if base_ref.valid and branch.returncode == 0 and branch.stdout.strip() == task_branch:
            head = Ref(base_ref.repo, "", name="HEAD")
            head.resolve()
            if head.valid:
                refs = [head] + (refs if host.parent_id else [])
        groups.append(refs)
    return groups


def _select_verify_cwd(host: VerifyHost, cwd: str, ref_groups: list[list[Ref]]) -> str | None:
    """Set active ``verify_refs``/``verify_wt`` for ``cwd`` and return relative dir, or ``None`` on error."""
    host.verify_refs = ref_groups[0]
    host.verify_wt = host.worktrees.get(host.repo_rel[0], "")
    if host.workspace and len(host.repo_rel) > 1:
        repo = next(
            (
                name
                for name in sorted(host.repo_rel, key=len, reverse=True)
                if cwd == name or cwd.startswith(name + "/")
            ),
            None,
        )
        relative = cwd[len(repo) :].lstrip("/") or "." if repo else cwd
        if repo is not None:
            host.verify_refs = ref_groups[host.repo_rel.index(repo)]
            host.verify_wt = host.worktrees.get(repo, "")
        if repo is None or not verify_path_exists(host, relative, kind="tree"):
            host.error("Verify", "Verify cwd must be a relative existing directory: " + cwd)
            return None
        return relative
    relative = os.path.relpath(cwd, host.args.root)
    if relative in ("", "."):
        relative = "."
    elif host.workspace and (relative == host.repo_rel[0] or relative.startswith(host.repo_rel[0] + "/")):
        relative = relative[len(host.repo_rel[0]) :].lstrip("/") or "."
    if not verify_path_exists(host, relative, kind="tree"):
        host.error("Verify", "Verify cwd must be a relative existing directory: " + relative)
        return None
    return relative


def check_verify(host: VerifyHost, text: str) -> None:
    """Validate the brief's ``## Verify`` section syntax, cwds, commands and suite caps.

    Args:
        host: linter instance carrying refs, worktrees and finding sink.
        text: full markdown brief text.
    """
    if not any(ref.valid for ref in host.refs):
        return
    brief_lib = load_brief_module()
    try:
        if host.workspace and len(host.repo_rel) > 1:
            repo_names = {repo: repo for repo in host.repo_rel}
            pairs = cast("list[tuple[str, str]]", brief_lib.verify_spec(text, repo_names, must_exist=False))
        else:
            commands, cwd = cast("tuple[list[str], str]", brief_lib.verify_spec(text, host.args.root, must_exist=False))
            pairs = [(command, cwd) for command in commands]
    except brief_lib.BriefError as exc:
        host.error("Verify", str(exc))
        return
    verify_full = verify_full_allowed(host, text)
    ref_groups = _build_verify_ref_groups(host)
    suite_files: dict[str, set[str]] = {}
    for command, cwd in pairs:
        relative = _select_verify_cwd(host, cwd, ref_groups)
        if relative is None:
            continue
        if shell.SELF_REFERENCE.search(command):
            host.error("Verify", "self-reference: agent-brief verify runs this list")
            continue
        if not verify_full:
            check_whole_suite(host, command)
            suite_files.setdefault(cwd, set()).update(shell.SUITE_FILE.findall(command))
        current = relative
        for segment in shell.split_segments(command):
            current = check_segment(host, segment, current)
    if not verify_full:
        check_suite_count(host, suite_files)

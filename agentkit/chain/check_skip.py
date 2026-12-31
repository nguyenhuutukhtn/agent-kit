"""Detect a no-code-change tree so `agent-task check` can skip `repo.check`."""

from __future__ import annotations

import fnmatch
import os
import subprocess
import sys
from collections.abc import Iterable

SKIP_LINE = "check skipped: no code change (docs, assets, or ignored paths only)"
STATIC_ASSET_EXTENSIONS = frozenset(
    {
        ".png",
        ".jpg",
        ".jpeg",
        ".gif",
        ".webp",
        ".svg",
        ".ico",
        ".bmp",
        ".tif",
        ".tiff",
        ".avif",
        ".heic",
        ".mp4",
        ".webm",
        ".mov",
        ".m4v",
        ".avi",
        ".mkv",
        ".ogv",
        ".mpg",
        ".mpeg",
        ".wmv",
        ".flv",
    }
)
_TEST_DIRECTORIES = ("test", "tests")
_MAX_SCAN_BYTES = 1_000_000


def is_ignored_path(path: str, ignore_patterns: Iterable[str]) -> bool:
    """Return True when a repo path matches any `repo.check_ignore_paths` pattern.

    Args:
        path: Repo-relative path to test.
        ignore_patterns: Glob patterns from `repo.check_ignore_paths`.

    Returns:
        True when the path is ignored by the check.
    """
    return any(fnmatch.fnmatchcase(path, pattern) for pattern in ignore_patterns)


def is_documentation(path: str) -> bool:
    """Return True for Markdown documentation files.

    Args:
        path: Repo-relative path to classify.

    Returns:
        True when the path ends with `.md` (case-insensitive).
    """
    return path.lower().endswith(".md")


def is_static_asset(path: str) -> bool:
    """Return True for image or video static assets.

    Args:
        path: Repo-relative path to classify.

    Returns:
        True when the path has a known image or video extension.
    """
    return os.path.splitext(path)[1].lower() in STATIC_ASSET_EXTENSIONS


def suite_map_marks_input(cwd: str, path: str) -> bool:
    """Return True when `test/suite-map.txt` maps a Markdown path to suites.

    Args:
        cwd: Repository root.
        path: Repo-relative Markdown path.

    Returns:
        True for an explicit suite/all mapping; `none` and `@self` do not mark input.
    """
    map_path = os.path.join(cwd, "test", "suite-map.txt")
    try:
        with open(map_path, encoding="utf-8") as handle:
            lines = handle.readlines()
    except OSError:
        return False
    for raw in lines:
        fields = raw.split("#", 1)[0].split()
        if len(fields) < 2:
            continue
        pattern, targets = fields[0], fields[1:]
        if not fnmatch.fnmatchcase(path, pattern):
            continue
        if targets == ["none"] or targets == ["@self"]:
            continue
        return True
    return False


def tests_reference_markdown(cwd: str, path: str) -> bool:
    """Return True when a top-level test directory mentions the Markdown path or basename.

    Args:
        cwd: Repository root.
        path: Repo-relative Markdown path.

    Returns:
        True when a readable text file under `test/` or `tests/` names the path.
    """
    needles = {path.encode("utf-8", "surrogateescape"), os.path.basename(path).encode("utf-8", "surrogateescape")}
    for directory in _TEST_DIRECTORIES:
        base = os.path.join(cwd, directory)
        if not os.path.isdir(base):
            continue
        for current, subdirectories, files in os.walk(base):
            subdirectories[:] = sorted(d for d in subdirectories if d not in (".git", "node_modules"))
            for name in sorted(files):
                if current == base and name == "suite-map.txt":
                    continue
                full = os.path.join(current, name)
                try:
                    if os.path.getsize(full) > _MAX_SCAN_BYTES:
                        continue
                    with open(full, "rb") as handle:
                        data = handle.read()
                except OSError:
                    continue
                if b"\0" in data:
                    continue
                if any(needle and needle in data for needle in needles):
                    return True
    return False


def markdown_is_test_input(cwd: str, path: str) -> bool:
    """Return True when the repo's tests may read a Markdown file as input.

    Args:
        cwd: Repository root.
        path: Repo-relative Markdown path.

    Returns:
        True for Markdown under test directories, mapped to suites, or named by tests.
    """
    if path.startswith(("test/", "tests/")):
        return True
    return suite_map_marks_input(cwd, path) or tests_reference_markdown(cwd, path)


def path_is_code(cwd: str, path: str, ignore_patterns: Iterable[str]) -> bool:
    """Classify one changed path as code (True) or non-code (False).

    Args:
        cwd: Repository root.
        path: Repo-relative changed path.
        ignore_patterns: Glob patterns from `repo.check_ignore_paths`.

    Returns:
        True when a full check must run for this path.
    """
    if is_ignored_path(path, ignore_patterns):
        return False
    if path.startswith(("test/", "tests/")):
        return True
    if is_documentation(path):
        return markdown_is_test_input(cwd, path)
    return not is_static_asset(path)


def _git_paths(cwd: str, arguments: list[str]) -> list[str] | None:
    """Run a NUL-separated git path listing and return its paths, or None on failure."""
    result = subprocess.run(
        ["git", "-C", cwd, *arguments],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    if result.returncode != 0:
        return None
    return [item.decode("utf-8", "surrogateescape") for item in result.stdout.split(b"\0") if item]


def changed_paths(cwd: str, base: str) -> list[str] | None:
    """Return committed, staged, unstaged and untracked paths against a base commit.

    Args:
        cwd: Repository root.
        base: Merge-base commit SHA.

    Returns:
        Sorted unique changed paths, or None when the base is missing or invalid.
    """
    if not base or base.startswith("-"):
        return None
    verify = subprocess.run(
        ["git", "-C", cwd, "rev-parse", "--verify", "--quiet", base + "^{commit}"],
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    if verify.returncode != 0 or not verify.stdout.strip():
        return None
    listings = (
        ["diff", "--name-only", "--no-renames", "-z", base],
        ["diff", "--name-only", "--no-renames", "--cached", "-z", base],
        ["ls-files", "--others", "--exclude-standard", "-z"],
    )
    paths: set[str] = set()
    for listing in listings:
        found = _git_paths(cwd, listing)
        if found is None:
            return None
        paths.update(found)
    return sorted(paths)


def evaluate(cwd: str, base: str, ignore_patterns: Iterable[str]) -> tuple[bool, str]:
    """Decide whether the tree changed no code and the check may be skipped.

    Args:
        cwd: Repository root.
        base: Merge-base commit SHA.
        ignore_patterns: Glob patterns from `repo.check_ignore_paths`.

    Returns:
        Tuple `(skip, detail)`; `detail` is the first code path or the skip reason.
    """
    patterns = list(ignore_patterns)
    paths = changed_paths(cwd, base)
    if paths is None:
        return False, "missing or invalid merge-base"
    for path in paths:
        if path_is_code(cwd, path, patterns):
            return False, path
    return True, SKIP_LINE


def main(argv: list[str]) -> int:
    """Print the skip line and exit 0 when no code changed; exit 1 to run the check.

    Args:
        argv: `["check", cwd, base_sha, ignore_patterns_raw]`.

    Returns:
        0 for a skipped check, 1 when the check must run, 2 on usage error.
    """
    if len(argv) != 4 or argv[0] != "check":
        return 2
    cwd, base, ignore_raw = argv[1], argv[2], argv[3]
    patterns = [line for line in ignore_raw.splitlines() if line]
    skip, _detail = evaluate(cwd, base, patterns)
    if not skip:
        return 1
    print(SKIP_LINE)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))

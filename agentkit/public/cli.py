"""CLI entry point for ``agent-kit public-sync``."""

from __future__ import annotations

import argparse
import subprocess
import sys
from pathlib import Path

if __name__ == "__main__" and __package__ is None:
    # Support isolated invocation via ``python3 -I <repo>/agentkit/public/cli.py``.
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from agentkit.public._git import REV_PARSE
from agentkit.public.builder import BuildError, BuildResult, build_public_repo
from agentkit.public.config import (
    DEFAULT_BRANCH,
    PRIVATE_DIR_NAME,
    PUBLIC_SYNC_DIR_NAME,
    ConfigError,
    SyncConfig,
    load_config,
    load_patterns_only,
)
from agentkit.public.scanner import ScanError, ScanOptions, ScanResult, scan_public_repo

BUILD_COMMAND = "build"
SCAN_COMMAND = "scan"
CONFIG_FLAG = "--config"
DEFAULT_PRIVATE_CONFIG_PARTS = (PRIVATE_DIR_NAME, PUBLIC_SYNC_DIR_NAME)

USAGE_TEXT = (
    "usage: agent-kit public-sync build <out-dir> [--source <repo>] [--config <dir>] [--branch <name>]\n"
    "       agent-kit public-sync scan <out-dir> [--config <dir>] [--patterns <file>] [--identity <file>]\n"
    "           [--mailmap <file>] [--dropped-paths <file>] [--gitleaks <path>] [--branch <name>] [--clone]"
)


def _detect_git_root(start_dir: Path) -> Path | None:
    """Return the enclosing git top-level directory, or ``None`` outside a repo."""
    result = subprocess.run(
        ["git", REV_PARSE, "--show-toplevel"],
        cwd=start_dir,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        return None
    root = result.stdout.strip()
    return Path(root) if root else None


def _default_config_dir(source_root: Path | None) -> Path:
    candidates: list[Path] = []
    if source_root is not None:
        candidates.append(source_root.joinpath(*DEFAULT_PRIVATE_CONFIG_PARTS))
    candidates.append(Path.cwd().joinpath(*DEFAULT_PRIVATE_CONFIG_PARTS))
    candidates.append(Path(__file__).resolve().parents[2].joinpath(*DEFAULT_PRIVATE_CONFIG_PARTS))
    for candidate in candidates:
        if candidate.is_dir():
            return candidate
    return candidates[0]


def _build_parser() -> argparse.ArgumentParser:
    """Construct the ``agent-kit public-sync`` CLI argument parser."""
    parser = argparse.ArgumentParser(
        prog="agent-kit public-sync",
        description="Rewrite full git history for a clean public repository and scan it for leaks.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    subparsers = parser.add_subparsers(dest="command")

    build_parser = subparsers.add_parser(BUILD_COMMAND, help="Produce a rewritten public copy of main at <out-dir>.")
    build_parser.add_argument("out_dir", help="Target directory (must not exist or must be empty).")
    build_parser.add_argument("--source", default=None, help="Source git repository root (default: current repo).")
    build_parser.add_argument(
        CONFIG_FLAG, default=None, help="Private config directory (default: private/public-sync)."
    )
    build_parser.add_argument("--branch", default=DEFAULT_BRANCH, help="Branch to rewrite (default: main).")

    scan_parser = subparsers.add_parser("scan", help="Verify <out-dir> contains no leaks, secrets, or extra refs.")
    scan_parser.add_argument("out_dir", help="Rewritten git repository directory to scan.")
    scan_parser.add_argument(CONFIG_FLAG, default=None, help="Private config directory (default: private/public-sync).")
    scan_parser.add_argument("--patterns", default=None, help="Standalone pattern or replacements file path.")
    scan_parser.add_argument("--identity", default=None, help="Optional identity.json file when using --patterns.")
    scan_parser.add_argument("--mailmap", default=None, help="Optional mailmap file when using --patterns.")
    scan_parser.add_argument("--dropped-paths", default=None, help="Optional dropped-paths file when using --patterns.")
    scan_parser.add_argument("--gitleaks", default=None, help="Explicit path to gitleaks v8.24.3 binary.")
    scan_parser.add_argument("--branch", default=DEFAULT_BRANCH, help="Expected sole branch name (default: main).")
    scan_parser.add_argument(
        "--clone",
        action="store_true",
        help="Allow origin remote, origin/<branch> tracking refs, and reflogs created by git clone.",
    )
    return parser


def _print_build_result(result: BuildResult) -> None:
    """Print the build summary including commit counts and left-behind branches/worktrees."""
    print(f"source: {result.source_repo}")
    print(f"source_commit: {result.source_commit}")
    print(f"branch: {result.branch}")
    print(f"commits_before: {result.commits_before}")
    print(f"commits_after: {result.commits_after}")
    print(f"output: {result.output_dir}")
    print(f"left_behind_branches ({len(result.left_behind_branches)}):")
    for branch_name, short_hash in result.left_behind_branches:
        print(f"  - {branch_name} ({short_hash})")
    print(f"left_behind_worktrees ({len(result.left_behind_worktrees)}):")
    for worktree_path, ref_label in result.left_behind_worktrees:
        print(f"  - {worktree_path} [{ref_label}]")


def _print_scan_result(result: ScanResult) -> None:
    status = "PASS" if result.ok else "FAIL"
    print(
        f"scan {status}: objects={result.objects_scanned} commits={result.commits_scanned} "
        f"blobs={result.blobs_scanned} paths={result.paths_scanned} findings={len(result.findings)}"
    )
    for finding in result.findings:
        print(f"LEAK [{finding.kind}] {finding.location} {finding.path}: {finding.masked}")


def _load_scan_config(parsed: argparse.Namespace, repo_root: Path | None) -> SyncConfig:
    if parsed.patterns:
        return load_patterns_only(
            patterns_path=Path(parsed.patterns),
            identity_path=Path(parsed.identity) if parsed.identity else None,
            mailmap_path=Path(parsed.mailmap) if parsed.mailmap else None,
            dropped_paths_file=Path(parsed.dropped_paths) if parsed.dropped_paths else None,
        )
    config_dir = Path(parsed.config) if parsed.config else _default_config_dir(repo_root)
    return load_config(config_dir)


def _handle_build(parsed: argparse.Namespace) -> int:
    source_repo = Path(parsed.source).resolve() if parsed.source else _detect_git_root(Path.cwd())
    if source_repo is None:
        print("agent-kit public-sync: not inside a git repository (pass --source <repo>)", file=sys.stderr)
        return 1
    config_dir = Path(parsed.config) if parsed.config else _default_config_dir(source_repo)
    config = load_config(config_dir)
    result = build_public_repo(source_repo, Path(parsed.out_dir), config, branch=parsed.branch)
    _print_build_result(result)
    return 0


def _handle_scan(parsed: argparse.Namespace) -> int:
    """Execute the ``scan`` subcommand and return 0 on clean pass or 1 on findings."""
    repo_root = _detect_git_root(Path.cwd())
    config = _load_scan_config(parsed, repo_root)
    gitleaks_path = Path(parsed.gitleaks) if parsed.gitleaks else None
    result = scan_public_repo(
        Path(parsed.out_dir),
        config,
        options=ScanOptions(
            branch=parsed.branch,
            gitleaks_path=gitleaks_path,
            source_root=repo_root,
            allow_clone_refs=bool(parsed.clone),
        ),
    )
    _print_scan_result(result)
    return 0 if result.ok else 1


def main(argv: list[str] | None = None) -> int:
    """Run the ``agent-kit public-sync`` CLI.

    Args:
        argv: Command-line arguments excluding program name; defaults to ``sys.argv[1:]``.

    Returns:
        Exit code: 0 on success, 1 on build/scan failure, 2 on usage error.
    """
    arguments = list(sys.argv[1:] if argv is None else argv)
    if not arguments:
        print(USAGE_TEXT, file=sys.stderr)
        return 2
    parser = _build_parser()
    try:
        parsed = parser.parse_args(arguments)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 2
    try:
        if parsed.command == BUILD_COMMAND:
            return _handle_build(parsed)
        if parsed.command == SCAN_COMMAND:
            return _handle_scan(parsed)
    except (BuildError, ConfigError, ScanError) as exc:
        print(f"agent-kit public-sync: {exc}", file=sys.stderr)
        return 1
    print(USAGE_TEXT, file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())

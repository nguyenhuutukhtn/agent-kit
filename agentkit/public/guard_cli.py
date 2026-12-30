"""CLI entry point for ``agent-kit public-guard``."""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

if __name__ == "__main__" and __package__ is None:
    # Support isolated invocation via ``python3 -I <repo>/agentkit/public/guard_cli.py``.
    sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from agentkit.public import guard as public_guard
from agentkit.public.config import TEXT_ENCODING, ConfigError
from agentkit.public.hooks import install_guard_hooks
from agentkit.public.scanner import ScanError

INSTALL_COMMAND = "install"
CHECK_COMMAND = "check"
PRE_PUSH_COMMAND = "pre-push"

USAGE_TEXT = (
    "usage: agent-kit public-guard install [--repo <dir>]\n"
    "       agent-kit public-guard check (--staged | --range <a>..<b> | --text <file>)\n"
    "           [--surface <name>] [--title <text>] [--config <dir>] [--repo <dir>]\n"
    "       agent-kit public-guard pre-push [--config <dir>] [--repo <dir>]"
)


def _build_parser() -> argparse.ArgumentParser:
    """Build the argument parser for ``agent-kit public-guard``."""
    parser = argparse.ArgumentParser(
        prog="agent-kit public-guard",
        description="Block private data from commits, pushes, and outward GitHub text.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    subparsers = parser.add_subparsers(dest="command")

    install_parser = subparsers.add_parser(INSTALL_COMMAND, help="Install pre-commit and pre-push guard hooks.")
    install_parser.add_argument("--repo", default=None, help="Target repository or worktree (default: cwd).")

    check_parser = subparsers.add_parser(CHECK_COMMAND, help="Run a guard check by hand.")
    mode_group = check_parser.add_mutually_exclusive_group(required=True)
    mode_group.add_argument("--staged", action="store_true", help="Scan staged index paths and contents.")
    mode_group.add_argument("--range", dest="commit_range", default=None, help="Scan a commit range (e.g. a..b).")
    mode_group.add_argument("--text", dest="text_file", default=None, help="Scan a text file (or '-' for stdin).")
    check_parser.add_argument("--surface", default="text", help="Surface label for --text findings (default: text).")
    check_parser.add_argument("--title", default=None, help="Optional PR/issue title checked together with --text.")
    check_parser.add_argument("--config", default=None, help="Explicit guard config dir override.")
    check_parser.add_argument("--repo", default=None, help="Target repository or worktree (default: cwd).")

    push_parser = subparsers.add_parser(PRE_PUSH_COMMAND, help="Run pre-push range check reading git hook stdin.")
    push_parser.add_argument("--config", default=None, help="Explicit guard config dir override.")
    push_parser.add_argument("--repo", default=None, help="Target repository or worktree (default: cwd).")
    return parser


def _finish_guard_result(result: public_guard.GuardResult, guard_dir: Path) -> int:
    """Apply override policy, print sanitized stderr diagnostics, and return exit code."""
    final = public_guard.apply_override(result, guard_dir)
    if final.overridden:
        print(
            f"public-guard: override logged ({final.surface}): {len(final.findings)} finding(s) allowed",
            file=sys.stderr,
        )
        return 0
    if final.ok:
        return 0
    print(f"public-guard: blocked ({final.surface}): {len(final.findings)} finding(s)", file=sys.stderr)
    for line in public_guard.format_guard_findings(final):
        print(f"  {line}", file=sys.stderr)
    print(f'public-guard: override once with {public_guard.ALLOW_PRIVATE_ENV}="<reason>"', file=sys.stderr)
    return 1


def _read_text_input(text_file: str) -> str:
    if text_file == "-":
        return sys.stdin.read()
    path = Path(text_file)
    try:
        return path.read_text(encoding=TEXT_ENCODING)
    except OSError as exc:
        raise ScanError(f"cannot read text file {path}: {exc}") from exc


def _handle_install(parsed: argparse.Namespace) -> int:
    repo_dir = Path(parsed.repo) if parsed.repo else Path.cwd()
    result = install_guard_hooks(repo_dir)
    chained_note = f" (chained existing: {', '.join(result.chained)})" if result.chained else ""
    print(f"public-guard: installed {', '.join(result.installed)} in {result.hooks_dir}{chained_note}")
    return 0


def _handle_check(parsed: argparse.Namespace) -> int:
    """Dispatch ``public-guard check`` to staged, range, or text surface scanning."""
    guard_dir = public_guard.resolve_guard_dir(Path(parsed.config) if parsed.config else None)
    repo_dir = Path(parsed.repo) if parsed.repo else Path.cwd()
    if parsed.staged:
        result = public_guard.scan_staged(repo_dir, guard_dir)
    elif parsed.commit_range is not None:
        result = public_guard.scan_commit_range(repo_dir, guard_dir, parsed.commit_range)
    else:
        body_text = _read_text_input(parsed.text_file)
        surfaces: list[tuple[str, str]] = []
        if parsed.title is not None:
            surfaces.append(("pr-title", parsed.title))
        surfaces.append((parsed.surface, body_text))
        result = public_guard.scan_text_surfaces(surfaces, guard_dir, surface_label=parsed.surface)
    return _finish_guard_result(result, guard_dir)


def _handle_pre_push(parsed: argparse.Namespace) -> int:
    guard_dir = public_guard.resolve_guard_dir(Path(parsed.config) if parsed.config else None)
    repo_dir = Path(parsed.repo) if parsed.repo else Path.cwd()
    stdin_text = sys.stdin.read()
    result = public_guard.scan_pre_push(repo_dir, guard_dir, stdin_text)
    return _finish_guard_result(result, guard_dir)


def _dispatch_guard_command(parsed: argparse.Namespace) -> int:
    """Dispatch parsed ``public-guard`` subcommands to their handler functions."""
    handlers = {
        INSTALL_COMMAND: _handle_install,
        CHECK_COMMAND: _handle_check,
        PRE_PUSH_COMMAND: _handle_pre_push,
    }
    handler = handlers.get(parsed.command)
    if handler is None:
        print(USAGE_TEXT, file=sys.stderr)
        return 2
    return handler(parsed)


def main(argv: list[str] | None = None) -> int:
    """Run the ``agent-kit public-guard`` CLI.

    Args:
        argv: Command-line arguments excluding program name; defaults to ``sys.argv[1:]``.

    Returns:
        Exit code: 0 on pass or override, 1 on blocked findings or guard error, 2 on usage error.
    """
    raw_arguments = sys.argv[1:] if argv is None else list(argv)
    if not raw_arguments:
        print(USAGE_TEXT, file=sys.stderr)
        return 2
    try:
        parsed = _build_parser().parse_args(raw_arguments)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 2
    try:
        return _dispatch_guard_command(parsed)
    except (ConfigError, ScanError) as exc:
        print(f"agent-kit public-guard: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())

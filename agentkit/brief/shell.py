"""Shell command splitting, tokenising and Read-only path parsing for brief lint."""

from __future__ import annotations

import posixpath
import re
import shlex

BASH_KEYWORDS = {
    ":",
    ".",
    "[",
    "]",
    "[[",
    "]]",
    "{",
    "}",
    "!",
    "alias",
    "bg",
    "bind",
    "break",
    "builtin",
    "case",
    "cd",
    "command",
    "compgen",
    "complete",
    "continue",
    "declare",
    "dirs",
    "disown",
    "do",
    "done",
    "echo",
    "elif",
    "else",
    "esac",
    "eval",
    "exec",
    "exit",
    "export",
    "false",
    "fc",
    "fg",
    "fi",
    "for",
    "function",
    "getopts",
    "hash",
    "help",
    "history",
    "if",
    "in",
    "jobs",
    "kill",
    "let",
    "local",
    "logout",
    "popd",
    "printf",
    "pushd",
    "pwd",
    "read",
    "readarray",
    "readonly",
    "return",
    "select",
    "set",
    "shift",
    "shopt",
    "source",
    "suspend",
    "test",
    "then",
    "time",
    "times",
    "trap",
    "true",
    "type",
    "typeset",
    "ulimit",
    "umask",
    "unalias",
    "unset",
    "until",
    "wait",
    "while",
}

# Package-manager subcommands that run something other than a package.json script.
PACKAGE_SKIP = {
    "exec",
    "dlx",
    "install",
    "i",
    "add",
    "ci",
    "remove",
    "update",
    "up",
    "why",
    "audit",
    "link",
    "unlink",
    "init",
    "publish",
    "pack",
    "store",
    "config",
    "ls",
    "list",
    "outdated",
    "prune",
    "rebuild",
}

# Package-manager flags whose value is a path/scope, not a script name.
PACKAGE_VALUE_FLAGS = {"--filter", "-F", "--dir", "-C", "--prefix", "--workspace", "--cwd"}
META_CHARS = set("*?<>[]{}()$'\"`\\|&;=!\n\r\t")
SUITE_FILE = re.compile(r"(?<![\w./-])((?:[\w.-]+/)*tests?/[\w.-]+\.(?:sh|js|mjs|py|ts))\b")
SUITE_GLOB = re.compile(r"(?<![\w-])\S*\btests?/\S*\*")
FULL_CHECK = re.compile(r"\btest/all\.sh\b|\bAGENT_TEST_ALL=1\b")
SELF_REFERENCE = re.compile(r"`?(^|[;&|(]\s*)agent-brief\s+verify\b")

# A slash-less Read only token is a path only when it ends in a real file extension,
# so config keys such as `agy.allow` or `repo.check` are not reported as missing files.
FILE_SUFFIXES = (
    ".ts",
    ".tsx",
    ".js",
    ".jsx",
    ".mjs",
    ".cjs",
    ".json",
    ".md",
    ".sh",
    ".py",
    ".toml",
    ".yml",
    ".yaml",
    ".txt",
    ".css",
    ".html",
    ".lock",
    ".cfg",
    ".ini",
    ".rs",
    ".go",
    ".java",
    ".kt",
    ".sql",
    ".xml",
    ".sum",
    ".mod",
    ".env",
)


def clean_segment(segment: str) -> str:
    """Drop grouping parentheses or braces wrapping a whole command segment.

    Args:
        segment: raw shell command segment.

    Returns:
        Segment stripped of outer grouping delimiters and surrounding whitespace.
    """
    previous = None
    while previous != segment:
        previous = segment
        segment = segment.strip()
        if segment[:1] in ("(", "{") and segment[-1:] in (")", "}"):
            segment = segment[1:-1].strip()
    return segment


def normalise_path(cwd: str, path: str) -> str:
    """Resolve a relative ``path`` against ``cwd`` using POSIX path normalisation.

    Args:
        cwd: base directory path (``""`` or ``"."`` for repo root).
        path: relative or absolute path segment.

    Returns:
        Normalised POSIX path.
    """
    joined = posixpath.join(cwd, path) if cwd not in ("", ".") else path
    return posixpath.normpath(joined)


_PIPEFAIL_PREFIX = re.compile(r"\(\s*set\s+-o\s+pipefail\s*;")


def _matching_paren(command: str, start: int) -> int | None:
    """Return the index of the ``)`` matching the ``(`` at ``start``, or ``None``.

    Args:
        command: shell command string.
        start: index of the opening parenthesis.

    Returns:
        Index of the matching closing parenthesis, ignoring quoted text; ``None`` if unclosed.
    """
    depth = 0
    quote = ""
    index = start
    while index < len(command):
        char = command[index]
        if quote:
            if char == "\\" and quote == '"' and index + 1 < len(command):
                index += 2
                continue
            if char == quote:
                quote = ""
        elif char in "\"'":
            quote = char
        elif char == "\\":
            index += 1
        elif char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
            if depth == 0:
                return index
        index += 1
    return None


def split_segments(command: str) -> list[str]:
    """Split a shell command line on unquoted ``&&``, ``||``, ``;``, and ``|`` separators.

    A ``(set -o pipefail; ...)`` subshell is unwrapped and its pipeline commands are split
    like any other segments, so every command inside is validated.

    Args:
        command: shell command string.

    Returns:
        Non-empty trimmed command segments in execution order.
    """
    segments: list[str] = []
    chars: list[str] = []
    quote = ""
    index = 0
    length = len(command)
    while index < length:
        char = command[index]
        if quote:
            chars, quote, index = _consume_quoted(command, index, quote, chars)
            continue
        if char in "\"'":
            quote = char
            chars.append(char)
            index += 1
        elif char == "\\" and index + 1 < length:
            chars.extend((char, command[index + 1]))
            index += 2
        elif char == "(" and not "".join(chars).strip() and (match := _PIPEFAIL_PREFIX.match(command, index)):
            close = _matching_paren(command, index)
            if close is not None:
                segments.extend(split_segments(command[match.end() : close]))
                chars = []
                index = close + 1
                continue
            chars.append(char)
            index += 1
        elif command.startswith(("&&", "||"), index):
            segments.append("".join(chars))
            chars = []
            index += 2
        elif char in ";|":
            segments.append("".join(chars))
            chars = []
            index += 1
        else:
            chars.append(char)
            index += 1
    segments.append("".join(chars))
    return [segment.strip() for segment in segments if segment.strip()]


def _consume_quoted(command: str, index: int, quote: str, chars: list[str]) -> tuple[list[str], str, int]:
    char = command[index]
    chars.append(char)
    if char == "\\" and quote == '"' and index + 1 < len(command):
        chars.append(command[index + 1])
        return chars, quote, index + 2
    next_quote = "" if char == quote else quote
    return chars, next_quote, index + 1


def tokenize_segment(segment: str) -> list[str]:
    """Split a shell segment with ``shlex.split``, returning ``[]`` on parse errors.

    Args:
        segment: single shell command segment.

    Returns:
        List of shell words, or empty list if quoting is malformed.
    """
    try:
        return shlex.split(segment)
    except ValueError:
        return []


def skip_package_flags(words: list[str], index: int) -> int:
    """Advance ``index`` past package-manager flags including path/scope option values.

    Args:
        words: argument words following ``pnpm``/``npm``/``yarn``.
        index: starting word index.

    Returns:
        Index of the first non-flag word (or ``len(words)``).
    """
    while index < len(words) and words[index].startswith("-"):
        if words[index] in PACKAGE_VALUE_FLAGS:
            index += 2
        else:
            index += 1
    return index


def runs_check(command: str, check: str) -> bool:
    """Return True when ``check`` is the whole normalised command or one whole segment of it.

    Args:
        command: Verify command string.
        check: configured ``repo.check`` command string.

    Returns:
        True if any command segment equals ``check`` after whitespace normalisation.
    """
    wanted = " ".join(check.split())
    if " ".join(command.split()) == wanted:
        return True
    return any(" ".join(part.split()) == wanted for part in re.split(r"&&|\|\||[;|\n]", command))


def parse_read_only_token(token: str, tail: str) -> tuple[str | None, int | None, int | None]:
    """Parse a Read-only backticked token and trailing text into ``(path, start, end)``.

    Args:
        token: trimmed text inside a backtick span.
        tail: text immediately following the backtick span on the same line.

    Returns:
        Tuple of ``(path, start_line, end_line)``, or ``(None, None, None)`` if not a file path.
    """
    cleaned = token.strip()
    if not cleaned or cleaned.startswith("-"):
        return None, None, None
    path, start, end = _extract_line_range(cleaned, tail)
    if not path or any(char in path for char in " \t"):
        return None, None, None
    if any(char in path for char in META_CHARS):
        return None, None, None
    if "/" not in path and not path.endswith(FILE_SUFFIXES):
        return None, None, None
    return path, start, end


def _extract_line_range(token: str, tail: str) -> tuple[str, int | None, int | None]:
    match = re.search(r":(\d+)(?:-(\d+))?$", token)
    if match:
        start = int(match.group(1))
        end = int(match.group(2)) if match.group(2) else None
        return token[: match.start()], start, end
    lines = re.match(r"[ \t]*lines?[ \t]+(\d+)[ \t]*-[ \t]*(\d+)", tail)
    if lines:
        return token, int(lines.group(1)), int(lines.group(2))
    return token, None, None

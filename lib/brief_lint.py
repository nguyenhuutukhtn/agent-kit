#!/usr/bin/env python3
"""Lint an agent-kit brief against its base ref and run its Verify commands.

Owns and Read only resolve against the started task's worktree (falling back to
the base ref); Verify existence checks read worktree files, else the task branch
HEAD or the base through git.
"""

from __future__ import annotations

import json
import os
import posixpath
import re
import shlex
import shutil
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(1, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import brief as brief_lib  # noqa: E402
from agentkit.owns_glob import looks_like_new_file, owns_overlap  # noqa: E402

USAGE = (
    "usage: brief_lint.py lint --root R --mode repo|workspace --brief PATH "
    "[--id ID] [--tool T] [--base-branch B] [--branch-prefix P] [--repo REL]... [--worktree DIR] | "
    "verify --root R --id ID --brief PATH [--index N]"
)

BASE_RE = re.compile(r"^(origin/)?[A-Za-z0-9._/-]+$")
TESTER_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
TESTER_DISALLOWED = {"yes", "no", "true", "false"}
TESTER_DIRS = ("test", "tests")
TESTER_EXTS = (".sh", ".py", ".mjs", ".js", ".ts")
ALLOWED_STAGES = ("code", "verify", "test", "review", "quality", "join", "check", "pr")
TOOL_NAMES = {"agy", "codex", "deepseek", "glm", "qwen", "claude"}
BASH_KEYWORDS = {
    ":", ".", "[", "]", "[[", "]]", "{", "}", "!", "alias", "bg", "bind", "break", "builtin", "case",
    "cd", "command", "compgen", "complete", "continue", "declare", "dirs", "disown", "do",
    "done", "echo", "elif", "else", "esac", "eval", "exec", "exit", "export", "false", "fc",
    "fg", "fi", "for", "function", "getopts", "hash", "help", "history", "if", "in", "jobs",
    "kill", "let", "local", "logout", "popd", "printf", "pushd", "pwd", "read", "readarray",
    "readonly", "return", "select", "set", "shift", "shopt", "source", "suspend", "test",
    "then", "time", "times", "trap", "true", "type", "typeset", "ulimit", "umask", "unalias",
    "unset", "until", "wait", "while",
}
# Package-manager subcommands that run something other than a package.json script.
PACKAGE_SKIP = {"exec", "dlx", "install", "i", "add", "ci", "remove", "update", "up", "why",
                "audit", "link", "unlink", "init", "publish", "pack", "store", "config",
                "ls", "list", "outdated", "prune", "rebuild"}
# Package-manager flags whose value is a path/scope, not a script name.
PACKAGE_VALUE_FLAGS = {"--filter", "-F", "--dir", "-C", "--prefix", "--workspace", "--cwd"}
META_CHARS = set("*?<>[]{}()$'\"`\\|&;=!\n\r\t")
SUITE_FILE = re.compile(r"(?<![\w./-])((?:[\w.-]+/)*tests?/[\w.-]+\.(?:sh|js|mjs|py|ts))\b")
SUITE_GLOB = re.compile(r"(?<![\w-])\S*\btests?/\S*\*")
FULL_CHECK = re.compile(r"\btest/all\.sh\b|\bAGENT_TEST_ALL=1\b")
SELF_REFERENCE = re.compile(r"`?(^|[;&|(]\s*)agent-brief\s+verify\b")
BUG_REQUIRED_SECTIONS = ("Repro", "Cause", "Fix", "Verify", "Retest")
TODO_RE = re.compile(r"\bTODO\b")
# A slash-less Read only token is a path only when it ends in a real file extension,
# so config keys such as `agy.allow` or `repo.check` are not reported as missing files.
FILE_SUFFIXES = (
    ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".json", ".md", ".sh", ".py", ".toml",
    ".yml", ".yaml", ".txt", ".css", ".html", ".lock", ".cfg", ".ini", ".rs", ".go",
    ".java", ".kt", ".sql", ".xml", ".sum", ".mod", ".env",
)


class LintError(Exception):
    pass


def git(repo: str, *args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["git", "-C", repo, *args], capture_output=True, text=True, errors="replace")


class Ref:
    """One repository's base ref and the read-only queries lint needs."""

    def __init__(self, repo: str, base: str, name: str | None = None) -> None:
        self.repo = repo
        self.base = base
        self.label = repo
        self.valid = False
        if name is None:
            remotes = git(repo, "remote").stdout.split()
            prefix = "refs/remotes/origin/" if "origin" in remotes else "refs/heads/"
            name = prefix + base
        self.name = name

    def exists(self) -> bool:
        return git(self.repo, "rev-parse", "--verify", "--quiet", self.name).returncode == 0

    def resolve(self) -> None:
        """Probe the ref once; an unusable ref makes every file query answer 'nothing here'."""
        self.valid = self.exists()

    def kind(self, path: str) -> str:
        if not self.valid or not path or path.startswith("/") or ".." in path.split("/"):
            return ""
        result = git(self.repo, "cat-file", "-t", f"{self.name}:{path}")
        if result.returncode != 0:
            return ""
        value = result.stdout.strip()
        return value if value in ("blob", "tree", "commit") else ""

    def show(self, path: str) -> str | None:
        if not self.valid or not path or path.startswith("/") or ".." in path.split("/"):
            return None
        result = git(self.repo, "show", f"{self.name}:{path}")
        if result.returncode != 0:
            return None
        return result.stdout


def code_spans(text: str) -> list[tuple[str, bool]]:
    """Return (content, single) for every markdown code span.

    A run of n backticks closes only on a run of exactly n, so ```sh fences and
    ``double quoted`` literals never leak their contents as inline tokens.
    """
    spans: list[tuple[str, bool]] = []
    index = 0
    length = len(text)
    while index < length:
        if text[index] != "`":
            index += 1
            continue
        start = index
        while index < length and text[index] == "`":
            index += 1
        size = index - start
        probe = index
        while probe < length:
            if text[probe] == "`":
                end = probe
                while end < length and text[end] == "`":
                    end += 1
                if end - probe == size:
                    spans.append((text[index:probe], size == 1))
                    index = end
                    break
                probe = end
            else:
                probe += 1
        else:
            break
    return spans


def inline_tokens(text: str) -> list[str]:
    return [content for content, single in code_spans(text) if single]


def unfenced(text: str) -> str:
    """Drop fenced code blocks: examples inside them are text, not list items."""
    kept: list[str] = []
    fence = ""
    for line in text.splitlines():
        stripped = line.lstrip()
        marker = stripped[:3]
        if marker in ("```", "~~~"):
            if not fence:
                fence = marker
            elif fence == marker:
                fence = ""
            continue
        if not fence:
            kept.append(line)
    return "\n".join(kept)


def header_text(text: str) -> str:
    return text.split("\n## ", 1)[0]


def section_text(text: str, name: str) -> str | None:
    match = re.search(r"^## " + re.escape(name) + r"[ \t\r]*$", text, re.M)
    if not match:
        return None
    rest = text[match.end():]
    return re.split(r"^## ", rest, maxsplit=1, flags=re.M)[0]


def unwrap_backticks(value: str) -> str:
    """Strip one backtick pair that wraps the whole value; leave `a`, `b` lists alone."""
    value = value.strip()
    if len(value) >= 2 and value.startswith("`") and value.endswith("`") and value.count("`") == 2:
        value = value[1:-1].strip()
    return value


def header_segment_with_line(text: str, key: str) -> tuple[str | None, int | None]:
    for line_no, line in enumerate(header_text(text).splitlines(), 1):
        if line.startswith("<!--"):
            continue
        for segment in line.rstrip("\r\n").split(" · "):
            name, sep, value = segment.partition(": ")
            if sep and name.strip() == key:
                return value.strip(), line_no
            if not sep and segment.strip() == key + ":":
                return "", line_no
    return None, None


def header_segment(text: str, key: str) -> str | None:
    return header_segment_with_line(text, key)[0]


def parse_stages(text: str) -> tuple[list[str] | None, list[tuple[int, str]]]:
    """Parse optional `Stages:` header; return (stage_list_or_None, [(line_no, error_msg)])."""
    raw, line_no = header_segment_with_line(text, "Stages")
    if raw is None:
        return None, []
    assert line_no is not None
    if not raw.strip():
        return [], [(line_no, "must list at least one stage")]
    stages: list[str] = []
    errors: list[tuple[int, str]] = []
    for part in raw.split(","):
        item = unwrap_backticks(part.strip())
        if not item:
            errors.append((line_no, "empty stage name"))
            continue
        if item not in ALLOWED_STAGES:
            errors.append((line_no, f"unknown stage {item}"))
            continue
        if item not in stages:
            stages.append(item)
    return stages, errors


def brace_expand(path: str) -> list[str]:
    match = re.search(r"\{([^{}]*)\}", path)
    if not match:
        return [path]
    options = [item.strip() for item in match.group(1).split(",")]
    if len(options) < 2 or any(not item for item in options):
        return [path]
    head, tail = path[: match.start()], path[match.end():]
    return [head + item + tail for item in options]


def owns_tokens(value: str) -> list[str]:
    """Backticked tokens that sit outside parentheses: those are annotations, not paths."""
    depth = 0
    ordered: list[str] = []
    for match in re.finditer(r"`([^`\n]+)`|([()])", value):
        if match.group(1) is not None:
            if depth == 0:
                ordered.append(match.group(1))
            continue
        depth += 1 if match.group(2) == "(" else -1
        depth = max(depth, 0)
    return ordered


def owns_tokens_with_new(value: str) -> list[tuple[str, bool]]:
    """Backticked Owns tokens, paired with whether their following annotation is new."""
    depth = 0
    ordered: list[tuple[str, bool]] = []
    for match in re.finditer(r"`([^`\n]+)`|([()])", value):
        if match.group(1) is not None:
            if depth == 0:
                tail = value[match.end():]
                annotation = re.match(r"\s*\(\s*new[^)]*\)", tail, re.I)
                ordered.append((match.group(1), bool(annotation)))
            continue
        depth += 1 if match.group(2) == "(" else -1
        depth = max(depth, 0)
    return ordered


def owns_paths_with_new(value: str) -> list[tuple[str, bool]]:
    """Return expanded Owns paths and whether each token carried a (new…) marker."""
    paths: list[tuple[str, bool]] = []
    for token, is_new in owns_tokens_with_new(value):
        token = token.strip()
        if not token or any(char in token for char in " \t"):
            continue
        for suffix in ("/**", "/*", "/"):
            if token.endswith(suffix):
                token = token[: -len(suffix)]
                break
        if not token:
            continue
        for expanded in brace_expand(token):
            expanded = expanded.rstrip("/")
            if not expanded:
                continue
            existing = next((i for i, (path, _) in enumerate(paths) if path == expanded), None)
            if existing is None:
                paths.append((expanded, is_new))
            elif is_new and not paths[existing][1]:
                paths[existing] = (expanded, True)
    return paths


def owns_paths(value: str) -> list[str]:
    paths: list[str] = []
    for token in owns_tokens(value):
        token = token.strip()
        if not token or any(char in token for char in " \t"):
            continue
        for suffix in ("/**", "/*", "/"):
            if token.endswith(suffix):
                token = token[: -len(suffix)]
                break
        if not token:
            continue
        for expanded in brace_expand(token):
            expanded = expanded.rstrip("/")
            if expanded and expanded not in paths:
                paths.append(expanded)
    return paths


def owns_covers_path(owns: list[str], path: str) -> bool:
    """True when a repo-relative file path lies under one of the Owns entries (globs matched as globs)."""
    import fnmatch
    parts = path.split("/")
    for entry in owns:
        pattern = entry.strip("/").split("/")
        if not entry.strip("/"):
            return True
        if len(pattern) <= len(parts) and all(fnmatch.fnmatchcase(p, q) for p, q in zip(parts, pattern)):
            return True
    return False


def clean_segment(segment: str) -> str:
    """Drop the grouping parens/braces that wrap a whole segment before tokenising."""
    previous = None
    while previous != segment:
        previous = segment
        segment = segment.strip()
        if segment[:1] in ("(", "{") and segment[-1:] in (")", "}"):
            segment = segment[1:-1].strip()
    return segment


def normalise_path(cwd: str, path: str) -> str:
    joined = posixpath.join(cwd, path) if cwd not in ("", ".") else path
    return posixpath.normpath(joined)


def split_segments(command: str) -> list[str]:
    segments: list[str] = []
    buffer: list[str] = []
    quote = ""
    index = 0
    while index < len(command):
        char = command[index]
        if quote:
            buffer.append(char)
            if char == "\\" and quote == '"' and index + 1 < len(command):
                buffer.append(command[index + 1])
                index += 2
                continue
            if char == quote:
                quote = ""
            index += 1
            continue
        if char in "\"'":
            quote = char
            buffer.append(char)
            index += 1
            continue
        if char == "\\" and index + 1 < len(command):
            buffer.append(char)
            buffer.append(command[index + 1])
            index += 2
            continue
        if command.startswith("&&", index) or command.startswith("||", index):
            segments.append("".join(buffer))
            buffer = []
            index += 2
            continue
        if char in ";|":
            segments.append("".join(buffer))
            buffer = []
            index += 1
            continue
        buffer.append(char)
        index += 1
    segments.append("".join(buffer))
    return [segment.strip() for segment in segments if segment.strip()]


class Linter:
    def __init__(self, args) -> None:
        self.args = args
        self.findings: list[tuple[str, str, str]] = []
        self.workspace = args.mode == "workspace"
        self.repo_rel = list(args.repo)
        if self.workspace:
            self.repos = [os.path.join(args.root, repo) for repo in self.repo_rel]
        else:
            self.repos = [args.root]
            self.repo_rel = [""]
        self.worktrees = self.load_worktrees()
        self.verify_wt = ""
        self.refs: list[Ref] = []
        self.parent_refs: list[Ref] = []
        self.parent_id = ""
        self.owns: list[str] = []
        self.size_reason = ""
        self.size_hint = ""
        self.reported = False
        self.split_acceptance = None

    def error(self, field: str, text: str) -> None:
        self.findings.append(("error", field, text))

    def warn(self, field: str, text: str) -> None:
        self.findings.append(("warn", field, text))

    def report(self) -> int:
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

    # -- checks -----------------------------------------------------------
    def run(self, text: str) -> int:
        lane = header_segment(text, "Lane")
        size = (header_segment(text, "Size") or "").strip().upper()
        if lane is not None and lane not in ("chain", "quick"):
            self.error("Lane", "must be chain or quick")
        if lane == "quick" and size == "L":
            self.error("Lane", "quick lane requires Size S or M")
        split = header_segment(text, "Split")
        if split and not re.match(r"^accepted(?:\s|$)", split):
            self.error("Split", "must be accepted — <reason> or empty")
        elif split:
            match = re.fullmatch(r"accepted\s+(?:—|-)\s+(.+?)\s*", split)
            if lane != "quick" or not match or not match.group(1).strip():
                self.error("Split", "Split acceptance requires Lane: quick and a reason")
            else:
                self.split_acceptance = match.group(1).strip()
        self.check_stages(text)
        self.check_consumers(text)
        self.findings += [("warn", "Output", m) for m in legacy_tooling_warnings("\n".join(section_text(unfenced(text), n) or "" for n in ("Input", "Output")))]
        self.check_bug(text)
        self.size_reason = self.size_warning(text, size)
        self.check_owns_size(text, size)
        if size == "L":
            self.size_hint = "hint: Size L with one Owns set stays one chain; set a 150 min cap"
        base = self.check_base(text)
        if base is None:
            return self.report()
        if not self.check_parent(text):
            return self.report()
        self.check_tester(text)
        self.check_owns(text)
        self.check_read_only(text)
        self.check_verify(text)
        self.check_output_report(text)
        self.check_mapped_suites(text)
        return self.report()

    def check_output_report(self, text: str) -> None:
        """An Output item that asks for the brief's own report makes the report cite itself; it belongs under Verify."""
        output = section_text(unfenced(text), "Output")
        if not output:
            return
        task_id = self.args.id or os.path.splitext(os.path.basename(self.args.brief))[0]
        own = re.compile(r"(?<![\w./-])docs/reports/" + re.escape(task_id) + r"\.md(?![\w-])")
        items = re.split(r"^(?=\d+[.)]\s)", output, flags=re.M)
        for item in items:
            match = re.match(r"(\d+)[.)]\s+(.*)", item, re.S)
            if match and (re.match(r"Report\b", match.group(2)) or own.search(match.group(2))):
                self.error("Output", f"item {match.group(1)} is about writing the report, so the acceptance gate "
                           "cannot check it: put the report requirement under ## Verify")

    def mapped_suites(self, path: str) -> list[str]:
        """Named suites test/suite-map.txt maps to an Owns path.

        A single explicit file takes its first matching rule only (as test/all.sh does); a directory or glob
        collects every overlapping rule. '@self' counts only for an explicit test/<suite>.sh file.
        """
        import fnmatch
        suites: list[str] = []
        try:
            with open(os.path.join(self.args.root, "test", "suite-map.txt"), encoding="utf-8") as handle:
                lines = handle.read().splitlines()
        except (OSError, UnicodeError):
            return suites
        explicit = not any(c in path for c in "*?[") and "." in path.rsplit("/", 1)[-1]
        self_suite = re.fullmatch(r"test/([\w.-]+)\.sh", path) if explicit else None
        for line in lines:
            fields = line.split("#", 1)[0].split()
            if len(fields) < 2:
                continue
            if explicit:
                if not fnmatch.fnmatchcase(path, fields[0]):
                    continue
            elif not owns_overlap(path, fields[0]):
                continue
            for suite in fields[1:]:
                if suite == "@self" and self_suite:
                    suite = self_suite.group(1)
                if (suite not in ("all", "none", "@self", "all-selftest") and suite not in suites
                        and os.path.isfile(os.path.join(self.args.root, "test", suite + ".sh"))):
                    suites.append(suite)
            if explicit:
                break
        return suites

    def verify_suites(self, text: str) -> set[str] | None:
        """Suite names whose test/<name>.sh a Verify command runs through bash/sh (None when Verify cannot be parsed)."""
        try:
            if self.workspace and len(self.repo_rel) > 1:
                pairs = brief_lib.verify_spec(text, {repo: repo for repo in self.repo_rel}, must_exist=False)
                commands = [command for command, _ in pairs]
            else:
                commands = brief_lib.verify_spec(text, self.args.root, must_exist=False)[0]
        except brief_lib.BriefError:
            return None
        found: set[str] = set()
        for command in commands:
            for segment in split_segments(command):
                words = self.tokens(clean_segment(segment))
                while words and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", words[0]):
                    words = words[1:]
                if len(words) > 1 and words[0] in ("bash", "sh"):
                    rest = [w for w in words[1:] if not w.startswith("-")]
                    match = re.fullmatch(r"(?:\./)?test/([\w.-]+)\.sh", rest[0]) if rest else None
                    if match:
                        found.add(match.group(1))
        return found

    def check_mapped_suites(self, text: str) -> None:
        if not self.owns or header_segment(text, "Verify-full") is not None:
            return
        run = self.verify_suites(text)
        if run is None:
            return
        missing: list[str] = []
        paths: list[str] = []
        for path in self.owns:
            gaps = [s for s in self.mapped_suites(path) if s not in run]
            if gaps:
                paths.append(path)
                missing += [s for s in gaps if s not in missing]
        if missing:
            lines = [f"bash test/{s}.sh" for s in missing[:5]]
            more = f" (+{len(missing) - 5} more)" if len(missing) > 5 else ""
            self.warn("Verify", f"Owns {', '.join(paths)} maps to suites no Verify command runs; add: "
                      + "; ".join(lines) + more)

    def check_stages(self, text: str) -> None:
        _, errors = parse_stages(text)
        for line_no, message in errors:
            self.error(f"{self.args.brief}:{line_no}: Stages", message)

    def check_consumers(self, text: str) -> None:
        if not self.has_contract_risk(text) or self.has_consumer_list(text):
            return
        reason = "Risk: high" if (header_segment(text, "Risk") or "").lower().startswith("high") else "contract change"
        self.warn("Consumers", f"{reason} brief has no consumer list (add a Consumers: header or ## Consumers/## Impact section)")

    def has_contract_risk(self, text: str) -> bool:
        risk = header_segment(text, "Risk")
        if risk and risk.lower().startswith("high"):
            return True
        contract = header_segment(text, "Contract")
        if contract and contract.strip().lower() in ("yes", "true", "1", "contract"):
            return True
        return bool(re.search(r"\bcontract\s+change\b", header_text(text), re.I))

    def has_consumer_list(self, text: str) -> bool:
        header = header_segment(text, "Consumers")
        if header and header.strip() and not TODO_RE.search(header):
            return True
        body = unfenced(text)
        for name in ("Consumers", "Impact"):
            match = re.search(r"^(#{2,6})[ \t]+" + name + r"[ \t]*$", body, re.M | re.I)
            if not match:
                continue
            rest = body[match.end():]
            rest = re.split(r"^#{1,2}[ \t]+", rest, maxsplit=1, flags=re.M)[0]
            if rest.strip() and not TODO_RE.search(rest):
                return True
        return False

    def check_bug(self, text: str) -> None:
        bug = header_segment(text, "Bug")
        if bug is None:
            return
        if not bug.strip():
            self.error("bug brief", "Bug header is empty")
        header_lines = [
            line for line in header_text(text).splitlines() if not line.lstrip().startswith("<!--")
        ]
        if TODO_RE.search("\n".join(header_lines)):
            self.error("bug brief", "header still TODO")
        for name in BUG_REQUIRED_SECTIONS:
            body = section_text(text, name)
            if body is None or not body.strip():
                self.error("bug brief", f"missing or empty {name} section")
            elif TODO_RE.search(body):
                self.error("bug brief", f"{name} still TODO")

    def counted_owns(self, owns: str) -> tuple[list[str], list[str]]:
        """Split Owns paths into counted and excluded (docs/, tests, locale)."""
        counted, excluded = [], []
        for path in owns_paths(owns):
            base = posixpath.basename(path)
            if path.startswith("docs/") or set(path.split("/")) & {"test", "tests", "__tests__", "locales", "locale", "i18n", "l10n"} or re.search(r"(?:\.test\.|_test\.|\.spec\.)", base) or re.fullmatch(r"test_.*\.py", base):
                excluded.append(path)
            else:
                counted.append(path)
        return counted, excluded

    def check_owns_size(self, text: str, size: str) -> None:
        limit = {"S": 4, "M": 10}.get(size)
        if limit is None:
            return
        counted, excluded = self.counted_owns(header_segment(unfenced(text), "Owns") or "")
        count = len(counted)
        if count > limit:
            hint = "split the task" if size == "M" or count > 10 else "size M or split the task"
            msg = f"Size {size} owns {count} files (docs, tests and locale not counted; more than {limit}): use {hint}"
            if count > 10:
                msg += f"; {count} Owns paths ({len(excluded)} test/locale excluded)"
                if self.split_acceptance:
                    msg += f" ({self.split_acceptance})"
            self.warn("Size", msg)

    def size_warning(self, text: str, size: str = "") -> str:
        body = unfenced(text)
        do_section = section_text(body, "Do") or ""
        do_count = len(re.findall(r"^\d+[.)]\s", do_section, re.M))
        counted, excluded = self.counted_owns(header_segment(body, "Owns") or "")
        count = len(counted)
        reasons = []
        if do_count > 8: reasons.append(f"{do_count} numbered Do items")
        if count > 10 and size not in ("S", "M"):  # S/M get one merged line from check_owns_size
            reason = f"{count} Owns paths"
            if excluded: reason += f" ({len(excluded)} docs/test/locale excluded)"
            reasons.append(reason)
        return ", ".join(reasons)

    def raw_base(self, text: str) -> str:
        value = header_segment(text, "Base")
        return unwrap_backticks(value) if value is not None else ""

    def check_base(self, text: str) -> str | None:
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
            judge = judge[len("origin/"):]
        self.start_refs(judge)
        return judge

    def start_refs(self, base: str) -> None:
        self.refs = [Ref(repo, base) for repo in self.repos] if base else []
        for ref in self.refs:
            ref.resolve()
            if not ref.valid:
                label = os.path.basename(ref.repo) if not self.workspace else ref.repo[len(self.args.root):].lstrip("/")
                self.error("Base", f"{ref.name} does not exist in {label}")

    def check_parent(self, text: str) -> bool:
        raw = header_segment(text, "Parent")
        if raw is None:
            return True
        if not any(ref.valid for ref in self.refs):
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
        self.parent_refs = []
        for repo in self.repos:
            pref = Ref(repo, "", name="refs/heads/" + parent_branch)
            pref.resolve()
            if not pref.valid:
                remotes = git(repo, "remote").stdout.split()
                if "origin" in remotes:
                    remote_pref = Ref(repo, "", name="refs/remotes/origin/" + parent_branch)
                    remote_pref.resolve()
                    if remote_pref.valid:
                        pref = remote_pref
            self.parent_refs.append(pref)
        if not any(pref.valid for pref in self.parent_refs):
            self.error("Parent", f"branch {parent_branch} does not exist")
            return False
        return True

    def check_tester(self, text: str) -> None:
        raw = header_segment(text, "Tester")
        if raw is None:
            return
        value = unwrap_backticks(raw).strip()
        if not value:
            self.error("Tester", "Tester header is empty (expected test/<ID>-acceptance.sh); write none or a tester ID")
            return
        if value.lower() == "none":
            return
        if value.lower() in TESTER_DISALLOWED or not TESTER_ID_RE.match(value):
            self.error(
                "Tester",
                f"invalid tester ID {value!r} (expected test/<ID>-acceptance.sh); write none or a tester ID",
            )
            return
        if not any(ref.valid for ref in self.refs):
            return
        slugs = [value[4:], value] if len(value) > 4 and value[:4].upper() == "TST-" else [value]
        candidates = [
            f"{directory}/{slug}-acceptance{ext}"
            for slug in slugs
            for directory in TESTER_DIRS
            for ext in TESTER_EXTS
        ]
        if self.tester_script_exists(candidates):
            return
        expected = [f"{directory}/{slug}-acceptance.sh" for slug in slugs for directory in TESTER_DIRS]
        expected_str = expected[0] if len(expected) == 1 else ", ".join(expected[:-1]) + " or " + expected[-1]
        self.error("Tester", f"no acceptance script for {value} (expected {expected_str}); write none or a tester ID")

    def tester_script_exists(self, candidates: list[str]) -> bool:
        task_id = self.args.id or os.path.splitext(os.path.basename(self.args.brief))[0]
        task_refs = []
        for ref in self.refs:
            task_ref = Ref(ref.repo, "", name="refs/heads/" + self.args.branch_prefix + task_id)
            task_ref.resolve()
            task_refs.append(task_ref)
        for path in candidates:
            for index, candidate in self.stripped_forms(path):
                wt = self.worktrees.get(self.repo_rel[index], "")
                if wt:
                    full = self.worktree_in(wt, candidate)
                    if full is not None and os.path.isfile(full):
                        return True
                else:
                    for ref in self.refs_for_repo(index) + [task_refs[index]]:
                        if ref.kind(candidate) == "blob":
                            return True
        return False

    def refs_for_repo(self, index: int) -> list[Ref]:
        """Refs to search for repository index: parent branch first (if set and valid), then base."""
        ordered: list[Ref] = []
        if index < len(self.parent_refs) and self.parent_refs[index].valid:
            ordered.append(self.parent_refs[index])
        if self.refs[index].valid:
            ordered.append(self.refs[index])
        return ordered

    def check_owns(self, text: str) -> None:
        if not any(ref.valid for ref in self.refs):
            return  # no base ref to judge against: the Base error already says why
        segment = header_segment(text, "Owns")
        if segment is None:
            return
        owns = owns_paths_with_new(segment)
        self.owns = [path for path, _ in owns]
        if not self.owns:
            self.warn("Owns", "Owns not checked (no backticked paths)")
            return
        if all(not re.search(r"[*?\[{]", path) and self.owns_names_file(path) for path in self.owns):
            self.warn("Owns", "Owns lists only single files: write Owns at area level (a directory or glob); it is a planning hint, not a limit")
        for path, is_new in owns:
            if path.startswith("/") or ".." in path.split("/"):
                self.error("Owns", f"{path} is not a repo-relative path")
                continue
            state = self.path_state(path)
            if state:
                continue
            if self.worktree_has(path):
                continue
            if is_new and self.has_existing_ancestor_dir(path, allow_root=True):
                continue
            self.warn("Owns", f"{path} will be created")

    def owns_names_file(self, path: str) -> bool:
        """True for an existing file, or a not-yet-existing path that names a file (no directory on any ref or in the worktree)."""
        full = self.worktree_file(path)
        return self.owns_is_file(path) or (not self.path_exists(path, "tree") and not (full and os.path.isdir(full)) and looks_like_new_file(path))

    def owns_is_file(self, path: str) -> bool:
        """True when the path is a file on a ref or in the task worktree (never guessed from its name)."""
        if self.path_exists(path, "blob"):
            return True
        full = self.worktree_file(path)
        return full is not None and os.path.isfile(full)

    def has_existing_ancestor_dir(self, path: str, allow_root: bool = False) -> bool:
        """True when an ancestor directory of path exists on a ref."""
        if not path or path.startswith("/") or ".." in path.split("/"):
            return False
        for index, candidate in self.stripped_forms(path):
            if not candidate or candidate.startswith("/") or ".." in candidate.split("/"):
                continue
            for ref in self.refs_for_repo(index):
                parent = posixpath.dirname(candidate)
                while parent not in ("", "."):
                    if ref.kind(parent) == "tree":
                        return True
                    next_parent = posixpath.dirname(parent)
                    if next_parent == parent:
                        break
                    parent = next_parent
                if allow_root and ref.valid:
                    return True  # repository root always exists
        return False

    def stripped_forms(self, path: str) -> list[tuple[int, str]]:
        """Repo-relative forms to try for a brief path, as (repo index, path).

        Workspace briefs may prefix a path with its repository (`app/a/src/x.ts`); that
        form is tried inside that repository first, then the bare form in every repository.
        """
        forms: list[tuple[int, str]] = []
        if self.workspace:
            for index, repo in enumerate(self.repo_rel):
                if repo and (path == repo or path.startswith(repo + "/")):
                    stripped = path[len(repo) + 1:] if path != repo else "."
                    if stripped:
                        forms.append((index, stripped))
        for index in range(len(self.refs)):
            forms.append((index, path))
        return forms

    def path_state(self, path: str):
        """Return 'ok' if the path exists on a ref, 'parent' if only its parent does."""
        state = ""
        for index, candidate in self.stripped_forms(path):
            for ref in self.refs_for_repo(index):
                if ref.kind(candidate) in ("blob", "tree"):
                    return "ok"
                parent = posixpath.dirname(candidate) or "."
                if parent == ".":
                    state = "parent"  # the repository root always exists
                elif ref.kind(parent) == "tree":
                    state = "parent"
        return state

    def path_exists(self, path: str, kind: str | None = None) -> bool:
        """True when the path exists on a ref (optionally as a specific kind)."""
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
        """Task worktree per repo (key "" in repo mode) for a started task, else {}."""
        if not self.workspace:
            wt = getattr(self.args, "worktree", "") or ""
            return {"": wt} if wt else {}
        task_id = self.args.id or os.path.splitext(os.path.basename(self.args.brief))[0]
        try:
            with open(os.path.join(self.args.root, "build", "tasks", task_id + ".json"), encoding="utf-8") as handle:
                state = json.load(handle)
            items = state["repos"] if "repos" in state else [{"repo": state["repo"], "worktree": state["worktree"]}]
            return {item["repo"]: item["worktree"] for item in items
                    if isinstance(item["repo"], str) and isinstance(item["worktree"], str)
                    and os.path.isdir(item["worktree"])}
        except (OSError, ValueError, KeyError, TypeError):
            return {}

    def worktree_in(self, wt: str, path: str) -> str | None:
        if not wt or not path or path.startswith("/") or ".." in path.split("/"):
            return None
        full = os.path.join(wt, path)
        if not os.path.exists(full):
            return None
        root = os.path.realpath(wt)
        try:
            inside = os.path.commonpath((root, os.path.realpath(full))) == root
        except ValueError:
            inside = False
        return full if inside else None

    def worktree_file(self, path: str) -> str | None:
        """Absolute path of a file inside the task worktree, or None (no worktree or escape)."""
        if not self.worktrees:
            return None
        for index, candidate in self.stripped_forms(path):
            full = self.worktree_in(self.worktrees.get(self.repo_rel[index], ""), candidate)
            if full is not None:
                return full
        return None

    def worktree_has(self, path: str) -> bool:
        return self.worktree_file(path) is not None

    def workspace_root_path(self, path: str) -> bool:
        if not self.workspace:
            return False
        try:
            real = os.path.realpath(os.path.join(self.args.root, path))
            if os.path.commonpath((os.path.realpath(self.args.root), real)) != os.path.realpath(self.args.root):
                return False
        except ValueError:
            return False
        return os.path.exists(real)

    def owns_covers(self, path: str) -> bool:
        if not self.owns:
            return False
        parent = posixpath.dirname(path) or "."
        for entry in self.owns:
            if path == entry or parent == entry:
                return True
            if path.startswith(entry + "/") or entry.startswith(path + "/"):
                return True
        return False

    def check_read_only(self, text: str) -> None:
        if not any(ref.valid for ref in self.refs):
            return
        section = section_text(text, "Read only")
        if section is None:
            return
        task_id = self.args.id or os.path.splitext(os.path.basename(self.args.brief))[0]
        task_refs = []
        for ref in self.refs:
            task_ref = Ref(ref.repo, "", name="refs/heads/" + self.args.branch_prefix + task_id)
            task_ref.resolve()
            task_refs.append(task_ref)
        for match in re.finditer(r"`([^`\n]+)`", section):
            token = match.group(1).strip()
            tail = section[match.end():].split("`", 1)[0].split("\n", 1)[0]
            path, start, end = self.read_only_token(token, tail)
            if path is None:
                continue
            content = None
            for index, candidate in self.stripped_forms(path):
                wt = self.worktrees.get(self.repo_rel[index], "")
                if wt:  # a known task worktree is authoritative for this repository
                    full = self.worktree_in(wt, candidate)
                    if full is not None and os.path.isfile(full):
                        try:
                            with open(full, encoding="utf-8", errors="replace") as handle:
                                content = handle.read()
                        except (OSError, UnicodeError):
                            content = None
                    elif full is not None:
                        content = "\n"  # a directory in the worktree: exists, no line count to check
                else:
                    for ref in self.refs_for_repo(index) + [task_refs[index]]:
                        content = ref.show(candidate)
                        if content is not None:
                            break
                if content is not None:
                    break
            in_known_wt = any(self.worktrees.get(repo) and (path == repo or path.startswith(repo + "/"))
                              for repo in self.repo_rel)
            if content is None and not in_known_wt and self.workspace_root_path(path):
                try:
                    with open(os.path.join(self.args.root, path), encoding="utf-8") as handle:
                        content = handle.read()
                except (OSError, UnicodeError):
                    content = None
            if content is None:
                self.error("Read only", f"{path} does not exist")
                continue
            if start is None:
                continue
            total = len(content.split("\n"))  # git blobs end with a newline; that is a line too
            if start > total or (end is not None and end > total):
                highest = end if end is not None else start
                label = f"{start}-{end}" if end is not None else str(start)
                self.error("Read only", f"{path} has {total} lines, line {highest} is past the end (asked for {label})")

    def read_only_token(self, token: str, tail: str):
        token = token.strip()
        if not token or token.startswith("-"):
            return None, None, None
        start = end = None
        path = token
        match = re.search(r":(\d+)(?:-(\d+))?$", token)
        if match:
            path = token[: match.start()]
            start = int(match.group(1))
            if match.group(2):
                end = int(match.group(2))
        else:
            lines = re.match(r"[ \t]*lines?[ \t]+(\d+)[ \t]*-[ \t]*(\d+)", tail)
            if lines:
                start, end = int(lines.group(1)), int(lines.group(2))
        if not path or any(char in path for char in " \t"):
            return None, None, None
        if any(char in path for char in META_CHARS):
            return None, None, None
        if "/" not in path and not path.endswith(FILE_SUFFIXES):
            return None, None, None
        return path, start, end

    # -- Verify -----------------------------------------------------------
    def check_verify(self, text: str) -> None:
        if not any(ref.valid for ref in self.refs):
            return
        try:
            if self.workspace and len(self.repo_rel) > 1:
                repo_names = {repo: repo for repo in self.repo_rel}
                pairs = brief_lib.verify_spec(text, repo_names, must_exist=False)
            else:
                commands, cwd = brief_lib.verify_spec(text, self.args.root, must_exist=False)
                pairs = [(command, cwd) for command in commands]
        except brief_lib.BriefError as exc:
            self.error("Verify", str(exc))
            return
        verify_full = self.verify_full_allowed(text)
        task_id = self.args.id or os.path.splitext(os.path.basename(self.args.brief))[0]
        task_branch = self.args.branch_prefix + task_id
        verify_ref_groups: list[list[Ref]] = []
        for index, base_ref in enumerate(self.refs):
            refs = self.refs_for_repo(index) if self.parent_id else [base_ref]
            branch = git(base_ref.repo, "symbolic-ref", "--quiet", "--short", "HEAD")
            if base_ref.valid and branch.returncode == 0 and branch.stdout.strip() == task_branch:
                head = Ref(base_ref.repo, "", name="HEAD")
                head.resolve()
                if head.valid:
                    refs = [head] + (refs if self.parent_id else [])
            verify_ref_groups.append(refs)
        suite_files: dict[str, set[str]] = {}
        for command, cwd in pairs:
            self.verify_refs = verify_ref_groups[0]
            self.verify_wt = self.worktrees.get(self.repo_rel[0], "")
            if self.workspace and len(self.repo_rel) > 1:
                repo = next((name for name in sorted(self.repo_rel, key=len, reverse=True)
                             if cwd == name or cwd.startswith(name + "/")), None)
                relative = cwd[len(repo):].lstrip("/") or "." if repo else cwd
                if repo is not None:
                    self.verify_refs = verify_ref_groups[self.repo_rel.index(repo)]
                    self.verify_wt = self.worktrees.get(repo, "")
                if repo is None or not self.verify_path_exists(relative, kind="tree"):
                    self.error("Verify", "Verify cwd must be a relative existing directory: " + cwd)
                    continue
            else:
                relative = os.path.relpath(cwd, self.args.root)
                if relative in ("", "."):
                    relative = "."
                elif self.workspace and (relative == self.repo_rel[0] or relative.startswith(self.repo_rel[0] + "/")):
                    relative = relative[len(self.repo_rel[0]):].lstrip("/") or "."
                if not self.verify_path_exists(relative, kind="tree"):
                    self.error("Verify", "Verify cwd must be a relative existing directory: " + relative)
                    continue
            if SELF_REFERENCE.search(command):
                self.error("Verify", "self-reference: agent-brief verify runs this list")
                continue
            if not verify_full:
                self.check_whole_suite(command)
                suite_files.setdefault(cwd, set()).update(SUITE_FILE.findall(command))
            current = relative
            for segment in split_segments(command):
                current = self.check_segment(segment, current)
        if not verify_full:
            self.check_suite_count(suite_files)

    def check_suite_count(self, suite_files: dict[str, set[str]]) -> None:
        limit = self.kit_config("verify.max_suites")
        limit = int(limit) if limit.isdigit() and int(limit) > 0 else 4
        for files in suite_files.values():
            if len(files) > limit:
                self.error("Verify", f"whole-suite Verify ({len(files)} suite files, max {limit}): "
                           "Verify runs the feature tests only: list the suite-map tests for the Owns paths "
                           "(the full suite runs once at `agent-task check`); a rare exception is `Verify-full: yes — <reason>`")

    def kit_config(self, key: str) -> str:
        try:
            done = subprocess.run(["agent-kit", "config", key], cwd=self.args.root, capture_output=True,
                                  text=True, timeout=20)
        except (OSError, subprocess.SubprocessError):
            return ""
        return done.stdout.strip() if done.returncode == 0 else ""

    def verify_full_allowed(self, text: str) -> bool:
        value = header_segment(text, "Verify-full")
        if value is None:
            return False
        match = re.fullmatch(r"yes(?:\s+(?:—|-)\s+(.+?))?\s*", value.strip())
        if not match:
            self.error("Verify-full", "must be `yes — <reason>`")
            return False
        reason = match.group(1) or header_segment(text, "Reason")
        if not reason or not reason.strip():
            self.error("Verify-full", "Verify-full: yes needs a reason (`yes — <reason>`)")
            return False
        return True

    @staticmethod
    def runs_check(command: str, check: str) -> bool:
        """True when repo.check is the whole normalized command or one whole command segment of it."""
        def norm(text: str) -> str:
            return " ".join(text.split())
        wanted = norm(check)
        if norm(command) == wanted:
            return True
        return any(norm(part) == wanted for part in re.split(r"&&|\|\||[;|\n]", command))

    def check_whole_suite(self, command: str) -> None:
        """Verify runs the feature tests for Owns, never the whole suite (the full suite gates the PR)."""
        hint = ("Verify runs the feature tests only: list the suite-map tests for the Owns paths "
                "(the full suite runs once at `agent-task check`); a rare exception is `Verify-full: yes — <reason>`")
        check = self.kit_config("repo.check")
        if SUITE_GLOB.search(command):
            self.error("Verify", "whole-suite Verify (loop or glob over all test files): " + hint)
        elif FULL_CHECK.search(command) or (check and self.runs_check(command, check)):
            self.error("Verify", "whole-suite Verify (full-check command): " + hint)

    def verify_path_exists(self, path: str, kind: str | None = None) -> bool:
        if path in ("", "."):
            return any(ref.valid for ref in self.verify_refs) and kind in (None, "tree")
        if self.verify_wt:  # a known task worktree is authoritative for existence
            wt_full = self.worktree_in(self.verify_wt, path)
            if wt_full is None:
                return False
            return kind != "tree" or os.path.isdir(wt_full)
        for ref in self.verify_refs:
            found = ref.kind(path)
            if found and (kind is None or found == kind):
                return True
        primary = self.verify_refs[0] if self.verify_refs else None
        if primary is None or not primary.valid or path.startswith("/") or ".." in path.split("/"):
            return False
        disk_path = os.path.join(primary.repo, *path.split("/"))
        if kind == "tree":
            exists = os.path.isdir(disk_path)
        else:
            exists = os.path.exists(disk_path)
        if not exists:
            return False
        ignored = git(primary.repo, "check-ignore", "-q", "--", path)
        return ignored.returncode == 0

    def tokens(self, segment: str) -> list[str]:
        try:
            return shlex.split(segment)
        except ValueError:
            return []

    def check_segment(self, segment: str, cwd: str) -> str:
        """Check one command segment and return the cwd later segments run in."""
        segment = clean_segment(segment)
        if not segment or "$(" in segment:
            return cwd
        words = self.tokens(segment)
        index = 0
        while index < len(words) and (words[index] == "!" or words[index] == "(" or
                                      re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", words[index])):
            index += 1
        words = words[index:]
        if not words:
            return cwd
        head = words[0]
        if head == "cd":
            target = words[1] if len(words) > 1 else ""
            if not target or target.startswith("-"):
                return cwd
            resolved = target if target.startswith("/") else normalise_path(cwd, target)
            if target.startswith("/"):
                if not os.path.isdir(target):
                    self.error("Verify", f"cd {target} does not exist")
                return cwd
            if not self.verify_path_exists(resolved, kind="tree"):
                self.error("Verify", f"cd {target} does not exist")
            return resolved
        if head in ("pnpm", "npm", "yarn"):
            self.check_package(head, words[1:], cwd)
            return cwd
        if head in ("bash", "sh", "node", "python3", "python"):
            self.check_interpreter(head, words[1:], cwd)
            return cwd
        if "/" in head:
            self.check_command_path(head, cwd)
            return cwd
        if head in BASH_KEYWORDS or shutil.which(head):
            return cwd
        self.error("Verify", f"unknown command {head}")
        return cwd

    def check_command_path(self, head: str, cwd: str) -> None:
        relative = normalise_path(cwd, head) if not head.startswith("/") else head
        if any(part == "node_modules" for part in relative.split("/")):
            return
        if head.startswith("/") or head.startswith("./") or head.startswith("../"):
            if head.startswith("/") and os.access(relative, os.X_OK):
                return
            if not self.verify_path_exists(relative) and not self.owns_covers(relative):
                self.error("Verify", f"{head} does not exist")
            return
        if not self.verify_path_exists(relative) and not self.owns_covers(relative):
            self.error("Verify", f"{head} does not exist")

    def package_scripts(self, cwd: str) -> dict | None:
        path = posixpath.join(cwd, "package.json") if cwd not in ("", ".") else "package.json"
        text = None
        full = self.worktree_in(self.verify_wt, path)
        if full is not None and os.path.isfile(full):
            try:
                with open(full, encoding="utf-8", errors="replace") as handle:
                    text = handle.read()
            except (OSError, UnicodeError):
                text = None
        if text is None and not self.verify_wt:
            for ref in self.verify_refs:
                text = ref.show(path)
                if text is not None:
                    break
        if text is None:
            return None
        try:
            value = json.loads(text)
        except ValueError:
            return None
        scripts = value.get("scripts") if isinstance(value, dict) else None
        return scripts if isinstance(scripts, dict) else {}

    def skip_package_flags(self, words: list[str], index: int) -> int:
        """Advance past package-manager flags, including the value of path/scope flags."""
        while index < len(words) and words[index].startswith("-"):
            if words[index] in PACKAGE_VALUE_FLAGS:
                index += 2
            else:
                index += 1
        return index

    def check_package(self, head: str, words: list[str], cwd: str) -> None:
        if any(word in ("exec", "dlx", "install") for word in words):
            return
        directory_flags = {"pnpm": ("-C", "--dir"), "npm": ("--prefix",),
                           "yarn": ("--cwd",)}.get(head, ())
        package_cwd = cwd
        i = 0
        while i < len(words) and words[i].startswith("-") and words[i] != "--":
            word = words[i]
            flag, equals, value = word.partition("=")
            if flag in ("--filter", "-F", "--workspace"):
                return
            if flag in directory_flags:
                if not equals and i + 1 < len(words):
                    value = words[i + 1]
                if value:
                    package_cwd = normalise_path(cwd, value)
            i += 2 if word in PACKAGE_VALUE_FLAGS else 1
        index = self.skip_package_flags(words, 0)
        if index >= len(words):
            return
        sub = words[index]
        if sub in PACKAGE_SKIP:
            return
        if sub == "run":
            index = self.skip_package_flags(words, index + 1)
            if index >= len(words):
                return
            sub = words[index]
        scripts = self.package_scripts(package_cwd)
        label = f"{head} run {sub}" if "run" in words[: index + 1] else f"{head} {sub}"
        if scripts is None:
            self.error("Verify", f"no package.json at {package_cwd} for {label}")
        elif sub not in scripts:
            self.error("Verify", f"{label}: package.json has no script {sub}")

    def check_interpreter(self, head: str, words: list[str], cwd: str) -> None:
        index = 0
        while index < len(words):
            word = words[index]
            if word in ("-m", "--module"):
                return  # the next word is a module name, not a file
            if word in ("-e", "-c", "--eval", "--command"):
                return  # inline code needs no file
            if word in ("-o", "-r", "--require", "-p", "--print"):
                index += 2
                continue
            if word.startswith("-"):
                index += 1
                continue
            if any(char in word for char in META_CHARS):
                return
            path = normalise_path(cwd, word)
            if not self.verify_path_exists(path) and not self.owns_covers(path):
                self.error("Verify", f"{word} does not exist and is not in Owns")
            return

def lint(args) -> int:
    try:
        with open(args.brief, encoding="utf-8") as handle:
            text = handle.read()
    except OSError as exc:
        print(f"agent-brief: cannot read {args.brief}: {exc.strerror or exc}", file=sys.stderr)
        return 2
    linter = Linter(args)
    return linter.run(text)


def load_state(path: str) -> dict:
    with open(path, encoding="utf-8") as handle:
        value = json.load(handle)
    if not isinstance(value, dict):
        raise ValueError()
    return value


VERIFY_DEPTH_ENV = "AGENT_BRIEF_VERIFY_DEPTH"
# A Verify command may legitimately run a test suite that calls `agent-brief verify` once more
# (this repo's own test/brief-lint.sh), so allow a little nesting; anything deeper is a loop that
# the SELF_REFERENCE pattern missed (a script, `bash -c "..."`, an npm script).
VERIFY_MAX_DEPTH = 3


def verify(args) -> int:
    try:
        depth = int(os.environ.get(VERIFY_DEPTH_ENV, "0"))
    except ValueError:
        depth = 0
    if depth >= VERIFY_MAX_DEPTH:
        print(f"agent-brief: nested agent-brief verify refused (depth {depth}, max {VERIFY_MAX_DEPTH})",
              file=sys.stderr)
        return 2
    child_env = dict(os.environ)
    child_env[VERIFY_DEPTH_ENV] = str(depth + 1)
    with open(args.brief, encoding="utf-8") as handle:
        text = handle.read()
    worktree = args.root
    repo_worktrees = None
    state_path = os.path.join(args.root, "build", "tasks", args.id + ".json")
    if os.path.isfile(state_path):
        try:
            state = load_state(state_path)
            repos = state.get("repos")
            if not isinstance(repos, list) or not repos:
                raise ValueError()
            repo_worktrees = {}
            for entry in repos:
                repo = entry["repo"]
                repo_worktree = entry["worktree"]
                if not isinstance(repo, str) or not isinstance(repo_worktree, str) or not os.path.isdir(repo_worktree):
                    raise ValueError()
                repo_worktrees[repo] = repo_worktree
            if len(repos) == 1:
                worktree = repos[0]["worktree"]
        except (OSError, ValueError, KeyError, TypeError):
            print(f"invalid workspace task state: {state_path}", file=sys.stderr)
            return 2
    try:
        if repo_worktrees is not None and len(repo_worktrees) > 1:
            pairs = brief_lib.verify_spec(text, repo_worktrees)
        else:
            commands, cwd = brief_lib.verify_spec(text, worktree)
            pairs = [(command, cwd) for command in commands]
    except brief_lib.BriefError as exc:
        print(str(exc), file=sys.stderr)
        return 2
    if not pairs:
        print("## Verify has no sh block or bullet commands", file=sys.stderr)
        return 2
    # Refuse before running anything: a Verify command that calls `agent-brief verify` would run this
    # same list again, forever (the 2026-11-10 oomd kill of 2605 processes).
    for command, _cwd in pairs:
        if SELF_REFERENCE.search(command):
            print("agent-brief: Verify command calls agent-brief verify (self-reference)", file=sys.stderr)
            return 2
    if args.index is not None:
        if not 1 <= args.index <= len(pairs):
            print(f"no Verify command {args.index} (the brief has {len(pairs)})", file=sys.stderr)
            return 2
        pairs = [pairs[args.index - 1]]
    for command, cwd in pairs:
        try:
            code = subprocess.run(["bash", "-c", command], cwd=cwd, env=child_env).returncode
        except OSError as exc:
            print(f"{exc}", file=sys.stderr)
            code = 1
        print(("Verify PASS: " if code == 0 else "Verify FAIL: ") + command, flush=True)
        if code:
            return code if 0 < code <= 125 else 1
    return 0


def parse(argv: list[str]):
    class Args:
        pass

    if not argv:
        print(USAGE, file=sys.stderr)
        raise SystemExit(2)
    action, rest = argv[0], argv[1:]
    if action not in ("lint", "verify"):
        print(USAGE, file=sys.stderr)
        raise SystemExit(2)
    args = Args()
    args.action = action
    args.root = ""
    args.mode = "repo"
    args.brief = ""
    args.id = ""
    args.tool = ""
    args.base_branch = "main"
    args.branch_prefix = "task/"
    args.repo = []
    args.worktree = ""
    args.index = None
    index = 0
    while index < len(rest):
        item = rest[index]
        if item in ("--root", "--mode", "--brief", "--id", "--tool", "--base-branch",
                    "--branch-prefix", "--repo", "--index", "--worktree"):
            if index + 1 >= len(rest):
                print(USAGE, file=sys.stderr)
                raise SystemExit(2)
            value = rest[index + 1]
            index += 2
            if item == "--root":
                args.root = value
            elif item == "--mode":
                args.mode = value
            elif item == "--brief":
                args.brief = value
            elif item == "--id":
                args.id = value
            elif item == "--tool":
                args.tool = value
            elif item == "--base-branch":
                args.base_branch = value
            elif item == "--branch-prefix":
                args.branch_prefix = value or "task/"
            elif item == "--repo":
                args.repo.append(value)
            elif item == "--worktree":
                args.worktree = value
            else:
                if not value.isdigit():
                    print(USAGE, file=sys.stderr)
                    raise SystemExit(2)
                args.index = int(value)
            continue
        print(USAGE, file=sys.stderr)
        raise SystemExit(2)
    if not args.root or not args.brief or args.mode not in ("repo", "workspace"):
        print(USAGE, file=sys.stderr)
        raise SystemExit(2)
    if args.tool and args.tool not in TOOL_NAMES:
        print(f"agent-brief: invalid tool: {args.tool}", file=sys.stderr)
        raise SystemExit(2)
    return args


def legacy_tooling_warnings(body: str) -> list[str]:
    if re.search(r"per-file-ignores|format exclude|baseline file|basedpyright-baseline\.json", body, re.I):
        return []
    edit = re.search(r"noqa|--fix\b|ruff format|legacy files", body, re.I)
    if not edit or not re.search(r"\b(?:ruff|lint\w*|format\w*|basedpyright|pyright|type-?check\w*)\b", body, re.I):
        return []
    return [f"mentions `{edit.group(0)}` for lint/format tooling, which edits legacy files outside Owns; record the debt in tool config instead (ruff `per-file-ignores`, ruff format `exclude`, basedpyright-baseline.json) and leave legacy files untouched"]


def main() -> int:
    try:
        args = parse(sys.argv[1:])
        if args.action == "lint":
            return lint(args)
        if not args.id:
            print(USAGE, file=sys.stderr)
            return 2
        return verify(args)
    except SystemExit:
        raise
    except BaseException as exc:  # noqa: BLE001 - a crash must stay one quiet line
        print(f"agent-brief: internal error: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())

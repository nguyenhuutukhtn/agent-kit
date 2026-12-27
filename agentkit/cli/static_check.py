#!/usr/bin/env python3
"""agent-kit static: run static-analysis tools on changed files only (shellcheck, ruff, pyright, tsc, eslint)."""

from __future__ import annotations

import ast
import fnmatch
import importlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
from typing import Protocol, TypedDict, cast

try:
    import tomllib
except ModuleNotFoundError:
    tomllib = None


class _ConfigModule(Protocol):
    ConfigError: type[Exception]

    def resolve_root(self) -> tuple[str, str]: ...
    def load(self, root: str, mode: str, strict: bool = False) -> dict[str, object]: ...
    def shipped_share_file(self, name: str) -> str | None: ...


class ToolResult(TypedDict):
    tool: str
    status: str
    files: int
    seconds: float
    findings_path: str | None
    output: str


class StaticOptions(TypedDict):
    base: str | None
    files: list[str] | None
    full: bool
    json: bool
    require: bool


def _load_config() -> _ConfigModule:
    # config.py is a legacy lib/ module; lib/ sits beside agentkit/ in the repo and in the installed layout.
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    for directory in (os.environ.get("AGENT_KIT_LIB", ""), os.path.join(root, "lib")):
        if directory and os.path.isfile(os.path.join(directory, "config.py")):
            sys.path.insert(0, directory)
            break
    return cast(_ConfigModule, importlib.import_module("config"))


cfg = _load_config()

USAGE = "usage: agent-kit static [--base <ref>] [--files <path>...] [--full|--all] [--json] [--require]"
TYPES = ("shell", "python", "ts")
TOOLS = {
    "shell": ("shellcheck", "shfmt"),
    "python": ("ruff", "ruff-format", "basedpyright", "pyright", "lint-imports"),
    "ts": ("tsc", "eslint"),
}
TS_EXT = (".ts", ".tsx", ".js", ".jsx")
CAP_LINES = 40
SHEBANG = re.compile(rb"^#!\s*(?:/usr/bin/env\s+(?:-S\s+)?)?\S*\b(?:ba)?sh\b")
READABILITY_SHELL_PATHS = ("bin/*", "lib/*.sh", "test/*.sh")
_HUNK_HEADER = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@")
_SHELL_FUNCTION = re.compile(
    r"^\s*(?:function\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*\(\s*\))?\s*\{?|"
    r"([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*\)\s*\{?)"
)
_SHELL_DECLARATION = re.compile(r"^\s*(?:export|local|readonly|declare|typeset)\s+(.*)$")
_SHELL_ASSIGNMENT = re.compile(r"^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=")
_SHELL_FOR = re.compile(r"^\s*for\s+([A-Za-z_][A-Za-z0-9_]*)\s+in\b")
_SHELL_READ = re.compile(r"^\s*read\s+(?:-[A-Za-z]+\s+)*([A-Za-z_][A-Za-z0-9_]*)")
_SHELL_IDENTIFIER = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
_SHELL_HEREDOC = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")
ESLINT_CONFIGS = (
    "eslint.config.js",
    "eslint.config.mjs",
    "eslint.config.cjs",
    "eslint.config.ts",
    ".eslintrc",
    ".eslintrc.js",
    ".eslintrc.cjs",
    ".eslintrc.json",
    ".eslintrc.yml",
    ".eslintrc.yaml",
)


def git(root: str, *args: str) -> list[str]:
    out = subprocess.run(["git", "-C", root, *args], capture_output=True, text=True)
    return [line for line in out.stdout.split("\n") if line] if out.returncode == 0 else []


def _merge_base(root: str, base: str) -> str | None:
    """Resolve base to its merge-base with HEAD, or None when it cannot be resolved."""
    found = git(root, "merge-base", base, "HEAD") or git(root, "merge-base", "origin/" + base, "HEAD")
    return found[0] if found else None


def changed_files(root: str, base: str, full: bool) -> list[str] | None:
    """Changed file names, or None when base cannot be resolved to a merge-base."""
    if full:
        names = git(root, "ls-files") + git(root, "ls-files", "--others", "--exclude-standard")
    else:
        merge_commit = _merge_base(root, base)
        if merge_commit is None:
            return None
        names = git(root, "diff", "--name-only", "--diff-filter=d", merge_commit) + git(
            root, "ls-files", "--others", "--exclude-standard"
        )
    return sorted({n for n in names if os.path.isfile(os.path.join(root, n))})


def file_type(root: str, name: str) -> str | None:
    ext = os.path.splitext(name)[1]
    if ext == ".sh":
        return "shell"
    if ext == ".py":
        return "python"
    if ext in TS_EXT:
        return "ts"
    if not ext:
        try:
            with open(os.path.join(root, name), "rb") as handle:
                return "shell" if SHEBANG.match(handle.readline(256)) else None
        except OSError:
            return None
    return None


def has_any(root: str, names: tuple[str, ...]) -> bool:
    return any(os.path.exists(os.path.join(root, n)) for n in names)


def _default_python_typechecker(root: str) -> str:
    if find_tool(root, "basedpyright") is not None:
        return "basedpyright"
    if find_tool(root, "pyright") is not None:
        return "pyright"
    return "basedpyright"


def plan(root: str, spec: str) -> dict[str, list[str]]:
    if not spec.strip():
        out = {
            "shell": ["shellcheck", "shfmt"],
            "python": ["ruff", "ruff-format", _default_python_typechecker(root)],
            "ts": [],
        }
        if has_importlinter_config(root):
            out["python"].append("lint-imports")
        if has_any(root, ("tsconfig.json",)):
            out["ts"].append("tsc")
        if has_any(root, ESLINT_CONFIGS):
            out["ts"].append("eslint")
        return out
    out: dict[str, list[str]] = {t: [] for t in TYPES}
    for entry in spec.split():
        kind, sep, tools = entry.partition("=")
        if not sep or kind not in TYPES:
            raise ValueError(f"repo.static: bad entry '{entry}' (want type=tool[,tool], types: {', '.join(TYPES)})")
        for tool in filter(None, tools.split(",")):
            if tool not in TOOLS[kind]:
                raise ValueError(f"repo.static: unknown {kind} tool '{tool}'")
            if tool not in out[kind]:
                out[kind].append(tool)
    return out


def find_tool(root: str, tool: str) -> str | None:
    tool = "ruff" if tool == "ruff-format" else tool
    venv_tool = os.path.join(root, ".venv", "bin", tool)
    if os.access(venv_tool, os.X_OK):
        return venv_tool
    local = os.path.join(root, "node_modules", ".bin", tool)
    return shutil.which(tool) or (local if tool in ("tsc", "eslint") and os.access(local, os.X_OK) else None)


def has_importlinter_config(root: str) -> bool:
    if has_any(root, (".importlinter",)) or has_toml_table(root, "tool.importlinter"):
        return True
    try:
        with open(os.path.join(root, "setup.cfg"), encoding="utf-8") as handle:
            return any(line.strip() == "[importlinter]" for line in handle)
    except OSError:
        return False


def default_file(name: str) -> str | None:
    return cfg.shipped_share_file("static/" + name)


def has_toml_table(root: str, table: str) -> bool:
    try:
        with open(os.path.join(root, "pyproject.toml"), encoding="utf-8") as handle:
            return any(line.strip().startswith(f"[{table}") for line in handle)
    except OSError:
        return False


def _str_dict(value: object) -> dict[str, object]:
    if not isinstance(value, dict):
        return {}
    raw = cast(dict[object, object], value)
    return {key: item for key, item in raw.items() if isinstance(key, str)}


def legacy_shell_patterns(root: str) -> list[str]:
    pyproject = os.path.join(root, "pyproject.toml")
    if not os.path.isfile(pyproject):
        return []
    if tomllib is None:
        print(
            "static: warning: tomllib unavailable (Python <3.11); skipping pyproject.toml tool config",
            file=sys.stderr,
        )
        return []
    try:
        with open(pyproject, "rb") as handle:
            data = _str_dict(tomllib.load(handle))
    except (OSError, tomllib.TOMLDecodeError):
        return []
    tool = _str_dict(data.get("tool"))
    plugin = _str_dict(tool.get("agent-kit"))
    section = _str_dict(plugin.get("static"))
    patterns = section.get("legacy-shell")
    if not isinstance(patterns, list):
        return []
    return [pattern for pattern in cast(list[object], patterns) if isinstance(pattern, str)]


def _fallback_args(flag: str, default_name: str, has_config: bool) -> list[str]:
    if has_config:
        return []
    path = default_file(default_name)
    return [flag, path] if path else []


def _python_command(root: str, tool: str, exe: str, files: list[str]) -> list[str] | None:
    if tool == "ruff":
        has_config = has_any(root, ("ruff.toml", ".ruff.toml")) or has_toml_table(root, "tool.ruff")
        return [exe, "check", "--force-exclude", *_fallback_args("--config", "ruff.toml", has_config), *files]
    if tool == "ruff-format":
        return [exe, "format", "--check", "--force-exclude", *files]
    if tool == "pyright":
        has_config = has_any(root, ("pyrightconfig.json",)) or has_toml_table(root, "tool.pyright")
        return [exe, *_fallback_args("-p", "pyrightconfig.json", has_config), *files]
    if tool == "basedpyright":
        has_config = (
            has_any(root, ("pyrightconfig.json",))
            or has_toml_table(root, "tool.basedpyright")
            or has_toml_table(root, "tool.pyright")
        )
        return [exe, *_fallback_args("-p", "pyrightconfig.json", has_config), *files]
    if tool == "lint-imports":
        return [exe, "--no-logo", "--no-cache"]
    return None


def command(root: str, tool: str, exe: str, files: list[str]) -> list[str]:
    if tool == "shellcheck":
        has_config = os.path.exists(os.path.join(root, ".shellcheckrc"))
        return [
            exe,
            "--severity=warning",
            "--shell=bash",
            *_fallback_args("--rcfile", "shellcheckrc", has_config),
            *files,
        ]
    if tool == "shfmt":
        return [exe, "-d", "-i", "4", "-ci", "-bn", *files]
    py_cmd = _python_command(root, tool, exe, files)
    if py_cmd is not None:
        return py_cmd
    if tool == "tsc":
        return [exe, "--noEmit"]
    return [exe, *files]


def run_tool(root: str, tool: str, exe: str, files: list[str], logdir: str) -> ToolResult:
    start = time.time()
    try:
        proc = subprocess.run(
            command(root, tool, exe, files), cwd=root, capture_output=True, text=True, errors="replace"
        )
        status, output = ("PASS" if proc.returncode == 0 else "FAIL"), proc.stdout + proc.stderr
    except OSError as exc:
        status, output = "FAIL", f"cannot run {tool}: {exc}\n"
    seconds = round(time.time() - start, 1)
    path = None
    if status == "FAIL":
        os.makedirs(logdir, exist_ok=True)
        path = os.path.join(logdir, f"static-{tool}-{int(time.time())}-{os.getpid()}.log")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(output)
    return {
        "tool": tool,
        "status": status,
        "files": len(files),
        "seconds": seconds,
        "findings_path": path,
        "output": output,
    }


def _basedpyright_runs(root: str, exe: str, files: list[str]) -> list[list[str]]:
    agentkit_files = [name for name in files if name.startswith("agentkit/")]
    other_files = [name for name in files if not name.startswith("agentkit/")]
    runs: list[list[str]] = []
    if agentkit_files:
        runs.append([exe, *agentkit_files])
    if other_files:
        lib_config = os.path.join(root, "pyrightconfig.lib.json")
        if os.path.isfile(lib_config):
            runs.append([exe, "-p", lib_config, *other_files])
        else:
            runs.append(command(root, "basedpyright", exe, other_files))
    return runs


def run_basedpyright(root: str, exe: str, files: list[str], logdir: str) -> ToolResult:
    start = time.time()
    outputs: list[str] = []
    statuses: list[str] = []
    for invocation in _basedpyright_runs(root, exe, files):
        try:
            proc = subprocess.run(invocation, cwd=root, capture_output=True, text=True, errors="replace")
            statuses.append("PASS" if proc.returncode == 0 else "FAIL")
            outputs.append(proc.stdout + proc.stderr)
        except OSError as exc:
            statuses.append("FAIL")
            outputs.append(f"cannot run basedpyright: {exc}\n")
    status = "FAIL" if "FAIL" in statuses else "PASS"
    output = "".join(outputs)
    seconds = round(time.time() - start, 1)
    path = None
    if status == "FAIL":
        os.makedirs(logdir, exist_ok=True)
        path = os.path.join(logdir, f"static-basedpyright-{int(time.time())}-{os.getpid()}.log")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(output)
    return {
        "tool": "basedpyright",
        "status": status,
        "files": len(files),
        "seconds": seconds,
        "findings_path": path,
        "output": output,
    }


def skipped_result(tool: str, files: int) -> ToolResult:
    return {"tool": tool, "status": "SKIPPED", "files": files, "seconds": 0, "findings_path": None, "output": ""}


def _set_flag(opts: StaticOptions, arg: str) -> bool:
    if arg in ("--full", "--all"):
        opts["full"] = True
        return True
    if arg == "--json":
        opts["json"] = True
        return True
    if arg == "--require":
        opts["require"] = True
        return True
    return False


def parse_args(argv: list[str]) -> StaticOptions:
    opts: StaticOptions = {"base": None, "files": None, "full": False, "json": False, "require": False}
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--base" and i + 1 < len(argv):
            opts["base"] = argv[i + 1]
            i += 2
        elif arg == "--files":
            i += 1
            files: list[str] = []
            while i < len(argv) and not argv[i].startswith("--"):
                files.append(argv[i])
                i += 1
            if not files:
                raise ValueError("--files needs at least one path")
            opts["files"] = files
        elif _set_flag(opts, arg):
            i += 1
        else:
            raise ValueError(f"unknown argument {arg}")
    if opts["full"] and opts["files"] is not None:
        raise ValueError("--full and --files are mutually exclusive")
    return opts


def non_legacy_shell(root: str, names: list[str]) -> list[str]:
    patterns = legacy_shell_patterns(root)
    return [name for name in names if not any(fnmatch.fnmatchcase(name, pattern) for pattern in patterns)]


Finding = tuple[str, int, str, str]


def _load_abbreviations() -> tuple[set[str], set[str]]:
    denied: set[str] = set()
    allowed: set[str] = set()
    path = cfg.shipped_share_file("static/abbreviations.txt")
    if path is None:
        return denied, allowed
    try:
        with open(path, encoding="utf-8") as handle:
            for raw_line in handle:
                line = raw_line.strip()
                if not line or line.startswith("#"):
                    continue
                key, separator, rest = line.partition("=")
                if not separator:
                    key, rest = "deny", line
                tokens = {token.lower() for token in rest.split()}
                if key.strip() == "deny":
                    denied.update(tokens)
                elif key.strip() == "allow":
                    allowed.update(tokens)
    except OSError:
        return set(), set()
    return denied, allowed


def _identifier_tokens(identifier: str) -> list[str]:
    tokens: list[str] = []
    for part in identifier.split("_"):
        if not part:
            continue
        part = re.sub(r"([a-z0-9])([A-Z])", r"\1_\2", part)
        part = re.sub(r"([A-Z]+)([A-Z][a-z])", r"\1_\2", part)
        tokens.extend(token.lower() for token in part.split("_") if token)
    return tokens


def _abbreviation_token(identifier: str, denied: set[str], allowed: set[str]) -> str | None:
    for token in _identifier_tokens(identifier):
        if token in denied and token not in allowed:
            return token
    return None


def _collect_docstring_findings(nodes: list[ast.stmt], in_class: bool, findings: list[tuple[int, str, str]]) -> None:
    for node in nodes:
        if isinstance(node, ast.ClassDef):
            if node.name.startswith("_"):
                continue
            if ast.get_docstring(node) is None:
                findings.append((node.lineno, "D101", "missing docstring in public class"))
            _collect_docstring_findings(node.body, True, findings)
        elif (
            isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef))
            and not node.name.startswith("_")
            and ast.get_docstring(node) is None
        ):
            rule, kind = ("D102", "method") if in_class else ("D103", "function")
            findings.append((node.lineno, rule, f"missing docstring in public {kind}"))


def _python_docstring_findings(tree: ast.Module) -> list[tuple[int, str, str]]:
    findings: list[tuple[int, str, str]] = []
    if ast.get_docstring(tree) is None:
        findings.append((1, "D100", "missing docstring in public module"))
    _collect_docstring_findings(tree.body, False, findings)
    return findings


def _python_identifier_candidates(tree: ast.AST) -> list[tuple[int, str, str]]:
    candidates: list[tuple[int, str, str]] = []
    for node in ast.walk(tree):
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            candidates.append((node.lineno, "function", node.name))
        elif isinstance(node, ast.arg):
            candidates.append((node.lineno, "parameter", node.arg))
        elif isinstance(node, ast.Name) and isinstance(node.ctx, ast.Store):
            candidates.append((node.lineno, "variable", node.id))
        elif isinstance(node, ast.ExceptHandler) and node.name:
            candidates.append((node.lineno, "variable", node.name))
    return candidates


def _check_python(name: str, text: str, added: set[int], denied: set[str], allowed: set[str]) -> list[Finding]:
    try:
        tree = ast.parse(text, filename=name)
    except SyntaxError:
        return []
    findings: list[Finding] = []
    for line, rule, message in _python_docstring_findings(tree):
        if line in added:
            findings.append((name, line, rule, message))
    seen: set[tuple[int, str]] = set()
    for line, kind, identifier in _python_identifier_candidates(tree):
        if line not in added or (line, identifier) in seen:
            continue
        token = _abbreviation_token(identifier, denied, allowed)
        if token is not None:
            seen.add((line, identifier))
            findings.append((name, line, "abbreviation", f"{kind} '{identifier}' uses abbreviation '{token}'"))
    return findings


def _shell_code_lines(lines: list[str]) -> list[tuple[int, str]]:
    code: list[tuple[int, str]] = []
    delimiter: str | None = None
    for number, line in enumerate(lines, 1):
        if delimiter is not None:
            if line.strip() == delimiter:
                delimiter = None
            continue
        if not line.lstrip().startswith("#"):
            code.append((number, line))
            match = _SHELL_HEREDOC.search(line)
            if match:
                delimiter = match.group(2)
    return code


def _shell_function_name(line: str) -> str | None:
    match = _SHELL_FUNCTION.match(line)
    if match is None:
        return None
    return match.group(1) or match.group(2)


def _shell_variable_names(line: str) -> list[str]:
    names: list[str] = []
    match = _SHELL_ASSIGNMENT.match(line)
    if match:
        names.append(match.group(1))
    declaration = _SHELL_DECLARATION.match(line)
    if declaration:
        for word in declaration.group(1).split():
            candidate = word.split("=", 1)[0].strip(";")
            if _SHELL_IDENTIFIER.match(candidate) and candidate not in names:
                names.append(candidate)
    for pattern in (_SHELL_FOR, _SHELL_READ):
        match = pattern.match(line)
        if match and match.group(1) not in names:
            names.append(match.group(1))
    return names


def _scan_shell(name: str, lines: list[str], added: set[int], denied: set[str], allowed: set[str]) -> list[Finding]:
    findings: list[Finding] = []
    seen: set[tuple[int, str]] = set()
    for number, line in _shell_code_lines(lines):
        function_name = _shell_function_name(line)
        if function_name and number in added:
            previous = lines[number - 2].lstrip() if number >= 2 else ""
            if not previous.startswith("#") or previous.startswith("#!"):
                message = f"function '{function_name}' lacks a comment line directly above its definition"
                findings.append((name, number, "missing-function-comment", message))
        if number not in added:
            continue
        identifiers = _shell_variable_names(line)
        if function_name:
            identifiers.insert(0, function_name)
        for identifier in identifiers:
            if (number, identifier) in seen:
                continue
            token = _abbreviation_token(identifier, denied, allowed)
            if token is not None:
                seen.add((number, identifier))
                findings.append((name, number, "abbreviation", f"abbreviation '{token}' in identifier '{identifier}'"))
    return findings


def _file_lines(root: str, name: str) -> set[int]:
    try:
        with open(os.path.join(root, name), encoding="utf-8", errors="replace") as handle:
            return set(range(1, len(handle.read().splitlines()) + 1))
    except OSError:
        return set()


def _diff_added_lines(root: str, base_commit: str, name: str) -> set[int]:
    added: set[int] = set()
    for line in git(root, "diff", "--unified=0", "--no-color", base_commit, "--", name):
        match = _HUNK_HEADER.match(line)
        if match is None:
            continue
        start = int(match.group(1))
        count = int(match.group(2)) if match.group(2) is not None else 1
        added.update(range(start, start + count))
    return added


def _is_readability_shell(name: str) -> bool:
    return any(fnmatch.fnmatchcase(name, pattern) for pattern in READABILITY_SHELL_PATHS)


def readability_targets(groups: dict[str, list[str]]) -> list[str]:
    """Files readability inspects: every Python file and shell files under bin/, lib/ and test/."""
    names = list(groups["python"])
    names.extend(name for name in groups["shell"] if _is_readability_shell(name))
    return sorted(set(names))


def readability_added_lines(root: str, opts: StaticOptions, base: str, names: list[str]) -> dict[str, set[int]]:
    """Map selected files to the line numbers the diff adds, or all lines for --files."""
    if opts["files"] is not None:
        return {name: _file_lines(root, name) for name in names}
    merge_commit = _merge_base(root, base)
    if merge_commit is None:
        print(f"static: readability skipped: cannot resolve base {base}", file=sys.stderr)
        return {}
    changed = set(git(root, "diff", "--name-only", "--diff-filter=d", merge_commit))
    tracked = set(git(root, "ls-files"))
    added: dict[str, set[int]] = {}
    for name in names:
        if name in changed:
            added[name] = _diff_added_lines(root, merge_commit, name)
        elif name not in tracked:
            added[name] = _file_lines(root, name)
    return added


def run_readability(root: str, names: list[str], added: dict[str, set[int]]) -> ToolResult:
    """Check docstrings, shell function comments and abbreviations on added lines only."""
    start = time.time()
    denied, allowed = _load_abbreviations()
    findings: list[Finding] = []
    for name in names:
        lines_added = added.get(name)
        if not lines_added:
            continue
        try:
            with open(os.path.join(root, name), encoding="utf-8", errors="replace") as handle:
                text = handle.read()
        except OSError:
            continue
        kind = file_type(root, name)
        if kind == "python":
            findings.extend(_check_python(name, text, lines_added, denied, allowed))
        elif kind == "shell":
            findings.extend(_scan_shell(name, text.splitlines(), lines_added, denied, allowed))
    findings.sort(key=lambda item: (item[0], item[1], item[2], item[3]))
    output = "".join(f"{path}:{line} {rule} {message}\n" for path, line, rule, message in findings)
    status = "FAIL" if findings else "PASS"
    log_path = None
    if status == "FAIL":
        logdir = os.path.join(root, "build", "logs")
        os.makedirs(logdir, exist_ok=True)
        log_path = os.path.join(logdir, f"static-readability-{int(time.time())}-{os.getpid()}.log")
        with open(log_path, "w", encoding="utf-8") as handle:
            handle.write(output)
    return {
        "tool": "readability",
        "status": status,
        "files": len(names),
        "seconds": round(time.time() - start, 1),
        "findings_path": log_path,
        "output": output,
    }


def run_selected_tools(
    root: str, tools: dict[str, list[str]], groups: dict[str, list[str]]
) -> tuple[list[ToolResult], list[str]]:
    results: list[ToolResult] = []
    missing: list[str] = []
    logdir = os.path.join(root, "build", "logs")
    for kind in TYPES:
        if not groups[kind]:
            continue
        for tool in tools[kind]:
            if tool in ("lint-imports", "basedpyright"):
                continue
            exe = find_tool(root, tool)
            if exe is None:
                missing.append("ruff" if tool == "ruff-format" else tool)
                results.append(skipped_result(tool, len(groups[kind])))
                continue
            results.append(run_tool(root, tool, exe, groups[kind], logdir))
    if "basedpyright" in tools["python"] and groups["python"]:
        exe = find_tool(root, "basedpyright")
        if exe is None:
            missing.append("basedpyright")
            results.append(skipped_result("basedpyright", len(groups["python"])))
        else:
            results.append(run_basedpyright(root, exe, groups["python"], logdir))
    if "lint-imports" in tools["python"]:
        exe = find_tool(root, "lint-imports")
        if exe is None:
            missing.append("lint-imports")
            results.append(skipped_result("lint-imports", len(groups["python"])))
        else:
            results.append(run_tool(root, "lint-imports", exe, groups["python"], logdir))
    return results, missing


def print_results(results: list[ToolResult], as_json: bool) -> None:
    if as_json:
        payload = [
            {
                "tool": r["tool"],
                "status": r["status"],
                "files": r["files"],
                "seconds": r["seconds"],
                "findings_path": r["findings_path"],
            }
            for r in results
        ]
        print(json.dumps(payload))
        return
    for result in results:
        if result["status"] == "SKIPPED":
            print(f"static: {result['tool']} skipped (not installed)")
            continue
        print(f"static: {result['tool']} {result['status']} ({result['files']} files, {result['seconds']}s)")
        if result["status"] == "FAIL":
            lines = result["output"].splitlines()
            print("\n".join(lines[:CAP_LINES]))
            if len(lines) > CAP_LINES:
                print(f"... {len(lines) - CAP_LINES} more lines")
            print(f"static: full output: {result['findings_path']}")


def select_groups(root: str, opts: StaticOptions, values: dict[str, object]) -> dict[str, list[str]] | int:
    opt_files = opts["files"]
    if opt_files is not None:
        names = sorted({os.path.relpath(os.path.abspath(f), root) for f in opt_files if os.path.isfile(f)})
    else:
        base = opts["base"] or str(values["repo.base_branch"])
        found = changed_files(root, base, opts["full"])
        if found is None:
            print(f"static: cannot resolve base {base}", file=sys.stderr)
            return 2
        names = found
    groups: dict[str, list[str]] = {t: [] for t in TYPES}
    for name in names:
        kind = file_type(root, name)
        if kind:
            groups[kind].append(name)
    return groups


def _is_required(opts: StaticOptions, values: dict[str, object]) -> bool:
    return bool(values["static.require"]) or opts["require"] or os.environ.get("AGENT_STATIC_REQUIRE") == "1"


def main(argv: list[str]) -> int:
    try:
        opts = parse_args(argv)
    except ValueError as exc:
        print(f"static: {exc}\n{USAGE}", file=sys.stderr)
        return 2
    try:
        root, mode = cfg.resolve_root()
        values = cfg.load(root, mode, strict=opts["full"])
    except cfg.ConfigError as exc:
        print(f"static: {exc}", file=sys.stderr)
        return 2
    if mode == "workspace":
        print("static: run inside a repository (workspace mode not supported yet)", file=sys.stderr)
        return 2
    spec = str(values["repo.static"]).strip()
    if spec == "none":
        print("static: disabled")
        return 0
    try:
        tools = plan(root, spec)
    except ValueError as exc:
        print(f"static: {exc}", file=sys.stderr)
        return 2
    groups = select_groups(root, opts, values)
    if isinstance(groups, int):
        return groups
    tool_groups = groups
    if opts["full"]:
        tool_groups = {**groups, "shell": non_legacy_shell(root, groups["shell"])}
    results, missing = run_selected_tools(root, tools, tool_groups)
    if bool(values.get("static.readability", False)):
        targets = readability_targets(groups)
        base = opts["base"] or str(values["repo.base_branch"])
        added = readability_added_lines(root, opts, base, targets)
        results.append(run_readability(root, targets, added))
    print_results(results, opts["json"])
    if missing and _is_required(opts, values):
        print(f"static: required tools not installed: {', '.join(sorted(set(missing)))}", file=sys.stderr)
        return 3
    return 1 if any(result["status"] == "FAIL" for result in results) else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

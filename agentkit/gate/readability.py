"""Readability gate: docstrings, parameter docs, shell comments and abbreviations on added lines."""

from __future__ import annotations

import ast
import fnmatch
import os
import re
import time
from collections.abc import Callable
from typing import TypedDict

Finding = tuple[str, int, str, str]


class ToolResult(TypedDict):
    """Result of one static tool run."""

    tool: str
    status: str
    files: int
    seconds: float
    findings_path: str | None
    output: str


READABILITY_SHELL_PATHS = ("bin/*", "lib/*.sh", "test/*.sh")
SHELL_ARGUMENTS_PATHS = ("bin/*", "lib/*.sh")
SHELL_POSITIONAL = re.compile(r"(?<!\\)\$(?:[1-9]|[@*]|\{[1-9@*][^}]*\})|(?<![A-Za-z0-9_])shift(?![A-Za-z0-9_])")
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
_PARAM_LINE = re.compile(r"^([*]{0,2}[A-Za-z_][A-Za-z0-9_]*)\s*(?:\([^)]*\))?\s*:")


def _load_abbreviations(path: str | None) -> tuple[set[str], set[str]]:
    """Load the shipped abbreviation denylist and allowlist from a file."""
    denied: set[str] = set()
    allowed: set[str] = set()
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
    """Split an identifier into lowercase underscore/camel-case word tokens."""
    tokens: list[str] = []
    for part in identifier.split("_"):
        if not part:
            continue
        part = re.sub(r"([a-z0-9])([A-Z])", r"\1_\2", part)
        part = re.sub(r"([A-Z]+)([A-Z][a-z])", r"\1_\2", part)
        tokens.extend(token.lower() for token in part.split("_") if token)
    return tokens


def _abbreviation_token(identifier: str, denied: set[str], allowed: set[str]) -> str | None:
    """Return the first denylisted word token in an identifier, if any."""
    for token in _identifier_tokens(identifier):
        if token in denied and token not in allowed:
            return token
    return None


def _is_test_path(name: str) -> bool:
    """Return True when a path is inside a tests directory."""
    parts = name.replace("\\", "/").split("/")
    return "tests" in parts


def _is_test_function(node: ast.FunctionDef | ast.AsyncFunctionDef) -> bool:
    """Return True when a function name is a test function."""
    return node.name == "test" or node.name.startswith("test_")


def _iter_functions(node: ast.AST, in_class: bool) -> list[tuple[ast.FunctionDef | ast.AsyncFunctionDef, bool]]:
    """Collect functions and methods below an AST node with their in-class flag."""
    found: list[tuple[ast.FunctionDef | ast.AsyncFunctionDef, bool]] = []
    for child in ast.iter_child_nodes(node):
        if isinstance(child, ast.ClassDef):
            found.extend(_iter_functions(child, True))
        elif isinstance(child, ast.FunctionDef | ast.AsyncFunctionDef):
            found.append((child, in_class))
            found.extend(_iter_functions(child, False))
        else:
            found.extend(_iter_functions(child, in_class))
    return found


def _function_changed(node: ast.FunctionDef | ast.AsyncFunctionDef, added: set[int]) -> bool:
    """Return True when a function's def line or body includes an added line."""
    if node.lineno in added:
        return True
    first = node.body[0].lineno if node.body else node.lineno
    end = node.end_lineno or node.lineno
    return not added.isdisjoint(range(first, end + 1))


def _body_line_count(node: ast.FunctionDef | ast.AsyncFunctionDef) -> int:
    """Count the lines of a function body, excluding the def line."""
    if not node.body:
        return 0
    return (node.end_lineno or node.lineno) - node.body[0].lineno + 1


def _documented_params(docstring: str) -> set[str]:
    """Return parameter names documented in the docstring's Args: section."""
    names: set[str] = set()
    in_args = False
    base_indent = 0
    for raw_line in docstring.splitlines():
        stripped = raw_line.strip()
        indent = len(raw_line) - len(raw_line.lstrip())
        if not in_args:
            if stripped.startswith("Args:"):
                in_args = True
                base_indent = indent
            continue
        if not stripped:
            continue
        if indent <= base_indent:
            in_args = False
            continue
        head, separator, _ = stripped.partition(":")
        if not separator:
            continue
        for entry in head.split(","):
            match = _PARAM_LINE.match(entry.strip() + ":")
            if match:
                names.add(match.group(1).lstrip("*"))
    return names


def _function_params(node: ast.FunctionDef | ast.AsyncFunctionDef) -> list[str]:
    """Return parameter names of a function, excluding self and cls."""
    arguments = node.args
    parameters = [argument.arg for argument in arguments.posonlyargs + arguments.args + arguments.kwonlyargs]
    for extra in (arguments.vararg, arguments.kwarg):
        if extra is not None:
            parameters.append(extra.arg)
    return [name for name in parameters if name not in ("self", "cls")]


def _function_findings(name: str, tree: ast.Module, added: set[int]) -> list[Finding]:
    """Return docstring and parameter-doc findings for changed Python functions and methods."""
    findings: list[Finding] = []
    in_tests = _is_test_path(name)
    for node, in_class in _iter_functions(tree, False):
        if not _function_changed(node, added) or in_tests or _is_test_function(node):
            continue
        docstring = ast.get_docstring(node)
        kind = "method" if in_class else "function"
        rule = "D102" if in_class else "D103"
        if not node.name.startswith("_"):
            if docstring is None:
                findings.append((name, node.lineno, rule, f"missing docstring in public {kind}"))
            else:
                documented = _documented_params(docstring)
                missing = [param for param in _function_params(node) if param not in documented]
                if missing:
                    listed = ", ".join(f"'{param}'" for param in missing)
                    findings.append((name, node.lineno, "D417", f"missing argument description in Args: for {listed}"))
        elif docstring is None and _body_line_count(node) >= 10:
            findings.append((name, node.lineno, rule, f"missing docstring in non-public {kind} of 10+ lines"))
    return findings


def _class_findings(nodes: list[ast.stmt], added: set[int], findings: list[tuple[int, str, str]]) -> None:
    """Append D101 findings for added public classes and recurse into class bodies."""
    for node in nodes:
        if isinstance(node, ast.ClassDef):
            if not node.name.startswith("_") and node.lineno in added and ast.get_docstring(node) is None:
                findings.append((node.lineno, "D101", "missing docstring in public class"))
            _class_findings(node.body, added, findings)


def _python_docstring_findings(name: str, tree: ast.Module, added: set[int]) -> list[Finding]:
    """Return module, class, and function docstring findings for added lines."""
    findings: list[Finding] = []
    if 1 in added and ast.get_docstring(tree) is None:
        findings.append((name, 1, "D100", "missing docstring in public module"))
    class_findings: list[tuple[int, str, str]] = []
    _class_findings(tree.body, added, class_findings)
    findings.extend((name, line, rule, message) for line, rule, message in class_findings)
    findings.extend(_function_findings(name, tree, added))
    return findings


def _python_identifier_candidates(tree: ast.AST) -> list[tuple[int, str, str]]:
    """Return (line, kind, identifier) candidates from a Python AST."""
    candidates: list[tuple[int, str, str]] = []
    for node in ast.walk(tree):
        if isinstance(node, ast.FunctionDef | ast.AsyncFunctionDef):
            candidates.append((node.lineno, "function", node.name))
        elif isinstance(node, ast.arg):
            candidates.append((node.lineno, "parameter", node.arg))
        elif isinstance(node, ast.Name) and isinstance(node.ctx, ast.Store):
            candidates.append((node.lineno, "variable", node.id))
        elif isinstance(node, ast.ExceptHandler) and node.name:
            candidates.append((node.lineno, "variable", node.name))
    return candidates


def _check_python(name: str, text: str, added: set[int], denied: set[str], allowed: set[str]) -> list[Finding]:
    """Check docstrings, parameter docs and abbreviations for added Python lines."""
    try:
        tree = ast.parse(text, filename=name)
    except SyntaxError:
        return []
    findings = _python_docstring_findings(name, tree, added)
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
    """Return numbered shell lines outside heredoc bodies and whole-line comments."""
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
    """Return the function name defined on a shell line, if any."""
    match = _SHELL_FUNCTION.match(line)
    if match is None:
        return None
    return match.group(1) or match.group(2)


def _shell_variable_names(line: str) -> list[str]:
    """Return variable names assigned or declared on a shell line."""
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


def _shell_function_end(code: list[tuple[int, str]], index: int) -> int:
    """Return the closing line number of the shell function starting at a code-line index."""
    line_number, line = code[index]
    if "{" in line and line.split("#", 1)[0].rstrip().endswith("}"):
        return line_number
    indent = len(line) - len(line.lstrip())
    for later_number, later in code[index + 1 :]:
        stripped = later.strip()
        if (stripped == "}" or stripped.startswith("} #")) and len(later) - len(later.lstrip()) == indent:
            return later_number
    return line_number


def _has_arguments_header(lines: list[str], line_number: int) -> bool:
    """Return True when the contiguous comment block above a line contains Arguments:."""
    index = line_number - 2
    while index >= 0:
        stripped = lines[index].strip()
        if not stripped.startswith("#") or stripped.startswith("#!"):
            break
        if "Arguments:" in lines[index]:
            return True
        index -= 1
    return False


def _shell_arguments_finding(
    name: str, lines: list[str], code: list[tuple[int, str]], index: int, added: set[int]
) -> Finding | None:
    """Return a finding when a changed shell function reads positional parameters without Arguments:."""
    line_number, line = code[index]
    function_name = _shell_function_name(line)
    if function_name is None or not any(fnmatch.fnmatchcase(name, pattern) for pattern in SHELL_ARGUMENTS_PATHS):
        return None
    end = _shell_function_end(code, index)
    if added.isdisjoint(range(line_number, end + 1)):
        return None
    body = [text for number, text in code[index:] if number <= end]
    if not any(SHELL_POSITIONAL.search(text) for text in body):
        return None
    if _has_arguments_header(lines, line_number):
        return None
    message = f"function '{function_name}' reads positional parameters but its header comment lacks 'Arguments:'"
    return (name, line_number, "missing-arguments-comment", message)


def _shell_comment_finding(name: str, lines: list[str], number: int, function_name: str) -> Finding | None:
    """Return a missing-function-comment finding when the line above a function has no comment."""
    previous = lines[number - 2].lstrip() if number >= 2 else ""
    if previous.startswith("#") and not previous.startswith("#!"):
        return None
    message = f"function '{function_name}' lacks a comment line directly above its definition"
    return (name, number, "missing-function-comment", message)


def _shell_identifier_findings(
    name: str, number: int, identifiers: list[str], denied: set[str], allowed: set[str]
) -> list[Finding]:
    """Return abbreviation findings for identifiers on one added shell line."""
    findings: list[Finding] = []
    seen: set[str] = set()
    for identifier in identifiers:
        if identifier in seen:
            continue
        seen.add(identifier)
        token = _abbreviation_token(identifier, denied, allowed)
        if token is not None:
            findings.append((name, number, "abbreviation", f"abbreviation '{token}' in identifier '{identifier}'"))
    return findings


def _scan_shell(name: str, lines: list[str], added: set[int], denied: set[str], allowed: set[str]) -> list[Finding]:
    """Check shell comments, Arguments headers and abbreviations for added lines."""
    findings: list[Finding] = []
    code = _shell_code_lines(lines)
    for index, (number, line) in enumerate(code):
        function_name = _shell_function_name(line)
        if function_name and number in added:
            comment_finding = _shell_comment_finding(name, lines, number, function_name)
            if comment_finding is not None:
                findings.append(comment_finding)
        if number in added:
            arguments_finding = _shell_arguments_finding(name, lines, code, index, added)
            if arguments_finding is not None:
                findings.append(arguments_finding)
            identifiers = _shell_variable_names(line)
            if function_name:
                identifiers.insert(0, function_name)
            findings.extend(_shell_identifier_findings(name, number, identifiers, denied, allowed))
    return findings


def _is_readability_shell(name: str) -> bool:
    """Return True for shell paths whose readability comments and abbreviations are checked."""
    return any(fnmatch.fnmatchcase(name, pattern) for pattern in READABILITY_SHELL_PATHS)


def targets(groups: dict[str, list[str]]) -> list[str]:
    """Files readability inspects: every Python file and shell files under bin/, lib/ and test/.

    Args:
        groups: Changed paths grouped by file type.

    Returns:
        Sorted relative paths to inspect.
    """
    names = list(groups["python"])
    names.extend(name for name in groups["shell"] if _is_readability_shell(name))
    return sorted(set(names))


def run(
    root: str,
    names: list[str],
    added: dict[str, set[int]],
    abbreviations_path: str | None,
    kind_of: Callable[[str, str], str | None],
) -> ToolResult:
    """Check docstrings, shell function comments, parameter docs and abbreviations on added lines.

    Args:
        root: Repository root path.
        names: Relative paths to inspect.
        added: Map from relative path to added line numbers.
        abbreviations_path: Path to the abbreviation denylist, or None.
        kind_of: Callable returning the file kind for a root and relative path.

    Returns:
        ToolResult with findings in path:line rule message format.
    """
    start = time.time()
    denied, allowed = _load_abbreviations(abbreviations_path)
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
        kind = kind_of(root, name)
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

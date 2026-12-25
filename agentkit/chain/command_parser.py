"""Shell command and acceptance-script requirement extraction."""
from __future__ import annotations

import os
import re
import shlex
import shutil

from agentkit.shared import deps


_SHELL_BUILTINS = {
    "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until",
    "case", "esac", "function", "time", "!", "{", "}", "export", "unset", "local",
    "readonly", "declare", "typeset", "set", "shopt", "cd", "pwd", "echo", "printf",
    "test", "[", "[[", "true", "false", "return", "exit", "shift", "read", "trap",
    "wait", "eval", "exec", "source", ".", ":", "command", "type", "hash", "umask",
    "kill", "jobs", "fg", "bg", "ulimit", "times", "break", "continue", "getopts",
    "let", "builtin", "enable", "help", "logout", "mapfile", "readarray", "select",
    "coproc",
}


def _extract_acceptance_scripts(brief_text: str) -> tuple[list[str], set[str]]:
    scripts: list[str] = []
    direct_exec: set[str] = set()
    header_script = deps.brief.header_segment(brief_text, "Acceptance script")
    if header_script:
        cleaned = deps.brief.unwrap_backticks(header_script)
        if cleaned and cleaned not in scripts:
            scripts.append(cleaned)
    acc = deps.brief.section_text(brief_text, "Acceptance")
    if not acc:
        return scripts, direct_exec
    for line in acc.splitlines():
        # Interpreter invocations: bash|sh|python3|python|node <script>
        for m in re.finditer(r"\b(?:bash|sh|python3?|node)\s+([^\s`'\"|;&()]+)", line):
            token = m.group(1).strip(".,;:")
            if not token or token.startswith("-") or any(ch in token for ch in "$*?<>[]{}"):
                continue
            if token not in scripts:
                scripts.append(token)
        # Explicit ./path script invocations
        for m in re.finditer(r"(?<![A-Za-z0-9_./-])(\./[^\s`'\"|;&()]+)", line):
            token = m.group(1).strip(".,;:")
            if any(ch in token for ch in "$*?<>[]{}"):
                continue
            if token not in scripts:
                scripts.append(token)
            direct_exec.add(token)
        # Backticked .sh paths or test/scripts paths
        for m in re.finditer(r"`([^`\n]+)`", line):
            token = m.group(1).strip()
            if not token or " " in token or any(ch in token for ch in "$*?<>[]{}"):
                continue
            if token.endswith(".sh") or re.match(r"^(?:test|tests|scripts)/[A-Za-z0-9._/-]+\.(?:sh|py|js|mjs|ts)$", token):
                if token not in scripts:
                    scripts.append(token)
    return scripts, direct_exec


def _append_unique(items: list[str], value: str) -> None:
    if value and value not in items:
        items.append(value)


_SHELL_PREFIX_KEYWORDS = {
    "if", "elif", "then", "else", "do", "while", "until", "!", "time", "exec", "nohup", "{", "(",
}


_SHELL_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(?:\[[^\]]*\])?\+?=.*$")


_SHELL_REDIR_RE = re.compile(r"^(?:[0-9]+)?(?:>>?|<<-?|<>|>&|<&|&>>?)")


def _strip_shell_comment(line: str) -> str:
    in_sq = False
    in_dq = False
    escaped = False
    for idx, ch in enumerate(line):
        if escaped:
            escaped = False
            continue
        if ch == "\\" and not in_sq:
            escaped = True
            continue
        if ch == "'" and not in_dq:
            in_sq = not in_sq
            continue
        if ch == '"' and not in_sq:
            in_dq = not in_dq
            continue
        if ch == "#" and not in_sq and not in_dq and (idx == 0 or line[idx - 1].isspace()):
            return line[:idx]
    return line


def _logical_shell_lines(block: str) -> list[str]:
    """Return non-heredoc logical shell lines with backslash continuations joined."""
    logical: list[str] = []
    heredoc_end: str | None = None
    heredoc_strip_tabs = False
    buf = ""
    in_sq = False
    in_dq = False

    def _update_quotes(text: str, sq: bool, dq: bool) -> tuple[bool, bool]:
        escaped = False
        for ch in text:
            if escaped:
                escaped = False
                continue
            if ch == "\\" and not sq:
                escaped = True
                continue
            if ch == "'" and not dq:
                sq = not sq
            elif ch == '"' and not sq:
                dq = not dq
        return sq, dq

    for raw_line in block.splitlines():
        if heredoc_end is not None:
            cmp_line = raw_line.lstrip("\t") if heredoc_strip_tabs else raw_line
            if cmp_line.rstrip("\r\n") == heredoc_end:
                heredoc_end = None
                heredoc_strip_tabs = False
            continue

        if in_sq or in_dq:
            in_sq, in_dq = _update_quotes(raw_line, in_sq, in_dq)
            buf += "\n" + raw_line
            if not in_sq and not in_dq and not raw_line.rstrip().endswith("\\"):
                logical.append(buf)
                buf = ""
            continue

        stripped = raw_line.strip()
        if not buf and (not stripped or stripped.startswith("#")):
            continue

        # Detect heredoc opener on the active line (outside quotes)
        no_comment = _strip_shell_comment(raw_line)
        hd = re.search(r"<<(-?)\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?", no_comment)
        if hd:
            heredoc_strip_tabs = bool(hd.group(1))
            heredoc_end = hd.group(2)

        if raw_line.rstrip().endswith("\\") and not raw_line.rstrip().endswith("\\\\"):
            buf += raw_line.rstrip()[:-1] + " "
            continue

        full = buf + raw_line
        buf = ""
        in_sq, in_dq = _update_quotes(no_comment, False, False)
        if not in_sq and not in_dq:
            logical.append(full)
        else:
            buf = full

    if buf.strip():
        logical.append(buf)
    return logical


def _extract_command_substitutions(text: str) -> list[str]:
    """Extract inner bodies of $(...) (excluding arithmetic $((...)))."""
    bodies: list[str] = []
    n = len(text)
    i = 0
    in_sq = False
    escaped = False
    while i < n:
        ch = text[i]
        if escaped:
            escaped = False
            i += 1
            continue
        if ch == "\\" and not in_sq:
            escaped = True
            i += 1
            continue
        if ch == "'":
            in_sq = not in_sq
            i += 1
            continue
        if not in_sq and ch == "$" and i + 1 < n and text[i + 1] == "(":
            if i + 2 < n and text[i + 2] == "(":
                i += 3
                continue
            depth = 1
            start = i + 2
            j = start
            sub_sq = False
            sub_dq = False
            sub_esc = False
            while j < n and depth > 0:
                c = text[j]
                if sub_esc:
                    sub_esc = False
                elif c == "\\" and not sub_sq:
                    sub_esc = True
                elif c == "'" and not sub_dq:
                    sub_sq = not sub_sq
                elif c == '"' and not sub_sq:
                    sub_dq = not sub_dq
                elif not sub_sq and not sub_dq:
                    if c == "(":
                        depth += 1
                    elif c == ")":
                        depth -= 1
                j += 1
            if depth == 0:
                bodies.append(text[start : j - 1])
                i = j
                continue
        i += 1
    return bodies


def _split_shell_segments_with_ops(line: str) -> list[tuple[str, str]]:
    """Split a shell line on unquoted &&, ||, ;, | returning (preceding_operator, segment)."""
    segments: list[tuple[str, str]] = []
    buf: list[str] = []
    pending_op = ""
    in_sq = False
    in_dq = False
    escaped = False
    paren_depth = 0
    i = 0
    n = len(line)

    while i < n:
        ch = line[i]
        if escaped:
            buf.append(ch)
            escaped = False
            i += 1
            continue
        if ch == "\\" and not in_sq:
            buf.append(ch)
            escaped = True
            i += 1
            continue
        if ch == "'" and not in_dq:
            in_sq = not in_sq
            buf.append(ch)
            i += 1
            continue
        if ch == '"' and not in_sq:
            in_dq = not in_dq
            buf.append(ch)
            i += 1
            continue
        if not in_sq and not in_dq:
            if ch == "#" and (i == 0 or line[i - 1].isspace()):
                break
            if ch == "$" and i + 1 < n and line[i + 1] == "(":
                paren_depth += 1
                buf.append("$(")
                i += 2
                continue
            if ch == "(" and paren_depth > 0:
                paren_depth += 1
            elif ch == ")" and paren_depth > 0:
                paren_depth -= 1
            if paren_depth == 0:
                if line[i : i + 2] in ("&&", "||", ";;"):
                    op = line[i : i + 2]
                    if op == ";;":
                        op = ";"
                    text = "".join(buf)
                    if text.strip():
                        segments.append((pending_op, text))
                    buf = []
                    pending_op = op
                    i += 2
                    continue
                if ch in (";", "|"):
                    text = "".join(buf)
                    if text.strip():
                        segments.append((pending_op, text))
                    buf = []
                    pending_op = ch
                    i += 1
                    continue
        buf.append(ch)
        i += 1
    text = "".join(buf)
    if text.strip():
        segments.append((pending_op, text))
    return segments


def _split_shell_segments(line: str) -> list[str]:
    """Split a shell line on unquoted &&, ||, ;, | (respecting quotes and parens)."""
    return [seg for _, seg in _split_shell_segments_with_ops(line)]


class _ShellCommandExtractor:
    def __init__(self) -> None:
        self.commands: list[str] = []
        self.stub_paths: list[str] = []
        self.defined_funcs: set[str] = set()
        self.created_cmds: set[str] = set()
        self.created_paths: set[str] = set()

    def record_created(self, target: str) -> None:
        cleaned = target.strip().strip("'\"")
        if not cleaned:
            return
        if not any(ch in cleaned for ch in "$*?<>[]{}()`"):
            self.created_paths.add(cleaned)
            self.created_paths.add(cleaned.lstrip("./"))
        if "/" in cleaned:
            base = cleaned.rsplit("/", 1)[-1]
            if base and not any(ch in base for ch in "$*?<>[]{}()`") and re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]*", base):
                self.created_cmds.add(base)

    def discover(self, logical_lines: list[str]) -> None:
        for line in logical_lines:
            clean_line = _strip_shell_comment(line)
            for m_fn in re.finditer(r"(?:^|[;\s])(?:function\s+)?([A-Za-z_][A-Za-z0-9_-]*)\s*\(\s*\)", clean_line):
                self.defined_funcs.add(m_fn.group(1))
            for m_fn2 in re.finditer(r"(?:^|[;\s])function\s+([A-Za-z_][A-Za-z0-9_-]*)\b", clean_line):
                self.defined_funcs.add(m_fn2.group(1))
            for m_redir in re.finditer(r"(?<![0-9&])>>?\s*([^\s|;&()]+)", clean_line):
                self.record_created(m_redir.group(1))
            for m_alias in re.finditer(r"\balias\s+([A-Za-z_][A-Za-z0-9._-]*)=", clean_line):
                self.defined_funcs.add(m_alias.group(1))

    def clean_segment(self, seg: str, in_case: bool) -> str:
        seg = seg.strip()
        if not seg or seg.startswith("#"):
            return ""
        for sub in _extract_command_substitutions(seg):
            sub_cmds, sub_stubs = _extract_shell_commands(sub)
            for c in sub_cmds:
                _append_unique(self.commands, c)
            for s in sub_stubs:
                _append_unique(self.stub_paths, s)
        # Strip leading function header `name() {`
        m_fhead = re.match(r"^(?:function\s+)?[A-Za-z_][A-Za-z0-9_-]*\s*\(\s*\)\s*\{?\s*(.*)$", seg)
        if m_fhead:
            seg = m_fhead.group(1).strip()
            if not seg:
                return ""
        elif re.match(r"^function\s+[A-Za-z_][A-Za-z0-9_-]*\s*\{?\s*", seg):
            seg = re.sub(r"^function\s+[A-Za-z_][A-Za-z0-9_-]*\s*\{?\s*", "", seg).strip()
            if not seg:
                return ""
        # Inside case blocks, strip `pattern)` prefix.
        if in_case:
            m_pat = re.match(r"^[^\"'()\s][^()]*\)\s*(.*)$", seg)
            if m_pat:
                seg = m_pat.group(1).strip()
                if not seg:
                    return ""
        # Strip leading `(` or `{` attached to first token
        while seg and seg[0] in "({":
            seg = seg[1:].strip()
        while seg and seg[-1] in ")}":
            seg = seg[:-1].strip()
        return seg

    def leading_index(self, tokens: list[str]) -> int:
        idx = 0
        while idx < len(tokens):
            tok = tokens[idx]
            if tok in _SHELL_PREFIX_KEYWORDS:
                idx += 1
                continue
            if _SHELL_ASSIGN_RE.match(tok):
                idx += 1
                continue
            if _SHELL_REDIR_RE.match(tok):
                # Skip redirection operator and its target if separate token
                if re.fullmatch(r"(?:[0-9]+)?(?:>>?|<<-?|<>|>&|<&|&>>?)", tok):
                    if idx + 1 < len(tokens):
                        self.record_created(tokens[idx + 1])
                    idx += 2
                else:
                    idx += 1
                continue
            break
        return idx

    def resolve_special(self, tokens: list[str], idx: int) -> tuple[str, int] | None:
        cmd = tokens[idx]
        if cmd == "env":
            idx += 1
            while idx < len(tokens) and (tokens[idx].startswith("-") or "=" in tokens[idx]):
                idx += 1
            if idx >= len(tokens):
                return None
            return tokens[idx], idx
        if cmd == "command":
            idx += 1
            if idx < len(tokens) and tokens[idx].startswith("-"):
                return None
            if idx >= len(tokens):
                return None
            return tokens[idx], idx
        if cmd == "timeout":
            _append_unique(self.commands, "timeout")
            idx += 1
            while idx < len(tokens) and tokens[idx].startswith("-"):
                if tokens[idx] in ("-k", "-s", "--kill-after", "--signal"):
                    idx += 2
                else:
                    idx += 1
            # Skip duration token
            if idx < len(tokens):
                idx += 1
            if idx >= len(tokens):
                return None
            return tokens[idx], idx
        return cmd, idx

    def handle_command(self, cmd: str, tokens: list[str], idx: int) -> bool:
        # Record files created by cp/ln/touch
        if cmd in ("cp", "ln", "touch") and len(tokens) > idx + 1:
            self.record_created(tokens[-1])
        # Record sourced local files as stub paths if they contain no variables
        if cmd in ("source", ".") and idx + 1 < len(tokens):
            src_arg = tokens[idx + 1]
            if "/" in src_arg and not any(ch in src_arg for ch in "$*?<>[]{}()`"):
                _append_unique(self.stub_paths, src_arg)
            return True
        # Record local script paths passed to interpreters (e.g. bash test/helper.sh)
        if cmd in ("bash", "sh", "zsh", "python", "python3", "node"):
            arg_idx = idx + 1
            skip_next = False
            while arg_idx < len(tokens):
                tok = tokens[arg_idx]
                if skip_next:
                    skip_next = False
                    arg_idx += 1
                    continue
                if tok in ("-c", "-e", "-m", "-o"):
                    skip_next = True
                    arg_idx += 1
                    continue
                if tok == "-" or tok == "--":
                    break
                if tok.startswith("-"):
                    arg_idx += 1
                    continue
                if "/" in tok and not any(ch in tok for ch in "$*?<>[]{}()`"):
                    _append_unique(self.stub_paths, tok)
                break
        return False

    def classify(self, cmd: str) -> None:
        if not cmd or cmd in _SHELL_BUILTINS or cmd.startswith("-") or cmd.endswith(")"):
            return
        if cmd in ("((", "[[", "]]", "))", "}", "{", "(", ")"):
            return
        if any(ch in cmd for ch in "$*?<>[]{}()`"):
            return
        if "/" in cmd:
            _append_unique(self.stub_paths, cmd)
        elif re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]*", cmd):
            _append_unique(self.commands, cmd)

    def process_segment(self, seg: str, in_case: bool) -> None:
        seg = self.clean_segment(seg, in_case)
        if not seg:
            return
        try:
            tokens = shlex.split(seg, comments=True)
        except ValueError:
            tokens = seg.split()
        idx = self.leading_index(tokens)
        if idx >= len(tokens):
            return
        resolved = self.resolve_special(tokens, idx)
        if resolved is None:
            return
        cmd, idx = resolved
        if self.handle_command(cmd, tokens, idx):
            return
        self.classify(cmd)

    def segment_tokens(self, seg: str, in_case: bool) -> list[str]:
        s = seg.strip()
        while s and s[0] in "({":
            s = s[1:].lstrip()
        if in_case:
            m_pat = re.match(r"^[^\"'()\s][^()]*\)\s*(.*)$", s)
            if m_pat:
                s = m_pat.group(1).strip()
        if not s:
            return []
        try:
            return shlex.split(s, comments=True)
        except ValueError:
            return s.split()

    def update_cond(self, tokens: list[str], cond_stack: list[str]) -> None:
        idx = 0
        while idx < len(tokens):
            word = tokens[idx]
            while word and word[0] in "({":
                word = word[1:]
            if word in ("then", "else", "do", "!", "time", "in"):
                idx += 1
                continue
            if word == "if":
                cond_stack.append("if")
                break
            if word == "elif":
                break
            if word == "case":
                cond_stack.append("case")
                break
            if word in ("while", "until", "for", "select"):
                cond_stack.append("loop")
                break
            if word == "fi":
                _pop_cond(cond_stack, "if")
                break
            if word == "esac":
                _pop_cond(cond_stack, "case")
                break
            if word == "done":
                _pop_cond(cond_stack, "loop")
                break
            break

    def extract(self, block: str) -> tuple[list[str], list[str]]:
        logical_lines = _logical_shell_lines(block)
        self.discover(logical_lines)
        cond_stack: list[str] = []
        for line in logical_lines:
            clean_line = _strip_shell_comment(line)
            for op, seg in _split_shell_segments_with_ops(clean_line):
                s = seg.strip()
                if not s:
                    continue
                in_case = "case" in cond_stack
                tokens = self.segment_tokens(s, in_case)
                self.update_cond(tokens, cond_stack)
                if cond_stack or op in ("&&", "||"):
                    continue
                self.process_segment(s, in_case)
        filtered_cmds = [c for c in self.commands if c not in self.defined_funcs and c not in self.created_cmds]
        filtered_stubs = [
            s for s in self.stub_paths
            if s not in self.created_paths and s.lstrip("./") not in self.created_paths
        ]
        return filtered_cmds, filtered_stubs


def _pop_cond(cond_stack: list[str], kind: str) -> None:
    for i in range(len(cond_stack) - 1, -1, -1):
        if cond_stack[i] == kind:
            del cond_stack[i]
            return


def _extract_shell_commands(block: str) -> tuple[list[str], list[str]]:
    """Extract required external command names and relative/absolute stub paths from a shell block."""
    return _ShellCommandExtractor().extract(block)


def _extract_acceptance_commands_and_stubs(brief_text: str) -> tuple[list[str], list[str]]:
    """Extract required commands (PATH) and harness stub files from brief headers and Acceptance."""
    commands: list[str] = []
    stub_paths: list[str] = []

    for key in ("Stubs", "Acceptance stubs", "Requires"):
        val = deps.brief.header_segment(brief_text, key)
        if not val:
            continue
        for raw_item in re.split(r"[,;]", val):
            item = deps.brief.unwrap_backticks(raw_item).strip()
            if not item or " " in item or any(ch in item for ch in "$*?<>[]{}"):
                continue
            if "/" in item:
                _append_unique(stub_paths, item)
            elif re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]*", item):
                _append_unique(commands, item)

    acc = deps.brief.section_text(brief_text, "Acceptance")
    if not acc:
        return commands, stub_paths

    # 1. Fenced shell blocks inside ## Acceptance
    in_fence = False
    fence_lang = ""
    fence_lines: list[str] = []
    prose_lines: list[str] = []
    for line in acc.splitlines():
        m_open = re.match(r"^[ \t]*```([A-Za-z0-9_-]*)\s*$", line)
        if not in_fence and m_open:
            in_fence = True
            fence_lang = m_open.group(1).lower()
            fence_lines = []
            continue
        if in_fence and re.match(r"^[ \t]*```\s*$", line):
            in_fence = False
            if fence_lang in ("", "sh", "bash", "zsh", "shell"):
                c_list, s_list = _extract_shell_commands("\n".join(fence_lines))
                for c in c_list:
                    _append_unique(commands, c)
                for s in s_list:
                    _append_unique(stub_paths, s)
            fence_lines = []
            continue
        if in_fence:
            fence_lines.append(line)
        else:
            prose_lines.append(line)

    # 2. Prose lines inside ## Acceptance
    for line in prose_lines:
        # Interpreter invocations: bash|sh|python3|python|node|... <arg>
        for m in re.finditer(
            r"\b(bash|sh|python3?|node|ruby|perl|go|npm|pnpm|cargo|pytest|make)\s+([^\s`'\"|;&()]+)",
            line,
        ):
            _append_unique(commands, m.group(1))
        # Explicit stub references: stub `X`, `X` stub
        for m in re.finditer(r"(?:\bstubs?\s+`([^`\n]+)`|`([^`\n]+)`\s+stubs?\b)", line, re.I):
            token = (m.group(1) or m.group(2) or "").strip()
            if not token or " " in token or any(ch in token for ch in "$*?<>[]{}"):
                continue
            if "/" in token:
                _append_unique(stub_paths, token)
            elif re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]*", token):
                _append_unique(commands, token)
        # Explicit "stub(s): a, b" declarations
        m_decl = re.search(r"\bstubs?\s*:\s*([^\n]+)", line, re.I)
        if m_decl:
            for raw_item in re.split(r"[,;]", m_decl.group(1)):
                item = deps.brief.unwrap_backticks(raw_item).strip().rstrip(".")
                if not item or " " in item or any(ch in item for ch in "$*?<>[]{}"):
                    continue
                if "/" in item:
                    _append_unique(stub_paths, item)
                elif re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]*", item):
                    _append_unique(commands, item)
        # Backticked commands / stubs
        for m in re.finditer(r"`([^`\n]+)`", line):
            snippet = m.group(1).strip()
            if not snippet or any(ch in snippet for ch in "$*?<>[]{}"):
                continue
            if re.fullmatch(r"agent-[a-z0-9-]+", snippet):
                _append_unique(commands, snippet)
                continue
            if re.fullmatch(r"(?:\./|stubs/|tests?/stubs/)[A-Za-z0-9._/-]+", snippet):
                _append_unique(stub_paths, snippet)
                continue
            if " " in snippet:
                before = line[:m.start()].rstrip().lower()
                preceded_by_verb = bool(
                    re.search(r"\b(?:run|execute|invoke|call|check|verify|using|with)$", before)
                )
                try:
                    tokens = shlex.split(snippet)
                except ValueError:
                    tokens = snippet.split()
                idx = 0
                while idx < len(tokens) and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=.*", tokens[idx]):
                    idx += 1
                if idx < len(tokens):
                    cmd = tokens[idx]
                    rest = tokens[idx + 1:]
                    has_flag_or_path = any(
                        tok.startswith("-") or "/" in tok or tok.endswith((".sh", ".py", ".js", ".ts"))
                        for tok in rest
                    )
                    if cmd not in _SHELL_BUILTINS and not cmd.startswith("-"):
                        if "/" in cmd:
                            _append_unique(stub_paths, cmd)
                        elif re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]*", cmd) and (
                            cmd.startswith("agent-") or has_flag_or_path or preceded_by_verb
                        ):
                            _append_unique(commands, cmd)
    return commands, stub_paths


def _extract_script_requirements(script_path: str) -> tuple[list[str], list[str], str]:
    """Inspect an acceptance script for its shebang interpreter, commands, and stub requirements.

    Returns (commands, stub_paths, interpreter_error).
    """
    commands: list[str] = []
    stub_paths: list[str] = []
    try:
        with open(script_path, encoding="utf-8", errors="replace") as handle:
            content = handle.read(1024 * 1024)
    except OSError:
        return commands, stub_paths, ""

    lines = content.splitlines()
    shebang_interp = ""
    if lines and lines[0].startswith("#!"):
        shebang = lines[0][2:].strip()
        try:
            parts = shlex.split(shebang)
        except ValueError:
            parts = shebang.split()
        if parts:
            if os.path.basename(parts[0]) == "env":
                interp_idx = 1
                while interp_idx < len(parts) and parts[interp_idx].startswith("-"):
                    interp_idx += 1
                if interp_idx < len(parts):
                    interp = parts[interp_idx]
                    shebang_interp = os.path.basename(interp)
                    if shutil.which(interp) is None:
                        return commands, stub_paths, f"harness: missing interpreter {interp} for {script_path}"
            else:
                interp = parts[0]
                shebang_interp = os.path.basename(interp)
                if not (os.path.isfile(interp) and os.access(interp, os.X_OK)):
                    return commands, stub_paths, f"harness: missing interpreter {interp} for {script_path}"

    ext = os.path.splitext(script_path)[1].lower()
    is_shell = shebang_interp in ("sh", "bash", "zsh", "dash", "ksh") or (not shebang_interp and ext == ".sh")
    is_python = shebang_interp.startswith("python") or (not shebang_interp and ext == ".py")

    created_stubs: set[str] = set()
    for line in lines:
        m = re.match(r"^\s*#\s*(?:requires|stubs)\s*:\s*(.+)$", line, re.I)
        if m:
            for raw_item in re.split(r"[,;\s]+", m.group(1).strip()):
                item = deps.brief.unwrap_backticks(raw_item).strip()
                if not item or any(ch in item for ch in "$*?<>[]{}"):
                    continue
                if "/" in item:
                    _append_unique(stub_paths, item)
                elif re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]*", item):
                    _append_unique(commands, item)

    if is_shell:
        logical_lines = _logical_shell_lines(content)
        for line in logical_lines:
            clean_line = _strip_shell_comment(line)
            for m_redir in re.finditer(r"(?<![0-9&])>>?\s*['\"]?((?:\./)?(?:tests?/)?stubs/[A-Za-z0-9._/-]+)['\"]?", clean_line):
                created_stubs.add(m_redir.group(1))
                created_stubs.add(m_redir.group(1).lstrip("./"))
            for m_stub in re.finditer(r"(?<![A-Za-z0-9_./-])((?:\./)?(?:tests?/)?stubs/[A-Za-z0-9._/-]+)", clean_line):
                token = m_stub.group(1).strip(".,;:'\"")
                if not any(ch in token for ch in "$*?<>[]{}"):
                    _append_unique(stub_paths, token)
        sh_cmds, sh_stubs = _extract_shell_commands(content)
        for c in sh_cmds:
            _append_unique(commands, c)
        for s in sh_stubs:
            _append_unique(stub_paths, s)
    else:
        for line in lines:
            stripped = line.lstrip()
            if stripped.startswith("#") or stripped.startswith("//"):
                continue
            for m_stub in re.finditer(r"(?<![A-Za-z0-9_./-])((?:\./)?(?:tests?/)?stubs/[A-Za-z0-9._/-]+)", line):
                token = m_stub.group(1).strip(".,;:'\"")
                if not any(ch in token for ch in "$*?<>[]{}"):
                    _append_unique(stub_paths, token)
        if is_python:
            for m_sub in re.finditer(
                r"subprocess\.(?:run|Popen|check_call|check_output|call)\(\s*\[\s*['\"]([^'\"]+)['\"]",
                content,
            ):
                tok = m_sub.group(1).strip()
                if not tok or any(ch in tok for ch in "$*?<>[]{}"):
                    continue
                if "/" in tok:
                    _append_unique(stub_paths, tok)
                elif re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]*", tok):
                    _append_unique(commands, tok)

    stub_paths = [
        s for s in stub_paths
        if s not in created_stubs and s.lstrip("./") not in created_stubs
    ]
    return commands, stub_paths, ""


__all__ = ["_SHELL_BUILTINS", "_extract_acceptance_scripts", "_append_unique", "_SHELL_PREFIX_KEYWORDS", "_SHELL_ASSIGN_RE", "_SHELL_REDIR_RE", "_strip_shell_comment", "_logical_shell_lines", "_extract_command_substitutions", "_split_shell_segments_with_ops", "_split_shell_segments", "_ShellCommandExtractor", "_pop_cond", "_extract_shell_commands", "_extract_acceptance_commands_and_stubs", "_extract_script_requirements"]

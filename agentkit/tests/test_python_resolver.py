"""Interpreter resolver, python3 command-word ratchet, and Python 3.9 worker checks."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BASELINE = Path(__file__).resolve().parent / "python3_baseline.json"
RESOLVER = ROOT / "lib" / "python.sh"

_ASSIGNMENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
_COMMAND_PREFIXES = {
    "!",
    "builtin",
    "command",
    "do",
    "elif",
    "else",
    "env",
    "exec",
    "if",
    "nohup",
    "setsid",
    "then",
    "time",
    "until",
    "while",
}
_REDIRECT_CHARS = "<>&"


_MULTI_OPS = ("<<<", "<<-", "&&", "||", "|&", ">>", ">&", "<&", "<<")


class _Tokenizer:
    def __init__(self) -> None:
        self.tokens: list[tuple[str, str]] = []
        self.word: list[str] = []
        self.quote = ""

    def _flush(self) -> None:
        if self.word:
            self.tokens.append(("word", "".join(self.word)))
            self.word = []

    def _operator(self, line: str, index: int) -> int:
        self._flush()
        for op in _MULTI_OPS:
            if line.startswith(op, index):
                self.tokens.append(("sep", op))
                return index + len(op)
        self.tokens.append(("sep", line[index]))
        return index + 1

    def _quoted(self, line: str, index: int) -> int:
        char = line[index]
        if char == "\\" and self.quote == '"' and index + 1 < len(line):
            self.word.append(line[index + 1])
            return index + 2
        if char == self.quote:
            self.quote = ""
            return index + 1
        self.word.append(char)
        return index + 1

    def feed_line(self, line: str) -> list[tuple[str, str]]:
        start = len(self.tokens)
        index = 0
        while index < len(line):
            if self.quote:
                index = self._quoted(line, index)
                continue
            char = line[index]
            if char in "'\"":
                self.quote = char
                index += 1
            elif char == "\\" and index + 1 < len(line):
                self.word.append(line[index + 1])
                index += 2
            elif char == "#" and not self.word and (index == 0 or line[index - 1] in " \t;&|(){}<>"):
                break
            elif char in " \t":
                self._flush()
                index += 1
            elif char in ";&|(){}<>`":
                index = self._operator(line, index)
            else:
                self.word.append(char)
                index += 1
        if not self.quote:
            self._flush()
            self.tokens.append(("sep", "\n"))
        return self.tokens[start:]


def _heredoc_starts(tokens: list[tuple[str, str]]) -> list[tuple[str, bool]]:
    starts: list[tuple[str, bool]] = []
    for index, (kind, token) in enumerate(tokens[:-1]):
        next_kind, delimiter = tokens[index + 1]
        if kind == "sep" and token in ("<<", "<<-") and next_kind == "word" and delimiter:
            starts.append((delimiter, token == "<<-"))
    return starts


def _shell_tokens(text: str) -> list[tuple[str, str]]:
    tokenizer = _Tokenizer()
    pending: list[tuple[str, bool]] = []
    for line in text.splitlines():
        if pending:
            delimiter, strip_tabs = pending[0]
            candidate = line.lstrip("\t") if strip_tabs else line
            if candidate == delimiter:
                pending.pop(0)
            continue
        pending.extend(_heredoc_starts(tokenizer.feed_line(line)))
    return tokenizer.tokens


def _is_command_prefix(token: str) -> bool:
    return bool(_ASSIGNMENT.match(token)) or token in _COMMAND_PREFIXES or token.startswith("-")


def count_python3_command_words_text(text: str) -> int:
    """Count unquoted `python3` command words; comments and heredoc bodies are ignored."""
    count = 0
    command_pos = True
    skip_target = False
    for kind, token in _shell_tokens(text):
        if kind == "sep":
            if token in ("<", ">", ">>", "<<", "<<-", "<<<", ">&", "<&"):
                skip_target = True
            else:
                command_pos, skip_target = True, False
            continue
        if skip_target:
            skip_target = False
            continue
        if not command_pos:
            continue
        if _is_command_prefix(token):
            continue
        if token == "python3":
            count += 1
        command_pos = False
    return count


def _shell_files(root: Path) -> list[Path]:
    files: list[Path] = []
    for directory in (root / "bin", root / "hooks"):
        if not directory.is_dir():
            continue
        for path in sorted(directory.rglob("*")):
            if path.is_file() and path.name != "install_hooks.py":
                files.append(path)
    files.extend(sorted((root / "lib").glob("*.sh")))
    return [path for path in files if path != root / "lib" / "python.sh"]


def count_python3_command_words(root: Path = ROOT) -> int:
    # Rule: scan bin/, lib/*.sh (minus the resolver) and hooks/ as bash; comments, quoted text and
    # heredoc bodies do not count, and python3 counts only as an unquoted command word after a shell
    # separator, command substitution or a prefix such as exec/env/assignment.
    return sum(count_python3_command_words_text(path.read_text(encoding="utf-8")) for path in _shell_files(root))


class CommandWordGuard(unittest.TestCase):
    def test_command_word_count_never_rises(self) -> None:
        baseline = json.loads(BASELINE.read_text(encoding="utf-8"))["python3_command_words"]
        current = count_python3_command_words()
        self.assertLessEqual(current, baseline, "pb: update the python3 baseline after lowering call sites")

    def test_rule_counts_only_commands(self) -> None:
        sample = (
            "#!/usr/bin/env bash\n"
            "# python3 in a comment\n"
            "python3 one.py\n"
            'echo "python3 inside a quoted argument"\n'
            "exec python3 two.py\n"
            "X=$(python3 -c 'pass')\n"
            "python3 - <<'PY'\n"
            'print("python3 in a heredoc")\n'
            "PY\n"
        )
        self.assertEqual(count_python3_command_words_text(sample), 4)


class Resolver(unittest.TestCase):
    def _run(self, root: Path, extra: dict[str, str] | None = None, cwd: Path | None = None) -> str:
        env = {key: value for key, value in os.environ.items() if key != "AGENT_KIT_PYTHON"}
        env.update(extra or {})
        result = subprocess.run(
            ["bash", "-c", '. "$1/lib/python.sh"; printf "%s" "$AGENT_KIT_PYTHON"', "_", str(root)],
            cwd=str(cwd or Path(tempfile.gettempdir())),
            env=env,
            capture_output=True,
            text=True,
            check=True,
        )
        return result.stdout

    def test_override_then_repo_then_release_then_fallback(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            repo = base / "repo"
            (repo / "lib").mkdir(parents=True)
            (repo / ".venv" / "bin").mkdir(parents=True)
            shutil.copy2(RESOLVER, repo / "lib" / "python.sh")
            fake = repo / ".venv" / "bin" / "python"
            fake.write_text("#!/bin/sh\n", encoding="utf-8")
            fake.chmod(0o755)
            unrelated = base / "project"
            (unrelated / ".venv" / "bin").mkdir(parents=True)
            decoy = unrelated / ".venv" / "bin" / "python"
            decoy.write_text("#!/bin/sh\n", encoding="utf-8")
            decoy.chmod(0o755)
            self.assertEqual(self._run(repo, cwd=unrelated), str(fake))
            self.assertEqual(self._run(repo, {"AGENT_KIT_PYTHON": "/chosen/python"}), "/chosen/python")
            release = base / "release"
            (release / "lib").mkdir(parents=True)
            (release / "venv" / "bin").mkdir(parents=True)
            shutil.copy2(RESOLVER, release / "lib" / "python.sh")
            release_python = release / "venv" / "bin" / "python"
            release_python.write_text("#!/bin/sh\n", encoding="utf-8")
            release_python.chmod(0o755)
            self.assertEqual(self._run(release), str(release_python))
            bare = base / "bare"
            (bare / "lib").mkdir(parents=True)
            shutil.copy2(RESOLVER, bare / "lib" / "python.sh")
            self.assertEqual(self._run(bare), "python3")

    def test_wrapper_pins_own_root_source_and_python_over_outer_env(self) -> None:
        from agentkit.cli import registry

        command = registry.find_command("agent-status")
        assert command is not None
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "ak"
            release = root / "releases" / "r1"
            (release / "bin").mkdir(parents=True)
            (release / "venv" / "bin").mkdir(parents=True)
            (release / ".complete").write_text("r1\n", encoding="utf-8")
            os.symlink("releases/r1", root / "current")
            (root / "source").write_text("/inner/source\n", encoding="utf-8")
            script = release / "bin" / "agent-status"
            script.write_text(
                '#!/usr/bin/env bash\nprintf "%s\\n%s\\n%s\\n%s\\n" '
                '"$AGENT_KIT_HOME" "$AGENT_KIT_SOURCE" "$AGENT_KIT_PYTHON" "${PATH%%:*}"\n',
                encoding="utf-8",
            )
            script.chmod(0o755)
            wrapper = Path(tmp) / "bin" / "agent-status"
            wrapper.parent.mkdir(parents=True)
            wrapper.write_text(registry.render_wrapper(command, str(root)), encoding="utf-8")
            wrapper.chmod(0o755)
            env = dict(
                os.environ,
                AGENT_KIT_HOME="/outer/ak",
                AGENT_KIT_SOURCE="/outer/source",
                AGENT_KIT_PYTHON="/outer/python",
            )
            result = subprocess.run([str(wrapper)], capture_output=True, text=True, env=env, check=True)
            self.assertEqual(
                result.stdout.splitlines(),
                [
                    str(root),
                    "/inner/source",
                    str(root / "releases" / "r1" / "venv" / "bin" / "python"),
                    str(root / "releases" / "r1" / "venv" / "bin"),
                ],
            )


class WorkerPython39(unittest.TestCase):
    def test_worker_modules_defer_annotations(self) -> None:
        workers = ROOT / "agentkit" / "adapters" / "workers"
        for path in sorted(workers.glob("*.py")):
            self.assertIn(
                "from __future__ import annotations",
                path.read_text(encoding="utf-8"),
                path.name,
            )

    def test_basedpyright_python39_check(self) -> None:
        tool = ROOT / ".venv" / "bin" / "basedpyright"
        if not tool.is_file():
            found = shutil.which("basedpyright")
            self.assertIsNotNone(found, "basedpyright is required for the Python 3.9 worker check")
            tool = Path(found or "")
        with tempfile.TemporaryDirectory() as tmp:
            temp = Path(tmp)
            baseline = temp / "basedpyright-baseline.json"
            shutil.copyfile(ROOT / "basedpyright-baseline.json", baseline)
            project = ROOT / f".pyright-workers39-{os.getpid()}.json"
            project.write_text(
                json.dumps(
                    {
                        "include": ["agentkit/adapters/workers"],
                        "pythonVersion": "3.9",
                        "typeCheckingMode": "strict",
                        "baselineFile": str(baseline),
                        "reportUnknownMemberType": "none",
                        "reportAttributeAccessIssue": "none",
                    }
                ),
                encoding="utf-8",
            )
            try:
                result = subprocess.run(
                    [str(tool), "-p", str(project)],
                    cwd=str(ROOT),
                    capture_output=True,
                    text=True,
                )
            finally:
                project.unlink(missing_ok=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()

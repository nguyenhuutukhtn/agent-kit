"""Architecture rules (docs/ARCHITECTURE.md) as a ratchet, plus fixture-tree proofs of each check."""

import copy
import os
import subprocess
import tempfile
import unittest
from typing import Any, cast
from unittest import mock

from agentkit.tests import arch_guard as ag


def _write(root, rel, text):
    p = os.path.join(root, rel)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8") as f:
        f.write(text)


def _git(root: str, *args: str) -> None:
    subprocess.run(["git", *args], cwd=root, check=True, capture_output=True, text=True)


def _commit(root: str, msg: str) -> None:
    _git(
        root,
        "-c",
        "user.name=test",
        "-c",
        "user.email=test@example.com",
        "-c",
        "commit.gpgsign=false",
        "commit",
        "-qm",
        msg,
    )


def _base():
    return {"file_lines": {}, "func_lines": {}, "heredocs": {}, "noqa": {}, "lib_files": []}


def _run(root, base):
    return ag.compare(ag.measure(root), base, root)


class TestCurrentTree(unittest.TestCase):
    def test_tree_within_baseline(self):
        fails, hints = ag.compare(ag.measure(), ag.load_baseline())
        for h in hints:
            print(h)
        self.assertEqual(fails, [], "\n" + "\n".join(fails))


class TestRatchet(unittest.TestCase):
    PY = '[tool.ruff.lint.per-file-ignores]\n"a.py" = ["E501"]\n[tool.ruff.format]\nexclude = ["a.py"]\n'
    BL = '{"files": {"./a.py": [{"code": "x"}, {"code": "y"}]}}'

    def _fails(self, py: str, bl: str, allowed: bool = False) -> list[str]:
        return ag.ratchet_failures(ag.ratchet_measure(py, bl), ag.ratchet_measure(self.PY, self.BL), allowed)

    def test_grow_fails(self):
        grown_py = self.PY.replace('["E501"]', '["E501", "C901"]').replace(
            'exclude = ["a.py"]', 'exclude = ["a.py", "b.py"]'
        )
        grown_bl = '{"files": {"./a.py": [{"code": "x"}, {"code": "y"}, {"code": "z"}]}}'
        fails = self._fails(grown_py, grown_bl)
        self.assertEqual(len(fails), 3, fails)

    def test_grow_with_header_passes(self):
        header = "# T\nOwns: `a`\nRatchet: raise allowed — migrating b\n"
        self.assertTrue(ag.ratchet_allowed(header))
        self.assertFalse(ag.ratchet_allowed("# T\nRatchet: raise allowed\n"))
        self.assertEqual(
            self._fails(self.PY.replace('["E501"]', '["E501", "C901"]'), self.BL, ag.ratchet_allowed(header)), []
        )

    def test_body_mention_does_not_lift_ratchet(self):
        body = "# T\nOwns: `a`\n\n## Output\n\n3. Ratchet: raise allowed — in the body only\n"
        self.assertFalse(ag.ratchet_allowed(body))

    def test_shrink_passes(self):
        self.assertEqual(self._fails('[tool.ruff.lint.per-file-ignores]\n"a.py" = []\n', '{"files": {}}'), [])

    def test_current_tree_not_above_base_branch(self):
        self.assertEqual(ag.ratchet_vs_base(), [])

    def _repo(self, base: str = "main") -> str:
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        root = td.name
        _git(root, "init", "-q")
        _write(root, "pyproject.toml", self.PY)
        _write(root, "basedpyright-baseline.json", self.BL)
        _git(root, "add", "-A")
        _commit(root, "base")
        _git(root, "branch", "-M", base)
        return root

    def _grow(self, root: str) -> None:
        _write(root, "pyproject.toml", self.PY.replace('["E501"]', '["E501", "C901"]'))
        _git(root, "add", "-A")
        _commit(root, "grow")

    def test_base_branch_from_config(self):
        root = self._repo("dev")
        _write(root, ".agent-kit.toml", '[repo]\nbase_branch = "dev"\n')
        _git(root, "add", "-A")
        _commit(root, "config")
        _git(root, "checkout", "-q", "-b", "task/T")
        self._grow(root)
        fails = ag.ratchet_vs_base(root)
        self.assertEqual(len(fails), 1, fails)
        self.assertIn("C901", fails[0])

    def test_missing_local_base_falls_back_to_origin(self):
        root = self._repo("dev")
        _write(root, ".agent-kit.toml", '[repo]\nbase_branch = "dev"\n')
        _git(root, "add", "-A")
        _commit(root, "config")
        _git(root, "update-ref", "refs/remotes/origin/dev", "HEAD")
        _git(root, "checkout", "-q", "-b", "task/T")
        _git(root, "branch", "-D", "dev")
        self._grow(root)
        fails = ag.ratchet_vs_base(root)
        self.assertEqual(len(fails), 1, fails)
        self.assertIn("C901", fails[0])

    def test_missing_base_reports_skip_line(self):
        root = self._repo("topic")
        self.assertEqual(ag.ratchet_vs_base(root), ["ratchet skipped: no base ref"])

    def test_detached_head_finds_ratchet_header_from_task_id(self):
        root = self._repo()
        _git(root, "checkout", "-q", "-b", "task/T1")
        _write(root, "docs/tasks/T1.md", "# T1\nOwns: `a`\nRatchet: raise allowed — migrating a\n")
        self._grow(root)
        _git(root, "checkout", "-q", "--detach", "HEAD")
        _git(root, "branch", "-D", "task/T1")
        self.assertEqual(ag.ratchet_vs_base(root, task_id="T1"), [])
        with mock.patch.dict(os.environ, {"GITHUB_HEAD_REF": "task/T1"}):
            self.assertEqual(ag.ratchet_vs_base(root), [])
        empty_env = {"AGENT_TASK_ID": "", "GITHUB_HEAD_REF": "", "GITHUB_REF_NAME": "", "CI_COMMIT_REF_NAME": ""}
        with mock.patch.dict(os.environ, empty_env):
            fails = ag.ratchet_vs_base(root)
        self.assertEqual(len(fails), 1, fails)
        self.assertIn("C901", fails[0])


class TestFixtures(unittest.TestCase):
    def setUp(self):
        self._td = tempfile.TemporaryDirectory()
        self.root = self._td.name
        self.addCleanup(self._td.cleanup)

    def test_clean_tree_passes(self):
        _write(self.root, "lib/a.py", "x = 1\n")
        self.assertEqual(_run(self.root, dict(_base(), lib_files=["lib/a.py"]))[0], [])

    def test_801_line_file_fails_800_passes(self):
        _write(self.root, "agentkit/big.py", "x = 1\n" * 800)
        self.assertEqual(_run(self.root, _base())[0], [])
        _write(self.root, "agentkit/big.py", "x = 1\n" * 801)
        fails, _ = _run(self.root, _base())
        self.assertEqual(len(fails), 1)
        self.assertIn("agentkit/big.py = 801, limit 800, baseline none", fails[0])

    def test_grown_python_function_fails(self):
        body = "def f():\n" + "    pass\n" * 120
        _write(self.root, "agentkit/m.py", body)  # 121 lines
        base = _base()
        base["func_lines"] = {"agentkit/m.py::f": 121}
        self.assertEqual(_run(self.root, base)[0], [])
        _write(self.root, "agentkit/m.py", body + "    pass\n")
        fails, _ = _run(self.root, base)
        self.assertIn("agentkit/m.py::f = 122, limit 120, baseline 121", fails[0])

    def test_grown_bash_function_fails(self):
        _write(self.root, "bin/agent-x", "#!/usr/bin/env bash\nf() {\n" + ":\n" * 120 + "}\n")
        fails, _ = _run(self.root, _base())
        self.assertIn("bin/agent-x::f = 122", fails[0])

    def test_bash_function_with_body_on_opening_line_is_measured(self):
        _write(self.root, "bin/agent-x", "#!/usr/bin/env bash\nf() { cmd\n" + ":\n" * 119 + "}\n")
        fails, _ = _run(self.root, _base())
        self.assertIn("bin/agent-x::f = 121", fails[0])

    def test_new_heredoc_fails(self):
        _write(
            self.root,
            "bin/agent-x",
            "#!/bin/bash\n\"$AGENT_KIT_PYTHON\" - <<'PY'\nprint(1)\nPY\ncat <<EOF\nhi\nEOF\n",
        )
        base = _base()
        base["heredocs"] = {"bin/agent-x": 1}
        self.assertEqual(_run(self.root, base)[0], [])
        _write(
            self.root,
            "bin/agent-x",
            "#!/bin/bash\n\"$AGENT_KIT_PYTHON\" - <<'PY'\nprint(1)\nPY\npython3 - <<-EOF\nEOF\ncat <<EOF\nhi\nEOF\n",
        )
        fails, _ = _run(self.root, base)
        self.assertIn("bin/agent-x = 2, limit 0, baseline 1", fails[0])

    def test_new_heredoc_absent_from_baseline_fails(self):
        _write(
            self.root,
            "bin/agent-x",
            "#!/bin/bash\n\"$AGENT_KIT_PYTHON\" - <<'PY'\nprint(1)\nPY\ncat <<EOF\nhi\nEOF\n",
        )
        fails, _ = _run(self.root, _base())
        self.assertEqual(len(fails), 1)
        self.assertIn("heredocs: bin/agent-x = 1, limit 0, baseline none (new offender)", fails[0])

    def test_multiline_python_c_counts_as_heredoc(self):
        program = "#!/bin/bash\npython3 -c '\na = 1\nb = 2\nc = 3\nd = 4\n'\n"
        _write(self.root, "bin/agent-x", program)
        fails = cast("tuple[list[str], list[str]]", _run(self.root, cast("dict[str, Any]", _base())))[0]
        self.assertEqual(len(fails), 1)
        self.assertIn("heredocs: bin/agent-x = 1, limit 0, baseline none", fails[0])
        _write(self.root, "bin/agent-x", "#!/bin/bash\npython3 -c '\na = 1\nb = 2\nc = 3\n'\n")
        self.assertEqual(cast("tuple[list[str], list[str]]", _run(self.root, cast("dict[str, Any]", _base())))[0], [])

    def test_proc_path_banned_in_agentkit_and_lib_py(self):
        proc_path = "/" + "proc/"
        _write(self.root, "agentkit/m.py", f'path = "{proc_path}1/stat"\n')
        fails = cast("tuple[list[str], list[str]]", _run(self.root, cast("dict[str, Any]", _base())))[0]
        self.assertEqual(len(fails), 1)
        self.assertIn("proc: agentkit/m.py = 1", fails[0])
        os.unlink(os.path.join(self.root, "agentkit/m.py"))
        _write(self.root, "lib/m.py", f'path = "{proc_path}1/stat"\n')
        base = cast("dict[str, Any]", _base())
        base["lib_files"] = ["lib/m.py"]
        fails = cast("tuple[list[str], list[str]]", _run(self.root, base))[0]
        self.assertEqual(len(fails), 1)
        self.assertIn("proc: lib/m.py = 1", fails[0])

    def test_bash_case_conversion_banned(self):
        _write(self.root, "bin/agent-x", "#!/bin/bash\nvalue=${name,,}\n")
        _write(self.root, "hooks/hook.sh", "#!/bin/bash\nvalue=${name^^}\n")
        fails = cast("tuple[list[str], list[str]]", _run(self.root, cast("dict[str, Any]", _base())))[0]
        self.assertEqual(len(fails), 2, fails)
        self.assertIn("bash_case: bin/agent-x = 1, limit 0, baseline none", fails[0])
        self.assertIn("bash_case: hooks/hook.sh = 1, limit 0, baseline none", fails[1])

    def test_new_lib_file_fails(self):
        _write(self.root, "lib/old.py", "")
        _write(self.root, "lib/new.py", "")
        fails, _ = _run(self.root, dict(_base(), lib_files=["lib/old.py"]))
        self.assertEqual(len(fails), 1)
        self.assertIn("lib/new.py", fails[0])

    def test_agentkit_cycle_fails(self):
        _write(self.root, "agentkit/__init__.py", "")
        _write(self.root, "agentkit/a.py", "from agentkit import b\n")
        _write(self.root, "agentkit/b.py", "import agentkit.a\n")
        fails, _ = _run(self.root, _base())
        self.assertTrue(any("import cycle" in f for f in fails), fails)

    def test_missing_packages_pass(self):
        _write(self.root, "agentkit/__init__.py", "")
        self.assertEqual(_run(self.root, _base())[0], [])

    def test_new_noqa_fails_and_shrink_lowers(self):
        _write(self.root, "agentkit/m.py", "x = 1  # noqa: E501\n")
        fails, _ = _run(self.root, _base())
        self.assertTrue(any("noqa: agentkit/m.py = 1" in f for f in fails), fails)

    def test_shrink_passes_with_hint_and_rewrite_lowers(self):
        _write(self.root, "agentkit/big.py", "x = 1\n" * 810)
        base = _base()
        base["file_lines"] = {"agentkit/big.py": 900}
        path = os.path.join(self.root, "baseline.json")
        ag_json = __import__("json")
        with open(path, "w") as f:
            ag_json.dump(base, f)
        fails, hints = _run(self.root, base)
        self.assertEqual(fails, [])
        self.assertIn("shrank 900 -> 810", hints[0])
        new, errs = ag.rewrite(self.root, path)
        self.assertEqual((errs, new["file_lines"]), ([], {"agentkit/big.py": 810}))

    def test_rewrite_refuses_to_raise(self):
        _write(self.root, "agentkit/big.py", "x = 1\n" * 950)
        base = _base()
        base["file_lines"] = {"agentkit/big.py": 900}
        path = os.path.join(self.root, "baseline.json")
        with open(path, "w") as f:
            __import__("json").dump(copy.deepcopy(base), f)
        new, errs = ag.rewrite(self.root, path)
        self.assertIsNone(new)
        self.assertTrue(errs)

    def test_init_refuses_existing_baseline(self):
        _write(self.root, "agentkit/big.py", "x = 1\n" * 950)
        base = _base()
        base["file_lines"] = {"agentkit/big.py": 900}
        path = os.path.join(self.root, "baseline.json")
        text = __import__("json").dumps(copy.deepcopy(base))
        with open(path, "w") as f:
            f.write(text)
        new, errs = ag.rewrite(self.root, path, init=True)
        self.assertIsNone(new)
        self.assertTrue(errs)
        with open(path) as f:
            self.assertEqual(f.read(), text)


if __name__ == "__main__":
    unittest.main()

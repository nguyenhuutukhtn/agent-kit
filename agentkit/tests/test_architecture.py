"""Architecture rules (docs/ARCHITECTURE.md) as a ratchet, plus fixture-tree proofs of each check."""
import copy
import os
import tempfile
import unittest

from agentkit.tests import arch_guard as ag


def _write(root, rel, text):
    p = os.path.join(root, rel)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8") as f:
        f.write(text)


def _base():
    return {"file_lines": {}, "func_lines": {}, "heredocs": {}, "lib_files": []}


def _run(root, base):
    return ag.compare(ag.measure(root), base, root)


class TestCurrentTree(unittest.TestCase):
    def test_tree_within_baseline(self):
        fails, hints = ag.compare(ag.measure(), ag.load_baseline())
        for h in hints:
            print(h)
        self.assertEqual(fails, [], "\n" + "\n".join(fails))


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
        _write(self.root, "bin/agent-x", "#!/bin/bash\npython3 - <<'PY'\nprint(1)\nPY\n")
        base = _base()
        base["heredocs"] = {"bin/agent-x": 1}
        self.assertEqual(_run(self.root, base)[0], [])
        _write(self.root, "bin/agent-x", "#!/bin/bash\npython3 - <<'PY'\nprint(1)\nPY\npython3 <<EOF\nEOF\n")
        fails, _ = _run(self.root, base)
        self.assertIn("bin/agent-x = 2, limit 0, baseline 1", fails[0])

    def test_new_heredoc_absent_from_baseline_fails(self):
        _write(self.root, "bin/agent-x", "#!/bin/bash\npython3 - <<'PY'\nprint(1)\nPY\n")
        fails, _ = _run(self.root, _base())
        self.assertEqual(len(fails), 1)
        self.assertIn("heredocs: bin/agent-x = 1, limit 0, baseline none (new offender)", fails[0])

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

    def test_layer_rule_fails(self):
        for p in ("agentkit/__init__.py", "agentkit/chain/__init__.py", "agentkit/adapters/__init__.py"):
            _write(self.root, p, "")
        _write(self.root, "agentkit/chain/x.py", "from agentkit.adapters import y\n")
        _write(self.root, "agentkit/adapters/y.py", "")
        fails, _ = _run(self.root, _base())
        self.assertTrue(any("layer rule" in f and "chain" in f for f in fails), fails)

    def test_feature_cannot_import_another_feature(self):
        for p in ("agentkit/__init__.py", "agentkit/chain/__init__.py", "agentkit/task/__init__.py"):
            _write(self.root, p, "")
        _write(self.root, "agentkit/chain/x.py", "from agentkit.task import y\n")
        _write(self.root, "agentkit/task/y.py", "")
        fails, _ = _run(self.root, _base())
        self.assertTrue(
            any("agentkit.chain.x (chain) must not import agentkit.task" in f for f in fails), fails
        )

    def test_production_importing_tests_fails_before_allowed_lookup(self):
        _write(self.root, "agentkit/__init__.py", "")
        _write(self.root, "agentkit/foo.py", "import agentkit.tests.x\n")
        _write(self.root, "agentkit/tests/__init__.py", "")
        _write(self.root, "agentkit/tests/x.py", "")
        fails, _ = _run(self.root, _base())
        self.assertTrue(
            any("agentkit.foo must not import tests (agentkit.tests.x)" in f for f in fails), fails
        )

    def test_missing_packages_pass(self):
        _write(self.root, "agentkit/__init__.py", "")
        self.assertEqual(_run(self.root, _base())[0], [])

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

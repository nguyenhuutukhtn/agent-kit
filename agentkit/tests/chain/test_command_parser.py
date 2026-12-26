"""Unit tests for agentkit.chain.command_parser."""
from __future__ import annotations

import os
import tempfile
import unittest

from agentkit.chain import command_parser as cp
from agentkit.shared import deps
from agentkit.tests._fakes import BRIEF, FakeConfig, FakeModels, FakeSafefile


class CommandParserTest(unittest.TestCase):
    def setUp(self):
        deps.configure(brief=BRIEF, config=FakeConfig(), models=FakeModels(data={}), safefile=FakeSafefile())

    def test_shell_helpers(self):
        self.assertEqual(cp._strip_shell_comment("echo '# not' # comment"), "echo '# not' ")
        self.assertEqual(cp._split_shell_segments("a && b || c; d | e"), ["a ", " b ", " c", " d ", " e"])
        logical = cp._logical_shell_lines("echo a \\\n b\ncat <<'EOF'\ninside\nEOF\nafter\n")
        self.assertEqual(logical, ["echo a   b", "cat <<'EOF'", "after"])

    def test_extract_shell_commands_basic(self):
        block = r'''
# comment
foo --bar
FOO=1 env BAR=2 baz qux
command helper
timeout -k 1 5 tool arg
my_fn() { echo hi; }
my_fn
alias aka="bar"
aka
cat > test/stubs/made <<'EOF'
ignored
EOF
cp src /tmp/created
bash test/helper.sh
source ./lib/local.sh
if true; then conditional_tool; fi
while false; do loop_tool; done
case "$x" in a) case_tool ;;
esac
echo $(inside_sub)
'''
        cmds, stubs = cp._extract_shell_commands(block)
        for expected in ("foo", "baz", "helper", "timeout", "tool", "cat", "cp", "bash", "inside_sub"):
            self.assertIn(expected, cmds)
        for unexpected in ("my_fn", "aka", "conditional_tool", "loop_tool", "case_tool", "echo", "env", "command"):
            self.assertNotIn(unexpected, cmds)
        self.assertIn("test/helper.sh", stubs)
        self.assertIn("./lib/local.sh", stubs)
        self.assertNotIn("test/stubs/made", stubs)

    def test_extract_shell_commands_created_and_stub_paths(self):
        cmds, stubs = cp._extract_shell_commands(
            "touch build/tool\nbuild/tool --run\n./scripts/run.sh --flag\n"
        )
        self.assertNotIn("build/tool", cmds)
        self.assertIn("./scripts/run.sh", stubs)
        self.assertNotIn("./scripts/run.sh", cmds)

    def test_extract_acceptance_scripts_and_commands(self):
        brief = """# T
Stubs: `mystub`, `stubs/miss.sh`
## Acceptance
```sh
mytool --flag
bash test/accept.sh
```
Run `agent-task check` and `stubs/other.sh`.
- `./direct.sh`
"""
        scripts, direct = cp._extract_acceptance_scripts(brief)
        self.assertIn("./direct.sh", scripts)
        self.assertIn("/direct.sh", direct)
        cmds, stubs = cp._extract_acceptance_commands_and_stubs(brief)
        for expected in ("mystub", "mytool", "bash", "agent-task"):
            self.assertIn(expected, cmds)
        for expected in ("stubs/miss.sh", "test/accept.sh", "stubs/other.sh"):
            self.assertIn(expected, stubs)
        header_script = "# T\nAcceptance script: `test/hdr.sh`\n## Acceptance\n- run it\n"
        scripts, _ = cp._extract_acceptance_scripts(header_script)
        self.assertEqual(scripts, ["test/hdr.sh"])

    def test_extract_acceptance_commands_non_shell_fence(self):
        brief = "# T\n## Acceptance\n```python\nprint('x')\n```\n"
        cmds, stubs = cp._extract_acceptance_commands_and_stubs(brief)
        self.assertEqual((cmds, stubs), ([], []))

    def test_extract_script_requirements(self):
        with tempfile.TemporaryDirectory() as td:
            shell = os.path.join(td, "accept.sh")
            with open(shell, "w", encoding="utf-8") as handle:
                handle.write("#!/usr/bin/env bash\n# requires: mycmd, stubs/req.sh\nreal_tool --flag\ncat > stubs/made.sh <<'EOF'\nEOF\nstubs/used.sh\n")
            cmds, stubs, err = cp._extract_script_requirements(shell)
            self.assertEqual(err, "")
            self.assertIn("mycmd", cmds)
            self.assertIn("real_tool", cmds)
            self.assertIn("stubs/req.sh", stubs)
            self.assertIn("stubs/used.sh", stubs)
            self.assertNotIn("stubs/made.sh", stubs)

            py = os.path.join(td, "accept.py")
            with open(py, "w", encoding="utf-8") as handle:
                handle.write("#!/usr/bin/env python3\nimport subprocess\nsubprocess.run(['pytool', 'x'])\n# requires: stubs/py.sh\n")
            cmds, stubs, err = cp._extract_script_requirements(py)
            self.assertEqual(err, "")
            self.assertIn("pytool", cmds)
            self.assertIn("stubs/py.sh", stubs)

            bad = os.path.join(td, "bad.sh")
            with open(bad, "w", encoding="utf-8") as handle:
                handle.write("#!/no/such/interpreter\necho x\n")
            _, _, err = cp._extract_script_requirements(bad)
            self.assertIn("missing interpreter", err)
            self.assertEqual(cp._extract_script_requirements(os.path.join(td, "missing.sh")), ([], [], ""))


if __name__ == "__main__":
    unittest.main()

"""Unit tests for agentkit.chain.impact (fixture repo, no model)."""

from __future__ import annotations

import io
import os
import subprocess
import tempfile
import unittest
from contextlib import redirect_stdout
from typing import Any, cast

from agentkit.chain import impact, stage_plan
from agentkit.cli import pipeline as cli
from agentkit.shared import deps
from agentkit.tests._fakes import BRIEF, FakeConfig, FakeModels

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))


def _git(root: str, *args: str) -> None:
    subprocess.run(
        ["git", "-C", root, "-c", "user.name=test", "-c", "user.email=test@example.com", *args],
        check=True,
        capture_output=True,
        text=True,
    )


def _write(root: str, rel: str, text: str) -> None:
    path = os.path.join(root, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)


def _app_source(helper_body: str = "return a + 1", old: bool = True, extra: str = "") -> str:
    lines = ["def helper(a):", f"    {helper_body}", ""]
    if old:
        lines.extend(["def old_func(x):", "    return x", ""])
    lines.extend(["def existing_parse_header(data):", "    return data"])
    return "\n".join(lines) + "\n" + extra


def _shell_source(echo: str = "hi") -> str:
    return f"#!/usr/bin/env bash\ndo_work() {{\n  echo {echo}\n}}\nrun_work() {{\n  do_work\n}}\n"


def _render_review(root: str, impact_text: str) -> str:
    rendered, _path = stage_plan.render_prompt(
        "review",
        root,
        {
            "id": "T1",
            "brief": "b",
            "base": "main",
            "worktree": root,
            "review_source": "diff",
            "review_target": "5",
            "impact": impact_text,
        },
    )
    return rendered


class ImpactTest(unittest.TestCase):
    """Deterministic impact list on a temporary git fixture."""

    def _repo(self) -> str:
        """Create a base repository with Python, shell and markdown files."""
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        root = td.name
        _git(root, "init", "-q")
        _git(root, "branch", "-M", "main")
        _write(root, "src/app.py", _app_source())
        _write(
            root,
            "src/use.py",
            "from src.app import helper, old_func\n\ndef run():\n    return helper(1) + old_func(2)\n",
        )
        _write(root, "lib/agent.sh", _shell_source())
        _write(root, "README.md", "base readme\n")
        _git(root, "add", "-A")
        _git(root, "commit", "-qm", "base")
        return root

    def test_changed_python_and_shell_functions_list_callers(self):
        """Changed Python and shell definitions list their call sites."""
        root = self._repo()
        _write(root, "src/app.py", _app_source("return a + 2"))
        _write(root, "lib/agent.sh", _shell_source("bye"))
        result = impact.compute_impact(root, root, "main")
        changed = {entry["name"]: entry for entry in result["changed"]}
        self.assertEqual(set(changed), {"helper", "do_work"})
        helper_callers = [(c["path"], c["line"]) for c in changed["helper"]["callers"]]
        self.assertEqual(helper_callers, [("src/use.py", 4)])
        shell_callers = [(c["path"], c["line"]) for c in changed["do_work"]["callers"]]
        self.assertEqual(shell_callers, [("lib/agent.sh", 6)])

    def test_removed_function_lists_callers(self):
        """A removed definition still lists its callers."""
        root = self._repo()
        _write(root, "src/app.py", _app_source(old=False))
        result = impact.compute_impact(root, root, "main")
        removed = [entry for entry in result["changed"] if entry["name"] == "old_func"]
        self.assertEqual(len(removed), 1)
        self.assertEqual(removed[0]["kind"], "removed")
        callers = [(c["path"], c["line"]) for c in removed[0]["callers"]]
        self.assertEqual(callers, [("src/use.py", 4)])

    def test_definition_line_excluded_from_callers(self):
        """The definition line is not reported as a call site."""
        root = self._repo()
        _write(root, "src/app.py", _app_source("return helper(a - 1)"))
        result = impact.compute_impact(root, root, "main")
        helper = next(entry for entry in result["changed"] if entry["name"] == "helper")
        callers = [(c["path"], c["line"]) for c in helper["callers"]]
        self.assertNotIn(("src/app.py", 1), callers)
        self.assertIn(("src/app.py", 2), callers)
        self.assertIn(("src/use.py", 4), callers)

    def test_added_function_similar_to_existing_and_unrelated_not_listed(self):
        """Added functions match similar existing ones only when related."""
        root = self._repo()
        _write(
            root,
            "src/app.py",
            _app_source(
                extra=(
                    "\ndef parse_header_info(data):\n    return data.strip()\n\n"
                    "def zzz_unrelated_xyz():\n    return 1\n"
                )
            ),
        )
        result = impact.compute_impact(root, root, "main")
        added = {entry["name"]: entry for entry in result["added"]}
        self.assertEqual(set(added), {"parse_header_info", "zzz_unrelated_xyz"})
        similar = added["parse_header_info"]["similar"]
        self.assertTrue(any(item["name"] == "existing_parse_header" for item in similar))
        self.assertTrue(all(item["reason"] for item in similar))
        self.assertEqual(added["zzz_unrelated_xyz"]["similar"], [])
        markdown = impact.render_markdown(result)
        self.assertIn("parse_header_info", markdown)
        self.assertIn("similar name: header, parse", markdown)

    def test_cap_and_more_line(self):
        """The total entry cap keeps 200 entries and prints the more line."""
        root = self._repo()
        many = "".join(f"def many_func_{number}(a):\n    return a\n\n" for number in range(205))
        _write(root, "src/many.py", many)
        result = impact.compute_impact(root, root, "main")
        self.assertEqual(len(result["added"]), 200)
        self.assertEqual(result["more"], 5)
        markdown = impact.render_markdown(result)
        self.assertIn("... +5 more", markdown)

    def test_prompt_caps_callers_per_definition_and_total_size(self):
        """Many callers per definition and many definitions keep the prompt block bounded."""
        callers = [{"path": f"src/use_{number}.py", "line": number} for number in range(50)]
        entry = {"path": "src/app.py", "line": 1, "name": "show", "kind": "function", "callers": callers}
        result = {
            "changed": [dict(entry, line=number) for number in range(400)],
            "added": [],
            "unsupported": [],
            "more": 0,
        }
        prompt_text = impact.render_prompt(result)
        self.assertIn("(+40 more)", prompt_text)
        self.assertNotIn("src/use_10.py", prompt_text)
        self.assertLess(len(prompt_text), impact.PROMPT_BUDGET + 1000)
        self.assertRegex(prompt_text, r"\.\.\. \+\d+ more \(full list in build/logs/<ID>\.impact\.md\)")
        self.assertIn("Check each listed call site", prompt_text)

    def test_unsupported_language_line(self):
        """Changed unsupported-language files are listed once."""
        root = self._repo()
        _write(root, "src/lib.rs", "pub fn example() {}\n")
        _write(root, "README.md", "changed readme\n")
        result = impact.compute_impact(root, root, "main")
        self.assertIn("src/lib.rs", result["unsupported"])
        markdown = impact.render_markdown(result)
        self.assertIn("unsupported: src/lib.rs", markdown)

    def test_error_path_gives_impact_unavailable(self):
        """An unresolvable base renders Impact: unavailable."""
        root = self._repo()
        markdown, prompt = impact.impact_for_review(root, root, "no-such-base")
        self.assertTrue(markdown.startswith("Impact: unavailable ("))
        self.assertTrue(prompt.startswith("Impact: unavailable ("))
        prompt_path = os.path.join(root, "prompt.txt")
        out = io.StringIO()
        with redirect_stdout(out):
            code = cli.main(["impact", root, "no-such-base", root, "", prompt_path])
        self.assertEqual(code, 0)
        self.assertEqual(out.getvalue(), markdown)
        with open(prompt_path, encoding="utf-8") as handle:
            self.assertTrue(handle.read().startswith("Impact: unavailable ("))

    def test_rendered_review_prompt_contains_list_or_none(self):
        """Rendered review prompts show the list or Impact: none."""
        root = self._repo()
        cast(Any, deps).configure(
            brief=BRIEF,
            config=FakeConfig(shipped=os.path.join(REPO, "share", "prompts", "review")),
            models=FakeModels(data={}),
            safefile=None,
        )
        _write(root, "src/app.py", _app_source("return a + 2"))
        result = impact.compute_impact(root, root, "main")
        prompt_text = impact.render_prompt(result)
        self.assertIn("helper", prompt_text)
        self.assertIn("src/use.py:4", prompt_text)
        self.assertIn("BLOCK with the caller's path:line", prompt_text)
        rendered = _render_review(root, prompt_text)
        self.assertIn("src/use.py:4", rendered)
        self.assertIn("Check each listed call site", rendered)

        _git(root, "checkout", "--", "src/app.py")
        clean_markdown, clean_prompt = impact.impact_for_review(root, root, "main")
        self.assertEqual(clean_markdown.splitlines()[0], "## a. Changed definitions and callers")
        self.assertEqual(clean_prompt, "Impact: none")
        rendered_none = _render_review(root, clean_prompt)
        self.assertIn("Impact: none", rendered_none)

    def test_override_without_placeholder_has_no_section(self):
        """A repository override without the placeholder still renders."""
        root = self._repo()
        _write(root, "docs/prompts/review", "Brief={{brief}}\n")
        cast(Any, deps).configure(brief=BRIEF, config=FakeConfig(), models=FakeModels(data={}), safefile=None)
        rendered = _render_review(root, "Impact: none")
        self.assertEqual(rendered, "Brief=b\n")

    def test_workspace_entries_carry_repo_prefix(self):
        """Workspace entries carry their repo prefix."""
        root = self._repo()
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        other = td.name
        _git(other, "init", "-q")
        _git(other, "branch", "-M", "main")
        _write(other, "src/other.py", "def other_fn():\n    return 1\n")
        _git(other, "add", "-A")
        _git(other, "commit", "-qm", "base")
        _write(root, "src/app.py", _app_source("return a + 2"))
        _write(other, "src/other.py", "def other_fn():\n    return 2\n")
        result = impact.compute_impact(
            root,
            root,
            "main",
            [
                {"repo": "app", "worktree": root},
                {"repo": "lib", "worktree": other},
            ],
        )
        changed = {entry["path"]: entry for entry in result["changed"]}
        self.assertIn("app/src/app.py", changed)
        self.assertIn("lib/src/other.py", changed)
        callers = changed["app/src/app.py"]["callers"]
        self.assertEqual(callers[0]["path"], "app/src/use.py")


if __name__ == "__main__":
    unittest.main()

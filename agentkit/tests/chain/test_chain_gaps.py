"""Fake-worker integration tests for chain tester edits, open-question waits and reruns."""

from __future__ import annotations

import json
import subprocess
import unittest

from agentkit.tests.chain.chain_fixture import SOURCE, ChainFixture


class ChainGapsTest(unittest.TestCase):
    """Fake-worker checks for tester-added files and open-question waits."""

    def setUp(self):
        self.fx = ChainFixture()
        self.addCleanup(self.fx.cleanup)

    def logs(self, name: str) -> str:
        path = self.fx.repo / "build" / "logs" / name
        return path.read_text(encoding="utf-8", errors="replace") if path.exists() else ""

    def no_review_brief(self, body: str) -> None:
        self.fx.write_brief("# task\nSize: S\nLane: quick\n\n## Verify\n\n- " + body + "\n")

    def test_tester_new_test_files_verdict_and_chain_md_line(self):
        script = self.fx.root / "tester.sh"
        script.write_text(
            "#!/usr/bin/env bash\n"
            "mkdir -p agentkit/tests build\n"
            "printf 'test\\n' > agentkit/tests/t_added.py\n"
            "printf 'artifact\\n' > build/t_artifact.txt\n",
            encoding="utf-8",
        )
        script.chmod(0o755)
        self.fx.write_brief("# task\nSize: M\n\n## Verify\n\n- true\n")
        result = self.fx.run(
            self.fx.command(extra=["--reviewer", "deepseek", "--tester", "codex:gpt-6-luna"]),
            extra_env={"TESTER_SCRIPT": str(script)},
        )
        self.assertEqual(result.returncode, 0, result.stderr + self.logs("task.chain.md"))
        chain_md = self.logs("task.chain.md")
        self.assertIn("Tester added: agentkit/tests/t_added.py", chain_md)
        self.assertNotIn("build/t_artifact.txt", chain_md.split("Tester added:", 1)[1].splitlines()[0])

    def entry(self) -> dict[str, object]:
        path = self.fx.runs / "chains" / "task.entry"
        return json.loads(path.read_text(encoding="utf-8"))

    def test_rerun_keeps_recorded_brief_path_across_edits(self):
        self.no_review_brief("true")
        brief = self.fx.repo / "brief.md"
        first = self.fx.run(self.fx.command(extra=["--no-review"]))
        self.assertEqual(first.returncode, 0, first.stderr + self.logs("task.chain.md"))
        recorded = str(brief)
        self.assertEqual(self.entry()["brief"], recorded)
        brief.write_text(brief.read_text(encoding="utf-8") + "\n<!-- edit one -->\n", encoding="utf-8")
        second = self.fx.run([str(SOURCE / "bin" / "agent-chain"), "--rerun", "task", "--from", "code"])
        self.assertEqual(second.returncode, 0, second.stderr + self.logs("task.chain.md"))
        self.assertEqual(self.entry()["brief"], recorded)
        brief.write_text(brief.read_text(encoding="utf-8") + "\n<!-- edit two -->\n", encoding="utf-8")
        third = self.fx.run([str(SOURCE / "bin" / "agent-chain"), "--rerun", "task", "--from", "verify"])
        self.assertEqual(third.returncode, 0, third.stderr + self.logs("task.chain.md"))
        self.assertEqual(self.logs("task.chain.md").count("brief: re-snapshot (changed since launch)"), 2)

    def test_unchanged_brief_outside_briefs_dir_is_not_resnapshotted(self):
        self.no_review_brief("true")
        first = self.fx.run(self.fx.command(extra=["--no-review"]))
        self.assertEqual(first.returncode, 0, first.stderr + self.logs("task.chain.md"))
        brief = (self.fx.repo / "brief.md").read_text(encoding="utf-8")
        self.assertEqual(self.logs("task.brief.md"), brief)
        second = self.fx.run([str(SOURCE / "bin" / "agent-chain"), "--rerun", "task", "--from", "code"])
        self.assertEqual(second.returncode, 0, second.stderr + self.logs("task.chain.md"))
        self.assertNotIn("re-snapshot", self.logs("task.chain.md"))

    def test_tester_added_paths_survive_a_later_round_without_new_files(self):
        script = (
            '. "$1/lib/chain-loop.sh"; PRIVATE=/x LIB=/x MULTI=False TESTER_ADDED=\n'
            "fake() { printf '%s' \"$NEXT\"; }; AGENT_KIT_PYTHON=fake\n"
            "for NEXT in test/a.sh '' test/b.sh; do refresh_tester_added; done\n"
            "printf '%s' \"$TESTER_ADDED\"\n"
        )
        done = subprocess.run(["bash", "-c", script, "bash", str(SOURCE)], capture_output=True, text=True, check=True)
        self.assertEqual(done.stdout, "test/a.sh, test/b.sh")

    def test_rerun_missing_recorded_brief_plans_from_snapshot(self):
        self.fx.write_brief("# task\nSize: M\n\n## Verify\n\n- true\n")
        first = self.fx.run(self.fx.command(extra=["--reviewer", "deepseek", "--tester", "codex:gpt-6-luna"]))
        self.assertEqual(first.returncode, 0, first.stderr + self.logs("task.chain.md"))
        brief = self.fx.repo / "brief.md"
        snapshot = self.fx.repo / "build" / "logs" / "task.brief.md"
        snapshot.write_text(brief.read_text(encoding="utf-8"), encoding="utf-8")
        brief.unlink()
        result = self.fx.run(
            [
                str(SOURCE / "bin" / "agent-chain"),
                "--rerun",
                "task",
                "--from",
                "verify",
                "--tester",
                "agy:agy-sonnet-55",
            ]
        )
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn("tester agy cannot run a headless shell; pick another --tester", result.stderr)

    def test_rerun_from_verify_reuses_persisted_passed_lines(self):
        work = self.fx.root / "verify-work"
        work.mkdir()
        ran = work / "ran"
        fail = work / "fail"
        fail.write_text("", encoding="utf-8")
        self.fx.write_brief(
            "# task\nSize: S\nLane: quick\nRisk: low\n\n## Verify\n\n```sh\n"
            f'echo ran >> "{ran}"\n'
            f'test ! -e "{fail}"\n'
            "```\n"
        )
        first = self.fx.run(self.fx.command(extra=["--no-review"]))
        self.assertEqual(first.returncode, 6, first.stderr + self.logs("task.chain.md"))
        self.assertEqual(ran.read_text(encoding="utf-8").splitlines(), ["ran"])
        fail.unlink()
        second = self.fx.run([str(SOURCE / "bin" / "agent-chain"), "--rerun", "task", "--from", "verify"])
        self.assertEqual(second.returncode, 0, second.stderr + self.logs("task.chain.md"))
        self.assertEqual(ran.read_text(encoding="utf-8").splitlines(), ["ran"])
        self.assertIn("Verify reused: tree unchanged", self.logs("task.chain.md"))
        self.assertIn("Verify PASS: test ! -e", self.logs("task.chain.md"))

    def test_question_wait_resumes_once_with_answer_and_cap_expires(self):
        answer_dir = self.fx.root / "answer"
        answer_dir.mkdir()
        script = answer_dir / "coder.sh"
        script.write_text(
            "#!/usr/bin/env bash\n"
            "id=$1; shift\n"
            f'printf "%s\\n" "$*" >> "{answer_dir}/runs"\n'
            'if [[ " $* " == *" --resume "* ]]; then printf "%s\\n" "$*" > "$ANSWER_RESUME"; exit 0; fi\n'
            'mkdir -p build/logs; printf "Which db?\\n" > "build/logs/$id.ask"; exit 0\n',
            encoding="utf-8",
        )
        script.chmod(0o755)
        self.no_review_brief("true")
        args = self.fx.command(extra=["--no-review"])
        env = {"CODER_SCRIPT": str(script), "ANSWER_RESUME": str(answer_dir / "resume")}
        proc = self.fx.popen(args, env)
        try:
            pipe = self.fx.runs / "chains" / "task.pipeline.json"

            def held() -> bool:
                try:
                    data = json.loads(pipe.read_text(encoding="utf-8"))
                except (OSError, ValueError):
                    return False
                return any(s.get("name") == "code" and s.get("status") == "held" for s in data.get("stages", []))

            self.assertTrue(self.fx.wait_for(held, 30), "chain did not hold on the coder question")
            ask = self.fx.repo / "build" / "logs" / "task.ask"
            answer = self.fx.repo / "build" / "logs" / "task.answer"
            answer.write_text("Use sqlite\n", encoding="utf-8")
            ask.unlink(missing_ok=True)
            _stdout, stderr = proc.communicate(timeout=60)
        finally:
            if proc.poll() is None:
                proc.kill()
        self.assertEqual(proc.returncode, 0, stderr)
        resume = (answer_dir / "resume").read_text(encoding="utf-8")
        self.assertIn("--resume", resume)
        self.assertIn("Use sqlite", resume)
        self.assertEqual(len((answer_dir / "runs").read_text(encoding="utf-8").splitlines()), 2)

        fx2 = ChainFixture()
        self.addCleanup(fx2.cleanup)
        cap_dir = fx2.root / "cap"
        cap_dir.mkdir()
        cap_script = cap_dir / "coder.sh"
        cap_script.write_text(
            "#!/usr/bin/env bash\n"
            "id=$1\n"
            f'printf "%s\\n" "$id" >> "{cap_dir}/runs"\n'
            'mkdir -p build/logs; printf "Which db?\\n" > "build/logs/$id.ask"; exit 0\n',
            encoding="utf-8",
        )
        cap_script.chmod(0o755)
        fx2.write_brief("# task\nSize: S\nLane: quick\n\n## Verify\n\n- true\n")
        result = fx2.run(
            fx2.command(extra=["--no-review"]),
            extra_env={"CODER_SCRIPT": str(cap_script), "AGENT_CHAIN_OPEN_QUESTION_SECONDS": "1"},
            timeout=90,
        )
        self.assertEqual(result.returncode, 6, result.stderr)
        md = (fx2.repo / "build" / "logs" / "task.chain.md").read_text(encoding="utf-8")
        self.assertIn("NEEDS-PM: worker ended with an open question", md)
        self.assertEqual(len((cap_dir / "runs").read_text(encoding="utf-8").splitlines()), 1)

    def test_question_answer_before_post_exit_poll_resumes_once(self):
        answer_dir = self.fx.root / "answer-race"
        answer_dir.mkdir()
        script = answer_dir / "coder.sh"
        script.write_text(
            "#!/usr/bin/env bash\n"
            "id=$1; shift\n"
            f'printf "%s\\n" "$*" >> "{answer_dir}/runs"\n'
            'if [[ " $* " == *" --resume "* ]]; then printf "%s\\n" "$*" > "$ANSWER_RESUME"; exit 0; fi\n'
            "mkdir -p build/logs\n"
            'printf "Which db?\\n" > "build/logs/$id.ask"\n'
            'printf "Use sqlite\\n" > "build/logs/$id.answer"\n'
            "exit 0\n",
            encoding="utf-8",
        )
        script.chmod(0o755)
        self.no_review_brief("true")
        result = self.fx.run(
            self.fx.command(extra=["--no-review"]),
            extra_env={"CODER_SCRIPT": str(script), "ANSWER_RESUME": str(answer_dir / "resume")},
        )
        self.assertEqual(result.returncode, 0, result.stderr + self.logs("task.chain.md"))
        resume_path = answer_dir / "resume"
        self.assertTrue(resume_path.exists(), "coder was not resumed after a pre-poll answer")
        resume = resume_path.read_text(encoding="utf-8")
        self.assertIn("--resume", resume)
        self.assertIn("Use sqlite", resume)
        self.assertEqual(len((answer_dir / "runs").read_text(encoding="utf-8").splitlines()), 2)

    def test_question_answered_and_ask_removed_before_poll_resumes_once(self):
        answer_dir = self.fx.root / "answer-removed"
        answer_dir.mkdir()
        script = answer_dir / "coder.sh"
        script.write_text(
            "#!/usr/bin/env bash\n"
            "id=$1; shift\n"
            f'printf "%s\\n" "$*" >> "{answer_dir}/runs"\n'
            'if [[ " $* " == *" --resume "* ]]; then printf "%s\\n" "$*" > "$ANSWER_RESUME"; exit 0; fi\n'
            "mkdir -p build/logs\n"
            'printf "Which db?\\n" > "build/logs/$id.ask"\n'
            'printf "Use sqlite\\n" > "build/logs/$id.answer"\n'
            'printf "PM-ANSWER to your earlier question: Use sqlite\\n" >> "build/logs/$id.inbox"\n'
            'rm -f "build/logs/$id.ask"\n'
            "exit 0\n",
            encoding="utf-8",
        )
        script.chmod(0o755)
        self.no_review_brief("true")
        result = self.fx.run(
            self.fx.command(extra=["--no-review"]),
            extra_env={"CODER_SCRIPT": str(script), "ANSWER_RESUME": str(answer_dir / "resume")},
        )
        self.assertEqual(result.returncode, 0, result.stderr + self.logs("task.chain.md"))
        resume_path = answer_dir / "resume"
        self.assertTrue(resume_path.exists(), "coder was not resumed when agent-answer removed .ask before polling")
        resume = resume_path.read_text(encoding="utf-8")
        self.assertIn("--resume", resume)
        self.assertIn("Use sqlite", resume)
        self.assertEqual(len((answer_dir / "runs").read_text(encoding="utf-8").splitlines()), 2)

    def test_multi_repo_review_imports_kit_root_without_shadowing(self):
        ws = self.fx.root / "ws"
        ws.mkdir()
        repos_state: list[dict[str, str]] = []
        for name in ("repo_a", "repo_b"):
            wt = ws / name
            wt.mkdir()
            for cmd in (
                ["git", "-C", str(wt), "init", "-q", "-b", "main"],
                ["git", "-C", str(wt), "config", "user.email", "test@example.com"],
                ["git", "-C", str(wt), "config", "user.name", "test"],
            ):
                subprocess.run(cmd, check=True, capture_output=True)
            (wt / "file.txt").write_text(f"{name}\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(wt), "add", "file.txt"], check=True, capture_output=True)
            subprocess.run(["git", "-C", str(wt), "commit", "-qm", "init"], check=True, capture_output=True)
            subprocess.run(["git", "-C", str(wt), "update-ref", "refs/remotes/origin/main", "HEAD"], check=True)
            repos_state.append({"repo": name, "worktree": str(wt)})
        (ws / "build" / "tasks").mkdir(parents=True)
        (ws / "build" / "tasks" / "task.json").write_text(
            json.dumps({"base": "main", "repos": repos_state}), encoding="utf-8"
        )
        decoy = ws / "agentkit" / "chain"
        decoy.mkdir(parents=True)
        (ws / "agentkit" / "__init__.py").write_text("", encoding="utf-8")
        (decoy / "__init__.py").write_text("", encoding="utf-8")
        (decoy / "diffbase.py").write_text("raise RuntimeError('shadowed by target repo')\n", encoding="utf-8")
        (ws / "brief.md").write_text(
            "# task\nSize: S\n\n## Verify\n\nVerify cwd: repo_a\n\n- true\n\nVerify cwd: repo_b\n\n- true\n",
            encoding="utf-8",
        )
        result = subprocess.run(
            self.fx.command(extra=["--no-tester", "--reviewer", "agy:agy-sonnet-55"]),
            cwd=str(ws),
            env=self.fx.env(),
            capture_output=True,
            text=True,
            timeout=90,
        )
        chain_md_path = ws / "build" / "logs" / "task.chain.md"
        chain_md = chain_md_path.read_text(encoding="utf-8") if chain_md_path.exists() else ""
        self.assertEqual(result.returncode, 0, result.stderr + chain_md)
        review_diff = (ws / "build" / "logs" / "task-review.diff").read_text(encoding="utf-8")
        self.assertIn("## repo_a", review_diff)
        self.assertIn("## repo_b", review_diff)

    def test_rejected_fresh_launch_preserves_brief_snapshot_and_verify_pass(self):
        started = self.fx.root / "coder-started"
        gate = self.fx.root / "release-coder"
        coder = self.fx.root / "wait-coder.sh"
        coder.write_text(
            f'#!/usr/bin/env bash\ntouch "{started}"\nwhile [[ ! -e "{gate}" ]]; do sleep 0.05; done\nexit 0\n',
            encoding="utf-8",
        )
        coder.chmod(0o755)
        self.no_review_brief("true")
        proc = self.fx.popen(self.fx.command(extra=["--no-review"]), extra_env={"CODER_SCRIPT": str(coder)})
        try:
            self.assertTrue(self.fx.wait_for(lambda: started.exists(), 30), "running chain did not reach coder stage")
            brief_snap = self.fx.repo / "build" / "logs" / "task.brief.md"
            pass_file = self.fx.repo / "build" / "logs" / "task.verify-pass.json"
            brief_snap.parent.mkdir(parents=True, exist_ok=True)
            brief_snap.write_text("sentinel brief\n", encoding="utf-8")
            pass_file.write_text('{"sentinel": 1}\n', encoding="utf-8")

            rejected = self.fx.run(self.fx.command(extra=["--no-review"]), timeout=30)
            self.assertEqual(rejected.returncode, 2, (rejected.stdout, rejected.stderr))
            self.assertTrue(brief_snap.exists(), "rejected launch removed task.brief.md")
            self.assertEqual(brief_snap.read_text(encoding="utf-8"), "sentinel brief\n")
            self.assertTrue(pass_file.exists(), "rejected launch removed task.verify-pass.json")
            self.assertEqual(pass_file.read_text(encoding="utf-8"), '{"sentinel": 1}\n')
        finally:
            gate.write_text("go\n", encoding="utf-8")
            try:
                proc.communicate(timeout=60)
            except subprocess.TimeoutExpired:
                proc.kill()


if __name__ == "__main__":
    unittest.main()

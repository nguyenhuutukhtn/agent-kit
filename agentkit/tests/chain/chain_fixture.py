"""Fake-worker fixture for agent-chain unit tests."""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import time
from collections.abc import Callable
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
SOURCE = REPO_ROOT


class ChainFixture:
    """Temporary repo with stub agent-kit and fake workers."""

    def __init__(self) -> None:
        self._td = tempfile.TemporaryDirectory(prefix="ak-chain-test.")
        self.root = Path(self._td.name)
        self.repo = self.root / "repo"
        self.bin = self.root / "bin"
        self.home = self.root / "home"
        self.runs = self.root / "runs"
        for path in (self.repo, self.bin, self.home, self.runs):
            path.mkdir(parents=True, exist_ok=True)
        self._git("init", "-q", "-b", "main")
        self._git("config", "user.email", "test@example.com")
        self._git("config", "user.name", "test")
        (self.repo / "tracked").write_text("initial\n", encoding="utf-8")
        self._git("add", "tracked")
        self._git("commit", "-qm", "initial")
        self._git("remote", "add", "origin", str(self.repo))
        self._git("update-ref", "refs/remotes/origin/main", "HEAD")
        self._write_bin()

    def _git(self, *args: str) -> str:
        proc = subprocess.run(["git", "-C", str(self.repo), *args], capture_output=True, text=True, check=True)
        return proc.stdout

    def _script(self, name: str, text: str) -> None:
        path = self.bin / name
        path.write_text(text, encoding="utf-8")
        path.chmod(0o755)

    def _write_bin(self) -> None:
        self._script(
            "agent-kit",
            """#!/usr/bin/env bash
case "$1" in
  root) pwd ;;
  config)
    case "$2" in
      pm.max_workers) echo "${MAX_WORKERS:-0}" ;;
      chain.max_fix_rounds) echo "${MAX_FIX_ROUNDS:-1}" ;;
      chain.catch_up) echo "${CATCH_UP:-auto}" ;;
      chain.diverge_growth_pct) echo "${DIVERGE_PCT:-30}" ;;
      review.shell) echo "${REVIEW_SHELL:-false}" ;;
      verify.parallel) echo "${VERIFY_PARALLEL:-3}" ;;
      verify.retry_max_minutes) echo "${VERIFY_RETRY_MIN:-0}" ;;
      repo.check) echo "" ;;
      agents.allowed) printf "codex\\nclaude\\n" ;;
      repo.base_branch) echo main ;;
      review.target) echo 10 ;;
      review.cap) echo 0 ;;
      *) echo main ;;
    esac ;;
  *) exit 0 ;;
esac
""",
        )
        self._script(
            "fake",
            f"""#!/usr/bin/env bash
name=${{0##*/}}
printf '%s' "$name" >> "${{FAKE_CALLS:-{self.root}/calls}}"
for arg in "$@"; do printf '\\t%s' "$arg" >> "${{FAKE_CALLS:-{self.root}/calls}}"; done
printf '\\n' >> "${{FAKE_CALLS:-{self.root}/calls}}"
case $name in
  agent-agy|agent-deepseek|agent-codex|agent-claude|agent-opencode)
    id=${{1:-}}
    case $id in
      *-review)
        mkdir -p build/logs
        echo 'session: abc' > "build/logs/$id.log"
        printf '%s\\n' "${{REVIEW_VERDICT:-PASS}}" | sed 's/^/VERDICT: /' > "build/logs/$id.out"
        ;;
      *-test)
        if [[ -n ${{TESTER_SCRIPT:-}} ]]; then bash "$TESTER_SCRIPT" "$@"; fi
        mkdir -p build/logs
        printf 'VERDICT: %s\\n' "${{TEST_VERDICT:-PASS}}" > "build/logs/$id.out"
        ;;
      *)
        if [[ -n ${{CODER_SCRIPT:-}} ]]; then bash "$CODER_SCRIPT" "$@"; fi
        ;;
    esac ;;
  agent-task) exit 0 ;;
  agent-route) exit 0 ;;
  agent-notify) exit 0 ;;
  agent-status) echo "${{1:-}} exit 0"; exit 0 ;;
esac
""",
        )
        for name in (
            "agent-agy",
            "agent-deepseek",
            "agent-codex",
            "agent-claude",
            "agent-opencode",
            "agent-route",
            "agent-status",
            "agent-notify",
            "agent-task",
        ):
            link = self.bin / name
            if not link.exists():
                link.symlink_to(self.bin / "fake")

    def env(self, extra: dict[str, str] | None = None) -> dict[str, str]:
        env = dict(os.environ)
        for key in (
            "AGENT_KIT_HOME",
            "AGENT_KIT_SOURCE",
            "AGENT_KIT_RELEASE",
            "AGENT_KIT_BIN_DIR",
            "AGENT_KIT_LIB",
            "AGENT_KIT_LIB_DIR",
            "AGENT_KIT_SHARE",
            "AGENT_KIT_UV",
        ):
            env.pop(key, None)
        env.update(
            {
                "PATH": (
                    str(self.bin) + os.pathsep + str(SOURCE / "bin") + os.pathsep + env.get("PATH", "/usr/bin:/bin")
                ),
                "HOME": str(self.home),
                "AGENT_RUNS_DIR": str(self.runs),
                "AGENT_KIT_CACHE": str(self.root / "cache"),
                "AGENT_KIT_MODELS": str(self.root / "no-override.toml"),
                "AGENT_KIT_NOW": "2026-11-26T11:00:00Z",
                "AGENT_KIT_JAIL": "off",
                "AGENT_NOTIFY": "0",
                "AGENT_KIT_NO_ADDENDUM": "1",
                "AGENT_KIT_NOW": "2026-11-26T11:00:00Z",
                "AGENT_KIT_PYTHON": sys.executable,
                "AGENT_CHAIN_POLL_SECONDS": "0.05",
                "AGENT_CHAIN_HELD_POLL_SECONDS": "0.05",
                "REVIEW_SHELL": "false",
                "VERIFY_RETRY_MIN": "0",
            }
        )
        if extra:
            env.update(extra)
        return env

    def write_brief(self, text: str) -> Path:
        path = self.repo / "brief.md"
        path.write_text(text, encoding="utf-8")
        return path

    def command(self, ident: str = "task", coder: str = "agent-agy", extra: list[str] | None = None) -> list[str]:
        args = [str(SOURCE / "bin" / "agent-chain"), ident, "--brief", "brief.md"]
        args.extend(extra or [])
        args.extend(["--", coder, ident, "prompt"])
        return args

    def run(
        self, args: list[str], extra_env: dict[str, str] | None = None, timeout: int = 90
    ) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            args,
            cwd=str(self.repo),
            env=self.env(extra_env),
            capture_output=True,
            text=True,
            timeout=timeout,
        )

    def popen(self, args: list[str], extra_env: dict[str, str] | None = None) -> subprocess.Popen[str]:
        return subprocess.Popen(
            args,
            cwd=str(self.repo),
            env=self.env(extra_env),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )

    def wait_for(self, predicate: Callable[[], bool], timeout: float = 10.0) -> bool:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if predicate():
                return True
            time.sleep(0.05)
        return predicate()

    def cleanup(self) -> None:
        self._td.cleanup()

"""Release pinning wrappers, optional release fields, and prune rules."""

from __future__ import annotations

import contextlib
import io
import json
import os
import subprocess
import tempfile
import time
import unittest
from collections.abc import Callable, Generator
from pathlib import Path
from typing import cast
from unittest.mock import patch

from agentkit.cli import install, rollback
from agentkit.shared import release_pins
from agentkit.shared.run_record import CORE_FIELDS, OPTIONAL_FIELDS, RunRecord
from agentkit.tests.test_release_install import install_options


def _write(path: Path, text: str, mode: int = 0o644) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    path.chmod(mode)


def _age(path: Path, seconds: float = 3600) -> None:
    moment = time.time() - seconds
    os.utime(path, (moment, moment))


def _release(root: Path, name: str, value: str, *, old: bool = True) -> Path:
    release = root / "releases" / name
    _write(release / "bin" / "agent-status", f"#!/usr/bin/env bash\necho {value}\n", 0o755)
    _write(release / "bin" / "agent-task", f"#!/usr/bin/env bash\necho {value}\n", 0o755)
    _write(release / ".complete", name + "\n")
    if old:
        _age(release)
    return release


def _source(root: Path, status_script: str, task_value: str) -> Path:
    source = root / "source"
    _write(source / "agentkit" / "__init__.py", f'"""agentkit {task_value}."""\n')
    _write(source / "uv.lock", "version = 1\n")
    _write(source / "bin" / "agent-status", status_script, 0o755)
    _write(source / "bin" / "agent-task", f"#!/usr/bin/env bash\necho task {task_value} $AGENT_KIT_RELEASE\n", 0o755)
    for name in ("skill/pm-core", "skill/agent-orchestration"):
        (source / name).mkdir(parents=True, exist_ok=True)
    return source


def _fake_sync(uv: str, release: Path, venv_from: str | None, offline: bool) -> None:
    _write(release / "venv" / "bin" / "python", "#!/bin/sh\nexit 0\n", 0o755)


@contextlib.contextmanager
def _patched_build() -> Generator[None]:
    with patch.object(install, "_sync_release", side_effect=_fake_sync), patch.object(install, "_smoke_release"):
        yield


def _wait_for(path: Path, seconds: float = 10) -> None:
    deadline = time.monotonic() + seconds
    while not path.exists():
        if time.monotonic() >= deadline:
            raise AssertionError(f"timed out waiting for {path}")
        time.sleep(0.02)


class WrapperPinTests(unittest.TestCase):
    def test_nested_call_keeps_the_old_release_after_install(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            switch = base / "switch"
            started = base / "started"
            status = (
                "#!/usr/bin/env bash\n"
                'printf "%s\\n" "$AGENT_KIT_RELEASE" > "$PIN_STARTED"\n'
                'while [ ! -f "$PIN_SWITCH" ]; do sleep 0.02; done\n'
                'exec agent-task "$@"\n'
            )
            source = _source(base, status, "old")
            options = install_options(source, base)
            env = dict(os.environ)
            for name in list(env):
                if name.startswith("AGENT_KIT_"):
                    env.pop(name)
            env.update(
                PIN_SWITCH=str(switch),
                PIN_STARTED=str(started),
                PATH=f"{options.bin_dir}:{env.get('PATH', '')}",
                HOME=str(options.home),
            )
            with _patched_build():
                first = install.install(options)
                proc = subprocess.Popen(
                    [str(options.bin_dir / "agent-status")],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                    env=env,
                )
                try:
                    _wait_for(started)
                    self.assertEqual(started.read_text(encoding="utf-8").strip(), first)
                    source = _source(base, status, "new")
                    with _patched_build():
                        second = install.install(options)
                    self.assertNotEqual(first, second)
                    switch.write_text("go\n", encoding="utf-8")
                    out, err = proc.communicate(timeout=10)
                finally:
                    if proc.poll() is None:
                        proc.kill()
                        proc.communicate()
            self.assertEqual(proc.returncode, 0, err)
            self.assertEqual(out.strip(), f"task old {first}")

    def test_stale_release_fails_without_falling_back_to_current(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "ak"
            _release(root, "r1", "current")
            os.symlink("releases/r1", root / "current")
            bin_dir = Path(tmp) / "bin"
            install.write_wrappers(bin_dir, root)
            env = {
                "PATH": os.environ.get("PATH", ""),
                "HOME": str(Path(tmp) / "home"),
                "AGENT_KIT_RELEASE": "missing",
            }
            result = subprocess.run(
                [str(bin_dir / "agent-status")],
                capture_output=True,
                text=True,
                env=env,
                check=False,
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, "")
            self.assertEqual(result.stderr, "agent-kit: release missing not installed\n")

    def test_wrapper_exports_release_for_children(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "ak"
            release = root / "releases" / "r1"
            _write(
                release / "bin" / "agent-status",
                '#!/usr/bin/env bash\nprintf "%s\\n" "$AGENT_KIT_RELEASE"\n',
                0o755,
            )
            _write(release / ".complete", "r1\n")
            os.symlink("releases/r1", root / "current")
            bin_dir = Path(tmp) / "bin"
            install.write_wrappers(bin_dir, root)
            env = {"PATH": os.environ.get("PATH", ""), "HOME": str(Path(tmp) / "home")}
            result = subprocess.run(
                [str(bin_dir / "agent-status")],
                capture_output=True,
                text=True,
                env=env,
                check=True,
            )
            self.assertEqual(result.stdout.strip(), "r1")


class PruneTests(unittest.TestCase):
    def test_prune_keeps_current_previous_and_live_pins_and_deletes_old(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base / "ak"
            for name in ("cur", "prev", "live", "livechain", "finished", "old"):
                _release(root, name, name)
            young = _release(root, "young", "young", old=False)
            os.symlink("releases/cur", root / "current")
            install.write_previous(root, "prev")
            runs = base / "runs"
            _write(
                runs / "live.run.json",
                json.dumps({"id": "live", "status": "running", "pid": os.getpid(), "release": "live"}),
            )
            _write(
                runs / "finished.run.json",
                json.dumps({"id": "finished", "status": "done", "release": "finished"}),
            )
            _write(
                runs / "chains" / "livechain.json",
                json.dumps({"id": "livechain", "state": "running", "release": "livechain"}),
            )
            _write(
                runs / "chains" / "finished.json",
                json.dumps({"id": "finished", "state": "READY", "release": "finished"}),
            )
            out = io.StringIO()
            with patch.dict(os.environ, {"AGENT_RUNS_DIR": str(runs)}), contextlib.redirect_stdout(out):
                pruned = install.prune_releases(root)
            self.assertEqual(sorted(pruned), ["finished", "old"])
            for name in ("cur", "prev", "live", "livechain"):
                self.assertTrue((root / "releases" / name).is_dir(), name)
            self.assertTrue(young.is_dir())
            for name in ("finished", "old"):
                self.assertFalse((root / "releases" / name).exists(), name)
            self.assertIn("pruned release old", out.getvalue())

    def test_reinstall_of_live_pinned_sha_keeps_release_directory(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            source = _source(base, "#!/usr/bin/env bash\necho old\n", "old")
            options = install_options(source, base)
            name = install.release_id_for(source)
            pinned = options.root / "releases" / name
            _write(pinned / "bin" / "agent-status", "#!/usr/bin/env bash\necho pinned\n", 0o755)
            _write(pinned / "venv" / "bin" / "python", "#!/bin/sh\nexit 0\n", 0o755)
            _write(pinned / ".complete", name + "\n")
            marker = pinned / "keep.txt"
            _write(marker, "keep\n")
            _age(pinned)
            _release(options.root, "other", "other")
            os.symlink("releases/other", options.root / "current")
            runs = base / "runs"
            _write(
                runs / "r.run.json",
                json.dumps({"id": "r", "status": "running", "pid": os.getpid(), "release": name}),
            )
            with (
                patch.dict(os.environ, {"AGENT_RUNS_DIR": str(runs)}),
                patch.object(install, "_sync_release", side_effect=AssertionError("rebuilt sync")),
                patch.object(install, "_smoke_release", side_effect=AssertionError("rebuilt smoke")),
            ):
                installed = install.install(options)
            self.assertEqual(installed, name)
            self.assertTrue(marker.is_file())
            self.assertEqual(marker.read_text(encoding="utf-8"), "keep\n")

    def test_rollback_after_prune_still_works(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base / "ak"
            bin_dir = base / "bin"
            for name in ("a", "b", "c", "d"):
                _release(root, name, name)
            os.symlink("releases/b", root / "current")
            install.write_previous(root, "c")
            with patch.dict(os.environ, {"AGENT_RUNS_DIR": str(base / "runs")}):
                pruned = install.prune_releases(root)
            self.assertEqual(sorted(pruned), ["a", "d"])
            self.assertEqual(rollback.rollback(root, bin_dir), "c")
            self.assertEqual(os.readlink(root / "current"), "releases/c")
            env = {"PATH": os.environ.get("PATH", ""), "HOME": str(base / "home")}
            result = subprocess.run(
                [str(bin_dir / "agent-status")],
                capture_output=True,
                text=True,
                env=env,
                check=True,
            )
            self.assertEqual(result.stdout.strip(), "c")


class RecordTests(unittest.TestCase):
    def test_record_without_release_loads(self) -> None:
        parse = cast("Callable[[str], RunRecord]", RunRecord.parse)
        record = parse('{"id":"r","status":"done","cwd":"/x"}')
        text = cast("Callable[[str], str]", record.text)
        self.assertEqual(text("id"), "r")
        self.assertEqual(text("release"), "")
        self.assertIn("release", OPTIONAL_FIELDS)
        self.assertNotIn("release", CORE_FIELDS)
        with_release = parse('{"id":"r","release":"abc"}')
        self.assertEqual(cast("Callable[[str], str]", with_release.text)("release"), "abc")

    def test_live_releases_ignore_records_without_release(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            runs = Path(tmp)
            _write(runs / "old.run.json", json.dumps({"id": "old", "status": "running", "pid": os.getpid()}))
            _write(runs / "chains" / "old.json", json.dumps({"id": "old", "state": "running"}))
            self.assertEqual(release_pins.live_releases(runs), set())

    def test_live_pins_read_chain_and_run_records(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            runs = Path(tmp)
            _write(
                runs / "r.run.json",
                json.dumps({"id": "r", "status": "running", "pid": os.getpid(), "release": "runrel"}),
            )
            _write(runs / "dead.run.json", json.dumps({"id": "dead", "status": "done", "release": "deadrel"}))
            _write(runs / "chains" / "c.json", json.dumps({"id": "c", "state": "held", "release": "chainrel"}))
            _write(runs / "chains" / "t.json", json.dumps({"id": "t", "state": "merged", "release": "termrel"}))
            _write(runs / "chains" / "p.pipeline.json", json.dumps({"release": "piperel"}))
            self.assertEqual(release_pins.live_releases(runs), {"runrel", "chainrel"})


if __name__ == "__main__":
    unittest.main()

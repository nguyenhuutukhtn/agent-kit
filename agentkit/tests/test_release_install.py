"""Release directory, current switch, compat refresh and rollback invariants."""

from __future__ import annotations

import contextlib
import io
import json
import os
import subprocess
import tempfile
import unittest
from collections.abc import Generator
from pathlib import Path
from unittest.mock import patch

from agentkit.cli import install, registry, rollback


def _write(path: Path, text: str, mode: int = 0o644) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    path.chmod(mode)


def _fake_sync(uv: str, release: Path, venv_from: str | None, offline: bool) -> None:
    _write(release / "venv" / "bin" / "python", "#!/bin/sh\nexit 0\n", 0o755)


def _source(root: Path) -> Path:
    source = root / "source"
    _write(source / "agentkit" / "__init__.py", '"""agentkit."""\n')
    _write(source / "agentkit" / "tests" / "test_x.py", "x = 1\n")
    _write(source / "bin" / "agent-status", "#!/usr/bin/env bash\necho one\n", 0o755)
    _write(source / "lib" / "a.py", "VALUE = 'one'\n")
    _write(source / "share" / "prompts" / "code", "code prompt\n")
    _write(source / "hooks" / "h.sh", "#!/bin/sh\n", 0o755)
    _write(source / "test" / "fake_agent.sh", "#!/bin/sh\n", 0o644)
    _write(source / "USER.md", "user\n")
    _write(source / "pyproject.toml", "[project]\nname = 'agent-kit'\n")
    _write(source / "uv.lock", "version = 1\n")
    _write(source / "skill" / "pm-core" / "SKILL.md", "pm\n")
    _write(source / "skill" / "agent-orchestration" / "SKILL.md", "orch\n")
    _write(source / "extension" / "package.json", json.dumps({"version": "9.9.9"}))
    return source


def install_options(source: Path, root: Path) -> install.InstallOptions:
    home = root / "home"
    return install.InstallOptions(
        source=source,
        root=root / "ak",
        home=home,
        bin_dir=home / ".local" / "bin",
        uv="uv",
        venv_from=None,
        offline=False,
    )


def _complete_release(root: Path, name: str, value: str, mtime: int) -> Path:
    release = root / "releases" / name
    _write(release / "bin" / "agent-status", f"#!/usr/bin/env bash\necho {value}\n", 0o755)
    _write(release / "lib" / "a.py", f"VALUE = {value!r}\n")
    _write(release / "share" / "prompts" / "code", f"prompt {value}\n")
    _write(release / "agentkit" / "__init__.py", f'"""agentkit {value}."""\n')
    _write(release / ".complete", name + "\n")
    os.utime(release, (mtime, mtime))
    return release


@contextlib.contextmanager
def _patched_build() -> Generator[None]:
    with patch.object(install, "_sync_release", side_effect=_fake_sync), patch.object(install, "_smoke_release"):
        yield


class InstallTests(unittest.TestCase):
    def test_install_builds_release_switches_current_and_refreshes_compat(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = _source(root)
            options = install_options(source, root)
            _write(options.home / ".vscode-server" / "extensions" / "local.agent-monitor-0.1.0" / "old", "old")
            real_skill = options.home / ".claude" / "skills" / "pm-core"
            _write(real_skill / "mine.md", "user data")
            with _patched_build() as _:
                name = install.install(options)
            self.assertEqual(name, install.release_id_for(source))
            release = options.root / "releases" / name
            self.assertTrue((release / ".complete").is_file())
            self.assertTrue((release / "venv" / "bin" / "python").is_file())
            self.assertFalse((release / "agentkit" / "tests").exists())
            for item in ("bin/agent-status", "lib/a.py", "share/prompts/code", "hooks/h.sh", "USER.md"):
                self.assertTrue((release / item).is_file(), item)
            self.assertEqual(os.readlink(options.root / "current"), f"releases/{name}")
            command = registry.find_command("agent-status")
            self.assertIsNotNone(command)
            assert command is not None
            self.assertEqual(
                (options.bin_dir / "agent-status").read_text(encoding="utf-8"),
                registry.render_wrapper(command, str(options.root)),
            )
            self.assertNotEqual(
                (options.bin_dir / "agent-status").read_text(encoding="utf-8"),
                (source / "bin" / "agent-status").read_text(encoding="utf-8"),
            )
            self.assertTrue(os.access(options.bin_dir / "agent-status", os.X_OK))
            compat = options.root / "lib" / "a.py"
            self.assertTrue(compat.is_file())
            self.assertFalse((options.root / "lib").is_symlink())
            self.assertFalse((options.root / "agentkit").is_symlink())
            self.assertTrue((options.root / "agentkit" / "__init__.py").is_file())
            self.assertFalse((options.root / "agentkit" / "tests").exists())
            self.assertTrue((options.root / "share" / "prompts" / "code").is_file())
            self.assertTrue((options.root / "hooks" / "h.sh").is_file())
            self.assertTrue((options.root / "test" / "fake_agent.sh").is_file())
            self.assertTrue((options.root / "USER.md").is_file())
            self.assertTrue((options.root / "source").is_file())
            self.assertTrue(os.access(options.root / "lib" / "a.py", os.X_OK))
            self.assertEqual(
                os.readlink(options.home / ".claude" / "skills" / "agent-orchestration"),
                str(source / "skill" / "agent-orchestration"),
            )
            self.assertEqual(
                os.readlink(options.home / ".codex" / "skills" / "pm-core"), str(source / "skill" / "pm-core")
            )
            self.assertTrue((real_skill / "mine.md").is_file())
            self.assertFalse(real_skill.is_symlink())
            extensions = options.home / ".vscode-server" / "extensions"
            self.assertFalse((extensions / "local.agent-monitor-0.1.0").exists())
            self.assertTrue((extensions / "local.agent-monitor-9.9.9" / "package.json").is_file())

    def test_failed_smoke_leaves_current_and_commands_unchanged(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = _source(root)
            options = install_options(source, root)
            with _patched_build() as _:
                first = install.install(options)
            installed_before = (options.bin_dir / "agent-status").read_text(encoding="utf-8")
            compat_before = (options.root / "lib" / "a.py").read_text(encoding="utf-8")
            _write(source / "bin" / "agent-status", "#!/usr/bin/env bash\necho two\n", 0o755)
            _write(source / "lib" / "a.py", "VALUE = 'two'\n")
            second = install.release_id_for(source)
            self.assertNotEqual(first, second)
            with (
                patch.object(install, "_sync_release", side_effect=_fake_sync),
                patch.object(install, "_smoke_release", side_effect=install.InstallError("smoke failed")),
                self.assertRaises(install.InstallError),
            ):
                install.install(options)
            self.assertEqual(install.current_release(options.root), first)
            self.assertEqual((options.bin_dir / "agent-status").read_text(encoding="utf-8"), installed_before)
            self.assertEqual((options.root / "lib" / "a.py").read_text(encoding="utf-8"), compat_before)
            self.assertFalse((options.root / "releases" / second / ".complete").exists())
            with _patched_build() as _:
                rebuilt = install.install(options)
            self.assertEqual(rebuilt, second)
            self.assertTrue((options.root / "releases" / second / ".complete").is_file())
            self.assertEqual(install.current_release(options.root), second)

    def test_incomplete_release_is_rebuilt_by_install(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = _source(root)
            options = install_options(source, root)
            name = install.release_id_for(source)
            stale = options.root / "releases" / name
            _write(stale / "stale.txt", "stale")
            with _patched_build() as _:
                release = install.build_release(options, name)
            self.assertEqual(release, stale)
            self.assertFalse((stale / "stale.txt").exists())
            self.assertTrue((stale / ".complete").is_file())

    def test_existing_skill_directory_is_kept_and_symlink_is_replaced(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = _source(root)
            directory = root / "home" / "skills" / "pm-core"
            _write(directory / "mine.md", "user data")
            with contextlib.redirect_stderr(io.StringIO()) as err:
                install._link_skill(source, directory, "pm-core")  # pyright: ignore[reportPrivateUsage]
            self.assertTrue((directory / "mine.md").is_file())
            self.assertFalse(directory.is_symlink())
            self.assertIn("skill kept", err.getvalue())
            link = root / "home" / "skills" / "other"
            link.parent.mkdir(parents=True, exist_ok=True)
            os.symlink(str(root), link)
            install._link_skill(source, link, "pm-core")  # pyright: ignore[reportPrivateUsage]
            self.assertTrue(link.is_symlink())
            self.assertEqual(os.readlink(link), str(source / "skill" / "pm-core"))


class RegistryTests(unittest.TestCase):
    def test_registry_lists_every_bin_command(self) -> None:
        repo = Path(__file__).resolve().parents[2]
        names = sorted(path.name for path in (repo / "bin").glob("agent-*") if path.is_file())
        self.assertEqual(names, sorted(command.name for command in registry.COMMANDS))
        self.assertEqual(registry.missing_commands(repo / "bin"), [])

    def test_missing_commands_reports_unregistered_commands(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp)
            _write(bin_dir / "agent-status", "x", 0o755)
            _write(bin_dir / "agent-extra", "x", 0o755)
            self.assertEqual(registry.missing_commands(bin_dir), ["agent-extra"])

    def test_written_wrapper_matches_registry_template(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            install.write_wrappers(root / "bin", root)
            for name, template in registry.render_wrappers(str(root)).items():
                self.assertEqual((root / "bin" / name).read_text(encoding="utf-8"), template)

    def test_wrapper_is_bash32_safe_and_short(self) -> None:
        command = registry.find_command("agent-status")
        self.assertIsNotNone(command)
        assert command is not None
        wrapper = registry.render_wrapper(command, "/tmp/agent kit")
        self.assertLessEqual(len(wrapper.splitlines()), 5)
        self.assertIn('AGENT_KIT_RELEASE="$release"', wrapper)
        self.assertIn('AGENT_KIT_PYTHON="$root/releases/$release/venv/bin/python"', wrapper)
        self.assertIn('PATH="$root/releases/$release/venv/bin:$PATH"', wrapper)
        self.assertIn('exec "$root/releases/$release/bin/agent-status" "$@"', wrapper)
        for construct in (",,", "declare -A", "[[ -v", "mapfile"):
            self.assertNotIn(construct, wrapper)
        result = subprocess.run(["bash", "-n"], input=wrapper, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_wrapper_refuses_incomplete_release_and_passes_args_verbatim(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "root"
            release = root / "releases" / "a"
            _write(
                release / "bin" / "agent-status",
                '#!/usr/bin/env bash\nprintf "ppid=%s\\n" "$PPID"\nprintf "<%s>\\n" "$@"\n',
                0o755,
            )
            os.symlink("releases/a", root / "current")
            command = registry.find_command("agent-status")
            self.assertIsNotNone(command)
            assert command is not None
            wrapper = Path(tmp) / "bin" / "agent-status"
            _write(wrapper, registry.render_wrapper(command, str(root)), 0o755)
            env = {
                key: value
                for key, value in os.environ.items()
                if key not in ("AGENT_KIT_HOME", "AGENT_KIT_SOURCE", "AGENT_KIT_RELEASE")
            }
            failed = subprocess.run([str(wrapper)], capture_output=True, text=True, env=env)
            self.assertNotEqual(failed.returncode, 0)
            self.assertEqual(failed.stdout, "")
            self.assertEqual(len(failed.stderr.splitlines()), 1)
            _write(release / ".complete", "a\n")
            result = subprocess.run(
                [str(wrapper), "", "a b", "--jail-probe", "x", "y"],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(
                result.stdout.splitlines(),
                [f"ppid={os.getpid()}", "<>", "<a b>", "<--jail-probe>", "<x>", "<y>"],
            )

    def test_install_fails_when_bin_command_is_missing_from_registry(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = _source(root)
            _write(source / "bin" / "agent-unregistered", "#!/usr/bin/env bash\nexit 0\n", 0o755)
            options = install_options(source, root)
            with _patched_build(), self.assertRaisesRegex(install.InstallError, "agent-unregistered"):
                install.install(options)


class RollbackTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)
        self.bin_dir = self.root / "bin"

    def test_rollback_uses_previous_then_named_release_and_refreshes(self) -> None:
        _complete_release(self.root, "a", "a", 100)
        _complete_release(self.root, "b", "b", 200)
        _complete_release(self.root, "c", "c", 300)
        os.symlink("releases/c", self.root / "current")
        self.assertEqual(rollback.rollback(self.root, self.bin_dir), "b")
        self.assertEqual(os.readlink(self.root / "current"), "releases/b")
        self.assertEqual((self.root / "lib" / "a.py").read_text(encoding="utf-8"), "VALUE = 'b'\n")
        command = registry.find_command("agent-status")
        self.assertIsNotNone(command)
        assert command is not None
        self.assertEqual(
            (self.bin_dir / "agent-status").read_text(encoding="utf-8"),
            registry.render_wrapper(command, str(self.root)),
        )
        self.assertEqual(install.read_previous(self.root), "c")
        self.assertEqual(rollback.rollback(self.root, self.bin_dir), "c")
        self.assertEqual(os.readlink(self.root / "current"), "releases/c")
        self.assertEqual(rollback.rollback(self.root, self.bin_dir, "a"), "a")
        self.assertEqual(os.readlink(self.root / "current"), "releases/a")
        self.assertEqual((self.root / "share" / "prompts" / "code").read_text(encoding="utf-8"), "prompt a\n")
        self.assertEqual((self.root / "agentkit" / "__init__.py").read_text(encoding="utf-8"), '"""agentkit a."""\n')
        self.assertEqual(install.read_previous(self.root), "c")

    def test_rollback_switches_current_without_rewriting_wrappers(self) -> None:
        _complete_release(self.root, "a", "a", 100)
        _complete_release(self.root, "b", "b", 200)
        os.symlink("releases/b", self.root / "current")
        install.write_wrappers(self.bin_dir, self.root)
        wrapper = self.bin_dir / "agent-status"
        before = (wrapper.stat().st_ino, wrapper.stat().st_mtime_ns)
        self.assertEqual(rollback.rollback(self.root, self.bin_dir), "a")
        after = (wrapper.stat().st_ino, wrapper.stat().st_mtime_ns)
        self.assertEqual(before, after)
        result = subprocess.run([str(wrapper)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "a\n")

    def test_rollback_default_prefers_previous_record(self) -> None:
        _complete_release(self.root, "a", "a", 100)
        _complete_release(self.root, "b", "b", 300)
        _complete_release(self.root, "c", "c", 200)
        os.symlink("releases/c", self.root / "current")
        install.write_previous(self.root, "a")
        self.assertEqual(rollback.rollback(self.root, self.bin_dir), "a")
        self.assertEqual(os.readlink(self.root / "current"), "releases/a")

    def test_rollback_never_selects_incomplete_release(self) -> None:
        _complete_release(self.root, "a", "a", 100)
        incomplete = self.root / "releases" / "b"
        _write(incomplete / "bin" / "agent-status", "partial\n")
        os.utime(incomplete, (500, 500))
        os.symlink("releases/a", self.root / "current")
        with self.assertRaises(install.InstallError):
            rollback.rollback(self.root, self.bin_dir)
        self.assertEqual(os.readlink(self.root / "current"), "releases/a")
        with self.assertRaises(install.InstallError):
            rollback.rollback(self.root, self.bin_dir, "b")
        self.assertEqual(os.readlink(self.root / "current"), "releases/a")

    def test_rollback_command_exits_nonzero_with_one_line_and_changes_nothing(self) -> None:
        _complete_release(self.root, "a", "a", 100)
        os.symlink("releases/a", self.root / "current")
        env = {
            "AGENT_KIT_HOME": str(self.root),
            "AGENT_KIT_BIN_DIR": str(self.bin_dir),
            "HOME": str(self.root / "home"),
        }
        with patch.dict(os.environ, env):
            for args, needle in (([], "no previous release"), (["nope"], "unknown release: nope")):
                out = io.StringIO()
                err = io.StringIO()
                with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                    status = rollback.rollback_command(args)
                self.assertEqual(status, 2)
                self.assertEqual(out.getvalue(), "")
                lines = err.getvalue().splitlines()
                self.assertEqual(len(lines), 1, lines)
                self.assertIn(needle, lines[0])
                self.assertEqual(os.readlink(self.root / "current"), "releases/a")
                self.assertFalse(self.bin_dir.exists())

    def test_rollback_command_usage_errors(self) -> None:
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.assertEqual(rollback.rollback_command(["--bad"]), 2)
            self.assertEqual(rollback.rollback_command(["a", "b"]), 2)
        self.assertEqual(err.getvalue().splitlines(), ["usage: agent-kit rollback [sha]"] * 2)

    def test_rollback_without_previous_raises(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, self.assertRaises(install.InstallError):
            rollback.rollback(Path(tmp), self.bin_dir)


if __name__ == "__main__":
    unittest.main()

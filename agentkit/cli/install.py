"""Install agent-kit as immutable releases under ``$AGENT_KIT_HOME/releases``."""

from __future__ import annotations

import contextlib
import hashlib
import json
import os
import pwd
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from collections.abc import Generator
from dataclasses import dataclass
from pathlib import Path
from typing import cast

from agentkit.cli.registry import missing_commands, render_wrappers
from agentkit.shared import release_pins

PAYLOAD_DIRS = ("agentkit", "bin", "lib", "share", "hooks")
PAYLOAD_FILES = ("test/fake_agent.sh", "USER.md", "pyproject.toml", "uv.lock")
PRUNE_MIN_AGE_SECONDS = 600.0


class InstallError(RuntimeError):
    """A user-facing install or rollback failure."""


@dataclass(frozen=True)
class InstallOptions:
    source: Path
    root: Path
    home: Path
    bin_dir: Path
    uv: str
    venv_from: str | None
    offline: bool


def default_root() -> Path:
    configured = os.environ.get("AGENT_KIT_HOME") or "~/.local/share/agent-kit"
    return Path(os.path.expanduser(configured)).absolute()


def default_home() -> Path:
    return Path(os.path.expanduser("~")).absolute()


def default_bin_dir(home: Path) -> Path:
    configured = os.environ.get("AGENT_KIT_BIN_DIR")
    return Path(os.path.expanduser(configured)).absolute() if configured else home / ".local" / "bin"


def _payload_entries(source: Path) -> list[Path]:
    entries: list[Path] = []
    for name in PAYLOAD_DIRS:
        base = source / name
        if not base.is_dir():
            continue
        for current, dirs, files in os.walk(base):
            current_path = Path(current)
            relative_dir = current_path.relative_to(source)
            if name == "agentkit" and relative_dir == Path("agentkit") and "tests" in dirs:
                dirs.remove("tests")
            dirs[:] = sorted(item for item in dirs if item != "__pycache__")
            for item in sorted(files):
                if item.endswith(".pyc"):
                    continue
                entries.append(relative_dir / item)
    for name in PAYLOAD_FILES:
        candidate = source / name
        if candidate.is_file():
            entries.append(Path(name))
    return sorted(set(entries), key=lambda item: item.as_posix())


def _payload_hash(source: Path) -> str:
    digest = hashlib.sha1()
    for relative in _payload_entries(source):
        digest.update(relative.as_posix().encode("utf-8"))
        digest.update(b"\0")
        try:
            digest.update((source / relative).read_bytes())
        except OSError:
            digest.update(b"?")
        digest.update(b"\0")
    return digest.hexdigest()[:10]


def _git(source: Path, *args: str) -> str | None:
    try:
        result = subprocess.run(
            ["git", "-C", str(source), *args],
            capture_output=True,
            text=True,
            check=False,
        )
    except OSError:
        return None
    return result.stdout if result.returncode == 0 else None


def release_id_for(source: Path) -> str:
    head = _git(source, "rev-parse", "--short=12", "HEAD")
    status = _git(source, "status", "--porcelain", "--untracked-files=all")
    if head is None:
        return f"nogit-{_payload_hash(source)}"
    revision = head.strip() or "norev"
    if status and status.strip():
        return f"{revision}-dirty-{_payload_hash(source)}"
    return revision


def _copy_file(source: Path, destination: Path, executable: bool = False) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=f".{destination.name}.", dir=str(destination.parent))
    try:
        with open(source, "rb") as input_handle, os.fdopen(fd, "wb") as output_handle:
            shutil.copyfileobj(input_handle, output_handle)
        mode = source.stat().st_mode & 0o777
        if executable:
            mode |= 0o111
        os.chmod(temporary, mode)
        os.replace(temporary, destination)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def _refresh_tree(source: Path, destination: Path, executable: bool = False) -> None:
    if destination.is_symlink() or (destination.exists() and not destination.is_dir()):
        destination.unlink()
    destination.mkdir(parents=True, exist_ok=True)
    if not source.is_dir():
        return
    for current, _dirs, files in os.walk(source):
        current_path = Path(current)
        relative_dir = current_path.relative_to(source)
        target_dir = destination / relative_dir
        target_dir.mkdir(parents=True, exist_ok=True)
        for item in sorted(files):
            _copy_file(current_path / item, target_dir / item, executable=executable)


def _replace_tree(source: Path, destination: Path) -> None:
    if not source.is_dir():
        return
    destination.parent.mkdir(parents=True, exist_ok=True)
    token = f"{os.getpid()}.{uuid.uuid4().hex}"
    stage = destination.with_name(f".{destination.name}.new.{token}")
    old = destination.with_name(f".{destination.name}.old.{token}")
    try:
        shutil.copytree(source, stage, symlinks=True)
        if destination.is_symlink() or destination.is_file():
            destination.unlink()
        elif destination.exists():
            os.replace(destination, old)
        os.replace(stage, destination)
    finally:
        for leftover in (stage, old):
            if leftover.is_symlink() or leftover.is_file():
                leftover.unlink(missing_ok=True)
            elif leftover.exists():
                shutil.rmtree(leftover, ignore_errors=True)


def _copy_payload(source: Path, release: Path) -> None:
    for relative in _payload_entries(source):
        origin = source / relative
        target = release / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(origin, target)


def _run_command(command: list[str], cwd: Path, env: dict[str, str] | None = None) -> str:
    try:
        result = subprocess.run(
            command,
            cwd=str(cwd),
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
    except OSError as exc:
        raise InstallError(f"cannot run {command[0]}: {exc}") from exc
    if result.returncode != 0:
        output = (result.stdout + result.stderr).strip().splitlines()
        tail = "\n".join(output[-12:])
        raise InstallError(f"command failed ({result.returncode}): {' '.join(command)}\n{tail}")
    return result.stdout


def _user_home() -> Path | None:
    try:
        return Path(pwd.getpwuid(os.getuid()).pw_dir)
    except (KeyError, OSError):
        return None


def _cache_candidates() -> list[Path]:
    candidates: list[Path] = []
    explicit = os.environ.get("UV_CACHE_DIR")
    if explicit:
        candidates.append(Path(explicit).expanduser())
    xdg = os.environ.get("XDG_CACHE_HOME")
    if xdg:
        candidates.append(Path(xdg).expanduser() / "uv")
    candidates.append(Path.home() / ".cache" / "uv")
    real_home = _user_home()
    if real_home:
        candidates.append(real_home / ".cache" / "uv")
    unique: list[Path] = []
    for candidate in candidates:
        if candidate not in unique:
            unique.append(candidate)
    return unique


def _looks_warm(path: Path) -> bool:
    return path.is_dir() and (path / "archive-v0").is_dir()


def _writable_directory(path: Path) -> bool:
    if not path.is_dir() or not os.access(path, os.W_OK):
        return False
    try:
        return not (os.statvfs(path).f_flag & getattr(os, "ST_RDONLY", 1))
    except OSError:
        return False


def _make_writable(path: Path) -> None:
    for base, _dirs, files in os.walk(path):
        for item in [Path(base), *(Path(base) / name for name in files)]:
            if item.is_symlink():
                continue
            mode = item.stat().st_mode
            os.chmod(item, mode | stat.S_IWUSR)


@contextlib.contextmanager
def _uv_cache_env(env: dict[str, str]) -> Generator[dict[str, str]]:
    candidates = _cache_candidates()
    warm = [path for path in candidates if _looks_warm(path)]
    writable = next((path for path in warm if _writable_directory(path)), None)
    if writable is not None:
        env["UV_CACHE_DIR"] = str(writable)
        yield env
        return
    source = warm[0] if warm else next((path for path in candidates if path.is_dir()), None)
    if source is None:
        yield env
        return
    with tempfile.TemporaryDirectory(prefix="agent-kit-uv-cache.") as temporary:
        copy = Path(temporary) / "uv"
        try:
            shutil.copytree(source, copy, symlinks=True)
            _make_writable(copy)
        except OSError as exc:
            raise InstallError(f"cannot prepare writable uv cache from {source}: {exc}") from exc
        env["UV_CACHE_DIR"] = str(copy)
        yield env


def _clone_venv(uv: str, source_venv: Path, release: Path, venv: Path) -> None:
    source_python = source_venv / "bin" / "python"
    _run_command([uv, "venv", "--python", str(source_python), str(venv)], release)
    source_site = next(iter(sorted(source_venv.glob("lib/python*/site-packages"))), None)
    target_site = next(iter(sorted(venv.glob("lib/python*/site-packages"))), None)
    if source_site is None or target_site is None:
        raise InstallError(f"cannot locate site-packages for {source_venv}")
    shutil.copytree(
        source_site,
        target_site,
        symlinks=True,
        dirs_exist_ok=True,
        ignore=shutil.ignore_patterns("*.pth", "__pycache__", "*.pyc"),
    )
    shutil.copytree(
        release / "agentkit",
        target_site / "agentkit",
        symlinks=True,
        dirs_exist_ok=True,
        ignore=shutil.ignore_patterns("__pycache__", "*.pyc"),
    )


def _sync_release(uv: str, release: Path, venv_from: str | None, offline: bool) -> None:
    env = dict(os.environ)
    venv = release / "venv"
    env["UV_PROJECT_ENVIRONMENT"] = str(venv)
    if venv_from or offline:
        source = Path(venv_from).expanduser() if venv_from else None
        if source is not None and not any(_looks_warm(path) for path in _cache_candidates()):
            _clone_venv(uv, source, release, venv)
            return
        command = [uv, "sync", "--offline", "--frozen", "--no-dev", "--no-editable"]
        source_python = source / "bin" / "python" if source is not None else None
        if source_python and source_python.exists():
            command += ["--python", str(source_python)]
        with _uv_cache_env(env) as prepared:
            _run_command(command, release, prepared)
        return
    _run_command([uv, "venv", "--python", "3.12", str(venv)], release, env)
    _run_command([uv, "sync", "--frozen", "--no-dev", "--no-editable"], release, env)


def _smoke_release(release: Path) -> None:
    python = release / "venv" / "bin" / "python"
    if not python.is_file():
        raise InstallError(f"release venv missing: {python}")
    _run_command([str(python), "-m", "agentkit.cli", "agent-kit", "--version"], release)
    _run_command(
        [str(python), "-c", "import filelock, pathspec, psutil, pydantic, tomlkit"],
        release,
    )


def _write_complete(release: Path, release_name: str) -> None:
    marker = release / ".complete"
    temporary = release / f".complete.tmp.{os.getpid()}"
    temporary.write_text(release_name + "\n", encoding="utf-8")
    os.replace(temporary, marker)


def build_release(options: InstallOptions, release_name: str) -> Path:
    source, root = options.source, options.root
    releases = root / "releases"
    releases.mkdir(parents=True, exist_ok=True)
    release = releases / release_name
    python = release / "venv" / "bin" / "python"
    if (release / ".complete").is_file() and python.is_file():
        return release
    if release.is_symlink() or release.is_file():
        release.unlink()
    elif release.exists():
        shutil.rmtree(release)
    release.mkdir(parents=True)
    _copy_payload(source, release)
    _sync_release(options.uv, release, options.venv_from, options.offline)
    _smoke_release(release)
    _write_complete(release, release_name)
    return release


def current_release(root: Path) -> str | None:
    link = root / "current"
    if not link.is_symlink():
        return None
    target = os.readlink(link)
    name = Path(target).name
    return name or None


def read_previous(root: Path) -> str | None:
    try:
        value = (root / ".previous").read_text(encoding="utf-8").strip()
    except OSError:
        return None
    return value or None


def write_previous(root: Path, release_name: str | None) -> None:
    path = root / ".previous"
    if release_name:
        path.write_text(release_name + "\n", encoding="utf-8")
        return
    with contextlib.suppress(FileNotFoundError):
        path.unlink()


def switch_current(root: Path, release_name: str, record_previous: bool = True) -> str | None:
    root.mkdir(parents=True, exist_ok=True)
    old = current_release(root)
    if old == release_name:
        return old
    if record_previous and old:
        write_previous(root, old)
    temporary = root / f".current.{os.getpid()}.{uuid.uuid4().hex}"
    os.symlink(f"releases/{release_name}", temporary)
    link = root / "current"
    try:
        if link.exists() and not link.is_symlink():
            raise InstallError(f"current is not a symlink: {link}")
        os.replace(temporary, link)
    finally:
        if temporary.is_symlink() or temporary.exists():
            temporary.unlink(missing_ok=True)
    return old


def complete_releases(root: Path) -> list[Path]:
    releases = root / "releases"
    if not releases.is_dir():
        return []
    return [path for path in releases.iterdir() if path.is_dir() and (path / ".complete").is_file()]


def resolve_release(root: Path, requested: str) -> str:
    if not re.fullmatch(r"[A-Za-z0-9._-]+", requested) or requested in (".", ".."):
        raise InstallError(f"invalid release: {requested}")
    releases = root / "releases"
    exact = releases / requested
    if exact.is_dir() and (exact / ".complete").is_file():
        return requested
    matches = (
        sorted(path.name for path in releases.glob(f"{requested}*") if path.is_dir() and (path / ".complete").is_file())
        if releases.is_dir()
        else []
    )
    if len(matches) == 1:
        return matches[0]
    if len(matches) > 1:
        raise InstallError(f"ambiguous release {requested}: {', '.join(matches)}")
    raise InstallError(f"unknown release: {requested}")


def refresh_compat(root: Path, release: Path) -> None:
    _refresh_tree(release / "lib", root / "lib", executable=True)
    _refresh_tree(release / "share", root / "share")
    _refresh_tree(release / "hooks", root / "hooks")
    fake = release / "test" / "fake_agent.sh"
    if fake.is_file():
        _copy_file(fake, root / "test" / "fake_agent.sh")
    user_doc = release / "USER.md"
    if user_doc.is_file():
        _copy_file(user_doc, root / "USER.md")
    _replace_tree(release / "agentkit", root / "agentkit")


def _write_wrapper(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    if not path.is_symlink() and path.is_file() and os.access(path, os.X_OK):
        try:
            if path.read_text(encoding="utf-8") == content:
                return
        except OSError:
            pass
    fd, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(content)
        os.chmod(temporary, 0o755)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def write_wrappers(bin_dir: Path, root: Path) -> None:
    for name, content in render_wrappers(str(root)).items():
        _write_wrapper(bin_dir / name, content)


def install_commands(bin_dir: Path, release: Path) -> None:
    root = release.parent.parent if release.parent.name == "releases" else release
    missing = missing_commands(release / "bin")
    if missing:
        raise InstallError(f"commands missing from registry: {', '.join(missing)}")
    write_wrappers(bin_dir, root)


def _as_dict(value: object) -> dict[str, object] | None:
    return cast(dict[str, object], value) if isinstance(value, dict) else None


def _extension_version(source: Path) -> str:
    try:
        raw = json.loads((source / "extension" / "package.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return "0.0.0"
    data = _as_dict(raw)
    version = data.get("version") if data else None
    return version if isinstance(version, str) and version else "0.0.0"


def _remove_path(path: Path) -> None:
    if path.is_symlink() or path.is_file():
        path.unlink()
    elif path.exists():
        shutil.rmtree(path)


def prune_releases(
    root: Path,
    *,
    runs_dir: str | Path | None = None,
    now: float | None = None,
) -> list[str]:
    """Delete unpinned releases; keep current, .previous, live pins and releases younger than 10 minutes."""
    releases = root / "releases"
    if not releases.is_dir():
        return []
    keep = set(release_pins.live_releases(runs_dir))
    current = current_release(root)
    if current:
        keep.add(current)
    previous = read_previous(root)
    if previous:
        keep.add(previous)
    moment = time.time() if now is None else now
    pruned: list[str] = []
    for path in sorted(releases.iterdir()):
        if path.name in keep or not path.is_dir():
            continue
        try:
            if moment - path.stat().st_mtime < PRUNE_MIN_AGE_SECONDS:
                continue
            _remove_path(path)
        except OSError:
            continue
        pruned.append(path.name)
        print(f"pruned release {path.name}")
    return pruned


def _link_skill(source: Path, link: Path, name: str) -> None:
    target = source / "skill" / name
    link.parent.mkdir(parents=True, exist_ok=True)
    if link.is_symlink() or link.is_file():
        link.unlink()
    elif link.is_dir():
        print(f"skill kept: {link} is a directory, not a link; not replaced", file=sys.stderr)
        return
    os.symlink(str(target), str(link))


def install_extension_and_skills(source: Path, home: Path) -> None:
    extension = source / "extension"
    if extension.is_dir():
        version = _extension_version(source)
        for base in (
            home / ".vscode" / "extensions",
            home / ".cursor" / "extensions",
            home / ".vscode-server" / "extensions",
            home / ".cursor-server" / "extensions",
        ):
            if not base.is_dir():
                continue
            _remove_path(base / "local.agent-monitor-0.1.0")
            target = base / f"local.agent-monitor-{version}"
            _remove_path(target)
            target.mkdir(parents=True)
            shutil.copytree(extension, target, dirs_exist_ok=True)
            print(f"installed {target}")
    skills = ("agent-orchestration", "pm-core")
    for name in skills:
        link = home / ".claude" / "skills" / name
        _link_skill(source, link, name)
        print(f"skill linked: ~/.claude/skills/{name}")
    configured = os.environ.get("CODEX_HOME")
    codex_home = Path(configured).expanduser() if configured else home / ".codex"
    for name in skills:
        link = codex_home / "skills" / name
        _link_skill(source, link, name)
        print(f"skill linked: {codex_home}/skills/{name}")


def parse_args(argv: list[str]) -> InstallOptions:
    source = Path(__file__).resolve().parents[2]
    uv = "uv"
    venv_from: str | None = None
    offline = False
    index = 0
    while index < len(argv):
        argument = argv[index]
        if argument == "--offline":
            offline = True
            index += 1
            continue
        if argument in ("--source", "--uv", "--venv-from") and index + 1 < len(argv):
            value = argv[index + 1]
            if argument == "--source":
                source = Path(value)
            elif argument == "--uv":
                uv = value
            else:
                venv_from = str(Path(value).expanduser().resolve())
            index += 2
        else:
            raise InstallError(f"unknown argument: {argument}")
    source = source.expanduser().resolve()
    if not (source / "agentkit").is_dir():
        raise InstallError(f"source is not an agent-kit checkout: {source}")
    if not (source / "uv.lock").is_file():
        raise InstallError(f"missing uv.lock in {source}")
    root = default_root()
    home = default_home()
    return InstallOptions(
        source=source,
        root=root,
        home=home,
        bin_dir=default_bin_dir(home),
        uv=uv,
        venv_from=venv_from,
        offline=offline,
    )


def install(options: InstallOptions) -> str:
    release_name = release_id_for(options.source)
    release = build_release(options, release_name)
    switch_current(options.root, release_name)
    refresh_compat(options.root, release)
    install_commands(options.bin_dir, release)
    (options.root / "source").write_text(str(options.source) + "\n", encoding="utf-8")
    install_extension_and_skills(options.source, options.home)
    prune_releases(options.root)
    print(f"installed {release_name} at {release}")
    print(f"current -> releases/{release_name}")
    print(f"commands in {options.bin_dir}")
    return release_name


def main(argv: list[str]) -> int:
    try:
        options = parse_args(argv)
        install(options)
    except InstallError as exc:
        print(f"agent-kit install: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

"""Per-repo user settings in ``~/.config/agent-kit/repos.toml``: where a repo's private PM state lives.

The file is keyed by the ``origin`` remote URL, so a public repo never has to carry the path::

    ["git@github.com:owner/repo.git"]
    pm.pm_dir = "~/hub/repo"
"""

from __future__ import annotations

import os
import subprocess
import tomllib
from typing import Any, cast

KEYS = ("pm_dir", "briefs_dir")


def apply(values: dict[str, Any], root: str, error: type[Exception]) -> None:
    """Overwrite ``pm.pm_dir``/``pm.briefs_dir`` in ``values`` with the entry for the origin URL of ``root``.

    These two keys take precedence over ``.agent-kit.toml``; a repo without ``origin`` matches no entry.

    Args:
        values: effective config values, still unresolved.
        root: repository or workspace root.
        error: exception class raised for a malformed file.

    Raises:
        Exception: ``error``, naming the file, for unreadable TOML, unknown keys or relative paths.
    """
    # AGENT_KIT_REPOS overrides the location so test suites never read the host file.
    path = os.environ.get("AGENT_KIT_REPOS") or os.path.expanduser("~/.config/agent-kit/repos.toml")
    try:
        with open(path, "rb") as handle:
            entries = tomllib.load(handle)
    except (OSError, ValueError) as exc:
        raise error(f"{path}: {exc}") from exc
    # Validate every entry, not only the matching one, so a typo never silently falls back to in-repo PM state.
    for url, entry in entries.items():
        table: Any = cast("dict[str, Any]", entry) if isinstance(entry, dict) else {}
        pm: Any = table.get("pm")
        if set(table) != {"pm"} or not isinstance(pm, dict):
            raise error(f'{path}: "{url}": only pm.pm_dir and pm.briefs_dir are allowed')
        for key, value in cast("dict[str, object]", pm).items():
            if key not in KEYS:
                raise error(f'{path}: "{url}": unknown key pm.{key}; only pm.pm_dir and pm.briefs_dir are allowed')
            if not isinstance(value, str) or not os.path.isabs(os.path.expanduser(value)):
                raise error(f'{path}: "{url}": pm.{key}: expected an absolute or ~/ path (got {value!r})')
    origin = subprocess.run(
        ["git", "-C", root, "remote", "get-url", "origin"], capture_output=True, text=True, check=False
    )
    if origin.returncode:
        return
    for key, value in entries.get(origin.stdout.strip(), {}).get("pm", {}).items():
        values["pm." + key] = os.path.expanduser(value)

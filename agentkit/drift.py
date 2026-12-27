"""Compare the installed agent-kit copy (install.sh targets) with its source checkout.

CLI: python3 -m agentkit.drift {doctor|orient} [--source DIR] [--bin DIR] [--share DIR]
Drift = a checkout file that is missing, differs or is unreadable in the install; extra installed files are ignored.
"""
import argparse
import os
import sys
from collections.abc import Iterator

from agentkit.cli.registry import find_command, render_wrapper

AREAS = ("bin", "lib", "agentkit", "share", "hooks", "USER.md")


def _walk(root: str) -> Iterator[str]:
    for base, dirs, files in os.walk(root):
        dirs.sort()
        for name in sorted(files):
            yield os.path.relpath(os.path.join(base, name), root)


def _wanted(area: str, rel: str) -> bool:
    name = os.path.basename(rel)
    if area == "bin":
        return name.startswith("agent-") and os.sep not in rel
    if area in ("lib", "hooks"):
        return os.sep not in rel and name.endswith((".py", ".sh"))
    if area == "agentkit":
        return name.endswith(".py") and not rel.startswith("tests" + os.sep)
    return True


def read_source(share_dir: str) -> str:
    """Checkout path from AGENT_KIT_SOURCE or <share_dir>/source; '' when unknown."""
    src = os.environ.get("AGENT_KIT_SOURCE", "")
    if src:
        return src
    try:
        with open(os.path.join(share_dir, "source")) as f:
            return f.readline().strip()
    except OSError:
        return ""


def _layout(source: str, bin_dir: str, share_dir: str) -> dict[str, tuple[str, str]]:
    """area -> (source dir, installed dir) for directory areas."""
    return {
        "bin": (os.path.join(source, "bin"), bin_dir),
        "lib": (os.path.join(source, "lib"), os.path.join(share_dir, "lib")),
        "agentkit": (os.path.join(source, "agentkit"), os.path.join(share_dir, "agentkit")),
        "share": (os.path.join(source, "share"), os.path.join(share_dir, "share")),
        "hooks": (os.path.join(source, "hooks"), os.path.join(share_dir, "hooks")),
    }


def _compare(src: str, dst: str) -> str:
    if not os.path.isfile(dst):
        return "missing"
    try:
        with open(src, "rb") as a, open(dst, "rb") as b:
            return "" if a.read() == b.read() else "differs"
    except OSError:
        return "unreadable"


def _compare_wrapper(command_name: str, src: str, dst: str, root: str) -> str:
    """Compare an installed bin/ entry with the wrapper rendered by the registry."""
    command = find_command(command_name)
    if command is None:
        return _compare(src, dst)
    if not os.path.isfile(dst):
        return "missing"
    try:
        with open(dst, encoding="utf-8") as wrapper:
            return "" if wrapper.read() == render_wrapper(command, root) else "differs"
    except OSError:
        return "unreadable"


def check(source: str, bin_dir: str, share_dir: str) -> dict[str, list[tuple[str, str]]]:
    """Return {area: [(relpath, status)]} for every area; empty lists mean clean."""
    result: dict[str, list[tuple[str, str]]] = {a: [] for a in AREAS}
    for area, (sdir, idir) in _layout(source, bin_dir, share_dir).items():
        if not os.path.isdir(sdir):
            continue
        for rel in _walk(sdir):
            if _wanted(area, rel):
                src, dst = os.path.join(sdir, rel), os.path.join(idir, rel)
                if area == "bin":
                    status = _compare_wrapper(os.path.basename(rel), src, dst, share_dir)
                else:
                    status = _compare(src, dst)
                if status:
                    result[area].append((rel, status))
    user = os.path.join(source, "USER.md")
    if os.path.isfile(user):
        status = _compare(user, os.path.join(share_dir, "USER.md"))
        if status:
            result["USER.md"].append(("USER.md", status))
    return result


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(prog="agentkit.drift")
    p.add_argument("mode", choices=("doctor", "orient"))
    p.add_argument("--source", default="")
    p.add_argument("--bin", default=os.environ.get("AGENT_KIT_BIN_DIR") or os.path.expanduser("~/.local/bin"))
    default_share = os.environ.get("AGENT_KIT_HOME") or os.path.expanduser("~/.local/share/agent-kit")
    p.add_argument("--share", default=default_share)
    p.add_argument("--verbose", action="store_true", help="doctor: also list drifted files")
    a = p.parse_args(argv)
    source = a.source or read_source(a.share)
    if a.mode == "orient":
        if not source or not os.path.isdir(source):
            return 0
    elif os.environ.get("AGENT_KIT_SOURCE"):
        source = os.environ["AGENT_KIT_SOURCE"]
    if a.mode == "doctor" and not (source and os.access(source, os.R_OK | os.X_OK) and os.path.isdir(source)):
        print("WARN installed source copy %s missing or unreadable — re-run install.sh" % (source or "(unknown)"))
        return 0
    res = check(source, a.bin, a.share)
    if a.mode == "orient":
        areas = [k for k in AREAS if res[k]]
        n = sum(len(res[k]) for k in areas)
        if n:
            print("install drift: %d files (%s); re-run install.sh" % (n, ", ".join(areas)))
        return 0
    for area in AREAS:
        items = res[area]
        if not items:
            print("ok installed %s matches checkout" % area)
        elif area == "USER.md":
            print("WARN installed USER.md %s — re-run install.sh" % items[0][1])
        else:
            print("WARN installed %s copies (%d files) differ — re-run install.sh" % (area, len(items)))
        if a.verbose:
            for rel, status in items:
                print("  %s/%s %s" % (area, rel, status))
    return 0


if __name__ == "__main__":
    sys.exit(main())

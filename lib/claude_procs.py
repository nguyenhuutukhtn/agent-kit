#!/usr/bin/env python3
"""Small, dependency-free helpers for finding and reaping Claude processes."""

import argparse
import os
import re
import signal
import subprocess
import sys
import time


def _processes():
    try:
        out = subprocess.check_output(
            ["ps", "-axo", "pid=,ppid=,etime=,command="],
            stderr=subprocess.DEVNULL,
            text=True,
        )
    except Exception:
        return {}
    result = {}
    for line in out.splitlines():
        match = re.match(r"\s*(\d+)\s+(\d+)\s+(\S+)\s+(.*)\Z", line)
        if not match:
            continue
        pid, ppid = int(match.group(1)), int(match.group(2))
        result[pid] = {
            "pid": pid,
            "ppid": ppid,
            "elapsed": match.group(3),
            "command": match.group(4),
        }
    return result


def _argv0(command):
    return command.split(None, 1)[0] if command.split(None, 1) else ""


def _is_claude(proc):
    return os.path.basename(_argv0(proc["command"])) == "claude"


def _cwd(pid):
    if sys.platform.startswith("linux"):
        try:
            return os.path.realpath(os.readlink("/proc/%d/cwd" % pid))
        except OSError:
            return None
    try:
        out = subprocess.check_output(
            ["lsof", "-a", "-d", "cwd", "-Fn", "-p", str(pid)],
            stderr=subprocess.DEVNULL,
            text=True,
        )
    except Exception:
        return None
    for line in out.splitlines():
        if line.startswith("n"):
            return os.path.realpath(line[1:])
    return None


def _inside(path, root):
    try:
        return os.path.commonpath((path, root)) == root
    except ValueError:
        return False


def count(cwd):
    root = os.path.realpath(cwd)
    for proc in sorted(_processes().values(), key=lambda item: item["pid"]):
        if not _is_claude(proc):
            continue
        actual = _cwd(proc["pid"])
        if actual is not None and _inside(actual, root):
            print("%d %s %s" % (proc["pid"], proc["elapsed"], actual))


def _ancestor_pids(pid, processes):
    ancestors = set()
    current = pid
    for _ in range(4):
        proc = processes.get(current)
        if proc is None:
            break
        ancestors.add(current)
        if _is_claude(proc):
            return current, ancestors
        parent = proc["ppid"]
        if parent == current:
            break
        current = parent
    return None, ancestors


def _descendants(root, children):
    found = []
    stack = list(children.get(root, ()))
    while stack:
        pid = stack.pop()
        found.append(pid)
        stack.extend(children.get(pid, ()))
    return found


def reap(pid):
    processes = _processes()
    try:
        hook_pid = int(pid)
    except (TypeError, ValueError):
        return
    claude, hook_ancestors = _ancestor_pids(hook_pid, processes)
    children = {}
    for proc in processes.values():
        children.setdefault(proc["ppid"], []).append(proc["pid"])
    if claude is None:
        return
    roots = []
    for child in children.get(claude, ()):
        proc = processes.get(child)
        if proc is None or "/.claude/shell-snapshots/snapshot-" not in proc["command"]:
            continue
        if child in hook_ancestors:
            continue
        roots.append(child)
    if not roots:
        return

    kill_order = []
    for root in roots:
        descendants = _descendants(root, children)
        kill_order.extend(reversed(descendants))
        kill_order.append(root)
    for target in kill_order:
        try:
            os.kill(target, signal.SIGTERM)
        except OSError:
            pass

    deadline = time.monotonic() + 1.0
    survivors = set(kill_order)
    while survivors and time.monotonic() < deadline:
        survivors = {target for target in survivors if _still_alive(target)}
        if survivors:
            time.sleep(0.02)
    for target in survivors:
        try:
            os.kill(target, signal.SIGKILL)
        except OSError:
            pass
    for root in roots:
        print("%d %s" % (root, processes[root]["command"][:120]))


def _still_alive(pid):
    if sys.platform.startswith("linux"):
        try:
            with open("/proc/%d/stat" % pid) as stream:
                fields = stream.read().split()
            if len(fields) > 2 and fields[2] == "Z":
                return False
        except OSError:
            return False
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="action", required=True)
    reap_parser = sub.add_parser("reap")
    reap_parser.add_argument("--pid", required=True)
    count_parser = sub.add_parser("count")
    count_parser.add_argument("--cwd", required=True)
    args = parser.parse_args()
    if args.action == "reap":
        reap(args.pid)
    else:
        count(args.cwd)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception:
        raise SystemExit(0)

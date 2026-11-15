#!/usr/bin/env python3
"""Dependency-free Claude process discovery and safe session-shell reaping."""

import argparse
import errno
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import runstatus  # noqa: E402  (lib/ may not be on sys.path when loaded by file location)

WORKER_NAMES = {
    "agent-run", "agent-codex", "agent-deepseek", "agent-qwen", "agent-glm", "agent-agy", "agent-claude",
    "codex", "deepcode", "qwen", "agy",
}


def _linux_start(pid):
    try:
        with open("/proc/%d/stat" % pid) as stream:
            line = stream.read()
        tail = line.rsplit(")", 1)[1].split()
        fingerprint = tail[19]
        with open("/proc/stat") as stream:
            boot = next((float(x.split()[1]) for x in stream if x.startswith("btime ")), None)
        clk = os.sysconf(os.sysconf_names["SC_CLK_TCK"])
        epoch = None if boot is None else boot + float(fingerprint) / clk
        return fingerprint, epoch
    except (OSError, StopIteration, IndexError, KeyError, ValueError, TypeError):
        return None


def _start_info(pid):
    if sys.platform.startswith("linux"):
        return _linux_start(pid)
    try:
        out = subprocess.check_output(["ps", "-o", "lstart=", "-p", str(pid)], stderr=subprocess.DEVNULL, text=True, env=dict(os.environ, LC_ALL="C", LC_TIME="C")).strip()
        if not out:
            return None
        stamp = time.strptime(out)
        return out, float(time.mktime(stamp))
    except (OSError, subprocess.SubprocessError, ValueError):
        return None


def _processes():
    try:
        out = subprocess.check_output(
            ["ps", "-axo", "pid=,ppid=,etime=,command="],
            stderr=subprocess.DEVNULL,
            text=True,
            env=dict(os.environ, LC_ALL="C", LC_TIME="C"),
        )
    except (OSError, subprocess.SubprocessError):
        return None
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


def _argv(command):
    try:
        return shlex.split(command)
    except ValueError:
        return command.split()


def _basename(value):
    return os.path.basename(value.rstrip("/"))


def _is_claude(proc):
    argv = _argv(proc["command"])
    if not argv:
        return False
    return _basename(argv[0]) == "claude" or (
        _basename(argv[0]) == "node" and len(argv) > 1 and _basename(argv[1]) == "claude"
    )


def _is_worker(proc):
    argv = _argv(proc["command"])
    return any(_basename(arg) in WORKER_NAMES for arg in argv[:2])


def _cwd(pid):
    if sys.platform.startswith("linux"):
        try:
            return os.path.realpath(os.readlink("/proc/%d/cwd" % pid))
        except OSError:
            return None
    lsof = shutil.which("lsof") or "/usr/sbin/lsof"
    try:
        out = subprocess.check_output([lsof, "-a", "-d", "cwd", "-Fn", "-p", str(pid)], stderr=subprocess.DEVNULL, text=True)
    except (OSError, subprocess.SubprocessError):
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
    processes = _processes()
    if processes is None:
        return 3
    seen = readable = 0
    for proc in sorted(processes.values(), key=lambda item: item["pid"]):
        if not _is_claude(proc):
            continue
        seen += 1
        actual = _cwd(proc["pid"])
        if actual is None:
            continue
        readable += 1
        if _inside(actual, root):
            print("%d %s %s" % (proc["pid"], proc["elapsed"], actual))
    return 3 if seen and not readable else 0


def _ancestor_pids(pid, processes):
    ancestors = set()
    current = pid
    for _ in range(9):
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


def _descendants(root, children, processes, protected):
    found = []
    stack = list(children.get(root, ()))
    try:
        root_group = os.getpgid(root)
    except OSError:
        return found
    while stack:
        pid = stack.pop()
        proc = processes.get(pid)
        if proc is None:
            continue
        try:
            different_group = os.getpgid(pid) != root_group
        except OSError:
            different_group = True
        if different_group or _is_worker(proc) or pid in protected:
            continue
        found.append(pid)
        stack.extend(children.get(pid, ()))
    return found


def _running_pids(directory):
    result = set()
    try:
        names = os.listdir(directory)
    except OSError:
        return result
    for name in names:
        if not name.endswith(".run.json"):
            continue
        try:
            with open(os.path.join(directory, name)) as stream:
                item = json.load(stream)
            if runstatus.derive(item) != "running":
                continue
            for key in ("pid", "runner"):
                try:
                    result.add(int(item[key]))
                except (KeyError, TypeError, ValueError):
                    pass
        except (OSError, ValueError, TypeError):
            pass
    return result


def _same_start(pid, expected):
    current = _start_info(pid)
    return expected is not None and current is not None and current[0] == expected[0]


def _still_alive(pid):
    if sys.platform.startswith("linux"):
        try:
            with open("/proc/%d/stat" % pid) as stream:
                state = stream.read().rsplit(")", 1)[1].split()[0]
            if state == "Z":
                return False
        except OSError as exc:
            return exc.errno not in (errno.ENOENT, errno.ESRCH)
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def _signal_if_same(target, signum, fingerprints):
    expected = fingerprints.get(target)
    if not _same_start(target, expected):
        return False
    try:
        os.kill(target, signum)
        return True
    except OSError:
        return False


def _reap(pid, not_before=None):
    processes = _processes()
    if processes is None:
        print("NOPROC")
        return
    try:
        hook_pid = int(pid)
    except (TypeError, ValueError):
        print("NOCLAUDE")
        return
    if hook_pid not in processes:
        return
    claude, hook_ancestors = _ancestor_pids(hook_pid, processes)
    if claude is None or claude not in processes:
        print("NOCLAUDE")
        return
    baseline = not_before
    starts = {}
    def start_info(target):
        if target not in starts:
            starts[target] = _start_info(target)
        return starts[target]
    if baseline is None:
        hook_start = start_info(hook_pid)
        baseline = time.time() if hook_start is None else hook_start[1]
    children = {}
    for proc in processes.values():
        children.setdefault(proc["ppid"], []).append(proc["pid"])
    protected = _running_pids(os.environ.get("AGENT_RUNS_DIR", os.path.expanduser("~/.agent-runs")))
    roots = []
    for child in children.get(claude, ()):
        proc = processes.get(child)
        if proc is None or "/.claude/shell-snapshots/snapshot-" not in proc["command"]:
            continue
        if child in hook_ancestors:
            continue
        root_start = start_info(child)
        if root_start is None:
            print("%d NOSTART %s" % (child, proc["command"][:120]))
            continue
        if baseline is not None and root_start[1] > baseline:
            continue
        roots.append(child)
    if not roots:
        return

    kill_order = []
    fingerprints = {}
    for root in roots:
        fingerprints[root] = start_info(root)
        descendants = _descendants(root, children, processes, protected)
        for target in descendants:
            fingerprints[target] = start_info(target)
        kill_order.extend(reversed(descendants))
        kill_order.append(root)
    for target in kill_order:
        _signal_if_same(target, signal.SIGTERM, fingerprints)

    deadline = time.monotonic() + 2.0
    survivors = set(kill_order)
    while survivors and time.monotonic() < deadline:
        survivors = {target for target in survivors if _still_alive(target)}
        if survivors:
            time.sleep(0.02)
    for target in list(survivors):
        _signal_if_same(target, signal.SIGKILL, fingerprints)
    for root in roots:
        command = processes[root]["command"][:120]
        if _still_alive(root):
            print("%d FAILED %s" % (root, command))
        else:
            print("%d %s" % (root, command))


def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="action", required=True)
    reap_parser = sub.add_parser("reap")
    reap_parser.add_argument("--pid", required=True)
    reap_parser.add_argument("--not-before", type=float)
    count_parser = sub.add_parser("count")
    count_parser.add_argument("--cwd", required=True)
    args = parser.parse_args()
    if args.action == "reap":
        _reap(args.pid, args.not_before)
        return 0
    return count(args.cwd)


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception:
        raise SystemExit(0)

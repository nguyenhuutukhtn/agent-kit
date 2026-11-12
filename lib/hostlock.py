#!/usr/bin/env python3
"""Serialize host-wide commands with a labelled advisory lock."""
import fcntl
import os
import re
import subprocess
import sys


def main(args):
    if len(args) < 4 or args[0] != 'run' or not re.fullmatch(r'[A-Za-z0-9._-]+', args[1]) or args[2] != '--':
        print('usage: hostlock.py run NAME -- COMMAND...', file=sys.stderr)
        return 2
    name = args[1]
    directory = os.path.join(os.environ.get('AGENT_RUNS_DIR') or os.path.expanduser('~/.agent-runs'), 'locks')
    os.makedirs(directory, exist_ok=True)
    if os.path.islink(directory):
        print('hostlock: locks directory must not be a symlink', file=sys.stderr)
        return 2
    path = os.path.join(directory, name + '.lock')
    fd = os.open(path, os.O_RDWR | os.O_CREAT | getattr(os, 'O_NOFOLLOW', 0), 0o600)
    with os.fdopen(fd, 'r+') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            holder = lock.read().strip().split()
            label, pid = (holder + ['?', '?'])[:2]
            print(f'hostlock: waiting for {name} (held by {label} pid {pid})', file=sys.stderr, flush=True)
            fcntl.flock(lock, fcntl.LOCK_EX)
        lock.seek(0)
        lock.truncate()
        lock.write(f"{os.environ.get('AGENT_HOSTLOCK_LABEL', '-')} {os.getpid()}\n")
        lock.flush()
        try:
            result = subprocess.run(args[3:]).returncode
            return 128 - result if result < 0 else result
        except OSError as exc:
            print(f'hostlock: {exc}', file=sys.stderr)
            return 127


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))

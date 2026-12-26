#!/usr/bin/env python3
"""Serialize host-wide commands with a labelled advisory lock.

Waiters queue by ticket. Class "other" goes before class "selftest" (agent-kit's own checks); a selftest
waiter older than AGENT_HOSTLOCK_STARVE_SECONDS (default 1800) takes its normal FIFO turn. With
AGENT_HOSTLOCK_MAX_WAIT seconds set, a longer wait exits 75. AGENT_HOSTLOCK_STATUS names a file that gets
"<waited seconds, decimal> <previous holder label>" once the lock is held.
"""
import fcntl
import os
import re
import subprocess
import sys
import time
from urllib.parse import quote

POLL = 0.1
WAIT_CAP_EXIT = 75


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except OSError:
        pass
    return True


def tickets(queue):
    found = []
    for entry in os.listdir(queue):
        match = re.fullmatch(r'(\d+)-(\d+)-(selftest|other)', entry)
        if not match:
            continue
        stamp, pid = int(match[1]), int(match[2])
        if not alive(pid):
            try:
                os.unlink(os.path.join(queue, entry))
            except OSError:
                pass
            continue
        found.append((stamp, entry, match[3]))
    return found


def my_turn(queue, mine, starve_ns):
    now = time.time_ns()
    ranked = sorted((1 if kind == 'selftest' and now - stamp < starve_ns else 0, stamp, entry)
                    for stamp, entry, kind in tickets(queue))
    return not ranked or ranked[0][2] == mine


def number(name, default):
    try:
        return float(os.environ.get(name) or default)
    except ValueError:
        return float(default)


def child_env(held):
    env = {k: v for k, v in os.environ.items() if k not in ('AGENT_HOSTLOCK_STATUS', 'AGENT_HOSTLOCK_MAX_WAIT', 'AGENT_HOSTLOCK_PARENT')}
    env['AGENT_HOSTLOCK_HELD'] = ':'.join(held)
    return env


def run_child(command, env):
    result = subprocess.run(command, env=env).returncode
    return 128 - result if result < 0 else result


def main(args):
    if len(args) < 4 or args[0] != 'run' or not re.fullmatch(r'[A-Za-z0-9._-]+', args[1]) or args[2] != '--':
        print('usage: hostlock.py run NAME -- COMMAND...', file=sys.stderr)
        return 2
    # The expected parent is fixed by the launcher (AGENT_HOSTLOCK_PARENT) or, failing that, read first thing here.
    parent = int(number('AGENT_HOSTLOCK_PARENT', os.getppid()))
    name = args[1]
    held = [h for h in os.environ.get('AGENT_HOSTLOCK_HELD', '').split(':') if h]
    configured = os.path.join(os.environ.get('AGENT_RUNS_DIR') or os.path.expanduser('~/.agent-runs'), 'locks')
    directory = os.path.realpath(configured)
    default_directory = os.path.realpath(os.path.join(os.path.expanduser('~/.agent-runs'), 'locks'))
    entry = name + '@' + quote(directory, safe='/')
    # Older hostlock versions recorded a bare name; that only identifies the default lock directory.
    if entry in held or (directory == default_directory and name in held):
        try:
            return run_child(args[3:], child_env(held))
        except OSError as exc:
            print(f'hostlock: {exc}', file=sys.stderr)
            return 127
    os.makedirs(configured, exist_ok=True)
    if os.path.islink(configured):
        print('hostlock: locks directory must not be a symlink', file=sys.stderr)
        return 2
    queue = os.path.join(directory, name + '.queue')
    os.makedirs(queue, exist_ok=True)
    kind = 'selftest' if os.environ.get('AGENT_HOSTLOCK_CLASS') == 'selftest' else 'other'
    starve_ns = int(number('AGENT_HOSTLOCK_STARVE_SECONDS', 1800) * 1e9)
    max_wait = number('AGENT_HOSTLOCK_MAX_WAIT', 0)
    path = os.path.join(directory, name + '.lock')
    fd = os.open(path, os.O_RDWR | os.O_CREAT | getattr(os, 'O_NOFOLLOW', 0), 0o600)
    gate = os.open(os.path.join(directory, name + '.gate'), os.O_RDWR | os.O_CREAT | getattr(os, 'O_NOFOLLOW', 0), 0o600)
    # The gate makes "enqueue" and "check my turn + take the lock" atomic against other waiters.
    fcntl.flock(gate, fcntl.LOCK_EX)
    ticket = f'{time.time_ns():020d}-{os.getpid()}-{kind}'
    ticket_path = os.path.join(queue, ticket)
    open(ticket_path, 'w').close()
    fcntl.flock(gate, fcntl.LOCK_UN)
    start = time.monotonic()
    announced = False
    try:
        with os.fdopen(fd, 'r+') as lock:
            while True:
                lock.seek(0)
                holder = lock.read().strip().split()
                label, pid = (holder + ['?', '?'])[:2]
                if max_wait and time.monotonic() - start > max_wait:
                    print(f'hostlock: wait cap exceeded for {name} (held by {label} pid {pid})', file=sys.stderr, flush=True)
                    status = os.environ.get('AGENT_HOSTLOCK_STATUS')
                    if status:
                        try:
                            with open(status + '.tmp', 'w') as out:
                                out.write(f'{time.monotonic() - start:.3f} {label} cap\n')
                            os.replace(status + '.tmp', status)
                        except OSError:
                            pass
                    return WAIT_CAP_EXIT
                if os.getppid() != parent:
                    print(f'hostlock: parent exited while waiting for {name}', file=sys.stderr, flush=True)
                    return 143
                fcntl.flock(gate, fcntl.LOCK_EX)
                try:
                    if my_turn(queue, ticket, starve_ns):
                        try:
                            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                            break
                        except BlockingIOError:
                            pass
                finally:
                    fcntl.flock(gate, fcntl.LOCK_UN)
                if not announced:
                    print(f'hostlock: waiting for {name} (held by {label} pid {pid})', file=sys.stderr, flush=True)
                    announced = True
                time.sleep(POLL)
            if os.getppid() != parent:
                print(f'hostlock: parent exited before {name} was acquired', file=sys.stderr, flush=True)
                return 143
            lock.seek(0)
            previous = (lock.read().strip().split() + ['-'])[0]
            waited = time.monotonic() - start
            if announced:
                print(f'hostlock: acquired {name} after {int(waited)}s (was held by {previous})', file=sys.stderr, flush=True)
            status = os.environ.get('AGENT_HOSTLOCK_STATUS')
            if status:
                with open(status + '.tmp', 'w') as out:
                    out.write(f'{waited:.3f} {previous if announced else "-"}\n')
                os.replace(status + '.tmp', status)
            lock.seek(0)
            lock.truncate()
            lock.write(f"{os.environ.get('AGENT_HOSTLOCK_LABEL', '-')} {os.getpid()}\n")
            lock.flush()
            try:
                os.unlink(ticket_path)
            except OSError:
                pass
            try:
                return run_child(args[3:], child_env(held + [entry]))
            except OSError as exc:
                print(f'hostlock: {exc}', file=sys.stderr)
                return 127
    finally:
        try:
            os.unlink(ticket_path)
        except OSError:
            pass


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))

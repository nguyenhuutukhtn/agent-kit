#!/usr/bin/env python3
"""Admission and batch waiting for chain records (admission is externally locked)."""
import datetime
import io
import json
import math
import os
import re
import signal
import subprocess
import sys
import tempfile
import time

from brief_lint import header_segment, owns_paths
import runstatus
import safefile

DIRECTORY = os.path.join(os.environ.get('AGENT_RUNS_DIR') or os.path.expanduser('~/.agent-runs'), 'chains')


def process_start(pid):
    try:
        return subprocess.check_output(
            ['ps', '-o', 'lstart=', '-p', str(pid)],
            stderr=subprocess.DEVNULL, text=True, env=dict(os.environ, LC_ALL='C'),
        ).strip() or None
    except (OSError, subprocess.CalledProcessError):
        return None


def read(path, check_live=True, persist_dead=False):
    try:
        with open(path, encoding='utf-8') as f:
            record = json.load(f)
        if check_live and record['state'] == 'running':
            try:
                os.kill(int(record['pid']), 0)
            except ProcessLookupError:
                record['state'] = 'NEEDS-PM: chain died'
            except PermissionError:
                pass
            if not record.get('pid_start') or process_start(record['pid']) != record['pid_start']:
                record['state'] = 'NEEDS-PM: chain died'
            if persist_dead and record['state'] == 'NEEDS-PM: chain died':
                try:
                    write(record)
                except OSError:
                    pass
        return record
    except (OSError, ValueError, KeyError, TypeError):
        return None


def write(record):
    os.makedirs(DIRECTORY, exist_ok=True)
    fd, temp = tempfile.mkstemp(dir=DIRECTORY, prefix='.chain-')
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as f:
            json.dump(record, f)
        os.replace(temp, os.path.join(DIRECTORY, record['id'] + '.json'))
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


def admit(args):
    ident, repo, root, pid, pool, brief, maximum = args[:7]
    logs_root = args[7] if len(args) > 7 else root
    roots = json.loads(args[8]) if len(args) > 8 else [root]
    with open(brief, encoding='utf-8') as f:
        segment = header_segment(f.read(), 'Owns') or ''
    owns = []
    for path in owns_paths(segment):
        path = re.sub(r'^(?:\./)+', '', path).rstrip('/')
        parts = path.split('/')
        parts = parts[:next((i for i, part in enumerate(parts) if re.search(r'[*?\[]', part)), len(parts))]
        owns.append('/'.join(parts))
    os.makedirs(DIRECTORY, exist_ok=True)
    live = [r for name in os.listdir(DIRECTORY) if name.endswith('.json') for r in [read(os.path.join(DIRECTORY, name))] if r and r.get('state') == 'running' and r.get('repo') == repo]
    same = [r for r in live if r['id'] == ident]
    def refuse(message):
        print('agent-chain: ' + message, file=sys.stderr)
        return 2
    if same:
        return refuse(ident + ' already running')
    if len(live) >= int(maximum):
        return refuse('pm.max_workers=%s reached: %s' % (maximum, ', '.join(r['id'] for r in live)))
    for other in live:
        name = other['id']
        if {os.path.realpath(path) for path in other.get('roots', [other['root']])} & set(roots):
            return refuse(name + ' needs its own worktree: agent-task start ' + ident + ' --worktree')
        if not owns or not other.get('owns'):
            return refuse(name + ' has unknown Owns')
        for a in owns:
            for b in other['owns']:
                if not a or not b or a == b or a.startswith(b + '/') or b.startswith(a + '/'):
                    return refuse('%s Owns overlap: %s and %s' % (name, a, b))
        if not pool or not other.get('pool') or pool == other['pool']:
            return refuse(name + ' same or unknown quota pool')
    pid_start = process_start(pid)
    if not pid_start:
        return refuse('cannot determine chain process start time')
    write(dict(id=ident, repo=repo, root=root, roots=roots, logs_root=logs_root, pid=int(pid), pid_start=pid_start, pool=pool, owns=owns, brief=brief, started=datetime.datetime.now(datetime.timezone.utc).isoformat(), state='running', phase='starting'))
    return 0


def phase(args):
    if len(args) < 2:
        return 2
    record = read(os.path.join(DIRECTORY, args[0] + '.json'), check_live=False)
    if record and record['state'] == 'running':
        detail = args[2] if len(args) > 2 else ''
        record.update(phase=args[1], phase_detail=re.sub(r'[\x00-\x1f\x7f-\x9f]', ' ', detail)[:200],
                      phase_started=datetime.datetime.now(datetime.timezone.utc).isoformat())
        write(record)
    return 0


def wait(args):
    def usage():
        print('usage: agent-chain --wait ID [ID...] [--minutes N]', file=sys.stderr)
        return 2
    minutes = 240
    if '--minutes' in args:
        i = args.index('--minutes')
        if i != len(args)-2 or not args[-1].isdigit() or int(args[-1]) < 1:
            return usage()
        minutes = int(args[-1]); args = args[:i]
    if not args or any(not re.fullmatch(r'[A-Za-z0-9._-]+', x) for x in args):
        return usage()
    deadline = time.monotonic() + minutes * 60
    try:
        register_seconds = float(os.environ.get('AGENT_CHAIN_WAIT_REGISTER_SECONDS', '60'))
        if not math.isfinite(register_seconds):
            register_seconds = 60
    except ValueError:
        register_seconds = 60
    register_deadline = time.monotonic() + max(0, register_seconds)
    while True:
        records = [read(os.path.join(DIRECTORY, x + '.json'), persist_dead=True) for x in args]
        missing = [ident for ident, record in zip(args, records) if record is None]
        if missing:
            if time.monotonic() >= register_deadline:
                for ident in missing:
                    print('no chain ' + ident, file=sys.stderr)
                return 2
            time.sleep(min(2, max(0, register_deadline - time.monotonic())))
            continue
        asking = [x for x in args if (r := runstatus.read_record(x)) and runstatus.line(r).endswith(' asking')]
        states = [r['state'] for r in records]
        code = 6 if any(s.startswith('NEEDS-PM') for s in states) else 4 if asking else 0 if all(s.startswith('READY') for s in states) else 3 if time.monotonic() >= deadline else None
        if code is not None:
            for r in records:
                print(r['id'], r['state'])
                if r['state'] != 'running':
                    print('chain: ' + os.path.join(r.get('logs_root', r['root']), 'build/logs', r['id'] + '.chain.md'))
            if code == 4:
                run = runstatus.read_record(asking[0])
                try:
                    directory = safefile.logs_fd(os.path.abspath(run['cwd']))
                    try:
                        fd = safefile.open_file(directory, asking[0] + '.ask', os.O_RDONLY)
                        with os.fdopen(fd, 'rb') as f:
                            question = f.read(4096).decode('utf-8', 'replace')
                    finally:
                        os.close(directory)
                    question = ''.join(' ' if c == '\n' else c for c in question if c in '\n\t' or 32 <= ord(c) < 127 or ord(c) > 127).strip()[:300]
                except (OSError, SystemExit, KeyError):
                    question = '(unavailable: unsafe or unreadable ask file)'
                print('question: ' + (question or '(empty ask file)'))
            return code
        time.sleep(2)


def live_records():
    try:
        names = sorted(os.listdir(DIRECTORY))
    except FileNotFoundError:
        return []
    return [r for name in names if name.endswith('.json')
            for r in [read(os.path.join(DIRECTORY, name))]
            if r and r.get('state') == 'running']


def owner(args):
    if len(args) != 1:
        return 2
    for record in live_records():
        ident = record['id']
        # This prevents accidental PM relaunches, not hostile workers.
        if (args[0] == ident or args[0].startswith(ident + '-')) and os.environ.get('AGENT_CHAIN_OWNER') != ident:
            print('agent-run: agent-chain %s is running (phase %s); stop it first: agent-stop %s' %
                  (ident, record.get('phase', 'starting'), ident), file=sys.stderr)
            return 3
    return 0


def stop(args):
    if len(args) > 1:
        return 2
    failures = 0
    for record in live_records():
        frozen = False
        killed = False
        try:
            ident = record['id']
            if args and ident != args[0]:
                continue
            try:
                pid = int(record['pid'])
            except (KeyError, TypeError, ValueError, OverflowError):
                continue
            if pid <= 1 or process_start(pid) != record.get('pid_start'):
                continue
            frozen = True
            os.kill(pid, signal.SIGSTOP)
            output = subprocess.check_output(['ps', '-axo', 'pid=,ppid='], text=True)
            processes = [tuple(map(int, line.split())) for line in output.splitlines() if len(line.split()) == 2]
            descendants = {pid}
            while True:
                found = descendants | {p for p, parent in processes if parent in descendants}
                if found == descendants:
                    break
                descendants = found
            # Leave run processes to agent-stop so it can report and terminate them normally.
            runs = set()
            for name in os.listdir(os.path.dirname(DIRECTORY)):
                if not name.endswith('.run.json'):
                    continue
                run_id = name[:-9]
                if run_id != ident and not run_id.startswith(ident + '-'):
                    continue
                run = runstatus.read_record(run_id)
                if run and runstatus.derive(run) == 'running':
                    try:
                        for key in ('pid', 'runner'):
                            run_pid = int(run[key])
                            if run_pid in descendants:
                                runs.add(run_pid)
                    except (KeyError, TypeError, ValueError):
                        pass
            while True:
                found = runs | {p for p, parent in processes if parent in runs}
                if found == runs:
                    break
                runs = found
            os.kill(pid, signal.SIGKILL)
            killed = True
            for child, parent in reversed(processes):
                if child in descendants and child != pid and child not in runs:
                    try:
                        os.kill(child, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
            state = 'NEEDS-PM: stopped by agent-stop'
            record.update(state=state, phase='done')
            write(record)
            directory = safefile.logs_fd(os.path.abspath(record.get('logs_root', record['root'])))
            try:
                name = ident + '.chain.md'
                try:
                    with os.fdopen(safefile.open_file(directory, name, os.O_RDONLY), 'r', encoding='utf-8') as f:
                        content = f.read()
                except FileNotFoundError:
                    content = ''
                if re.search(r'^State:.*$', content, re.M):
                    content = re.sub(r'^State:.*$', 'State: ' + state, content, count=1, flags=re.M)
                else:
                    content = '# Chain %s\n\nState: %s\n\n%s' % (ident, state, content)
                safefile.atomic_write(directory, name, io.BytesIO(content.encode()).read)
            finally:
                os.close(directory)
            print('stopped chain %s (pid %s)' % (ident, pid))
        except (KeyError, TypeError, ValueError, OSError, subprocess.SubprocessError, SystemExit) as exc:
            print('agent-stop: cannot stop chain: %s' % exc, file=sys.stderr)
            failures = 1
        finally:
            if frozen and not killed:
                try:
                    os.kill(pid, signal.SIGCONT)
                except ProcessLookupError:
                    pass
    return failures

def main(args):
    if not args:
        return 2
    if args[0] == 'owner':
        return owner(args[1:])
    if args[0] == 'stop':
        return stop(args[1:])
    if args[0] == 'admit':
        return admit(args[1:])
    if args[0] == 'finish':
        record = read(os.path.join(DIRECTORY, args[1] + '.json'))
        if record:
            record['state'] = args[2]; record['phase'] = 'done'; write(record)
        return 0
    if args[0] == 'phase':
        return phase(args[1:])
    if args[0] == 'wait':
        return wait(args[1:])
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))

#!/usr/bin/env python3
"""Read-only presentation of agent-kit state, plus delivery of worker answers."""
import contextlib
import datetime
import json
import os
import re
import subprocess
import sys

import chain_registry
import redact
import runstatus
import safefile

ID = re.compile(r'^[A-Za-z0-9._-]+$')
RUNS = os.environ.get('AGENT_RUNS_DIR') or os.path.expanduser('~/.agent-runs')
NOW = datetime.datetime.now(datetime.timezone.utc)


def timestamp(value):
    try:
        dt = datetime.datetime.fromisoformat(value.replace('Z', '+00:00'))
        return dt.replace(tzinfo=datetime.timezone.utc) if dt.tzinfo is None else dt
    except (ValueError, TypeError, AttributeError):
        return datetime.datetime.min.replace(tzinfo=datetime.timezone.utc)


def logs_fd(root):
    """Open build/logs without creating components or following symlinks."""
    flags = os.O_RDONLY | safefile.DIRECTORY | safefile.NOFOLLOW
    directory = os.open(root, flags)
    try:
        for name in ("build", "logs"):
            child = os.open(name, flags, dir_fd=directory)
            os.close(directory)
            directory = child
        return directory
    except BaseException:
        os.close(directory)
        raise


def safe_file(root, name):
    with open(os.devnull, 'w') as sink, contextlib.redirect_stderr(sink):
        directory = logs_fd(root)
        try:
            return safefile.open_file(directory, name, os.O_RDONLY)
        finally:
            os.close(directory)


def safe_read(root, name, lines=False):
    try:
        with os.fdopen(safe_file(root, name), 'rb') as f:
            data = f.read().decode('utf-8', 'replace')
        data = redact.redact(data, limit=None)
        if lines:
            data = ''.join(data.splitlines(keepends=True)[-200:])
        return data.encode('utf-8')[-65536:].decode('utf-8', 'ignore')
    except (OSError, ValueError, TypeError, SystemExit):
        return None


def mtime(root, name):
    try:
        fd = safe_file(root, name)
        try:
            return os.fstat(fd).st_mtime_ns
        finally:
            os.close(fd)
    except (OSError, ValueError, TypeError, SystemExit):
        return None


def waiting(record, status):
    if status != 'running' or not isinstance(record.get('cwd'), str):
        return False, None
    root, ident = record['cwd'], record['id']
    ask = mtime(root, ident + '.ask')
    if ask is None:
        # An unsafe ask must stay visible, even when its contents cannot be read.
        if os.path.lexists(os.path.join(root, 'build', 'logs', ident + '.ask')):
            return True, '(question unreadable)'
        return False, None
    answer = mtime(root, ident + '.answer')
    if answer is not None and answer >= ask:
        return False, None
    try:
        with os.fdopen(safe_file(root, ident + '.ask'), 'rb') as f:
            question = f.read().decode('utf-8', 'replace')
    except (OSError, ValueError, TypeError, SystemExit):
        return True, '(question unreadable)'
    return True, redact.redact(' '.join(question.splitlines()), limit=None)[:500]


def run_row(record):
    status = runstatus.derive(record)
    pending, question = waiting(record, status)
    row = {k: record.get(k) for k in ('id', 'agent', 'model', 'account', 'started', 'ended', 'cwd')}
    row.update(status=status, waiting=pending, question=question)
    return row


def chain_row(record):
    return {k: record.get(k) for k in ('id', 'state', 'phase', 'phase_detail', 'started', 'phase_started', 'root')}


def records(subdir, suffix, chain=False):
    directory = os.path.join(RUNS, subdir)
    try:
        names = os.listdir(directory)
    except FileNotFoundError:
        return [], 0
    result, skipped = [], 0
    for name in names:
        if not name.endswith(suffix):
            continue
        ident = name[:-len(suffix)]
        try:
            if not ID.fullmatch(ident):
                raise ValueError('bad id')
            path = os.path.join(directory, name)
            if chain:
                record = chain_registry.read(path)
            else:
                with open(path, encoding='utf-8') as f:
                    record = json.load(f)
            if not isinstance(record, dict) or record.get('id') != ident:
                raise ValueError('bad record')
            result.append(record)
        except (OSError, ValueError, TypeError, KeyError, OverflowError, RecursionError):
            skipped += 1
    return result, skipped


def recent(record, state):
    return state == 'running' or timestamp(record.get('ended') or record.get('started')) >= NOW - datetime.timedelta(days=1)


def main(args):
    if not args:
        runs, skipped = records('', '.run.json')
        chains, bad = records('chains', '.json', True)
        rows = [run_row(r) for r in runs]
        rows = [r for r in rows if recent(r, r['status'])]
        rows.sort(key=lambda r: (r['status'] == 'running', timestamp(r['started'])), reverse=True)
        rows_chain = [chain_row(c) for c in chains if recent(c, c.get('state'))]
        rows_chain.sort(key=lambda c: (c['state'] == 'running', timestamp(c['started'])), reverse=True)
        print(json.dumps(dict(generated=NOW.isoformat(), runs=rows[:50], chains=rows_chain[:50], skipped=skipped + bad)))
        return 0
    if args == ['--quota']:
        result = dict(generated=NOW.isoformat(), quota=[])
        try:
            proc = subprocess.run([os.path.join(os.environ['AGENT_KIT_SNAPSHOT_BIN_DIR'], 'agent-quota'), '--json'], capture_output=True, text=True, check=True, timeout=40)
            result['quota'] = json.loads(proc.stdout)
        except (OSError, ValueError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
            error = getattr(exc, 'stderr', None) or str(exc)
            if isinstance(error, bytes):
                error = error.decode('utf-8', 'replace')
            result['error'] = ' '.join(error.splitlines())
        print(json.dumps(result))
        return 0
    if len(args) != 2 or args[0] not in ('--detail', '--answer') or not ID.fullmatch(args[1]):
        print('invalid arguments or id', file=sys.stderr)
        return 2
    action, ident = args
    if action == '--answer':
        answer = sys.stdin.read().strip()
        if not answer or len(answer) > 2000:
            print('empty answer' if not answer else 'answer too long', file=sys.stderr)
            return 2
        record = runstatus.read_record(ident)
        if not record or not waiting(record, runstatus.derive(record))[0]:
            print('not waiting', file=sys.stderr)
            return 3
        try:
            proc = subprocess.run([os.path.join(os.environ['AGENT_KIT_SNAPSHOT_BIN_DIR'], 'agent-answer'), ident, answer], capture_output=True, text=True)
        except OSError as exc:
            print(' '.join(str(exc).splitlines()), file=sys.stderr)
            return 4
        if proc.returncode:
            print(' '.join(proc.stderr.splitlines()) or 'answer failed', file=sys.stderr)
            return 4
        print(json.dumps(dict(id=ident, delivered=True)))
        return 0
    runs, _ = records('', '.run.json')
    chains, _ = records('chains', '.json', True)
    run = next((r for r in runs if r['id'] == ident), None)
    chain = next((c for c in chains if c['id'] == ident), None)
    summary = safe_read(chain.get('logs_root') or chain.get('root'), ident + '.chain.md') if chain else None
    tail = None
    log_note = None
    if run and isinstance(run.get('log'), str) and isinstance(run.get('cwd'), str):
        expected = os.path.join(os.path.abspath(run['cwd']), 'build', 'logs', os.path.basename(run['log']))
        if os.path.abspath(run['log']) == expected:
            tail = safe_read(run['cwd'], os.path.basename(run['log']), True)
        elif os.path.commonpath((os.path.abspath(run['cwd']), os.path.abspath(run['log']))) != os.path.abspath(run['cwd']):
            log_note = 'log outside repo: ' + run['log']
    print(json.dumps(dict(id=ident, run=run_row(run) if run else None, chain=chain_row(chain) if chain else None, summary=summary, log_tail=tail, log_note=log_note)))
    return 0 if run or chain else 1


if __name__ == '__main__':
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError, TypeError, RecursionError) as exc:
        print(' '.join(str(exc).splitlines()), file=sys.stderr)
        sys.exit(2)

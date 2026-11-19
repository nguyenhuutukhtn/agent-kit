#!/usr/bin/env python3
"""Read-only presentation of agent-kit state, plus delivery of worker answers."""
import contextlib
import datetime
import json
import os
import re
import shutil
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


def safe_read(root, name, lines=False, full=False):
    try:
        with os.fdopen(safe_file(root, name), 'rb') as f:
            data = f.read().decode('utf-8', 'replace')
        data = redact.redact(data, limit=None)
        if full:
            return data
        if lines:
            data = ''.join(data.splitlines(keepends=True)[-200:])
        return data.encode('utf-8')[-65536:].decode('utf-8', 'ignore')
    except (OSError, ValueError, TypeError, SystemExit):
        return None


def repo_name(path):
    """Basename of the main repository holding path; never runs git."""
    if not isinstance(path, str) or not path:
        return None
    here = os.path.abspath(path)
    cur = here
    while True:
        marker = os.path.join(cur, '.git')
        if os.path.isdir(marker):
            return os.path.basename(cur) or os.path.basename(here)
        if os.path.isfile(marker):
            try:
                with open(marker, encoding='utf-8', errors='replace') as f:
                    first = f.readline().strip()
            except OSError:
                first = ''
            if first.startswith('gitdir:'):
                gitdir = os.path.normpath(first[7:].strip())
                parts = gitdir.split(os.sep)
                if '.git' in parts:
                    index = len(parts) - 1 - parts[::-1].index('.git')
                    main = os.sep.join(parts[:index])
                    if main:
                        return os.path.basename(main)
            return os.path.basename(cur) or os.path.basename(here)
        parent = os.path.dirname(cur)
        if parent == cur:
            return os.path.basename(here) or here
        cur = parent


PHASES = {'coding': 'Code', 'verify': 'Verify', 'verify-fix': 'Verify', 'review': 'Review', 'fix': 'Fix'}
STEPS = {'coding': 1, 'verify': 2, 'review': 3, 'fix': 4, 'verify-fix': 4, 'done': 4}
PM_DETAIL = (('design finding', 'design'), ('verify failed', 'verify failed'), ('FIX without precise findings', 'unclear findings'))


def classify(text, phase=None, is_waiting=False):
    """Return (kind, label, detail) for a run status or chain state."""
    text = text if isinstance(text, str) else ''
    if is_waiting:
        return 'needs-answer', 'Needs your answer', None
    if text == 'running':
        return 'running', 'Running', PHASES.get(phase)
    if text == 'READY':
        return 'ready', 'Ready', None
    if text.startswith('READY (') and text.endswith(')'):
        return 'ready', 'Ready', text[7:-1]
    if text.startswith('NEEDS-PM:'):
        reason = text[len('NEEDS-PM:'):].strip()
        for prefix, detail in PM_DETAIL:
            if reason.startswith(prefix):
                return 'needs-pm', 'Needs PM decision', detail
        short = re.split(r'[(:]', reason, 1)[0].strip()
        return 'failed', 'Failed', short or reason
    if text in ('exit 0', 'done'):
        return 'ready', 'Done', None
    return 'failed', 'Failed', text or None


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


def is_subagent(record):
    """A Claude subagent run (launched from a Claude PM session), not an agent-kit worker."""
    log = record.get('log')
    return record.get('agent') == 'claude' and ('agentId' in record or (isinstance(log, str) and '/subagents/' in log))


def run_row(record):
    status = runstatus.derive(record)
    pending, question = waiting(record, status)
    row = {k: record.get(k) for k in ('id', 'agent', 'model', 'account', 'started', 'ended', 'cwd')}
    kind, label, detail = classify(status, None, pending)
    asked = mtime(record['cwd'], record['id'] + '.ask') if pending and isinstance(record.get('cwd'), str) else None
    asked = datetime.datetime.fromtimestamp(asked / 1e9, datetime.timezone.utc).isoformat() if asked else None
    row.update(subagent=is_subagent(record), asked=asked, status=status, waiting=pending, question=question, repo=repo_name(record.get('cwd')), kind=kind, label=label, detail=detail)
    return row


def chain_row(record):
    row = {k: record.get(k) for k in ('id', 'state', 'phase', 'phase_detail', 'started', 'phase_started', 'root',
                                      'review_target', 'review_cap', 'review_started', 'review_over_target')}
    attempts = record.get('review_attempts')
    row['review_attempts'] = len(attempts) if isinstance(attempts, list) else 0
    state = record.get('state')
    kind, label, detail = classify(state, record.get('phase'))
    phase = record.get('phase')
    step = 4 if isinstance(state, str) and state.startswith('READY') else STEPS.get(phase) or state_step(state)
    row.update(repo=repo_name(record.get('root')), kind=kind, label=label, detail=detail, step=step)
    return row


FINDING = re.compile(r'^(?P<where>\S+:\d+(?:-\d+)?)\s+[\u2014\u2013-]+\s+(?P<text>.+)$')


def parse_summary(full):
    """Return (verdict, findings) from a chain.md body.

    Findings: lines come from the Findings block; DESIGN: lines also come from Reviewer output.
    """
    verdict, findings, seen, section = None, [], set(), None
    for raw in (full or '').splitlines():
        if raw.strip() == 'Findings:':
            section = 'findings'
            continue
        if raw.strip() == 'Reviewer output:':
            section = 'reviewer'
            continue
        if raw.strip() == 'Fix round diff stat:':
            section = None
            continue
        if section is None:
            if verdict is None and raw.startswith('Verdict:'):
                verdict = raw[8:].strip() or None
            continue
        line = raw.strip()
        if line.startswith(('- ', '* ')):
            line = line[2:].strip()
        if not line or len(findings) >= 50:
            continue
        match = FINDING.match(line)
        if line.startswith('DESIGN:'):
            item = dict(where=None, text=line[7:].strip(), design=True)
        elif section == 'reviewer':
            continue
        elif match:
            item = dict(where=match.group('where'), text=match.group('text'), design=False)
        else:
            item = dict(where=None, text=line, design=False)
        item['text'] = redact.redact(item['text'], limit=None)
        key = (item['design'], item['text'])
        if key in seen:
            continue
        seen.add(key)
        findings.append(item)
    return verdict, findings


def state_step(state):
    """Pipeline step implied by a stopped chain's state when no phase was recorded."""
    text = state if isinstance(state, str) else ''
    if text.startswith('READY'):
        return 4
    reason = text[len('NEEDS-PM:'):].strip() if text.startswith('NEEDS-PM:') else ''
    if reason.startswith(('design finding', 'no reviewer verdict', 'FIX without precise findings', 'review input missing')):
        return 3
    if reason.startswith('verify failed'):
        return 2
    return 1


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
            bin_dir = os.environ.get('AGENT_KIT_SNAPSHOT_BIN_DIR')
            binary = os.path.join(bin_dir, 'agent-quota') if bin_dir else shutil.which('agent-quota')
            if not binary:
                raise OSError('agent-quota not found: set AGENT_KIT_BIN_DIR or add it to PATH')
            proc = subprocess.run([binary, '--json'], capture_output=True, text=True, check=True, timeout=40)
            result['quota'] = json.loads(proc.stdout)
            for row in result['quota']:
                if isinstance(row, dict) and row.get('remaining') == 'error':
                    row['reset'] = redact.redact(' '.join(str(row.get('reset', '')).split()), limit=120)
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
            proc = subprocess.run([os.path.join(os.environ['AGENT_KIT_SNAPSHOT_BIN_DIR'], 'agent-answer') if os.environ.get('AGENT_KIT_SNAPSHOT_BIN_DIR') else (shutil.which('agent-answer') or 'agent-answer'), ident, answer], capture_output=True, text=True)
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
    full = safe_read(chain.get('logs_root') or chain.get('root'), ident + '.chain.md', full=True) if chain else None
    summary = full.encode('utf-8')[-65536:].decode('utf-8', 'ignore') if full is not None else None
    verdict, findings = parse_summary(full)
    tail = None
    log_note = None
    if run and isinstance(run.get('log'), str) and isinstance(run.get('cwd'), str):
        expected = os.path.join(os.path.abspath(run['cwd']), 'build', 'logs', os.path.basename(run['log']))
        if os.path.abspath(run['log']) == expected:
            tail = safe_read(run['cwd'], os.path.basename(run['log']), True)
        elif os.path.commonpath((os.path.abspath(run['cwd']), os.path.abspath(run['log']))) != os.path.abspath(run['cwd']):
            log_note = 'log outside repo: ' + run['log']
    print(json.dumps(dict(id=ident, run=run_row(run) if run else None, chain=chain_row(chain) if chain else None, summary=summary, log_tail=tail, log_note=log_note, verdict=verdict, findings=findings)))
    return 0 if run or chain else 1


if __name__ == '__main__':
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError, TypeError, RecursionError) as exc:
        print(' '.join(str(exc).splitlines()), file=sys.stderr)
        sys.exit(2)

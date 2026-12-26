#!/usr/bin/env python3
"""Admission and batch waiting for chain records (admission is externally locked)."""
import datetime
import contextlib
import fcntl
import glob
import hashlib
import io
import json
import math
import os
import re
import signal
import stat
import subprocess
import sys
import tempfile
import time

from brief_lint import header_segment, owns_overlap, owns_paths
import models
import pipeline
import runstatus
import safefile

DIRECTORY = os.path.join(os.environ.get('AGENT_RUNS_DIR') or os.path.expanduser('~/.agent-runs'), 'chains')


@contextlib.contextmanager
def record_lock(ident):
    os.makedirs(DIRECTORY, exist_ok=True)
    with open(os.path.join(DIRECTORY, '.' + ident + '.lock'), 'a') as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(handle, fcntl.LOCK_UN)


def process_start(pid):
    try:
        return subprocess.check_output(
            ['ps', '-o', 'lstart=', '-p', str(pid)],
            stderr=subprocess.DEVNULL, text=True, env=dict(os.environ, LC_ALL='C'),
        ).strip() or None
    except (OSError, subprocess.CalledProcessError):
        return None


def live_replacement(ident):
    """True while a reviewer replacement for this ID still owns its `.replacing/owner` marker."""
    try:
        with open(os.path.join(DIRECTORY, ident + '.replacing', 'owner'), encoding='utf-8') as f:
            pid, started = json.load(f)
        return bool(started) and process_start(int(pid)) == started
    except (OSError, ValueError, TypeError):
        return False


def is_chain_record_file(name):
    return name.endswith('.json') and not name.endswith(('.pipeline.json', '.check.json'))


def read(path, check_live=True, persist_dead=False):
    try:
        with open(path, encoding='utf-8') as f:
            record = json.load(f)
        if check_live and record['state'] == 'running':
            dead = False
            try:
                os.kill(int(record['pid']), 0)
            except ProcessLookupError:
                dead = True
            except PermissionError:
                pass
            if not record.get('pid_start') or process_start(record['pid']) != record['pid_start']:
                dead = True
            if dead:
                rec_dir = os.path.dirname(path) or DIRECTORY
                stage = pipeline.running_stage(record['id'], directory=rec_dir) if isinstance(record.get('id'), str) else None
                dead_state = ('NEEDS-PM: chain died in ' + stage) if stage else 'NEEDS-PM: chain died'
                record['state'] = dead_state
                if persist_dead:
                    try:
                        write(record)
                    except OSError:
                        pass
                    try:
                        pipeline.mark_dead(record['id'], dead_state, directory=rec_dir)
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


def review_verdict_state(state):
    state = state or ''
    return state.startswith((
        'NEEDS-PM: design finding',
        'NEEDS-PM: FIX without precise findings',
        'NEEDS-PM: FIX after one fix round',
        'NEEDS-PM: FIX after 2 fix rounds',
        'NEEDS-PM: BLOCK after ',
        'NEEDS-PM: fix rounds diverging',
        'NEEDS-PM: FIX findings did not decrease',
        'NEEDS-PM: no higher coder available for round 2',
        'NEEDS-PM: tester FAIL after ',
    ))


def replaceable(state, fix_ran=False, verify_passed=True, coder_failed=False):
    """Terminal states a reviewer replacement may start from (a live chain must be in review)."""
    state = state or ''
    if coder_failed and (state.startswith('NEEDS-PM: coder exit ') or state == 'NEEDS-PM: coder interrupted (resume)'):
        return True
    if state.startswith(('NEEDS-PM: verify failed:', 'NEEDS-PM: verify timeout:', 'NEEDS-PM: verify env:')) and verify_passed is False:
        return True
    if review_verdict_state(state) or state in ('READY (no review)', 'READY', 'READY (1 fix round)', 'READY (2 fix rounds)', 'NEEDS-PM: review input missing'):
        return True
    if state.startswith(('NEEDS-PM: stopped by agent-stop', 'NEEDS-PM: no reviewer verdict',
                         'NEEDS-PM: no tester verdict', 'NEEDS-PM: chain died')):
        return True
    # Only a chain that already ran its fix round may be replaced after a failed fix, route or
    # post-fix Verify: the replacement reruns Verify on the post-fix tree and reviews it.
    return bool(fix_ran) and (state == 'NEEDS-PM: fix failed' or state.startswith('NEEDS-PM: route failed')
                              or state.startswith(('NEEDS-PM: verify failed after fix:', 'NEEDS-PM: verify timeout after fix:', 'NEEDS-PM: verify env after fix:')))


def entry_flags(ident):
    try:
        with open(os.path.join(DIRECTORY, ident + '.entry'), encoding='utf-8') as f:
            entry = json.load(f)
            return entry.get('fix_ran') is True, entry.get('verify_passed', True) is not False, entry.get('coder_failed') is True
    except (OSError, ValueError, AttributeError):
        return False, True, False


def owned_run_ids(ident):
    """Run IDs that agent-chain itself launches for a chain ID."""
    return (ident, ident + '-review', ident + '-test')


def record_account(record):
    account = record.get('account')
    if isinstance(account, str) and account:
        return account
    run = runstatus.read_record(record['id'])
    if isinstance(run, dict) and runstatus.derive(run) == 'running' and isinstance(run.get('account'), str):
        return run['account']
    return ''


def admit(args):
    ident, repo, root, pid, pool, brief, maximum = args[:7]
    logs_root = args[7] if len(args) > 7 else root
    roots = json.loads(args[8]) if len(args) > 8 else [root]
    account = args[11] if len(args) > 11 else ''
    if account == 'auto':
        account = ''
    try:
        with open(brief, encoding='utf-8') as f:
            segment = header_segment(f.read(), 'Owns') or ''
    except OSError:
        # A rerun whose brief vanished keeps the Owns of the previous record.
        previous = read(os.path.join(DIRECTORY, ident + '.json'), check_live=False) or {}
        segment = ', '.join(previous.get('owns_raw') or previous.get('owns') or [])
    owns = []
    raw_owns = [re.sub(r'^(?:\./)+', '', p).rstrip('/') for p in owns_paths(segment)]
    for path in owns_paths(segment):
        path = re.sub(r'^(?:\./)+', '', path).rstrip('/')
        parts = path.split('/')
        parts = parts[:next((i for i, part in enumerate(parts) if re.search(r'[*?\[]', part)), len(parts))]
        owns.append('/'.join(parts))
    os.makedirs(DIRECTORY, exist_ok=True)
    all_live = [r for name in sorted(os.listdir(DIRECTORY)) if is_chain_record_file(name) for r in [read(os.path.join(DIRECTORY, name))] if r and r.get('state') == 'running']
    repo_live = [r for r in all_live if r.get('repo') == repo]
    same = [r for r in all_live if r['id'] == ident]
    def refuse(message):
        print('agent-chain: ' + message, file=sys.stderr)
        return 2
    if same:
        return refuse(ident + ' already running')
    max_workers = int(maximum)
    if max_workers > 0 and len(repo_live) >= max_workers:
        return refuse('pm.max_workers=%s reached: %s' % (max_workers, ', '.join(r['id'] for r in repo_live)))
    for other in repo_live:
        name = other['id']
        if {os.path.realpath(path) for path in other.get('roots', [other['root']])} & set(roots):
            return refuse(name + ' needs its own worktree: agent-task start ' + ident + ' --worktree')
        # Owns is a planning hint: overlap warns and never blocks the launch.
        shared = sorted({a if len(a) >= len(b) else b for a in raw_owns for b in other.get('owns_raw', other.get('owns', [])) if owns_overlap(a, b)})
        if shared:
            print('agent-chain: warning: %s Owns overlap with %s: %s' % (ident, name, ', '.join(shared)), file=sys.stderr)
    if all_live:
        if not pool:
            return refuse('%s has unknown quota pool (coder line has no resolvable --model)' % ident)
        for other in all_live:
            if not other.get('pool'):
                return refuse('%s has unknown quota pool' % other['id'])
        same_pool = [r for r in all_live if r.get('pool') == pool]
        if same_pool:
            try:
                registry = models.load_registry()
            except models.RegistryError as exc:
                return refuse(str(exc))
            if account:
                same_account = [r for r in same_pool if record_account(r) == account]
                if same_account:
                    return refuse('pool %s account %s already in use by: %s' % (
                        pool, account, ', '.join(r['id'] for r in same_account)))
            limit = models.pool_limit(registry, pool)
            if len(same_pool) >= limit:
                return refuse('pool %s limit %s reached: %s' % (
                    pool, limit, ', '.join(r['id'] for r in same_pool)))
    pid_start = process_start(pid)
    if not pid_start:
        return refuse('cannot determine chain process start time')
    old = read(os.path.join(DIRECTORY, ident + '.json'), check_live=False) if len(args) > 9 and args[9] in ('replace', 'rerun') else None
    record = dict(id=ident, repo=repo, root=root, roots=roots, logs_root=logs_root, pid=int(pid), pid_start=pid_start, pool=pool, owns=owns, owns_raw=raw_owns, brief=brief, started=datetime.datetime.now(datetime.timezone.utc).isoformat(), state='running', phase='starting')
    if account:
        record['account'] = account
    if len(args) > 10 and args[10] == 'none':
        record['reviewer'] = 'none'
    if old:
        record['review_attempts'] = old.get('review_attempts', [])
    write(record)
    return 0


def now():
    return datetime.datetime.now(datetime.timezone.utc)


def elapsed(start):
    try:
        return max(0, int((now() - datetime.datetime.fromisoformat(start)).total_seconds()))
    except (ValueError, TypeError):
        return 0


def activity(record):
    root, ident = record.get('logs_root', record['root']), record['id'] + '-review'
    paths = [os.path.join(root, 'build', 'logs', ident + suffix) for suffix in ('.log', '.out')]
    # Match the Monitor's choice of a Deepcode session for this run.
    run = runstatus.read_record(ident) or {}
    cwd = run.get('cwd') or root
    project = os.path.join(os.path.expanduser('~'), '.deepcode', 'projects')
    names = [cwd.replace('/', '-'), os.path.basename(cwd) + '-' + hashlib.sha256(cwd.encode()).hexdigest()[:16]]
    try:
        threshold = datetime.datetime.fromisoformat(run.get('started') or record.get('review_started')).timestamp()
    except (ValueError, TypeError):
        threshold = time.time()
    best = None
    if run.get('agent') in ('deepcode', 'glm'):
        for name in names:
            for path in glob.glob(os.path.join(project, name, '*.jsonl')):
                try:
                    fd = os.open(path, os.O_RDONLY | getattr(os, 'O_NOFOLLOW', 0) | getattr(os, 'O_NONBLOCK', 0))
                    with os.fdopen(fd, 'rb') as f:
                        metadata = os.fstat(f.fileno())
                        if not stat.S_ISREG(metadata.st_mode):
                            continue
                        first = f.readline(65536)
                    try:
                        row = json.loads(first)
                        first_time = datetime.datetime.fromisoformat((row.get('createTime') or row.get('updateTime') or '').replace('Z', '+00:00')).timestamp()
                    except (ValueError, TypeError, AttributeError, UnicodeError, OverflowError):
                        first_time = 0
                    score = 2 if first_time >= threshold else 1 if metadata.st_mtime >= threshold else 0
                    if score and (best is None or (score, metadata.st_mtime) > best[:2]):
                        best = (score, metadata.st_mtime, path)
                except OSError:
                    pass
        if best:
            paths.append(best[2])
    stamps = []
    for path in paths:
        try:
            fd = os.open(path, os.O_RDONLY | getattr(os, 'O_NOFOLLOW', 0) | getattr(os, 'O_NONBLOCK', 0))
            try:
                metadata = os.fstat(fd)
                if stat.S_ISREG(metadata.st_mode):
                    stamps.append(metadata.st_mtime)
            finally:
                os.close(fd)
        except OSError:
            pass
    if not stamps:
        return 'unknown'
    seconds = max(0, int(time.time() - max(stamps)))
    return '%ds ago' % seconds if seconds < 60 else '%dm ago' % (seconds // 60)


def review_start(args):
    ident, reviewer, target, cap, effort = args
    record = read(os.path.join(DIRECTORY, ident + '.json'), check_live=False)
    if not record or record.get('state') != 'running':
        return 2
    started = now().isoformat()
    attempts = record.setdefault('review_attempts', [])
    attempts.append(dict(reviewer=reviewer, effort=effort, start=started, end=None, elapsed=None, end_reason=None, verdict=None, archive=None))
    record.update(phase='review', phase_started=started, review_started=started, reviewer=reviewer,
                  review_target=int(target), review_cap=int(cap), review_effort=effort, review_over_target=False,
                  phase_detail='reviewer %s · target %sm · cap %sm' % (reviewer, target, cap))
    write(record)
    print(started)
    return 0


def review_end(args):
    ident, reason, verdict = args
    record = read(os.path.join(DIRECTORY, ident + '.json'), check_live=False)
    if record and record.get('review_attempts'):
        attempt = record['review_attempts'][-1]
        if not attempt.get('end'):
            attempt.update(end=now().isoformat(), elapsed=elapsed(attempt['start']), end_reason=reason,
                           verdict=None if verdict == 'none' else verdict)
            write(record)
    return 0


def review_timer(args):
    ident, pid, started, delay = args
    deadline = time.monotonic() + float(delay)
    while time.monotonic() < deadline:
        if os.getppid() != int(pid):
            return 0
        time.sleep(min(1, max(0, deadline - time.monotonic())))
    if os.getppid() != int(pid):
        return 0
    with record_lock(ident):
        review_timer_fire(ident, pid, started)
    return 0


def review_timer_fire(ident, pid, started):
    record = read(os.path.join(DIRECTORY, ident + '.json'))
    if not record or record.get('state') != 'running' or record.get('phase') != 'review' or str(record.get('pid')) != pid or record.get('review_started') != started or record.get('review_over_target') or not record.get('review_attempts') or record['review_attempts'][-1].get('end'):
        return None
    age = activity(record)
    minutes = elapsed(started) // 60
    record['review_over_target'] = True
    record['review_activity'] = age
    record['phase_detail'] = 'over target %sm · %sm · cap %sm · last activity %s' % (record['review_target'], minutes, record['review_cap'], age)
    command = 'agent-chain --replace-reviewer %s --reviewer %s' % (ident, record['reviewer'])
    message = 'review over target: %s reviewer %s elapsed %sm cap %sm last activity %s; replace: %s' % (ident, record['reviewer'], minutes, record['review_cap'], age, command)
    try:
        subprocess.run(['agent-notify', message, 'agent-chain', '--level', 'warn'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    except OSError:
        pass
    write(record)


def archive(args):
    ident, reason = args
    path = os.path.join(DIRECTORY, ident + '.json')
    record = read(path, check_live=False)
    if not record:
        return 2
    if not record.get('review_attempts'):
        return 0
    attempt = record['review_attempts'][-1]
    if attempt.get('archive'):
        return 0
    n = len(record['review_attempts'])
    directory = safefile.logs_fd(os.path.abspath(record.get('logs_root', record['root'])))
    archived_verdict = None
    try:
        for suffix in ('out', 'log'):
            try:
                with os.fdopen(safefile.open_file(directory, ident + '-review.' + suffix, os.O_RDONLY), 'rb') as f:
                    data = f.read()
            except FileNotFoundError:
                data = b''
            if suffix == 'out':
                verdicts = re.findall(r'^VERDICT: (PASS|FIX)$', data.decode('utf-8', 'replace'), re.M)
                archived_verdict = verdicts[-1] if verdicts else None
            if suffix == 'log':
                data = b''.join(data.splitlines(keepends=True)[-200:])
            safefile.atomic_write(directory, '%s-review.attempt-%d.%s' % (ident, n, suffix), io.BytesIO(data).read)
    finally:
        os.close(directory)
    attempt.update(end=attempt.get('end') or now().isoformat(), elapsed=attempt.get('elapsed') if attempt.get('elapsed') is not None else elapsed(attempt['start']), end_reason=reason, verdict=attempt.get('verdict') or archived_verdict, archive='%s-review.attempt-%d.out' % (ident, n))
    write(record)
    return 0


def attempt_summary(ident):
    record = read(os.path.join(DIRECTORY, ident + '.json'), check_live=False)
    print('\nReview attempts:')
    for attempt in (record or {}).get('review_attempts', []):
        print('- %s · %ss · %s · verdict %s · archive %s' % (attempt.get('reviewer'), attempt.get('elapsed') if attempt.get('elapsed') is not None else elapsed(attempt['start']), attempt.get('end_reason') or 'running', attempt.get('verdict') or 'none', attempt.get('archive') or 'none'))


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
        print('usage: agent-chain --wait ID [ID...] | --all [--minutes N] [--new]', file=sys.stderr)
        return 2
    new = '--new' in args
    every = '--all' in args
    args = [x for x in args if x not in ('--new', '--all')]
    minutes = 240
    if '--minutes' in args:
        i = args.index('--minutes')
        if i != len(args)-2 or not args[-1].isdigit() or int(args[-1]) < 1:
            return usage()
        minutes = int(args[-1]); args = args[:i]
    if every != (not args) or any(not re.fullmatch(r'[A-Za-z0-9._-]+', x) for x in args):
        return usage()
    watched = []
    if every:
        # --all watches this repo's non-terminal chains plus terminal ones (re)launched since the wait
        # began; old terminal records are never watched, so --new only needs to be accepted.
        new = False
    began = now()
    # `--new` after a relaunch: a terminal record that started well before this wait belongs to the
    # previous run. Treat it as not registered until a newer record replaces it.
    fresh_cutoff = began - datetime.timedelta(seconds=30)
    # Staleness is decided once per ID, from the first poll that saw the record: a chain that was
    # running or fresh when the wait began and goes terminal later is still the chain this wait is
    # about (the PM reruns `--wait --new` after a question on a long chain). Only a record that
    # stays terminal with the `started` seen at first sight stays stale for the whole wait.
    first_terminal = {}
    exempt = set()
    def stale(ident, record):
        if not new or ident in exempt:
            return False
        if record.get('state') == 'running' or live_replacement(ident):
            exempt.add(ident)
            return False
        started = record.get('started')
        if ident not in first_terminal:
            try:
                moment = datetime.datetime.fromisoformat(started)
            except (ValueError, TypeError):
                first_terminal[ident] = None
                return True
            if moment.tzinfo is None:
                moment = moment.replace(tzinfo=datetime.timezone.utc)
            if moment >= fresh_cutoff:
                exempt.add(ident)
                return False
            first_terminal[ident] = started
            return True
        if first_terminal[ident] == started:
            return True
        # A changed `started` means the chain was relaunched: no longer the previous run.
        exempt.add(ident)
        return False
    deadline = time.monotonic() + minutes * 60
    try:
        register_seconds = float(os.environ.get('AGENT_CHAIN_WAIT_REGISTER_SECONDS', '60'))
        if not math.isfinite(register_seconds):
            register_seconds = 60
    except ValueError:
        register_seconds = 60
    try:
        poll_seconds = float(os.environ.get('AGENT_CHAIN_WAIT_POLL_SECONDS', '2'))
        if not math.isfinite(poll_seconds) or poll_seconds <= 0:
            poll_seconds = 2
    except ValueError:
        poll_seconds = 2
    register_deadline = time.monotonic() + max(0, register_seconds)
    initial = [read(os.path.join(DIRECTORY, x + '.json')) for x in args]
    if every:
        initial = repo_chains()
    seen_over = {r['id']: r.get('review_started') for r in initial if r and r.get('review_over_target')}
    while True:
        if every:
            for rec in repo_chains(persist_dead=True):
                if rec['id'] in watched or rec['state'].startswith('READY'):
                    continue
                if rec['state'].startswith('NEEDS-PM'):
                    try:
                        moment = datetime.datetime.fromisoformat(rec.get('started'))
                        if moment.tzinfo is None:
                            moment = moment.replace(tzinfo=datetime.timezone.utc)
                    except (ValueError, TypeError):
                        continue
                    if moment < fresh_cutoff:
                        continue
                watched.append(rec['id'])
            args = list(watched)
            if not args:
                if time.monotonic() >= register_deadline:
                    print('no chains to watch', file=sys.stderr)
                    return 2
                time.sleep(poll_seconds)
                continue
        records = [read(os.path.join(DIRECTORY, x + '.json'), persist_dead=True) for x in args]
        missing = [ident for ident, record in zip(args, records) if record is None or stale(ident, record)]
        if missing:
            if time.monotonic() >= register_deadline:
                unknown = False
                for ident, record in zip(args, records):
                    if ident in missing:
                        if record is None:
                            # Unknown ID: distinct from a usage error (exit 2).
                            print('no such chain ' + ident, file=sys.stderr)
                            unknown = True
                        else:
                            # --new: an old terminal record is not the chain this wait is about.
                            print('no new chain ' + ident, file=sys.stderr)
                    elif record is not None:
                        # The other IDs still report their own state before we exit on the stale one.
                        print(record['id'], record['state'])
                        if record['state'] != 'running':
                            print('chain: ' + os.path.join(record.get('logs_root', record['root']), 'build/logs', record['id'] + '.chain.md'))
                return 7 if unknown else 2
            time.sleep(min(poll_seconds, max(0, register_deadline - time.monotonic())))
            continue
        crossed = [r for r in records if r.get('state') == 'running' and r.get('phase') == 'review' and r.get('review_over_target') and (r['id'] not in seen_over or seen_over[r['id']] != r.get('review_started'))]
        held_questions = {}
        for ident, rec in zip(args, records):
            if rec and rec.get('state') == 'running':
                q = pipeline.held_question(ident, directory=DIRECTORY)
                if q is not None:
                    held_questions[ident] = q
        asking = [x for x in args if x in held_questions or ((r := runstatus.read_record(x)) and runstatus.line(r).endswith(' asking'))]
        states = [r['state'] for r in records]
        # A replacement owns this marker from before stopping until readmission. Avoid
        # reporting the intentional stopped state in the handoff window.
        for index, record in enumerate(records):
            if not states[index].startswith('NEEDS-PM'):
                continue
            if live_replacement(record['id']):
                states[index] = 'running'
        done = any(s.startswith('READY') for s in states) if every else all(s.startswith('READY') for s in states)
        code = 6 if any(s.startswith('NEEDS-PM') for s in states) else 4 if asking else 5 if crossed else 0 if done else 3 if time.monotonic() >= deadline else None
        if code is not None:
            for r in records:
                print(r['id'], r['state'])
                if r['state'] != 'running':
                    print('chain: ' + os.path.join(r.get('logs_root', r['root']), 'build/logs', r['id'] + '.chain.md'))
            if code == 4:
                if asking[0] in held_questions:
                    question = held_questions[asking[0]]
                else:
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
            if code == 5:
                r = crossed[0]
                reviewer, cap, started = r.get('reviewer') or 'unknown', r.get('review_cap') or 'unknown', r.get('review_started')
                print('review over target: %s reviewer %s elapsed %sm cap %sm last activity %s; replace: agent-chain --replace-reviewer %s --reviewer %s' % (r['id'], reviewer, elapsed(started) // 60, cap, activity(r), r['id'], reviewer))
            return code
        time.sleep(poll_seconds)


def repo_chains(persist_dead=False):
    """Chain records whose root belongs to the current repo/workspace."""
    here = os.path.realpath(os.getcwd())
    try:
        top = subprocess.check_output(['git', 'rev-parse', '--show-toplevel'], stderr=subprocess.DEVNULL, text=True).strip()
        here = os.path.realpath(top) or here
    except (OSError, subprocess.CalledProcessError):
        pass
    common = None
    try:
        common = os.path.realpath(subprocess.check_output(['git', 'rev-parse', '--path-format=absolute', '--git-common-dir'], stderr=subprocess.DEVNULL, text=True).strip())
    except (OSError, subprocess.CalledProcessError):
        pass
    try:
        names = sorted(os.listdir(DIRECTORY))
    except FileNotFoundError:
        return []
    out = []
    for name in names:
        if not is_chain_record_file(name):
            continue
        rec = read(os.path.join(DIRECTORY, name), persist_dead=persist_dead)
        if not rec or not isinstance(rec.get('state'), str) or not isinstance(rec.get('id'), str):
            continue
        if common and isinstance(rec.get('repo'), str) and os.path.realpath(rec['repo']) == common:
            out.append(rec)
            continue
        paths = [rec.get('root'), rec.get('logs_root')] + list(rec.get('roots') or [])
        for path in paths:
            if not isinstance(path, str):
                continue
            real = os.path.realpath(path)
            if real == here or real.startswith(here + os.sep) or here.startswith(real + os.sep):
                out.append(rec)
                break
    return out


def live_records():
    try:
        names = sorted(os.listdir(DIRECTORY))
    except FileNotFoundError:
        return []
    return [r for name in names if is_chain_record_file(name)
            for r in [read(os.path.join(DIRECTORY, name))]
            if r and r.get('state') == 'running']


def owner(args):
    if len(args) != 1:
        return 2
    for record in live_records():
        ident = record['id']
        # This prevents accidental PM relaunches, not hostile workers.
        if args[0] in owned_run_ids(ident) and os.environ.get('AGENT_CHAIN_OWNER') != ident:
            print('agent-run: agent-chain %s is running (phase %s); stop it first: agent-stop %s' %
                  (ident, record.get('phase', 'starting'), ident), file=sys.stderr)
            return 3
    return 0


def stop_review(args):
    if len(args) != 1:
        return 2
    record = read(os.path.join(DIRECTORY, args[0] + '.json'))
    if not record:
        print('agent-chain: unknown ID ' + args[0], file=sys.stderr)
        return 2
    state = record.get('state', '')
    if state == 'running':
        if record.get('phase') != 'review':
            print('agent-chain: cannot replace reviewer during phase ' + str(record.get('phase')), file=sys.stderr)
            return 2
        return stop(args)
    if not replaceable(state, *entry_flags(args[0])):
        print('agent-chain: cannot replace reviewer in state ' + state, file=sys.stderr)
        return 2
    return 0


def stop(args):
    if len(args) > 1:
        return 2
    if not args:
        failures = 0
        for item in live_records():
            if not re.fullmatch(r'[A-Za-z0-9._-]+', str(item.get('id', ''))):
                continue
            with record_lock(item['id']):
                failures |= stop([item['id']])
        return failures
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
                if run_id not in owned_run_ids(ident):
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
            attempts = record.get('review_attempts') or []
            if record.get('phase') == 'review' and attempts and not attempts[-1].get('end'):
                attempts[-1].update(end=now().isoformat(), elapsed=elapsed(attempts[-1].get('start')), end_reason='stopped')
            record.update(state=state, phase='done')
            write(record)
            try:
                pipeline.mark_dead(ident, state, directory=DIRECTORY)
            except OSError:
                pass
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
    if args[0] in ('admit', 'finish', 'phase', 'review-start', 'review-end', 'archive', 'stop', 'stop-review') and len(args) > 1 and re.fullmatch(r'[A-Za-z0-9._-]+', args[1]):
        with record_lock(args[1]):
            return dispatch(args)
    return dispatch(args)


def dispatch(args):
    if args[0] == 'owner':
        return owner(args[1:])
    if args[0] == 'stop':
        return stop(args[1:])
    if args[0] == 'stop-review':
        return stop_review(args[1:])
    if args[0] == 'admit':
        return admit(args[1:])
    if args[0] == 'finish':
        record = read(os.path.join(DIRECTORY, args[1] + '.json'))
        if record:
            record['state'] = args[2]; record['phase'] = 'done'; record['ended'] = now().isoformat(); write(record)
        return 0
    if args[0] == 'phase':
        return phase(args[1:])
    if args[0] == 'review-start':
        return review_start(args[1:])
    if args[0] == 'review-end':
        return review_end(args[1:])
    if args[0] == 'review-timer':
        return review_timer(args[1:])
    if args[0] == 'archive':
        return archive(args[1:])
    if args[0] == 'attempt-summary':
        attempt_summary(args[1]); return 0
    if args[0] == 'wait':
        return wait(args[1:])
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))

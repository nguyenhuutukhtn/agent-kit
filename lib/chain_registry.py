#!/usr/bin/env python3
"""Admission and batch waiting for chain records (admission is externally locked)."""
import datetime
import contextlib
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
from typing import Any

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from brief_lint import header_segment, owns_paths
from agentkit import chain_watch
from agentkit.chain.policy import replaceable, review_verdict_state
from agentkit.chain.registry_activity import chain_activity
from agentkit.chain.registry_support import entry_flags, is_chain_record_file, owned_run_ids, record_account, registry_elapsed as elapsed, registry_now as now, reset_admitted_pipeline
from agentkit.shared import chain_state, records
from agentkit.shared.paths import overlap
from agentkit.shared.verdict import parse as parse_verdict
import models
import pipeline
import quality
import runstatus
import safefile

DIRECTORY = os.path.join(os.environ.get('AGENT_RUNS_DIR') or os.path.expanduser('~/.agent-runs'), 'chains')
_pipeline: Any = pipeline


@contextlib.contextmanager
def record_lock(ident):
    from agentkit.shared.lock import locked
    os.makedirs(DIRECTORY, exist_ok=True)
    with locked(os.path.join(DIRECTORY, '.' + ident + '.lock')):
        yield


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


def probe(pid, started):
    if not started:
        return False
    try:
        os.kill(int(pid), 0)
    except ProcessLookupError:
        return False
    except OSError:
        return None
    try:
        current = process_start(pid)
    except (OSError, subprocess.SubprocessError):
        return None
    return None if current is None else current == started


def dead_state(record, path):
    rec_dir = os.path.dirname(path) or DIRECTORY
    stage = _pipeline.running_stage(record['id'], directory=rec_dir) if isinstance(record.get('id'), str) else None
    return ('NEEDS-PM: chain died in ' + stage) if stage else 'NEEDS-PM: chain died'


def persist_dead(ident, path):
    """Persist a definite dead probe under the record lock after re-reading and re-probing.

    Args:
        ident: Chain identifier.
        path: Chain registry record path.
    """
    with record_lock(ident):
        try:
            with open(path, encoding=chain_state.TEXT_ENCODING) as f:
                record = records.parse_data(records.ChainRecord, f.read())
            if not record or record.get(chain_state.STATE_FIELD) != chain_state.RUNNING or probe(record['pid'], record.get('pid_start')) is not False:
                return False
            state = dead_state(record, path)
            try:
                _pipeline.mark_dead(ident, state, directory=os.path.dirname(path) or DIRECTORY, create=True)
            except OSError as exc:
                print('agent-chain: pipeline mark_dead failed for %s: %s' % (ident, exc), file=sys.stderr)
                return False
            record[chain_state.STATE_FIELD] = chain_state.LIFECYCLE_DONE
            try:
                write(record)
            except OSError:
                pass
            return True
        except (OSError, ValueError, KeyError, TypeError):
            return False


def _read_persist(path: str) -> Any:
    record = read(path)
    if record and record.get(chain_state.STATE_FIELD, '').startswith(chain_state.CHAIN_DIED):
        persist_dead(record['id'], path)
    return record


def _load(path: str, check_live: bool = True, persist_dead: bool = False) -> Any:
    """Load a record and apply the live-process probe.

    Returns:
        Tuple of record and dead flag, or None when unreadable.
    """
    try:
        with open(path, encoding=chain_state.TEXT_ENCODING) as f:
            record = records.parse_data(records.ChainRecord, f.read())
        if record is None:
            return None
        if check_live and chain_state.STATE_FIELD not in record:
            return None
        directory = os.path.dirname(path) or DIRECTORY
        ident = record.get('id')
        pipeline_state = chain_state.pipeline_state(ident, directory) if isinstance(ident, str) else None
        effective = pipeline_state if pipeline_state is not None else record.get(chain_state.STATE_FIELD)
        if check_live and record.get(chain_state.STATE_FIELD) == chain_state.RUNNING and not chain_state.terminal_state(effective) and probe(record['pid'], record.get('pid_start')) is False:
            state = dead_state(record, path)
            if persist_dead:
                globals()['persist_dead'](ident, path)
            return dict(record, state=state), True
        return record, False
    except (OSError, ValueError, KeyError, TypeError):
        return None


def read(path: str, check_live: bool = True, persist_dead: bool = False, project: bool = True) -> Any:
    """Read one chain record with the pipeline state projected over the legacy field.

    Args:
        path: Chain registry record path.
        check_live: Probe the recorded process and report dead chains as died.
        persist_dead: Persist a definite dead probe and pipeline state update.
        project: Overlay the effective pipeline state instead of returning raw fields.

    """
    loaded = _load(path, check_live, persist_dead)
    if loaded is None:
        return None
    record, dead = loaded
    if not project or dead:
        return record
    return chain_state.project_record(record, os.path.dirname(path) or DIRECTORY)


def _read_wait(path: str) -> tuple[Any, bool]:
    """Read one record for --wait, returning it projected and whether its registry lifecycle is running."""
    loaded = _load(path)
    if loaded is None:
        return None, False
    record, dead = loaded
    directory = os.path.dirname(path) or DIRECTORY
    projected = record if dead else chain_state.project_record(record, directory)
    if projected and projected.get(chain_state.STATE_FIELD, '').startswith(chain_state.CHAIN_DIED):
        persist_dead(projected['id'], path)
    return projected, record.get(chain_state.STATE_FIELD) == chain_state.RUNNING


def write(record):
    model = record if isinstance(record, records.ChainRecord) else records.ChainRecord.from_data(record)
    os.makedirs(DIRECTORY, exist_ok=True)
    fd, temp = tempfile.mkstemp(dir=DIRECTORY, prefix='.chain-')
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as f:
            json.dump(model.dump(), f)
        os.replace(temp, os.path.join(DIRECTORY, model.dump()['id'] + '.json'))
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


def admit(args):
    """Admit a chain process and write its initial record.

    Args:
        args: Chain admission arguments in positional order.
    """
    ident, repo, root, pid, pool, brief, maximum = args[:7]
    logs_root = args[7] if len(args) > 7 else root
    roots = json.loads(args[8]) if len(args) > 8 else [root]
    account = args[11] if len(args) > 11 else ''
    if account == 'auto':
        account = ''
    try:
        with open(brief, encoding=chain_state.TEXT_ENCODING) as f:
            segment = header_segment(f.read(), 'Owns') or ''
    except OSError:
        # A rerun whose brief vanished keeps the Owns of the previous record.
        previous = read(os.path.join(DIRECTORY, ident + chain_state.JSON_SUFFIX), check_live=False) or {}
        segment = ', '.join(previous.get('owns_raw') or previous.get('owns') or [])
    owns = []
    raw_owns = [re.sub(r'^(?:\./)+', '', p).rstrip('/') for p in owns_paths(segment)]
    for path in owns_paths(segment):
        path = re.sub(r'^(?:\./)+', '', path).rstrip('/')
        parts = path.split('/')
        parts = parts[:next((i for i, part in enumerate(parts) if re.search(r'[*?\[]', part)), len(parts))]
        owns.append('/'.join(parts))
    os.makedirs(DIRECTORY, exist_ok=True)
    all_live = [r for name in sorted(os.listdir(DIRECTORY)) if is_chain_record_file(name) for r in [read(os.path.join(DIRECTORY, name), project=False)] if r and r.get(chain_state.STATE_FIELD) == chain_state.RUNNING]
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
        shared = sorted({a if len(a) >= len(b) else b for a in raw_owns for b in other.get('owns_raw', other.get('owns', [])) if overlap(a, b)})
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
                same_account = [r for r in same_pool if record_account(r, runstatus) == account]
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
    old = read(os.path.join(DIRECTORY, ident + chain_state.JSON_SUFFIX), check_live=False) if len(args) > 9 and args[9] in ('replace', 'rerun') else None
    record = dict(id=ident, repo=repo, root=root, roots=roots, logs_root=logs_root, pid=int(pid), pid_start=pid_start, pool=pool, owns=owns, owns_raw=raw_owns, brief=brief, started=datetime.datetime.now(datetime.timezone.utc).isoformat(), state=chain_state.RUNNING, phase='starting')
    if os.environ.get('AGENT_KIT_RELEASE'):
        record['release'] = os.environ['AGENT_KIT_RELEASE']
    if account:
        record['account'] = account
    if len(args) > 10 and args[10] == 'none':
        record['reviewer'] = 'none'
    if old:
        record['review_attempts'], record['timings'] = old.get('review_attempts', []), old.get('timings', [])
    try:
        reset_admitted_pipeline(ident, DIRECTORY, _pipeline.update_top)
    except OSError as exc:
        print('agent-chain: pipeline admit failed for %s: %s' % (ident, exc), file=sys.stderr)
        return 2
    write(record)
    return 0


def review_start(args):
    """Start a reviewer attempt and return its start timestamp.

    Args:
        args: Positional ``ident reviewer target cap effort`` values.

    """
    ident, reviewer, target, cap, effort = args
    record = read(os.path.join(DIRECTORY, ident + chain_state.JSON_SUFFIX), check_live=False, project=False)
    if not record or record.get(chain_state.STATE_FIELD) != chain_state.RUNNING:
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
    """Record the end of the current reviewer attempt.

    Args:
        args: Positional ``ident reason verdict`` values.

    """
    ident, reason, verdict = args
    record = read(os.path.join(DIRECTORY, ident + chain_state.JSON_SUFFIX), check_live=False, project=False)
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
    """Fire the review over-target warning when the attempt still matches.

    Args:
        ident: Chain identifier.
        pid: Parent chain process ID.
        started: Review start timestamp.

    Returns:
        None when the timer conditions no longer match.
    """
    record = read(os.path.join(DIRECTORY, ident + chain_state.JSON_SUFFIX), project=False)
    if not record or record.get(chain_state.STATE_FIELD) != chain_state.RUNNING or record.get(chain_state.PHASE_FIELD) != 'review' or str(record.get('pid')) != pid or record.get('review_started') != started or record.get('review_over_target') or not record.get('review_attempts') or record['review_attempts'][-1].get('end'):
        return None
    age = chain_activity(record, runstatus)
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
    """Archive the last reviewer output and close its attempt record.

    Args:
        args: Positional ``ident reason`` values.

    """
    ident, reason = args
    path = os.path.join(DIRECTORY, ident + chain_state.JSON_SUFFIX)
    record = read(path, check_live=False, project=False)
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
                archived_verdict = parse_verdict(data.decode(chain_state.TEXT_ENCODING, 'replace'), ('PASS', 'FIX'))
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
    """Update the process phase facts of a live chain record.

    Args:
        args: Positional ``ident phase [detail]`` values.

    """
    if len(args) < 2:
        return 2
    record = read(os.path.join(DIRECTORY, args[0] + chain_state.JSON_SUFFIX), check_live=False, project=False)
    if record and record[chain_state.STATE_FIELD] == chain_state.RUNNING:
        detail = args[2] if len(args) > 2 else ''
        record.update(phase=args[1], phase_detail=re.sub(r'[\x00-\x1f\x7f-\x9f]', ' ', detail)[:200],
                      phase_started=datetime.datetime.now(datetime.timezone.utc).isoformat())
        write(record)
    return 0

def _stale(ident, record, live, context):
    """Return True when a --new wait treats the record as an old terminal run."""
    if not context['new'] or ident in context['exempt']:
        return False
    if live or live_replacement(ident):
        context['exempt'].add(ident)
        return False
    started = record.get('started')
    if ident not in context['first_terminal']:
        moment = chain_watch.parse_time(started)
        if moment is None:
            context['first_terminal'][ident] = None
            return True
        if moment >= context['fresh_cutoff']:
            context['exempt'].add(ident)
            return False
        context['first_terminal'][ident] = started
        return True
    if context['first_terminal'][ident] == started:
        return True
    # A changed `started` means the chain was relaunched: no longer the previous run.
    context['exempt'].add(ident)
    return False


def wait(args):
    """Wait for chain records to reach terminal states and print their states.

    Args:
        args: Wait CLI arguments (IDs, ``--all``, ``--new``, ``--minutes``, count).

    Returns:
        The wait exit code.
    """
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
    new = new and not every  # --all never watches old terminal records, so --new is moot
    began = now()
    # `--new` after a relaunch: a terminal record that started well before this wait belongs to the
    # previous run. Treat it as not registered until a newer record replaces it.
    fresh_cutoff = began - datetime.timedelta(seconds=30)
    # Staleness is decided once per ID, from the first poll that saw the record: a chain that was
    # running or fresh when the wait began and goes terminal later is still the chain this wait is
    # about (the PM reruns `--wait --new` after a question on a long chain). Only a record that
    # stays terminal with the `started` seen at first sight stays stale for the whole wait.
    stale_context = {'new': new, 'exempt': set(), 'first_terminal': {}, 'fresh_cutoff': fresh_cutoff}
    deadline = time.monotonic() + minutes * 60
    register_seconds = chain_watch.env_seconds(os.environ.get('AGENT_CHAIN_WAIT_REGISTER_SECONDS'), 60)
    poll_seconds = chain_watch.env_seconds(os.environ.get('AGENT_CHAIN_WAIT_POLL_SECONDS'), 2, positive=True)
    register_deadline = time.monotonic() + max(0, register_seconds)
    initial = repo_chains() if every else [read(os.path.join(DIRECTORY, x + chain_state.JSON_SUFFIX)) for x in args]
    seen_over = {r['id']: r.get('review_started') for r in initial if r and r.get('review_over_target')}
    while True:
        if every:
            watched += [r['id'] for r in repo_chains(persist_dead=True) if r['id'] not in watched and chain_watch.should_watch(r, fresh_cutoff)]
            args = list(watched)
            if not args:
                if time.monotonic() >= register_deadline:
                    print('no chains to watch', file=sys.stderr)
                    return 2
                time.sleep(poll_seconds)
                continue
        pairs = [_read_wait(os.path.join(DIRECTORY, x + chain_state.JSON_SUFFIX)) for x in args]
        records = [record for record, _live in pairs]
        alive = [live for _record, live in pairs]
        missing = [ident for ident, record, live in zip(args, records, alive) if record is None or _stale(ident, record, live, stale_context)]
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
                        print(record['id'], record[chain_state.STATE_FIELD])
                        if record[chain_state.STATE_FIELD] != chain_state.RUNNING:
                            print('chain: ' + os.path.join(record.get('logs_root', record['root']), 'build/logs', record['id'] + '.chain.md'))
                return 7 if unknown else 2
            time.sleep(min(poll_seconds, max(0, register_deadline - time.monotonic())))
            continue
        crossed = [r for r, live in zip(records, alive) if live and r.get(chain_state.PHASE_FIELD) == 'review' and r.get('review_over_target') and (r['id'] not in seen_over or seen_over[r['id']] != r.get('review_started'))]
        held_questions = {}
        for ident, rec, live in zip(args, records, alive):
            if rec and live:
                q = pipeline.held_question(ident, directory=DIRECTORY)
                if q is not None:
                    held_questions[ident] = q
        asking = [x for x in args if x in held_questions or ((r := runstatus.read_record(x)) and runstatus.line(r).endswith(' asking'))]
        states = [r[chain_state.STATE_FIELD] for r in records]
        # A replacement owns this marker from before stopping until readmission. Avoid
        # reporting the intentional stopped state in the handoff window.
        for index, record in enumerate(records):
            if not states[index].startswith('NEEDS-PM'):
                continue
            if live_replacement(record['id']):
                states[index] = chain_state.RUNNING
        done = any(s.startswith('READY') for s in states) if every else all(s.startswith('READY') for s in states)
        code = 6 if any(s.startswith('NEEDS-PM') for s in states) else 4 if asking else 5 if crossed else 0 if done else 3 if time.monotonic() >= deadline else None
        if code is not None:
            for r in records:
                print(r['id'], r[chain_state.STATE_FIELD])
                if r[chain_state.STATE_FIELD] != chain_state.RUNNING:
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
                                question = f.read(4096).decode(chain_state.TEXT_ENCODING, 'replace')
                        finally:
                            os.close(directory)
                        question = ''.join(' ' if c == '\n' else c for c in question if c in '\n\t' or 32 <= ord(c) < 127 or ord(c) > 127).strip()[:300]
                    except (OSError, SystemExit, KeyError):
                        question = '(unavailable: unsafe or unreadable ask file)'
                print('question: ' + (question or '(empty ask file)'))
            if code == 5:
                r = crossed[0]
                reviewer, cap, started = r.get('reviewer') or 'unknown', r.get('review_cap') or 'unknown', r.get('review_started')
                print('review over target: %s reviewer %s elapsed %sm cap %sm last activity %s; replace: agent-chain --replace-reviewer %s --reviewer %s' % (r['id'], reviewer, elapsed(started) // 60, cap, chain_activity(r, runstatus), r['id'], reviewer))
            return code
        time.sleep(poll_seconds)

def repo_chains(persist_dead=False):
    """Chain records whose root belongs to the current repo/workspace."""
    def git(*cmd):
        try:
            return os.path.realpath(subprocess.check_output(['git', *cmd], stderr=subprocess.DEVNULL, text=True).strip())
        except (OSError, subprocess.CalledProcessError):
            return None
    here = git('rev-parse', '--show-toplevel') or os.path.realpath(os.getcwd())
    common = git('rev-parse', '--path-format=absolute', '--git-common-dir')
    try:
        names = sorted(os.listdir(DIRECTORY))
    except FileNotFoundError:
        return []
    recs = [_read_persist(os.path.join(DIRECTORY, n)) if persist_dead else read(os.path.join(DIRECTORY, n)) for n in names if is_chain_record_file(n)]
    return [r for r in recs if chain_watch.in_repo(r, here, common)]

def live_records():
    """Return records whose registry lifecycle state is running."""
    try:
        names = sorted(os.listdir(DIRECTORY))
    except FileNotFoundError:
        return []
    records = [read(os.path.join(DIRECTORY, name), project=False) for name in names if is_chain_record_file(name)]
    return [r for r in records if r and r.get(chain_state.STATE_FIELD) == chain_state.RUNNING]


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
    """Stop a live review if in review phase, else check replaceable.

    Args:
        args: Chain identifier list.
    """
    if len(args) != 1:
        return 2
    record = read(os.path.join(DIRECTORY, args[0] + chain_state.JSON_SUFFIX))
    if not record:
        print('agent-chain: unknown ID ' + args[0], file=sys.stderr)
        return 2
    state = record.get(chain_state.STATE_FIELD, '')
    if state == chain_state.RUNNING:
        if record.get(chain_state.PHASE_FIELD) != 'review':
            print('agent-chain: cannot replace reviewer during phase ' + str(record.get(chain_state.PHASE_FIELD)), file=sys.stderr)
            return 2
        return stop(args)
    if not replaceable(state, *entry_flags(args[0], DIRECTORY)):
        print('agent-chain: cannot replace reviewer in state ' + state, file=sys.stderr)
        return 2
    return 0


def stop(args):
    """Stop matching live chains, mark their pipeline state stopped, and update reports.

    Args:
        args: Optional chain identifier to stop.

    """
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
                if run and runstatus.derive(run) == chain_state.RUNNING:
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
            if record.get(chain_state.PHASE_FIELD) == 'review' and attempts and not attempts[-1].get('end'):
                attempts[-1].update(end=now().isoformat(), elapsed=elapsed(attempts[-1].get('start')), end_reason='stopped')
            try:
                pipeline.mark_dead(ident, state, directory=DIRECTORY, create=True)
            except OSError as exc:
                print('agent-stop: pipeline stop failed for %s: %s' % (ident, exc), file=sys.stderr)
                failures = 1
            record.update(state=chain_state.LIFECYCLE_DONE, phase=chain_state.LIFECYCLE_DONE)
            write(record)
            directory = safefile.logs_fd(os.path.abspath(record.get('logs_root', record['root'])))
            try:
                name = ident + '.chain.md'
                try:
                    with os.fdopen(safefile.open_file(directory, name, os.O_RDONLY), 'r', encoding=chain_state.TEXT_ENCODING) as f:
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
    """Dispatch one chain registry command.

    Args:
        args: Command name and positional arguments.

    """
    if args[0] == 'owner':
        return owner(args[1:])
    if args[0] == 'stop':
        return stop(args[1:])
    if args[0] == 'stop-review':
        return stop_review(args[1:])
    if args[0] == 'admit':
        return admit(args[1:])
    if args[0] == 'finish':
        record = read(os.path.join(DIRECTORY, args[1] + chain_state.JSON_SUFFIX), project=False)
        if record:
            record[chain_state.STATE_FIELD] = chain_state.LIFECYCLE_DONE; record[chain_state.PHASE_FIELD] = chain_state.LIFECYCLE_DONE; record['ended'] = now().isoformat(); write(record)
        return 0
    if args[0] == chain_state.PHASE_FIELD:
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

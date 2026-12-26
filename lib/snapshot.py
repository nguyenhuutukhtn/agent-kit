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
import tempfile
import time
from urllib.parse import urlsplit

import chain_registry
import close
import redact
import runstatus
import safefile
from agentkit.shared import pipeline_view

ID = re.compile(r'^[A-Za-z0-9._-]+$')
RUNS = os.environ.get('AGENT_RUNS_DIR') or os.path.expanduser('~/.agent-runs')
NOW = datetime.datetime.now(datetime.timezone.utc)


def timestamp(value):
    try:
        dt = datetime.datetime.fromisoformat(value.replace('Z', '+00:00'))
        return dt.replace(tzinfo=datetime.timezone.utc) if dt.tzinfo is None else dt
    except (ValueError, TypeError, AttributeError):
        return datetime.datetime.min.replace(tzinfo=datetime.timezone.utc)



def inside(root, path):
    try:
        root, path = os.path.realpath(root), os.path.realpath(path)
        return os.path.commonpath((root, path)) == root
    except (OSError, ValueError, TypeError):
        return False


def chain_end(record):
    state = record.get('state')
    return record.get('ended') or (record.get('phase_started') if isinstance(state, str) and state.startswith(('READY', 'NEEDS-PM', 'FAILED')) else None)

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
PM_DETAIL = (('design finding', 'design'), ('verify failed', 'verify failed'), ('verify timeout', 'verify timeout'), ('verify env', 'verify env'), ('FIX without precise findings', 'unclear findings'))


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
    if chain_end(record):
        row['phase_started'] = chain_end(record)
    attempts = record.get('review_attempts')
    row['review_attempts'] = len(attempts) if isinstance(attempts, list) else 0
    state = record.get('state')
    kind, label, detail = classify(state, record.get('phase'))
    phase = record.get('phase')
    step = 4 if isinstance(state, str) and state.startswith('READY') else STEPS.get(phase) or state_step(state)
    row.update(repo=repo_name(record.get('root')), kind=kind, label=label, detail=detail, step=step, pipeline=pipeline_view.chain_pipeline(RUNS, record.get('id')), title=chain_title(record), coder=run_agent(record.get('id')), reviewer=run_agent(f"{record.get('id')}-review"))
    return row


def run_agent(ident):
    if not isinstance(ident, str) or not ID.fullmatch(ident):
        return None
    try:
        with open(os.path.join(RUNS, ident + '.run.json'), encoding='utf-8') as f:
            agent = json.load(f).get('agent')
    except (OSError, ValueError, AttributeError):
        return None
    return agent if isinstance(agent, str) else None


def brief_file(record):
    ident = record.get('id') or ''
    root = record.get('logs_root') or record.get('repo') or record.get('root')
    paths = [record['brief']] if isinstance(record.get('brief'), str) else []
    if isinstance(root, str) and ID.fullmatch(ident):
        paths.append(os.path.join(root, 'docs', 'archive', 'tasks', ident + '.md'))
    for path in paths:
        if path.endswith('.md') and inside(root, path) and os.path.isfile(path):
            try:
                with open(path, encoding='utf-8', errors='replace') as f:
                    return redact.redact(f.read(65536), limit=None)
            except OSError:
                return None
    brief = record.get('brief')
    if isinstance(root, str) and isinstance(brief, str) and brief.endswith('.md') and inside(root, brief):
        rel = os.path.relpath(brief, root)
        if not rel.startswith('..'):
            try:
                out = subprocess.run(['git', '-C', root, 'log', '--all', '-1', '--format=%H', '--diff-filter=D', '--', rel],
                                     capture_output=True, text=True, timeout=5).stdout.strip()
                if out:
                    text = subprocess.run(['git', '-C', root, 'show', f'{out}^:{rel}'], capture_output=True, text=True,
                                          errors='replace', timeout=5).stdout
                    return redact.redact(text[:65536], limit=None) or None
            except (OSError, subprocess.SubprocessError):
                return None
    return None


IMAGE_EXT = {'.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.webp': 'image/webp', '.gif': 'image/gif'}


def shots_dir(record):
    ident = record.get('id') or ''
    root = record.get('logs_root') or record.get('repo') or record.get('root')
    if not isinstance(root, str) or not ID.fullmatch(ident) or ident in ('.', '..'):
        return None
    scratch = os.path.join(root, 'build', 'scratch')
    path = os.path.join(scratch, ident)
    return path if inside(root, scratch) and inside(scratch, path) and os.path.isdir(path) else None


def list_shots(record):
    base = shots_dir(record)
    found = []
    if not base:
        return found
    for dirpath, dirnames, filenames in os.walk(base):
        dirnames[:] = sorted(d for d in dirnames if d not in ('node_modules', '.git') and not d.startswith('.'))
        if dirpath[len(base):].count(os.sep) > 3:
            dirnames[:] = []
        for name in sorted(filenames):
            full = os.path.join(dirpath, name)
            try:
                if os.path.splitext(name)[1].lower() in IMAGE_EXT and not os.path.islink(full) and os.path.getsize(full) <= 8 << 20:
                    found.append(os.path.relpath(full, base))
            except OSError:
                continue
            if len(found) >= 24:
                return found
    return found


def read_shot(record, name):
    base = shots_dir(record)
    if not base or os.path.splitext(name)[1].lower() not in IMAGE_EXT:
        return None
    full = os.path.realpath(os.path.join(base, name))
    if os.path.commonpath((os.path.realpath(base), full)) != os.path.realpath(base) or not os.path.isfile(full) or os.path.getsize(full) > 8 << 20:
        return None
    import base64
    with open(full, 'rb') as f:
        return f'data:{IMAGE_EXT[os.path.splitext(name)[1].lower()]};base64,' + base64.b64encode(f.read()).decode()


def repo_dirs(record):
    dirs = []
    roots = record.get('roots') if isinstance(record.get('roots'), list) else [record.get('root')]
    for root in roots:
        if not isinstance(root, str):
            continue
        if '/wt/' in root:
            base, rest = root.split('/wt/', 1)
            root = os.path.join(base, rest.split('@', 1)[0])
        if not os.path.isdir(root):
            root = record.get('repo') if isinstance(record.get('repo'), str) else None
        if root and os.path.isdir(root):
            root = os.path.realpath(root)
            if root not in dirs:
                dirs.append(root)
    return dirs


def find_links(record):
    ident, links = record.get('id'), []
    branch = f'task/{ident}'
    deadline = time.monotonic() + 45
    for path in repo_dirs(record):
        try:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            check = subprocess.run(['git', '-C', path, 'rev-parse', '--is-inside-work-tree'], capture_output=True, text=True, timeout=min(5, remaining))
            if check.returncode or check.stdout.strip() != 'true':
                continue
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            remote = subprocess.run(['git', '-C', path, 'remote', 'get-url', 'origin'], capture_output=True, text=True, timeout=min(5, remaining)).stdout.strip()
            if not remote:
                continue
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            if 'github.com' in remote:
                out = subprocess.run(['gh', 'pr', 'list', '--head', branch, '--state', 'all', '--json', 'url,state,title'],
                                     cwd=path, capture_output=True, text=True, timeout=min(25, remaining)).stdout
                items = [(m.get('url'), m.get('state'), m.get('title')) for m in json.loads(out or '[]')]
            else:
                out = subprocess.run(['glab', 'mr', 'list', '--source-branch', branch, '--all', '-F', 'json'],
                                     cwd=path, capture_output=True, text=True, timeout=min(25, remaining)).stdout
                items = [(m.get('web_url'), m.get('state'), m.get('title')) for m in json.loads(out or '[]')]
        except (OSError, ValueError, subprocess.SubprocessError, AttributeError):
            continue
        for url, state, title in items:
            if isinstance(url, str) and url.startswith('https://'):
                links.append(dict(repo=os.path.basename(path), url=url, state=str(state or '').lower(), title=redact.redact(str(title or ''), limit=120)))
    return links


def report_file(record):
    ident = record.get('id') or ''
    root = record.get('logs_root') or record.get('repo') or record.get('root')
    if not isinstance(root, str) or not ID.fullmatch(ident):
        return None
    for rel in (os.path.join('docs', 'reports', ident + '.md'), os.path.join('docs', 'archive', 'reports', ident + '.md')):
        path = os.path.join(root, rel)
        if inside(root, path) and os.path.isfile(path):
            try:
                with open(path, encoding='utf-8', errors='replace') as f:
                    return redact.redact(f.read(65536), limit=None)
            except OSError:
                return None
    return None


def review_text(full):
    if not full:
        return None
    checks, verdict, reviewer, out, grab = [], None, None, [], False
    for line in full.splitlines():
        if line.startswith(('Verify PASS:', 'Verify FAIL:', 'Verify FLAKY:')):
            checks.append('- ' + ('\u2705 ' if 'PASS' in line[:12] else '\u274c ') + line.split(':', 1)[1].strip()[:160])
        elif line.startswith('Verdict:') and verdict is None:
            verdict = line[8:].strip()
        elif line.startswith('Reviewer:') and reviewer is None:
            reviewer = line[9:].strip().strip('`').split(' ')[0]
        elif line.strip() == 'Reviewer output:':
            grab = True
        elif line.strip() == 'Fix round diff stat:':
            grab = False
        elif grab:
            out.append(line)
    parts = [f"**Verdict:** {verdict or 'none'} \u00b7 **Reviewer:** {reviewer or 'none'}"]
    if checks:
        parts.append('**Automatic checks (Verify)**\n' + '\n'.join(dict.fromkeys(checks)))
    if any(l.strip() for l in out):
        parts.append('**Reviewer report**\n\n' + '\n'.join(out).strip())
    return redact.redact('\n\n'.join(parts)[:65536], limit=None)


def run_record(ident):
    try:
        with open(os.path.join(RUNS, ident + '.run.json'), encoding='utf-8') as f:
            rec = json.load(f)
        return rec if isinstance(rec, dict) else None
    except (OSError, ValueError):
        return None


def minutes(a, b):
    ta, tb = timestamp(a), timestamp(b)
    if ta.year < 2000 or tb.year < 2000 or tb < ta:
        return None
    return round((tb - ta).total_seconds() / 60, 1)


def chain_timing(record):
    ident = record.get('id') or ''
    coder, review, fix = run_record(ident), run_record(ident + '-review'), run_record(ident + '-fix')
    steps = []
    if coder:
        steps.append(('Code', minutes(coder.get('started'), coder.get('ended'))))
    if coder and review:
        steps.append(('Verify', minutes(coder.get('ended'), review.get('started'))))
    if review:
        steps.append(('Review', minutes(review.get('started'), review.get('ended'))))
    if fix:
        steps.append(('Fix', minutes(fix.get('started'), fix.get('ended'))))
    end = chain_end(record) if record.get('state') != 'running' else NOW.isoformat()
    total = minutes(record.get('started'), end)
    steps = [dict(name=n, minutes=m) for n, m in steps if m is not None]
    spent = sum(x['minutes'] for x in steps)
    if not steps or not total or steps[0]['name'] != 'Code' or steps[0]['minutes'] < 1 or spent > total * 1.05 or spent < total * 0.5:
        return None
    if not any(x['name'] == 'Verify' for x in steps) and total - spent >= 0.5:
        steps.insert(1, dict(name='Verify', minutes=round(total - spent, 1)))
    return dict(steps=steps, total=total)


def chain_cost(record):
    ident = record.get('id') or ''
    root = record.get('logs_root') or record.get('repo') or record.get('root')
    if not isinstance(root, str):
        return None
    path = os.path.join(root, 'docs', 'token_log.md')
    if not inside(root, path):
        return None
    try:
        with open(path, encoding='utf-8', errors='replace') as f:
            rows = [l for l in f if l.startswith('|') and f'| {ident} |' in l]
    except OSError:
        return None
    if not rows:
        return None
    cells = [c.strip() for c in rows[-1].strip().strip('|').split('|')]
    if len(cells) < 4:
        return None
    text = re.sub(r'\s*\([^)]*\)', '', cells[3])
    return redact.redact(text, limit=140) or None


def chain_bug(record, brief):
    ident = record.get('id') or ''
    text = brief or ''
    url = None
    for match in re.finditer(r'https://[^\s<>]+', text):
        candidate = match.group(0).rstrip('>).,')
        try:
            host = (urlsplit(candidate).hostname or '').lower()
        except ValueError:
            continue
        if any(host == domain or host.endswith('.' + domain) for domain in ('meegle.com', 'feishu.cn', 'larksuite.com', 'feishu.com')):
            url = candidate
            break
    num = re.search(r'(?:Meegle|meegle)[ #:]*([0-9]{6,})', text) or (re.search(r'/([0-9]{6,})', url) if url else None)
    if not num and not url:
        return None
    root = record.get('logs_root') or record.get('repo') or record.get('root')
    posted = False
    path = os.path.join(root, 'build', 'logs', ident + '.tracker') if isinstance(root, str) else None
    if path and inside(root, path):
        try:
            with open(path, encoding='utf-8') as f:
                posted = any('done comment' in l for l in f)
        except OSError:
            pass
    return dict(id=num.group(1) if num else None, url=url.rstrip('>).,') if url else None, qc_posted=posted)


def week_stats(chains):
    done = [c for c in chains if isinstance(c.get('state'), str) and c['state'].startswith('READY')]
    first = [c for c in done if 'fix round' not in c['state']]
    totals = [m for m in (minutes(c.get('started'), chain_end(c)) for c in done) if m]
    return dict(shipped=len(done), first_pass=round(100 * len(first) / len(done)) if done else None,
                avg_minutes=round(sum(totals) / len(totals)) if totals else None)


VENDOR = {'codex': 'OpenAI', 'agy': 'Google', 'deepcode': 'DeepSeek', 'deepseek': 'DeepSeek', 'opencode': 'DeepSeek', 'claude': 'Anthropic', 'qwen': 'Alibaba'}


def vendor(agent, model):
    if isinstance(model, str) and model.startswith('claude'):
        return 'Anthropic'
    return VENDOR.get(agent or '', agent or '')


def chain_route(record, brief, full):
    head = {}
    for line in (brief or '').splitlines()[:12]:
        for part in line.split('\u00b7'):
            if ':' in part:
                k, v = part.split(':', 1)
                head[k.strip().lower()] = v.strip()
    def who(label):
        m = re.search(r'^' + label + r': `agent-(\w+) \S+(?:.*?--model (\S+))?', full or '', re.M)
        return (m.group(1), m.group(2)) if m else (None, None)
    c_agent, c_model = who('Coder')
    r_agent, r_model = who('Reviewer')
    if not c_agent:
        return None
    return dict(size=head.get('size'), lane=head.get('lane'), coder=c_model or c_agent, coder_vendor=vendor(c_agent, c_model),
                reviewer=(r_model or r_agent) if r_agent else None, reviewer_vendor=vendor(r_agent, r_model) if r_agent else None)


def feed(runs, chains):
    events = []
    for r in runs:
        ident = r.get('id') or ''
        if is_subagent(r) or not isinstance(ident, str) or r.get('agent') not in VENDOR or 'smoke' in ident:
            continue
        role = 'review' if ident.endswith('-review') else 'fix' if ident.endswith('-fix') else 'code'
        base = re.sub(r'-(review|fix)$', '', ident)
        who = vendor(r.get('agent'), r.get('model'))
        name = {'code': 'Developer', 'review': 'Reviewer', 'fix': 'Developer'}[role]
        verb = {'code': 'started coding', 'review': 'started reviewing', 'fix': 'started a fix round on'}[role]
        events.append((r.get('started'), role, f"{name} ({who}) {verb} {base}", base, repo_name(r.get('cwd'))))
        status = str(r.get('status') or '')
        if r.get('ended'):
            ok = status in ('exit 0', 'done')
            events.append((r.get('ended'), 'ok' if ok else 'warn', f"{name} finished {base}" if ok else f"{name} stopped on {base} ({status[:40]})", base, repo_name(r.get('cwd'))))
    for c in chains:
        st = str(c.get('state') or '')
        if st.startswith('READY'):
            events.append((chain_end(c), 'ready', f"{c.get('id')} passed all checks \u2192 ready for human merge", c.get('id'), repo_name(c.get('root'))))
        elif st.startswith('NEEDS-PM'):
            events.append((chain_end(c), 'pm', f"{c.get('id')} needs a PM decision: {st[9:].strip()[:50]}", c.get('id'), repo_name(c.get('root'))))
    events = [e for e in events if timestamp(e[0]).year > 2000]
    events.sort(key=lambda e: timestamp(e[0]), reverse=True)
    return [dict(at=timestamp(t).isoformat(), kind=k, text=redact.redact(x, limit=140), id=i, repo=rp) for t, k, x, i, rp in events[:20]]


def chain_title(record):
    ident = record.get('id') or ''
    brief = record.get('brief')
    root = record.get('logs_root') or record.get('repo') or record.get('root')
    briefs = [brief] if isinstance(brief, str) else []
    if isinstance(root, str):
        briefs.append(os.path.join(root, 'docs', 'archive', 'tasks', ident + '.md'))
    try:
        for brief in briefs:
            if not brief.endswith('.md') or not inside(root, brief) or not os.path.isfile(brief):
                continue
            with open(brief, encoding='utf-8', errors='replace') as f:
                line = f.readline().strip().lstrip('#').strip()
            line = re.sub(r'^' + re.escape(ident) + r'\s*[\u2014\u2013:-]+\s*', '', line)
            if line:
                return redact.redact(line, limit=110)
        brief = record.get('brief')
        if isinstance(root, str):
            report = os.path.join(root, 'docs', 'reports', ident + '.md')
            if inside(root, report) and os.path.isfile(report):
                with open(report, encoding='utf-8', errors='replace') as f:
                    for line in f:
                        if line.startswith('Changed:'):
                            return redact.redact(line[8:].strip(), limit=110) or None
        rel = os.path.relpath(brief, root) if isinstance(brief, str) and brief.endswith('.md') and inside(root, brief) else None
        if rel and not rel.startswith('..'):
            return git_title(root, rel, ident)
    except Exception:
        return None
    return None


TITLES = os.path.join(RUNS, '.titles.json')


def git_title(root, rel, ident):
    try:
        with open(TITLES, encoding='utf-8') as f:
            cache = json.load(f)
    except (OSError, ValueError):
        cache = {}
    if not isinstance(cache, dict):
        cache = {}
    if ident in cache:
        return cache[ident] if isinstance(cache[ident], str) and cache[ident] else None
    title = ''
    try:
        out = subprocess.run(['git', '-C', root, 'log', '--all', '-1', '--format=%H', '--diff-filter=D', '--', rel],
                             capture_output=True, text=True, timeout=5).stdout.strip()
        if out:
            text = subprocess.run(['git', '-C', root, 'show', f'{out}^:{rel}'], capture_output=True, text=True,
                                  errors='replace', timeout=5).stdout
            line = (text.splitlines() or [''])[0].strip().lstrip('#').strip()
            line = re.sub(r'^' + re.escape(ident) + r'\s*[\u2014\u2013:-]+\s*', '', line)
            title = redact.redact(line, limit=110) if line else ''
    except (OSError, subprocess.SubprocessError):
        return None
    cache[ident] = title
    try:
        tmp = None
        try:
            with tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', dir=os.path.dirname(TITLES), delete=False) as f:
                tmp = f.name
                json.dump(cache, f)
            os.replace(tmp, TITLES)
        finally:
            if tmp and os.path.exists(tmp):
                os.unlink(tmp)
    except OSError:
        pass
    return title or None


def activity(runs):
    hours = [0] * 24
    for r in runs:
        ts = timestamp(r.get('started'))
        if ts >= NOW - datetime.timedelta(days=30):
            hours[ts.astimezone().hour] += 1
    return hours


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
        if raw.strip() in ('Follow-ups (not blocking):', 'Fix rounds:', 'Open BLOCK findings:') or raw.startswith('Review levels:'):
            section = None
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
    if reason.startswith(('verify failed', 'verify timeout', 'verify env')):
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
    return state == 'running' or timestamp(chain_end(record) or record.get('ended') or record.get('started')) >= NOW - datetime.timedelta(days=7)


def token_snapshot():
    now = datetime.datetime.now().astimezone()
    override = os.environ.get('AGENT_KIT_SNAPSHOT_NOW')
    if override:
        now = datetime.datetime.fromisoformat(override.replace('Z', '+00:00')).astimezone()
    today = now.date()
    monday = today - datetime.timedelta(days=today.weekday())
    def month_offset(offset):
        n = today.year * 12 + today.month - 1 + offset
        return datetime.date(n // 12, n % 12 + 1, 1)
    starts = {'day': [today - datetime.timedelta(days=i) for i in range(13, -1, -1)],
              'week': [monday - datetime.timedelta(weeks=i) for i in range(7, -1, -1)],
              'month': [month_offset(-i) for i in range(5, -1, -1)]}
    series = {}
    for kind, dates in starts.items():
        rows = []
        for date in dates:
            iso = date.isocalendar()
            key = date.isoformat() if kind == 'day' else ('%04d-W%02d' % (iso[0], iso[1]) if kind == 'week' else date.strftime('%Y-%m'))
            label = date.strftime('%a %-d %b') if kind == 'day' else (date.strftime('%-d %b') if kind == 'week' else date.strftime('%b %Y'))
            rows.append(dict(key=key, label=label, start=date.isoformat(), input=0, cached=0, output=0, requests=0, projects=[]))
        series[kind] = rows
    runs, _ = records('', '.run.json')
    archived, _ = records('archive', '.run.json')
    roots = set()
    for run in runs + archived:
        path = run.get('cwd')
        if not isinstance(path, str) or not os.path.isdir(path):
            continue
        path = os.path.abspath(path)
        while not os.path.isdir(os.path.join(path, 'build', 'logs')) and not os.path.exists(os.path.join(path, '.git')):
            parent = os.path.dirname(path)
            if parent == path:
                break
            path = parent
        roots.add(path)
    skipped = 0
    for root in sorted(roots):
        try:
            directory = logs_fd(root)
        except OSError:
            continue
        try:
            names = [name for name in os.listdir(directory) if name.endswith('.usage.jsonl')]
        finally:
            os.close(directory)
        for name in names:
            try:
                with os.fdopen(safe_file(root, name), 'rb') as handle:
                    for line in handle:
                        try:
                            entry = json.loads(line.decode('utf-8'))
                            if isinstance(entry, dict) and entry.get('usage') is None:
                                continue
                            if not isinstance(entry, dict) or not isinstance(entry.get('usage'), dict):
                                raise ValueError('invalid entry')
                            date = datetime.datetime.fromisoformat(entry['time'].replace('Z', '+00:00')).astimezone().date()
                            usage = entry['usage']
                            provider = entry.get('provider') or usage.get('provider') or '-'
                            cached = close.ledger_number(usage, 'cached')
                            values = dict(input=close.ledger_number(usage, 'prompt') + (cached if provider in close.CACHED_OUTSIDE_PROMPT else 0), cached=cached, output=close.ledger_number(usage, 'output'), requests=close.ledger_number(usage, 'requests'))
                            keys = {'day': date.isoformat(), 'week': '%04d-W%02d' % date.isocalendar()[:2], 'month': date.strftime('%Y-%m')}
                            for kind, rows in series.items():
                                bucket = next((row for row in rows if row['key'] == keys[kind]), None)
                                if bucket is None:
                                    continue
                                project = next ( (p for p in bucket['projects'] if p['name'] == repo_name(root)), None)
                                if project is None:
                                    project = dict(name=repo_name(root), input=0, cached=0, output=0, requests=0)
                                    bucket['projects'].append(project)
                                for key, value in values.items():
                                    bucket[key] += value
                                    project[key] += value
                        except (ValueError, TypeError, KeyError, AttributeError, OverflowError, UnicodeError, RecursionError):
                            skipped += 1
            except (OSError, ValueError, SystemExit):
                skipped += 1
    for rows in series.values():
        for row in rows:
            row['projects'].sort(key=lambda p: (-(p['input'] + p['output']), p['name']))
    return dict(generated=now.isoformat(), skipped=skipped, series=series)


def main(args):
    if args == ['--tokens']:
        print(json.dumps(token_snapshot()))
        return 0
    if not args:
        runs, skipped = records('', '.run.json')
        chains, bad = records('chains', '.json', True)
        rows = [run_row(r) for r in runs]
        rows = [r for r in rows if recent(r, r['status'])]
        rows.sort(key=lambda r: (r['status'] == 'running', timestamp(r['started'])), reverse=True)
        rows_chain = [chain_row(c) for c in chains if recent(c, c.get('state'))]
        rows_chain.sort(key=lambda c: (c['state'] == 'running', timestamp(c['started'])), reverse=True)
        print(json.dumps(dict(generated=NOW.isoformat(), runs=rows[:50], chains=rows_chain[:50], skipped=skipped + bad, activity=activity(runs), stats=week_stats([c for c in chains if recent(c, c.get('state'))]), feed=feed([r for r in runs if recent(r, '')], [c for c in chains if recent(c, c.get('state'))]))))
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
    if len(args) == 2 and args[0] == '--links' and ID.fullmatch(args[1]):
        chains, _ = records('chains', '.json', True)
        chain = next((c for c in chains if c['id'] == args[1]), None)
        print(json.dumps(dict(id=args[1], links=find_links(chain) if chain else [])))
        return 0
    if len(args) == 3 and args[0] == '--image' and ID.fullmatch(args[1]):
        chains, _ = records('chains', '.json', True)
        chain = next((c for c in chains if c['id'] == args[1]), None)
        data = read_shot(chain, args[2]) if chain else None
        if not data:
            print('image not found', file=sys.stderr)
            return 1
        print(json.dumps(dict(id=args[1], name=args[2], data=data)))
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
    brief_text = brief_file(chain) if chain else None
    print(json.dumps(dict(id=ident, route=chain_route(chain, brief_text, full) if chain else None, timing=chain_timing(chain) if chain else None, cost=chain_cost(chain) if chain else None, bug=chain_bug(chain, brief_text) if chain else None, report=report_file(chain) if chain else None, review=review_text(full), brief=brief_text, shots=list_shots(chain) if chain else [], run=run_row(run) if run else None, chain=chain_row(chain) if chain else None, summary=summary, log_tail=tail, log_note=log_note, verdict=verdict, findings=findings)))
    return 0 if run or chain else 1


if __name__ == '__main__':
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError, TypeError, RecursionError) as exc:
        print(' '.join(str(exc).splitlines()), file=sys.stderr)
        sys.exit(2)

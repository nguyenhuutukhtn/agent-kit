#!/usr/bin/env python3
"""List and route user-requested PR/MR line comment fixes."""
import argparse
import io
import json
import os
import re
import subprocess
import sys
import time

import safefile


class _GuardBlockedError(Exception):
    """Raised when public-guard rejects or errors on an outward GitHub reply."""

    def __init__(self, exit_code):
        super().__init__(exit_code)
        self.exit_code = exit_code


def _resolve_agent_kit_bin():
    """Locate the sibling ``bin/agent-kit`` executable or fall back to PATH."""
    sibling = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'bin', 'agent-kit')
    return sibling if os.path.isfile(sibling) and os.access(sibling, os.X_OK) else 'agent-kit'


def _public_guard_enabled(repo_root):
    """Return True when ``public.guard`` is enabled for ``repo_root``; raise on config error."""
    agent_kit = _resolve_agent_kit_bin()
    result = subprocess.run([agent_kit, 'config', 'public.guard'], cwd=repo_root, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode:
        if result.stderr:
            sys.stderr.buffer.write(result.stderr)
            sys.stderr.buffer.flush()
        raise _GuardBlockedError(result.returncode)
    return result.stdout.decode('utf-8', 'replace').strip() == 'true'


_GUARD_REPLY_CMD = ('public-guard', 'check', '--text', '-', '--surface', 'pr-comment-reply')
_GIT_BIN = 'git'


def guard_github_reply(body, repo_root, guard_enabled=None):
    """Check one GitHub PR comment reply body through ``agent-kit public-guard`` when opted in.

    Args:
        body: Final comment reply text destined for GitHub.
        repo_root: Repository root where ``public.guard`` is resolved.
        guard_enabled: Optional pre-queried ``public.guard`` boolean to skip redundant config calls.

    Raises:
        _GuardBlockedError: If public-guard blocks the reply or fails due to missing config/gitleaks.
    """
    enabled = _public_guard_enabled(repo_root) if guard_enabled is None else guard_enabled
    if not enabled:
        return
    agent_kit = _resolve_agent_kit_bin()
    result = subprocess.run(
        [agent_kit, *_GUARD_REPLY_CMD],
        cwd=repo_root,
        input=body.encode('utf-8'),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if result.stderr:
        sys.stderr.buffer.write(result.stderr)
        sys.stderr.buffer.flush()
    if result.returncode:
        raise _GuardBlockedError(result.returncode)


def _precheck_github_guard(command, run_id, repo_root):
    """Guard the composed GitHub reply before the first ``gh`` call; return ``(enabled, checked_body)``."""
    if command not in ('fix', 'done'):
        return False, None
    enabled = _public_guard_enabled(repo_root)
    if not enabled:
        return False, None
    if command == 'fix':
        body = '[agent-kit] routed to worker run %s; PM reviews and pushes' % run_id
    else:
        head = checked(_GIT_BIN, 'rev-parse', 'HEAD').decode().strip()
        body = '[agent-kit] fixed in ' + head[:12]
    guard_github_reply(body, repo_root, guard_enabled=True)
    return True, body


def call(*args, data=None):
    try:
        return subprocess.run(args, input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError as exc:
        return subprocess.CompletedProcess(args, 127, b'', str(exc).encode())


def first(data):
    return next((s.strip() for s in data.decode('utf-8', 'replace').splitlines() if s.strip()), 'unknown error')


def checked(*args, data=None):
    result = call(*args, data=data)
    if result.returncode:
        raise ValueError(first(result.stderr or result.stdout))
    return result.stdout


def json_call(*args):
    return json.loads(checked(*args))


def json_pages(*args):
    # glab --paginate prints one JSON array per page back to back ("[...][...]").
    text, items, pos, decoder = checked(*args).decode(), [], 0, json.JSONDecoder()
    while text[pos:].strip():
        pos += len(text[pos:]) - len(text[pos:].lstrip())
        page, pos = decoder.raw_decode(text, pos)
        if not isinstance(page, list): raise ValueError('invalid forge response')
        items += page
    return items


def write(directory, name, data):
    safefile.atomic_write(directory, name, io.BytesIO(data).read)


def _load_ledger(directory, ledger_name):
    """Load and validate the per-task comments ledger from ``directory``."""
    try:
        fd = safefile.open_file(directory, ledger_name, os.O_RDONLY)
    except FileNotFoundError:
        return {}
    with os.fdopen(fd, 'r', encoding='utf-8') as handle:
        ledger = json.load(handle)
    if not isinstance(ledger, dict) or any(not isinstance(v, dict) or v.get('state') not in ('routed', 'done') for v in ledger.values()):
        raise ValueError('invalid ledger')
    return ledger


def main():
    """Run the ``prcomments`` CLI for listing, routing, or marking PR comments done."""
    p = argparse.ArgumentParser()
    p.add_argument('command', nargs='?', choices=['list', 'fix', 'done'], default='list')
    p.add_argument('--forge', required=True, choices=['github', 'gitlab'])
    p.add_argument('--branch', required=True)
    p.add_argument('--id', required=True)
    p.add_argument('--logs-dir', required=True)
    p.add_argument('--label', default='AI review')
    p.add_argument('--run')
    p.add_argument('--verbose', action='store_true')
    a = p.parse_args()
    if not re.fullmatch(r'[A-Za-z0-9._-]+', a.id):
        p.error('invalid id')
    logs = os.path.abspath(a.logs_dir)
    if os.path.basename(logs) != 'logs' or os.path.basename(os.path.dirname(logs)) != 'build':
        p.error('logs directory must be build/logs')
    run = a.run or a.id
    repo_root = os.path.dirname(os.path.dirname(logs))
    directory = safefile.logs_fd(repo_root)
    ledger_name = a.id + '.comments.json'
    try:
        ledger = _load_ledger(directory, ledger_name)
        guard_enabled, guarded_body = _precheck_github_guard(a.command, run, repo_root) if a.forge == 'github' else (False, None)
        if a.forge == 'github':
            login = checked('gh', 'api', 'user', '--jq', '.login').decode().strip()
            number = checked('gh', 'pr', 'view', a.branch, '--json', 'number', '--jq', '.number').decode().strip()
            repo = checked('gh', 'repo', 'view', '--json', 'nameWithOwner', '--jq', '.nameWithOwner').decode().strip()
            if not login or not number.isdigit() or not re.fullmatch(r'[^/\s]+/[^/\s]+', repo):
                raise ValueError('invalid forge response')
            endpoint = 'repos/%s/pulls/%s/comments' % (repo, number)
            pages = json_call('gh', 'api', endpoint, '--paginate', '--slurp')
            if not isinstance(pages, list) or any(not isinstance(page, list) for page in pages): raise ValueError('invalid forge response')
            raw = [c for page in pages for c in page]
            items = []
            for c in raw:
                if c.get('in_reply_to_id') is not None: continue
                items.append(dict(key='gh:' + str(c['id']), thread=str(c['id']), author=(c.get('user') or {}).get('login', ''), path=c['path'], line=c.get('line'), body=c['body'], outdated=c.get('line') is None, resolved=False, created=c.get('created_at', '')))
        else:
            login = json_call('glab', 'api', 'user')['username']
            number = json_call('glab', 'mr', 'view', a.branch, '-F', 'json')['iid']
            if not login or not str(number).isdigit(): raise ValueError('invalid forge response')
            endpoint = 'projects/:id/merge_requests/%s/discussions' % number
            raw = json_pages('glab', 'api', endpoint, '--paginate')
            items = []
            for d in raw:
                notes = d.get('notes', [])
                if d.get('individual_note') or not notes: continue
                c = notes[0]
                if c.get('type') != 'DiffNote' or c.get('system') or c.get('resolved') or d.get('resolved'): continue
                pos = c.get('position')
                if not pos or not pos.get('new_path'): continue
                items.append(dict(key='gl:' + str(c['id']), thread=str(d['id']), author=c['author']['username'], path=pos['new_path'], line=pos.get('new_line') if pos.get('new_line') is not None else pos.get('old_line'), body=c['body'], outdated=False, resolved=False, created=c.get('created_at', '')))
        if a.forge == 'github':
            reply_counts = {}
            for comment in raw:
                parent = comment.get('in_reply_to_id')
                if parent is not None:
                    reply_counts[str(parent)] = reply_counts.get(str(parent), 0) + 1
            for item in items: item['replies'] = reply_counts.get(item['thread'], 0)
        else:
            reply_counts = {str(d['id']): sum(1 for n in d.get('notes', [])[1:] if not n.get('system')) for d in raw}
            for item in items: item['replies'] = reply_counts.get(item['thread'], 0)
        items = [x for x in items if not x['body'].startswith(('[%s ·' % a.label, '[agent-kit]'))]
        items.sort(key=lambda x: x['created'])
        counts = dict.fromkeys(('fix', 'routed', 'done', 'pm', 'outdated'), 0)
        for x in items:
            lines = x['body'].splitlines()
            start = lines[0] if lines else ''
            fix = x['author'] == login and not x['outdated'] and (start == '/fix' or start.startswith('/fix '))
            x['text'] = ' '.join(' '.join([start[4:].strip()] + lines[1:]).split())[:500] or '(see comment, no text)'
            x['status'] = (ledger[x['key']]['state'] if x['key'] in ledger else 'outdated' if x['outdated'] else 'fix' if fix else 'pm')
            counts[x['status']] += 1
        summary = 'comments %s: %s' % (a.id, ' '.join('%s=%s' % (k, v) for k, v in counts.items()))
        def _reply(x, body):
            if a.forge == 'github' and guard_enabled and body != guarded_body: guard_github_reply(body, repo_root, guard_enabled=True)
            url = (endpoint + '/' + x['thread'] + '/replies' if a.forge == 'github' else endpoint + '/' + x['thread'] + '/notes')
            result = call('gh' if a.forge == 'github' else 'glab', 'api', '--method', 'POST', url, '--input', '-', data=json.dumps({'body': body}).encode())
            if result.returncode:
                print('warn reply %s: %s' % (x['key'], first(result.stderr or result.stdout)))
                return False
            return True
        def save():
            write(directory, ledger_name, (json.dumps(ledger, indent=2) + '\n').encode())
        if a.command == 'list':
            for x in items:
                body = ' '.join(x['body'].splitlines())[:120]
                text = (('@%s — %s' % (x['author'], body)) if x['status'] == 'pm' else '— ' + x['text'])
                suffix = (' (outdated)' if x['outdated'] and x['key'] in ledger else '')
                if x['replies']: suffix += ' +%s replies' % x['replies']
                print('%s %s %s:%s %s%s' % (x['status'], x['key'], x['path'], x['line'] if x['line'] is not None else '-', text, suffix))
                if a.verbose and x['status'] == 'pm': print('  ' + x['body'].replace('\n', '\n  '))
            print(summary)
        elif a.command == 'fix':
            selected = [x for x in items if x['status'] == 'fix']
            if not selected:
                print(summary); return 0
            now = int(time.time())
            name = '%s.comments.%s.md' % (a.id, now)
            write(directory, name, ''.join('- %s:%s — %s\n' % (x['path'], x['line'], x['text']) for x in selected).encode())
            result = call('agent-route', run, os.path.join(logs, name))
            if result.stdout: sys.stdout.buffer.write(result.stdout); sys.stdout.flush()
            if result.stderr: sys.stderr.buffer.write(result.stderr); sys.stderr.flush()
            if result.returncode:
                print('NEEDS-PM: route failed (exit %s): %s' % (result.returncode, first(result.stderr)))
                return 4
            for x in selected: ledger[x['key']] = dict(state='routed', routed_at=now, sha='')
            save()
            for x in selected: _reply(x, '[agent-kit] routed to worker run %s; PM reviews and pushes' % run)
            print('routed %s to %s' % (len(selected), run))
        else:
            selected = [x for x in items if ledger.get(x['key'], {}).get('state') == 'routed']
            if not selected:
                print('done 0 at -'); return 0
            head = checked('git', 'rev-parse', 'HEAD').decode().strip()
            remote = checked('git', 'ls-remote', 'origin', 'refs/heads/' + a.branch).decode().split()
            if not remote or remote[0] != head:
                print('refusing: HEAD not pushed'); return 5
            count = 0
            for x in selected:
                if _reply(x, '[agent-kit] fixed in ' + head[:12]):
                    ledger[x['key']]['state'] = 'done'
                    ledger[x['key']]['sha'] = head
                    save(); count += 1
            print('done %s at %s' % (count, head[:12]))
        return 0
    except _GuardBlockedError as exc:
        return exc.exit_code
    finally:
        os.close(directory)


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (ValueError, TypeError, KeyError, AttributeError, OSError, UnicodeError) as exc:
        print('prcomments: ' + str(exc).splitlines()[0], file=sys.stderr)
        sys.exit(3)

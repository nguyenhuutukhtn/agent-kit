#!/usr/bin/env python3
"""Summarize forge CI checks without sending full logs to the terminal."""
import argparse
import io
import json
import os
import re
import subprocess
import sys
from urllib.parse import urlparse

import safefile

ANSI = re.compile(r'\x1b\[[0-9;]*[A-Za-z]')
STAMP = re.compile(r'^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?Z\s*')
ERROR = re.compile(r'##\[error\]|Error:|ERROR:|\bFAIL(?:ED)?\b|✗|✖|✘|not ok |AssertionError|Traceback|failed with exit code')


def call(*args):
    try:
        return subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError as exc:
        return subprocess.CompletedProcess(args, 127, b'', str(exc).encode())


def first(data):
    lines = [line.strip() for line in data.decode('utf-8', 'replace').splitlines() if line.strip()] if data else []
    return lines[0] if lines else 'unknown error'


def clean(raw):
    lines = []
    for line in raw.decode('utf-8', 'replace').splitlines():
        line = ANSI.sub('', line.lstrip('\ufeff'))
        line = STAMP.sub('', line)
        line = re.sub(r'^\d\d[OE]\+? ', '', line)
        if re.search(r'section_(?:start|end):', line) or line.startswith(('##[group]', '##[endgroup]')):
            continue
        lines.append(line)
    return lines


def main():
    p = argparse.ArgumentParser()
    p.add_argument('command', choices=['summary'])
    p.add_argument('--forge', required=True, choices=['github', 'gitlab'])
    p.add_argument('--branch', required=True)
    p.add_argument('--id', required=True)
    p.add_argument('--logs-dir', required=True)
    p.add_argument('--repo-slug', default='')
    p.add_argument('--head', default='')
    p.add_argument('--verbose', action='store_true')
    p.add_argument('--tail', type=int, default=40)
    a = p.parse_args()
    if a.tail < 0 or not re.fullmatch(r'[A-Za-z0-9._-]+', a.id) or (a.repo_slug and not re.fullmatch(r'[A-Za-z0-9._-]+', a.repo_slug)):
        p.error('invalid id, repo slug or tail')
    if os.path.basename(os.path.normpath(a.logs_dir)) != 'logs' or os.path.basename(os.path.dirname(os.path.normpath(a.logs_dir))) != 'build':
        p.error('logs directory must be build/logs')
    if a.forge == 'github':
        result = call('gh', 'pr', 'checks', a.branch, '--json', 'name,state,bucket,link,workflow')
        no_pr = False
        if result.returncode:
            message = first(result.stderr or result.stdout)
            if 'no checks reported' in message.lower() or 'no pull requests found' in message.lower():
                no_pr = 'no pull requests found' in message.lower()
                jobs = []
            else:
                print(message, file=sys.stderr); return 6
        else:
            try: jobs = json.loads(result.stdout)
            except (ValueError, TypeError):
                print('invalid forge response', file=sys.stderr); return 6
        buckets = [j.get('bucket') for j in jobs]
        status = ('failed' if 'fail' in buckets else 'running' if 'pending' in buckets else
                  'canceled' if 'cancel' in buckets else 'success' if buckets else 'none')
        url = '-'
        if not no_pr:
            result = call('gh', 'pr', 'view', a.branch, '--json', 'url')
            if result.returncode:
                print(first(result.stderr or result.stdout), file=sys.stderr); return 6
            try: url = json.loads(result.stdout).get('url') or '-'
            except (ValueError, TypeError, AttributeError):
                print('invalid forge response', file=sys.stderr); return 6
        sha = ''
    else:
        result = call('glab', 'mr', 'view', a.branch, '-F', 'json')
        if result.returncode:
            message = first(result.stderr or result.stdout)
            text = (result.stdout + result.stderr).decode('utf-8', 'replace').lower()
            if 'no open merge request' in text or 'no merge request' in text:
                pipeline = None
            else:
                print(message, file=sys.stderr); return 6
        else:
            try: pipeline = json.loads(result.stdout).get('head_pipeline')
            except (ValueError, TypeError, AttributeError):
                print('invalid forge response', file=sys.stderr); return 6
        jobs = []
        if pipeline:
            state = pipeline.get('status')
            status = ('failed' if state == 'failed' else 'success' if state == 'success' else
                      'canceled' if state == 'canceled' else state if state in ('manual', 'scheduled', 'skipped') else 'running')
            url, sha = pipeline.get('web_url') or '-', pipeline.get('sha') or ''
            if status == 'failed':
                result = call('glab', 'api', 'projects/:id/pipelines/%s/jobs?scope[]=failed&per_page=100' % pipeline['id'])
                if result.returncode:
                    print(first(result.stderr), file=sys.stderr); return 6
                try: jobs = json.loads(result.stdout)
                except (ValueError, TypeError):
                    print('invalid forge response', file=sys.stderr); return 6
        else: status, url, sha = 'none', '-', ''
    print('CI %s %s%s %s%s%s' % (status, a.id, ' '+a.repo_slug if a.repo_slug else '', url,
          ' sha '+sha[:12] if sha else '', ' STALE (head %s)' % a.head[:12] if sha and a.head and sha != a.head else ''))
    for job in jobs:
        if a.forge == 'github' and job.get('bucket') != 'fail': continue
        if a.forge == 'gitlab' and job.get('status') != 'failed': continue
        name = job.get('name', '')
        link = job.get('link' if a.forge == 'github' else 'web_url') or '-'
        if a.forge == 'gitlab' and job.get('allow_failure'):
            print('ALLOWED-FAIL %s %s' % (name, link)); continue
        print('FAIL %s %s' % (name, link))
        if a.forge == 'github':
            parsed = urlparse(link)
            match = re.fullmatch(r'/([^/]+)/([^/]+)/actions/runs/\d+/job/(\d+)/?', parsed.path) if parsed.scheme in ('http', 'https') and parsed.netloc else None
            api_args = ['gh', 'api']
            if parsed.netloc.lower() != 'github.com':
                api_args += ['--hostname', parsed.netloc]
            result = call(*(api_args + ['repos/%s/%s/actions/jobs/%s/logs' % match.groups()])) if match else None
        else:
            result = call('glab', 'api', 'projects/:id/jobs/%s/trace' % job['id'])
        if result is None or result.returncode:
            print('  log unavailable: ' + (first(result.stderr) if result else 'unsupported job URL')); continue
        slug = re.sub(r'[^A-Za-z0-9._-]', '_', name)[:60] or '_'
        filename = a.id + ('.'+a.repo_slug if a.repo_slug else '') + '.ci.' + slug + '.txt'
        try:
            directory = safefile.logs_fd(os.path.dirname(os.path.dirname(os.path.abspath(a.logs_dir))))
            try: safefile.atomic_write(directory, filename, io.BytesIO(result.stdout).read)
            finally: os.close(directory)
        except SystemExit:
            # safefile has already printed the refusal reason.
            return 6
        lines = clean(result.stdout)
        if a.verbose:
            print('  log:')
            for line in lines: print('    ' + line)
        else:
            print('  errors:')
            seen = set()
            for line in lines:
                if ERROR.search(line) and line not in seen:
                    print('    ' + line); seen.add(line)
                    if len(seen) == 15: break
            print('  tail:')
            for line in (lines[-a.tail:] if a.tail else []): print('    ' + line)
        print('  log: ' + os.path.join(a.logs_dir, filename))
    return {'success': 0, 'failed': 1, 'running': 3, 'none': 4, 'manual': 4, 'scheduled': 4, 'skipped': 4, 'canceled': 5}[status]


if __name__ == '__main__':
    sys.exit(main())

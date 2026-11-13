#!/usr/bin/env python3
"""Historical uncached token limits and live Codex usage."""
import argparse
import datetime
import glob
import json
import os
import stat
import uuid


def records(path):
    try:
        with open(path, encoding='utf-8') as f:
            for line in f:
                try:
                    obj = json.loads(line)
                    if isinstance(obj, dict):
                        yield obj
                except ValueError:
                    continue
    except (OSError, UnicodeError):
        return


def caps(path, model, role):
    values = []
    for entry in records(path):
        runs = entry.get('runs', [])
        if not isinstance(runs, list):
            continue
        for run in runs:
            if not isinstance(run, dict) or run.get('model') != model or run.get('role') != role:
                continue
            usage = run.get('usage')
            miss = usage.get('miss') if isinstance(usage, dict) else None
            if type(miss) is int:
                values.append(miss)
    values = values[-50:]
    if len(values) < 5:
        return None, len(values)
    # Round a half-token median up before deriving integer caps.
    ordered = sorted(values)
    middle = len(ordered) // 2
    median = ordered[middle] if len(ordered) % 2 else (ordered[middle - 1] + ordered[middle] + 1) // 2
    return median, len(values)


def thread_from_log(path):
    """Read the latest run's thread event through a no-follow descriptor."""
    flags = os.O_RDONLY | getattr(os, 'O_NOFOLLOW', 0) | getattr(os, 'O_NONBLOCK', 0)
    fd = os.open(path, flags)
    try:
        metadata = os.fstat(fd)
        if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1:
            return None
        with os.fdopen(fd, 'rb') as handle:
            fd = -1
            for line in reverse_lines(handle):
                if line.lstrip().startswith(b'--- agent-run resume '):
                    break
                try:
                    event = json.loads(line)
                    if isinstance(event, dict) and event.get('type') == 'thread.started':
                        return event.get('thread_id')
                except (ValueError, UnicodeError):
                    continue
    finally:
        if fd != -1:
            os.close(fd)
    return None


def reverse_lines(handle):
    """Yield complete lines from the end without reading the entire file."""
    handle.seek(0, os.SEEK_END)
    position = handle.tell()
    remainder = b''
    while position:
        size = min(position, 65536)
        position -= size
        handle.seek(position)
        parts = (handle.read(size) + remainder).split(b'\n')
        remainder = parts.pop(0)
        for line in reversed(parts):
            if line:
                yield line
    if remainder:
        yield remainder


def rollout_paths(home, thread):
    # UUIDv7's first 48 bits are its creation time, including for resumes.
    # Session directory dates use local time, which can differ from UTC by a day.
    try:
        ident = uuid.UUID(thread)
        if ident.version != 7:
            raise ValueError('not UUIDv7')
        day = datetime.datetime.fromtimestamp((ident.int >> 80) / 1000, datetime.timezone.utc)
        days = [(day + datetime.timedelta(days=offset)).strftime('%Y/%m/%d') for offset in (-1, 0, 1)]
        patterns = [os.path.join(home, 'sessions', date, 'rollout-*-' + thread + '.jsonl') for date in days]
    except (ValueError, OverflowError, OSError):
        patterns = [os.path.join(home, 'sessions', '*', '*', '*', 'rollout-*-' + thread + '.jsonl')]
    return [path for pattern in patterns for path in glob.glob(pattern)]


def live(thread, since, home):
    if not isinstance(thread, str) or not thread or not all(c.isalnum() or c in '-_' for c in thread):
        return None
    paths = rollout_paths(home, thread)
    if not paths:
        return None
    latest = None
    with open(max(paths, key=os.path.getmtime), 'rb') as handle:
        for line in reverse_lines(handle):
            try:
                event = json.loads(line)
                payload = event.get('payload')
                if event.get('type') != 'event_msg' or not isinstance(payload, dict) or payload.get('type') != 'token_count':
                    continue
                info = payload.get('info')
                usage = info.get('total_token_usage') if isinstance(info, dict) else None
                if not isinstance(usage, dict) or type(usage.get('input_tokens')) is not int or type(usage.get('cached_input_tokens')) is not int:
                    continue
                timestamp = datetime.datetime.fromisoformat(event['timestamp'].replace('Z', '+00:00')).timestamp()
                value = usage['input_tokens'] - usage['cached_input_tokens']
            except (ValueError, UnicodeError, KeyError, TypeError, OverflowError, AttributeError):
                continue
            if latest is None:
                latest = value
            if timestamp < since:
                return max(0, latest - value)
    return latest


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest='command', required=True)
    c = sub.add_parser('caps'); c.add_argument('--scorecard', required=True); c.add_argument('--model', required=True); c.add_argument('--role', required=True)
    l = sub.add_parser('codex-live'); group = l.add_mutually_exclusive_group(required=True); group.add_argument('--log'); group.add_argument('--thread'); l.add_argument('--since', type=float, required=True); l.add_argument('--codex-home', default=os.environ.get('CODEX_HOME') or os.path.expanduser('~/.codex'))
    t = sub.add_parser('thread'); t.add_argument('--log', required=True)
    k = sub.add_parser('check'); k.add_argument('--registry', required=True); k.add_argument('--scorecard', required=True)
    a = p.parse_args()
    if a.command == 'caps':
        median, count = caps(a.scorecard, a.model, a.role)
        print('cap none runs=%d' % count if median is None else 'cap soft=%d hard=%d median=%d runs=%d' % (median * 3, median * 6, median, count))
    elif a.command == 'codex-live':
        try:
            n = live(a.thread if a.thread else thread_from_log(a.log), a.since, a.codex_home)
        except (OSError, ValueError):
            n = None
        print('uncached=%s' % ('unknown' if n is None else n))
    elif a.command == 'thread':
        print(thread_from_log(a.log) or '')
    else:
        with open(a.registry, encoding='utf-8') as f:
            run = json.load(f)
        model, role = run.get('model'), run.get('role')
        usage = run.get('usage')
        miss = usage.get('miss') if isinstance(usage, dict) else None
        if not isinstance(model, str) or not isinstance(role, str) or type(miss) is not int:
            return
        median, count = caps(a.scorecard, model, role)
        if median is not None and miss > median * 3:
            label, limit = ('hard', median * 6) if miss > median * 6 else ('soft', median * 3)
            print('tokencap: %s uncached %d > %s %d (3x median %d, %s %s, %d runs)' % (run.get('id', ''), miss, label, limit, median, model, role, count))


if __name__ == '__main__':
    try:
        main()
    except Exception:
        pass

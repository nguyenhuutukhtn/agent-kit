#!/usr/bin/env python3
"""Move old closed Now entries to the PM history."""
import argparse
import datetime
import os
import re
import stat
import sys
import tempfile


def atomic_write(path, content):
    fd, temp = tempfile.mkstemp(prefix='.status-archive.', dir=os.path.dirname(path))
    try:
        with os.fdopen(fd, 'w', encoding='utf-8', newline='') as f:
            f.write(content)
        try:
            mode = stat.S_IMODE(os.stat(path).st_mode)
        except FileNotFoundError:
            mode = 0o644
        os.chmod(temp, mode)
        os.replace(temp, path)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--pm-dir', required=True)
    parser.add_argument('--keep-days', type=int, default=5)
    parser.add_argument('--today', type=datetime.date.fromisoformat, default=datetime.date.today())
    args = parser.parse_args()
    if args.keep_days < 0:
        parser.error('--keep-days must be nonnegative')
    status = os.path.join(args.pm_dir, 'STATUS.md')
    history = os.path.join(args.pm_dir, 'HISTORY.md')
    try:
        with open(status, encoding='utf-8', newline='') as f:
            lines = f.readlines()
    except FileNotFoundError:
        return
    cutoff = args.today - datetime.timedelta(days=args.keep_days)
    inside = False
    found = False
    kept, moved, dates = [], [], []
    pattern = re.compile(r'^- \*{0,2}[A-Za-z0-9._-]+ \((\d{4}-\d{2}-\d{2}), closed')
    moving = False
    for line in lines:
        if moving and line.startswith("  "):
            moved.append(line)
            continue
        moving = False
        if line.startswith('## '):
            if inside: inside = False
            elif not found and line.startswith('## Now'): inside = found = True
        match = pattern.match(line) if inside else None
        if match:
            try:
                date = datetime.date.fromisoformat(match.group(1))
            except ValueError:
                kept.append(line)
                continue
            if date < cutoff:
                moved.append(line); dates.append(match.group(1)); moving = True
                continue
        kept.append(line)
    if not moved:
        return
    try:
        with open(history, encoding='utf-8', newline='') as f:
            hist = f.read()
    except FileNotFoundError:
        hist = '# History\n\n'
    match = re.search(r'^## ', hist, re.MULTILINE)
    pos = match.start() if match else len(hist)
    prefix = hist[:pos]
    if prefix and not prefix.endswith('\n\n'):
        prefix += '\n' if prefix.endswith('\n') else '\n\n'
    section = '## %s to %s — STATUS entries moved by agent-task done on %s\n\n' % (min(dates), max(dates), args.today)
    section += ''.join(line if line.endswith('\n') else line + '\n' for line in moved) + '\n'
    atomic_write(history, prefix + section + hist[pos:])
    atomic_write(status, ''.join(kept))
    print('status archive: moved %d entries to HISTORY.md' % len(dates))


if __name__ == '__main__':
    try:
        main()
    except Exception as exc:
        print('status archive: %s' % exc, file=sys.stderr)
        sys.exit(1)

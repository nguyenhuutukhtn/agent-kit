#!/usr/bin/env python3
"""Build and probe the shared Linux worker jail."""
import argparse
import json
import glob
import os
import re
import shutil
import tempfile
import subprocess
import sys

import config


def settings(root=None):
    root, mode = config.resolve_root(root)
    values = config.load(root, mode)
    jail = os.environ.get('AGENT_KIT_JAIL', values['sandbox.jail'])
    if jail not in ('auto', 'require', 'off'):
        raise ValueError('AGENT_KIT_JAIL: expected auto, require or off')
    return root, values, jail


def path(value):
    return os.path.realpath(os.path.expanduser(value))


def prepare(runs, run_id, launcher, root):
    """Create only jail-owned writable stores, before entering the jail."""
    cache = path(os.path.join(os.environ.get('XDG_CACHE_HOME') or '~/.cache', 'agent-kit-jail'))
    for name in ('go-mod', 'go-build', 'npm', 'pnpm', 'gradle', 'pip'):
        target = os.path.join(cache, name)
        os.makedirs(target, mode=0o700, exist_ok=True)
        os.chmod(target, 0o700)
    os.chmod(cache, 0o700)
    temporary = path(os.path.join(runs, 'tmp', 'jail-' + run_id))
    os.makedirs(temporary, mode=0o700, exist_ok=True)
    os.chmod(temporary, 0o700)
    if launcher == 'agent-claude':
        projects = os.path.expanduser('~/.claude/projects')
        slug = re.sub(r'[^A-Za-z0-9]', '-', path(root))
        project = os.path.join(projects, slug)
        if os.path.islink(project):
            raise ValueError('Claude project directory is a symlink')
        if os.path.islink(os.path.join(project, 'memory')):
            # A skipped symlink would leave memory replaceable from inside the jail.
            raise ValueError('Claude memory directory is a symlink')
        os.makedirs(os.path.join(project, 'memory'), mode=0o700, exist_ok=True)
        source = os.path.expanduser('~/.claude.json')
        if os.path.isfile(source):
            fd, copy = tempfile.mkstemp(prefix='.claude-config-', dir=temporary)
            try:
                with os.fdopen(fd, 'wb') as out, open(source, 'rb') as src:
                    shutil.copyfileobj(src, out)
                os.replace(copy, os.path.join(temporary, 'claude.json'))
            finally:
                if os.path.exists(copy):
                    os.unlink(copy)
    return cache, temporary


def prefix(root, runs, launcher, extra, values, cache, temporary):
    root = path(root)
    home = os.path.expanduser('~')
    args = ['bwrap', '--unshare-user', '--ro-bind', '/', '/', '--dev', '/dev',
            '--proc', '/proc', '--unshare-pid', '--die-with-parent',
            '--tmpfs', '/tmp', '--setenv', 'TMPDIR', '/tmp',
            '--setenv', 'GIT_OPTIONAL_LOCKS', '0']
    states = {'codex': os.environ.get('CODEX_HOME') or '~/.codex',
              'deepseek': '~/.deepcode', 'qwen': '~/.qwen'}
    agent = launcher.removeprefix('agent-')
    writable = [root] + values['sandbox.jail_rw'] + extra
    if agent in states:
        writable.append(states[agent])
    for p in sorted(set(map(path, writable)), key=lambda x: (x.count(os.sep), x)):
        if os.path.exists(p):
            args += ['--bind', p, p]
    # Explicit writable paths cannot reopen the run registry, host caches, or toolchains.
    cache_home = os.environ.get('XDG_CACHE_HOME') or os.path.join(home, '.cache')
    protected = [runs, cache_home, '~/.cache', '~/.npm', '~/.gradle',
                 '~/go/pkg/mod', '~/.local/share/pnpm', '~/.local/share/mise',
                 '~/.local/state/mise', '~/.gitconfig', '~/.config/git']
    if os.environ.get('MISE_DATA_DIR'):
        protected.append(os.environ['MISE_DATA_DIR'])
    for p in sorted(set(map(path, protected)), key=lambda x: (x.count(os.sep), x)):
        if os.path.exists(p):
            args += ['--ro-bind', p, p]
    args += ['--bind', temporary, temporary]
    # The private stores are mounted in /tmp even if the host cache paths don't exist.
    for name, variable in (('go-mod', 'GOMODCACHE'), ('go-build', 'GOCACHE'),
                           ('npm', 'npm_config_cache'), ('pnpm', 'npm_config_store_dir'),
                           ('gradle', 'GRADLE_USER_HOME'), ('pip', 'PIP_CACHE_DIR')):
        destination = '/tmp/agent-kit-cache/' + name
        args += ['--bind', os.path.join(cache, name), destination, '--setenv', variable, destination]
    destinations = {'go-mod': '~/go/pkg/mod', 'go-build': os.path.join(cache_home, 'go-build'),
                    'npm': '~/.npm', 'pnpm': '~/.local/share/pnpm/store',
                    'gradle': '~/.gradle/caches', 'pip': os.path.join(cache_home, 'pip')}
    for name, dest in destinations.items():
        dest = path(dest)
        if os.path.isdir(dest):
            args += ['--bind', os.path.join(cache, name), dest]
    gitdirs = []
    for flag in ('--absolute-git-dir', '--git-common-dir'):
        try:
            p = subprocess.check_output(['git', '-C', root, 'rev-parse', flag], stderr=subprocess.DEVNULL, text=True).strip()
            gitdirs.append(path(p if os.path.isabs(p) else os.path.join(root, p)))
        except (OSError, subprocess.CalledProcessError):
            pass
    dotgit = os.path.join(root, '.git')
    if os.path.lexists(dotgit):
        gitdirs.append(dotgit)
    for p in sorted(set(gitdirs), key=lambda x: (x.count(os.sep), x)):
        if os.path.exists(p):
            args += ['--ro-bind', p, p]
    if agent == 'claude':
        claude = os.path.join(home, '.claude')
        projects = os.path.join(claude, 'projects')
        slug = re.sub(r'[^A-Za-z0-9]', '-', root)
        # prepare() creates only this project's state; unknown-launcher probes create none.
        args += ['--ro-bind', path(claude), path(claude)]
        config_copy = os.path.join(temporary, 'claude.json')
        config_target = path(os.path.join(home, '.claude.json'))
        if os.path.isfile(config_copy) and os.path.exists(config_target):
            args += ['--bind', config_copy, config_target]
        writable_claude = [os.path.join(claude, '.credentials.json'),
                           os.path.join(projects, slug)]
        writable_claude += [os.path.join(claude, name) for name in
                            ('session-env', 'shell-snapshots', 'file-history',
                             'todos', 'statsig', 'debug', 'paste-cache')]
        for item in writable_claude:
            item = path(item)
            if os.path.exists(item):
                args += ['--bind', item, item]
        memory = os.path.join(projects, slug, 'memory')
        if os.path.exists(memory) and not os.path.islink(memory):
            args += ['--ro-bind', memory, memory]
    hidden = ['~/.ssh', '~/.gnupg', '~/.config/gh', '~/.config/glab-cli',
              '~/.git-credentials', '~/.netrc', '~/.aws', '~/.docker/config.json',
              '~/.config/claude-accounts', '~/.gemini/antigravity-cli',
              os.environ.get('AGENT_AGY_ACCOUNTS_DIR') or '~/.config/agent-kit/agy-accounts',
              '~/.config/agent-kit/providers', '~/.config/agent-kit/agy-accounts',
              '/var/run/docker.sock', '/run/docker.sock', '/run/user/' + str(os.getuid()),
              os.environ.get('XDG_RUNTIME_DIR') or '/run/user/' + str(os.getuid()),
              '/tmp/.X11-unix'] + values['sandbox.jail_hide']
    if agent != 'claude':
        hidden += ['~/.claude/.credentials.json', '~/.claude.json']
    for name, state in states.items():
        if name != agent:
            hidden.append(os.path.join(state, 'auth.json') if name == 'codex' else state)
    masked = []
    for p in sorted(set(map(path, hidden)), key=lambda x: (x.count(os.sep), x)):
        if any(p.startswith(parent + os.sep) for parent in masked):
            continue
        if os.path.isdir(p):
            args += ['--tmpfs', p]
            masked.append(p)
        elif os.path.exists(p):
            args += ['--ro-bind', '/dev/null', p]
            masked.append(p)
    agy_home = os.environ.get('AGENT_KIT_JAIL_AGY_HOME') if agent == 'agy' else None
    if agy_home is not None:
        accounts = path(os.environ.get('AGENT_AGY_ACCOUNTS_DIR') or '~/.config/agent-kit/agy-accounts')
        account = path(agy_home)
        if not os.path.isdir(account) or os.path.dirname(account) != accounts:
            raise ValueError('AGENT_KIT_JAIL_AGY_HOME must be a direct child directory of the agy accounts directory')
        args += ['--dir', account, '--bind', account, account]
        masked = [p for p in masked if p != accounts]
    return args, masked


def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest='action', required=True)
    for action in ('probe', 'mode', 'argv'):
        item = sub.add_parser(action)
        item.add_argument('--root')
        if action != 'mode':
            item.add_argument('--runs', default=os.environ.get('AGENT_RUNS_DIR') or '~/.agent-runs')
            item.add_argument('--launcher', default='unknown')
            item.add_argument('--id', default='probe')
            item.add_argument('--extra-rw', action='append', default=[])
    opts = parser.parse_args()
    try:
        root, values, mode = settings(opts.root)
        if opts.action == 'mode':
            print(mode)
            return 0
        if opts.action == 'probe' and mode == 'off':
            print('disabled by configuration', file=sys.stderr)
            return 1
        if not opts.id or any(c not in 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-' for c in opts.id) or opts.id in ('.', '..'):
            raise ValueError('invalid run ID')
        cache, temporary = prepare(path(opts.runs), opts.id, opts.launcher, root)
        args, masked = prefix(root, opts.runs, opts.launcher, opts.extra_rw, values, cache, temporary)
        if opts.action == 'argv':
            print(json.dumps(args))
            return 0
        # Test the actual mounts, including credential masks, in the same prefix.
        script = 'for p do if [ -d "$p" ]; then [ -z "$(ls -A "$p")" ] || exit 1; else [ ! -S "$p" ] && [ ! -s "$p" ] || exit 1; fi; done'
        try:
            result = subprocess.run(args + ['--', '/bin/sh', '-c', script, 'probe'] + masked,
                                    stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
            if result.returncode:
                print((result.stderr.strip().splitlines() or ['jail mount or mask check failed'])[0], file=sys.stderr)
                return 1
        except OSError as exc:
            print(str(exc), file=sys.stderr)
            return 1
    except (config.ConfigError, ValueError, OSError) as exc:
        print(str(exc), file=sys.stderr)
        return 2
    return 0


if __name__ == '__main__':
    sys.exit(main())

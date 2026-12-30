#!/usr/bin/env python3
"""Build and probe the shared Linux worker jail."""
import argparse
import fnmatch
import json
import glob
import os
import re
import shutil
import tempfile
import subprocess
import sys

import config

CREDENTIAL_ENV_PATTERNS = (
    '*TOKEN*',
    '*SECRET*',
    '*PASSWORD*',
    '*_KEY',
    'SSH_AUTH_SOCK',
    'SSH_ASKPASS',
    'GIT_ASKPASS',
    'GH_*',
    'GITLAB_*',
)

JAIL_ENV_ALLOWLIST = (
    'PATH',
    'HOME',
    'USER',
    'LOGNAME',
    'SHELL',
    'TERM',
    'COLORTERM',
    'LANG',
    'LC_ALL',
    'LC_CTYPE',
    'TZ',
    'NO_COLOR',
    'FORCE_COLOR',
    'XDG_CACHE_HOME',
    'XDG_CONFIG_HOME',
    'XDG_DATA_HOME',
    'XDG_STATE_HOME',
    'SSL_CERT_FILE',
    'SSL_CERT_DIR',
    'NODE_EXTRA_CA_CERTS',
    'HTTP_PROXY',
    'HTTPS_PROXY',
    'NO_PROXY',
    'http_proxy',
    'https_proxy',
    'no_proxy',
    'AGENT_RUNS_DIR',
    'AGENT_KIT_LIB',
    'AGENT_KIT_HOME',
    'AGENT_KIT_SHARE',
    'AGENT_KIT_PYTHON',
    'AGENT_KIT_NO_ADDENDUM',
    'AGENT_KIT_RELEASE',
    'AGENT_REAL_HOME',
    'AGENT_TASK_BASE',
    'AGENT_TASK_ID',
    'AGENT_TASK_REPO',
    'AGENT_TYPECHECK_REUSED',
    'AGENT_NOTIFY',
    'MISE_DATA_DIR',
    'MISE_STATE_DIR',
    'MISE_CACHE_DIR',
    'CODEX_HOME',
    'CLAUDE_CONFIG_DIR',
    'DEEPCODE_BASE_URL',
    'DEEPCODE_MODEL',
    'DEEPCODE_REASONING_EFFORT',
    'OPENCODE_DISABLE_MODELS_FETCH',
)

# Launchers that pass a single LLM provider API key via the environment rather than a token file.
LAUNCHER_PROVIDER_KEYS = {
    'codex': 'AGENT_KIT_PROVIDER_KEY',
    'deepseek': 'DEEPCODE_API_KEY',
    'glm': 'DEEPCODE_API_KEY',
    'opencode': 'DEPLOY_API_KEY',
}

EXPLICIT_UNSET_CREDENTIALS = (
    'SSH_AUTH_SOCK',
    'SSH_ASKPASS',
    'GIT_ASKPASS',
    'GITHUB_TOKEN',
    'GITLAB_TOKEN',
    'GH_TOKEN',
    'GOPRIVATE',
)


def is_credential_env(name):
    """Return True when an environment variable name matches the credential denylist.

    Args:
        name: Environment variable name to check.

    Returns:
        True if the uppercased name matches CREDENTIAL_ENV_PATTERNS.
    """
    upper = name.upper()
    return any(fnmatch.fnmatchcase(upper, pattern) for pattern in CREDENTIAL_ENV_PATTERNS)


def _env_args(agent):
    """Build bubblewrap environment-filtering flags for the requested agent.

    Uses ``--clearenv`` plus ``--setenv`` for the allowlist whenever no launcher-owned
    provider API key is present in ``os.environ``. When a provider key must reach the
    worker without appearing on ``bwrap`` argv, unsets every non-allowlisted or
    credential-shaped variable instead.
    """
    provider_key = LAUNCHER_PROVIDER_KEYS.get(agent)
    if provider_key and provider_key in os.environ:
        allowed = {key for key in JAIL_ENV_ALLOWLIST if not is_credential_env(key)}
        allowed.add(provider_key)
        drop = sorted(
            {key for key in os.environ if key not in allowed}
            | {key for key in EXPLICIT_UNSET_CREDENTIALS if key != provider_key}
        )
        result = []
        for key in drop:
            result += ['--unsetenv', key]
        return result
    result = ['--clearenv']
    for key in JAIL_ENV_ALLOWLIST:
        if not is_credential_env(key) and key in os.environ:
            result += ['--setenv', key, os.environ[key]]
    if 'PATH' not in os.environ:
        result += ['--setenv', 'PATH', '/usr/bin:/bin']
    return result


def _git_identity_value(root, key):
    """Read one git identity field (user.name or user.email) from host git config."""
    for command in (['git', '-C', root, 'config', '--get', key], ['git', 'config', '--global', '--get', key]):
        try:
            output = subprocess.check_output(command, stderr=subprocess.DEVNULL, text=True).strip()
        except (OSError, subprocess.CalledProcessError):
            output = ''
        if output:
            return output.splitlines()[0].strip()
    return ''


def _escape_git_value(value):
    """Escape backslashes and double quotes for a quoted gitconfig value."""
    return value.replace('\\', '\\\\').replace('"', '\\"')


def _write_jail_gitconfig(temporary, root):
    """Write a minimal jail gitconfig containing only identity and safe.directory."""
    lines = []
    user_name = _git_identity_value(root, 'user.name')
    user_email = _git_identity_value(root, 'user.email')
    if user_name or user_email:
        lines.append('[user]')
        if user_name:
            lines.append(f'\tname = "{_escape_git_value(user_name)}"')
        if user_email:
            lines.append(f'\temail = "{_escape_git_value(user_email)}"')
    lines.append('[safe]')
    lines.append('\tdirectory = *')
    content = '\n'.join(lines) + '\n'
    descriptor, copy = tempfile.mkstemp(prefix='.gitconfig-', dir=temporary)
    try:
        with os.fdopen(descriptor, 'w', encoding='utf-8') as handle:
            handle.write(content)
        os.chmod(copy, 0o600)
        os.replace(copy, os.path.join(temporary, 'gitconfig'))
    finally:
        if os.path.exists(copy):
            os.unlink(copy)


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
    """Create only jail-owned writable stores and generated git config before entering the jail.

    Args:
        runs: Absolute path to the agent-kit runs directory.
        run_id: Sanitized run identifier used for the per-run temporary directory.
        launcher: Worker launcher name (for example ``agent-agy`` or ``agent-claude``).
        root: Repository or workspace root directory.

    Returns:
        Tuple of ``(cache_dir, temporary_dir)`` host paths.
    """
    cache = path(os.path.join(os.environ.get('XDG_CACHE_HOME') or '~/.cache', 'agent-kit-jail'))
    for name in ('go-mod', 'go-build', 'npm', 'pnpm', 'gradle', 'pip'):
        target = os.path.join(cache, name)
        os.makedirs(target, mode=0o700, exist_ok=True)
        os.chmod(target, 0o700)
    os.chmod(cache, 0o700)
    temporary = path(os.path.join(runs, 'tmp', 'jail-' + run_id))
    os.makedirs(temporary, mode=0o700, exist_ok=True)
    os.chmod(temporary, 0o700)
    _write_jail_gitconfig(temporary, path(root))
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


def _claude_mounts(home, root, temporary):
    """Build bubblewrap mount flags for Claude project state and config copy."""
    args = []
    claude = os.path.join(home, '.claude')
    projects = os.path.join(claude, 'projects')
    slug = re.sub(r'[^A-Za-z0-9]', '-', root)
    # prepare() creates only this project's state; unknown-launcher probes create none.
    args += ['--ro-bind', path(claude), path(claude)]
    config_copy = os.path.join(temporary, 'claude.json')
    config_target = path(os.path.join(home, '.claude.json'))
    if os.path.isfile(config_copy) and os.path.exists(config_target):
        args += ['--bind', config_copy, config_target]
    writable_claude = [os.path.join(claude, '.credentials.json'), os.path.join(projects, slug)]
    writable_claude += [
        os.path.join(claude, name)
        for name in ('session-env', 'shell-snapshots', 'file-history', 'todos', 'statsig', 'debug', 'paste-cache')
    ]
    for item in writable_claude:
        item = path(item)
        if os.path.exists(item):
            args += ['--bind', item, item]
    memory = os.path.join(projects, slug, 'memory')
    if os.path.exists(memory) and not os.path.islink(memory):
        args += ['--ro-bind', memory, memory]
    return args


def _hidden_mounts(agent, states, values):
    """Build bubblewrap mask flags for sensitive host paths and agy account selection."""
    config_home = os.environ.get('XDG_CONFIG_HOME') or '~/.config'
    hidden = ['~/.ssh', '~/.gnupg', '~/.config/gh', '~/.config/glab-cli',
              '~/.git-credentials', '~/.netrc', '~/.aws', '~/.docker/config.json',
              '~/.gitconfig', '~/.config/git', os.path.join(config_home, 'git'),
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
    args = []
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


def prefix(root, runs, launcher, extra, values, cache, temporary):
    """Build the bubblewrap command prefix and list of masked paths for a jailed worker.

    Args:
        root: Repository or workspace root directory.
        runs: Agent-kit runs directory path.
        launcher: Worker launcher name (for example ``agent-agy`` or ``agent-codex``).
        extra: Additional writable paths requested for this launch.
        values: Loaded agent-kit configuration mapping.
        cache: Host path to the shared jail cache directory.
        temporary: Host path to this run's writable temporary directory.

    Returns:
        Tuple of ``(bwrap_argv, masked_paths)``.
    """
    root = path(root)
    home = os.path.expanduser('~')
    agent = launcher.removeprefix('agent-')
    args = ['bwrap', '--unshare-user', '--ro-bind', '/', '/', '--dev', '/dev',
            '--proc', '/proc', '--unshare-pid', '--die-with-parent']
    args += _env_args(agent)
    args += ['--tmpfs', '/tmp', '--setenv', 'TMPDIR', '/tmp',
             '--setenv', 'GIT_OPTIONAL_LOCKS', '0',
             '--setenv', 'GIT_CONFIG_NOSYSTEM', '1']
    states = {'codex': os.environ.get('CODEX_HOME') or '~/.codex',
              'deepseek': '~/.deepcode', 'qwen': '~/.qwen'}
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
                 '~/.local/state/mise']
    if os.environ.get('MISE_DATA_DIR'):
        protected.append(os.environ['MISE_DATA_DIR'])
    for p in sorted(set(map(path, protected)), key=lambda x: (x.count(os.sep), x)):
        if os.path.exists(p):
            args += ['--ro-bind', p, p]
    args += ['--bind', temporary, temporary]
    gitconfig = os.path.join(temporary, 'gitconfig')
    if os.path.isfile(gitconfig):
        args += ['--ro-bind', gitconfig, gitconfig, '--setenv', 'GIT_CONFIG_GLOBAL', gitconfig]
    else:
        args += ['--setenv', 'GIT_CONFIG_GLOBAL', '/dev/null']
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
        args += _claude_mounts(home, root, temporary)
    hidden_args, masked = _hidden_mounts(agent, states, values)
    args += hidden_args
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

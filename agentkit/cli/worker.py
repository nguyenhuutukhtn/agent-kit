"""Entry point of the worker launchers: python3 -I agentkit/cli/worker.py <name> <wrapper-path> <args...>

bin/agent-<name> keeps only its usage check and execs this file; the flow is agentkit.adapters.workers.
Run as a file with -I (no PYTHONPATH, no cwd on sys.path) so a checkout's own agentkit/ never shadows the one
next to the wrapper; `python3 -m agentkit.cli.worker` works the same with the package on sys.path.
"""

import os
import signal
import sys

if __name__ == "__main__" and not __package__:
    sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))

from agentkit.adapters.local import FileRunStore, SafeFileLogs, SubprocessRunner, SystemClock  # noqa: E402
from agentkit.adapters.workers import detach, registry  # noqa: E402
from agentkit.adapters.workers.base import Context  # noqa: E402


def main(argv: list[str]) -> int:
    """Run the named worker launcher, detaching into a new session by default.

    Args:
        argv: command-line arguments after the script name (name, wrapper path, launcher args).

    Returns:
        The worker exit code relayed through the foreground launcher.
    """
    # Behave like the bash launchers did: default SIGINT/SIGPIPE, also for the exec'd agent-run.
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    if len(argv) < 3 or argv[0] not in registry.ROWS:
        sys.stderr.write("usage: worker.py <%s> <wrapper-path> <ID> [flags] <prompt>\n" % "|".join(registry.ROWS))
        return 2
    name: str = argv[0]
    self_path: str = argv[1]
    raw_args: list[str] = list(argv[2:])
    attached = detach.attached_flag(raw_args) or detach.is_attached()
    args: list[str] = detach.strip_attached(raw_args)
    pre_id = name == "agy" and bool(args) and args[0] in ("-h", "--help", "--models", "--quota", "--account-add")
    if not attached and not pre_id and not detach.is_child():
        child_env = dict(os.environ)
        child_env[detach.ATTACHED_ENV] = "0"
        child_env[detach.CHILD_ENV] = "1"
        child_env[detach.HOLDER_ENV] = str(os.getpid())
        command = [sys.executable, "-I", os.path.abspath(__file__), name, self_path, *args]
        return detach.run_detached(command, child_env)
    os.environ[detach.ATTACHED_ENV] = "1" if attached else "0"
    env = dict(os.environ)
    holder = env.pop(detach.HOLDER_ENV, "")
    context_pid = int(holder) if detach.is_child() and holder.isdigit() else os.getpid()
    runner = SubprocessRunner(self_path)

    def _logs_factory(root: str, safefile: str) -> SafeFileLogs:
        return SafeFileLogs(runner, env, safefile, root)

    context = Context(
        runner=runner,
        clock=SystemClock(),
        env=env,
        script_root=os.path.dirname(os.path.dirname(self_path)),
        self_path=self_path,
        store_factory=FileRunStore,
        logs_factory=_logs_factory,
        pid=context_pid,
    )
    return registry.create(name, context).main(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

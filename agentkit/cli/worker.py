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
from agentkit.adapters.workers import registry  # noqa: E402
from agentkit.adapters.workers.base import Context  # noqa: E402


def main(argv):
    # Behave like the bash launchers did: default SIGINT/SIGPIPE, also for the exec'd agent-run.
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    if len(argv) < 3 or argv[0] not in registry.ROWS:
        sys.stderr.write("usage: worker.py <%s> <wrapper-path> <ID> [flags] <prompt>\n" % "|".join(registry.ROWS))
        return 2
    name, self_path, args = argv[0], argv[1], argv[2:]
    env = dict(os.environ)
    runner = SubprocessRunner(self_path)
    ctx = Context(runner=runner, clock=SystemClock(), env=env, script_root=os.path.dirname(os.path.dirname(self_path)),
                  self_path=self_path, store_factory=FileRunStore,
                  logs_factory=lambda root, safefile: SafeFileLogs(runner, env, safefile, root))
    return registry.create(name, ctx).main(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

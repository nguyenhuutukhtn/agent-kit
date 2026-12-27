"""Qwen Code CLI adapter: minimal flow (no resume, failover, post-run parse, usage or notify): agent-run is exec'd.

Headless Qwen hides shell/write tools unless --yolo (`auto` still hides them: AM-T6). The macOS seatbelt sandbox
keeps writes inside the project + tmp, like codex workspace-write.
"""

from __future__ import annotations

from agentkit.adapters.workers.base import ROLES, Exit, Options, WorkerProvider

USAGE = 'usage: agent-qwen <ID> [--role coding|review|qc|research] [--model M] [--minutes N] "<prompt>"'


class QwenProvider(WorkerProvider):
    label = "agent-qwen"
    post_run = False

    def parse_args(self, args):
        o = Options(id=args[0], original=list(args))
        rest = args[1:]
        while rest and rest[0].startswith("--"):
            flag = rest[0]
            if flag == "--role" and len(rest) < 2:
                self.err(USAGE)
                raise Exit(2)
            if flag not in ("--role", "--minutes", "--model"):
                self.say("unknown option %s" % flag)
                raise Exit(2)
            if len(rest) < 2:  # the old bash loop died on its unset $2 (set -u): same exit status
                self.err("%s: $2: unbound variable" % self.ctx.self_path)
                raise Exit(1)
            value = rest[1]
            if flag == "--role" and value not in ROLES:
                self.err("invalid role")
                raise Exit(2)
            setattr(o, flag[2:], value)
            o.model_set = o.model_set or flag == "--model"
            rest = rest[2:]
        if not rest:
            self.say("no prompt")
            raise Exit(2)
        o.prompt = rest[0]
        return o

    def run_flags(self, o):
        return (["--model", o.model] if o.model else []) + ["--launcher", self.label]

    def worker_argv(self, o, prompt):
        model = ["-m", o.model] if o.model_set else []
        return ["qwen", prompt] + model + ["--yolo", "--sandbox", "sandbox-exec", "-o", "stream-json"]

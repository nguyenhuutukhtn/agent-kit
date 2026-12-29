"""OpenCode CLI adapter: provider profiles, scratch config/auth, model/role gate, base diffs, review shell guard.

What only opencode has: its own arg parser (roles research/review/coding/qc, default 75 minutes, opencode/<id> and
opencode-go/<id> models), model/provider profiles, per-run scratch config and opencode-go credential copy, the
registry addendum (coding/qc only), merge-base diff files (single repo and workspace), the review worktree guard
and its JSONL report parser. The shared flow is agentkit.adapters.workers.base.
"""

from __future__ import annotations

import contextlib
import hashlib
import json
import os
import re
import shlex
import sys
import tempfile
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from typing import Any, NoReturn, Protocol, cast

from agentkit.adapters.workers import base
from agentkit.adapters.workers.base import Context, Exit, Options, Row
from agentkit.adapters.workers.opencode_state import (
    capture_state,
    changed_paths,
    denied_reason,
    disallowed_tester_changes,
    filter_verdicts,
    last_session,
    parse_repos,
    report_text,
)
from agentkit.adapters.workers.typed import TypedWorker
from agentkit.ports.worker import CAPTURE, DEVNULL, INHERIT, ProcessResult
from agentkit.shared.verdict import parse as parse_verdict

LABEL = "agent-opencode"
ROLES = ("research", "review", "coding", "qc")
DEFAULT_MINUTES = "75"
DEFAULT_PROVIDER = "deploycom"
DEFAULT_MODEL = "deepseek-ai/deepseek-v4.1-flash-1017"
DIFF_SUFFIX_REVIEW = (
    " You may run git read commands (git diff, log, show, status) and the repo's tests in a jailed shell;"
    " do not modify files."
)
DIFF_SUFFIX_NO_SHELL = " Untracked files must be read with file tools; do not run git."
FOOTER = cast("Callable[[str], str]", base.__dict__["footer"])
ID_RE = re.compile(r"[A-Za-z0-9._-]+")


class RecordLike(Protocol):
    data: dict[str, Any]

    def belongs_to(self, root: str) -> bool: ...


@dataclass
class DiffResult:
    code: int
    data: bytes = b""
    merge: str = ""


def _text(data: bytes) -> str:
    return data.decode("utf-8", "surrogateescape")


def _bytes(value: str) -> bytes:
    return value.encode("utf-8", "surrogateescape")


def _carried(data: dict[str, Any], key: str) -> str:
    value = data.get(key)
    if not value:
        return ""
    return value if isinstance(value, str) else str(value)


def _which(name: str, path: str) -> str:
    for directory in path.split(os.pathsep):
        candidate = os.path.join(directory or ".", name)
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return ""


def valid_model(value: str) -> bool:
    if not value or any(ch.isspace() for ch in value):
        return False
    return any(value.startswith(prefix) and len(value) > len(prefix) for prefix in ("opencode/", "opencode-go/"))


def parse_provider_env(output: str) -> dict[str, str]:
    pairs: dict[str, str] = {}
    for token in shlex.split(output):
        name, sep, value = token.partition("=")
        if sep:
            pairs[name] = value
    return pairs


class OpenCodeProvider(TypedWorker):
    label = LABEL
    addendum_tool = "opencode"
    supports_resume = True
    usage_kind = None
    tokencap = False

    def __init__(self, ctx: Context, row: Row) -> None:
        """Initialize adapter state for one worker invocation.

        Args:
            ctx: Worker context with process runner, clock and log/store factories.
            row: Registry row for this launcher.
        """
        super().__init__(ctx, row)
        self.role = "research"
        self.role_set = False
        self.run_id = ""
        self.review_shell = False
        self.ws_mode = False
        self.ws_repos: list[tuple[str, str]] = []
        self.ws_err = ""
        self.diff_note = ""
        self.shell_on = False
        self.model_opt = False
        self.model = ""
        self.provider = ""
        self.opencode_model = ""
        self.base_url = ""
        self.scratch = ""
        self.auth_path = ""
        self.wt_dirs: list[str] = []
        self.wt_before: list[str] = []
        self.wt_after: list[str] = []
        self.guard_wt = False
        self.wt_changed = ""
        self.log_before = ""
        self.old_umask: int | None = None

    # ---- small helpers ----
    def say(self, text: str) -> None:
        self._out.write(text + "\n")
        self._out.flush()

    def err(self, text: str) -> None:
        self._err.write(text + "\n")
        self._err.flush()

    def lib(self, name: str) -> str:
        path = os.path.join(self._context.script_root, "lib", name)
        if os.path.isfile(path):
            return path
        home = self.env.get("HOME", "")
        return os.path.join(self.env.get("AGENT_KIT_LIB") or os.path.join(home, ".local/share/agent-kit/lib"), name)

    def runs_dir(self) -> str:
        return self.env.get("AGENT_RUNS_DIR") or os.path.join(self.env.get("HOME", ""), ".agent-runs")

    def py(self, name: str, *args: str, **kw: Any) -> ProcessResult:
        return self.run([sys.executable, self.lib(name), *args], **kw)

    def finished(self) -> None:
        self.cleanup()

    def cleanup(self) -> None:
        if self.auth_path:
            with contextlib.suppress(OSError):
                os.remove(self.auth_path)
            self.auth_path = ""
        if self.old_umask is not None:
            os.umask(self.old_umask)
            self.old_umask = None

    def run(self, argv: Sequence[str], **kw: Any) -> ProcessResult:
        if argv and argv[0] == "agent-run":
            return self.run_worker(argv, kw)
        return self._runner.run(argv, env=self.env, **kw)

    def run_worker(self, argv: Sequence[str], kw: dict[str, Any]) -> ProcessResult:
        """Run agent-run with the worktree guard when the role needs it.

        Args:
            argv: agent-run argv.
            kw: Keyword arguments forwarded to the process runner.

        Returns:
            Process result from agent-run.
        """
        if not self.guard_wt:
            return self._runner.run(argv, env=self.env, **kw)
        had = "AGENT_KIT_JAIL" in self.env
        previous = self.env.get("AGENT_KIT_JAIL")
        if self.shell_on:
            self.env["AGENT_KIT_JAIL"] = "require"
        try:
            result = self._runner.run(argv, env=self.env, **kw)
        finally:
            if had and previous is not None:
                self.env["AGENT_KIT_JAIL"] = previous
            else:
                self.env.pop("AGENT_KIT_JAIL", None)
        after = self.snapshot_state()
        if after is None:
            after = ["unreadable"]
        self.wt_after = after
        if after != self.wt_before:
            self.wt_changed = changed_paths(self.wt_before, after) or "worktree state changed"
        return result

    def run_refused(self, o: Options, status: int) -> bool:
        return status == 75 and not self.wt_changed

    def resolve_root(self) -> None:
        result = self.run(["agent-kit", "root"], stdout=CAPTURE)
        if result.code != 0:
            raise Exit(result.code)
        self.root = _text(result.stdout).rstrip("\n")
        self.logs = self._context.logs_factory(self.root, self.lib("safefile.py"))
        self.store = self._context.store_factory(self.runs_dir())

    def allow_gate(self) -> None:
        result = self.run(["agent-kit", "config", "agents.allowed"], stdout=CAPTURE)
        if result.code != 0 or self.agent not in _text(result.stdout).split("\n"):
            self.err(f"agent-{self.agent}: not in agents.allowed for {self.root}")
            raise Exit(3)
        self.gated = True

    def snapshot_usage(self, o: Options) -> None:
        pass

    def drop_before(self) -> None:
        self.cleanup()

    # ---- argument parsing ----
    def parse_args(self, args: Sequence[str]) -> Options:
        run_id = args[0] if args else ""
        if not ID_RE.fullmatch(run_id):
            self.err(f"{LABEL}: invalid ID")
            raise Exit(2)
        o = Options(id=run_id, original=list(args), role="research", minutes=DEFAULT_MINUTES)
        self.role_set = False
        rest = list(args[1:])
        while rest and rest[0].startswith("--"):
            flag = rest[0]
            if len(rest) < 2 or not rest[1]:
                self.err(f"{LABEL}: missing value for {flag}")
                raise Exit(2)
            self.set_opencode_flag(o, flag, rest[1])
            rest = rest[2:]
        if o.model and o.provider:
            self.err(f"{LABEL}: --model cannot be combined with --provider")
            raise Exit(2)
        if len(rest) != 1:
            self.err(f"{LABEL}: expected one prompt")
            raise Exit(2)
        o.prompt = rest[0]
        self.run_id = run_id
        return o

    def set_opencode_flag(self, o: Options, flag: str, value: str) -> None:
        if flag == "--minutes":
            o.minutes, o.minutes_set = value, True
        elif flag == "--role":
            if value not in ROLES:
                self.err(f"{LABEL}: invalid role")
                raise Exit(2)
            o.role, self.role_set = value, True
        elif flag == "--provider":
            o.provider = value
        elif flag == "--model":
            if not valid_model(value):
                self.err(f"{LABEL}: invalid --model {value} (only opencode/<id> or opencode-go/<id> is supported)")
                raise Exit(2)
            o.model = value
        elif flag == "--resume":
            o.resume = o.resume_requested = value
        elif flag == "--base":
            o.base = value
        else:
            self.err(f"{LABEL}: unknown option {flag}")
            raise Exit(2)

    # ---- prepare: root, review.shell and --base diff ----
    def prepare(self, o: Options) -> None:
        """Prepare root, review shell config and optional base diff for this run.

        Args:
            o: Parsed worker options.
        """
        if not _which("opencode", self.env.get("PATH", "")):
            self.err(f"{LABEL}: opencode not found on PATH")
            raise Exit(2)
        try:
            self._context.chdir(self.root or "")
        except OSError:
            raise Exit(2) from None
        self.review_shell = self.read_review_shell()
        if o.base and o.base.startswith("-"):
            self.err(f"{LABEL}: invalid base ref: {o.base}")
            raise Exit(2)
        if o.base or self.review_shell or o.role == "qc":
            self.prepare_workspace(o.id)
        if self.ws_mode and o.base and self.ws_err and not self.ws_err.startswith("no workspace"):
            self.err(f"{LABEL}: {self.ws_err}")
            raise Exit(2)
        if o.base and self.ws_repos:
            self.write_workspace_diff(o)
        elif o.base:
            self.write_single_diff(o)

    def read_review_shell(self) -> bool:
        result = self.run(["agent-kit", "config", "review.shell"], stdout=CAPTURE)
        if result.code != 0:
            raise Exit(2)
        value = _text(result.stdout).rstrip("\n")
        if value not in ("true", "false"):
            self.err(f"{LABEL}: invalid review.shell")
            raise Exit(2)
        return value == "true"

    def prepare_workspace(self, run_id: str) -> None:
        mode = self.run(["agent-kit", "root", "--mode"], stdout=CAPTURE)
        if mode.code == 0 and _text(mode.stdout).rstrip("\n") == "workspace":
            self.ws_mode = True
            self.read_task_repos(run_id)

    def read_task_repos(self, run_id: str) -> None:
        task = run_id
        root = self.root or ""
        while not os.path.isfile(os.path.join(root, "build", "tasks", task + ".json")) and "-" in task:
            task = task.rsplit("-", 1)[0]
        path = os.path.join(root, "build", "tasks", task + ".json")
        if not os.path.isfile(path):
            self.ws_err = f"no workspace task state: build/tasks/{task}.json"
            return
        try:
            with open(path, encoding="utf-8") as handle:
                parsed = parse_repos(json.load(handle))
        except (OSError, ValueError, KeyError, TypeError):
            self.ws_repos = []
            self.ws_err = f"invalid workspace task state: build/tasks/{task}.json"
            return
        self.ws_repos = parsed

    def git(self, prefix: Sequence[str], *args: str, stderr: str = INHERIT) -> ProcessResult:
        return self.run(["git", *prefix, *args], stdout=CAPTURE, stderr=stderr)

    def repo_diff(self, worktree: str | None, base_ref: str) -> DiffResult:
        prefix = ["-C", worktree] if worktree else []
        where = f" in {worktree}" if worktree else ""
        target_result = self.git(prefix, "rev-parse", "--verify", "--quiet", base_ref + "^{commit}", stderr=DEVNULL)
        target = _text(target_result.stdout).rstrip("\n")
        if target_result.code != 0 or not target:
            self.err(f"{LABEL}: base ref does not resolve to a commit{where}: {base_ref}")
            return DiffResult(2)
        merge_result = self.git(prefix, "merge-base", "HEAD", target, stderr=DEVNULL)
        merge_base = _text(merge_result.stdout).rstrip("\n")
        if merge_result.code != 0 or not merge_base:
            self.err(f"{LABEL}: no merge base between HEAD and {base_ref}{where}")
            return DiffResult(2)
        quiet = self.git(prefix, "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--quiet", merge_base)
        if quiet.code not in (0, 1):
            self.err(f"{LABEL}: git diff failed{where}")
            return DiffResult(quiet.code)
        untracked_result = self.git(prefix, "ls-files", "--others", "--exclude-standard")
        if untracked_result.code != 0:
            self.err(f"{LABEL}: git ls-files failed{where}")
            return DiffResult(2)
        untracked = _text(untracked_result.stdout).rstrip("\n")
        if quiet.code == 0 and not untracked:
            return DiffResult(3)
        diff = self.git(prefix, "diff", "--no-color", "--no-ext-diff", "--no-textconv", merge_base)
        if diff.code != 0:
            return DiffResult(2)
        tail = b"\nUntracked files:\n" + (_bytes(untracked) + b"\n" if untracked else b"")
        return DiffResult(0, b"merge-base " + _bytes(merge_base) + b"\n" + diff.stdout + tail, merge_base)

    def write_diff(self, diff_name: str, data: bytes) -> None:
        logs = self.logs
        assert logs is not None
        if not logs.write(diff_name, data):
            raise Exit(3)

    def diff_path(self, run_id: str) -> str:
        return f"{self.root}/build/logs/{run_id}.diff"

    def write_single_diff(self, o: Options) -> None:
        result = self.repo_diff(None, o.base)
        if result.code == 3:
            self.err(f"{LABEL}: no changes relative to {o.base}")
            raise Exit(2)
        if result.code != 0:
            raise Exit(result.code)
        self.write_diff(self.run_id + ".diff", result.data)
        self.diff_note = (
            f"Read {self.diff_path(o.id)} (merge-base {result.merge}): it holds the diff and untracked file list."
        )

    def write_workspace_diff(self, o: Options) -> None:
        buffer = bytearray()
        all_empty = True
        for name, worktree in self.ws_repos:
            buffer += _bytes(f"### repo: {name}\n")
            result = self.repo_diff(worktree, o.base)
            if result.code == 3:
                buffer += b"no changes\n\n"
            elif result.code == 0:
                all_empty = False
                buffer += b"worktree " + _bytes(worktree) + b"\n" + result.data.rstrip(b"\n") + b"\n\n"
            else:
                raise Exit(result.code)
        if all_empty:
            self.err(f"{LABEL}: no changes relative to {o.base}")
            raise Exit(2)
        self.write_diff(o.id + ".diff", bytes(buffer))
        self.diff_note = (
            f"Read {self.diff_path(o.id)}: it holds one section per repo of the task (### repo: <name>, with its "
            f"worktree path and merge-base against {o.base}) with the diff and untracked file list."
        )

    # ---- resume, provider/model, scratch ----
    def resume(self, o: Options) -> None:
        if o.resume == "last":
            logs = self.logs
            data = logs.read(o.id + ".log") if logs is not None else None
            session = last_session(_text(data)) if data is not None else ""
            if not session:
                self.err(f"{LABEL}: no session recorded for {o.id}")
                raise Exit(2)
            o.resume = session
        store = self.store
        record = store.load_run(o.id) if store is not None else None
        data_record: dict[str, Any] = {}
        if record is not None:
            record_like = cast(RecordLike, record)
            if record_like.belongs_to(self.root or ""):
                data_record = record_like.data
        old_provider = _carried(data_record, "provider")
        old_cap = _carried(data_record, "capMinutes")
        old_role = _carried(data_record, "role")
        old_model = _carried(data_record, "model")
        if not o.model and not o.provider:
            if valid_model(old_model):
                o.model = old_model
            else:
                o.provider = old_provider
        if not self.role_set and old_role in ROLES:
            o.role = old_role
        if not o.minutes_set and re.fullmatch(r"[0-9]+", old_cap) and int(old_cap) != 0:
            o.minutes = old_cap

    def configure(self, o: Options) -> None:
        """Set role flags, provider/model and the per-run scratch directory.

        Args:
            o: Parsed worker options.
        """
        self.role = o.role
        self.shell_on = o.role == "review" and self.review_shell
        self.guard_wt = self.shell_on or o.role == "qc"
        self.configure_model(o)
        self.prepare_scratch(o)

    def configure_model(self, o: Options) -> None:
        if o.model:
            self.model_opt = True
            self.provider, self.model, self.opencode_model = "opencode", o.model, o.model
            self.base_url = ""
            return
        self.model_opt = False
        provider = o.provider or DEFAULT_PROVIDER
        if self.py("provider.py", "allowed", "--name", provider).code != 0:
            self.err(f"{LABEL}: provider {provider}: not allowed in this repo")
            raise Exit(2)
        result = self.py(
            "provider.py", "env", "--name", provider, "--kind", "deepseek", "--label", LABEL, stdout=CAPTURE
        )
        if result.code != 0:
            raise Exit(2)
        values = parse_provider_env(_text(result.stdout))
        self.provider = provider
        self.env["DEPLOY_API_KEY"] = values.get("AGENT_KIT_PROVIDER_KEY", "")
        self.base_url = values.get("AGENT_KIT_PROVIDER_BASE_URL", "")
        self.model = values.get("AGENT_KIT_PROVIDER_MODEL") or DEFAULT_MODEL
        self.opencode_model = "deploy/" + self.model
        for key in ("AGENT_KIT_PROVIDER_KEY", "AGENT_KIT_PROVIDER_BASE_URL", "AGENT_KIT_PROVIDER_MODEL"):
            self.env.pop(key, None)

    def prepare_scratch(self, o: Options) -> None:
        self.scratch = os.path.join(self.root or "", "build", "scratch", o.id, "opencode")
        if self.old_umask is None:
            self.old_umask = os.umask(0o077)
        dirs = [self.scratch] + [
            os.path.join(self.scratch, part) for part in ("config", "config/opencode", "data", "cache", "home")
        ]
        try:
            for path in dirs:
                os.makedirs(path, exist_ok=True)
            for path in dirs:
                os.chmod(path, 0o700)
            if self.model.startswith("opencode-go/") and len(self.model) > len("opencode-go/"):
                self.write_auth()
            self.write_config(o)
        except OSError:
            raise Exit(2) from None

    def write_auth(self) -> None:
        source = os.path.join(self.env.get("HOME", ""), ".local/share/opencode/auth.json")
        target = os.path.join(self.scratch, "data", "opencode", "auth.json")
        self.auth_path = target
        try:
            with open(source, encoding="utf-8") as handle:
                raw_auth: Any = json.load(handle)
        except (OSError, ValueError):
            self.no_go_credential()
        credential = cast("dict[str, Any]", raw_auth).get("opencode-go") if isinstance(raw_auth, dict) else None
        if not isinstance(credential, dict):
            self.no_go_credential()
        try:
            os.makedirs(os.path.dirname(target), mode=0o700, exist_ok=True)
            descriptor, temporary = tempfile.mkstemp(dir=os.path.dirname(target))
            try:
                os.fchmod(descriptor, 0o600)
                with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
                    json.dump({"opencode-go": cast("dict[str, object]", credential)}, handle)
                os.replace(temporary, target)
            finally:
                if os.path.exists(temporary):
                    os.unlink(temporary)
            os.chmod(target, 0o600)
        except OSError as exc:
            self.err(f"{LABEL}: failed to write scratch opencode auth: {exc}")
            raise Exit(2) from None

    def no_go_credential(self) -> NoReturn:
        self.err(f"{LABEL}: no opencode-go credential in ~/.local/share/opencode/auth.json (run opencode auth login)")
        raise Exit(2)

    def write_config(self, o: Options) -> None:
        if o.role in ("coding", "qc"):
            permission = {"edit": "allow", "bash": "allow", "webfetch": "deny", "external_directory": "deny"}
        else:
            permission = {
                "edit": "deny",
                "bash": "allow" if self.shell_on else "deny",
                "webfetch": "deny",
                "external_directory": "deny",
            }
        config: dict[str, object] = {"$schema": "https://opencode.ai/config.json"}
        if self.base_url:
            config["provider"] = {
                "deploy": {
                    "npm": "@ai-sdk/openai-compatible",
                    "name": "Deploy",
                    "options": {"baseURL": self.base_url, "apiKey": "{env:DEPLOY_API_KEY}"},
                    "models": {self.model: {"name": self.model}},
                }
            }
        config.update(
            {
                "permission": permission,
                "experimental": {"continue_loop_on_deny": True},
                "snapshot": False,
            }
        )
        path = os.path.join(self.scratch, "config", "opencode", "opencode.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(config, handle)
        os.chmod(path, 0o600)

    # ---- worker env, prompt, argv ----
    def worker_env(self, o: Options) -> None:
        """Record worktree state for guarded roles and snapshot the pre-run log signature.

        Args:
            o: Parsed worker options.
        """
        self.role = o.role
        self.shell_on = o.role == "review" and self.review_shell
        self.guard_wt = self.shell_on or o.role == "qc"
        self.wt_changed = ""
        self.wt_after = []
        if self.guard_wt:
            if self.shell_on and self.ws_mode and not self.ws_repos:
                detail = self.ws_err or "no workspace task state"
                self.err(
                    f"{LABEL}: review shell in a workspace needs the task repos: {detail} "
                    "(set review.shell = false for a read-only review)"
                )
                raise Exit(2)
            self.wt_dirs = [worktree for _, worktree in self.ws_repos] if self.ws_repos else [self.root or ""]
            state = self.snapshot_state()
            if state is None:
                self.err(f"{LABEL}: cannot record worktree state")
                raise Exit(2)
            self.wt_before = state
            self.wt_after = state
        self.log_before = self.log_signature(o.id)

    def snapshot_state(self) -> list[str] | None:
        return capture_state(
            lambda argv, stderr: self.run(["git", *argv], stdout=CAPTURE, stderr=stderr), self.wt_dirs, self.run_id
        )

    def log_signature(self, run_id: str) -> str:
        logs = self.logs
        data = logs.read(run_id + ".log", quiet=True) if logs is not None else None
        return hashlib.sha256(data or b"").hexdigest()

    def compose_prompt(self, o: Options) -> str:
        prompt = o.prompt
        if self.diff_note:
            suffix = DIFF_SUFFIX_REVIEW if self.shell_on else DIFF_SUFFIX_NO_SHELL
            prompt += "\n\n" + self.diff_note + suffix
        if o.role in ("coding", "qc"):
            if not o.resume:
                extra = self.addendum(o)
                if extra:
                    prompt += "\n\n" + extra
            prompt += FOOTER(o.id)
        return prompt

    def addendum(self, o: Options) -> str:
        if self.env.get("AGENT_KIT_NO_ADDENDUM") == "1":
            return ""
        args = ["addendum", "--tool", "opencode", "--role", o.role]
        if self.model_opt:
            args += ["--model", o.model, "--provider", self.provider]
        result = self.py("models.py", *args, stdout=CAPTURE, stderr=CAPTURE)
        output = _text(result.stdout)
        if output.endswith("\n"):
            output = output[:-1]
        first = _text(result.stderr).split("\n", 1)[0]
        if result.code != 0:
            self.err(f"{LABEL}: registry addendum skipped: {first}")
            return ""
        if not output:
            return ""
        name = first[len("addendum: ") :] if first.startswith("addendum: ") else first
        self.err(f"{LABEL}: addendum {name} ({len(output)} chars)")
        return output

    def agent_run_args(self, o: Options) -> list[str]:
        args = [
            o.id,
            "--role",
            o.role,
            "--minutes",
            o.minutes,
            "--model",
            self.model,
            "--provider",
            self.provider,
            "--launcher",
            LABEL,
        ]
        if o.resume:
            args.append("--append")
        if o.role in ("coding", "qc") or self.shell_on:
            args.append("--jail")
        return [*args, "--", *self.worker_argv(o, self.compose_prompt(o))]

    def worker_argv(self, o: Options, prompt: str) -> list[str]:
        cmd = [
            "env",
            "HOME=" + os.path.join(self.scratch, "home"),
            "XDG_CONFIG_HOME=" + os.path.join(self.scratch, "config"),
            "XDG_DATA_HOME=" + os.path.join(self.scratch, "data"),
            "XDG_CACHE_HOME=" + os.path.join(self.scratch, "cache"),
            "OPENCODE_DISABLE_MODELS_FETCH=1",
            "opencode",
            "run",
            "--format",
            "json",
            "--model",
            self.opencode_model,
        ]
        if o.resume:
            cmd += ["--session", o.resume]
        cmd.append(prompt)
        return cmd

    # ---- post-run ----
    def finish(self, o: Options, status: int) -> int:
        """Publish the worker output and post-run markers.

        Args:
            o: Parsed worker options.
            status: Worker process exit status.

        Returns:
            Final exit status for the launcher.
        """
        tester_bad: list[str] = []
        if o.role == "qc" and self.wt_changed:
            tester_bad = disallowed_tester_changes(self.wt_before, self.wt_after)
        if o.role == "review" and status != 0 and not self.wt_changed and self.log_signature(o.id) == self.log_before:
            self.write_out(o, _bytes(f"NO VERDICT: reviewer did not start (agent-run exit {status})\n"))
            return status
        if o.role == "review":
            self.finish_review(o)
        elif o.role == "qc":
            logs = self.logs
            assert logs is not None
            text = report_text(_text(logs.read(o.id + ".log") or b""))
            if tester_bad:
                self.write_out(o, _bytes(filter_verdicts(text)))
                line = f"NO VERDICT: tester modified the worktree ({', '.join(tester_bad)})\n"
                if not logs.append(o.id + ".out", _bytes(line)):
                    raise Exit(3)
            else:
                self.write_out(o, _bytes(text))
        else:
            logs = self.logs
            assert logs is not None
            self.write_out(o, logs.read(o.id + ".log") or b"")
        if status == 124:
            self.append_killed(o)
        self.append_usage(o)
        if self.wt_changed and status == 0 and not (o.role == "qc" and not tester_bad):
            status = 1
        return status

    def write_out(self, o: Options, data: bytes) -> None:
        logs = self.logs
        assert logs is not None
        if not logs.write(o.id + ".out", data):
            raise Exit(3)

    def finish_review(self, o: Options) -> None:
        logs = self.logs
        assert logs is not None
        raw = logs.read(o.id + ".log")
        log_text = _text(raw) if raw is not None else ""
        text = report_text(log_text)
        if self.wt_changed:
            text = filter_verdicts(text)
        self.write_out(o, _bytes(text))
        if self.wt_changed:
            line = f"NO VERDICT: reviewer modified the worktree ({self.wt_changed})\n"
            if not logs.append(o.id + ".out", _bytes(line)):
                raise Exit(3)
        elif not self.has_verdict(o):
            line = f"NO VERDICT: {denied_reason(log_text)}\n"
            if not logs.append(o.id + ".out", _bytes(line)):
                raise Exit(3)

    def has_verdict(self, o: Options) -> bool:
        """True when the review output contains an accepted verdict line."""
        logs = self.logs
        data = logs.read(o.id + ".out") if logs is not None else None
        return parse_verdict(_text(data or b""), ("PASS", "FIX")) is not None

    def append_killed(self, o: Options) -> None:
        logs = self.logs
        assert logs is not None
        killed = logs.read(o.id + ".killed", quiet=True)
        if killed is None:
            return
        message = _text(killed).rstrip("\n")
        if not message:
            return
        first = message.split("\n", 1)[0]
        logs.append(o.id + ".out", _bytes(f"KILLED: {first}\n"))

    def append_usage(self, o: Options) -> None:
        logs = self.logs
        store = self.store
        assert logs is not None and store is not None
        data = logs.read(o.id + ".log") or b""
        registry = store.run_path(o.id)
        result = self.py(
            "usage.py",
            "opencode",
            "--log",
            "-",
            "--model",
            self.model,
            "--provider",
            self.provider,
            "--registry",
            registry,
            stdin=data,
            stdout=CAPTURE,
        )
        line = _text(result.stdout).rstrip("\n")
        logs.append(o.id + ".out", _bytes(line + "\n"))
        if os.path.isfile(self.lib("ledger.py")):
            self.py("ledger.py", "append", os.path.join(self.root or "", "build/logs"), o.id, line, registry)

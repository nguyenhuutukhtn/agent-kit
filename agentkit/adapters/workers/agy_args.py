"""Argument parsing and validation for the Antigravity (agy) worker adapter."""

from __future__ import annotations

import re
from collections.abc import Callable
from dataclasses import dataclass, field

from agentkit.adapters.workers.base import Exit

USAGE = (
    "usage: agent-agy <ID> [--account NAME|auto] [--account-min N] [--model M] [--effort E] [--minutes N] "
    '[--role R] [--resume last|<conversation-id>] [--auto-resume N] [--allow "<words>"] [--allow-claude] '
    '[--min-quota N] [--preset worktree] [--go] [--pnpm] [--edit-only] "<prompt>" | agent-agy --quota '
    "[--account NAME|all] | agent-agy --models [--account NAME] | agent-agy --account-add NAME"
)
DEFAULT_MODEL = "gemini-4-hydrogen-high"
DEFAULT_EFFORT = ""
DEFAULT_MINUTES = "20"
DEFAULT_MIN_QUOTA = "20"
DEFAULT_AUTO_RESUME = "2"
DEFAULT_ACCOUNT_MIN = "30"
DEFAULT_ACCOUNT = "default"
ROLES = ("coding", "review", "qc", "research")
EFFORTS = ("low", "medium", "high", "xhigh", "max")
CARRY_EFFORTS = " low medium high xhigh max "
ID_RE = re.compile(r"[A-Za-z0-9._-]+")
CLAUDE_RE = re.compile(r"claude-(opus|sonnet)-[0-9]+-[0-9]+(-(low|medium|high)|-thinking)?")
MODEL_RE = re.compile(r"(gemini-[0-9.]+-[a-z]+(-(low|medium|high))?|gpt-oss-[0-9a-z]+(-(low|medium|high))?)")
UUID_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}")
MIN_QUOTA_RE = re.compile(r"[0-9]{1,3}")
ACCOUNT_MIN_RE = re.compile(r"[0-9]{1,3}")
AUTO_RESUME_RE = re.compile(r"[0-5]")
MINUTES_RE = re.compile(r"[0-9]+")
ACCOUNT_RE = re.compile(r"[a-z0-9][a-z0-9-]{0,31}")


@dataclass
class AgyArgs:
    id: str = ""
    prompt: str = ""
    model: str = DEFAULT_MODEL
    model_set: bool = False
    effort: str = DEFAULT_EFFORT
    effort_set: bool = False
    minutes_raw: str = DEFAULT_MINUTES
    minutes: int = 20
    minutes_set: bool = False
    min_quota_raw: str = DEFAULT_MIN_QUOTA
    min_quota: int = 20
    min_quota_set: bool = False
    auto_resume_raw: str = DEFAULT_AUTO_RESUME
    auto_resume: int = 2
    role: str = ""
    resume: str = ""
    account_mode: str = ""
    account_min_raw: str = DEFAULT_ACCOUNT_MIN
    account_min: int = 30
    account_min_set: bool = False
    allow_claude: bool = False
    edit_only: bool = False
    go: bool = False
    go_set: bool = False
    pnpm: bool = False
    pnpm_set: bool = False
    preset: str = ""
    preset_set: bool = False
    extra_allow: list[str] = field(default_factory=list)
    user_allow: list[str] = field(default_factory=list)
    user_allow_set: bool = False


def parse_args(args: list[str], err: Callable[[str], None]) -> AgyArgs:
    if not args:
        raise Exit(1)
    run_id = args[0]
    if not ID_RE.fullmatch(run_id):
        err(f"bad ID: {run_id}")
        raise Exit(2)
    o = AgyArgs(id=run_id)
    rest = list(args[1:])
    while rest and rest[0].startswith("--"):
        rest = _parse_flag(o, rest, err)
    if not rest or not rest[0]:
        err("no prompt")
        raise Exit(2)
    o.prompt = rest[0]
    return o


BOOL_FLAGS = {
    "--allow-claude": ("allow_claude", None),
    "--edit-only": ("edit_only", None),
    "--go": ("go", "go_set"),
    "--pnpm": ("pnpm", "pnpm_set"),
}
VALUE_FLAGS = {
    "--model": ("model", "model_set"),
    "--effort": ("effort", "effort_set"),
    "--minutes": ("minutes_raw", "minutes_set"),
    "--min-quota": ("min_quota_raw", "min_quota_set"),
    "--auto-resume": ("auto_resume_raw", None),
    "--role": ("role", None),
    "--resume": ("resume", None),
    "--preset": ("preset", "preset_set"),
}


def _parse_flag(o: AgyArgs, rest: list[str], err: Callable[[str], None]) -> list[str]:
    """Consume one flag from rest into o and return the remaining arguments."""
    flag = rest[0]
    if flag in BOOL_FLAGS:
        field_name, set_name = BOOL_FLAGS[flag]
        setattr(o, field_name, True)
        if set_name is not None:
            setattr(o, set_name, True)
        return rest[1:]
    if flag in ("--account", "--account-min"):
        value = rest[1] if len(rest) >= 2 else ""
        if not value:
            raise Exit(2)
        setattr(o, "account_mode" if flag == "--account" else "account_min_raw", value)
        if flag == "--account-min":
            o.account_min_set = True
        return rest[2:]
    if len(rest) < 2 or not rest[1]:
        err(f"missing value for {flag}")
        raise Exit(2)
    value = rest[1]
    if flag == "--allow":
        o.extra_allow.append(value)
        o.user_allow.append(value)
        o.user_allow_set = True
        return rest[2:]
    if flag not in VALUE_FLAGS:
        err(f"unknown option {flag}")
        raise Exit(2)
    field_name, set_name = VALUE_FLAGS[flag]
    setattr(o, field_name, value)
    if set_name is not None:
        setattr(o, set_name, True)
    return rest[2:]


def validate_pre_root(o: AgyArgs, err: Callable[[str], None]) -> None:
    if not AUTO_RESUME_RE.fullmatch(o.auto_resume_raw):
        err(f"agent-agy: invalid auto-resume: {o.auto_resume_raw}")
        raise Exit(2)
    o.auto_resume = int(o.auto_resume_raw)
    if not MIN_QUOTA_RE.fullmatch(o.min_quota_raw) or int(o.min_quota_raw) > 100:
        err(f"agent-agy: invalid min-quota: {o.min_quota_raw}")
        raise Exit(2)
    o.min_quota = int(o.min_quota_raw)
    _validate_model(o.model, o.allow_claude, err)
    if o.effort and o.effort not in ("low", "medium", "high", "xhigh", "max"):
        err(f"agent-agy: invalid effort: {o.effort}")
        raise Exit(2)
    if not MINUTES_RE.fullmatch(o.minutes_raw):
        err(f"agent-agy: invalid minutes: {o.minutes_raw}")
        raise Exit(2)
    o.minutes = int(o.minutes_raw)
    if o.role and o.role not in ROLES:
        err(f"agent-agy: invalid role: {o.role}")
        raise Exit(2)
    if o.resume and o.resume != "last" and not UUID_RE.fullmatch(o.resume):
        err(f"agent-agy: invalid conversation id: {o.resume}")
        raise Exit(2)


def _validate_model(model: str, allow_claude: bool, err: Callable[[str], None]) -> None:
    if model.startswith("claude-"):
        if not allow_claude:
            err("agent-agy: claude models are reserved for the PM")
            raise Exit(2)
        if not CLAUDE_RE.fullmatch(model):
            err(f"agent-agy: invalid model: {model}")
            raise Exit(2)
        return
    if not MODEL_RE.fullmatch(model):
        err(f"agent-agy: invalid model: {model}")
        raise Exit(2)

"""Review/test verdict parsing, coder escalation and resume command building."""
from __future__ import annotations

import re
import shlex

from agentkit.shared import deps
from agentkit.shared.verdict import parse as parse_verdict
from agentkit.chain.state import _safe_read_text
from agentkit.shared.deps import resolve_coder_model_key


def parse_findings(text: str) -> tuple[list[str], bool, bool]:
    """Return (precise_findings, has_design, has_missing) from reviewer output."""
    findings: list[str] = []
    has_design = False
    has_missing = False
    for raw in text.splitlines():
        line = raw.rstrip("\r\n")
        if re.match(r"^MISSING:", line):
            has_missing = True
        if re.match(r"^([-*] )?DESIGN:", line):
            has_design = True
        norm = re.sub(r"^(?:[-*] |[0-9]+\. )", "", line)
        m = re.match(r"^`([^`]+)`(.*)$", norm)
        if m:
            norm = m.group(1) + m.group(2)
        if re.match(r"^(.+):([0-9]+) — (.+)$", norm):
            findings.append(norm)
    return findings, has_design, has_missing


def parse_tester_verdict(text: str) -> str:
    """Last tester verdict (PASS or FAIL), or 'none'."""
    return parse_verdict(text, ("PASS", "FAIL")) or "none"


def escalate_coder(
    tool: str,
    model: str,
    provider: str,
    fix_minutes: int,
    ident: str,
) -> dict | None:
    """Pick the next higher active non-ask-first coding model from routing.coding_high."""
    data = deps.models.load_registry()
    current_key = resolve_coder_model_key(data, tool, model, provider)
    order = data["routing"].get("coding_high", [])
    allowed_tools = data.get("allowed_tools")
    allowed_set = set(allowed_tools) if allowed_tools is not None else None

    if current_key in order:
        start_idx = order.index(current_key) - 1
    else:
        start_idx = len(order) - 1

    for idx in range(start_idx, -1, -1):
        cand_name = order[idx]
        cand = data.get("model." + cand_name)
        if not isinstance(cand, dict):
            continue
        if "coding" not in cand.get("roles", []):
            continue
        if deps.models.skip_reason(cand, excluded=set(), include_ask=False, allowed_tools=allowed_set) is not None:
            continue
        launch = cand["launch"]
        flags = deps.models.provider_flags(cand)
        if flags:
            launch += " " + flags
        effort = cand.get("effort", "")
        if "{effort}" in launch and not effort:
            continue
        rendered = (
            launch.replace("{ID}", ident)
            .replace("{effort}", effort)
            .replace("{minutes}", str(fix_minutes))
            .replace("{model}", cand["id"])
        )
        argv = shlex.split(rendered)
        if cand["tool"] in ("claude", "opencode") and "--role" not in argv:
            argv.extend(["--role", "coding"])
        if cand["tool"] == "agy" and cand["id"].startswith("claude-") and "--allow-claude" not in argv:
            argv.append("--allow-claude")
        return {
            "name": cand_name,
            "tool": cand["tool"],
            "id": cand["id"],
            "quota_pool": cand["quota_pool"],
            "argv": argv,
        }
    return None


def build_resume_cmd(coder_argv: list[str], root: str, ident: str, prompt: str) -> list[str]:
    """Construct a --resume command preserving original coder wrapper flags."""
    if len(coder_argv) < 2:
        raise ValueError("invalid coder command")
    wrapper = coder_argv[0]
    run_id = coder_argv[1]
    result = [wrapper, run_id]
    value_flags = {
        "--model", "--provider", "--providers", "--role", "--effort",
        "--minutes", "--account", "--preset", "--sandbox", "--flags", "--brief",
    }
    bool_flags = {"--allow-claude", "--jail", "--append"}
    i = 2
    while i < len(coder_argv):
        arg = coder_argv[i]
        if arg == "--resume":
            i += 2
            continue
        if arg in value_flags and i + 1 < len(coder_argv):
            result.extend([arg, coder_argv[i + 1]])
            i += 2
            continue
        if arg in bool_flags:
            result.append(arg)
            i += 1
            continue
        if arg.startswith("--"):
            result.append(arg)
            i += 1
            continue
        # Positional prompt: drop old prompt and stop.
        break
    resume_target = "last"
    if wrapper == "agent-deepseek":
        log_text = _safe_read_text(root, ident + ".log", 1048576) or ""
        found = ""
        for line in log_text.splitlines():
            if line.startswith("session: "):
                candidate = line[len("session: "):].strip()
                if candidate:
                    found = candidate
        if found:
            resume_target = found
    result.extend(["--resume", resume_target, prompt])
    return result


__all__ = [
    'parse_findings',
    'parse_tester_verdict',
    'escalate_coder',
    'build_resume_cmd',
]

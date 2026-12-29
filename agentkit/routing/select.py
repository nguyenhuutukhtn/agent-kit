"""Model route selection, candidate parsing and escalation ranking."""
from __future__ import annotations

import json
import re
import shlex
import subprocess

from agentkit.shared import deps
from agentkit.shared.deps import resolve_coder_model_key


def _flag_value(argv: list[str], flag: str) -> str:
    for i in range(len(argv) - 1):
        if argv[i] == flag:
            return argv[i + 1]
    return ""


def _set_flag_value(argv: list[str], flag: str, value: str) -> list[str]:
    out = list(argv)
    for i in range(len(out) - 1):
        if out[i] == flag:
            out[i + 1] = value
            return out
    out.extend([flag, value])
    return out


def coder_family(tool: str, model: str = "", provider: str = "") -> str:
    try:
        data = deps.models.load_registry()
        key = resolve_coder_model_key(data, tool, model, provider)
        if key and ("model." + key) in data:
            fam = data["model." + key].get("family")
            if isinstance(fam, str) and fam:
                return fam
        if model:
            for k, row in data.items():
                if k.startswith("model.") and isinstance(row, dict):
                    if row.get("id") == model or k[6:] == model:
                        fam = row.get("family")
                        if isinstance(fam, str) and fam:
                            return fam
    except Exception:
        pass
    if tool == "claude":
        return "claude"
    if tool == "deepseek":
        return "deepseek"
    if tool == "qwen":
        return "qwen"
    if tool == "glm":
        return "glm"
    if tool == "codex":
        return "minimax" if "minimax" in model.lower() else "gpt"
    if tool == "agy":
        return "claude" if model.startswith("claude-") else "gemini"
    return ""


def tester_role_for_tool(tool: str) -> str:
    """Return a --role value accepted by the launcher for the qc/tester stage.

    Args:
        tool: Worker tool name, e.g. ``opencode`` or ``codex``.

    Returns:
        A role accepted by that worker launcher.
    """
    if tool == "claude":
        return "review"
    return "qc"


_COST_RANK = {
    "low": 0,
    "free-temp": 0,
    "pay-per-use": 1,
    "medium": 1,
    "subscription": 2,
    "high": 2,
    "scarce": 3,
}


def _model_tier(cost_class: str, ask: bool, in_high: bool) -> tuple[int, int, int]:
    return (_COST_RANK.get(cost_class.lower(), -1), 1 if ask else 0, 1 if in_high else 0)


def _normalize_candidate(cand: dict, role: str, run_id: str) -> dict | None:
    launch = str(cand.get("launch") or "").strip()
    if launch:
        launch = launch.replace("<ID>", run_id).replace("{ID}", run_id)
        try:
            argv = shlex.split(launch)
        except ValueError:
            argv = []
    else:
        argv = []
    tool = str(cand.get("tool") or "").strip()
    if not tool and argv and argv[0].startswith("agent-"):
        tool = argv[0][len("agent-"):]
    model_id = str(cand.get("id") or cand.get("model") or "").strip()
    if not model_id and argv:
        model_id = _flag_value(argv, "--model")
    name = str(cand.get("name") or model_id or tool).strip()
    if not argv and tool:
        argv = [f"agent-{tool}", run_id]
        if model_id:
            argv.extend(["--model", model_id])
    if not argv or not tool:
        return None
    if len(argv) >= 2 and argv[1] in ("<ID>", "{ID}"):
        argv[1] = run_id
    account = str(cand.get("account") or "").strip() or _flag_value(argv, "--account")
    if account and not _flag_value(argv, "--account") and tool == "agy":
        argv = _set_flag_value(argv, "--account", account)
    provider = str(cand.get("provider") or "").strip() or _flag_value(argv, "--provider")
    family = str(cand.get("family") or "").strip() or coder_family(tool, model_id, provider)
    effort = str(cand.get("effort") or "").strip()
    if effort == "-":
        effort = ""
    if not effort:
        effort = _flag_value(argv, "--effort")
    minutes_raw = cand.get("minutes")
    minutes = None
    if isinstance(minutes_raw, int) and minutes_raw > 0:
        minutes = minutes_raw
    elif isinstance(minutes_raw, str) and minutes_raw.isdigit():
        minutes = int(minutes_raw)
    else:
        m_flag = _flag_value(argv, "--minutes")
        if m_flag.isdigit():
            minutes = int(m_flag)
    if tool == "opencode" and (model_id.startswith("opencode/") or model_id.startswith("opencode-go/")) and "--model" not in argv:
        argv.extend(["--model", model_id])
    if role == "review":
        argv = _set_flag_value(argv, "--role", "review")
        if tool == "codex" and "--sandbox" not in argv:
            argv.extend(["--sandbox", "read-only"])
    elif role == "qc":
        argv = _set_flag_value(argv, "--role", tester_role_for_tool(tool))
    elif role == "coding":
        if tool in ("claude", "opencode") and "--role" not in argv:
            argv.extend(["--role", "coding"])
    if tool == "agy" and model_id.startswith("claude-") and "--allow-claude" not in argv:
        argv.append("--allow-claude")
    ask_val = cand.get("ask", "no")
    if isinstance(ask_val, bool):
        ask = ask_val
    else:
        ask = str(ask_val).strip().lower() in ("yes", "true", "1")
    if tool == "deepseek":
        spec = "deepseek"
    elif tool == "opencode":
        spec = f"opencode:{model_id}" if model_id else "opencode"
    elif tool == "codex" and (name == "minimax" or "minimax" in model_id.lower()):
        spec = "minimax"
    elif tool in ("codex", "agy", "claude") and model_id:
        spec = f"{tool}:{model_id}"
    else:
        spec = tool
    return {
        "name": name,
        "tool": tool,
        "id": model_id,
        "family": family,
        "cost_class": str(cand.get("cost_class") or "").strip(),
        "account": account,
        "provider": provider,
        "quota_pool": str(cand.get("quota_pool") or "").strip(),
        "effort": effort,
        "minutes": minutes,
        "ask": ask,
        "spec": spec,
        "launch": " ".join(shlex.quote(a) for a in argv),
        "argv": argv,
        "note": str(cand.get("note") or "").strip(),
    }


def parse_pick_output(stdout: str, role: str, run_id: str) -> list[dict]:
    text = stdout.strip()
    if not text:
        return []
    raw_candidates: list[dict] = []
    if text.startswith("{") or text.startswith("["):
        try:
            payload = json.loads(text)
            if isinstance(payload, dict):
                if isinstance(payload.get("candidates"), list):
                    raw_candidates = [c for c in payload["candidates"] if isinstance(c, dict)]
                elif "launch" in payload or "tool" in payload:
                    raw_candidates = [payload]
            elif isinstance(payload, list):
                raw_candidates = [c for c in payload if isinstance(c, dict)]
        except ValueError:
            raw_candidates = []
    else:
        lines = text.splitlines()
        i = 0
        while i < len(lines):
            line = lines[i]
            m = re.match(r"^\s*(\d+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(.*)$", line)
            if m:
                name, family, cost_class, rest = m.group(2), m.group(3), m.group(4), m.group(5)
                kv = dict(re.findall(r"([a-z_]+)=(\S+)", rest))
                launch = ""
                if i + 1 < len(lines) and re.match(r"^\s+\S", lines[i + 1]):
                    launch = lines[i + 1].strip()
                    i += 1
                raw_candidates.append({
                    "name": name,
                    "family": family,
                    "cost_class": cost_class,
                    "quota": kv.get("quota", ""),
                    "effort": kv.get("effort", ""),
                    "minutes": kv.get("minutes", ""),
                    "ask": kv.get("ask", "no"),
                    "account": kv.get("account", ""),
                    "launch": launch,
                })
            i += 1
    normalized = []
    for item in raw_candidates:
        cand = _normalize_candidate(item, role=role, run_id=run_id)
        if cand is not None:
            normalized.append(cand)
    return normalized


def _select_escalation_candidate(
    candidates: list[dict],
    role: str,
    escalate_from_tool: str = "",
    escalate_from_model: str = "",
    escalate_from_name: str = "",
) -> dict | None:
    def _is_current(cand: dict) -> bool:
        if escalate_from_name and cand["name"] == escalate_from_name:
            return True
        if (
            escalate_from_tool
            and cand["tool"] == escalate_from_tool
            and (not escalate_from_model or cand["id"] == escalate_from_model)
        ):
            return True
        return False

    cur_idx = None
    cur_cand = None
    for idx, cand in enumerate(candidates):
        if _is_current(cand):
            cur_idx = idx
            cur_cand = cand
            break

    try:
        data = deps.models.load_registry()
    except Exception:
        data = None

    routing = data.get("routing") if isinstance(data, dict) else None
    high_order = (
        (routing.get(f"{role}_high") or routing.get(role) or [])
        if isinstance(routing, dict)
        else []
    )

    cur_key = None
    if isinstance(data, dict):
        if escalate_from_name and ("model." + escalate_from_name) in data:
            cur_key = escalate_from_name
        if not cur_key and escalate_from_tool:
            cur_key = resolve_coder_model_key(data, escalate_from_tool, escalate_from_model, "")

    cur_row = data.get("model." + cur_key) if (isinstance(data, dict) and cur_key) else None
    cur_in_high = bool(cur_key and cur_key in high_order)
    cur_pos = high_order.index(cur_key) if cur_in_high else None

    if cur_row is not None or cur_cand is not None:
        cur_cost = str(
            (cur_row.get("cost_class") if cur_row else "")
            or (cur_cand.get("cost_class") if cur_cand else "")
            or ""
        )
        cur_ask = bool(
            (cur_row.get("ask_first") if cur_row else False)
            or (cur_cand.get("ask") if cur_cand else False)
        )
        cur_tier: tuple[int, int, int] | None = _model_tier(cur_cost, cur_ask, in_high=cur_in_high)
    else:
        cur_tier = None

    higher_in_order: list[tuple[int, dict]] = []
    higher_by_tier: list[tuple[tuple[int, int, int], int, int, dict]] = []

    for idx, cand in enumerate(candidates):
        if idx == cur_idx or _is_current(cand):
            continue
        c_key = None
        if isinstance(data, dict):
            if ("model." + cand["name"]) in data:
                c_key = cand["name"]
            else:
                c_key = resolve_coder_model_key(
                    data, cand["tool"], cand["id"], cand.get("provider") or ""
                )
        c_row = data.get("model." + c_key) if (isinstance(data, dict) and c_key) else None
        c_in_high = bool(c_key and c_key in high_order)
        c_pos = high_order.index(c_key) if c_in_high else None

        if cur_pos is not None and c_pos is not None:
            if c_pos < cur_pos:
                higher_in_order.append((c_pos, cand))
            continue

        if cur_tier is not None:
            c_cost = str(
                (c_row.get("cost_class") if c_row else "")
                or cand.get("cost_class")
                or ""
            )
            c_ask = bool(
                (c_row.get("ask_first") if c_row else False)
                or cand.get("ask")
            )
            c_tier = _model_tier(c_cost, c_ask, in_high=c_in_high)
            if c_tier > cur_tier:
                higher_by_tier.append((c_tier, -(c_pos if c_pos is not None else -1), -idx, cand))

    if higher_in_order:
        higher_in_order.sort(key=lambda item: item[0], reverse=True)
        return higher_in_order[0][1]
    if higher_by_tier:
        higher_by_tier.sort(key=lambda item: (item[0], item[1], item[2]))
        return higher_by_tier[0][3]
    if cur_idx is not None and cur_idx > 0 and cur_key is None and cur_tier is None:
        return candidates[cur_idx - 1]
    return None


def pick_stage_route(
    role: str,
    size: str,
    risk: str,
    run_id: str,
    not_family: str = "",
    escalate_from_tool: str = "",
    escalate_from_model: str = "",
    escalate_from_name: str = "",
) -> dict | None:
    base_cmd = [
        "agent-route",
        "pick",
        "--role",
        role,
        "--size",
        size,
        "--risk",
        risk,
        "--id",
        run_id,
        "--json",
    ]
    if not_family:
        base_cmd.extend(["--not-family", not_family])
    escalating = bool(escalate_from_tool or escalate_from_model or escalate_from_name)
    candidates: list[dict] = []
    try:
        if escalating:
            # Include ask-first candidates so a higher tier requiring approval can be held.
            proc = subprocess.run(base_cmd + ["--include-ask"], capture_output=True, text=True)
            if proc.returncode == 0:
                candidates = parse_pick_output(proc.stdout, role=role, run_id=run_id)
        else:
            proc = subprocess.run(base_cmd, capture_output=True, text=True)
            if proc.returncode == 0:
                candidates = parse_pick_output(proc.stdout, role=role, run_id=run_id)
            if not candidates:
                proc_ask = subprocess.run(base_cmd + ["--include-ask"], capture_output=True, text=True)
                if proc_ask.returncode == 0:
                    candidates = parse_pick_output(proc_ask.stdout, role=role, run_id=run_id)
    except OSError:
        return None
    if role == "qc":
        # The tester stage refuses agy (no headless shell); fall through to the next capable row.
        candidates = [c for c in candidates if c.get("tool") != "agy"]
    if not candidates:
        return None
    if escalating:
        return _select_escalation_candidate(
            candidates,
            role=role,
            escalate_from_tool=escalate_from_tool,
            escalate_from_model=escalate_from_model,
            escalate_from_name=escalate_from_name,
        )
    return candidates[0]




__all__ = [
    '_flag_value',
    '_set_flag_value',
    'coder_family',
    'tester_role_for_tool',
    '_COST_RANK',
    '_model_tier',
    '_normalize_candidate',
    'parse_pick_output',
    '_select_escalation_candidate',
    'pick_stage_route',
    'resolve_coder_model_key',
]

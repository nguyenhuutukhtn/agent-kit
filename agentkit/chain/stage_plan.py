"""Stage plan, brief sizing/risk policy and prompt rendering."""
from __future__ import annotations

import os
import re
from pathlib import Path
from typing import Any

from agentkit.shared import deps


PROMPT_STAGES = ("code", "fix", "test", "review", "quality")


PROMPT_PLACEHOLDER_RE = re.compile(r"\{\{([^{}\r\n]+?)\}\}")


KNOWN_PLACEHOLDERS = {
    "outside_owns",
    "impact",
    "id",
    "brief",
    "base",
    "worktree",
    "result_file",
    "findings_file",
    "acceptance",
    "review_source",
    "review_target",
    "decisions",
    "fix_instructions",
    "verify_lines",
    "checklist",
    "report",
}


class PromptTemplateError(Exception):
    pass


def brief_size(brief_text: str) -> str:
    size = deps.brief.header_segment(brief_text, "Size")
    if size:
        first = size.split()[0].strip().rstrip(".,;").upper()
        if first in ("S", "M", "L"):
            return first
    return "S"


def brief_risk(brief_text: str) -> str:
    risk = deps.brief.header_segment(brief_text, "Risk")
    if risk and risk.lower().startswith("high"):
        return "high"
    head = deps.brief.header_text(brief_text)
    if re.search(r"(?:^|[·.\s])Risk:\s*high\b", head, re.I | re.M):
        return "high"
    return "low"


def brief_stages(brief_text: str, brief_path: str = "<brief>") -> list[str] | None:
    stages, errors = deps.brief.parse_stages(brief_text)
    if errors:
        line_no, message = errors[0]
        raise ValueError(f"{brief_path}:{line_no}: Stages: {message}")
    return stages


def brief_tester_none(brief_text: str) -> bool:
    brief: Any = deps.brief
    value = str(brief.header_segment(brief_text, "Tester") or "")
    return str(brief.unwrap_backticks(value)).strip().lower() == "none"


def _default_should_run_test(brief_text: str) -> bool:
    if brief_size(brief_text) in ("M", "L"):
        return True
    if brief_risk(brief_text) == "high":
        return True
    return False


def should_run_test(brief_text: str, no_review: bool = False, no_tester: bool = False, force_test: bool = False) -> bool:
    if no_review or no_tester:
        return False
    if force_test:
        return True
    stages = brief_stages(brief_text)
    if stages is not None:
        return "test" in stages
    if brief_tester_none(brief_text):
        return False
    return _default_should_run_test(brief_text)


def stage_plan(
    brief_text: str,
    brief_path: str = "<brief>",
    no_review: bool = False,
    no_tester: bool = False,
    force_test: bool = False,
) -> dict[str, Any]:
    stages = brief_stages(brief_text, brief_path=brief_path)
    size = brief_size(brief_text)
    risk = brief_risk(brief_text)
    if no_review:
        run_test = False
        test_skip_edge = "no-review"
        run_review = False
        review_skip_edge = "no-review"
    elif stages is not None:
        if "test" not in stages and not (force_test and not no_tester):
            run_test = False
            test_skip_edge = "not-in-stages"
        elif no_tester:
            run_test = False
            test_skip_edge = "no-tester"
        else:
            run_test = True
            test_skip_edge = "not-in-stages"
        run_review = "review" in stages
        review_skip_edge = "not-in-stages"
    else:
        if no_tester:
            run_test = False
            test_skip_edge = "no-tester"
        elif force_test:
            run_test = True
            test_skip_edge = "size-S"
        elif brief_tester_none(brief_text):
            run_test = False
            test_skip_edge = "Tester: none"
        else:
            run_test = _default_should_run_test(brief_text)
            test_skip_edge = "size-S"
        run_review = True
        review_skip_edge = "not-in-stages"
    return {
        "size": size,
        "risk": risk,
        "stages": stages,
        "quality_forced": bool(stages is not None and "quality" in stages),
        "run_code": True if stages is None else ("code" in stages),
        "run_test": run_test,
        "test_skip_edge": test_skip_edge,
        "run_review": run_review,
        "review_skip_edge": review_skip_edge,
        "run_check": True if stages is None else ("check" in stages),
        "check_skip_edge": "not-in-stages",
    }


def resolve_pm_dir(root: str) -> str:
    try:
        cfg_path = os.path.join(root, ".agent-kit.toml")
        mode = "workspace" if deps.config.workspace_header(cfg_path) else "repo"
        values, _, _, _ = deps.config.load_full(root, mode)
        pm_dir = values.get("pm.pm_dir")
        if isinstance(pm_dir, str) and pm_dir.strip():
            return pm_dir.strip()
    except Exception:
        pass
    return "docs"


def report_rel(root: str, ident: str) -> str:
    """Return the report path relative to the task tree: ``<pm_dir>/reports``, or ``build/reports`` when external.

    Args:
        root: root whose config names ``pm.pm_dir``.
        ident: task identifier.
    """
    real_root = os.path.realpath(root)
    rel = os.path.relpath(os.path.realpath(os.path.join(real_root, resolve_pm_dir(root))), real_root)
    # A worker cannot write outside its tree, so an external PM hub gets the report through build/reports.
    if rel == ".." or rel.startswith(".." + os.sep):
        rel = "build"
    return os.path.normpath(os.path.join(rel, "reports", ident + ".md"))


def find_prompt_template(stage: str, root: str) -> Path:
    if stage not in PROMPT_STAGES:
        raise PromptTemplateError(f"unknown prompt stage: {stage}")
    pm_dir = resolve_pm_dir(root)
    override = Path(root) / pm_dir / "prompts" / stage
    if override.is_file():
        return override
    shipped = deps.config.shipped_share_file(f"prompts/{stage}")
    if shipped:
        return Path(shipped)
    raise PromptTemplateError(f"prompt template not found: {stage}")


def render_prompt(stage: str, root: str, context: dict[str, str]) -> tuple[str, str]:
    template_path = find_prompt_template(stage, root)
    try:
        raw = template_path.read_text(encoding="utf-8")
    except OSError as exc:
        raise PromptTemplateError(f"{template_path}: {exc}") from exc
    for lineno, line in enumerate(raw.splitlines(), 1):
        for match in PROMPT_PLACEHOLDER_RE.finditer(line):
            name = match.group(1)
            if name not in KNOWN_PLACEHOLDERS:
                raise PromptTemplateError(f"{template_path}:{lineno}: unknown placeholder {{{{{name}}}}}")
    full_ctx = {key: "" for key in KNOWN_PLACEHOLDERS}
    full_ctx["result_file"] = "none"
    full_ctx["findings_file"] = "none"
    for key, val in context.items():
        if key in KNOWN_PLACEHOLDERS:
            full_ctx[key] = "" if val is None else str(val)
    rendered = PROMPT_PLACEHOLDER_RE.sub(lambda m: full_ctx[m.group(1)], raw)
    return rendered, str(template_path)


__all__ = [
    'PROMPT_STAGES',
    'PROMPT_PLACEHOLDER_RE',
    'KNOWN_PLACEHOLDERS',
    'PromptTemplateError',
    'brief_size',
    'brief_risk',
    'brief_stages',
    'brief_tester_none',
    '_default_should_run_test',
    'should_run_test',
    'stage_plan',
    'resolve_pm_dir',
    'report_rel',
    'find_prompt_template',
    'render_prompt',
]

"""Pipeline command-line parsing and dispatch (lib/pipeline.py compatibility CLI)."""
from __future__ import annotations

import json
import os
import re
import shlex
import subprocess
import sys
from typing import Any, cast

from agentkit.chain.acceptance import (
    acceptance_report_files,
    check_acceptance_gate,
    extract_acceptance,
    extract_output_bullets,
    format_acceptance_refusal,
    latest_run_text,
    mass_edit_limit,
    mass_edit_refusal,
    outside_owns_files,
    outside_owns_report_line,
)
from agentkit.chain import diffbase, impact, questions, rerun, tester, transition_cli
from agentkit.chain.resume import build_resume_cmd, escalate_coder
from agentkit.chain.stage_plan import (
    PromptTemplateError,
    render_prompt,
    report_rel,
    should_run_test,
    stage_plan,
)
from agentkit.chain.state import (
    _safe_read_repo_file,
    _safe_read_text,
    check_cache_path,
    check_content_key,
    init_pipeline,
    question_state,
    read_answer_text,
    read_check_cache,
    record_lock,
    record_pr,
    reset_from,
    start_pr,
    set_pool_wait,
    tree_hash,
    read_pipeline,
    update_stage,
    update_top,
    validate_rerun,
    write_check_cache,
)
from agentkit.chain.tester_smoke import tester_smoke
from agentkit.chain import timings
from agentkit.routing.select import coder_family, pick_stage_route
from agentkit.shared.deps import resolve_coder_model_key
from agentkit.shared import deps
from agentkit.shared.paths import covers


def _cmd_init(argv: list[str]) -> int:
    ident = argv[1]
    init_args = [arg for arg in argv[2:] if arg != "--quality"]
    tree = init_args[0] if init_args and init_args[0] else None
    quality_enabled = "--quality" in argv[2:]
    init_pipeline(ident, tree=tree, quality_enabled=quality_enabled)
    return 0


def _stage_status(record: dict[str, Any] | None, name: str) -> str | None:
    """Return one stage's status from a pipeline record."""
    if record is None:
        return None
    for item in cast(list[Any], record.get("stages") or []):
        if isinstance(item, dict) and cast(dict[str, Any], item).get("name") == name:
            value = cast(dict[str, Any], item).get("status")
            return str(value) if value is not None else None
    return None


def _record_stage_timing(
    ident: str,
    stage_name: str,
    kwargs: dict[str, Any],
    after: dict[str, Any],
    before: dict[str, Any] | None = None,
) -> None:
    """Append one timing row for a terminal stage update.

    Args:
        ident: Task identifier.
        stage_name: Updated stage name.
        kwargs: Stage update keyword arguments including status.
        after: Pipeline record after the update.
        before: Pipeline record before the update, used to skip rerun-only rows.
    """
    status = str(kwargs.get("status") or "")
    terminal = ("pass", "fail", "skipped", "pm-fixed")
    if status not in terminal and (status != "held" or kwargs.get("ended") in (None, "MISSING")):
        return
    edge = str(kwargs.get("edge") or "")
    if stage_name == "code" and edge in ("rebase-resolved", "rebase-conflict", "rebase-blocked", "gate-rerun"):
        return
    if stage_name == "code" and edge == "acceptance-gate" and _stage_status(before, "code") in (
        "pass",
        "pm-fixed",
        "fail",
        "skipped",
    ):
        return
    stage: dict[str, Any] = {}
    for item in cast(list[Any], after.get("stages") or []):
        if isinstance(item, dict) and cast(dict[str, Any], item).get("name") == stage_name:
            stage = cast(dict[str, Any], item)
            break
    display = stage_name
    note = edge
    if status == "skipped":
        note = edge or "skipped"
    if stage_name == "code":
        raw_rounds = after.get("fix_rounds")
        fix_rounds = int(raw_rounds) if isinstance(raw_rounds, int) else 0
        fix_edge = edge.startswith("fix-") or edge in ("tester-fail", "route-failed", "fix-failed")
        if fix_edge or (fix_rounds > 0 and edge not in ("pass", "not-in-stages", "pm-commits")):
            display = "fix"
            note = (f"round {fix_rounds} " if fix_rounds else "") + (edge or "fix")
    if status == "skipped" or edge == "check-reuse":
        row = timings.make_row(display, note="reused" if edge == "check-reuse" else note, seconds=0.0)
        timings.append_timing(ident, row)
        return
    started: object = stage.get("started")
    ended: object = stage.get("ended")
    if not started:
        started = ended
    if not ended:
        ended = timings.now_iso()
    timings.append_timing(ident, timings.make_row(display, start=started, end=ended, note=note))


def _cmd_stage(argv: list[str]) -> int:
    """Update one pipeline stage and record its timing row."""
    # stage ID STAGE STATUS [--agent A] [--model M] [--account ACC] [--started now|null|V]
    #   [--ended now|null|V] [--inc-attempt] [--edge E] [--question Q] [--state S]
    #   [--fix-rounds N] [--tree T]
    ident, stage_name, status = argv[1], argv[2], argv[3]
    kwargs: dict[str, Any] = {"status": status}
    i = 4
    while i < len(argv):
        flag = argv[i]
        if flag == "--inc-attempt":
            kwargs["inc_attempt"] = True
            i += 1
        elif flag in ("--agent", "--model", "--account", "--started", "--ended", "--edge", "--question", "--state", "--fix-rounds", "--tree", "--diff-lines", "--url", "--reason"):
            val = argv[i + 1]
            key = flag[2:].replace("-", "_")
            kwargs[key] = None if val == "__NULL__" else val
            i += 2
        else:
            return 2
    before = read_pipeline(ident)
    updated = update_stage(ident, stage_name, **kwargs)
    _record_stage_timing(ident, stage_name, kwargs, updated, before)
    return 0


def _cmd_top(argv: list[str]) -> int:
    ident = argv[1]
    kwargs = {}
    i = 2
    while i < len(argv):
        flag = argv[i]
        val = argv[i + 1]
        key = flag[2:].replace("-", "_")
        kwargs[key] = None if val == "__NULL__" else val
        i += 2
    update_top(ident, **kwargs)
    return 0


def _cmd_timing_add(argv: list[str]) -> int:
    """Append an explicit timing row, optionally zero-second for skipped stages."""
    ident, stage = argv[1], argv[2]
    start: str | None = None
    end: str | None = None
    note = ""
    zero = False
    i = 3
    while i < len(argv):
        flag = argv[i]
        if flag == "--zero":
            zero = True
            i += 1
        elif flag in ("--start", "--end", "--note") and i + 1 < len(argv):
            value = argv[i + 1] or None
            if flag == "--start":
                start = value
            elif flag == "--end":
                end = value
            else:
                note = argv[i + 1]
            i += 2
        else:
            return 2
    row = timings.make_row(
        stage,
        start=None if zero else start,
        end=None if zero else end,
        note=note,
        seconds=0.0 if zero else None,
    )
    timings.append_timing(ident, row)
    return 0


def _cmd_timing_now(_argv: list[str]) -> int:
    print(timings.now_iso())
    return 0


def _cmd_timing_table(argv: list[str]) -> int:
    ident = argv[1]
    end = argv[3] if len(argv) > 3 and argv[2] == "--end" else None
    print(timings.render_report(ident, end=end), end="")
    return 0


def _cmd_pr_start(argv: list[str]) -> int:
    # pr-start ID  (records the pr stage start when agent-task pr begins)
    start_pr(argv[1])
    return 0


def _cmd_pr_result(argv: list[str]) -> int:
    # pr-result ID pass|fail TEXT  (TEXT = PR/MR url for pass, one-line reason for fail)
    record_pr(argv[1], argv[2], argv[3] if len(argv) > 3 else "")
    return 0


def _cmd_pool_wait(argv: list[str]) -> int:
    ident, stage_name = argv[1], argv[2]
    agent = argv[3] if len(argv) > 3 and argv[3] else None
    model = argv[4] if len(argv) > 4 and argv[4] else None
    account = argv[5] if len(argv) > 5 and argv[5] else None
    set_pool_wait(ident, stage_name, agent=agent, model=model, account=account)
    return 0


def _cmd_reset_from(argv: list[str]) -> int:
    ident, from_stage = argv[1], argv[2]
    also = argv[3].split(",") if len(argv) > 3 and argv[3] else []
    reset_from(ident, from_stage, also_reset=also)
    return 0


def _cmd_tree_hash(argv: list[str]) -> int:
    with open(argv[1], encoding="utf-8") as handle:
        snap = json.load(handle)
    print(tree_hash(snap))
    return 0


def _cmd_should_test(argv: list[str]) -> int:
    brief_path = argv[1]
    no_review = len(argv) > 2 and argv[2] in ("1", "--no-review")
    no_tester = "--no-tester" in argv[2:] or (len(argv) > 3 and argv[3] == "1")
    with open(brief_path, encoding="utf-8") as handle:
        text = handle.read()
    try:
        return 0 if should_run_test(text, no_review=no_review, no_tester=no_tester) else 1
    except ValueError as exc:
        print(str(exc), file=sys.stderr)
        return 2


def _cmd_stage_plan(argv: list[str]) -> int:
    brief_path = argv[1]
    rest = argv[2:]
    positional = [arg for arg in rest if arg in ("0", "1")]
    no_review = (positional[0] == "1") if positional else "--no-review" in rest
    no_tester = (positional[1] == "1") if len(positional) > 1 else "--no-tester" in rest
    as_sh = "--sh" in rest
    with open(brief_path, encoding="utf-8") as handle:
        text = handle.read()
    try:
        plan = stage_plan(text, brief_path=brief_path, no_review=no_review, no_tester=no_tester,
                          force_test="--force-test" in rest)
    except ValueError as exc:
        print(str(exc), file=sys.stderr)
        return 2
    if as_sh:
        print("BRIEF_SIZE=" + shlex.quote(plan["size"]))
        print("BRIEF_RISK=" + shlex.quote(plan["risk"]))
        print("PLAN_RUN_CODE=" + ("1" if plan["run_code"] else "0"))
        print("PLAN_RUN_TEST=" + ("1" if plan["run_test"] else "0"))
        print("PLAN_TEST_SKIP_EDGE=" + shlex.quote(plan["test_skip_edge"]))
        print("PLAN_RUN_REVIEW=" + ("1" if plan["run_review"] else "0"))
        print("PLAN_REVIEW_SKIP_EDGE=" + shlex.quote(plan["review_skip_edge"]))
        print("PLAN_QUALITY_FORCE=" + ("1" if plan["quality_forced"] else "0"))
        print("PLAN_RUN_CHECK=" + ("1" if plan["run_check"] else "0"))
        print("PLAN_CHECK_SKIP_EDGE=" + shlex.quote(plan["check_skip_edge"]))
    else:
        print(json.dumps(plan))
    return 0


def _cmd_render_prompt(argv: list[str]) -> int:
    """render-prompt STAGE ROOT OUT CTX."""
    stage, root, out_file, ctx_file = argv[1], argv[2], argv[3], argv[4]
    try:
        with open(ctx_file, encoding="utf-8") as handle:
            ctx = json.load(handle)
        ctx["report"] = report_rel(root, str(ctx.get("id") or ""))
        rendered, _tpl_path = render_prompt(stage, root, ctx)
        with open(out_file, "w", encoding="utf-8") as handle:
            handle.write(rendered)
    except (OSError, ValueError, PromptTemplateError) as exc:
        print(str(exc), file=sys.stderr)
        return 2
    return 0


def _cmd_impact(argv: list[str]) -> int:
    # impact ROOT BASE_BRANCH WORKTREE [REPOS_JSON] [PROMPT_OUT] -> markdown on stdout; prompt text in PROMPT_OUT
    if len(argv) < 4:
        return 2
    root, base_branch, worktree = argv[1], argv[2], argv[3]
    repos_path = argv[4] if len(argv) > 4 else ""
    prompt_out = argv[5] if len(argv) > 5 else ""
    try:
        repos: list[dict[str, Any]] | None = None
        if repos_path and os.path.isfile(repos_path):
            with open(repos_path, encoding="utf-8") as handle:
                loaded: Any = json.load(handle)
            if isinstance(loaded, list) and loaded:
                repos = cast(list[dict[str, Any]], loaded)
        markdown, prompt = impact.impact_for_review(root, worktree, base_branch, repos)
        if prompt_out:
            with open(prompt_out, "w", encoding="utf-8") as handle:
                handle.write(prompt + "\n")
        sys.stdout.write(markdown)
    except impact.EXPECTED_ERRORS as exc:
        lines = str(exc).strip().splitlines()
        print(lines[0].strip() if lines else exc.__class__.__name__, file=sys.stderr)
        return 2
    return 0


def _cmd_pick_route(argv: list[str]) -> int:
    role, size, risk, run_id = argv[1], argv[2], argv[3], argv[4]
    not_family = ""
    esc_tool = ""
    esc_model = ""
    esc_name = ""
    i = 5
    while i < len(argv):
        flag = argv[i]
        if flag == "--not-family" and i + 1 < len(argv):
            not_family = argv[i + 1]
            i += 2
        elif flag == "--escalate-tool" and i + 1 < len(argv):
            esc_tool = argv[i + 1]
            i += 2
        elif flag == "--escalate-model" and i + 1 < len(argv):
            esc_model = argv[i + 1]
            i += 2
        elif flag == "--escalate-name" and i + 1 < len(argv):
            esc_name = argv[i + 1]
            i += 2
        else:
            return 2
    choice = pick_stage_route(
        role=role,
        size=size,
        risk=risk,
        run_id=run_id,
        not_family=not_family,
        escalate_from_tool=esc_tool,
        escalate_from_model=esc_model,
        escalate_from_name=esc_name,
    )
    if choice is None:
        return 1
    print(json.dumps(choice))
    return 0


def _cmd_coder_family(argv: list[str]) -> int:
    tool = argv[1] if len(argv) > 1 else ""
    model = argv[2] if len(argv) > 2 else ""
    provider = argv[3] if len(argv) > 3 else ""
    print(coder_family(tool, model, provider))
    return 0


def _cmd_tester_smoke(argv: list[str]) -> int:
    brief_path, worktree, base_branch = argv[1], argv[2], argv[3]
    root = argv[4] if len(argv) > 4 else ""
    repos = None
    if len(argv) > 5 and argv[5] and os.path.isfile(argv[5]):
        try:
            with open(argv[5], encoding="utf-8") as handle:
                loaded = json.load(handle)
            if isinstance(loaded, list) and loaded:
                repos = loaded
        except (OSError, ValueError):
            repos = None
    ok_smoke, reason = tester_smoke(brief_path, worktree, base_branch, root=root, repos=repos)
    print(reason)
    return 0 if ok_smoke else 1


def _cmd_acceptance_text(argv: list[str]) -> int:
    with open(argv[1], encoding="utf-8") as handle:
        print(extract_acceptance(handle.read()))
    return 0


def _cmd_outside_owns(argv: list[str]) -> int:
    with open(argv[1], encoding="utf-8") as handle:
        print("\n".join(outside_owns_files(handle.read(), argv[2], argv[3], argv[1], argv[2])))
    return 0


def _cmd_acceptance_gate(argv: list[str]) -> int:
    """acceptance-gate BRIEF ROOT ID [WORKTREE] [REPORT_ROOT]."""
    brief_path, root, ident = argv[1], argv[2], argv[3]
    with open(brief_path, encoding="utf-8") as handle:
        brief_text = handle.read()
    outside = outside_owns_files(brief_text, argv[4], ident, brief_path, root) if len(argv) > 4 and argv[4] else []
    # The worker writes its report inside the task tree, which is not the root in every layout.
    report_root = argv[5] if len(argv) > 5 else ""
    mass = mass_edit_refusal(brief_text, outside, mass_edit_limit(root)) if outside else None
    if mass:
        print("acceptance gate: " + mass)
        return 1
    files = acceptance_report_files(brief_text, root, ident, report_root)
    read_names: list[str] = []
    best_missing: list[str] | None = None
    outside_reason = ""
    report_files = [(label, full) for label, full in files[1:] if full is not None]
    if report_files and extract_output_bullets(brief_text) and not any(os.path.exists(full) for _label, full in report_files):
        print("Report file missing: " + " or ".join(label for label, _full in report_files) + ". Files read: " + ", ".join(label for label, _full in files))
        return 1
    for label, full in files:
        read_names.append(label)
        if full is None:
            text = latest_run_text(_safe_read_text(root, ident + ".out", 262144) or "")
        else:
            text = _safe_read_repo_file(report_root or root, full, 262144) or ""
        passed, missing = check_acceptance_gate(brief_text, text)
        if passed and outside and outside_owns_report_line(text) is None:
            passed, missing = False, []
            outside_reason = "report has no `Outside Owns:` line but the diff touches paths outside Owns: " + ", ".join(outside[:10])
        if passed:
            return 0
        if best_missing is None or len(missing) < len(best_missing):
            best_missing = missing
    if outside_reason:
        print("acceptance gate: " + outside_reason + ". Add the line `Outside Owns: <files or none>` to the report. Files read: " + ", ".join(read_names))
        return 1
    print(format_acceptance_refusal(best_missing or []) + " Files read: " + ", ".join(read_names))
    return 1


def _cmd_question_state(argv: list[str]) -> int:
    root, ident = argv[1], argv[2]
    print(json.dumps(question_state(root, ident)))
    return 0


def _cmd_read_answer(argv: list[str]) -> int:
    root, ident = argv[1], argv[2]
    prev = int(argv[3]) if len(argv) > 3 else 0
    print(read_answer_text(root, ident, prev))
    return 0


def _cmd_check_cache_get(argv: list[str]) -> int:
    ident, repo, cur_hash = argv[1], argv[2], argv[3]
    cached = read_check_cache(ident, repo, cur_hash, argv[4] if len(argv) > 4 else "")
    if cached is None:
        return 1
    print(str(cached.get("checked_at") or "")[:10] or "unknown")
    return 0


def _cmd_check_cache_set(argv: list[str]) -> int:
    ident, repo, cur_hash, rc = argv[1], argv[2], argv[3], int(argv[4])
    write_check_cache(ident, repo, cur_hash, rc, argv[5] if len(argv) > 5 else "")
    return 0


def _cmd_check_cache_clear(argv: list[str]) -> int:
    with record_lock(argv[1]):
        try:
            os.unlink(check_cache_path(argv[1]))
        except FileNotFoundError:
            pass
    return 0


def _cmd_verify_record(argv: list[str]) -> int:
    # A passing Verify line equal to repo.typecheck is recorded per repo + tree; check reuses it.
    cwd, line = argv[1], argv[2]

    def cfg(key):
        r = subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.abspath(getattr(deps.config, "__file__", ""))), "config.py"), key],
                           cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        return r.stdout.strip() if r.returncode == 0 else ""

    typecheck = cfg("repo.typecheck")
    if not typecheck or line.strip() != typecheck:
        return 1
    try:
        patterns = [x for x in cfg("repo.check_ignore_paths").splitlines() if x]
        key = check_content_key(cwd, typecheck, patterns, "typecheck")
        common = subprocess.run(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"], cwd=cwd, check=True,
                                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return 1
    rec = os.path.join(common, "agent-kit-check", "tc-" + key)
    if argv[0] == "verify-reused":
        return 0 if os.path.isfile(rec) else 1
    os.makedirs(os.path.dirname(rec), exist_ok=True)
    with open(rec, "w", encoding="utf-8") as handle:
        handle.write("pass\n")
    return 0


def _cmd_known_reds(argv: list[str]) -> int:
    # known-reds <list> <log> <exit>: exit 0 only when the test step is the only failing step and every
    # failure it reports is a `FAIL <path>` on the list. Steps announce themselves as `STEP <name> ok|FAIL`.
    # Fail closed: no STEP lines, any other failing step, a killed/timed-out run, or no FAIL line -> not green.
    try:
        listed = open(argv[1], encoding="utf-8", errors="replace").read()
        code = int(argv[3]) if len(argv) > 3 else 1
    except (OSError, ValueError):
        return 1
    known = {t[2:] if t.startswith("./") else t for t in re.findall(r"[\w@./-]+\.\w+", listed.replace("`", " "))}
    text = re.sub(r"\x1b\[[0-9;]*m", "", open(argv[2], encoding="utf-8", errors="replace").read())
    steps, failing = {}, []
    for line in text.splitlines():
        m = re.match(r"\s*STEP\s+(\S+)\s+(ok|FAIL)\s*$", line)
        if m:
            steps[m.group(1)] = steps.get(m.group(1)) != "FAIL" and m.group(2) or "FAIL"
        m = re.match(r"\s*FAIL\s+(\S+)", line)
        if m and m.group(1) not in failing:
            failing.append(m.group(1))
    unknown = [f for f in failing if f not in known]
    for f in unknown:
        print("UNKNOWN-RED " + f)
    failed_steps = sorted(n for n, v in steps.items() if v == "FAIL")
    if code in (124, 137, 143) or code < 0 or code > 128:
        print("UNKNOWN-RED (check killed or timed out, exit %d)" % code)
        return 1
    if failed_steps != ["test"]:
        print("UNKNOWN-RED (failing steps: %s)" % (", ".join(failed_steps) or "none reported"))
        return 1
    if not failing:
        print("UNKNOWN-RED (test step failed with no FAIL <path> line)")
        return 1
    if unknown:
        return 1
    for f in failing:
        print("KNOWN-RED " + f)
    return 0


def _cmd_check_key(argv: list[str]) -> int:
    cwd, check_cmd = argv[1], argv[2]
    patterns = [line for line in (argv[3] if len(argv) > 3 else "").splitlines() if line]
    try:
        print(check_content_key(
            cwd, check_cmd, patterns,
            argv[4] if len(argv) > 4 else "",
            argv[5] if len(argv) > 5 else "",
        ))
    except (OSError, subprocess.CalledProcessError):
        return 1
    return 0


def _has_pm_commits(ident: str, worktree: str) -> bool:
    """True when HEAD moved forward from the HEAD recorded when the chain last finished."""
    recorded = (read_pipeline(ident) or {}).get("head")
    if not recorded:
        return False
    git = lambda *a: subprocess.run(["git", "-C", worktree, *a], capture_output=True, text=True)
    head = git("rev-parse", "HEAD").stdout.strip()
    return bool(head) and head != recorded and git("merge-base", "--is-ancestor", recorded, head).returncode == 0


def _cmd_validate_rerun(argv: list[str]) -> int:
    ident, from_stage, cur_hash, entry_path = argv[1], argv[2], argv[3], argv[4]
    with open(entry_path, encoding="utf-8") as handle:
        entry = json.load(handle)
    if len(argv) > 5:
        entry["pm_commits"] = _has_pm_commits(ident, argv[5])
    record = read_pipeline(ident)
    code = next((st for st in (record or {}).get("stages", []) if st.get("name") == "code"), None)
    ok, also_reset, err = validate_rerun(ident, from_stage, cur_hash, entry)
    if ok and entry.get("pm_commits") and code and code.get("status") == "fail" and code.get("edge") != "acceptance-gate":
        update_stage(ident, "code", status="pm-fixed", edge="pm-commits")
    if not ok:
        print("agent-chain: " + err, file=sys.stderr)
        return 2
    print(",".join(also_reset))
    return 0


def _cmd_escalate(argv: list[str]) -> int:
    tool, model, provider, fix_min, ident = argv[1], argv[2], argv[3], int(argv[4]), argv[5]
    try:
        choice = escalate_coder(tool, model, provider, fix_min, ident)
    except deps.models.RegistryError as exc:
        print(str(exc), file=sys.stderr)
        return 2
    if choice is None:
        return 1
    print(json.dumps(choice))
    return 0


def _cmd_resume_cmd(argv: list[str]) -> int:
    root, ident, prompt = argv[1], argv[2], argv[3]
    coder_argv = argv[4:]
    print(json.dumps(build_resume_cmd(coder_argv, root, ident, prompt)))
    return 0


def _cmd_coder_model_info(argv: list[str]) -> int:
    tool, model, provider = argv[1], argv[2], argv[3]
    try:
        data = deps.models.load_registry()
        key = resolve_coder_model_key(data, tool, model, provider)
        if key and ("model." + key) in data:
            print(data["model." + key]["id"])
        else:
            print(model)
    except deps.models.RegistryError:
        print(model)
    return 0


def _cmd_path_covers(argv: list[str]) -> int:
    uncovered = False
    require_all = False
    legacy = False
    paths: list[str] = []
    parsing = True
    for argument in argv[1:]:
        if parsing and argument == "--":
            parsing = False
        elif parsing and argument == "--uncovered":
            uncovered = True
        elif parsing and argument == "--all":
            require_all = True
        elif parsing and argument == "--legacy":
            legacy = True
        elif parsing and argument.startswith("-"):
            return 2
        else:
            paths.append(argument)
    patterns = [line for line in sys.stdin.read().splitlines() if line]
    results = [(path, covers(patterns, path, legacy=legacy)) for path in paths]
    if require_all:
        return 0 if all(matched for _path, matched in results) else 1
    chosen = [path for path, matched in results if matched != uncovered]
    for path in chosen:
        print(path)
    return 0


def _cmd_brief_snapshot(argv: list[str]) -> int:
    """Print whether the recorded brief differs from its launch snapshot."""
    if len(argv) < 3:
        return 2
    print(rerun.brief_snapshot_state(argv[1], argv[2]))
    return 0


def _cmd_rerun_effort(argv: list[str]) -> int:
    """Print shell assignments for the rerun review effort decision."""
    if len(argv) < 7:
        return 2
    effort, given = rerun.resolve_rerun_effort(
        (argv[1], argv[2], argv[3] == "1"), (argv[4], argv[5], argv[6] == "1")
    )
    print("EFFORT=" + shlex.quote(effort))
    print("EFFORT_GIVEN=" + ("1" if given else "0"))
    return 0


def _cmd_tester_refusal(argv: list[str]) -> int:
    """Print the tester route refusal message, exiting 1 when refused."""
    spec = argv[1] if len(argv) > 1 else ""
    run_test = len(argv) > 2 and argv[2] == "1"
    message = tester.tester_route_refusal(spec, run_test)
    if message:
        print(message)
        return 1
    return 0


def _load_snapshot(path: str) -> object:
    """Load one tree snapshot JSON object."""
    with open(path, encoding="utf-8") as handle:
        return json.load(handle)


def _cmd_tester_edits(argv: list[str]) -> int:
    """Print comma-separated new test files added by the tester."""
    if len(argv) < 3:
        return 2
    workspace = "--workspace" in argv[3:]
    try:
        before, after = _load_snapshot(argv[1]), _load_snapshot(argv[2])
    except (OSError, ValueError):
        return 2
    print(", ".join(tester.tester_added_test_files(before, after, workspace_prefixed=workspace)))
    return 0


def _cmd_diff_base(argv: list[str]) -> int:
    """Print the diff base commit and fallback note for review/quality."""
    if len(argv) < 3:
        return 2
    rebase_ref = argv[3] if len(argv) > 3 else ""
    test_harness = len(argv) > 4 and argv[4] == "1"
    allow_local = len(argv) > 5 and argv[5] == "1"
    try:
        base, note = diffbase.resolve_diff_base(argv[1], argv[2], rebase_ref, test_harness, allow_local)
    except ValueError as exc:
        print(str(exc), file=sys.stderr)
        return 2
    print(base)
    print(note)
    return 0


def _cmd_question_wait_cap(_argv: list[str]) -> int:
    """Print the configured open-question wait cap in seconds."""
    print(questions.question_wait_cap(os.environ.get("AGENT_CHAIN_OPEN_QUESTION_SECONDS")))
    return 0


_HANDLERS = {
    "init": _cmd_init,
    "stage": _cmd_stage,
    "top": _cmd_top,
    "timing-add": _cmd_timing_add,
    "timing-now": _cmd_timing_now,
    "timing-table": _cmd_timing_table,
    "pr-start": _cmd_pr_start,
    "pr-result": _cmd_pr_result,
    "pool-wait": _cmd_pool_wait,
    "reset-from": _cmd_reset_from,
    "tree-hash": _cmd_tree_hash,
    "should-test": _cmd_should_test,
    "stage-plan": _cmd_stage_plan,
    "render-prompt": _cmd_render_prompt,
    "impact": _cmd_impact,
    "pick-route": _cmd_pick_route,
    "coder-family": _cmd_coder_family,
    "tester-smoke": _cmd_tester_smoke,
    "acceptance-text": _cmd_acceptance_text,
    "outside-owns": _cmd_outside_owns,
    "acceptance-gate": _cmd_acceptance_gate,
    "question-state": _cmd_question_state,
    "read-answer": _cmd_read_answer,
    "check-cache-get": _cmd_check_cache_get,
    "check-cache-set": _cmd_check_cache_set,
    "check-cache-clear": _cmd_check_cache_clear,
    "verify-record": _cmd_verify_record,
    "verify-reused": _cmd_verify_record,
    "known-reds": _cmd_known_reds,
    "check-key": _cmd_check_key,
    "validate-rerun": _cmd_validate_rerun,
    "escalate": _cmd_escalate,
    "resume-cmd": _cmd_resume_cmd,
    "coder-model-info": _cmd_coder_model_info,
    "path-covers": _cmd_path_covers,
    "brief-snapshot": _cmd_brief_snapshot,
    "rerun-effort": _cmd_rerun_effort,
    "tester-refusal": _cmd_tester_refusal,
    "tester-edits": _cmd_tester_edits,
    "diff-base": _cmd_diff_base,
    "question-wait-cap": _cmd_question_wait_cap,
    "transition": transition_cli.cmd_transition,
}


def main(argv: list[str]) -> int:
    if not argv:
        return 2
    handler = _HANDLERS.get(argv[0])
    if handler is None:
        return 2
    return handler(argv)

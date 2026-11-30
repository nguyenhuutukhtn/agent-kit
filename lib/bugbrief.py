#!/usr/bin/env python3
"""Fetch a Meegle bug work item in memory and render a masked bug brief stub."""

from __future__ import annotations

import json
import os
import posixpath
import re
import shutil
import subprocess
import sys
from urllib.parse import urlparse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from redact import redact  # noqa: E402


USAGE = (
    "usage: bugbrief.py --id ID --url URL --root ROOT --brief PATH [--dry-run]"
)

# Match secret label tokens while avoiding false positives like "keyword".
SECRET_KEY_WORD_RE = re.compile(
    r"(?<![A-Za-z])(?:password|passwd|pass|pwd|token|secret|key)(?![A-Za-z])",
    re.I,
)
SECRET_KEY_CAMEL_RE = re.compile(
    r"(?<=[a-z])(?:Password|Passwd|Pwd|Token|Secret|Key)(?![a-z])"
)
TABLE_SEP_RE = re.compile(r"^\s*\|?(?:\s*:?-{2,}:?\s*\|)+\s*:?-{2,}:?\s*\|?\s*$")
KV_LINE_RE = re.compile(
    r"^(?P<indent>[ \t]*)"
    r"(?P<bullet>(?:[-*+•]|\d+[.)])[ \t]+)?"
    r"(?P<label>[^:=\n]{1,80}?)"
    r"(?P<sep>\s*[:=]\s*)"
    r"(?P<bold_close>\*\*\s*)?"
    r"(?P<value>.+?)\s*$"
)
INLINE_IMAGE_RE = re.compile(r"!\[([^\]]*)\]\(([^)\s]+)\)")
GOAPI_URL_RE = re.compile(r"https?://[^\s)>\"']*goapi[^\s)>\"']*", re.I)
LEADING_PREFIX_RE = re.compile(r"^\s*\[([^\]]+)\]")
STEPS_HEADER_RE = re.compile(
    r"^(?:#{1,6}\s+|\*\*\s*)?steps\s+to\s+reproduce\s*:?\s*(?:\*\*\s*:?)?\s*$",
    re.I,
)
SECTION_HEADER_RE = re.compile(
    r"^(?:#{1,6}\s+\S|\*\*[^*\n]+\*\*\s*:?\s*$)"
)
IMAGE_EXT_BY_MIME = {
    "image/png": "png",
    "image/jpeg": "jpg",
    "image/jpg": "jpg",
    "image/gif": "gif",
    "image/webp": "webp",
    "image/svg+xml": "svg",
    "image/bmp": "bmp",
}
KNOWN_IMAGE_EXTS = {"png", "jpg", "jpeg", "gif", "webp", "svg", "bmp"}


class BugBriefError(Exception):
    def __init__(self, message: str, exit_code: int = 1) -> None:
        super().__init__(message)
        self.exit_code = exit_code


def is_secret_label(label: str) -> bool:
    cleaned = re.sub(r"[*`~]+", "", label).strip().strip("_")
    if not cleaned or "://" in cleaned:
        return False
    return bool(SECRET_KEY_WORD_RE.search(cleaned) or SECRET_KEY_CAMEL_RE.search(cleaned))


def parse_pipe_row(line: str) -> tuple[str, bool, list[str], bool] | None:
    stripped = line.strip()
    if "|" not in stripped:
        return None
    has_leading = stripped.startswith("|")
    has_trailing = stripped.endswith("|")
    inner = stripped[1 if has_leading else 0 : len(stripped) - (1 if has_trailing else 0)]
    cells = inner.split("|")
    if len(cells) < 2:
        return None
    lead_ws = line[: len(line) - len(line.lstrip())]
    return lead_ws, has_leading, cells, has_trailing


def masked_cell(col_i: int, total_cols: int, has_leading: bool, has_trailing: bool) -> str:
    left = "" if col_i == 0 and not has_leading else " "
    right = "" if col_i == total_cols - 1 and not has_trailing else " "
    return f"{left}***{right}"


def mask_table_lines(lines: list[str]) -> list[str]:
    result: list[str] = []
    idx = 0
    total = len(lines)
    while idx < total:
        if parse_pipe_row(lines[idx]) is None:
            result.append(lines[idx])
            idx += 1
            continue
        # Collect contiguous Markdown table block (with or without outer pipes).
        block_start = idx
        while idx < total and parse_pipe_row(lines[idx]) is not None:
            idx += 1
        block = lines[block_start:idx]
        secret_cols: set[int] = set()
        for row_i, row in enumerate(block):
            if TABLE_SEP_RE.match(row):
                result.append(row)
                continue
            parsed = parse_pipe_row(row)
            assert parsed is not None
            lead_ws, has_leading, cells, has_trailing = parsed
            if (
                row_i == 0
                and len(block) >= 2
                and TABLE_SEP_RE.match(block[1])
            ):
                for col_i, cell in enumerate(cells):
                    if is_secret_label(cell):
                        secret_cols.add(col_i)
                result.append(row)
                continue
            new_cells = list(cells)
            total_cols = len(new_cells)
            # Column-based secret header match.
            for col_i in secret_cols:
                if col_i < total_cols and new_cells[col_i].strip():
                    new_cells[col_i] = masked_cell(col_i, total_cols, has_leading, has_trailing)
            # Key-value row match: mask cells after any secret key cell.
            for col_i, cell in enumerate(cells[:-1]):
                if is_secret_label(cell):
                    for target_i in range(col_i + 1, total_cols):
                        if new_cells[target_i].strip():
                            new_cells[target_i] = masked_cell(target_i, total_cols, has_leading, has_trailing)
                    break
            prefix = "|" if has_leading else ""
            suffix = "|" if has_trailing else ""
            result.append(lead_ws + prefix + "|".join(new_cells) + suffix)
    return result


def mask_kv_line(line: str) -> str:
    stripped = line.strip()
    if not stripped or (stripped.startswith("|") and stripped.endswith("|")):
        return line
    match = KV_LINE_RE.match(line)
    if not match:
        return line
    label = match.group("label")
    if not is_secret_label(label):
        return line
    indent = match.group("indent") or ""
    bullet = match.group("bullet") or ""
    sep = match.group("sep")
    bold_close = match.group("bold_close") or ""
    if bold_close:
        return f"{indent}{bullet}{label}{sep}{bold_close.rstrip()} ***"
    return f"{indent}{bullet}{label}{sep}***"


def mask_text(text: str) -> str:
    """Apply table/line secret masking, strip goapi URLs, then run redact(limit=None)."""
    if not text:
        return ""
    lines = text.splitlines()
    lines = mask_table_lines(lines)
    lines = [mask_kv_line(line) for line in lines]
    masked = "\n".join(lines)
    if text.endswith("\n"):
        masked += "\n"
    masked = GOAPI_URL_RE.sub("(redacted-file-url)", masked)
    return redact(masked, limit=None)


def mask_error_line(raw: str) -> str:
    for line in raw.splitlines():
        stripped = line.strip()
        if stripped:
            return mask_text(stripped)
    return ""


def run_meegle(args: list[str], cwd: str) -> subprocess.CompletedProcess:
    if not shutil.which("meegle"):
        raise BugBriefError("agent-task: meegle CLI not found on PATH", exit_code=1)
    try:
        proc = subprocess.run(
            ["meegle", *args],
            cwd=cwd,
            capture_output=True,
            text=True,
            errors="replace",
        )
    except FileNotFoundError as exc:
        raise BugBriefError("agent-task: meegle CLI not found on PATH", exit_code=1) from exc
    except OSError as exc:
        raise BugBriefError(f"agent-task: failed to run meegle: {mask_error_line(str(exc))}", exit_code=1) from exc
    if proc.returncode != 0:
        err = mask_error_line(proc.stderr) or mask_error_line(proc.stdout) or f"exit {proc.returncode}"
        raise BugBriefError(f"agent-task: meegle error: {err}", exit_code=1)
    return proc


def run_meegle_json(args: list[str], cwd: str) -> dict:
    proc = run_meegle(args, cwd=cwd)
    try:
        data = json.loads(proc.stdout)
    except ValueError as exc:
        raise BugBriefError(f"agent-task: invalid JSON from meegle {args[0]}", exit_code=1) from exc
    if not isinstance(data, dict):
        raise BugBriefError(f"agent-task: unexpected JSON shape from meegle {args[0]}", exit_code=1)
    return data


def parse_title_prefixes(raw_title: str) -> tuple[str, str, str]:
    """Return (clean_title, env, screen) from leading [Env][Screen] prefixes."""
    prefixes: list[str] = []
    rest = raw_title.strip()
    while True:
        match = LEADING_PREFIX_RE.match(rest)
        if not match:
            break
        prefixes.append(match.group(1).strip())
        rest = rest[match.end():]
    clean = rest.strip() or raw_title.strip()
    env = prefixes[0] if len(prefixes) >= 1 else ""
    screen = prefixes[1] if len(prefixes) >= 2 else ""
    return clean, env, screen


def sanitise_filename(name: str, fallback: str = "attachment") -> str:
    masked = mask_text(name)
    base = posixpath.basename(masked.replace("\\", "/")).strip()
    safe = re.sub(r"[^A-Za-z0-9._-]+", "_", base)
    safe = re.sub(r"_+", "_", safe).strip("._-")
    if not safe:
        safe = fallback
    return safe


def unique_filename(name: str, used: set[str]) -> str:
    if name not in used:
        used.add(name)
        return name
    stem, ext = posixpath.splitext(name)
    counter = 2
    while True:
        candidate = f"{stem}-{counter}{ext}"
        if candidate not in used:
            used.add(candidate)
            return candidate
        counter += 1


def guess_image_ext(url: str) -> str:
    path = urlparse(url).path
    _, ext = posixpath.splitext(path)
    ext_clean = ext.lstrip(".").lower()
    if ext_clean in KNOWN_IMAGE_EXTS:
        return ext_clean
    return "png"


def extract_field_attachments(fields: list) -> list[dict[str, str]]:
    items: list[dict[str, str]] = []
    for field in fields:
        if not isinstance(field, dict):
            continue
        value = field.get("value")
        candidates = []
        if isinstance(value, list):
            candidates = [entry for entry in value if isinstance(entry, dict)]
        elif isinstance(value, dict):
            candidates = [value]
        for entry in candidates:
            url = entry.get("url")
            if not isinstance(url, str) or not url.strip():
                continue
            if not any(k in entry for k in ("name", "fileToken", "uid", "type", "size")):
                continue
            name = entry.get("name")
            items.append({
                "name": name if isinstance(name, str) and name.strip() else "attachment",
                "url": url.strip(),
            })
    return items


def extract_reporter(attr: dict) -> str:
    names: list[str] = []
    role_members = attr.get("role_members")
    if isinstance(role_members, list):
        for role in role_members:
            if not isinstance(role, dict):
                continue
            key = str(role.get("key") or "").lower()
            rname = str(role.get("name") or "").lower()
            if key == "reporter" or rname == "reporter":
                members = role.get("members")
                if isinstance(members, list):
                    for member in members:
                        if isinstance(member, dict):
                            mname = member.get("name")
                            if isinstance(mname, str) and mname.strip() and mname.strip() not in names:
                                names.append(mname.strip())
    if not names:
        created_by = attr.get("create_by")
        if isinstance(created_by, dict):
            cname = created_by.get("name")
            if isinstance(cname, str) and cname.strip():
                names.append(cname.strip())
    # Never emit email addresses.
    filtered = [n for n in names if "@" not in n]
    return ", ".join(filtered) if filtered else "-"


def extract_status(attr: dict) -> str:
    status = attr.get("work_item_status")
    if isinstance(status, dict):
        return str(status.get("name") or status.get("key") or "-").strip() or "-"
    if isinstance(status, str) and status.strip():
        return status.strip()
    return "-"


def extract_field_by_key(fields: list, key: str):
    for field in fields:
        if isinstance(field, dict) and field.get("key") == key:
            return field.get("value")
    return None


def extract_priority(fields: list) -> str:
    value = extract_field_by_key(fields, "priority")
    if isinstance(value, dict):
        label = value.get("label") or value.get("value")
        return str(label).strip() if label else "-"
    if isinstance(value, str) and value.strip():
        return value.strip()
    return "-"


def extract_retest_steps(description: str) -> str:
    lines = description.splitlines()
    for idx, line in enumerate(lines):
        if STEPS_HEADER_RE.match(line.strip()):
            collected: list[str] = []
            for follow in lines[idx + 1:]:
                if SECTION_HEADER_RE.match(follow.strip()):
                    break
                collected.append(follow)
            text = "\n".join(collected).strip()
            if text:
                return text
    return "TODO"


def download_attachment(
    url: str,
    project_key: str,
    work_item_id: str,
    rel_path: str,
    root: str,
    allow_mime_ext: bool = False,
) -> tuple[bool, str, str]:
    """Download one attachment to root/rel_path.

    Returns (ok, final_rel_path, masked_warning_or_empty).
    """
    abs_path = os.path.join(root, rel_path)
    os.makedirs(os.path.dirname(abs_path), exist_ok=True)
    proc = subprocess.run(
        [
            "meegle",
            "attachment",
            "+download",
            url,
            "--project-key",
            project_key,
            "--work-item-id",
            work_item_id,
            "--output",
            rel_path,
        ],
        cwd=root,
        capture_output=True,
        text=True,
        errors="replace",
    )
    if proc.returncode != 0:
        if os.path.exists(abs_path):
            try:
                os.unlink(abs_path)
            except OSError:
                pass
        err = mask_error_line(proc.stderr) or mask_error_line(proc.stdout) or f"exit {proc.returncode}"
        return False, rel_path, err

    try:
        meta = json.loads(proc.stdout)
    except ValueError:
        meta = None

    final_rel = rel_path
    final_abs = abs_path
    if isinstance(meta, dict):
        reported_path = meta.get("path")
        if isinstance(reported_path, str) and reported_path.strip():
            reported_abs = (
                reported_path.strip()
                if os.path.isabs(reported_path.strip())
                else os.path.join(root, reported_path.strip())
            )
            if os.path.isfile(reported_abs):
                root_real = os.path.realpath(root)
                reported_real = os.path.realpath(reported_abs)
                try:
                    if os.path.commonpath([root_real, reported_real]) == root_real:
                        final_abs = reported_abs
                        final_rel = os.path.relpath(reported_real, root_real).replace(os.sep, "/")
                except ValueError:
                    pass

    if allow_mime_ext and os.path.isfile(final_abs) and isinstance(meta, dict):
        mime = str(meta.get("mime_type") or "").lower().strip()
        ext = IMAGE_EXT_BY_MIME.get(mime)
        if ext:
            stem, cur_ext = posixpath.splitext(final_rel)
            if cur_ext.lstrip(".").lower() != ext:
                candidate_rel = f"{stem}.{ext}"
                candidate_abs = os.path.join(root, candidate_rel)
                if not os.path.exists(candidate_abs):
                    os.replace(final_abs, candidate_abs)
                    final_rel = candidate_rel
                    final_abs = candidate_abs

    if not os.path.isfile(os.path.join(root, final_rel)):
        return False, rel_path, "downloaded file missing"
    return True, final_rel, ""


def resolve_work_item(original_url: str, root: str) -> tuple[str, str]:
    """Decode a Meegle workitem_detail URL and resolve (project_key, work_item_id)."""
    decoded = run_meegle_json(["url", "decode", "--url", original_url], cwd=root)
    url_kind = decoded.get("url_kind")
    if url_kind != "workitem_detail":
        raise BugBriefError(
            f"agent-task: expected Meegle workitem_detail URL, got {url_kind or 'unknown'}",
            exit_code=2,
        )
    simple_name = decoded.get("simple_name")
    work_item_id = decoded.get("work_item_id")
    if not isinstance(simple_name, str) or not simple_name.strip():
        raise BugBriefError("agent-task: decoded Meegle URL missing simple_name", exit_code=2)
    if not isinstance(work_item_id, str) or not work_item_id.strip():
        raise BugBriefError("agent-task: decoded Meegle URL missing work_item_id", exit_code=2)
    simple_name = simple_name.strip()
    work_item_id = work_item_id.strip()

    proj_data = run_meegle_json(
        ["project", "search", "--project-key", simple_name, "--format", "json"],
        cwd=root,
    )
    projects = proj_data.get("projects")
    if not isinstance(projects, list) or len(projects) == 0:
        raise BugBriefError(
            f"agent-task: no Meegle project found for {mask_text(simple_name)}",
            exit_code=1,
        )
    if len(projects) != 1:
        names = [
            mask_text(str(p.get("name") or p.get("simple_name") or p.get("project_key") or "?"))
            for p in projects
            if isinstance(p, dict)
        ]
        raise BugBriefError(
            f"agent-task: expected 1 Meegle project for {mask_text(simple_name)}, found {len(projects)}: {', '.join(names)}",
            exit_code=1,
        )
    first_project = projects[0]
    project_key = first_project.get("project_key") if isinstance(first_project, dict) else None
    if not isinstance(project_key, str) or not project_key.strip():
        raise BugBriefError("agent-task: matched Meegle project missing project_key", exit_code=1)
    return project_key.strip(), work_item_id


def build_stub(
    task_id: str,
    original_url: str,
    root: str,
    dry_run: bool,
) -> tuple[str, list[str]]:
    """Fetch bug data, download attachments (unless dry_run), and return (stub_markdown, warnings)."""
    project_key, work_item_id = resolve_work_item(original_url, root)

    params_json = json.dumps({"fields": ["_all"], "page_size": 200}, separators=(",", ":"))
    item = run_meegle_json(
        [
            "workitem",
            "get",
            "--project-key",
            project_key,
            "--work-item-id",
            work_item_id,
            "--params",
            params_json,
            "--format",
            "json",
        ],
        cwd=root,
    )

    attr = item.get("work_item_attribute")
    if not isinstance(attr, dict):
        attr = {}
    fields = item.get("work_item_fields")
    if not isinstance(fields, list):
        fields = []

    raw_title = str(attr.get("work_item_name") or f"Bug {work_item_id}")
    clean_title_raw, env_raw, screen_raw = parse_title_prefixes(raw_title)
    clean_title = mask_text(clean_title_raw)
    env = mask_text(env_raw) if env_raw else "-"
    screen = mask_text(screen_raw) if screen_raw else "-"
    priority = mask_text(extract_priority(fields))
    status = mask_text(extract_status(attr))
    reporter = mask_text(extract_reporter(attr))

    raw_desc = extract_field_by_key(fields, "description")
    desc_text = raw_desc if isinstance(raw_desc, str) else ""

    scratch_rel_dir = posixpath.join("build", "scratch", task_id)
    used_names: set[str] = set()
    attachment_entries: list[str] = []
    warnings: list[str] = []

    # 1. File / multi-file field attachments.
    for att in extract_field_attachments(fields):
        safe_name = unique_filename(sanitise_filename(att["name"]), used_names)
        rel_path = posixpath.join(scratch_rel_dir, safe_name)
        if dry_run:
            attachment_entries.append(f"- {rel_path}")
            continue
        ok_dl, final_rel, err = download_attachment(
            att["url"], project_key, work_item_id, rel_path, root=root, allow_mime_ext=False
        )
        if ok_dl:
            attachment_entries.append(f"- {final_rel}")
        else:
            warnings.append(f"warning: attachment download failed ({safe_name}): {err}")
            attachment_entries.append(f"- {safe_name} (download failed)")

    # 2. Inline images in description.
    url_to_result: dict[str, tuple[bool, str]] = {}
    image_counter = 0

    def replace_inline_image(match: re.Match) -> str:
        nonlocal image_counter
        alt_text = match.group(1)
        img_url = match.group(2)
        if img_url in url_to_result:
            ok_dl, target = url_to_result[img_url]
            return f"![{alt_text}]({target})" if ok_dl else f"![{alt_text}](download failed)"
        image_counter += 1
        url_has_ext = posixpath.splitext(urlparse(img_url).path)[1].lstrip(".").lower() in KNOWN_IMAGE_EXTS
        ext = guess_image_ext(img_url)
        safe_name = unique_filename(f"image-{image_counter}.{ext}", used_names)
        rel_path = posixpath.join(scratch_rel_dir, safe_name)
        if dry_run:
            url_to_result[img_url] = (True, rel_path)
            attachment_entries.append(f"- {rel_path}")
            return f"![{alt_text}]({rel_path})"
        ok_dl, final_rel, err = download_attachment(
            img_url,
            project_key,
            work_item_id,
            rel_path,
            root=root,
            allow_mime_ext=not url_has_ext,
        )
        if ok_dl:
            used_names.add(posixpath.basename(final_rel))
            url_to_result[img_url] = (True, final_rel)
            attachment_entries.append(f"- {final_rel}")
            return f"![{alt_text}]({final_rel})"
        warnings.append(f"warning: attachment download failed ({safe_name}): {err}")
        url_to_result[img_url] = (False, safe_name)
        attachment_entries.append(f"- {safe_name} (download failed)")
        return f"![{alt_text}](download failed)"

    desc_with_local_images = INLINE_IMAGE_RE.sub(replace_inline_image, desc_text)
    masked_desc = mask_text(desc_with_local_images).strip()
    repro_body = masked_desc if masked_desc else "TODO"
    retest_body = extract_retest_steps(masked_desc) if masked_desc else "TODO"
    attachments_body = "\n".join(attachment_entries) if attachment_entries else "- (none)"
    safe_original_url = mask_text(original_url.strip())

    stub = (
        f"# {task_id} — {clean_title}\n"
        f"Suggested agent: <tool/model (effort)> · Session: new · Size: S · Lane: quick · Device check: user · Bug: {safe_original_url}\n"
        f"Wave: none · Owns: TODO · Depends on: none · Checkpoint after: no\n"
        f"<!-- workspace mode only: Repo: <path>[, <path>…] · Base: <branch> · Hotfix: no · Version: <row> — remove the comment markers to use -->\n"
        f"\n"
        f"## Bug\n"
        f"\n"
        f"- Title: {clean_title}\n"
        f"- Priority: {priority}\n"
        f"- Status: {status}\n"
        f"- Env: {env}\n"
        f"- Screen: {screen}\n"
        f"- Reporter: {reporter}\n"
        f"\n"
        f"## Repro\n"
        f"\n"
        f"{repro_body}\n"
        f"\n"
        f"## Attachments\n"
        f"\n"
        f"{attachments_body}\n"
        f"\n"
        f"## Cause\n"
        f"\n"
        f"TODO\n"
        f"\n"
        f"## Fix\n"
        f"\n"
        f"TODO\n"
        f"\n"
        f"## Verify\n"
        f"\n"
        f"```sh\n"
        f"TODO\n"
        f"```\n"
        f"\n"
        f"## Retest\n"
        f"\n"
        f"{retest_body}\n"
        f"\n"
        f"## Out of scope\n"
        f"\n"
    )
    return stub, warnings


def parse_args(argv: list[str]) -> dict:
    opts = {"id": "", "url": "", "root": "", "brief": "", "dry_run": False}
    idx = 0
    while idx < len(argv):
        item = argv[idx]
        if item == "--dry-run":
            opts["dry_run"] = True
            idx += 1
            continue
        if item in ("--id", "--url", "--root", "--brief"):
            if idx + 1 >= len(argv):
                raise BugBriefError(USAGE, exit_code=2)
            opts[item[2:]] = argv[idx + 1]
            idx += 2
            continue
        raise BugBriefError(USAGE, exit_code=2)
    if not opts["id"] or not opts["url"] or not opts["root"] or not opts["brief"]:
        raise BugBriefError(USAGE, exit_code=2)
    return opts


def main(argv: list[str] | None = None) -> int:
    try:
        opts = parse_args(sys.argv[1:] if argv is None else argv)
        brief_path = opts["brief"]
        if os.path.exists(brief_path) or os.path.islink(brief_path):
            raise BugBriefError(f"refusing: brief already exists: {brief_path}", exit_code=1)
        stub, warnings = build_stub(
            task_id=opts["id"],
            original_url=opts["url"],
            root=opts["root"],
            dry_run=opts["dry_run"],
        )
        for warning in warnings:
            print(warning, file=sys.stderr)
        if opts["dry_run"]:
            sys.stdout.write(stub)
            return 0
        parent = os.path.dirname(os.path.abspath(brief_path))
        os.makedirs(parent, exist_ok=True)
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
        try:
            fd = os.open(brief_path, flags, 0o644)
        except FileExistsError as exc:
            raise BugBriefError(f"refusing: brief already exists: {brief_path}", exit_code=1) from exc
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(stub)
        print(brief_path)
        print(f"next: complete Owns/Cause/Fix/Verify, then agent-task start {opts['id']}")
        return 0
    except BugBriefError as exc:
        print(str(exc), file=sys.stderr)
        return exc.exit_code


if __name__ == "__main__":
    raise SystemExit(main())

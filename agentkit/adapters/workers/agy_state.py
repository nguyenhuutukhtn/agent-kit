"""Antigravity stream-json log parser: verdict markers, redaction, usage and resume conversation id."""

from __future__ import annotations

import importlib.util
import json
import os
import re
import sys
from collections.abc import Callable
from dataclasses import dataclass, field
from typing import Any, cast


def _single_line(value: str) -> str:
    return " ".join(value.splitlines())


def _int_of(value: object) -> int:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return 0
    return int(value)


def _obj(value: object) -> dict[str, Any]:
    return cast("dict[str, Any]", value) if isinstance(value, dict) else {}


def load_redact(redact_dir: str) -> tuple[bool, Callable[[str], str]]:
    def fallback(_value: str) -> str:
        return "denied command (redaction unavailable)"

    try:
        sys.dont_write_bytecode = True
        spec = importlib.util.spec_from_file_location("agent_kit_redact", os.path.join(redact_dir, "redact.py"))
        if spec is None or spec.loader is None:
            return False, fallback
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        function = getattr(module, "redact", None)
        if not callable(function):
            return False, fallback
        return True, cast("Callable[[str], str]", function)
    except (OSError, ImportError, AttributeError, TypeError, ValueError, SyntaxError):
        return False, fallback


@dataclass
class ParseInput:
    raw: bytes
    model: str
    run_id: str
    redact_dir: str
    question: str
    totals: list[int]


@dataclass
class Markers:
    blocked: str | None = None
    detail: str | None = None
    asked: str | None = None
    cid: str | None = None
    interrupted: str | None = None


@dataclass
class LoopState:
    current_prompt: str
    current_conversation: str = ""
    current_min: int = 20
    is_resume: bool = False
    resumes_used: int = 0
    tried_accounts: str = ""
    prev_detail: str = ""
    run_status: int = 1
    status: int = 1
    has_result: bool = False
    totals: list[int] = field(default_factory=lambda: [0, 0, 0, 0, 0])


@dataclass
class ParseResult:
    found_result: bool = False
    out: str = ""
    totals: list[int] = field(default_factory=lambda: [0, 0, 0, 0, 0])
    blocked: str | None = None
    detail: str | None = None
    asked: str | None = None
    cid: str | None = None
    interrupted: str | None = None


class _Scanner:
    def __init__(
        self, model: str, run_id: str, redactor_available: bool, redact: Callable[[str], str], question: str
    ) -> None:
        self.model = model
        self.run_id = run_id
        self.redactor_available = redactor_available
        self.redact = redact
        self.unanswered = ""
        self.ask_prefix = f"agent-ask {run_id} "
        self.requests = self.prompt = self.cached = self.output = self.reasoning = 0
        self.found_result = False
        self.response_text = ""
        self.denied = False
        self.denied_result = False
        self.denied_actions: list[dict[str, Any]] = []
        self.commands: list[str] = []
        self.conv_id = ""
        self.last_command = ""
        self.last_command_has_error = False
        self.last_tool_index: object = None
        self.last_tool_params: dict[str, dict[str, Any]] = {}
        self.interrupted_error: str | None = None
        self.generic_error: str | None = None
        self.ask_question = question
        self._init_ask(question)

    def _init_ask(self, question: str) -> None:
        self.ask_question = question
        if question:
            self.unanswered = self.redact(_single_line(question))

    def feed(self, raw: bytes) -> None:
        if b"jetski: no output produced" in raw:
            self.denied = True
            if self.last_command and not self.last_command_has_error and len(self.commands) < 3:
                self.commands.append(self.redact(self.last_command))
            self.last_command = ""
        if not raw.startswith(b"{"):
            return
        try:
            event = json.loads(raw.decode("utf-8", "replace"))
        except ValueError:
            return
        if not isinstance(event, dict):
            return
        self._event(cast("dict[str, Any]", event))

    def _event(self, event: dict[str, Any]) -> None:
        step = event.get("step_update")
        if not isinstance(step, dict):
            step = event.get("step") if isinstance(event.get("step"), dict) else event
        step_map = cast("dict[str, Any]", step)
        info = step_map.get("tool_info")
        info_map = _obj(info)
        if step_map.get("step_type") == "tool":
            self._tool_step(step_map, info_map)
        if step_map.get("tool_name") == "run_command" and isinstance(info, dict):
            self._run_command(step_map, info_map)
        if step_map.get("state") == "ERROR" and isinstance(info, dict):
            self._tool_error(step_map, info_map)
        self._usage(step_map)
        if event.get("event") == "result":
            self._result(event)

    def _tool_step(self, step: dict[str, Any], info: dict[str, Any]) -> None:
        tool_index = step.get("step_index")
        tool_name = step.get("tool_name")
        if isinstance(tool_name, str):
            params = _obj(info.get("parameters"))
            if params:
                self.last_tool_params[tool_name] = params
        if tool_index != self.last_tool_index or tool_name != "run_command":
            self.last_command = ""
            self.last_command_has_error = False
        self.last_tool_index = tool_index

    def _run_command(self, step: dict[str, Any], info: dict[str, Any]) -> None:
        params = _obj(info.get("parameters"))
        command = params.get("CommandLine")
        if not isinstance(command, str):
            return
        self.last_command = _single_line(command)
        self.last_command_has_error = False
        if step.get("state") != "DONE" or not command.startswith(self.ask_prefix):
            return
        rest = command[len(self.ask_prefix) :]
        ask_output = info.get("output")
        if rest.startswith("--inbox") or not isinstance(ask_output, str) or "NO ANSWER within" not in ask_output:
            return
        question = " ".join(rest.splitlines())
        if len(question) >= 2 and question.startswith('"') and question.endswith('"'):
            question = question[1:-1]
        if question:
            self.unanswered = self.redact(question)

    def _tool_error(self, step: dict[str, Any], info: dict[str, Any]) -> None:
        error = _obj(info.get("error"))
        message = error.get("message")
        if not isinstance(message, str):
            return
        match = re.search(r'unsandboxed "(.*?)": user denied', message, re.DOTALL)
        if not match and step.get("tool_name") == "run_command":
            match = re.search(r"denied permission to run command:\s*\n([^\n]+)", message)
        if match and len(self.commands) < 3:
            self.commands.append(self.redact(_single_line(match.group(1))))
            self.last_command_has_error = True

    def _usage(self, step: dict[str, Any]) -> None:
        usage = step.get("usage")
        if step.get("state") != "DONE" or not isinstance(usage, dict):
            return
        usage_map = cast("dict[str, Any]", usage)
        self.requests += 1
        self.prompt += _int_of(usage_map.get("input_tokens"))
        self.cached += _int_of(usage_map.get("cache_read_tokens"))
        self.output += _int_of(usage_map.get("output_tokens"))
        self.reasoning += _int_of(usage_map.get("thinking_tokens"))

    def _note_error(self, obj: dict[str, Any]) -> None:
        if obj.get("status") != "ERROR" or not isinstance(obj.get("error"), str):
            return
        error_text = cast("str", obj.get("error"))
        redacted = self.redact(_single_line(error_text)) if self.redactor_available else _single_line(error_text)
        if "stream was interrupted" in error_text.lower():
            self.interrupted_error = redacted
        else:
            self.generic_error = redacted

    def _result(self, event: dict[str, Any]) -> None:
        self.interrupted_error = None
        self.generic_error = None
        cid: object = None
        res = event.get("result")
        if isinstance(res, dict):
            res_map = cast("dict[str, Any]", res)
            self.found_result = True
            cid = res_map.get("conversation_id")
            if not isinstance(cid, str):
                cid = event.get("conversation_id")
            actions = res_map.get("denied_actions")
            if isinstance(actions, list):
                action_list = cast("list[object]", actions)
                if all(isinstance(action, dict) for action in action_list):
                    typed = cast("list[dict[str, Any]]", action_list)
                    self.denied_actions.extend(typed)
                    self.denied_result = self.denied_result or bool(action_list)
            response = res_map.get("response")
            self.response_text = response if isinstance(response, str) else ""
            self._note_error(res_map)
        elif "response" in event:
            self.found_result = True
            cid = event.get("conversation_id")
            response_text = event.get("response")
            self.response_text = response_text if isinstance(response_text, str) else ""
            self._note_error(event)
        self.conv_id = cid if isinstance(cid, str) and _uuid_match(cid) else ""

    def _denied_detail(self) -> str:
        parts: list[str] = []
        for entry in self.denied_actions:
            if len(parts) >= 3:
                break
            action = entry.get("action")
            if not isinstance(action, str) or not action:
                continue
            if action == "command":
                text = "denied action (command unknown)"
            else:
                text = "denied " + action
                params = self.last_tool_params.get(action)
                path = params.get("Path") if isinstance(params, dict) else None
                if self.redactor_available and isinstance(path, str) and path:
                    text += ": " + self.redact(_single_line(path))
            parts.append(text if len(text) <= 200 else text[:200] + "…")
        return ", ".join(parts) if parts else "denied action (command unknown)"

    def finish(self, totals: list[int]) -> ParseResult:
        result = ParseResult()
        if self.ask_question:
            self.unanswered = self.redact(_single_line(self.ask_question))
        blocked = self.denied or self.denied_result
        verdict_line, detail = self._verdict(blocked)
        stated_asked = "asked, no answer: " + self.unanswered if self.unanswered else ""
        if stated_asked:
            result.asked = stated_asked
        if verdict_line:
            result.blocked = verdict_line
        if detail is not None:
            result.detail = detail
        if self.conv_id:
            result.cid = self.conv_id
        if self.interrupted_error is not None:
            result.interrupted = self.interrupted_error
        new_totals = [
            a + b
            for a, b in zip(
                totals, (self.requests, self.prompt, self.cached, self.output, self.reasoning), strict=False
            )
        ]
        result.totals = new_totals
        result.found_result = self.found_result
        result.out = self._out_text(verdict_line, new_totals)
        return result

    def _verdict(self, blocked: bool) -> tuple[str, str | None]:
        verdict_line = ""
        detail: str | None = None
        if blocked and self.commands:
            detail = ", ".join(self.commands)
            verdict_line = "blocked: " + detail
            if self.unanswered:
                verdict_line += " (asked, no answer: " + self.unanswered + ")"
        elif self.unanswered:
            verdict_line = "asked, no answer: " + self.unanswered
        elif blocked:
            detail = self._denied_detail()
            verdict_line = "blocked: " + detail
        return verdict_line, detail

    def _out_text(self, verdict_line: str, totals: list[int]) -> str:
        requested, prompt, cached, output, reasoning = totals
        if not self.found_result:
            text = "agy: no result event\n"
            if verdict_line:
                text += verdict_line + "\n"
            return text
        text = ""
        if self.response_text:
            text = self.response_text
            if not text.endswith("\n"):
                text += "\n"
        if verdict_line:
            text += verdict_line + "\n"
        if self.interrupted_error is not None:
            text += f"agy: stream interrupted: {self.interrupted_error}\n"
        elif self.generic_error is not None:
            text += f"agy error: {self.generic_error}\n"
        text += (
            f"usage: model={self.model} provider=google requests={requested} prompt={prompt} cached={cached} "
            f"output={output} reasoning={reasoning}\n"
        )
        return text


def _uuid_match(value: str) -> bool:
    return re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", value) is not None


def parse_log(data: ParseInput) -> ParseResult:
    available, redact = load_redact(data.redact_dir)
    scanner = _Scanner(data.model, data.run_id, available, redact, data.question)
    lines = data.raw.splitlines()
    start = 0
    for index in range(len(lines) - 1, -1, -1):
        if lines[index].lstrip().startswith(b"--- agent-run resume "):
            start = index + 1
            break
    for line in lines[start:]:
        scanner.feed(line.strip())
    return scanner.finish(data.totals)


def last_conversation_id(text: str) -> str:
    last = ""
    for line in text.splitlines():
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if not isinstance(event, dict):
            continue
        event_map = cast("dict[str, Any]", event)
        res: object = event_map.get("result")
        step: object = event_map.get("step_update")
        cid: object = cast("dict[str, Any]", res).get("conversation_id") if isinstance(res, dict) else None
        if not isinstance(cid, str):
            cid = event_map.get("conversation_id")
        if not isinstance(cid, str) and isinstance(step, dict):
            cid = cast("dict[str, Any]", step).get("conversation_id")
        if isinstance(cid, str) and _uuid_match(cid):
            last = cid
    return last

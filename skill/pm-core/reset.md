# Continuation and session reset

## Continue or start fresh

Continue the previous worker session when the next task or `-fix` uses mostly the same files and decisions, its
context is still useful and uncompacted, and the same worker tier fits. State that choice explicitly.

Start fresh when the area changes, most prior context is dead weight, the session was compacted, or another tier
fits better. A fresh brief contains all required context; a continuation prompt names only new facts and files.

## Session reset (host.md)

At the end of every reply, check whether to reset: context large or compacted, a task closed, the next topic unrelated.

Hard rule (user decision 2026-11-13): a warm context is not a reason to keep going.
- A quiet point is: no worker running, no task awaiting PM review or in a `-fix`, every finished task's PR/MR open.
  At a quiet point after a task closed or its PR opened, reset; do not start the next task in this session.
- Parallel tasks: when one task closes while another still runs, do not start a new task in this session; finish
  the running one to a quiet point, then reset.
- Exceptions (state the reason in one line): the `-fix` of the same task, or a follow-up on the same files and
  decisions launched at once.
- Session compacted, or two tasks closed in it: reset at the next quiet point regardless.
Never reset with an unanswered question or unsaved decision; first write decisions and the next action to PM state.
Before a session reset (host.md) or a new session, stop every background shell and wait loop this session started
(Claude Code in the Cursor extension: a reset leaves the old process alive and a finishing task can wake an
invisible PM). Wait loops wait on a PID (`while kill -0 <pid>`) or use a self-excluding pattern
(`pgrep -f '[c]heck.sh …'`). One PM session owns a task: never Reload Window mid-turn (Claude Code). If a reset
helps, give a short reason and a one-line opening prompt pointing to PM state and the active brief.
Always put `Model: Sonnet|Opus — <reason>` on the line before the opening prompt (no known next task: STATUS Next's
first item; still unclear: Opus). Sonnet for an S/M task that follows an existing
pattern; Opus for feature design, size L, contract/state/security changes, or after a `-fix` caused by the worker
missing the brief.

## PM state hygiene

Agents read PM state, skills and memory every session; old and new facts side by side cause wrong actions.
- A rule, fact or handoff line that changed: replace the old line with the current one, short. No "Update <date>:",
  no "(was X)", no incident story beside the rule; history belongs in git or `HISTORY.md`.
- `STATUS.md`: the handoff/Now section is overwritten, never appended. `agent-task done` moves closed entries older than `pm.status_keep_days` (5) to `HISTORY.md`. A log lesson that stays true becomes a rule in the overlay, then the log line goes.
- Done task (after `agent-task done`): move durable decisions to the decisions/architecture doc, then remove its brief
  and report from `docs/tasks/` and `docs/reports/`. Git repo: delete (git keeps them). Non-git PM dir: move to
  `docs/archive/`, and `AGENTS.md` says agents never read `docs/archive/` unless a brief names a file there.

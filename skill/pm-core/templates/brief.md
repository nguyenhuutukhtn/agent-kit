# <ID> — <title>
Suggested agent: <tool/model (effort)> · Session: <new or run ID> · Size: <S/M/L> · Lane: <chain (default) or quick> · Device check: <user (default) or agent (one scripted command)>
<!-- Optional for quick only: Split: accepted — <reason> (add as a header segment) -->
Reuse: <UI tasks only — shared components the worker must use>
Wave: <name or none> · Owns: <exact files/directories; PM state files (STATUS.md, token_log.md) are PM-only — write "do not edit STATUS.md or token_log.md"> · Depends on: <IDs or none> · Checkpoint after: <yes/no>
<!-- workspace mode only: Repo: <path>[, <path>…] · Base: <branch> · Hotfix: no · Version: <row> — remove the comment markers to use -->

## Goal

<The observable outcome in one to three sentences.>

## Read only

<Entry files plus 1-2 existing patterns to follow; the worker reads the code itself. No line-by-line maps.>

## Do

1. <Required behavior and contract (flags, formats, state, config); not how to write the code.>

## Acceptance

- <Concrete behavior or value, with its test where appropriate.>

## Verify

Done = every command below passes. Lint/type/test failures in files the worker changed are the worker's to fix (no
disable comments) and never a reason for `partial`; `partial` is only for an external blocker raised with the callback.
Write the report at the start and update it after each Do item, so a time cap never loses the summary.
Focused tests only: the PM runs the full repository check once on the host.
Use a fenced `sh` block or bullet commands (`- ` followed by a command, optionally in backticks); every bullet under Verify is a command.
For a subdirectory, add `Verify cwd: path/to/subdir` outside the block; for multi-repo briefs, start each group with `Verify cwd: <Repo>[/<subdir>]`.
The PM runs `agent-brief lint <ID>` before launch; agy runs these commands through `agent-brief verify <ID>`, so write them as ordinary commands.

```sh
<Commands that print evidence and exit non-zero on mismatch.>
```

## Out of scope

<Explicit boundaries.>

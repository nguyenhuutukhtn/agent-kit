# <ID> — <title>
Suggested agent: <tool/model (effort)> · Session: <new or run ID> · Size: <S/M/L> · Lane: <chain (default) or quick> · Device check: <user (default) or agent (one scripted command)>
Wave: <name or none> · Owns: <backticked files, directories or globs (write area level by default; never guess single files; Owns is a planning hint and never blocks); write "do not edit STATUS.md or token_log.md"> · Depends on: <IDs or none> · Tester: <tester task ID or none> · Checkpoint after: <yes/no>
<!-- Tester: <tester task ID or none> (separate tester task with test/<ID>-acceptance.sh; the chain's built-in tester stage comes from Stages/Size) -->
<!-- optional: Stages: code, test, review, check, pr (omitted = Size/Risk default: S skips test; M/L or Risk: high runs test; test on S is honored) -->
<!-- workspace mode only: Repo: <path>[, <path>…] · Base: <branch> · Hotfix: no · Version: <row> — remove the comment markers to use -->

## Input

<The problem or feature in the user's terms, user decisions ("do not propose against these"), constraints and
contracts (flags, formats, state, config) that are decided. Facts the PM already knows (an observed failure, a
reproduce command; symptoms, not a code diagnosis). No file maps, no implementation steps: the worker finds the code.>

## Output

<Observable behaviour when done, as acceptance the worker checks itself: concrete values, commands and their
expected output, scenarios (given/when/then). Each bullet maps to a test or a Verify line. No mechanism, code location
or message text unless it is a contract.>

## Verify

Done = every command below passes. Failures in files the worker changed are the worker's to fix (no disable
comments) and never a reason for `partial`; `partial` is only for an external blocker raised with the callback.
Write the report at the start and update it as you go. Focused tests only: the PM runs the full check once on the host.

```sh
<Commands that print evidence and exit non-zero on mismatch.>
```

## Out of scope

<Explicit boundaries.>

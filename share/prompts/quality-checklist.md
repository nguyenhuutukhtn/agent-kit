# Code quality checklist

Architecture rules come from the repository's `AGENTS.md`; read it and check the diff against it.

Look for:
- Duplicated code or logic (tier 1 flags exact repeated blocks; review semantic duplication too).
- Long files and long functions that are hard to navigate or extend.
- Hard-coded values that should be configuration, constants or shared helpers.
- Poor extensibility: branching that should be a table/hook, copy-paste variants, leaky abstractions.
- Dead code, unused imports/helpers, unreachable branches.
- Stale comments or docs that no longer match the code.
- Names use full words (no new abbreviations beyond the allowlist).
- Non-obvious logic has a short comment saying why.
- Test gaps: changed behavior without a focused test, or a consumer without a covering test.
- Architecture rules in `AGENTS.md` (dependency direction, module boundaries, required patterns).
- Impact: for each changed public function, CLI flag, state/file format or config key, list consumers and the covering test or `none`; uncovered consumer = SHOULD, contract change with uncovered consumer = BLOCK.
- Diff size: much larger than the brief's Output needs = SHOULD (or BLOCK if it adds unrequested behavior).

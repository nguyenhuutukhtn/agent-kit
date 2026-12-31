# Results

Measured on 2026-12-30:

| Measure | Result |
| --- | ---: |
| Commits since 2026-10-27 | 868 |
| Merged pull requests | 308 |
| Tasks closed through the loop | 201 |
| Tasks closed from 2026-11-10 to 2026-12-28 | 182 |
| First-pass review success | 80% |
| Worker runs | 768 |
| Models used | 15 |
| Prompt tokens processed | 1.66 billion |
| Prompt-cache hit rate | 91% |
| Worker adapters | 7 |
| Shell test suites / Python test modules | 102 / 86 |

The seven adapters are Codex, DeepSeek, Qwen, Claude, OpenCode, Antigravity, and GLM.

## The loop in words

Each task starts with a self-contained brief that names owned paths and verification commands. The router selects an
adapter; the worker edits an isolated task worktree; then the chain verifies, tests, and reviews the result. Review
runs in a fresh session. Precise blocking findings return to the worker for a fix round. A passing result proceeds
to the final check and pull request. See [the chain guide](chain.md) and [configuration reference](config.md).

# Configuration

Agent-kit reads .agent-kit.toml from the Git repository root. The file uses a deliberately small
TOML subset: section headers, quoted strings, booleans, arrays of quoted strings, and # comments.
Unknown keys and invalid values are errors. Run agent-kit config --dump to see every effective
value, or agent-kit config repo.base_branch to print one value. Array items print one per line;
pm.pm_dir and pm.briefs_dir print as absolute paths.

## Keys and defaults

| Key | Default | Meaning |
| --- | --- | --- |
| repo.forge | "github" | Forge adapter: github or gitlab (GitLab commands arrive in a later release). |
| repo.base_branch | "main" | Branch from which tasks start and into which PRs merge. |
| repo.branch_prefix | "task/" | Prefix placed before the task ID. |
| repo.check | "" | Shell command run by agent-task pr; its output is included in the PR body. |
| repo.code_delta | "" | Shell command that prints the code-map delta; an empty value omits the section. |
| repo.regen_paths | [] | Paths the check may regenerate and commit when they are its only changes. |
| pm.pm_dir | "docs" | Directory containing PM state; relative values are resolved from the repo root. |
| pm.briefs_dir | "" | Brief directory; empty means pm_dir/tasks. |
| pm.attribution | "default" | default adds generated commit trailers and the Claude Code PR footer; none omits them. |
| agents.allowed | ["codex", "deepseek", "qwen", "claude"] | Allowed launchers (enforcement is planned later). |
| review.post | "inline" | inline, summary, or none; none prints the review without posting it. |
| review.label | "AI review" | Label in the [label · reviewer] prefix on every review item. |

## Personal GitHub repository

~~~toml
[repo]
forge = "github"
base_branch = "main"
branch_prefix = "task/"
check = "scripts/check.sh"
code_delta = "scripts/code_delta.py main"
regen_paths = ["docs/CODEMAP.md"]

[pm]
pm_dir = "docs"
briefs_dir = "docs/tasks"
attribution = "default"

[agents]
allowed = ["codex", "deepseek", "qwen", "claude"]

[review]
post = "inline"
label = "AI review"
~~~

## Company GitLab repository with PM files outside the repo

An absolute PM directory keeps briefs and PM state out of the company repository.

~~~toml
[repo]
forge = "gitlab"
base_branch = "develop"
branch_prefix = "feature/"
check = ""
code_delta = ""
regen_paths = []

[pm]
pm_dir = "/home/me/pm/company-project"
briefs_dir = ""
attribution = "none"

[agents]
allowed = ["codex", "claude"]

[review]
post = "summary"
label = "Automated review"
~~~

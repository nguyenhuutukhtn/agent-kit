# <Repo> PM overlay

Use this overlay for project-specific facts, commands, overrides, and lessons.

## Facts

- Repo: <primary repository name and purpose>
- Checks: <build/test command summary>
- Base branch: <e.g. main>
- Delivery: <GitHub / GitLab PR/MR workflow notes>

## Commands

- Check: `<repo check command>`
- Dev / Run: `<local run command>`
- Test: `<focused test command>`

## Overrides

- <Repo-specific convention overrides; put per-repo routing orders in `.agent-kit.toml` `[routing]` with a dated comment per key, not in overlay prose.>

## Lessons

- A dated lesson is turned into a tool check, folded into a rule, or deleted at the next reset.
- <YYYY-MM-DD>: <lesson>

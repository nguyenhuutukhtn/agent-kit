# Paseo tokens — UI spec

Status: signed off by the user (2026-12-04).

## Decisions (user, 2026-12-04)

- Worker runs only (ledger `build/logs/<ID>.usage.jsonl` in every repo seen in `~/.agent-runs`, incl. `archive`);
  PM sessions are out.
- Tokens only, no money.
- Total for all projects plus a per-project breakdown; no per-model breakdown.

## Numbers

- Token = input + output. Input uses the `lib/close.py` normalisation (providers in `CACHED_OUTSIDE_PROMPT` add
  `cached` to `prompt`). Cached share = cached / input.
- A ledger line counts on the local date of its `time` field. Day = calendar day, week = Monday-Sunday,
  month = calendar month, all in the host's local time zone.
- Worktrees (`<repo>-<suffix>` checkouts of the same git repo) count under the main repo name
  (`repo_name()` in `lib/snapshot.py`).
- Format: `1,234` below 10k, then `12.3k`, `4.56M`, `1.23B`.

## Place

A new **Tokens** section on the overview, between Quota and Recent. It follows the existing repo filter chips:
filter "All" shows the all-project view; a selected repo shows only that repo (total card + chart, no breakdown list).

## Layout (All)

```
Tokens                                   updated 2 min ago
[ Day | Week | Month ]                      (segmented, 44 px high)

┌ Card ───────────────────────────────────────────────┐
│ This week                                           │
│ 48.2M tokens                    (TYPE.xl, bold)     │
│ in 47.6M · out 612k · 1,284 req · 81% cached        │
│ last week 39.0M  ▲ 24%           (muted, TYPE.xs)   │
│                                                     │
│ ▁▃▅▂▇█▆▄   bar chart, 8 bars (oldest -> current)    │
│ current bar = accent colour, others = muted         │
│ x labels under first, middle, last bar              │
└─────────────────────────────────────────────────────┘

By project
client-b        21.4M  ██████████░░░░░  44%
agent-kit       15.1M  ███████░░░░░░░░  31%
trading-app      9.8M  █████░░░░░░░░░░  20%
tracking-app   1.9M  █░░░░░░░░░░░░░░   4%
other (2)        0.0M                     <1%
```

- Bars: Day = last 14 days, Week = last 8 weeks, Month = last 6 months.
- Tap a bar: the card's numbers switch to that period ("Tue 1 Dec"), the breakdown follows; tap it again to
  return to the current period.
- Breakdown: sorted by tokens, top 5 rows plus "other (n)"; tapping a project row selects that repo chip.
- Share bar: track `c.surface1`, fill `c.accent`, 6 px high, rounded; reuse `Card`, `Head`, `Row` from
  `client/ui.tsx` and the colours/type scale already used by the Quota section.

## States

- Loading: card with three grey placeholder lines.
- Empty period: `0 tokens`, chart still drawn (flat), breakdown text "No worker runs in this period."
- No data at all: section shows one muted line "No usage recorded yet."
- Error: existing `Banner` with Retry, same style as Quota.
- Unreadable ledger lines are skipped and counted; when > 0, a muted footer "3 lines skipped".

## Data contract

`agent-kit snapshot --tokens` prints JSON, already aggregated (the client only renders):
`{generated, skipped, series:{day:[...14], week:[...8], month:[...6]}}`, oldest first; each bucket is
`{key, label, start, input, cached, output, requests, projects:[{name, input, cached, output, requests}...]}` with
projects sorted by tokens (input + output) descending. `key`: `2026-12-04`, `2026-W49`, `2026-12`.

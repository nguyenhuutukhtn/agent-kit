# agent-kit

Phone-first view of agent-kit state. The overview has a repo filter, then Needs your answer, Running (active-stage focus card per chain: Now line, model/account, stage pips), Quota grouped by subscriptions, Antigravity accounts, and pay as you go and Recent. Quota results are cached in server memory for 120 s with background refreshes on staleness, and Retry forces a refresh. Status uses plain words with an icon and color: Running, Needs your answer, Needs PM decision, Ready, Failed.

Open a chain or run for its status card, pipeline stepper (code, verify, test and review fork, join, quality, check, PR link), reviewer findings and log tail; "Show full log and summary" opens the full summary. A stale banner appears when the daemon has not answered for 60 seconds.

The only write action answers a waiting worker. "Read and answer" opens a sheet with the question and the repo it belongs to; "Review and send" asks for one more confirmation ("Send to the <repo> worker?") before anything is sent. A failed send keeps your draft; an answer already given elsewhere sends nothing.

The daemon runs `~/.local/bin/agent-kit` by default. Set `AGENT_KIT_BIN_DIR` in the daemon environment to use an agent-kit binary in another directory.

The Tokens section shows worker usage by day, week, or month across projects.

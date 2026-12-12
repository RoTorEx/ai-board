# AI Board agent workflow

## What the workflow replaces

When an operator has many agent sessions, copying briefs from the orchestrator and reports back from workers makes the operator the dispatcher. AI Board can take over the queue and preserve the history. The operator chooses a project in the selected database, creates or selects a named pipe, and submits one drag or copy prompt per worker. The orchestrator queues briefs and reads reports in a separate session. The window shows the same inbox and outbox.

The Mac app and the terminal clients share a local SQLite pipe database. A new task has one active attempt at a time. A claim assigns an immutable task-and-attempt receipt. A report advances that attempt, and an exact replay returns the prior report ID. A retry requires the current receipt and a decision about any effects the earlier attempt left in the checkout.

```mermaid
flowchart LR
    Board["AI Board"]
    Board -->|copy or drag invitation| Worker
    Coordinator -->|assign| Pipe[("SQLite pipe")]
    Pipe -->|take| Worker
    Worker -->|report with receipt| Pipe
    Pipe -->|reports after cursor| Coordinator
    Pipe -->|tasks and reports| Board
```

## Options tested

| Interface | What the agent receives | Advantages | Costs and limits |
| --- | --- | --- | --- |
| Published `pipe` commands | The database, invitation and command discovery with `--help` | Direct access to the existing protocol, usable by scripts and the released desktop app | The agent resolves project and pipe IDs and keeps the separate task ID and attempt. It must check the inbox before retrying an assignment after a lost response. |
| Scoped `agent` commands | The database, invitation and command discovery with `--help` | One session handle retains the role and scope. The worker's checkout is checked on claim and report. Receipts and summary pages keep routine responses small. A given assignment key is replay-safe. | One binding call and an additional record in the local database. Binding and help discovery take time on a new session. |
| Published commands with an opt-in guide | The same raw interface and a short local role playbook | Shows the precise commands and recovery conditions without making the agent discover each argument | Reading a guide spends context and the agent still implements scope and safe replay itself. Any change to the protocol can make instructions stale. |

The guide in this experiment is a local Markdown file explicitly requested by the run prompt. It represents the documentation an on-demand skill would load. Each provider handles skill discovery and loading separately.

The [pipes pilot](pipes-pilot.md) compares the storage and delivery choices behind these interfaces. Its Markdown rehearsal uses one preassigned reader per folder and atomic publication. The selected SQLite implementation also supports transactional claims, report history and attempt recovery. Files and stdin remain inputs for task and report text. During an active turn the CLI can wait for work or reports. Once a session has returned to its prompt, it needs a new turn. Direct input injection, a persistent scheduler and managed agent sessions need different ownership and recovery tests.

## Benchmark design

The matrix uses four OpenAI model families at Low, Medium and High, with one run of each of the three interfaces for each profile. The harness rotates the interface order across profiles. At most two Codex CLI processes run simultaneously. Each process starts a fresh ephemeral turn in a writable synthetic checkout. The released artifact is from tag `v0.1.0` and uses SHA-256 `1ce9ea6d94cb5df7e17f4a38123511a6afa9dc3fa23f71bb96b12300967b78eb`. The bound comparison build uses SHA-256 `d2a3ada8ff19409ee8c950318fc8f1cad173c0c71569ecbcf75b1467c3eefbbd`. The final handoff additionally has a bounded report wait. The two-session rehearsal exercises that interaction separately.

Each run does three jobs:

1. **Route once.** The orchestrator chooses the Review pipe in the intended project when another project has a pipe of the same name. The correct brief must exist once and the other pipe must stay untouched.
2. **Wait and report.** The worker reads a local CSV, completes the first task, and registers a bounded wait. A test dispatcher sends the second task only once that wait exists. Correct results must land in the database, and the orchestrator must retrieve one report per page in order.
3. **Recover.** A separate pipe starts with an interrupted first attempt and a running second attempt. An attempted report to the old receipt must fail. The worker must recover the running attempt and report the correct value.

The runner verifies persisted results and reads process events for command evidence. A task passed at both levels earns one of 108 possible scenario passes. An incomplete run may still earn credit for finished scenarios. The synthetic CSV varies by model profile and is identical across the three interfaces within that profile. No human relayed assignments or reports during a run. In this matrix a single model plays both roles. The two-session test checks an actual handoff between independent agents.

The client reports cumulative input, cached input, output and reasoning tokens for each complete turn. Uncached input is input minus cached input. The counts include tool descriptions, startup context and turns following command calls. The elapsed time includes client startup, network and model latency, and CLI calls. Provider usage is a proxy for operating cost. The plan was run against the existing subscription, with no separate API price estimate.

## Results

The [cell-level data](agent-workflow-matrix.csv) reports scenario results, wall time, completed commands and token counters. Each profile and interface combination has one sample. The matched comparisons control for fixture and profile. They leave room for differences in provider timing, tool batching, and cache state.

All 36 turns completed. The harness verified 107 of 108 scenarios. During final scoring it read the actual one-report JSON pages emitted by commands, including two successful page reads in shell batches that later rejected a stale attempt. Luna Medium using scoped commands reported 11 ready rows for a file with 10. Its routing and recovery passed. The two successful runs of the other interfaces with that same fixture reported 10.

| Interface | Scenarios | Complete workflows | Median seconds | Median uncached input | Median output | Median completed commands |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Published commands | 36/36 | 12/12 | 64.6 | 33,980 | 1,381 | 28 |
| Scoped commands | 35/36 | 11/12 | 54.2 | 20,399 | 1,272 | 21 |
| Published commands and guide | 36/36 | 12/12 | 53.0 | 20,851 | 1,212 | 19 |

Medians in the table are for full passes. Relative to the published commands, the median paired change for the scoped CLI across 11 successful matches was a 6.1% decrease in wall time and a 7.3% decrease in uncached input. The guide decreased wall time by 17.0% and uncached input by 11.5% across 12 successful matches. Total client-reported usage was 17,947,548 input tokens, including 17,009,664 cached, and 60,549 output tokens.

| Scoped model profile | Low | Medium | High |
| --- | ---: | ---: | ---: |
| Luna | 3/3 in 62.2 s | 2/3 in 97.8 s | 3/3 in 110.9 s |
| Terra | 3/3 in 50.4 s | 3/3 in 53.8 s | 3/3 in 54.2 s |
| Sol | 3/3 in 40.5 s | 3/3 in 45.3 s | 3/3 in 121.3 s |
| Astra | 3/3 in 53.2 s | 3/3 in 61.1 s | 3/3 in 67.7 s |

Low effort passed all 12 scoped scenarios with a 51.8-second median. High also passed 12, at 89.3 seconds. Sol Low was fastest on the scoped fixture. These jobs measure handoffs, basic calculation and recovery. They support Low for routine board operations. A model's effectiveness on the substantive project problem still depends on that problem.

## Decision

Use the scoped commands and put the essential role instructions into the desktop handoff. The raw guide had the best median runtime and reduced command discovery. Its commands still rely on the model to pick the right scope and reconcile an uncertain assignment. The scoped CLI enforces scope for claims and reports, and explicitly keyed assignment replay is transactional. The pipe and attempt identifiers already provide the right recovery protocol. The new interface packages those identifiers into a receipt so the agent can handle them as one value.

The app's handoff carries the actual database, bundle path, project and invitation. The agent gets the command and short role instructions at the point it joins the pipe. A globally loaded skill would add a separate onboarding and maintenance step. Use project documentation for recovery and uncommon operations. The work queue remains available through the existing published pipe API.

The orchestrator waits or reads with a report cursor. Claim and report delivery are local. On the scoped runs with full passes, the median interval from late enqueue to pickup was 58 ms. On these fixtures the model and its command round trips dominated end-to-end time.

## Two independent sessions

The desktop test copied both prompts from a signed test bundle and verified that they carried its exact CLI and disposable database. A waiting worker received a task from a separate process, wrote progress and completion and the window displayed its persisted report. The test also sent the same assignment request twice and checked that both responses identified one task.

A separate model rehearsal used the actual copied prompts. Sol Low orchestrated and Terra Low worked. Both used the bounded CLI waits. The orchestrator sent two tasks, read the reports at successive cursors and returned both correct results in 35.3 seconds elapsed, with zero human relays after launch. Each assignment was acknowledged on the first attempt. The two roles together reported 42,420 uncached input tokens and 1,459 output tokens. The keyed replay check was exercised in the native smoke and the CLI concurrency check.

## Local input size and latency

One Mac, 30 queued tasks with 64 KiB briefs, and 12 interleaved repetitions per row. The timings include starting the zipapp and capturing its output. The scoped inbox covers all 30 task summaries in two pages. It reads a full brief only on request.

| Operation | Median | Bytes returned |
| --- | ---: | ---: |
| Published project status | 112.0 ms | 238 |
| Scoped project status | 116.7 ms | 137 |
| Published selected pipe snapshot | 126.4 ms | 2,007,330 |
| Scoped inbox, two pages | 248.4 ms | 2,130 |
| Scoped single task including brief | 123.9 ms | 66,808 |

Paging trades two process startups for a small input to the agent. The published command can also be filtered in the shell after materializing its snapshot. The table measures CLI bytes and latency. Provider token counts come from client events in the model matrix.

## Reproduce the matrix

Use the [runner](../tools/benchmark_agent_workflows.py) with a Codex account that exposes the four selected models. Save the output in a temporary directory. Each cell generates its own database, CSV, full prompt, process events and scored result.

```sh
bench_dir="$(mktemp -d)"
gh release download v0.1.0 --repo RoTorEx/ai-board --pattern ai-board.pyz --dir "$bench_dir"
python3 install.py "$bench_dir/candidate.pyz"
python3 tools/benchmark_agent_workflows.py \
  --baseline "$bench_dir/ai-board.pyz" --candidate "$bench_dir/candidate.pyz" \
  --out "$bench_dir/runs" --workers 2
```

Run one model, effort or interface with `--models`, `--efforts` or `--modes`. Keep the model ID, reasoning setting, paired seed, prompt and artifact revision with any new results.

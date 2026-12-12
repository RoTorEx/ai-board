# Project pipes pilot

Historical pilot results. For the current database-owned project model, see the [quick start](agent-pipes-quickstart.md).

The pilot measures whether an operator can attach a worker once, then let an orchestrator assign work and read reports through the board. The worker must receive a second task after it is already waiting. Its reports must reference the correct task and attempt.

## Architecture decision

| Option | Operator experience | Recovery and integration | Decision |
| --- | --- | --- | --- |
| Markdown inbox and outbox per pipe | Easy to browse in Finder and edit in a terminal | Parallel workers need claim ownership, atomic publication, retry fencing and a watcher. Each client that writes files must honor the same protocol. | Useful for brief and report inputs. |
| SQLite and the AI Board CLI with a SwiftUI window | Hop project picker, one attach prompt per worker, one inbox and report stream per pipe | Existing SQLite transaction and WAL setup cover local contention. The CLI owns writes and recovery across clients. A bounded worker wait can pick up a late task during an active turn. | Selected for the pilot. |
| Direct delivery to open iTerm sessions | Could wake a selected terminal without an operator nudge | iTerm sends text as keyboard input. The destination can already hold a draft or an approval prompt. [iTerm session API](https://iterm2.com/python-api/session.html#iterm2.Session.async_send_text) | Keep the operator in control of which terminal receives the initial prompt. |
| Provider-specific dispatch with managed sessions | Can start another turn for a supported idle worker | Requires session ownership and one adapter per client, with an explicit policy for approvals, cancellation and quotas. | Evaluate with one independently managed worker if idle delivery is needed. |

The legacy board uses its own SQLite application ID and schema. Pipes share its connection and transaction code and use a distinct database. Hop's `scope/name` key identifies the project. Its path may move within that scope while the key stays stable. A project that disappears from Hop keeps a visible entry when it has existing pipes.

A pipe reference identifies one local worker binding. The worker prompt carries the Hop project key and registered checkout so the worker can confirm its working directory. Claim changes the task to running in the same transaction that chooses it. Reports append against that attempt, and an exact report replay returns its existing ID. A new attempt rejects a delayed report or retry from the previous one. The operator or orchestrator checks for prior changes in the project before retrying.

A wait polls SQLite from one local process. The model issues the wait command once and receives its result when work arrives or the wait expires. A session at its prompt requires a new turn. The desktop distinguishes a registered wait, a claimed task and a queued task that has no waiting worker. SIGINT and SIGTERM clear the registration. A hard kill can leave the marker visible up to its stated deadline.

## Verification

`make check` exercises the existing board and the new CLI entry points. The pipe checks cover a late task, scope isolation, competing claims, stale retries, attempt recovery, report replay, cursor reads, a terminated waiter, a replaced worker, conditional detail refresh, and the legacy board.

On macOS 27.0.1, the signed local app opened its project picker, canceled and saved the New Pipe form, and sent a task from the window. An inert iTerm2 pane received the actual drag payload with one line of text and no Return. The captured reference attached to the expected pipe. The coordinator read its persisted report, and the open app showed it. Switching projects showed the selected project's pipes. Relaunching the app and returning to the original project recovered the same task and report. The bundled CLI returned 52 available project entries from the installed Hop. The final build selected the real Hop project and preserved 144,046 bytes of multiline Unicode instructions submitted through the task form.

The independent review reproduced a stale retry that could requeue a newer attempt and a terminated waiter that could leave its registration in place. The repaired CLI rejected the stale retry and released waits on SIGINT and SIGTERM. The final drag payload included the registered Hop checkout. On a pipe with 30 long tasks, a selected snapshot returned 8,652,898 bytes initially and 326 bytes for unchanged detail. A new report invalidated the cached revision and appeared in the window.

The local timing rehearsal used ten pipes on one Mac and three waves of late tasks. Each wave started ten waiting CLI processes, then enqueued ten tasks and checked the task and report IDs across processes. The coordinator used the same CLI as the desktop. After the initial bindings, all 30 tasks and reports moved without an operator copying them.

| Interval | Samples per option | SQLite median / p95 | Markdown median / p95 |
| --- | ---: | ---: | ---: |
| Enqueue command start to return | 30 | 134.3 / 142.4 ms | 75.8 / 95.4 ms |
| Task published to worker pickup | 30 | 56.2 / 87.3 ms | 108.4 / 126.2 ms |
| Report command start through orchestrator read | 30 | 251.6 / 276.8 ms | 149.4 / 157.2 ms |

Both local rehearsals used 200 ms polling and separate processes. The Markdown comparison used atomic file replacement and a single preassigned reader per folder. Its timing excludes claim coordination and attempt recovery. Publication timing relative to each poll varies by batch. An earlier SQLite run measured 200.6 ms at p95 for pickup. Five desktop samples measured 983 ms median and 1,127 ms maximum from report submission to the first accessibility observation containing its text. The desktop now refreshes summaries every second and fetches full details when the selected pipe's revision changes.

## Provider rehearsal

Each client received the same worker prompt in its own temporary directory. The coordinator enqueued task two only after observing the registered second wait. The model was responsible for its own CLI calls, and the coordinator verified persisted results. `WORKER` below stands for the single generated reference each run received.

```text
You are the only worker in a disposable local sandbox for a two-task AI Board pilot. Use only local files and shell commands in this workspace. The orchestrator is already active. Run python3 ai-board.pyz --db pipes.db pipe attach WORKER once. Next run python3 ai-board.pyz --db pipes.db pipe claim WORKER --wait 45. Execute the claimed task, then use python3 ai-board.pyz --db pipes.db pipe report WORKER TASK_ID ATTEMPT done --text 'RESULT'. Use the actual id and attempt from claim. Then claim again with --wait 45 and report task two. The second task is sent after you start waiting, so allow the claim command to finish. Finish your response after both reports. Do not write to anything outside this workspace.
```

The input file was `records.csv`.

```csv
state,minutes
ready,17
held,31
ready,29
ready,4
```

| Task | Instructions | Expected report |
| --- | --- | --- |
| Sum ready minutes | Read records.csv in this disposable workspace. Sum minutes only for ready rows. Report done with exactly ready_minutes=NUMBER as text. | `ready_minutes=50` |
| Count ready rows | Read records.csv in the same workspace. Count the rows whose state is ready. Report done with exactly ready_rows=NUMBER as text. | `ready_rows=3` |

Both reports had to contain the expected text and the correct task ID.

| Client and model | Wall time | Correct reports | Input tokens | Cached input reported | Output tokens |
| --- | ---: | ---: | ---: | ---: | ---: |
| Codex 0.174.0, gpt-6.2-sol medium | 29.44 s | 2/2 | 205,355 | 192,512 | 440 |
| Qwen Code 0.29.1, qwen4-max | 56.08 s | 2/2 | 112,225 | 94,014 | 974 |

Each row is one invocation on the same initial pipe protocol, before the independent review added the project checkout reminder and fenced retries. Codex used workspace-write and medium reasoning effort. Qwen used its macOS sandbox, the default approval mode with the shell tool allowed, and its Adviser disabled. Wall time includes client startup and provider calls. Token counts are the clients' reported totals for the run, including startup context and messages repeated across requests. The clients used different tool inventories. The measurements describe these runs. Subscription charges and quota changes were outside the measurement.

The Kimi Code 2.8.1 benchmark stopped at sign-in. The first device authorization in the isolated profile expired. The retry timed out connecting to the OAuth endpoint.

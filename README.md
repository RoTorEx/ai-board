# AI Board

AI Board is a local macOS app for coordinating work across coding agents.
Group tasks into project streams, see which session needs attention and
review completed work. The native app, command line and [MCP server](#built-in-mcp-server-ai-board-mcp)
share local SQLite storage.

## Try a temporary board

With macOS 13+, Git and a Swift 6 toolchain, build the CLI and capture one
idea in a separate directory.

```sh
git clone https://github.com/RoTorEx/ai-board.git
cd ai-board
swift build --product ai-board
(
  board="$(mktemp -d)" || exit 1
  export AI_BOARD_HOME="$board"
  id=$(.build/debug/ai-board add "Review the onboarding demo") || exit 1
  .build/debug/ai-board show "$id"
)
```

The last command shows the new item. The subshell keeps the temporary
board separate from your usual one. [Install the app](#installation) for the
desktop window, or see [Agent CLI](#agent-cli) for project handoffs.

**Agents** carry out those requests with `add`, `set`, `done`, `archive` and `export`. Supply the structured flags yourself, including `--actor`, `--evidence`, `--next`, `--ref` and `--brief-path`. Give the user the updated item or Quick Look file.

## Installation

```sh
make check
make install-local
```

This compiles both `AI Board` (SwiftUI app) and `ai-board` (native CLI) in release mode, assembles and signs `dist/AI Board.app`, installs `/Applications/AI Board.app`, and symlinks `~/.local/bin/ai-board -> /Applications/AI Board.app/Contents/MacOS/ai-board`.

Databases live in one unified home directory: `~/.ai-board/` (`board.db` for the desktop app, projects/streams/tasks with RFC 9562 UUIDv7 keys, and live worker telemetry; `tactical.db` for the terminal tactical board). Override the home directory with `AI_BOARD_HOME`, or target individual databases with `AI_BOARD_DB`, `AI_BOARD_TACTICAL_DB`, `--db PATH`, `--board-db PATH`, or `--tactical-db PATH`.

Upgrading from an older `~/.toolbelt/ai-board/` tactical database? Run `ai-board import-legacy` (or click **Import ~/.toolbelt DBs** in **Settings**) to safely copy `board.db` into `~/.ai-board/tactical.db` via SQLite's Online Backup API with `PRAGMA integrity_check` while leaving the original file untouched.

`ai-board -V`, `--version`, and `version` report the native binary version.

## Release

Set `APP_VERSION` in `Config/AppIdentity.xcconfig`, update `CHANGELOG.md`, verify `make check`, and push the approved `vX.Y.Z` tag. The GitHub Actions release workflow builds and signs `AI Board.app` (containing both the GUI and `ai-board` CLI), packages `AI-Board-vX.Y.Z-macos-aarch64.zip` with a `.sha256` checksum, runs signature and CLI version smoke checks, and publishes the release.

## Work and handoff

```sh
export AI_BOARD_ACTOR=Opus
ai-board add "Home layers" --id F-136 --project tracker --owner Opus --status ready \
  --ref EX-136 --brief-path ~/Desktop/original-brief.md --target "iPhone 13 mini"
ai-board next --project tracker --owner Opus
ai-board set F-136 --status in_progress --next "Opus: check the edit controls on the candidate build" --actor Opus
ai-board add "Check the edit controls" --id G-1 --level task --parent F-136 --project tracker --owner Opus
ai-board done G-1 --verified --evidence "Edit controls exercised on the candidate device" --actor Opus
ai-board log --since 1h --project tracker
```

`add` accepts a positional title or `--title`. New items default to project `inbox`, level `feature`, status `planned`, priority 2 and owner `user`. Without `--id`, each writer reserves the next `B-01`, `B-02`, … inside its transaction. `--actor` or `AI_BOARD_ACTOR` names the person or client performing a write and defaults to `user`. `--owner` names the person or client responsible for the work.

`set` accepts the same item fields. Repeat `--evidence` or `--next` to append notes. `--clear-next --next "..."` replaces the current steps while retaining the event history. Clear optional metadata with an empty value, for example `--parent ''`. Use `done` for a delivered result and `done --verified` for acceptance on the named target and candidate. Reopening an item via `set --status recheck` clears its completion time. Each project owns its acceptance criteria.

## Views

- `ai-board` shows up to five items needing user attention, a pulse for every active project and three footer counts. `--all` opens the full attention list. Blocked, to-agree and waiting items qualify under any owner. Ready, in-progress and recheck items assigned to `user` also qualify. Existing databases continue to recognize their original default owner for attention and agent counts. Saved owners and event history retain their original labels.
- `ai-board PROJECT` or `ai-board list --project PROJECT --zoom features` shows features and standalone tasks. Child tasks appear on their parent's detail view. A project's name can match a command when passed with `--project`.
- `ai-board show ID` includes the owner, reference, brief path, session tag, target, timestamps, children and eight latest events. Archived items can still be opened by ID.
- `ai-board business` or `ai-board --zoom business` shows business initiatives. A business item may span features in different projects. Each child task belongs to its feature's project.
- `ai-board next` chooses the highest-priority ready item matching the optional project and owner. It displays the brief and reference. Picking up work is an explicit `set`.
- `ai-board log --since 1h` shows the actors and changes. Times display in Europe/Warsaw. Stored timestamps use UTC. Relative filters accept minutes, hours, days or weeks and absolute filters accept ISO dates and times.

Rows sort by status, priority (1 first), and ID. A parent counts its directly completed or verified children, including archived children. A leaf counts evidence out of all evidence and next notes. Override a leaf's counts with `--milestones 2/3`, or return to `--milestones auto`.

The pulse counts completed leaf items out of the project's leaf items. Archived completions remain in that total. The agent count is the number of distinct assigned owners with work in progress or recheck, excluding the user and the reserved owner `Unassigned`. AI Fleet owns process liveness. The footer counts currently completed items whose completion falls on today's Warsaw date, archived items and distinct items changed in the last hour.

## Exports and archive

```sh
ai-board render --project tracker --out ~/Desktop/tracker.txt
ai-board render --id F-136 --md
ai-board export add tracker-plan --project tracker --out ~/Desktop/tracker.txt
ai-board export list
ai-board archive F-136
ai-board archive --project tracker --before 1d
ai-board export rm tracker-plan
```

An explicit archive keeps the item and history. Bulk archive selects completed items older than the cutoff (default one day). `export rm` unregisters a file and leaves its last rendered contents in place. Use `--md` for a fenced text block.

Writes use SQLite WAL, a five-second busy timeout, foreign keys and serialized read-modify-write transactions. Each item mutation and its event commit together. After a successful write, each registered view is rendered from current committed state under the writer lock and replaced atomically. A reader sees one complete version of a file. If publication fails or the process stops between commit and refresh, restore access to the target directory and run `ai-board export refresh`. Replaying an item mutation can duplicate notes.

The default tactical database is `~/.ai-board/tactical.db` (overridable via `AI_BOARD_HOME`, `AI_BOARD_TACTICAL_DB`, or `--tactical-db PATH`). Its directory is private (0700) and the DB and exports use 0600. The selected parent directory of an existing custom path keeps its permissions. A shared board requires each participating client to have filesystem access to that directory, including SQLite's WAL and SHM files. The application stores references to external issues and raw briefs. It makes no network requests.

On macOS, Gemini CLI 0.71.1 with Seatbelt enabled needs the board directory in its sandbox settings to open the default database. In a profile that uses the object form of `tools.sandbox`, keep `enabled` set to `true` and add the absolute board directory to `allowedPaths`. Start Gemini using that profile. Passing `--sandbox` on this version overrides the settings object. For a project-local board, pass `--db` with a path inside the writable workspace.

Tables target a monospace font with one-cell ambiguous characters and two-cell emoji presentation. The renderer keeps combining marks, emoji modifiers, flags, keycaps and joined emoji together. Eight-cell tab stops after fallback glyphs align borders in plain text. Fenced Markdown expands these stops to spaces. The project view fits in 117 terminal columns. Window size, font choice and a terminal's ambiguous-width setting control the final display.

## Desktop app

On macOS 13+ with Xcode command-line tools, build, verify, and install `/Applications/AI Board.app` + `~/.local/bin/ai-board` in one command:

```sh
make reinstall
```

Set `INSTALL_DIR="$HOME/Applications"` to install for your user account instead. Use `make app` to build a signed standalone bundle in `dist/AI Board.app` without installing it.

The app reads and writes directly through `AIBoardCore` in-process (zero Python or subprocess writes) and syncs instantly with CLI and MCP mutations via `DistributedNotificationCenter`.

**Projects** lists every project saved in the selected database, including empty projects. Click `+` or **New Project**, type a name and press Return. The project opens immediately. Add tasks to its inbox before creating any streams. Use `⌘P` to search or create projects and `⌘[` to return to the overview. Use **Copy Project ID** in the toolbar or **Copy Stream ID** in any stream header — or grab the adjacent **Drag & Drop handle** to drag the pure UUIDv7 directly into any agent chat or terminal.

**Task prefix** in **New Project** suggests initials from the project name. For example, Blue Sky starts with `BS-1`. Enter a different prefix or click **Reset** to restore the suggestion. Click the prefix beside the project name in the sidebar to change it later. The inbox and all streams share one counter. Existing tasks keep their keys, including legacy numbers such as `#1`.

Each project and stream displays connected **Orchestrators** (project-wide or stream-scoped) and named **Workers**. The **Orchestrators & Workers** panel shows each orchestrator's scope and task count, each worker's live telemetry badge (`Running: ...`, `Thinking`, `Waiting`, `Idle`), a collapsible **Live Feed** of sanitized worker thoughts and tool milestones ordered newest-first, and a clickable tree of each worker's assigned tasks, with **Detach** controls for both roles.

**New Task** (`⌘N`) opens a resizable Markdown editor with a stream picker (Project Inbox or any stream), a one-click **Insert Brief Template** button (`Goal / Constraints / Verify / Report`), and `⌘↩` save. Every task gets an immutable UUIDv7 primary key plus a project task key. The numeric `#seq` reference still works. Drafts can be edited or released in one click with **Release to To Do**; unclaimed **To Do** tasks can also be edited in place or moved across streams with the inline stream picker. When a worker reports `--for-review` or `blocked`, the task surfaces in **Needs Attention**, Dock badge, and local notifications. Approve it in one click or use **Request Changes…** to append Markdown review feedback to the brief and route it back to **To Do** or directly to an idle agent. Filter by **Inbox**, **Review**, **To Do**, **Active**, **Drafts**, or **Done**, search by task key, `#number`, UUID, title, stream, or brief (`⌘F`), and use context menus to copy the key or task UUID, rename/delete idle streams, delete inactive tasks, or clear completed tasks.

**Waiting for work** means a CLI process has registered a bounded wait. A queued task with **Needs a nudge** can be collected the next time the agent checks its stream. **Task claimed** describes the recorded claim. A worker can explicitly recover its running task after a restart. After checking the effects of the prior attempt, an orchestrator can requeue it. A delayed report or retry for an older attempt cannot change the new one.

The desktop app and bundled CLI store projects, streams, tasks, reports, and live telemetry in `~/.ai-board/board.db` (overridable via `AI_BOARD_HOME`, `AI_BOARD_DB`, `--board-db`, or `--db`). The app lists the default database, the active database and saved custom paths so you can switch databases from the sidebar footer or **Settings**. **Settings** also includes one-click **Link CLI** (`~/.local/bin/ai-board -> /Applications/AI Board.app/Contents/MacOS/ai-board`) and **Import ~/.toolbelt DBs** for legacy tactical databases. For a test window, run `open -na "dist/AI Board.app" --args --db /absolute/path/to/test-board.db`. Every session in the workflow needs write access to that database and its SQLite sidecars.

The database stores normalized UUIDv7 primary and foreign keys across `projects`, `streams`, `tasks`, `members`, `reports`, `worker_thoughts`, and `agent_bindings`. Projects need only a name. Existing database records keep their UUIDs and keys. Entries that only existed in the external catalog are excluded. Open a separate database through Settings if needed.

## Agent CLI

For setup, direct session assignment, and terminal examples, see the [pipe quick start](docs/agent-pipes-quickstart.md).

The bundled native CLI (`ai-board`, symlinked at `~/.local/bin/ai-board -> /Applications/AI Board.app/Contents/MacOS/ai-board`) includes `ai-board agent` and a built-in zero-dependency stdio MCP server (`ai-board mcp`). An agent can use it with or without the desktop window open. Check with `ai-board --help`.

Create and list projects from the terminal with `ai-board stream create-project "Research"` and `ai-board stream projects`. The latter returns the same projects as `ai-board agent projects`. Use the returned `id` to target the project. Existing `stream ensure-project KEY` scripts remain idempotent. The legacy JSON field `hop_key` is an alias for `key`. The external catalog flag, error, availability and checkout path fields have been removed.

### Built-in MCP server (`ai-board mcp`)

Register `/Users/<you>/.local/bin/ai-board` with args `["mcp"]` in any MCP client. The server exposes **4 compact action-dispatched tools** (`<= 4,000` bytes / `<= 1,000` tokens total schema footprint):

- `board_session` — `action`: `bind | status | take | resume | create_stream` (pass any Project or Stream UUIDv7 via `target`)
- `board_tasks` — `action`: `assign | move | edit | set_readiness | request_changes | set_status | delete | report | reports` (accepts task UUIDv7 or per-project `#seq`; supports Project Inbox creation and moving non-running tasks across streams)
- `board_worker` — `action`: `status | thoughts` (live BUSY/IDLE/UNKNOWN verdict and incremental sanitized thought feed; strictly no raw tool stdout)
- `board_tactical` — `action`: `overview | add | set | done | archive` (tactical `tactical.db`)

Bind to a project or stream already in the selected database. Start a worker in its intended working directory or pass `--checkout PATH`. The session records the directory and its filesystem identity. Check the initial directory yourself because the project has no stored path. The agent keeps the returned AI Board `session` handle for later turns. The optional external `--session-id` identifies the terminal session on the board. When omitted, the board uses the initial binding handle. To reconnect, use the saved handle or bind with the same vendor and session ID.

```sh
ai-board agent bind --target "$STREAM_UUID" --role worker --vendor Codex --session-name "Tracker checks"
ai-board agent status A-...
ai-board agent take A-... --wait 60
ai-board agent report A-... 42.1 progress --text 'Verified the candidate build.'
ai-board agent report A-... 42.1 done --for-review --file evidence.md
```

Replace `A-...` with the returned session and `42.1` with the actual receipt from `take` or `resume`. `status` checks without taking work. `take` defaults to an immediate check, or waits up to 300 seconds when requested. A wait can receive the next task during an active turn. After an idle result, ask the agent to check its track again to start another turn. Use `resume` to recover an in-flight attempt explicitly. A done report with `--for-review` moves the task to **Waiting for Review**.

An orchestrator can bind by project or stream UUID. Use the same request key on a repeated request for the same intended assignment. Use a fresh key for a new assignment, including one with identical text.

```sh
ai-board agent projects
ai-board agent bind --target "$STREAM_UUID" --role orchestrator --vendor Opus --session-name "Tracker planning"
ai-board agent bind --target "$PROJECT_UUID" --vendor Opus --session-name "Tracker planning"
ai-board agent status A-...
ai-board agent assign A-... "Build verification" "Check the candidate" --request build-42 --file brief.md
ai-board agent tasks A-... "Build verification"
ai-board agent task A-... 42
ai-board agent reports A-... "Build verification" --after 0
ai-board agent peek A-... M-... --after 0 --limit 10
ai-board agent retry A-... "Build verification" 42.1
```

### Live worker visibility (`agent pulse` & `agent peek`)

AI Board tracks incremental worker activity in `tasks.db` (`pipe_members` live telemetry columns plus the bounded `worker_thoughts` table) without worker LLM token cost, without a background polling daemon, and without ever storing raw tool stdout/stderr:

- Client hooks call `ai-board agent pulse --session-id ID --event pre_tool|post_tool|stop [--tool NAME] [--status ok|error] [--journal PATH]`. Non-board sessions exit immediately with zero writes.
- Orchestrators and operators inspect live progress with `ai-board agent peek [SESSION] <MEMBER_OR_SESSION_OR_TASK> [--after CURSOR] [--limit 10]`. `peek` refreshes incrementally from the worker's client JSONL journal tail (Claude, Codex, Kimi, Qwen, Antigravity — max 64 KB per tail step, stripping all raw tool outputs) and returns `{verdict: "BUSY"|"IDLE"|"UNKNOWN", live_state, active_tool, last_activity_at, seconds_since_update, latest_cursor, thoughts}`.
- `ai-board agent status` and `ai-board agent reports` also surface each active worker's `live_state`, `active_tool`, and `last_activity_at`.

## Built-in MCP server (`ai-board mcp`)

AI Board ships a zero-dependency, newline-delimited JSON-RPC 2.0 stdio MCP server built directly into the packaged `ai-board` executable:

```sh
ai-board mcp
```

It resolves `tasks.db` and `board.db` from `--tasks-db` / `--tactical-db` / `--db`, environment variables (`AI_BOARD_TASKS_DB`, `AI_BOARD_PIPE_DB`, `AI_BOARD_DB`, `AI_BOARD_HOME`), or the active home (`~/.toolbelt/ai-board/` or `~/.ai-board/`). All diagnostics go strictly to `stderr`; `stdout` emits only valid JSON-RPC 2.0 frames and exits `0` on EOF.

Register the stable installed launcher in any MCP-capable client (Claude Code, Codex, Qwen Code, Kimi Code, Antigravity, Cursor):

```json
{
  "mcpServers": {
    "ai-board": {
      "command": "/Users/<you>/.local/bin/ai-board",
      "args": ["mcp"]
    }
  }
}
```

Or point directly at the Toolbelt binary (`~/.toolbelt/ai-board/bin/ai-board` with `["mcp"]`). Never register a temporary build path.

Available MCP tools (all with explicit JSON Schema `inputSchema` and `annotations`):

- **Pipes & Orchestration (`tasks.db`):** `board_bind`, `board_pipe_status`, `board_take`, `board_resume`, `board_report`, `board_assign`, `board_task_update`, `board_reports`
- **Live Worker Visibility (`tasks.db`):** `board_worker_status`, `board_worker_thoughts`
- **Tactical Board (`board.db`):** `board_tactical_overview`, `board_tactical_upsert`

To prepare work for later, save it with `--draft` and mark it ready when the instructions are approved. A title is enough to save a draft. Marking it ready requires instructions and puts it at the end of the ready queue. The original task ID stays the same.

```sh
ai-board agent assign A-... "Build verification" "Check the candidate" --request build-42 --draft --text ''
ai-board agent edit-draft A-... "Build verification" 42 "Check the candidate" --file brief.md
ai-board agent edit-task A-... "Build verification" 42 "Check the candidate" --file brief.md
ai-board agent set-readiness A-... "Build verification" 42 ready
ai-board agent set-readiness A-... "Build verification" 42 draft
ai-board agent set-status A-... "Build verification" 42 review
ai-board agent request-changes A-... "Build verification" 42 --text "Add edge-case checks."
ai-board agent delete-task A-... "Build verification" 42
```

Use the task ID returned by `assign`. Plain `assign` queues work immediately. The desktop orchestrator prompt uses `--draft` for preparation and a separate readiness command for release. Worker bindings list and take tasks after release.

Use the returned report cursor to read new reports. Add `--wait 60` to wait for the next report during an active turn. The task cursor pages newly created IDs. Re-read a task by ID to see its current state or full brief. A worker can leave the pipe argument out for its own tasks and reports. Retry only after checking the interrupted attempt's effects. New assignments and retries use SQLite transactions.

Bindings live in the selected database and retain its file identity. A worker binding also holds its pipe, session membership and checkout identity. Ordinary subdirectories are supported. A linked Git worktree must contain the same project-relative directory. Rebind after moving to another checkout or restoring the board to a different file. Finish a classic worker's running task before enrolling the first named session on its pipe. A named pipe uses individual session memberships for claims and reports. The published 0.1.0 worker remains usable on classic pipes.

### Direct pipe commands

The published 0.1.0 app and scripts using the original pipe protocol can still use these commands. Replace `PIPE` and `WORKER` with the returned IDs and use the actual task ID and attempt from `claim`.

```sh
ai-board pipe projects
ai-board pipe create personal/example "Build verification"
ai-board pipe invite PIPE
ai-board pipe enqueue PIPE "Check the candidate" --file brief.md
ai-board pipe attach WORKER
ai-board pipe claim WORKER --wait 60
ai-board pipe report WORKER 1 1 done --file evidence.md
ai-board pipe reports PIPE --after 0
```

The report cursor can be passed back with `--after` to read only new reports. `progress` appends evidence while the attempt stays open. `blocked` and `done` finish the attempt. A worker reference is scoped to one pipe in a same-user store. Use `pipe replace-worker PIPE` to retire the previous reference after resolving any running task.

In the current CLI, `pipe enqueue --draft`, `pipe edit-draft PIPE TASK TITLE` and `pipe set-readiness PIPE TASK draft|ready` manage readiness by pipe ID. Existing queued tasks stay ready, and the published 0.1.0 claim command continues to take ready tasks.

[Pilot decision and measurements](docs/pipes-pilot.md)

[Agent workflow study and model matrix](docs/agent-workflow-benchmark.md)

[Agent handoff format benchmark and Markdown template](docs/benchmarks/agent-handoff-2026-12-08/report.md)

## License

[MIT](LICENSE)

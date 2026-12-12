# Changelog

## [0.4.1] - 2026-12-12

- Set a task prefix when creating a project or click the prefix in the sidebar to change it. AI Board suggests initials from the project name. Changing the prefix affects only new tasks and keeps the project counter running.
- Search for and copy task keys such as `BS-12`. The app, CLI and MCP server share the same keys. Existing task numbers, UUIDv7 primary keys and foreign key relationships remain intact.
- Claim a specific To Do task by number or key in the bound worker stream. If the task is unavailable, the worker leaves the queue unchanged.

## [0.4.0] - 2026-12-12

- Create a project with just a name from **New Project**, the sidebar **+**, or `ai-board stream create-project NAME`. Add tasks immediately in Project Inbox. Empty projects stay visible after restart.
- The app, CLI and MCP server use the selected database independently of Hop. Existing project IDs, streams, tickets and sessions remain intact. Projects that only existed in the external catalog no longer appear. Open additional databases in Settings.
- Bind workers from their intended working directory or pass `--checkout PATH`. The session records the directory and checks its identity on subsequent work. Confirm the directory when binding because projects have no stored checkout.
- Project listings expose `key` and retain the legacy `hop_key` alias. The `--hop` flag and the `hop_error`, `available` and `path` listing fields have been removed.
- Drag project and stream UUIDs using the six-dot handles next to **Copy ID**.

## [0.3.0] - 2026-12-11

- **Universal monotonic RFC 9562 UUIDv7 relational schema (`~/.ai-board/board.db`):**
  - Replace all prefixed string IDs (`P-...`, `M-...`, `A-...`) and Hop-slug foreign keys (`personal/...`) with immutable, time-ordered RFC 9562 **UUIDv7** primary keys and foreign keys across `projects`, `streams`, `tasks`, `members`, `reports`, and `agent_bindings`.
  - Add per-project human-readable sequential task numbers (`seq`: `#1`, `#2`, `#3` scoped independently inside each project) alongside each task's immutable UUIDv7 primary key so users can refer to tasks naturally while agents cross-check `#seq`, UUID, and title.
  - Rename primary AI Board database from `tasks.db` to **`~/.ai-board/board.db`** (`AIFL` schema) and move the legacy tactical terminal board database to **`~/.ai-board/tactical.db`** (`AIBD` schema).
  - Support universal `target` binding in CLI (`ai-board agent bind --target UUID`) and MCP (`board_session(action="bind", target=UUID)`): passing any Project or Stream UUIDv7 resolves its entity automatically.
- **Desktop UI improvements (`AI Board.app`):**
  - Auto-register opened Hop projects in `projects` so **Copy Project ID** always copies a real persistent UUIDv7 (never a mutable Hop slug).
  - Add a compact **Drag & Drop handle** right next to both **Copy Project ID** (toolbar) and **Copy Stream ID** (stream header) so pure UUIDv7 IDs can be dragged directly into any agent chat or terminal regardless of client.
  - Display project-level **Orchestrators & Workers** tree across streams (with clickable `#seq` tasks and stream pills), per-project `#seq` labels on task cards, and both `Copy Task #seq` and `Copy Task UUID` context-menu actions.

## [0.2.3] - 2026-12-11

- Support project-level task creation and stream routing (`project` column + nullable `pipe_id` in `pipe_tasks` with zero-loss automatic migration): create tasks directly in a project's **Project Inbox** before or across streams, distribute or move any non-running task between streams in 1 click (desktop UI, `ai-board agent move`, `ai-board pipe move-task`, and MCP `board_tasks(action="move")`), and keep `#ID`, briefs, and report history intact across moves.
- Add **Project Tasks** view (`All / Inbox / Review / To Do / Active / Drafts / Done`), **Streams** sidebar section, stream selector in the New Task sheet, and inline 1-click stream picker on every task card in `AI Board.app`.
- Rewrite AI Board into a single-language, zero-dependency Swift 6 SwiftPM package (`AIBoardCore`, `AIBoardApp`, bundled `ai-board` CLI, `AIBoardCoreTests`) following the Voxray macOS app + CLI standard, eliminating the Python runtime and subprocess bridge completely.
- Unify default runtime storage under `~/.ai-board/` (`tasks.db` and `board.db`, overridable via `AI_BOARD_HOME`), bundle `ai-board` inside `AI Board.app/Contents/MacOS/ai-board` with `~/.local/bin/ai-board` symlink (plus 1-click **Link CLI** in Settings), and add non-destructive SQLite Online Backup API migration (`ai-board import-legacy` and Settings button) from legacy `~/.toolbelt/ai-board/`.
- Add instant live App ↔ CLI/MCP synchronization via `DistributedNotificationCenter` (`com.rotorex.aiboard.boardChanged`) with leak-free observer cleanup.
- Add event-driven live worker visibility and sanitized thought feeds (`WorkerTelemetryService.swift`, `JournalParser.swift`): backward-compatible `tasks.db` migration (`pipe_members` telemetry columns and capped `worker_thoughts` table), sub-12 ms native `ai-board agent pulse`, incremental 5-client JSONL tail ingestion (`claude`, `codex`, `kimi`, `qwen`, `antigravity`) stripping raw tool stdout, cursor-based `ai-board agent peek`, enriched `agent status` / `agent reports`, and live status badges + collapsible thought feeds in `AI Board.app`.
- Add built-in zero-dependency stdio MCP server (`ai-board mcp`, `AIBoardMCPServer.swift`) exposing 4 compact action-dispatched tools (`board_session`, `board_tasks`, `board_worker`, `board_tactical`) within a `<= 4,000` byte (`<= 1,000` token) schema budget, with explicit JSON schemas and MCP annotations across pipes, live worker visibility, and the tactical board.

## [0.2.2] - 2026-12-10

- Start the desktop app on a two-level `Projects ↔ Pipes` navigation menu with a clean home overview (global stats and `Needs Attention`) and `⌘[` back navigation.
- Replace long inline connection prompts in the desktop UI with one-click `Copy Pipe ID` (`P-...`) and `Copy Project ID` buttons.
- Support `ai-board agent bind --pipe P-... --role worker|orchestrator`, enforce pipe isolation for pipe-scoped orchestrators, and add `pipe detach-orchestrator`.
- Display connected **Orchestrators & Workers** in each pipe with each worker's assigned task tree (`#ID · Title · Status`) and scope badges (`Project` / `Pipe`) for orchestrators.

## [0.2.1] - 2026-12-09

- Store default databases directly inside the active runtime home (`~/.toolbelt/ai-board/tasks.db` and `board.db` on Toolbelt installs, or `~/.ai-board/tasks.db` and `board.db` by default) instead of `~/.local/state/ai-board/`.
- Add multi-location database scanning and switching in the desktop app (Toolbelt, public home, legacy XDG, Hop project workspaces, and custom files).
- Add agent CLI discovery, status display, and one-click CLI install/sync (`ai-board install-cli`) in desktop Settings, and prefer the synced installed CLI path in generated agent prompts.

## [0.2.0] - 2026-12-09

- Highlight `Waiting for Review` and `Blocked` tasks across all projects with a global Needs Attention sidebar switcher, Dock badge, local notifications, and live project activity counts in the project picker.
- Add a complete review feedback loop (`request-changes`) that appends Markdown review notes to the task brief and returns it to `To Do` or directly reassigns an idle agent.
- Wake waiting workers (`take --wait` / `claim --wait`) immediately when a task is directly assigned to them, and upgrade exact `--for-review` report replays from `done` to `waiting_review`.
- Overhaul the desktop task workflow: wider Markdown task editor with a brief template button and `⌘↩` submit, inline 1-click actions (`Release to To Do`, `Approve`, `Request Changes`, `Copy Nudge`), full status filter chips (`All`, `Review`, `To Do`, `Active`, `Drafts`, `Done`), live search (`⌘F`), editable `To Do` tasks (`edit-task`), and pipe/task lifecycle management (`rename`, `delete`, `delete-task`, `clear-done`).
- Remember the last selected project, per-project pipe, preferred vendor, and ready-for-work toggle across app launches, remove the disabled iTerm2 placeholder, show live agent status and active task links in the roster, and support `agent projects` without an initialized database.

## [0.1.2] - 2026-12-08

- Read board snapshots through a persistent native SQLite connection.
- Load task and report history on demand and render their Markdown in the desktop app.
- Document pipe setup and direct session assignment, with a benchmark-backed Markdown brief template.

## [0.1.1] - 2026-12-08

- Connect multiple named agent sessions to one pipe and show the session that took each task.
- Add task status menus, creation details, and reports grouped under their tasks.
- Add the Paper Cut app icon to the macOS bundle.
- Save pipe tasks as drafts and release them to the ready queue from the desktop or CLI.
- Add a scoped agent CLI for project and worker bindings, inbox claims, attempt recovery and incremental reports.
- Use the scoped interface in desktop worker and orchestrator handoffs.

## [0.1.0] - 2026-12-08

- Add a native macOS window with Hop projects, worker pipes and live reports.
- Package signed Apple Silicon app bundles and provide a checksum-verified installer and updater.
- Show the installed version in the board's settings.

## [0.0.1] - 2026-12-05

- Use -V for version, -v for diagnostics on stderr, and --help for help.

- Package the standalone AI Board command with a SHA-256 sidecar.
- Verify the exact release refs, published assets and stable channel.

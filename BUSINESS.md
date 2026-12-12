# AI Board Business & Architecture Truth

AI Board is a native macOS desktop app and bundled CLI (`AI Board.app` + `ai-board`) for orchestrating local AI agent work streams, inspecting live worker telemetry, and maintaining a tactical terminal board — built in a single language (Swift 6, macOS 13+, zero external dependencies) following the Voxray standard.

## Core Invariants

1. **Single-language, single-package, zero external dependencies:**
   - One SwiftPM package (`Package.swift`, Swift 6.0) producing:
     - `AIBoardCore` — shared domain models, monotonic RFC 9562 `UUIDv7`, SQLite WAL storage, live telemetry/journal parser, and built-in stdio MCP server.
     - `AIBoardApp` — native SwiftUI macOS desktop app calling `AIBoardCore` directly in-process (zero subprocesses for board reads or writes).
     - `ai-board` (`AIBoardCLI`) — native CLI executable bundled inside `AI Board.app/Contents/MacOS/ai-board` and linked at `~/.local/bin/ai-board`.
     - `AIBoardCoreTests` — automated XCTest suite covering UUIDv7 monotonicity, projects/streams/tasks, per-project `#seq`, telemetry, 5 client journals, concurrent WAL access, tactical board, and all 4 compacted MCP tools (including a strict `<= 3,600` compact byte schema guard).
2. **Clean UUIDv7 relational identity & one unified home (`~/.ai-board/`):**
   - The selected database owns the flat project list. A name is enough to create a project, including one with no streams or tasks. The original `hop_key` column preserves stable keys for existing boards. Worker sessions record their working directory at bind time and validate its identity on subsequent work.
   - Overridable via `AI_BOARD_HOME` (or per-DB `AI_BOARD_DB`, `AI_BOARD_TACTICAL_DB`, `--db`, `--board-db`, `--tactical-db`).
   - Primary database: `~/.ai-board/board.db` (`AIFL` schema) — normalized `projects`, `streams`, `tasks` (UUIDv7 PK + per-project unique `seq` `#1, #2, #3`), `members`, `reports`, `worker_thoughts`, and `agent_bindings`. Zero prefixed IDs (`P-`/`M-`/`A-`).
   - Tactical terminal database: `~/.ai-board/tactical.db` (`AIBD` schema).
   - Private permissions (`0700` home directory, `0600` database files) with `O_NOFOLLOW` open protection.
   - Safe non-destructive migration of legacy tactical DB via `ai-board import-legacy` or 1-click **Import ~/.toolbelt DBs** in Settings (SQLite Online Backup API + `PRAGMA integrity_check`, source files untouched).
3. **Instant App ↔ CLI/MCP synchronization:**
   - Every write in `PipeStore` or `WorkerTelemetryService` broadcasts `com.rotorex.aiboard.boardChanged` over macOS `DistributedNotificationCenter`.
   - `AI Board.app` observes the notification with leak-free token cleanup (`NotificationObserverBag`) and refreshes the active snapshot immediately.
4. **Crash-safe, lock-safe SQLite WAL storage:**
   - Every connection uses WAL mode, 5 s busy timeout, foreign keys, `sqlite3_close_v2`, and rollback-safe `BEGIN IMMEDIATE` write transactions.
   - `safeBackup` checkpoints WAL cleanly, verifies `PRAGMA integrity_check == ok`, and atomically renames into place with `F_FULLFSYNC` directory sync.
5. **Real-time worker visibility without leaking raw output or slowing hooks:**
   - `ai-board agent pulse` is fail-open, never creates missing databases, performs zero writes for non-board sessions (~8.7 ms cold-start CLI), and never runs recursive filesystem scans on the hot hook path (~11.9 ms bound worker).
   - On-demand `agent peek` and `AI Board.app` incrementally tail local client journals (`claude`, `codex`, `kimi`, `qwen`, `antigravity`) with a 64 KB cap per turn, stripping all raw tool stdout/stderr, capping rolling thoughts at 100 entries per worker, and deduplicating by SHA-256 `source_hash`.
6. **Built-in zero-dependency stdio MCP server (`ai-board mcp`):**
   - Exposes 4 compact action-dispatched tools (`board_session`, `board_tasks`, `board_worker`, `board_tactical`) covering projects, streams, tasks (UUIDv7 or `#seq`), live worker visibility, and the tactical board over newline-delimited JSON-RPC 2.0 stdio — strictly `<= 3,600` compact bytes (`<= 4,000` bytes spaced / `<= 1,000` tokens), with explicit schemas, MCP annotations, silent notifications, and strict unknown-argument rejection.
7. **Self-contained local distribution:**
   - Single macOS bundle (`scripts/bundle-app.sh` → `dist/AI Board.app` containing both `AI Board` and `ai-board`, codesigned and verified).
   - `make install-local` installs `/Applications/AI Board.app` via `ditto`, verifies the signature, and symlinks `~/.local/bin/ai-board -> /Applications/AI Board.app/Contents/MacOS/ai-board`.

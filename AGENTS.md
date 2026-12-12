# AI Board

AI Board is a single-package Swift 6 macOS application and bundled CLI (`AI Board.app` + `ai-board`) with zero external dependencies, backing two local SQLite boards under `~/.ai-board/` (`AI_BOARD_HOME`):

1. **AI Board (`~/.ai-board/board.db`, `AIFL` UUIDv7 relational schema):** Database-owned projects (`projects`), work streams (`streams`), project-level and stream-level tasks (`tasks` with UUIDv7 PK + per-project `#seq`), named orchestrator/worker sessions (`members`, `agent_bindings`), task reports (`reports`), live worker telemetry & sanitized thought feeds (`worker_thoughts`), built-in zero-dependency stdio MCP server (`ai-board mcp`), multi-location database discovery, live `DistributedNotificationCenter` sync, and the native SwiftUI window.
   - Core library (`Sources/AIBoardCore/`):
     - `Config/AIBoardPaths.swift` — unified `~/.ai-board/` home (`board.db` + `tactical.db`), bundled CLI & symlink paths
     - `Runtime/AIBoardRuntime.swift` — version metadata, monotonic RFC 9562 `UUIDv7`, `DistributedNotificationCenter` IPC, time helpers, leak-free subprocess runner, SHA-256 hashing
     - `Domain/{PipeDomain,TelemetryDomain,TacticalDomain}.swift` — `Sendable` DDD models
     - `Storage/{FileSync,SQLiteConnection,PipeStore,TacticalStore}.swift` — WAL SQLite repositories & Online Backup API migration
     - `Telemetry/{JournalParser,WorkerTelemetryService}.swift` — 5-client incremental JSONL tail parser & fast-path `pulse`/`peek`
     - `MCP/AIBoardMCPServer.swift` — compact 4-tool (`<= 3,600` compact bytes) zero-dependency stdio JSON-RPC 2.0 MCP server
   - Native desktop app (`Sources/AIBoardApp/`): calls `AIBoardCore` directly in-process.
   - Bundled CLI (`Sources/AIBoardCLI/main.swift`): shipped at `AI Board.app/Contents/MacOS/ai-board` and symlinked at `~/.local/bin/ai-board`.
   - Architecture truth: [BUSINESS.md](BUSINESS.md), quick start: [docs/agent-pipes-quickstart.md](docs/agent-pipes-quickstart.md).
2. **Terminal & Quick Look tactical board (`~/.ai-board/tactical.db`, `AIBD` schema):** hierarchical task/feature/business status tables and atomic Quick Look exports (`TacticalStore.swift`).

## Verification and local installs

- Run `make check` to execute `swift build` and the full `AIBoardCoreTests` XCTest suite against temporary databases.
- Run `make app` to build and sign `dist/AI Board.app` (bundling both `AI Board` and `ai-board`).
- Run `make install-local` to install `/Applications/AI Board.app` and symlink `~/.local/bin/ai-board`.
- Run `make reinstall` to verify, build, sign, and install locally in one step.
- Run `ai-board import-legacy` to safely copy legacy `~/.toolbelt/ai-board/board.db` into `~/.ai-board/tactical.db` without mutating the source file.
- Always use a disposable `--db` or `AI_BOARD_HOME` for demonstrations and manual tests; never write test data to the user's default `~/.ai-board/` databases.

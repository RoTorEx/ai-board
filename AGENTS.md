# AI Board

AI Board has two local SQLite boards in one package:

1. **Agent pipes, live worker visibility & macOS app** (`<active_home>/tasks.db`, i.e. `~/.toolbelt/ai-board/tasks.db` on Toolbelt installs or `~/.ai-board/tasks.db` by default): Hop-backed project pipes, named agent sessions, live worker telemetry & sanitized thought feeds, built-in zero-dependency stdio MCP server (`ai-board mcp`), task briefs/reports, review feedback loops, multi-location database discovery, CLI sync awareness, and the native SwiftUI window (`desktop/`).
   - Domain & backend: `aiboard/domain.py`, `aiboard/pipes.py`, `aiboard/worker_telemetry.py`, `aiboard/mcp_server.py`, `aiboard/pipe_cli.py`, `aiboard/agent_cli.py`, `aiboard/distribution.py`.
   - Native desktop app: `desktop/DesktopApp.swift`, `desktop/BoardDomain.swift`, `desktop/BoardClient.swift`, `desktop/BoardReader.swift`, `desktop/BoardModel.swift`, `desktop/BoardRosterViews.swift`, `desktop/BoardForms.swift`, `desktop/BoardView.swift`, `desktop/BoardMarkdown.swift`, `desktop/BoardSettings.swift`.
   - Quick start: [docs/agent-pipes-quickstart.md](docs/agent-pipes-quickstart.md) and [README.md](README.md#desktop-app).
2. **Terminal & Quick Look board** (`<active_home>/board.db`): hierarchical task/feature/business status tables and atomic Quick Look exports.
   - Storage and views: `aiboard/store.py`, `aiboard/views.py`, `aiboard/layout.py`, `aiboard/exports.py`, `aiboard/cli.py`.

## Verification and local installs

- Run `make check` to execute the full Python and native Swift `BoardReader` test suite against temporary databases.
- Run `make desktop` to compile and sign a test bundle at `.build/AI Board.app`.
- Run `make reinstall` to verify, build, and install `/Applications/AI Board.app`.
- Run `make install-local PREFIX="$HOME/.toolbelt/ai-board"` to update the Toolbelt CLI.
- Always use a disposable `--db` for demonstrations and manual tests; never write test data to the user's default databases.

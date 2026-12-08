# Changelog

## [Unreleased]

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

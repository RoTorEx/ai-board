# AI Board stream & agent quick start

Use AI Board to organize project-level tasks and hand work off across one or more local agent sessions. Every project, stream, task, member, report, and session uses a clean RFC 9562 **UUIDv7** primary key in `~/.ai-board/board.db`, and every task also has a human-readable per-project sequential number (`#1`, `#2`, `#3`).

## Set up the handoff

1. Click **New Project** or `+`, enter a name and press Return. The project opens with an empty inbox. Use `⌘P` to search the current database, or `⌘[` to return to **Projects**. Create a stream if a worker will take tasks.
2. Click **Copy Project ID** in the toolbar (or **Copy Stream ID** inside a stream) — or grab the adjacent **Drag & Drop handle** to drag the pure UUIDv7 directly into any agent chat or terminal:
   - Project Orchestrator: `ai-board agent bind --target <PROJECT_UUID> --vendor Claude --session-name "PM"`
   - Stream Worker: `ai-board agent bind --target <STREAM_UUID> --role worker --vendor Codex --session-name "Backend"`
   - Stream Orchestrator: `ai-board agent bind --target <STREAM_UUID> --role orchestrator --vendor Claude --session-name "Lead"`
3. Keep the returned AI Board `session` UUID in that agent's context. Both orchestrators and workers appear in the **Orchestrators & Workers** tree at both the project and stream levels.
4. Create a **New Task** (`⌘N`) in **Project Inbox** or directly in a stream, optionally click **Insert Brief Template**, write the brief, and save with `⌘↩`. Distribute or move non-running tasks across streams anytime via the inline stream pill on any task card.
5. When a task enters **Waiting for Review** or **Blocked**, it surfaces in **Needs Attention** and the Dock badge. Click **Approve** to mark it done, or **Request Changes…** to append Markdown review feedback to the brief and route it back to **To Do** or directly to an idle worker.

## Worker commands

Bind only to a project or stream already in the selected database. For a worker, run bind in the intended working directory or pass --checkout PATH. The session records that directory and its identity at bind time. AI Board cannot verify the initial directory against a project path.

~~~sh
ai-board agent status "$SESSION"
ai-board agent resume "$SESSION"
ai-board agent take "$SESSION" --wait 60
ai-board agent report "$SESSION" "$RECEIPT" progress --text "Verified the failing case."
ai-board agent report "$SESSION" "$RECEIPT" done --for-review --file - <<'EOF'
Verified the candidate build and updated tests.
EOF
~~~

`RECEIPT` is `<task_uuid>.<attempt>` (as returned by `take` or `resume`).

## Orchestrator commands

~~~sh
ai-board agent assign --inbox "$ORCHESTRATOR" "Investigate edge case" --file brief.md
ai-board agent assign "$ORCHESTRATOR" "$STREAM" "Check the candidate" --request req-01 --draft --file brief.md
ai-board agent move "$ORCHESTRATOR" "#1" --stream "$STREAM"
ai-board agent edit-task "$ORCHESTRATOR" "#1" "Updated title" --file brief.md
ai-board agent set-readiness "$ORCHESTRATOR" "#1" ready
ai-board agent request-changes "$ORCHESTRATOR" "#1" --text "Cover the empty-input case."
ai-board agent reports "$ORCHESTRATOR" "$STREAM" --after "$CURSOR"
ai-board agent peek "$ORCHESTRATOR" "$MEMBER_UUID" --after "$THOUGHT_CURSOR" --limit 10
~~~

Tasks can be referenced by their immutable UUIDv7 or per-project `#seq` (`#1`, `#2`, …).

## Using AI Board via MCP (`ai-board mcp`)

Register `/Users/<you>/.local/bin/ai-board` with argument `["mcp"]` in any MCP client:

~~~json
{
  "mcpServers": {
    "ai-board": {
      "command": "/Users/<you>/.local/bin/ai-board",
      "args": ["mcp"]
    }
  }
}
~~~

The server exposes **4 compact action-dispatched tools** (`<= 3,600` compact bytes / `<= 1,000` tokens total schema footprint):

- `board_session` (`action`: `bind | status | take | resume | create_stream`)
- `board_tasks` (`action`: `assign | move | edit | set_readiness | request_changes | set_status | delete | report | reports`)
- `board_worker` (`action`: `status | thoughts`)
- `board_tactical` (`action`: `overview | add | set | done | archive`)

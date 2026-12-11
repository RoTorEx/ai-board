# AI Board pipe quick start

Use a pipe to hand off a task to one or more local agent sessions and receive their reports in the same card. The project comes from Hop. Each agent keeps its binding to the selected pipe. Use the project tracker for durable backlog and decisions.

## Set up the handoff

1. Open **AI Board** to see your active **Projects** and global summary. Click a project (or press `⌘P` to open another Hop project) and select **New Pipe** (`⇧⌘N`). Return to the project list anytime with **`‹ Projects`** (`⌘[`).
2. Click **Copy Pipe ID** (`P-...`) in the pipe header (or **Copy Project ID** in the toolbar for a project-wide orchestrator) and bind the intended agent session:
   - Worker: `ai-board agent bind --pipe P-... --role worker --vendor Codex --session-name "Backend"`
   - Orchestrator: `ai-board agent bind --pipe P-... --role orchestrator --vendor Claude --session-name "Lead"`
3. Keep the returned AI Board session handle (`A-...`) in that agent's context. Both roles appear in the pipe's **Orchestrators & Workers** tree.
4. Create a **New Task** (`⌘N`), optionally click **Insert Brief Template**, write the brief, and save with `⌘↩` (either as a **Draft** or directly into **To Do**). Release any draft in one click with **Release to To Do**.
5. To target a specific idle worker on a shared pipe, select **In Progress → session name** on the task card (an actively waiting worker picks it up immediately; an idle session can run **resume**).
6. When a task enters **Waiting for Review** or **Blocked**, it surfaces in **Needs Attention** and the Dock badge. Click **Approve** to mark it done, or **Request Changes…** to append Markdown review feedback to the brief and route it back to **To Do** or directly to an idle worker.

Open the task title to read its Markdown brief and reports. Filter by **Review**, **To Do**, **Active**, **Drafts**, or **Done**, or search by `#ID`, title, or brief text (`⌘F`). Use the pipe context menu to rename/delete idle pipes or clear completed tasks.

## Worker commands

Use the prefix and session handle from the connection prompt. The examples below use the default board. Set `RECEIPT` to the current task's receipt when reporting.

~~~sh
ai-board agent status "$SESSION"
ai-board agent resume "$SESSION"
ai-board agent take "$SESSION" --wait 60
ai-board agent report "$SESSION" "$RECEIPT" progress --text "Verified the failing case."
ai-board agent report "$SESSION" "$RECEIPT" done --for-review --file - <<'EOF'
Verified the candidate build and updated tests.
EOF
~~~

**Take** claims work from the ready queue and also picks up a task directly assigned to that session while waiting. **Resume** reads the session's current assignment. A receipt returned by either command identifies the task and attempt. A done report with **--for-review** moves the card to **Waiting for Review**. Use **blocked** to report a blocker.

## Orchestrator commands

In the project toolbar, click **Orchestrator** for a quick copy or open its menu to configure vendor and session name. Submit the prompt in the coordinating session.

~~~sh
ai-board agent assign "$ORCHESTRATOR" "$PIPE" "Check the candidate" \
  --request candidate-check-01 --draft --file - <<'EOF'
## Goal
...
EOF
ai-board agent edit-task "$ORCHESTRATOR" "$PIPE" "$TASK_ID" "Check the candidate" --file brief.md
ai-board agent set-readiness "$ORCHESTRATOR" "$PIPE" "$TASK_ID" ready
ai-board agent request-changes "$ORCHESTRATOR" "$PIPE" "$TASK_ID" --text "Cover the empty-input case."
ai-board agent reports "$ORCHESTRATOR" "$PIPE" --after "$CURSOR"
ai-board agent peek "$ORCHESTRATOR" "$MEMBER_ID" --after "$THOUGHT_CURSOR" --limit 10
~~~

Use the task ID returned by **assign**. Keep the same request key when retrying the same assignment. Start the report and thought cursors at zero and carry each returned cursor forward so you only read newly appended entries.

## Using AI Board via MCP (`ai-board mcp`)

Any MCP-compatible agent client can invoke AI Board directly through typed tools instead of shell flags by registering the installed native CLI launcher (`~/.local/bin/ai-board` → `/Applications/AI Board.app/Contents/MacOS/ai-board`) with argument `["mcp"]`:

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

The server exposes **4 compact action-dispatched tools** (`<= 4,000` bytes / `<= 1,000` tokens total schema footprint):

- `board_session` (`action`: `bind | status | take | resume`)
- `board_tasks` (`action`: `assign | move | edit | set_readiness | request_changes | set_status | delete | report | reports`)
- `board_worker` (`action`: `status | thoughts`)
- `board_tactical` (`action`: `overview | add | set | done | archive`)

Keep the brief in Markdown with **Goal**, **Constraints**, **Verify**, and **Report** sections. Use the CLI's JSON fields for task IDs, statuses, and receipts. See the [brief template and benchmark](benchmarks/agent-handoff-2026-12-08/report.md#recommended-handoff-format) and the [full CLI reference](../README.md#agent-cli).

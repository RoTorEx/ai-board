# AI Board pipe quick start

Use a pipe to hand off a task to one or more local agent sessions and receive their reports in the same card. The project comes from Hop. Each agent keeps its binding to the selected pipe. Use the project tracker for durable backlog and decisions.

## Set up the handoff

1. Open **AI Board**, choose a Hop project (`⌘P`), and select **New Pipe** (`⇧⌘N`). The app remembers your last project and pipe.
2. Select **Attach Agent**. Pick a vendor preset, enter a recognizable terminal session name, and add its session ID if available. Copy the connection prompt and submit it in the intended agent session (or drag the button into that session's input).
3. Keep the returned AI Board session handle in that agent's context. Reuse the connection prompt's CLI and database when calling the board. The worker runs from its bound checkout.
4. Create a **New Task** (`⌘N`), optionally click **Insert Brief Template**, write the brief, and save with `⌘↩` (either as a **Draft** or directly into **To Do**). Release any draft in one click with **Release to To Do**.
5. Use **Nudge** in the pipe header or agent roster to copy a short wake-up message for an idle terminal session. If several agents share a pipe and one should take a task directly, select **In Progress → session name** (an actively waiting worker picks it up immediately; an idle session can run **resume**).
6. When a task enters **Waiting for Review** or **Blocked**, it surfaces in the **Needs Attention** list and Dock badge. Click **Approve** to mark it done, or **Request Changes…** to append Markdown review feedback to the brief and route it back to **To Do** or directly to an idle agent.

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
~~~

Use the task ID returned by **assign**. Keep the same request key when retrying the same assignment. Start the report cursor at zero and carry the returned cursor forward.

Keep the brief in Markdown with **Goal**, **Constraints**, **Verify**, and **Report** sections. Use the CLI's JSON fields for task IDs, statuses, and receipts. See the [brief template and benchmark](benchmarks/agent-handoff-2026-12-08/report.md#recommended-handoff-format) and the [full CLI reference](../README.md#agent-cli).

# AI Board pipe quick start

Use a pipe to hand off a task to one or more local agent sessions and receive their reports in the same card. The project comes from Hop. Each agent keeps its binding to the selected pipe. Use the project tracker for durable backlog and decisions.

## Set up the handoff

1. Open **AI Board**, choose a Hop project, and select **New Pipe**.
2. Select **Attach Agent**. Enter the vendor, a recognizable terminal session name, and its session ID if available. Copy the connection prompt and submit it in the intended agent session. You can also drag the attach action into that session's input and submit it there.
3. Keep the returned AI Board session handle in that agent's context. Reuse the connection prompt's CLI and database when calling the board. The worker runs from its bound checkout.
4. Create a **New Task**, write the brief, then switch the status from **Draft** to **To Do** when it is ready. Drafts are held for the author. A ready task can be claimed by an available agent on that pipe.
5. Tell the attached agent to check its pipe. If several agents share it and a particular idle session should do the task, select **In Progress → session name** on the task card and tell that session to resume its assignment.

Open the task title to see its Markdown brief and reports. The card shows the assigned session once an agent takes the task. Use **Agents** to see the roster and detach an idle member.

## Worker commands

Use the prefix and session handle from the connection prompt. The examples below use the default board. Set `RECEIPT` to the current task's receipt when reporting.

~~~sh
ai-board agent status "$SESSION"
ai-board agent take "$SESSION"
ai-board agent resume "$SESSION"
ai-board agent report "$SESSION" "$RECEIPT" progress --text "Verified the failing case."
ai-board agent report "$SESSION" "$RECEIPT" done --for-review --file report.md
~~~

**Take** claims work from the ready queue. **Resume** reads the session's current assignment, including one assigned directly in the app. A receipt returned by either command identifies the task and attempt. A done report with **--for-review** moves the card to **Waiting for Review**. Use **blocked** to report a blocker.

For an active turn that should wait for work, add **--wait 60** to **take**. Once the agent returns idle, send it a new turn when you want it to check again.

## Orchestrator commands

In the project toolbar, select **Copy Orchestrator Prompt** and submit it in the coordinating session. Use that session's project binding for assigning tasks and reading reports.

~~~sh
ai-board agent assign "$ORCHESTRATOR" "$PIPE" "Check the candidate" \
  --request candidate-check-01 --draft --file brief.md
ai-board agent set-readiness "$ORCHESTRATOR" "$PIPE" "$TASK_ID" ready
ai-board agent reports "$ORCHESTRATOR" "$PIPE" --after "$CURSOR"
~~~

Use the task ID returned by **assign**. Keep the same request key when retrying the same assignment. Start the report cursor at zero and carry the returned cursor forward.

Keep the brief in Markdown with **Goal**, **Constraints**, **Verify**, and **Report** sections. Use the CLI's JSON fields for task IDs, statuses, and receipts. See the [brief template and benchmark](benchmarks/agent-handoff-2026-12-08/report.md#recommended-handoff-format) and the [full CLI reference](../README.md#agent-cli).

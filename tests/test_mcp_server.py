"""Comprehensive tests for the built-in zero-dependency stdio MCP server."""

from contextlib import closing
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from aiboard import __version__, mcp_server, pipes, store, worker_telemetry


class MCPServerTests(unittest.TestCase):
    def _decode_tool(self, response):
        self.assertIn("result", response, response)
        result = response["result"]
        self.assertFalse(result["isError"], result)
        self.assertEqual(len(result["content"]), 1)
        self.assertEqual(result["content"][0]["type"], "text")
        return json.loads(result["content"][0]["text"])

    def test_protocol_handshake_notifications_ping_errors_and_schema(self):
        # initialize
        init = mcp_server.handle_request({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {"protocolVersion": "2024-11-05", "clientInfo": {"name": "test", "version": "1.0"}},
        })
        self.assertEqual(init["id"], 1)
        self.assertEqual(init["result"]["protocolVersion"], "2024-11-05")
        self.assertEqual(init["result"]["serverInfo"], {"name": "ai-board", "version": __version__})
        self.assertIn("tools", init["result"]["capabilities"])

        # notifications/initialized MUST emit zero output (None)
        self.assertIsNone(mcp_server.handle_request({"jsonrpc": "2.0", "method": "notifications/initialized"}))
        # Any request without id is a notification -> None
        self.assertIsNone(mcp_server.handle_request({"jsonrpc": "2.0", "method": "notifications/cancelled"}))

        # ping
        self.assertEqual(mcp_server.handle_request({"jsonrpc": "2.0", "id": 2, "method": "ping"}),
                         {"jsonrpc": "2.0", "id": 2, "result": {}})

        # tools/list validates every tool has name, description, inputSchema, and complete annotations
        listed = mcp_server.handle_request({"jsonrpc": "2.0", "id": 3, "method": "tools/list"})
        tools = listed["result"]["tools"]
        names = {t["name"] for t in tools}
        expected = {
            "board_bind",
            "board_pipe_status",
            "board_take",
            "board_resume",
            "board_report",
            "board_assign",
            "board_task_update",
            "board_reports",
            "board_worker_status",
            "board_worker_thoughts",
            "board_tactical_overview",
            "board_tactical_upsert",
        }
        self.assertEqual(names, expected)
        for tool in tools:
            self.assertTrue(tool["description"])
            self.assertEqual(tool["inputSchema"]["type"], "object")
            ann = tool["annotations"]
            for hint in ("readOnlyHint", "destructiveHint", "idempotentHint", "openWorldHint"):
                self.assertIn(hint, ann, f"{tool['name']} missing {hint}")
            self.assertFalse(ann["openWorldHint"])

        # Protocol error cases
        self.assertEqual(mcp_server.handle_request("not valid json")["error"]["code"], -32700)
        self.assertEqual(mcp_server.handle_request({"jsonrpc": "1.0", "id": 4, "method": "ping"})["error"]["code"], -32600)
        self.assertEqual(mcp_server.handle_request({"jsonrpc": "2.0", "id": 5, "method": "no/such"})["error"]["code"], -32601)
        self.assertEqual(
            mcp_server.handle_request({"jsonrpc": "2.0", "id": 6, "method": "tools/call",
                                       "params": {"name": "no_such_tool", "arguments": {}}})["error"]["code"],
            -32602,
        )
        self.assertEqual(
            mcp_server.handle_request({"jsonrpc": "2.0", "id": 7, "method": "tools/call",
                                       "params": {"name": "board_take", "arguments": {"session": "A-0", "bogus": 1}}})["error"]["code"],
            -32602,
        )

    def test_pipe_orchestration_and_worker_telemetry_tools_end_to_end(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tasks_db = root / "tasks.db"
            tactical_db = root / "board.db"
            proj = root / "demo-repo"
            proj.mkdir()
            hop = root / "hop"
            hop.write_text(
                "#!/bin/sh\n"
                f'echo \'[{{"scope":"personal","name":"demo-repo","path":"{proj}","available":true,"jump_root":false}}]\'\n',
                encoding="utf-8",
            )
            hop.chmod(0o755)
            journal = root / "claude.jsonl"
            journal.write_text("", encoding="utf-8")

            with closing(pipes.connect(tasks_db)) as db:
                pipe_id = pipes.create(db, "personal/demo-repo", "Sprint")["id"]

            def call(tool, arguments):
                with patch.dict(os.environ, {"AI_BOARD_HOP": str(hop)}):
                    return mcp_server.handle_request(
                        {"jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": {"name": tool, "arguments": arguments}},
                        tasks_db=tasks_db,
                        tactical_db=tactical_db,
                    )

            # 1. Bind orchestrator and worker over MCP
            orch = self._decode_tool(call("board_bind", {
                "pipe": pipe_id, "role": "orchestrator", "vendor": "Claude", "session_name": "Orch",
            }))
            worker = self._decode_tool(call("board_bind", {
                "pipe": pipe_id, "role": "worker", "checkout": str(proj),
                "vendor": "Claude", "session_name": "Worker1", "session_id": "mcp-w1", "journal": str(journal),
            }))
            self.assertTrue(orch["session"].startswith("A-"))
            self.assertTrue(worker["member_id"].startswith("M-"))

            # 2. Assign draft task with idempotency key, edit it, release to To Do
            assigned = self._decode_tool(call("board_assign", {
                "session": orch["session"], "pipe": "Sprint", "title": "Initial title",
                "body": "Draft body", "draft": True, "request": "req-1",
            }))
            # Replay same request returns same task ID
            replayed = self._decode_tool(call("board_assign", {
                "session": orch["session"], "pipe": "Sprint", "title": "Initial title",
                "body": "Draft body", "draft": True, "request": "req-1",
            }))
            self.assertEqual(assigned["id"], replayed["id"])
            task_id = assigned["id"]

            self._decode_tool(call("board_task_update", {
                "session": orch["session"], "action": "edit", "pipe": "Sprint",
                "task": task_id, "title": "Implement MCP", "body": "## Goal\nBuild stdio MCP.",
            }))
            self._decode_tool(call("board_task_update", {
                "session": orch["session"], "action": "set_readiness", "pipe": "Sprint",
                "task": task_id, "ready": True,
            }))

            # 3. Verify readback via pipes.overview (same store AI Board.app reads)
            with closing(pipes.connect(tasks_db, initialize=False)) as db:
                ov = pipes.overview(db, "personal/demo-repo", pipe_id)
            self.assertEqual(ov["detail"]["tasks"][0]["title"], "Implement MCP")
            self.assertEqual(ov["detail"]["tasks"][0]["status"], "queued")

            # 4. Worker claims & resumes task over MCP
            claimed = self._decode_tool(call("board_take", {"session": worker["session"]}))
            self.assertEqual(claimed["receipt"], f"{task_id}.1")
            resumed = self._decode_tool(call("board_resume", {"session": worker["session"]}))
            self.assertEqual(resumed["receipt"], f"{task_id}.1")

            # 5. Simulate live thoughts & hook pulse, read via board_worker_status & board_worker_thoughts
            with journal.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps({
                    "type": "assistant", "timestamp": "2026-12-10T18:30:01Z",
                    "message": {"content": [{"type": "thinking", "thinking": "Implementing JSON-RPC framing."}]},
                }) + "\n")
            worker_telemetry.pulse(tasks_db, session_id="mcp-w1", event="pre_tool", tool="Bash(make check)", call_id="m1")

            w_status = self._decode_tool(call("board_worker_status", {
                "session": orch["session"], "target": worker["member_id"],
            }))
            self.assertEqual(w_status["verdict"], "BUSY")
            self.assertEqual(w_status["active_tool"], "Bash(make check)")
            self.assertNotIn("thoughts", w_status)

            w_thoughts = self._decode_tool(call("board_worker_thoughts", {
                "session": orch["session"], "target": str(task_id), "after": 0, "limit": 10,
            }))
            self.assertEqual([t["kind"] for t in w_thoughts["thoughts"]], ["thinking", "tool_start"])

            # 6. Worker reports progress & done --for-review, orchestrator reads reports & requests changes
            self._decode_tool(call("board_report", {
                "session": worker["session"], "receipt": f"{task_id}.1", "kind": "progress", "body": "Halfway done",
            }))
            self._decode_tool(call("board_report", {
                "session": worker["session"], "receipt": f"{task_id}.1", "kind": "done",
                "body": "Ready for review", "for_review": True,
            }))
            reports = self._decode_tool(call("board_reports", {
                "session": orch["session"], "pipe": "Sprint", "after": 0, "limit": 10,
            }))
            self.assertEqual(len(reports["reports"]), 2)
            self.assertEqual(len(reports["workers"]), 1)

            self._decode_tool(call("board_task_update", {
                "session": orch["session"], "action": "request_changes", "pipe": "Sprint",
                "task": task_id, "body": "Add protocol error tests too.",
            }))
            pipe_status = self._decode_tool(call("board_pipe_status", {
                "session": orch["session"], "pipe": "Sprint", "include_tasks": True,
            }))
            self.assertEqual(pipe_status["tasks"][0]["status"], "queued")

            # Delete a draft task cleanly
            extra = self._decode_tool(call("board_assign", {
                "session": orch["session"], "pipe": "Sprint", "title": "Temp draft", "body": "", "draft": True,
            }))
            deleted = self._decode_tool(call("board_task_update", {
                "session": orch["session"], "action": "delete", "pipe": "Sprint", "task": extra["id"],
            }))
            self.assertTrue(deleted["deleted"])

            # Tool domain error returns isError=True (not crash)
            bad = call("board_take", {"session": "A-0000000000000000"})
            self.assertTrue(bad["result"]["isError"])

    def test_tactical_board_tools_overview_and_upsert(self):
        with tempfile.TemporaryDirectory() as tmp:
            tasks_db = Path(tmp) / "tasks.db"
            tactical_db = Path(tmp) / "board.db"

            def call(tool, arguments):
                return mcp_server.handle_request(
                    {"jsonrpc": "2.0", "id": 20, "method": "tools/call", "params": {"name": tool, "arguments": arguments}},
                    tasks_db=tasks_db,
                    tactical_db=tactical_db,
                )

            added = self._decode_tool(call("board_tactical_upsert", {
                "action": "add", "title": "Ship MCP server", "project": "ai-board",
                "status": "in_progress", "priority": 1, "owner": "codex",
                "next": ["Run stdio smoke test"],
            }))
            item_id = added["id"]
            self.assertEqual(item_id, "B-01")

            self._decode_tool(call("board_tactical_upsert", {
                "action": "set", "id": item_id, "evidence": ["Unit tests pass"],
            }))
            overview = self._decode_tool(call("board_tactical_overview", {"project": "ai-board"}))
            self.assertIn("B-01", overview["text"])
            self.assertIn("Ship MCP", overview["text"])

            detail = self._decode_tool(call("board_tactical_overview", {"id": item_id}))
            self.assertEqual(detail["item"]["title"], "Ship MCP server")
            self.assertEqual(detail["item"]["done_notes"], ["Unit tests pass"])

            done = self._decode_tool(call("board_tactical_upsert", {
                "action": "done", "id": item_id, "verified": True, "evidence": ["Smoke test verified"],
            }))
            self.assertEqual(done["item"]["status"], "verified")

            archived = self._decode_tool(call("board_tactical_upsert", {
                "action": "archive", "ids": [item_id],
            }))
            self.assertEqual(archived["archived"], [item_id])

    def test_stdio_loop_framing_and_eof_exit(self):
        frames = "\n".join([
            json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05"}}),
            json.dumps({"jsonrpc": "2.0", "method": "notifications/initialized"}),
            json.dumps({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}}),
        ]) + "\n"
        in_stream = io.BytesIO(frames.encode("utf-8"))
        out_stream = io.StringIO()
        err_stream = io.StringIO()
        with tempfile.TemporaryDirectory() as tmp:
            code = mcp_server.serve_stdio(
                tasks_db=Path(tmp) / "tasks.db",
                tactical_db=Path(tmp) / "board.db",
                stdin=in_stream,
                stdout=out_stream,
                stderr=err_stream,
            )
        self.assertEqual(code, 0)
        self.assertEqual(err_stream.getvalue(), "")
        lines = out_stream.getvalue().splitlines()
        self.assertEqual(len(lines), 2)
        first, second = json.loads(lines[0]), json.loads(lines[1])
        self.assertEqual(first["id"], 1)
        self.assertEqual(second["id"], 2)
        self.assertEqual(len(second["result"]["tools"]), 12)


if __name__ == "__main__":
    unittest.main()

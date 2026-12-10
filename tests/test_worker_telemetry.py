"""Tests for live worker visibility, journal tail ingestion, and fast-path pulses."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from datetime import datetime, timedelta, timezone
import io
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import time
import unittest
from unittest.mock import patch

from aiboard import cli, domain, pipes, store, worker_telemetry


V022_MEMBER_SCHEMA = (
    pipes.SCHEMA[0],
    pipes.TASK_SCHEMA.format(table="pipe_tasks"),
    *pipes.TASK_OBJECTS,
    next(sql for sql in pipes.SCHEMA if sql.startswith("CREATE TABLE pipe_reports")),
    """CREATE TABLE IF NOT EXISTS pipe_members (
        id TEXT PRIMARY KEY NOT NULL, pipe_id TEXT NOT NULL REFERENCES pipes(id),
        vendor TEXT NOT NULL COLLATE NOCASE, session_name TEXT NOT NULL, session_id TEXT NOT NULL,
        attached_at TEXT NOT NULL, detached_at TEXT, wait_id TEXT, waiting_until TEXT)""",
    """CREATE UNIQUE INDEX IF NOT EXISTS active_pipe_session
       ON pipe_members(pipe_id, vendor, session_id) WHERE detached_at IS NULL""",
)


class WorkerTelemetryTests(unittest.TestCase):
    def _run_cli(self, *argv, env=None):
        stdout, stderr = io.StringIO(), io.StringIO()
        merged = dict(os.environ)
        if env:
            merged.update(env)
        with patch.dict(os.environ, merged, clear=True):
            with patch("sys.stdout", stdout), patch("sys.stderr", stderr):
                code = cli.main(list(argv))
        return code, stdout.getvalue(), stderr.getvalue()

    def test_v022_migration_preserves_rows_and_foreign_keys(self):
        with tempfile.TemporaryDirectory() as tmp:
            db_path = Path(tmp) / "v022.db"
            with closing(store.connect_database(db_path, Path(tmp), pipes.APPLICATION_ID, V022_MEMBER_SCHEMA)) as db:
                pipe = pipes.create(db, "personal/demo", "Backend")["id"]
                member = pipes.attach_member(db, pipes.invite(db, pipe), "Claude", "W1", "sess-v022")
                task = pipes.enqueue(db, pipe, "Migrate cleanly", "Body")["id"]
                pipes.claim(db, member, 0)
                pipes.report(db, member, task, 1, "progress", "Halfway")
                self.assertFalse(worker_telemetry.has_telemetry_schema(db))

            # Trigger migration through pulse
            res = worker_telemetry.pulse(db_path, session_id="sess-v022", event="pre_tool", tool="Bash(pytest)")
            self.assertTrue(res["matched"])
            self.assertEqual(res["live_state"], "running_tool")

            with closing(pipes.connect(db_path, initialize=False)) as db:
                self.assertTrue(worker_telemetry.has_telemetry_schema(db))
                self.assertIsNone(db.execute("PRAGMA foreign_key_check").fetchone())
                self.assertEqual(db.execute("SELECT COUNT(*) FROM pipes").fetchone()[0], 1)
                self.assertEqual(db.execute("SELECT COUNT(*) FROM pipe_tasks").fetchone()[0], 1)
                self.assertEqual(db.execute("SELECT COUNT(*) FROM pipe_reports").fetchone()[0], 1)
                self.assertEqual(db.execute("SELECT COUNT(*) FROM worker_thoughts").fetchone()[0], 1)

    def test_incremental_pulse_lifecycle_dedupe_cap_clip_and_cursor(self):
        with tempfile.TemporaryDirectory() as tmp:
            db_path = Path(tmp) / "tasks.db"
            journal = Path(tmp) / "claude-sess.jsonl"
            journal.write_text("", encoding="utf-8")
            with closing(pipes.connect(db_path)) as db:
                pipe = pipes.create(db, "personal/demo", "Core")["id"]
                member = pipes.attach_member(db, pipes.invite(db, pipe), "Claude", "Worker", "claude-live-1")
                task = pipes.enqueue(db, pipe, "Build telemetry", "Brief")["id"]
                pipes.claim(db, member, 0)

            # Step 1: thinking written to journal + PreToolUse
            with journal.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps({
                    "type": "assistant",
                    "timestamp": "2026-12-10T18:00:01Z",
                    "message": {
                        "content": [
                            {"type": "thinking", "thinking": "Inspecting schema migration safety first."},
                        ],
                    },
                }) + "\n")

            long_tool = "Bash(" + ("x" * 200) + ")"
            r1 = worker_telemetry.pulse(
                db_path, session_id="claude-live-1", event="pre_tool", tool=long_tool, journal=str(journal), call_id="c1"
            )
            self.assertTrue(r1["matched"])
            self.assertEqual(r1["live_state"], "running_tool")
            self.assertLessEqual(len(r1["active_tool"]), domain.MAX_ACTIVE_TOOL_CHARS)

            # Duplicate replay with same call_id must not insert duplicate thought
            r1_dup = worker_telemetry.pulse(
                db_path, session_id="claude-live-1", event="pre_tool", tool=long_tool, journal=str(journal), call_id="c1"
            )
            self.assertEqual(r1_dup["inserted"], 0)

            with closing(pipes.connect(db_path, initialize=False)) as db:
                p1 = worker_telemetry.peek(db, member, after=0, limit=10)
            self.assertEqual(p1["verdict"], "BUSY")
            self.assertEqual(p1["live_state"], "running_tool")
            self.assertEqual(p1["task_id"], task)
            self.assertEqual([t["kind"] for t in p1["thoughts"]], ["thinking", "tool_start"])
            cursor1 = p1["latest_cursor"]

            # Step 2: tool_result with HUGE_STDOUT canary + PostToolUse
            canary = "HUGE_STDOUT_CANARY_99999 " * 500
            with journal.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps({
                    "type": "user",
                    "timestamp": "2026-12-10T18:00:05Z",
                    "message": {
                        "content": [
                            {"type": "tool_result", "tool_use_id": "c1", "content": canary, "is_error": False},
                        ],
                    },
                }) + "\n")
            worker_telemetry.pulse(
                db_path, session_id="claude-live-1", event="post_tool", tool="Bash(pytest)", status="ok", call_id="c1"
            )

            with closing(pipes.connect(db_path, initialize=False)) as db:
                p2 = worker_telemetry.peek(db, str(task), after=cursor1, limit=10)
            self.assertEqual(p2["verdict"], "BUSY")
            self.assertEqual(p2["live_state"], "thinking")
            self.assertIsNone(p2["active_tool"])
            self.assertTrue(all(t["id"] > cursor1 for t in p2["thoughts"]))
            self.assertTrue(all("HUGE_STDOUT_CANARY" not in t["summary"] for t in p2["thoughts"]))
            cursor2 = p2["latest_cursor"]

            # Step 3: final assistant note (over 400 chars to verify clip) + Stop
            long_note = "Finished verifying everything. " * 40
            with journal.open("a", encoding="utf-8") as fh:
                fh.write(json.dumps({
                    "type": "assistant",
                    "timestamp": "2026-12-10T18:00:10Z",
                    "message": {
                        "stop_reason": "end_turn",
                        "content": [{"type": "text", "text": long_note}],
                    },
                }) + "\n")
            worker_telemetry.pulse(db_path, session_id="claude-live-1", event="stop")

            with closing(pipes.connect(db_path, initialize=False)) as db:
                p3 = worker_telemetry.peek(db, "claude-live-1", after=cursor2, limit=10)
            self.assertEqual(p3["verdict"], "IDLE")
            self.assertEqual(p3["live_state"], "idle")
            self.assertEqual(len(p3["thoughts"]), 1)
            self.assertEqual(p3["thoughts"][0]["kind"], "assistant_note")
            self.assertLessEqual(len(p3["thoughts"][0]["summary"]), domain.MAX_THOUGHT_SUMMARY_CHARS)

            # Verify zero canary anywhere in tasks.db
            with closing(pipes.connect(db_path, initialize=False)) as db:
                all_summaries = [r["summary"] for r in db.execute("SELECT summary FROM worker_thoughts")]
            self.assertTrue(all("HUGE_STDOUT_CANARY" not in s for s in all_summaries))

            # Step 4: rolling retention cap (100 entries max per member)
            for idx in range(115):
                worker_telemetry.pulse(
                    db_path, session_id="claude-live-1", event="pre_tool", tool=f"Bash(step-{idx})", call_id=f"cap-{idx}"
                )
            with closing(pipes.connect(db_path, initialize=False)) as db:
                count = db.execute("SELECT COUNT(*) FROM worker_thoughts WHERE member_id=?", (member,)).fetchone()[0]
            self.assertEqual(count, domain.MAX_THOUGHTS_PER_MEMBER)

    def test_non_board_fast_path_latency_and_no_db_creation(self):
        with tempfile.TemporaryDirectory() as tmp:
            missing_db = Path(tmp) / "does-not-exist.db"
            res = worker_telemetry.pulse(missing_db, session_id="unrelated-1", event="pre_tool", tool="Bash(ls)")
            self.assertEqual(res, {"matched": False})
            self.assertFalse(missing_db.exists())

            db_path = Path(tmp) / "tasks.db"
            with closing(pipes.connect(db_path)) as db:
                pipe = pipes.create(db, "personal/demo", "Core")["id"]
                pipes.attach_member(db, pipes.invite(db, pipe), "Codex", "W1", "bound-session")

            # Warm up once, then measure 25 non-board pulse calls (must be << 10ms avg)
            worker_telemetry.pulse(db_path, session_id="non-board-warmup", event="pre_tool", tool="Read(a.py)")
            start = time.perf_counter()
            for idx in range(25):
                out = worker_telemetry.pulse(db_path, session_id=f"non-board-{idx}", event="pre_tool", tool="Read(a.py)")
                self.assertEqual(out, {"matched": False})
            avg_ms = ((time.perf_counter() - start) / 25.0) * 1000.0
            self.assertLess(avg_ms, 10.0, f"non-board fast-path averaged {avg_ms:.2f}ms (expected < 10ms)")

            # Verify zero writes occurred to worker_thoughts
            with closing(pipes.connect(db_path, initialize=False)) as db:
                self.assertEqual(db.execute("SELECT COUNT(*) FROM worker_thoughts").fetchone()[0], 0)

    def test_all_five_client_journal_formats_busy_and_idle_and_truncation(self):
        canary = "HUGE_STDOUT_LEAK_TOKEN_XYZ"
        now = datetime(2026, 12, 10, 18, 5, 0, tzinfo=timezone.utc)
        cases = {
            "claude": (
                [
                    {"type": "assistant", "timestamp": "2026-12-10T18:04:50Z", "message": {"content": [
                        {"type": "thinking", "thinking": "Claude reasoning step"},
                        {"type": "tool_use", "id": "tu-1", "name": "Bash", "input": {"command": "pytest"}},
                    ]}},
                ],
                [
                    {"type": "user", "timestamp": "2026-12-10T18:04:55Z", "message": {"content": [
                        {"type": "tool_result", "tool_use_id": "tu-1", "content": canary, "is_error": False},
                    ]}},
                    {"type": "assistant", "timestamp": "2026-12-10T18:04:58Z", "message": {
                        "stop_reason": "end_turn",
                        "content": [{"type": "text", "text": "Claude done"}],
                    }},
                ],
            ),
            "codex": (
                [
                    {"type": "event_msg", "timestamp": "2026-12-10T18:04:50Z", "payload": {"type": "task_started"}},
                    {"type": "response_item", "timestamp": "2026-12-10T18:04:51Z", "payload": {
                        "type": "reasoning", "summary": [{"text": "Codex reasoning step"}],
                    }},
                    {"type": "response_item", "timestamp": "2026-12-10T18:04:52Z", "payload": {
                        "type": "function_call", "call_id": "fc-1", "name": "exec_command", "arguments": '{"cmd":"make check"}',
                    }},
                ],
                [
                    {"type": "response_item", "timestamp": "2026-12-10T18:04:55Z", "payload": {
                        "type": "function_call_output", "call_id": "fc-1", "output": canary,
                    }},
                    {"type": "response_item", "timestamp": "2026-12-10T18:04:57Z", "payload": {
                        "type": "message", "role": "assistant", "content": [{"text": "Codex done"}],
                    }},
                    {"type": "event_msg", "timestamp": "2026-12-10T18:04:58Z", "payload": {"type": "task_complete"}},
                ],
            ),
            "kimi": (
                [
                    {"type": "turn.prompt", "timestamp": "2026-12-10T18:04:50Z"},
                    {"type": "context.append_loop_event", "timestamp": "2026-12-10T18:04:51Z", "event": {
                        "type": "content.part", "part": {"type": "think", "think": "Kimi reasoning step"},
                    }},
                    {"type": "context.append_loop_event", "timestamp": "2026-12-10T18:04:52Z", "event": {
                        "type": "tool.call", "id": "kt-1", "name": "Shell", "arguments": {"command": "pytest"},
                    }},
                ],
                [
                    {"type": "context.append_loop_event", "timestamp": "2026-12-10T18:04:55Z", "event": {
                        "type": "tool.result", "toolCallId": "kt-1", "output": canary,
                    }},
                    {"type": "context.append_loop_event", "timestamp": "2026-12-10T18:04:57Z", "event": {
                        "type": "content.part", "part": {"type": "text", "text": "Kimi done"},
                    }},
                    {"type": "turn.ended", "timestamp": "2026-12-10T18:04:58Z"},
                ],
            ),
            "qwen": (
                [
                    {"role": "assistant", "timestamp": "2026-12-10T18:04:51Z", "content": [
                        {"type": "thinking", "thinking": "Qwen reasoning step"},
                        {"type": "tool_use", "id": "qt-1", "name": "run_shell_command", "input": {"command": "pytest"}},
                    ]},
                ],
                [
                    {"role": "user", "timestamp": "2026-12-10T18:04:55Z", "content": [
                        {"type": "tool_result", "tool_use_id": "qt-1", "content": canary},
                    ]},
                    {"role": "assistant", "timestamp": "2026-12-10T18:04:58Z", "content": "Qwen done"},
                ],
            ),
            "antigravity": (
                [
                    {"type": "USER_INPUT", "timestamp": "2026-12-10T18:04:50Z"},
                    {"type": "PLANNER_RESPONSE", "step_index": 1, "timestamp": "2026-12-10T18:04:51Z",
                     "thinking": "Antigravity reasoning step",
                     "tool_calls": [{"name": "run_command", "args": {"CommandLine": "make check"}}]},
                ],
                [
                    {"type": "GENERIC", "timestamp": "2026-12-10T18:04:55Z", "content": canary},
                    {"type": "PLANNER_RESPONSE", "step_index": 2, "timestamp": "2026-12-10T18:04:58Z",
                     "status": "DONE", "content": "Antigravity done"},
                ],
            ),
        }

        with tempfile.TemporaryDirectory() as tmp:
            db_path = Path(tmp) / "tasks.db"
            with closing(pipes.connect(db_path)) as db:
                pipe = pipes.create(db, "personal/demo", "MultiClient")["id"]
                inv = pipes.invite(db, pipe)
                for client, (busy_lines, idle_lines) in cases.items():
                    jpath = Path(tmp) / f"{client}.jsonl"
                    jpath.write_text("\n".join(json.dumps(x) for x in busy_lines) + "\n", encoding="utf-8")
                    member = pipes.attach_member(db, inv, client.title(), f"{client}-w", f"sid-{client}")
                    worker_telemetry.attach_journal_path(db, member, f"sid-{client}", client, explicit_journal=str(jpath))

                    busy_view = worker_telemetry.peek(db, member, after=0, limit=10, now=now)
                    self.assertEqual(busy_view["verdict"], "BUSY", f"{client} should be BUSY")
                    self.assertEqual(busy_view["live_state"], "running_tool", f"{client} live_state")
                    self.assertTrue(any(t["kind"] == "thinking" for t in busy_view["thoughts"]), f"{client} thinking")
                    cursor = busy_view["latest_cursor"]

                    # Append idle completion lines; offset advances without re-reading earlier bytes
                    with jpath.open("a", encoding="utf-8") as fh:
                        for item in idle_lines:
                            fh.write(json.dumps(item) + "\n")
                    idle_view = worker_telemetry.peek(db, member, after=cursor, limit=10, now=now)
                    self.assertEqual(idle_view["verdict"], "IDLE", f"{client} should be IDLE")
                    self.assertEqual(idle_view["live_state"], "idle", f"{client} live_state")
                    self.assertTrue(any(t["kind"] == "assistant_note" for t in idle_view["thoughts"]), f"{client} note")
                    self.assertTrue(all(canary not in t["summary"] for t in idle_view["thoughts"]), f"{client} leaked stdout!")

                # File truncation recovery test
                trunc_path = Path(tmp) / "claude.jsonl"
                trunc_path.write_text(
                    json.dumps({"type": "assistant", "timestamp": "2026-12-10T18:05:01Z",
                                "message": {"content": [{"type": "thinking", "thinking": "After rotation"}]}}) + "\n",
                    encoding="utf-8",
                )
                rotated = worker_telemetry.peek(db, "sid-claude", after=0, limit=25, now=now + timedelta(seconds=2))
                self.assertTrue(any("After rotation" in t["summary"] for t in rotated["thoughts"]))

    def test_cli_pulse_peek_status_reports_and_scope_enforcement(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            db_path = root / "tasks.db"
            proj_a = root / "proj-a"
            proj_b = root / "proj-b"
            proj_a.mkdir()
            proj_b.mkdir()
            hop = root / "hop"
            hop.write_text(
                "#!/bin/sh\n"
                f"cat <<'EOF'\n"
                f'[{{"scope":"personal","name":"proj-a","path":"{proj_a}","available":true,"jump_root":false}},'
                f'{{"scope":"personal","name":"proj-b","path":"{proj_b}","available":true,"jump_root":false}}]\n'
                "EOF\n",
                encoding="utf-8",
            )
            hop.chmod(0o755)
            env = {"AI_BOARD_HOP": str(hop)}

            with closing(pipes.connect(db_path)) as db:
                pipe_a = pipes.create(db, "personal/proj-a", "Main")["id"]
                pipe_b = pipes.create(db, "personal/proj-b", "Other")["id"]

            # Bind orchestrator to proj-a and workers to both pipes
            code, out, err = self._run_cli("--db", str(db_path), "agent", "bind", "--pipe", pipe_a,
                                           "--role", "orchestrator", "--vendor", "Claude", "--session-name", "Orch", env=env)
            self.assertEqual(code, 0, err)
            orch = json.loads(out)["session"]

            code, out, err = self._run_cli("--db", str(db_path), "agent", "bind", "--pipe", pipe_a,
                                           "--checkout", str(proj_a), "--vendor", "Codex", "--session-name", "W-A",
                                           "--session-id", "sid-a", env=env)
            self.assertEqual(code, 0, err)
            worker_a_bind = json.loads(out)

            code, out, err = self._run_cli("--db", str(db_path), "agent", "bind", "--pipe", pipe_b,
                                           "--checkout", str(proj_b), "--vendor", "Codex", "--session-name", "W-B",
                                           "--session-id", "sid-b", env=env)
            self.assertEqual(code, 0, err)
            worker_b_member = json.loads(out)["member_id"]

            # Pulse via CLI
            code, out, err = self._run_cli("--db", str(db_path), "agent", "pulse", "--session-id", "sid-a",
                                           "--event", "pre_tool", "--tool", "Bash(make check)", env=env)
            self.assertEqual(code, 0, err)
            self.assertTrue(json.loads(out)["matched"])

            # Orchestrator peek within scope succeeds
            code, out, err = self._run_cli("--db", str(db_path), "agent", "peek", orch, worker_a_bind["member_id"],
                                           "--after", "0", "--limit", "10", env=env)
            self.assertEqual(code, 0, err)
            peek_a = json.loads(out)
            self.assertEqual(peek_a["verdict"], "BUSY")
            self.assertEqual(peek_a["active_tool"], "Bash(make check)")

            # Orchestrator peek outside scope fails cleanly
            code, _, err = self._run_cli("--db", str(db_path), "agent", "peek", orch, worker_b_member, env=env)
            self.assertEqual(code, 1)
            self.assertIn("outside this agent binding", err)

            # Standalone operator peek works
            code, out, err = self._run_cli("--db", str(db_path), "agent", "peek", worker_b_member, env=env)
            self.assertEqual(code, 0, err)
            self.assertEqual(json.loads(out)["verdict"], "UNKNOWN")

            # agent status (orchestrator) & agent reports include live worker telemetry
            code, out, err = self._run_cli("--db", str(db_path), "agent", "status", orch, env=env)
            self.assertEqual(code, 0, err)
            orch_status = json.loads(out)
            self.assertEqual(orch_status[0]["workers"][0]["live_state"], "running_tool")
            self.assertEqual(orch_status[0]["workers"][0]["active_tool"], "Bash(make check)")

            code, out, err = self._run_cli("--db", str(db_path), "agent", "reports", orch, pipe_a, env=env)
            self.assertEqual(code, 0, err)
            reports_payload = json.loads(out)
            self.assertEqual(reports_payload["workers"][0]["live_state"], "running_tool")

            # agent status (worker) includes live fields
            code, out, err = self._run_cli("--db", str(db_path), "agent", "status", worker_a_bind["session"], env=env)
            self.assertEqual(code, 0, err)
            w_status = json.loads(out)
            self.assertEqual(w_status["live_state"], "running_tool")
            self.assertEqual(w_status["active_tool"], "Bash(make check)")

    def test_concurrent_pulse_and_peek_wal_stress(self):
        with tempfile.TemporaryDirectory() as tmp:
            db_path = Path(tmp) / "stress.db"
            with closing(pipes.connect(db_path)) as db:
                pipe = pipes.create(db, "personal/demo", "Stress")["id"]
                member = pipes.attach_member(db, pipes.invite(db, pipe), "Claude", "Worker", "stress-sid")

            def _worker(idx: int) -> None:
                if idx % 3 == 0:
                    with closing(pipes.connect(db_path, initialize=False)) as conn:
                        data = worker_telemetry.peek(conn, member, after=0, limit=10)
                        assert data["member_id"] == member
                else:
                    ev = "pre_tool" if idx % 2 == 0 else "post_tool"
                    worker_telemetry.pulse(db_path, session_id="stress-sid", event=ev, tool=f"Bash(job-{idx})", call_id=f"c-{idx}")

            with ThreadPoolExecutor(max_workers=6) as pool:
                list(pool.map(_worker, range(36)))

            with closing(pipes.connect(db_path, initialize=False)) as db:
                final = worker_telemetry.peek(db, member, after=0, limit=50)
            self.assertEqual(final["member_id"], member)
            self.assertGreater(len(final["thoughts"]), 0)


if __name__ == "__main__":
    unittest.main()

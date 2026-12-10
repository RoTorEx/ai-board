from contextlib import closing
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

from aiboard import pipes, store, worker_telemetry


ROOT = Path(__file__).resolve().parents[1]
PROJECT = "personal/reader-test"


@unittest.skipUnless(sys.platform == "darwin" and shutil.which("swiftc"), "requires macOS Swift")
class BoardReaderTests(unittest.TestCase):
    def test_native_pages_refresh_after_external_writes_and_read_legacy_database(self):
        with tempfile.TemporaryDirectory() as temporary:
            folder = Path(temporary)
            database, legacy = folder / "pipes.db", folder / "legacy.db"
            with closing(pipes.connect(database)) as db:
                pipe = pipes.create(db, PROJECT, "Native")["id"]
                worker = pipes.attach_member(db, pipes.invite(db, pipe), "Codex", "Reader", "fixture")
                pipes.enqueue(db, pipe, "Draft", "Draft brief", draft=True)
                task = pipes.enqueue(db, pipe, "Active", "## Active brief")["id"]
                pipes.claim(db, worker, 0)
                for i in range(1, 4):
                    pipes.report(db, worker, task, 1, "progress", f"Report {i}")
                db.execute("INSERT INTO pipe_tasks(pipe_id,title,body,status,queued_at) VALUES (?,?,?,?,?)",
                           (pipe, "Newer archive", "Archived brief", "done", store.utcstamp()))
                db.execute("UPDATE pipe_members SET waiting_until='2030-01-01T00:00:00.000000+00:00'")
                db.execute("CREATE TABLE IF NOT EXISTS agent_bindings (session TEXT PRIMARY KEY NOT NULL, scope TEXT NOT NULL)")
                db.execute(
                    "INSERT INTO agent_bindings VALUES (?,?)",
                    ("A-0123456789abcdef",
                     f'{{"project":"{PROJECT}","pipe":"{pipe}","role":"orchestrator","vendor":"Claude","session_name":"Lead","session_id":"lead-1","author":"Claude (Lead) | lead-1"}}'),
                )
            worker_telemetry.pulse(database, session_id="fixture", event="pre_tool", tool="Bash(pytest -q)")
            worker_telemetry.pulse(database, session_id="fixture", event="post_tool", tool="Bash(pytest -q)", status="ok")
            worker_telemetry.pulse(database, session_id="fixture", event="pre_tool", tool="Bash(make check)")

            schema = (
                pipes.SCHEMA[0],
                """CREATE TABLE pipe_tasks (id INTEGER PRIMARY KEY, pipe_id TEXT NOT NULL REFERENCES pipes(id),
                   title TEXT NOT NULL, body TEXT NOT NULL, status TEXT NOT NULL,
                   attempt INTEGER NOT NULL DEFAULT 0, queued_at TEXT NOT NULL, claimed_at TEXT)""",
                next(sql for sql in pipes.SCHEMA if sql.startswith("CREATE TABLE pipe_reports")),
            )
            with closing(store.connect_database(legacy, folder, pipes.APPLICATION_ID, schema)) as db:
                legacy_pipe = pipes.create(db, PROJECT, "Legacy")["id"]
                db.execute("INSERT INTO pipe_tasks(pipe_id,title,body,status,queued_at) VALUES (?,?,?,?,?)",
                           (legacy_pipe, "Legacy", "Original brief", "queued", store.utcstamp()))

            executable = folder / "reader-checks"
            build = subprocess.run(
                ["swiftc", "-j", "1", ROOT / "desktop/BoardDomain.swift", ROOT / "desktop/BoardClient.swift",
                 ROOT / "desktop/BoardReader.swift", ROOT / "tests/BoardReaderChecks.swift", "-lsqlite3", "-o", executable],
                capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(build.returncode, 0, build.stderr)
            check = subprocess.run(
                [executable, database, pipe, legacy, legacy_pipe, str(task)],
                capture_output=True, text=True, timeout=15,
            )
            self.assertEqual(check.returncode, 0, check.stderr)

import os
from pathlib import Path
import sqlite3
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from contextlib import closing
from datetime import datetime, timezone
from unittest.mock import patch

from aiboard import store, views
from aiboard.layout import width


CLI = Path(__file__).resolve().parents[1] / "ai-board"


class BoardTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.path = self.root / "private" / "board.db"
        self.env = dict(os.environ, AI_BOARD_DB=str(self.path), AI_BOARD_ACTOR="Fixture operator")

    def command(self, *args, ok=True):
        result = subprocess.run([sys.executable, str(CLI), *args], env=self.env,
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode == 0, ok, (args, result.stderr, result.stdout))
        return result.stdout.strip() if ok else result.stderr

    def add(self, key, title, *args):
        return self.command("add", title, "--id", key, "--project", "work", *args)

    def test_empty_storage_permissions_and_overrides(self):
        self.assertIn("No items need user.", self.command())
        self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(self.path.parent.stat().st_mode), 0o700)
        with closing(store.connect(self.path)) as db:
            self.assertEqual(db.execute("PRAGMA journal_mode").fetchone()[0], "wal")
            self.assertEqual(db.execute("PRAGMA busy_timeout").fetchone()[0], 5000)
            self.assertEqual(db.execute("PRAGMA foreign_keys").fetchone()[0], 1)
        del self.env["AI_BOARD_ACTOR"]
        self.add("REF-1", "Original")
        self.assertIn("user · add · REF-1", self.command("log"))
        with closing(store.connect(self.path)) as db:
            self.assertEqual(store.get(db, "REF-1")["owner"], "user")
        other = self.root / "elsewhere.db"
        self.assertIn("No active projects.", self.command("list", "--db", str(other)))
        self.assertNotIn("Original", self.command("work", "--db", str(other)))
        foreign = self.root / "foreign.db"
        with closing(sqlite3.connect(foreign)) as db:
            db.execute("CREATE TABLE unrelated(n)")
        self.assertIn("different SQLite", self.command("--db", str(foreign), ok=False))

    def test_existing_database_keeps_user_attention_and_history(self):
        legacy_schema = (store.SCHEMA[0].replace("DEFAULT 'user'", "DEFAULT 'Previous Owner'"), *store.SCHEMA[1:])
        with patch.object(store, "SCHEMA", legacy_schema), closing(store.connect(self.path)):
            pass
        self.command("add", "Existing item", "--id", "OLD", "--status", "recheck",
                     "--owner", "Previous Owner", "--actor", "Previous Owner")

        self.add("NEW", "New item", "--status", "ready")
        focus = self.command()
        self.assertIn("OLD", focus)
        self.assertIn("NEW", focus)
        pulse_row = next(line for line in focus.split("PROJECTS PULSE")[1].splitlines() if "inbox" in line)
        self.assertEqual(pulse_row.split("│")[-3].strip(), "0")
        self.assertIn("Previous Owner · add · OLD", self.command("log"))
        with closing(store.connect(self.path)) as db:
            self.assertEqual(store.get(db, "OLD")["owner"], "Previous Owner")
            self.assertEqual(store.get(db, "NEW")["owner"], "user")

    def test_hierarchy_and_rollups(self):
        self.add("R", "Release", "--level", "business")
        self.add("F", "Ledger", "--parent", "R", "--status", "in_progress", "--owner", "Codex")
        self.add("T1", "On device", "--level", "task", "--parent", "F", "--status", "verified",
                 "--evidence", "Seen on device", "--next", "Record result")
        self.add("T2", "On remote", "--level", "task", "--parent", "F", "--status", "ready",
                 "--milestones", "3/4")
        self.command("add", "Docs", "--id", "X", "--project", "other", "--parent", "R", "--status", "done")
        self.assertIn("1/2", self.command("business"))
        self.assertEqual(self.command("business"), self.command("--zoom", "business"))
        self.assertIn("1/2", self.command("work"))
        self.assertNotIn("On device", self.command("work"))
        self.assertIn("On device", self.command("show", "F"))
        self.assertIn("1/2", self.command("show", "T1"))
        self.assertIn("3/4", self.command("show", "T2"))
        self.command("set", "T2", "--milestones", "auto")
        self.assertIn("0/0", self.command("show", "T2"))
        self.command("set", "F", "--parent", "T1", ok=False)
        self.command("set", "X", "--level", "task", "--parent", "X", ok=False)
        self.command("set", "F", "--project", "other", ok=False)
        self.command("set", "R", "--level", "task", ok=False)
        self.assertIn("1/2", self.command("show", "R"))
        self.command("archive", "T1")
        self.assertIn("1/2", self.command("show", "F"))
        self.assertIn("Archived children: 1", self.command("show", "F"))
        self.assertIn("1/2", self.command())
        self.command("done", "F")
        self.assertIn("2/2", self.command("business"))

    def test_status_order_focus_cap_archive_and_event_filters(self):
        for status in reversed(store.STATUSES):
            self.add("I-" + status, status + " title", "--status", status, "--owner", "Agent")
        view = self.command("list", "--project", "work", "--zoom", "features")
        self.assertEqual(view, self.command("work"))
        positions = [view.index(label) for label in store.STATUSES.values()]
        self.assertEqual(positions, sorted(positions))
        for idx in range(4):
            self.add(f"A-{idx}", f"Ask {idx}", "--owner", "user", "--status", "recheck")
        focus = self.command()
        top = focus.split("PROJECTS PULSE")[0]
        self.assertIn("2 more", top)
        self.assertIn("A-3", self.command("--all"))
        self.assertNotIn("Ready", top)
        self.assertNotIn("Planned", top)
        self.assertNotIn("Verified", top)
        self.assertIn("Done today: 2", focus)
        self.assertIn("Changed last 1h: 13", focus)
        with closing(store.connect(self.path)) as db:
            # Move one receipt outside the requested period at insert time.
            with store.transaction(db, write=True):
                store.record(db, "I-done", "system", "old receipt", "historical", "2000-01-01T00:00:00.000000+00:00")
                db.execute("UPDATE items SET completed_at='2000-01-01T00:00:00.000000+00:00' WHERE id='I-done'")
        self.command("archive", "--before", "1d", "--project", "work")
        self.assertNotIn("I-done", self.command("work"))
        self.assertIn("Archived: 1", self.command("work"))
        self.assertIn("historical", self.command("log"))
        self.assertNotIn("historical", self.command("log", "--since", "1h"))
        self.assertEqual(self.command("log", "--project", "absent"), "No events.")
        self.command("archive", "A-1", "missing", ok=False)
        self.assertIn("A-1", self.command("work"))
        self.assertIn("CET", views.local_time("2026-12-01T23:10:00+00:00"))
        self.assertIn("CEST", views.local_time("2026-06-01T23:10:00+00:00"))
        self.assertEqual(store.cutoff("1h", datetime(2026, 12, 2, 0, 30, tzinfo=timezone.utc)),
                         "2026-12-01T23:30:00.000000+00:00")

    def test_pickup_updates_and_append_only_log(self):
        self.add("T", "Take this", "--status", "ready", "--owner", "Codex", "--priority", "1",
                 "--ref", "EX-1", "--brief-path", "/brief.txt", "--target", "candidate 4", "--session-id", "work-7")
        self.assertIn("/brief.txt", self.command("next", "--owner", "codex", "--project", "work"))
        self.assertIn("EX-1", self.command("next", "--owner", "Codex"))
        self.assertIn("No ready", self.command("next", "--owner", "user"))
        self.command("set", "T", "--next", "Old step")
        self.command("set", "T", "--clear-next", "--next", "Recheck the device", "--actor", "Opus")
        self.command("done", "T", "--evidence", "Verified candidate 4")
        with closing(store.connect(self.path)) as db:
            first = store.get(db, "T")["completed_at"]
        self.command("--actor", "Reviewer", "done", "T", "--verified")
        self.assertIn("Reviewer", self.command("log", "--since", "1h"))
        self.assertIn("work-7", self.command("show", "T"))
        with closing(store.connect(self.path)) as db:
            self.assertEqual(store.get(db, "T")["completed_at"], first)
            self.assertEqual(store.get(db, "T")["next_notes"], ["Recheck the device"])
            for sql in ("UPDATE events SET summary='x'", "DELETE FROM events"):
                with self.assertRaises(sqlite3.IntegrityError):
                    db.execute(sql)
        self.command("set", "T", "--status", "recheck")
        self.assertIn("Done today: 0", self.command())

    def test_export_lifecycle_collision_and_failure_recovery(self):
        self.add("A", "Original")
        out = self.root / "live.txt"
        self.command("export", "add", "weekly", "--out", str(out), "--project", "work")
        self.assertIn("weekly", self.command("export", "list"))
        with out.open() as old:
            self.command("set", "A", "--title", "Current")
            self.assertIn("Original", old.read())
            self.assertIn("Current", out.read_text())
        self.assertEqual(out.read_text().strip(), self.command("work"))
        self.command("render", "--out", str(out), "--zoom", "business", ok=False)
        self.command("render", "--out", str(self.path), ok=False)
        self.command("export", "add", "malformed", "--id", "absent", "--out", str(self.root / "other"), ok=False)
        self.assertNotIn("malformed", self.command("export", "list"))
        blocked = self.root / "folder"
        blocked.mkdir()
        target = blocked / "also.txt"
        self.command("export", "add", "other", "--out", str(target))
        target.unlink()
        blocked.rmdir()
        message = self.command("set", "A", "--title", "Persisted", ok=False)
        self.assertIn("committed", message)
        self.assertIn("Persisted", self.command("show", "A"))
        self.assertIn("Persisted", out.read_text())
        blocked.mkdir()
        self.command("export", "refresh")
        self.assertTrue(target.is_file())
        self.command("export", "rm", "weekly")
        self.command("set", "A", "--title", "Another edit")
        self.assertIn("Persisted", out.read_text())
        markdown = self.command("render", "--md", "--project", "work")
        self.assertIn(chr(96) * 3 + "text", markdown)
        self.assertNotIn("\t", markdown)

    def test_quick_look_fallback_fonts_keep_every_project_border_on_grid(self):
        self.add("U", "界" * 10, "--status", "blocked", "--owner", "🙂",
                 "--evidence", "🙂" * 16, "--next", "界" * 18)
        lines = self.command("work").splitlines()
        top = next(line for line in lines if line.startswith("┌"))
        self.assertLessEqual(len(top), 117)
        expected = [i * 100 for i, char in enumerate(top) if char in "┌┬┐"]
        # An independent fractional-advance fixture reproduces the drift seen in
        # Quick Look. A plain count of terminal columns also passes for broken output.
        advance = {"界": 167, "🙂": 225, "🔴": 225}
        for line in lines:
            if not line.startswith("│"):
                continue
            x, borders = 0, []
            for char in line:
                if char == "│":
                    borders.append(x)
                if char == "\t":
                    x = (x // 800 + 1) * 800
                else:
                    x += advance.get(char, 100)
            self.assertEqual(borders, expected, line)

    def test_ten_parallel_cli_writers_and_live_export(self):
        def batch(arglists):
            processes = [subprocess.Popen([sys.executable, str(CLI), *args], env=self.env,
                                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) for args in arglists]
            results = []
            for process in processes:
                stdout, stderr = process.communicate(timeout=30)
                self.assertEqual((process.returncode, stderr), (0, ""))
                results.append(stdout.strip())
            return results

        # Writers race on a nonexistent database, including WAL/schema bootstrap and ID allocation.
        keys = batch([["add", f"Worker {i}", "--project", "work", "--owner", "Codex"] for i in range(10)])
        self.assertEqual(set(keys), {f"B-{n:02}" for n in range(1, 11)})
        target = self.root / "work.txt"
        self.command("export", "add", "work", "--out", str(target), "--project", "work")
        stop, errors, observed = threading.Event(), [], []

        def observe():
            while not stop.is_set():
                try:
                    snapshot = target.read_text()
                    lines = [line for line in snapshot.splitlines() if line.startswith(("┌", "│", "├", "└"))]
                    if not snapshot.endswith("📦 Archived: 0\n") or not lines or len({width(s) for s in lines}) != 1:
                        raise AssertionError("partial or misaligned export")
                    observed.append(True)
                except Exception as error:
                    errors.append(str(error))
                    return
                time.sleep(0.005)

        observer = threading.Thread(target=observe)
        observer.start()
        try:
            batch([["set", key, "--status", "in_progress", "--next", "Check target", "--actor", key] for key in keys])
            batch([["set", keys[0], "--evidence", f"receipt {n}"] for n in range(10)])
            batch([["done", key, "--verified", "--evidence", "Confirmed", "--actor", key] for key in keys])
            batch([["add", f"Mixed {n}", "--project", "work"] for n in range(3)] +
                  [["set", key, "--next", "Mixed handoff"] for key in keys[:3]] +
                  [["done", key, "--verified", "--evidence", "Mixed receipt"] for key in keys[3:7]])
        finally:
            stop.set()
            observer.join(10)
        self.assertTrue(observed)
        self.assertEqual(errors, [])
        self.assertEqual(target.read_text().strip(), self.command("work"))
        with closing(store.connect(self.path)) as db:
            self.assertEqual(db.execute("PRAGMA integrity_check").fetchone()[0], "ok")
            self.assertEqual(db.execute("PRAGMA foreign_key_check").fetchall(), [])
            self.assertEqual(db.execute("SELECT COUNT(*) FROM items WHERE status='verified'").fetchone()[0], 10)
            self.assertEqual(db.execute("SELECT COUNT(*) FROM items").fetchone()[0], 13)
            self.assertEqual(db.execute("SELECT COUNT(*) FROM events").fetchone()[0], 50)
            self.assertEqual(len(store.get(db, keys[0])["done_notes"]), 11)

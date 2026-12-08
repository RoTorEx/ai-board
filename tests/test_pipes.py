import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path

from aiboard import pipes
from aiboard.store import connect_database


CLI = Path(__file__).resolve().parents[1] / "ai-board"


class PipeTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.path = self.root / "pipes.db"
        self.env = dict(os.environ, AI_BOARD_PIPE_DB=str(self.path), AI_BOARD_DB=str(self.root / "board.db"))

    def command(self, *args, ok=True, stdin=None):
        command = [sys.executable, str(CLI), *map(str, args)]
        result = subprocess.run(command, env=self.env, input=stdin, capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode == 0, ok, (args, result.stderr, result.stdout))
        return result.stdout.strip() if ok else result.stderr

    def pipe(self, *args, stdin=None):
        return json.loads(self.command("pipe", *args, stdin=stdin))

    def worker(self, project="personal/fixture"):
        pipe = self.pipe("create", project, "Reviewer")["id"]
        worker = self.pipe("invite", pipe)["worker"]
        attached = self.command("pipe", "attach", worker)
        self.assertIn(pipe, attached)
        self.assertIn(project, attached)
        return pipe, worker

    def wait_until_registered(self):
        for _ in range(20):
            summary = self.pipe("list", "--project", "personal/fixture")["pipes"][0]
            if summary["waiting"]:
                return
            time.sleep(0.05)
        self.fail("worker did not register its wait")

    def test_waiting_worker_receives_late_work_and_orchestrator_reads_reports(self):
        pipe, worker = self.worker()
        foreign, foreign_worker = self.worker("work/fixture")
        first = self.pipe("enqueue", pipe, "Early", "--file", "-", stdin="Line one\nLine two\n")
        claimed = self.pipe("claim", worker)
        self.assertEqual(claimed["id"], first["id"])
        self.assertEqual(claimed["body"], "Line one\nLine two\n")
        self.assertIn("does not belong", self.command("pipe", "report", foreign_worker, claimed["id"], 1,
                                                       "done", "--text", "Wrong pipe", ok=False))
        self.pipe("report", worker, first["id"], claimed["attempt"], "done", "--text", "First evidence")
        previous = self.pipe("reports", pipe, "--limit", 1)

        with subprocess.Popen([sys.executable, str(CLI), "pipe", "claim", worker, "--wait", "5"],
                              env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as waiter:
            self.wait_until_registered()
            self.assertIn("already has a waiting claim", self.command("pipe", "claim", worker, ok=False))
            self.pipe("enqueue", foreign, "Other project", "--text", "Keep this task in its own pipe.")
            late = self.pipe("enqueue", pipe, "Late", "--text", "A task sent after the worker started waiting.")
            output, error = waiter.communicate(timeout=6)
            self.assertEqual(waiter.returncode, 0, error)
            claimed = json.loads(output)
        self.assertEqual(claimed["id"], late["id"])
        self.pipe("report", worker, late["id"], claimed["attempt"], "done", "--text", "Second evidence")
        new = self.pipe("reports", pipe, "--after", previous["cursor"])
        self.assertEqual([report["body"] for report in new["reports"]], ["Second evidence"])
        self.assertEqual(self.pipe("reports", foreign)["reports"], [])
        self.assertIsNone(self.pipe("claim", worker, "--wait", 0.1))
        self.assertFalse(self.pipe("list", "--project", "personal/fixture")["pipes"][0]["waiting"])

    def test_draft_upgrade_preserves_the_queue_and_waits_for_release(self):
        old_schema = list(pipes.SCHEMA)
        old_schema[1] = old_schema[1].replace("'draft',", "")
        connect_database(self.path, self.root, pipes.APPLICATION_ID, old_schema).close()
        pipe, worker = self.worker()
        completed = self.pipe("enqueue", pipe, "Prior task", "--text", "Produce evidence.")["id"]
        self.pipe("claim", worker)
        self.pipe("report", worker, completed, 1, "done", "--text", "Existing report")
        with closing(pipes.connect(self.path)) as db:
            ready = pipes.enqueue(db, pipe, "Existing assignment", "Existing brief", request="existing")
        before = self.pipe("list", "--selected", pipe)["detail"]

        draft = self.pipe("enqueue", pipe, "A work in progress", "--draft", "--text", "")["id"]
        after = self.pipe("list", "--selected", pipe)
        self.assertEqual(after["detail"]["tasks"][1:], before["tasks"])
        self.assertEqual(after["detail"]["reports"], before["reports"])
        self.assertEqual((after["pipes"][0]["drafts"], after["pipes"][0]["queued"]), (1, 1))
        with closing(pipes.connect(self.path)) as db:
            self.assertEqual(pipes.enqueue(db, pipe, "Existing assignment", "Existing brief", request="existing"), ready)
            self.assertIsNone(db.execute("PRAGMA foreign_key_check").fetchone())
        self.assertEqual(self.pipe("claim", worker)["id"], ready["id"])
        self.pipe("report", worker, ready["id"], 1, "done", "--text", "Existing assignment accepted")
        self.assertIsNone(self.pipe("claim", worker))
        self.assertIn("add instructions", self.command("pipe", "set-readiness", pipe, draft, "ready", ok=False))

        revision = self.pipe("list", "--selected", pipe)["detail_revision"]
        self.pipe("edit-draft", pipe, draft, "Ready after review", "--text", "Now finish the task.")
        changed = self.pipe("list", "--selected", pipe, "--known-detail", revision)
        self.assertEqual(changed["detail"]["tasks"][0]["body"], "Now finish the task.")
        with subprocess.Popen([sys.executable, CLI, "pipe", "claim", worker, "--wait", "5"],
                              env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as waiter:
            self.wait_until_registered()
            self.pipe("set-readiness", pipe, draft, "ready")
            output, error = waiter.communicate(timeout=6)
            self.assertEqual(waiter.returncode, 0, error)
            picked = json.loads(output)
        self.assertEqual((picked["id"], picked["attempt"], picked["title"]), (draft, 1, "Ready after review"))
        self.assertIn("unclaimed", self.command("pipe", "set-readiness", pipe, draft, "draft", ok=False))

    def test_claim_and_retry_fence_stale_attempts_across_processes(self):
        pipe, worker = self.worker()
        task = self.pipe("enqueue", pipe, "Readiness check", "--text", "Check the candidate")["id"]

        def claim():
            return subprocess.run([sys.executable, str(CLI), "pipe", "claim", worker],
                                  env=self.env, capture_output=True, text=True, timeout=10)

        with ThreadPoolExecutor(max_workers=2) as pool:
            outcomes = [pool.submit(claim) for _ in range(2)]
        self.assertEqual(sorted(job.result().returncode for job in outcomes), [0, 1])
        self.assertEqual(self.pipe("current", worker)["attempt"], 1)
        self.pipe("retry", pipe, task, 1)
        self.assertEqual(self.pipe("claim", worker)["attempt"], 2)
        self.assertIn("no longer blocked or running", self.command("pipe", "retry", pipe, task, 1, ok=False))
        self.assertEqual(self.pipe("current", worker)["attempt"], 2)
        self.assertIn("no longer running", self.command("pipe", "report", worker, task, 1, "done",
                                                          "--text", "Stale", ok=False))
        new = ("report", worker, task, 2, "done", "--text", "Verified")
        self.assertEqual(self.pipe(*new), self.pipe(*new))
        summary = self.pipe("list", "--project", "personal/fixture", "--selected", pipe)
        self.assertEqual(summary["detail"]["tasks"][0]["status"], "done")
        self.assertEqual(len(summary["detail"]["reports"]), 1)
        self.pipe("replace-worker", pipe)
        self.assertIn("unknown worker", self.command("pipe", "claim", worker, ok=False))

    def test_terminated_waiter_releases_its_registration(self):
        pipe, worker = self.worker()
        with subprocess.Popen([sys.executable, str(CLI), "pipe", "claim", worker, "--wait", "5"],
                              env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as waiter:
            self.wait_until_registered()
            waiter.terminate()
            _, error = waiter.communicate(timeout=5)
        self.assertEqual(waiter.returncode, 143, error)
        task = self.pipe("enqueue", pipe, "After stop", "--text", "Process after the wait is canceled.")
        self.assertEqual(self.pipe("claim", worker)["id"], task["id"])

    def test_snapshot_refresh_omits_unchanged_detail_and_includes_new_reports(self):
        pipe, worker = self.worker()
        task = self.pipe("enqueue", pipe, "Large brief", "--file", "-", stdin="Evidence input\n" * 10_000)["id"]
        self.pipe("claim", worker)
        latest = self.pipe("list", "--selected", pipe)
        same = self.pipe("list", "--selected", pipe, "--known-detail", latest["detail_revision"])
        self.assertIsNone(same["detail"])
        self.assertEqual(same["detail_revision"], latest["detail_revision"])
        self.pipe("report", worker, task, 1, "progress", "--text", "Keep working")
        changed = self.pipe("list", "--selected", pipe, "--known-detail", latest["detail_revision"])
        self.assertNotEqual(changed["detail_revision"], latest["detail_revision"])
        self.assertEqual(changed["detail"]["reports"][0]["body"], "Keep working")

    def test_hop_catalog_and_legacy_board_remain_usable(self):
        self.command("add", "Old item", "--project", "fixture")
        pipe, _ = self.worker("personal/offline")
        entries = [
            dict(name="available", scope="work", path=str(self.root), available=True, jump_root=False),
            dict(name="jump", scope="personal", path=str(self.root), available=True, jump_root=True),
            dict(name="hidden", scope="archive", path=str(self.root), available=True, jump_root=False),
        ]
        hop = self.root / "hop"
        hop.write_text("#!/bin/sh\ncat <<'JSON'\n" + json.dumps(entries) + "\nJSON\n")
        hop.chmod(0o700)
        catalog = self.pipe("projects", "--hop", hop)
        self.assertEqual([(project["id"], project["available"]) for project in catalog["projects"]],
                         [("personal/offline", False), ("work/available", True)])
        self.assertEqual(self.pipe("list", "--selected", pipe)["detail"]["id"], pipe)
        self.assertIn("unrecognized board database",
                      self.command("--db", self.env["AI_BOARD_DB"], "pipe", "list", ok=False))
        self.assertIn("unrecognized board database", self.command("--db", self.path, "list", ok=False))
        self.assertIn("Old item", self.command("fixture"))

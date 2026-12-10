from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor


CLI = Path(__file__).resolve().parents[1] / "ai-board"


class AgentCLITests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.db = self.root / "pipes.db"
        self.checkout = self.root / "project"
        self.other = self.root / "other"
        self.checkout.mkdir()
        self.other.mkdir()
        entries = [
            dict(name="lab", scope=scope, path=str(path), available=True, jump_root=False)
            for scope, path in (("personal", self.checkout), ("work", self.other))
        ]
        hop = self.root / "hop"
        hop.write_text("#!/bin/sh\ncat <<'JSON'\n" + json.dumps(entries) + "\nJSON\n")
        hop.chmod(0o700)
        self.env = dict(os.environ, AI_BOARD_HOP=str(hop))
        self.pipe = self.call("pipe", "create", "personal/lab", "Review")["id"]
        self.worker = self.call("pipe", "invite", self.pipe)["worker"]
        self.foreign_pipe = self.call("pipe", "create", "work/lab", "Review")["id"]

    def call(self, *args, cwd=None, error=None):
        result = subprocess.run([sys.executable, CLI, "--db", self.db, *map(str, args)],
                                cwd=cwd or self.checkout, env=self.env, capture_output=True, text=True, timeout=10)
        if error is not None:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stderr)
            return None
        self.assertEqual(result.returncode, 0, (args, result.stderr))
        return json.loads(result.stdout)

    def test_scoped_binding_and_request_replay(self):
        self.call("agent", "bind", "--project", "lab", error="ambiguous project")
        session = self.call("agent", "bind", "--project", "personal/lab")["session"]
        self.call("agent", "tasks", session, self.foreign_pipe, error="outside this agent binding")
        request = ("agent", "assign", session, "Review", "Inspect input", "--request", "review-1")
        first = self.call(*request, "--text", "Confirm the current candidate.")
        self.assertEqual(first, self.call(*request, "--text", "Confirm the current candidate."))
        self.call(*request, "--text", "Different text", error="already has different task text")
        self.assertEqual([task["id"] for task in self.call("agent", "tasks", session, "Review")["tasks"]],
                         [first["id"]])
        self.assertEqual(self.call("agent", "task", session, first["id"])["body"], "Confirm the current candidate.")
        foreign = self.call("pipe", "enqueue", self.foreign_pipe, "Outside", "--text", "Other project.")
        self.call("agent", "task", session, foreign["id"], error="outside this agent binding")

    def test_orchestrator_controls_drafts_before_worker_pickup(self):
        coordinator = self.call("agent", "bind", "--project", "personal/lab")["session"]
        worker = self.call("agent", "bind", "--worker", self.worker)["session"]
        request = ("agent", "assign", coordinator, "Review", "Draft review", "--request", "review-draft")
        task = self.call(*request, "--draft", "--text", "An unfinished brief.")["id"]
        self.assertEqual(self.call(*request, "--text", "An unfinished brief.")["id"], task)
        self.assertEqual(self.call("agent", "status", coordinator)[0]["drafts"], 1)
        self.assertEqual(self.call("agent", "status", worker)["state"], "idle")
        self.assertEqual(self.call("agent", "tasks", worker)["tasks"], [])
        self.call("agent", "task", worker, task, error="outside this agent binding")
        self.call("agent", "set-readiness", worker, "Review", task, "ready", error="requires a project orchestrator")
        self.call("agent", "edit-draft", coordinator, "Review", task, "Approved review",
                  "--text", "Run the checks.")
        self.call("agent", "set-readiness", coordinator, "Review", task, "ready")
        self.assertEqual(self.call("agent", "tasks", worker)["tasks"][0]["id"], task)
        self.call("agent", "set-readiness", coordinator, "Review", task, "draft")
        self.assertEqual(self.call("agent", "take", worker), {"state": "idle"})
        self.call("agent", "set-readiness", coordinator, "Review", task, "ready")
        taken = self.call("agent", "take", worker)
        self.assertEqual((taken["receipt"], taken["body"]), (f"{task}.1", "Run the checks."))

    def test_two_named_sessions_share_a_pipe_and_keep_independent_claims(self):
        classic = self.call("agent", "bind", "--worker", self.worker)["session"]
        queued = self.call("pipe", "enqueue", self.pipe, "Classic work", "--text", "Finish the prior work.")
        initial = self.call("agent", "take", classic)
        first_bind = ("agent", "bind", "--worker", self.worker, "--vendor", "Codex", "--session-name", "Tracker tests",
                      "--session-id", "codex-123")
        self.call(*first_bind, error="resolve the classic worker")
        self.call("agent", "report", classic, initial["receipt"], "done", "--text", "Classic report")
        first = self.call(*first_bind)["session"]
        second = self.call("agent", "bind", "--worker", self.worker, "--vendor", "Opus", "--session-name", "Tracker UI",
                           "--session-id", "opus-456")["session"]
        self.call("pipe", "attach", self.worker, error="named agent sessions")
        self.call("agent", "take", classic, error="attach this worker")

        coordinator = self.call("agent", "bind", "--project", "personal/lab", "--vendor", "Antigravity",
                                "--session-name", "Tracker planning", "--session-id", "plan-123")["session"]
        tasks = [self.call("agent", "assign", coordinator, "Review", title, "--text", "Run one check.")["id"]
                 for title in ("Worker task A", "Worker task B")]
        with ThreadPoolExecutor(max_workers=2) as pool:
            taken = list(pool.map(lambda handle: self.call("agent", "take", handle), (first, second)))
        self.assertEqual({entry["receipt"] for entry in taken}, {f"{task}.1" for task in tasks})
        self.assertEqual(self.call("agent", "resume", first), taken[0])
        self.call("agent", "report", second, taken[0]["receipt"], "done", "--text", "Wrong session",
                  error="another agent")

        snapshot = self.call("pipe", "list", "--selected", self.pipe)["detail"]
        ids = {member["label"]: member["id"] for member in snapshot["members"]}
        member = ids["Codex (Tracker tests) | codex-123"]
        task = int(taken[0]["receipt"].split(".")[0])
        self.call("agent", "detach-agent", coordinator, "Review", member, error="in-progress task")
        self.call("agent", "report", first, taken[0]["receipt"], "done", "--for-review", "--text", "Review evidence")
        detail = self.call("agent", "task", coordinator, task)
        self.assertEqual(detail["status"], "waiting_review")
        self.assertEqual(detail["agent"], "Codex (Tracker tests) | codex-123")
        self.assertEqual(detail["created_by"], "Antigravity (Tracker planning) | plan-123")
        self.assertEqual(self.call("agent", "status", first)["state"], "idle")
        self.assertEqual(self.call("agent", "status", second)["state"], "busy")
        self.call("agent", "set-status", coordinator, "Review", task, "review")
        self.call("agent", "set-status", coordinator, "Review", task, "done")
        self.call("agent", "detach-agent", coordinator, "Review", member)
        self.call(*first_bind)
        self.call("agent", "status", first, error="unknown worker reference")
        after = self.call("pipe", "list", "--selected", self.pipe)["detail"]
        self.assertEqual({(report["task_id"], report["body"]) for report in after["reports"]},
                         {(queued["id"], "Classic report"), (task, "Review evidence")})
        saved = self.call("agent", "task", coordinator, task)
        self.assertEqual((saved["agent"], saved["created_at"]), (detail["agent"], detail["created_at"]))

    def test_user_creation_time_stays_fixed_through_draft_edits_and_release(self):
        coordinator = self.call("agent", "bind", "--project", "personal/lab")["session"]
        task = self.call("pipe", "enqueue", self.pipe, "Operator draft", "--draft", "--text", "")["id"]
        before = self.call("agent", "task", coordinator, task)
        self.assertTrue(before["created_at"])
        self.assertEqual(before["created_by"], "User")
        self.call("agent", "edit-draft", coordinator, "Review", task, "Operator draft", "--text", "Verify the UI.")
        self.call("agent", "set-status", coordinator, "Review", task, "to-do")
        after = self.call("agent", "task", coordinator, task)
        self.assertEqual(after["created_at"], before["created_at"])
        self.assertEqual(after["status"], "queued")

    def test_worker_checkout_status_and_stale_receipt(self):
        self.call("agent", "bind", "--worker", self.worker, cwd=self.other, error="registered project checkout")
        session = self.call("agent", "bind", "--worker", self.worker)["session"]
        task = self.call("pipe", "enqueue", self.pipe, "Inspect result", "--text", "Return the evidence.")
        self.assertEqual(self.call("agent", "status", session)["state"], "ready")
        self.call("agent", "take", session, cwd=self.other, error="bound checkout")
        first = self.call("agent", "take", session)
        self.assertEqual(first["receipt"], f"{task['id']}.1")
        self.assertEqual(self.call("agent", "status", session)["state"], "busy")
        coordinator = self.call("agent", "bind", "--project", "personal/lab")["session"]
        self.call("agent", "retry", coordinator, "Review", first["receipt"])
        newer = self.call("agent", "take", session)
        self.call("agent", "report", session, first["receipt"], "done", "--text", "Stale", error="no longer running")
        self.call("agent", "take", session, error=f"agent resume {session}")
        self.assertEqual(self.call("agent", "resume", session), newer)
        wait = [sys.executable, CLI, "--db", self.db, "agent", "reports", coordinator, "Review", "--wait", "5"]
        with subprocess.Popen(wait, cwd=self.checkout, env=self.env, stdout=subprocess.PIPE, text=True) as reader:
            time.sleep(0.25)
            self.assertIsNone(reader.poll())
            self.call("agent", "report", session, newer["receipt"], "done", "--text", "Verified")
            output, _ = reader.communicate(timeout=6)
            self.assertEqual(reader.returncode, 0)
        self.assertEqual([report["body"] for report in json.loads(output)["reports"]], ["Verified"])
        self.assertEqual(self.call("agent", "status", session)["state"], "idle")

    def test_binding_from_empty_database_does_not_initialize_it(self):
        session = self.call("agent", "bind", "--project", "personal/lab")["session"]
        self.db.rename(self.root / "original.db")
        self.db.touch()
        self.call("agent", "status", session, error="no initialized pipe board")
        self.assertEqual(self.db.stat().st_size, 0)

    def test_worker_binding_is_atomic(self):
        with closing(sqlite3.connect(self.db)) as db, db:
            db.execute("""CREATE TRIGGER refuse_attach BEFORE UPDATE OF attached_at ON pipes
                          BEGIN SELECT RAISE(ABORT, 'attachment failed'); END""")
        self.call("agent", "bind", "--worker", self.worker, error="attachment failed")
        with closing(sqlite3.connect(self.db)) as db:
            self.assertIsNone(db.execute("SELECT attached_at FROM pipes WHERE id=?", (self.pipe,)).fetchone()[0])
            self.assertIsNone(db.execute("SELECT 1 FROM sqlite_master WHERE name='agent_bindings'").fetchone())

    def test_worker_scope_with_nested_git_repos_and_replaced_checkout(self):
        subprocess.run(["git", "init", "--quiet", self.root], check=True)
        nested = self.checkout / "nested"
        subprocess.run(["git", "init", "--quiet", nested], check=True)
        self.call("agent", "bind", "--worker", self.worker, cwd=self.other, error="registered project checkout")
        self.call("agent", "bind", "--worker", self.worker, cwd=nested, error="registered project checkout")
        session = self.call("agent", "bind", "--worker", self.worker)["session"]
        self.call("agent", "take", session, cwd=nested, error="bound checkout")
        child = self.checkout / "src"
        child.mkdir()
        self.assertEqual(self.call("agent", "take", session, cwd=child)["state"], "idle")
        self.checkout.rename(self.root / "previous")
        self.checkout.mkdir()
        self.call("agent", "take", session, error="bound checkout")

    def test_worker_can_bind_the_same_project_directory_in_a_linked_worktree(self):
        subprocess.run(["git", "init", "--quiet", self.checkout], check=True)
        project = self.checkout / "packages" / "lab"
        project.mkdir(parents=True)
        marker = project / "tracked.txt"
        marker.write_text("test data", encoding="utf-8")
        git = ["git", "-C", str(self.checkout)]
        subprocess.run([*git, "add", marker], check=True)
        subprocess.run([*git, "-c", "user.name=Unit Test", "-c", "user.email=test@example.com",
                        "commit", "--quiet", "-m", "Seed fixture"], check=True)
        worktree = self.root / "linked"
        subprocess.run([*git, "worktree", "add", "--quiet", "--detach", worktree], check=True)
        hop = self.root / "hop"
        hop.write_text(hop.read_text(encoding="utf-8").replace(str(self.checkout), str(project)), encoding="utf-8")
        self.call("agent", "bind", "--worker", self.worker, cwd=worktree, error="registered project checkout")
        linked_project = worktree / "packages" / "lab"
        session = self.call("agent", "bind", "--worker", self.worker, cwd=linked_project)["session"]
        self.call("agent", "take", session, cwd=project, error="bound checkout")
        self.assertEqual(self.call("agent", "take", session, cwd=linked_project)["state"], "idle")

    def test_agent_projects_works_without_existing_database(self):
        missing = self.root / "uninitialized.db"
        result = subprocess.run([sys.executable, CLI, "--db", missing, "agent", "projects"],
                                cwd=self.checkout, env=self.env, capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        payload = json.loads(result.stdout)
        self.assertEqual([entry["id"] for entry in payload["projects"]], ["personal/lab", "work/lab"])
        self.assertFalse(missing.exists())

    def test_agent_edit_task_request_changes_and_direct_reassignment_wakes_waiter(self):
        coordinator = self.call("agent", "bind", "--project", "personal/lab", "--vendor", "Claude",
                                "--session-name", "Lead", "--session-id", "lead-1")["session"]
        worker = self.call("agent", "bind", "--worker", self.worker, "--vendor", "Codex",
                           "--session-name", "Worker", "--session-id", "work-1")["session"]
        task = self.call("agent", "assign", coordinator, "Review", "Check API", "--text", "Inspect routes.")["id"]
        self.call("agent", "edit-task", coordinator, "Review", task, "Check API v2", "--text", "Inspect v2 routes.")
        taken = self.call("agent", "take", worker)
        self.assertEqual((taken["title"], taken["body"]), ("Check API v2", "Inspect v2 routes."))
        self.call("agent", "report", worker, taken["receipt"], "done", "--for-review", "--text", "Done v1")
        pipes_status = self.call("agent", "status", coordinator)
        self.assertEqual(pipes_status[0]["waiting_review"], 1)

        member_id = self.call("pipe", "list", "--selected", self.pipe)["detail"]["members"][0]["id"]
        with subprocess.Popen([sys.executable, CLI, "--db", self.db, "agent", "take", worker, "--wait", "5"],
                              cwd=self.checkout, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              text=True) as waiter:
            for _ in range(25):
                if self.call("agent", "status", worker)["waiting"]:
                    break
                time.sleep(0.05)
            self.call("agent", "request-changes", coordinator, "Review", task,
                      "--agent", member_id, "--text", "Also verify 404 handling.")
            output, error = waiter.communicate(timeout=6)
            self.assertEqual(waiter.returncode, 0, error)
            woke = json.loads(output)
        self.assertEqual(woke["receipt"], f"{task}.2")
        self.assertIn("Also verify 404 handling.", woke["body"])
        self.call("agent", "report", worker, woke["receipt"], "done", "--text", "404 covered")
        self.assertTrue(self.call("agent", "delete-task", coordinator, "Review", task)["deleted"])

    def test_bind_by_pipe_id_supports_worker_and_orchestrator_roles(self):
        sibling = self.call("pipe", "create", "personal/lab", "Sibling")["id"]
        orch = self.call("agent", "bind", "--pipe", self.pipe, "--role", "orchestrator",
                         "--vendor", "Claude", "--session-name", "Lead")
        self.assertEqual((orch["project"], orch["pipe"], orch["pipe_id"]), ("personal/lab", "Review", self.pipe))
        self.assertEqual([entry["id"] for entry in self.call("agent", "status", orch["session"])], [self.pipe])
        self.call("agent", "assign", orch["session"], sibling, "Blocked", "--text", "Wrong pipe",
                  error="outside this agent binding")
        worker = self.call("agent", "bind", "--pipe", self.pipe, "--vendor", "Codex", "--session-name", "Fixer")
        self.assertEqual((worker["project"], worker["pipe"], worker["pipe_id"]), ("personal/lab", "Review", self.pipe))
        task = self.call("agent", "assign", orch["session"], self.pipe, "Pipe bind check",
                         "--text", "Verify pipe-id bind.")["id"]
        taken = self.call("agent", "take", worker["session"])
        self.assertEqual(taken["receipt"], f"{task}.1")
        self.call("agent", "report", worker["session"], taken["receipt"], "done", "--text", "Verified")
        self.call("pipe", "detach-orchestrator", orch["session"])
        self.call("agent", "status", orch["session"], error="detached")
        self.call("agent", "bind", "--pipe", "P-missing", error="unknown pipe")

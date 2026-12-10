"""Local project handoffs and their worker attempts."""

import hashlib
import json
import sqlite3
import subprocess
import time
import uuid
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
from pathlib import Path

from . import distribution, worker_telemetry
from .domain import (
    REPORT_KINDS,
    STATUS_NAMES,
    SessionIdentity,
    clean_line,
    validate_body,
    validate_page,
    validate_wait,
)
from .store import clean, connect_database, transaction, utcstamp


DEFAULT_DB = Path.home() / ".ai-board/tasks.db"
DEFAULT_HOP = Path.home() / ".toolbelt/hop/bin/hop"


def default_db():
    return distribution.active_home() / "tasks.db"
APPLICATION_ID = 0x41495045  # AIPE
TASK_SCHEMA = """CREATE TABLE {table} (
    id INTEGER PRIMARY KEY, pipe_id TEXT NOT NULL REFERENCES pipes(id),
    title TEXT NOT NULL, body TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('draft','queued','running','waiting_review','review','blocked','done')),
    attempt INTEGER NOT NULL DEFAULT 0, queued_at TEXT NOT NULL, claimed_at TEXT,
    created_at TEXT, created_by TEXT, member_id TEXT REFERENCES pipe_members(id))"""
MEMBER_SCHEMA = (
    """CREATE TABLE IF NOT EXISTS pipe_members (
        id TEXT PRIMARY KEY NOT NULL, pipe_id TEXT NOT NULL REFERENCES pipes(id),
        vendor TEXT NOT NULL COLLATE NOCASE, session_name TEXT NOT NULL, session_id TEXT NOT NULL,
        attached_at TEXT NOT NULL, detached_at TEXT, wait_id TEXT, waiting_until TEXT,
        journal_path TEXT, live_state TEXT, active_tool TEXT, last_activity_at TEXT,
        last_journal_offset INTEGER DEFAULT 0)""",
    """CREATE UNIQUE INDEX IF NOT EXISTS active_pipe_session
       ON pipe_members(pipe_id, vendor, session_id) WHERE detached_at IS NULL""",
    """CREATE TRIGGER IF NOT EXISTS named_pipe_requires_member
       BEFORE UPDATE OF attached_at ON pipes
       WHEN NEW.attached_at IS NOT NULL AND EXISTS (SELECT 1 FROM pipe_members WHERE pipe_id=NEW.id)
       BEGIN SELECT RAISE(ABORT, 'this pipe uses named agent sessions'); END""",
    *worker_telemetry.TELEMETRY_SCHEMA,
)
TASK_OBJECTS = (
    "CREATE INDEX pipe_tasks_inbox ON pipe_tasks(pipe_id, status, queued_at, id)",
    """CREATE UNIQUE INDEX one_legacy_running_task ON pipe_tasks(pipe_id)
       WHERE status='running' AND member_id IS NULL""",
    """CREATE UNIQUE INDEX one_member_running_task ON pipe_tasks(member_id)
       WHERE status='running' AND member_id IS NOT NULL""",
    """CREATE TRIGGER record_task_creation AFTER INSERT ON pipe_tasks
       WHEN NEW.created_at IS NULL
       BEGIN UPDATE pipe_tasks SET created_at=NEW.queued_at WHERE id=NEW.id; END""",
    """CREATE TRIGGER clear_ready_task_member AFTER UPDATE OF status ON pipe_tasks
       WHEN NEW.status IN ('draft','queued') AND NEW.member_id IS NOT NULL
       BEGIN UPDATE pipe_tasks SET member_id=NULL WHERE id=NEW.id; END""",
)
SCHEMA = (
    """CREATE TABLE pipes (
        id TEXT PRIMARY KEY NOT NULL, project TEXT NOT NULL, name TEXT NOT NULL COLLATE NOCASE,
        worker TEXT NOT NULL UNIQUE, attached_at TEXT, wait_id TEXT, waiting_until TEXT,
        UNIQUE(project, name))""",
    TASK_SCHEMA.format(table="pipe_tasks"),
    *TASK_OBJECTS,
    """CREATE TABLE pipe_reports (
        id INTEGER PRIMARY KEY, task_id INTEGER NOT NULL REFERENCES pipe_tasks(id),
        attempt INTEGER NOT NULL, kind TEXT NOT NULL CHECK(kind IN ('progress','blocked','done')),
        body TEXT NOT NULL, at TEXT NOT NULL, UNIQUE(task_id, attempt, kind, body))""",
    *MEMBER_SCHEMA,
)


class RunningTaskError(ValueError):
    """A claim must wait for the pipe's running attempt to be resolved."""


def connect(path, *, initialize=True):
    return connect_database(path, default_db().parent, APPLICATION_ID, SCHEMA, initialize=initialize)


def key(prefix):
    return f"{prefix}-{uuid.uuid4().hex}"


def projects_from_hop(hop):
    """Read available non-archive projects from Hop without touching SQLite."""
    catalog = {}
    error = None
    try:
        result = subprocess.run(
            [str(Path(hop).expanduser()), "list", "--json", "--all-scopes"],
            stdin=subprocess.DEVNULL, capture_output=True, text=True, check=True, timeout=5,
        )
        for entry in json.loads(result.stdout):
            scope, name = entry["scope"], entry["name"]
            if entry["available"] and not entry["jump_root"] and scope != "archive":
                project = f"{scope}/{name}"
                catalog[project] = dict(id=project, name=name, scope=scope, path=entry["path"], available=True)
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError) as failure:
        error = f"Hop could not list projects: {failure}"
    return dict(projects=sorted(catalog.values(), key=lambda entry: (entry["scope"], entry["name"].casefold())),
                hop_error=error)


def projects(db, hop):
    """Read the Hop registry and retain access to pipes whose project moved offline."""
    loaded = projects_from_hop(hop)
    catalog = {entry["id"]: entry for entry in loaded["projects"]}
    for (project,) in db.execute("SELECT DISTINCT project FROM pipes"):
        scope, _, name = project.rpartition("/")
        catalog.setdefault(project, dict(id=project, name=name, scope=scope, path=None, available=False))
    return dict(projects=sorted(catalog.values(), key=lambda entry: (entry["scope"], entry["name"].casefold())),
                hop_error=loaded["hop_error"])


def create(db, project, name):
    pipe = key("P")
    project, name = clean(project, "project"), clean(name, "pipe name")
    with transaction(db, write=True):
        if db.execute("SELECT 1 FROM pipes WHERE project=? AND name=?", (project, name)).fetchone():
            raise ValueError(f"{project} already has a pipe named {name!r}")
        db.execute("INSERT INTO pipes(id, project, name, worker) VALUES (?,?,?,?)",
                   (pipe, project, name, key("W")))
    return dict(id=pipe, project=project, name=name)


def rename_pipe(db, pipe, name):
    name = clean(name, "pipe name")
    with transaction(db, write=True):
        row = get_pipe(db, pipe)
        if db.execute("SELECT 1 FROM pipes WHERE project=? AND name=? AND id!=?",
                      (row["project"], name, pipe)).fetchone():
            raise ValueError(f"{row['project']} already has a pipe named {name!r}")
        db.execute("UPDATE pipes SET name=? WHERE id=?", (name, pipe))
    return dict(id=pipe, project=row["project"], name=name)


def delete_pipe(db, pipe):
    with transaction(db, write=True):
        get_pipe(db, pipe)
        if running_task(db, pipe):
            raise ValueError("resolve the pipe's in-progress tasks before deleting it")
        if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='pipe_assignment_requests'").fetchone():
            db.execute("DELETE FROM pipe_assignment_requests WHERE pipe_id=?", (pipe,))
        if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='worker_thoughts'").fetchone():
            db.execute("DELETE FROM worker_thoughts WHERE member_id IN (SELECT id FROM pipe_members WHERE pipe_id=?)", (pipe,))
        db.execute("DELETE FROM pipe_reports WHERE task_id IN (SELECT id FROM pipe_tasks WHERE pipe_id=?)", (pipe,))
        db.execute("DELETE FROM pipe_tasks WHERE pipe_id=?", (pipe,))
        if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='pipe_members'").fetchone():
            db.execute("DELETE FROM pipe_members WHERE pipe_id=?", (pipe,))
        db.execute("DELETE FROM pipes WHERE id=?", (pipe,))
    return dict(id=pipe, deleted=True)


def get_pipe(db, pipe):
    row = db.execute("SELECT * FROM pipes WHERE id=?", (pipe,)).fetchone()
    if row is None:
        raise ValueError("unknown pipe")
    return row


def get_worker(db, worker, *, attached=True):
    if worker.startswith("M-") and supports_members(db):
        row = db.execute("""
            SELECT p.id, p.project, p.name, m.id AS worker, m.id AS member_id,
                   m.attached_at, m.wait_id, m.waiting_until
            FROM pipe_members m JOIN pipes p ON p.id=m.pipe_id WHERE m.id=? AND m.detached_at IS NULL
            """, (worker,)).fetchone()
    else:
        row = db.execute("SELECT *, NULL AS member_id FROM pipes WHERE worker=?", (worker,)).fetchone()
    if row is None:
        raise ValueError("unknown worker reference")
    if attached and row["attached_at"] is None:
        raise ValueError("attach this worker before claiming or reporting")
    return row


def invite(db, pipe):
    return get_pipe(db, pipe)["worker"]


def attach(db, worker):
    with transaction(db, write=True):
        row = attach_worker(db, worker)
    return {field: row[field] for field in ("id", "project", "name")}


def attach_worker(db, worker):
    """Mark the worker attached in the caller's write transaction."""
    row = get_worker(db, worker, attached=False)
    if row["member_id"] is not None:
        raise ValueError("use the pipe invitation to attach a worker")
    db.execute("UPDATE pipes SET attached_at=COALESCE(attached_at, ?) WHERE id=?", (utcstamp(), row["id"]))
    return row


def session_label(vendor, name, session_id):
    return SessionIdentity(vendor=vendor, session_name=name, session_id=session_id).label


def attach_member(db, invitation, vendor, name, session_id):
    pipe = get_worker(db, invitation, attached=False)
    if pipe["member_id"] is not None:
        raise ValueError("use the pipe invitation to attach a worker")
    prior = db.execute("""SELECT id FROM pipe_members
                          WHERE pipe_id=? AND vendor=? AND session_id=? AND detached_at IS NULL""",
                       (pipe["id"], vendor, session_id)).fetchone()
    if prior:
        db.execute("UPDATE pipe_members SET session_name=? WHERE id=?", (name, prior["id"]))
        return prior["id"]
    if pipe["attached_at"] is not None:
        if running_task(db, pipe["id"]):
            raise ValueError("resolve the classic worker's current task before adding named sessions")
        db.execute("UPDATE pipes SET attached_at=NULL, wait_id=NULL, waiting_until=NULL WHERE id=?", (pipe["id"],))
    member = key("M")
    db.execute("""INSERT INTO pipe_members(id,pipe_id,vendor,session_name,session_id,attached_at)
                  VALUES (?,?,?,?,?,?)""", (member, pipe["id"], vendor, name, session_id, utcstamp()))
    return member


def detach_orchestrator(db, session):
    with transaction(db, write=True):
        if not db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='agent_bindings'").fetchone():
            raise ValueError("unknown orchestrator session")
        row = db.execute("SELECT scope FROM agent_bindings WHERE session=?", (session,)).fetchone()
        if row is None:
            raise ValueError("unknown orchestrator session")
        scope = json.loads(row["scope"])
        if "worker" in scope:
            raise ValueError("use detach-agent for a worker session")
        if not scope.get("detached_at"):
            scope["detached_at"] = utcstamp()
            db.execute("UPDATE agent_bindings SET scope=? WHERE session=?", (json.dumps(scope), session))
    return dict(session=session, detached=True)


def detach_member(db, pipe, member):
    with transaction(db, write=True):
        row = get_worker(db, member)
        if row["id"] != pipe or row["member_id"] is None:
            raise ValueError("unknown agent in this pipe")
        if running_task(db, pipe, member):
            raise ValueError("resolve the agent's in-progress task before detaching")
        db.execute("""UPDATE pipe_members SET detached_at=?, wait_id=NULL, waiting_until=NULL WHERE id=?""",
                   (utcstamp(), member))
    return dict(id=member, detached=True)


def replace_worker(db, pipe):
    with transaction(db, write=True):
        get_pipe(db, pipe)
        if running_task(db, pipe):
            raise ValueError("resolve the running task before replacing its worker")
        db.execute("UPDATE pipes SET worker=?, attached_at=NULL, wait_id=NULL, waiting_until=NULL WHERE id=?",
                   (key("W"), pipe))
    return dict(id=pipe)


def body_text(value, *, allow_empty=False):
    return validate_body(value, allow_empty=allow_empty)


def supports_members(db):
    definition = db.execute("SELECT sql FROM sqlite_master WHERE type='table' AND name='pipe_tasks'").fetchone()
    return all(feature in definition["sql"] for feature in ("'draft'", "created_at", "member_id", "'waiting_review'"))


@contextmanager
def task_write(db):
    if supports_members(db):
        with transaction(db, write=True):
            yield
        return

    # Keep the existing IDs and references when adding task states and session
    # metadata. Classic workers remain usable on pipes with a single worker.
    db.execute("PRAGMA foreign_keys=OFF")
    try:
        with transaction(db, write=True):
            if not supports_members(db):
                objects = db.execute("""SELECT name, sql FROM sqlite_master WHERE tbl_name='pipe_tasks'
                                        AND type IN ('index','trigger') AND sql IS NOT NULL
                                        ORDER BY type, name""").fetchall()
                for statement in MEMBER_SCHEMA:
                    db.execute(statement)
                columns = "id, pipe_id, title, body, status, attempt, queued_at, claimed_at"
                existing = {row["name"] for row in db.execute("PRAGMA table_info(pipe_tasks)")}
                for name in ("created_at", "created_by", "member_id"):
                    if name in existing:
                        columns += f", {name}"
                db.execute(TASK_SCHEMA.format(table="pipe_tasks_next"))
                db.execute(f"INSERT INTO pipe_tasks_next ({columns}) SELECT {columns} FROM pipe_tasks")
                db.execute("DROP TABLE pipe_tasks")
                db.execute("ALTER TABLE pipe_tasks_next RENAME TO pipe_tasks")
                for statement in TASK_OBJECTS:
                    db.execute(statement)
                for entry in objects:
                    if entry["name"] not in ("pipe_tasks_inbox", "one_running_task", "one_legacy_running_task",
                                             "one_member_running_task", "record_task_creation", "clear_ready_task_member"):
                        db.execute(entry["sql"])
            yield
            if db.execute("PRAGMA foreign_key_check").fetchone():
                raise sqlite3.IntegrityError("task upgrade could not preserve the task references")
    finally:
        db.execute("PRAGMA foreign_keys=ON")


def enqueue(db, pipe, title, body, request=None, *, draft=False, author="User"):
    title, body = clean(title, "task title"), body_text(body, allow_empty=draft)
    if request is not None:
        request = clean(request, "assignment request")
    with task_write(db):
        get_pipe(db, pipe)
        if request is not None:
            db.execute("""CREATE TABLE IF NOT EXISTS pipe_assignment_requests (
                pipe_id TEXT NOT NULL REFERENCES pipes(id), request TEXT NOT NULL,
                task_id INTEGER NOT NULL REFERENCES pipe_tasks(id), PRIMARY KEY(pipe_id, request))""")
            prior = db.execute("""SELECT t.id, t.title, t.body FROM pipe_assignment_requests r
                                  JOIN pipe_tasks t ON t.id=r.task_id WHERE r.pipe_id=? AND r.request=?""",
                               (pipe, request)).fetchone()
            if prior is not None:
                if (prior["title"], prior["body"]) != (title, body):
                    raise ValueError("this assignment request already has different task text")
                return dict(id=prior["id"], pipe_id=pipe)
        now = utcstamp()
        row = db.execute("""INSERT INTO pipe_tasks(pipe_id,title,body,status,queued_at,created_at,created_by)
                            VALUES (?,?,?,?,?,?,?)""",
                         (pipe, title, body, "draft" if draft else "queued", now, now, author))
        if request is not None:
            db.execute("INSERT INTO pipe_assignment_requests VALUES (?,?,?)", (pipe, request, row.lastrowid))
    return dict(id=row.lastrowid, pipe_id=pipe)


def set_readiness(db, pipe, task, ready):
    status = "queued" if ready else "draft"
    with task_write(db):
        row = db.execute("SELECT status, body, queued_at FROM pipe_tasks WHERE pipe_id=? AND id=?",
                         (pipe, task)).fetchone()
        if row is None:
            raise ValueError("unknown task in this pipe")
        if row["status"] not in ("draft", "queued"):
            raise ValueError("readiness can only change for a draft or an unclaimed ready task")
        if row["status"] != status:
            if ready and not row["body"].strip():
                raise ValueError("add instructions before marking the task ready")
            db.execute("UPDATE pipe_tasks SET status=?, queued_at=? WHERE id=?",
                       (status, utcstamp() if ready else row["queued_at"], task))
    return dict(id=task, status=status)


def edit_draft(db, pipe, task, title, body):
    title, body = clean(title, "task title"), body_text(body, allow_empty=True)
    with transaction(db, write=True):
        updated = db.execute("""UPDATE pipe_tasks SET title=?, body=?, queued_at=?
                                WHERE pipe_id=? AND id=? AND status='draft'""",
                             (title, body, utcstamp(), pipe, task))
        if not updated.rowcount:
            raise ValueError("only a draft in this pipe can be edited")
    return dict(id=task, status="draft")


def edit_task(db, pipe, task, title, body):
    title = clean(title, "task title")
    with task_write(db):
        row = db.execute("SELECT status FROM pipe_tasks WHERE pipe_id=? AND id=?", (pipe, task)).fetchone()
        if row is None:
            raise ValueError("unknown task in this pipe")
        if row["status"] not in ("draft", "queued"):
            raise ValueError("only a draft or an unclaimed ready task can be edited")
        body = body_text(body, allow_empty=row["status"] == "draft")
        db.execute("UPDATE pipe_tasks SET title=?, body=? WHERE pipe_id=? AND id=?", (title, body, pipe, task))
        status = row["status"]
    return dict(id=task, status=status)


def request_changes(db, pipe, task, feedback, member=None):
    feedback = body_text(feedback).strip()
    with task_write(db):
        row = db.execute("SELECT * FROM pipe_tasks WHERE pipe_id=? AND id=?", (pipe, task)).fetchone()
        if row is None:
            raise ValueError("unknown task in this pipe")
        if row["status"] == "running":
            raise ValueError("resolve or pause the in-progress task before requesting changes")
        heading = (f"### Review feedback (after attempt {row['attempt']})"
                   if row["attempt"] > 0 else "### Review feedback")
        existing = row["body"].rstrip()
        updated_body = f"{existing}\n\n---\n\n{heading}\n\n{feedback}" if existing else f"{heading}\n\n{feedback}"
        now = utcstamp()
        if member is not None:
            worker = get_worker(db, member)
            if worker["id"] != pipe:
                raise ValueError("select an agent attached to this pipe")
            owner = worker["member_id"]
            if running_task(db, pipe, owner):
                raise ValueError("this agent already has an in-progress task")
            status, attempt, claimed_at, queued_at = "running", row["attempt"] + 1, now, row["queued_at"]
        else:
            status, owner, attempt, claimed_at, queued_at = "queued", None, row["attempt"], None, now
        db.execute("""UPDATE pipe_tasks SET body=?, status=?, member_id=?, attempt=?, claimed_at=?, queued_at=?
                      WHERE id=?""", (updated_body, status, owner, attempt, claimed_at, queued_at, task))
    return dict(id=task, status=status)


def delete_task(db, pipe, task):
    with transaction(db, write=True):
        row = db.execute("SELECT status FROM pipe_tasks WHERE pipe_id=? AND id=?", (pipe, task)).fetchone()
        if row is None:
            raise ValueError("unknown task in this pipe")
        if row["status"] == "running":
            raise ValueError("resolve the in-progress task before deleting it")
        if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='pipe_assignment_requests'").fetchone():
            db.execute("DELETE FROM pipe_assignment_requests WHERE pipe_id=? AND task_id=?", (pipe, task))
        db.execute("DELETE FROM pipe_reports WHERE task_id=?", (task,))
        db.execute("DELETE FROM pipe_tasks WHERE pipe_id=? AND id=?", (pipe, task))
    return dict(id=task, deleted=True)


def clear_done(db, pipe):
    with transaction(db, write=True):
        get_pipe(db, pipe)
        ids = [row["id"] for row in db.execute(
            "SELECT id FROM pipe_tasks WHERE pipe_id=? AND status='done'", (pipe,))]
        if ids:
            placeholders = ",".join("?" for _ in ids)
            if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='pipe_assignment_requests'").fetchone():
                db.execute(f"DELETE FROM pipe_assignment_requests WHERE pipe_id=? AND task_id IN ({placeholders})",
                           (pipe, *ids))
            db.execute(f"DELETE FROM pipe_reports WHERE task_id IN ({placeholders})", ids)
            db.execute(f"DELETE FROM pipe_tasks WHERE pipe_id=? AND id IN ({placeholders})", (pipe, *ids))
    return dict(pipe_id=pipe, deleted=len(ids))


def set_status(db, pipe, task, status, member=None):
    with task_write(db):
        row = db.execute("SELECT * FROM pipe_tasks WHERE pipe_id=? AND id=?", (pipe, task)).fetchone()
        if row is None:
            raise ValueError("unknown task in this pipe")
        if status == row["status"]:
            return dict(id=task, status=status)
        if status in ("queued", "running") and not row["body"].strip():
            raise ValueError("add instructions before marking the task ready")
        owner, attempt, claimed_at = row["member_id"], row["attempt"], row["claimed_at"]
        queued_at = row["queued_at"]
        if status == "running":
            worker = get_worker(db, member or invite(db, pipe))
            if worker["id"] != pipe:
                raise ValueError("select an agent attached to this pipe")
            owner = worker["member_id"]
            if running_task(db, pipe, owner):
                raise ValueError("this agent already has an in-progress task")
            attempt, claimed_at = attempt + 1, utcstamp()
        elif status in ("draft", "queued"):
            owner, claimed_at = None, None
            if status == "queued":
                queued_at = utcstamp()
        db.execute("""UPDATE pipe_tasks SET status=?, member_id=?, attempt=?, claimed_at=?, queued_at=? WHERE id=?""",
                   (status, owner, attempt, claimed_at, queued_at, task))
    return dict(id=task, status=status)


def running_task(db, pipe, member=None):
    sql = "SELECT * FROM pipe_tasks WHERE pipe_id=? AND status='running'"
    row = (db.execute(sql, (pipe,)).fetchone() if member is None
           else db.execute(sql + " AND member_id=?", (pipe, member)).fetchone())
    return dict(row) if row else None


def current(db, worker):
    with transaction(db):
        scope = get_worker(db, worker)
        return running_task(db, scope["id"], scope["member_id"])


def wait_target(worker):
    return ("pipe_members", "id") if worker.startswith("M-") else ("pipes", "worker")


def _claim(db, worker, wait_id=None, waiting_until=None):
    with transaction(db, write=True):
        pipe = get_worker(db, worker)
        if pipe["waiting_until"] and pipe["waiting_until"] > utcstamp() and pipe["wait_id"] != wait_id:
            raise ValueError("this worker already has a waiting claim")
        if running_task(db, pipe["id"], pipe["member_id"]):
            raise RunningTaskError("this worker already has a running task; use current to resume it")
        table, key_column = wait_target(worker)
        row = db.execute("""SELECT * FROM pipe_tasks WHERE pipe_id=? AND status='queued'
                            ORDER BY queued_at, id LIMIT 1""", (pipe["id"],)).fetchone()
        if row:
            task = dict(row, status="running", attempt=row["attempt"] + 1, claimed_at=utcstamp())
            if pipe["member_id"] is None:
                db.execute("UPDATE pipe_tasks SET status=:status, attempt=:attempt, claimed_at=:claimed_at WHERE id=:id",
                           task)
            else:
                db.execute("""UPDATE pipe_tasks SET status=:status, attempt=:attempt, claimed_at=:claimed_at,
                              member_id=:member_id WHERE id=:id""", dict(task, member_id=pipe["member_id"]))
            db.execute(f"UPDATE {table} SET wait_id=NULL, waiting_until=NULL WHERE {key_column}=?", (worker,))
            return task, pipe["id"]
        if waiting_until is not None:
            db.execute(f"UPDATE {table} SET wait_id=?, waiting_until=? WHERE {key_column}=?",
                       (wait_id, waiting_until, worker))
        return None, pipe["id"]


def _claim_assigned(db, worker, wait_id):
    with transaction(db, write=True):
        pipe = get_worker(db, worker)
        assigned = running_task(db, pipe["id"], pipe["member_id"])
        if assigned is None:
            return None
        table, key_column = wait_target(worker)
        db.execute(f"UPDATE {table} SET wait_id=NULL, waiting_until=NULL WHERE {key_column}=? AND wait_id=?",
                   (worker, wait_id))
        return assigned


def claim(db, worker, wait):
    validate_wait(wait)
    if not wait:
        return _claim(db, worker)[0]
    wait_id = key("wait")
    deadline = time.monotonic() + wait
    until = utcstamp(datetime.now(timezone.utc) + timedelta(seconds=wait))
    waiting_registered = False
    try:
        task, pipe = _claim(db, worker, wait_id, until)
        if task:
            return task
        waiting_registered = True
        while time.monotonic() < deadline:
            scope = get_worker(db, worker)
            if running_task(db, pipe, scope["member_id"]):
                assigned = _claim_assigned(db, worker, wait_id)
                if assigned:
                    waiting_registered = False
                    return assigned
            ready = db.execute("SELECT 1 FROM pipe_tasks WHERE pipe_id=? AND status='queued' LIMIT 1", (pipe,))
            if ready.fetchone():
                try:
                    task, _ = _claim(db, worker, wait_id)
                except RunningTaskError:
                    assigned = _claim_assigned(db, worker, wait_id)
                    if assigned:
                        waiting_registered = False
                        return assigned
                    raise
                if task:
                    waiting_registered = False
                    return task
            time.sleep(min(0.2, max(0, deadline - time.monotonic())))
        return None
    finally:
        if waiting_registered:
            try:
                with transaction(db, write=True):
                    table, key_column = wait_target(worker)
                    if table == "pipes" or supports_members(db):
                        db.execute(
                            f"UPDATE {table} SET wait_id=NULL, waiting_until=NULL WHERE {key_column}=? AND wait_id=?",
                            (worker, wait_id),
                        )
            except sqlite3.Error:
                pass


def report(db, worker, task_id, attempt, kind, body, *, for_review=False):
    body = body_text(body)
    if for_review and kind != "done":
        raise ValueError("use a done report to send a task for review")
    with task_write(db) if for_review else transaction(db, write=True):
        pipe = get_worker(db, worker)
        task = db.execute("SELECT * FROM pipe_tasks WHERE id=? AND pipe_id=?", (task_id, pipe["id"])).fetchone()
        if task is None:
            raise ValueError("task does not belong to this pipe")
        if dict(task).get("member_id") != pipe["member_id"]:
            raise ValueError("task belongs to another agent in this pipe")
        recorded = db.execute("SELECT id FROM pipe_reports WHERE task_id=? AND attempt=? AND kind=? AND body=?",
                              (task_id, attempt, kind, body)).fetchone()
        if recorded:
            if for_review and task["status"] == "done" and task["attempt"] == attempt:
                db.execute("UPDATE pipe_tasks SET status='waiting_review' WHERE id=?", (task_id,))
            return dict(id=recorded["id"], task_id=task_id)
        if task["status"] != "running" or task["attempt"] != attempt:
            raise ValueError("the task attempt is no longer running")
        cursor = db.execute("INSERT INTO pipe_reports(task_id,attempt,kind,body,at) VALUES (?,?,?,?,?)",
                            (task_id, attempt, kind, body, utcstamp()))
        if kind != "progress":
            db.execute("UPDATE pipe_tasks SET status=? WHERE id=?", ("waiting_review" if for_review else kind, task_id))
    return dict(id=cursor.lastrowid, task_id=task_id)


def retry(db, pipe, task_id, attempt):
    with task_write(db):
        updated = db.execute("""UPDATE pipe_tasks SET status='queued', queued_at=?, claimed_at=NULL, member_id=NULL
                                WHERE pipe_id=? AND id=? AND attempt=? AND status IN ('blocked','running')""",
                             (utcstamp(), pipe, task_id, attempt))
        if not updated.rowcount:
            raise ValueError("the selected task attempt is no longer blocked or running")
    return dict(id=task_id)


def _reports(db, pipe, after=0, limit=-1):
    return [dict(row) for row in db.execute("""
        SELECT r.*, t.title FROM pipe_reports r JOIN pipe_tasks t ON t.id=r.task_id
        WHERE t.pipe_id=? AND r.id>? ORDER BY r.id LIMIT ?""", (pipe, after, limit))]


def reports(db, pipe, after, limit, wait=0):
    validate_page(after, limit)
    validate_wait(wait)
    deadline = time.monotonic() + wait
    while True:
        with transaction(db):
            get_pipe(db, pipe)
            entries = _reports(db, pipe, after, limit)
        remaining = deadline - time.monotonic()
        if entries or remaining <= 0:
            return dict(reports=entries, cursor=entries[-1]["id"] if entries else after)
        time.sleep(min(0.2, remaining))


def member_labels(db, pipe):
    rows = db.execute("""SELECT m.*, EXISTS(SELECT 1 FROM pipe_tasks t WHERE t.member_id=m.id AND t.status='running') AS busy
                         FROM pipe_members m WHERE m.pipe_id=? ORDER BY m.attached_at, m.id""", (pipe,))
    return [dict(id=row["id"], label=session_label(row["vendor"], row["session_name"], row["session_id"]),
                 detached=bool(row["detached_at"]), busy=bool(row["busy"])) for row in rows]


def detail_version(db, pipe, worker, members):
    states = [tuple(row) for row in db.execute("""
        SELECT id, title, body, status, attempt, queued_at, claimed_at FROM pipe_tasks WHERE pipe_id=? ORDER BY id""", (pipe,))]
    latest = db.execute("""SELECT MAX(r.id) FROM pipe_reports r JOIN pipe_tasks t ON t.id=r.task_id
                            WHERE t.pipe_id=?""", (pipe,)).fetchone()[0]
    return hashlib.sha256(json.dumps([worker, states, latest, members]).encode("utf-8")).hexdigest()


def overview(db, project, selected, known_detail=None):
    with transaction(db):
        rows = db.execute("""
            SELECT p.id, p.name, p.project, p.attached_at, p.waiting_until,
                COUNT(CASE WHEN t.status='draft' THEN 1 END) AS drafts,
                COUNT(CASE WHEN t.status='queued' THEN 1 END) AS queued,
                COUNT(CASE WHEN t.status='running' THEN 1 END) AS running,
                COUNT(CASE WHEN t.status='waiting_review' THEN 1 END) AS waiting_review,
                COUNT(CASE WHEN t.status='review' THEN 1 END) AS review,
                COUNT(CASE WHEN t.status='blocked' THEN 1 END) AS blocked,
                COUNT(CASE WHEN t.status='done' THEN 1 END) AS done
            FROM pipes p LEFT JOIN pipe_tasks t ON t.pipe_id=p.id
            WHERE (? IS NULL OR p.project=?)
            GROUP BY p.id ORDER BY p.project, p.name""", (project, project)).fetchall()
        named = supports_members(db)
        now = utcstamp()
        summaries = []
        for row in rows:
            summary = dict(row, waiting=bool(row["waiting_until"] and row["waiting_until"] > now))
            if named:
                active = db.execute("""SELECT MAX(attached_at) AS attached, MAX(waiting_until) AS waiting
                                       FROM pipe_members WHERE pipe_id=? AND detached_at IS NULL""",
                                    (row["id"],)).fetchone()
                summary["attached_at"] = active["attached"] or row["attached_at"]
                summary["waiting"] = summary["waiting"] or bool(active["waiting"] and active["waiting"] > now)
            summaries.append(summary)
        detail = None
        revision = None
        if selected and any(row["id"] == selected for row in rows):
            worker = invite(db, selected)
            members = member_labels(db, selected) if named else []
            revision = detail_version(db, selected, worker, members)
            if revision != known_detail:
                tasks = [dict(row) for row in db.execute("SELECT * FROM pipe_tasks WHERE pipe_id=? ORDER BY id DESC",
                                                        (selected,))]
                labels = {member["id"]: member["label"] for member in members}
                for task in tasks:
                    task["agent"] = labels.get(task.get("member_id"))
                detail = dict(id=selected, worker=worker, tasks=tasks, reports=_reports(db, selected),
                              members=[member for member in members if not member["detached"]])
    return dict(pipes=summaries, detail=detail, detail_revision=revision)

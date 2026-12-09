"""State, hierarchy and audit log. Each mutation runs in a single writer transaction."""

import json
import os
import re
import sqlite3
import time
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

from . import distribution


WARSAW = ZoneInfo("Europe/Warsaw")
DEFAULT_DB = Path.home() / ".ai-board/board.db"
DEFAULT_OWNER = "user"


def default_db():
    return distribution.active_home() / "board.db"
APPLICATION_ID = 0x41494244  # AIBD
STATUSES = {
    "blocked": "🔴 Blocked", "to_agree": "🟣 To agree", "waiting": "🟠 Waiting",
    "in_progress": "🔵 In progress", "recheck": "🟡 Recheck", "ready": "⚪ Ready",
    "planned": "⚪ Planned", "done": "🟢 Done", "verified": "🟢 Verified",
}
FINISHED = {"done", "verified"}
LEVELS = ("business", "feature", "task")
SCHEMA = (
    f"""CREATE TABLE items (
        id TEXT PRIMARY KEY NOT NULL, project TEXT NOT NULL, level TEXT NOT NULL DEFAULT 'feature'
        CHECK(level IN ('business','feature','task')), parent_id TEXT REFERENCES items(id),
        title TEXT NOT NULL, status TEXT NOT NULL CHECK(status IN
        ('blocked','to_agree','waiting','in_progress','recheck','ready','planned','done','verified')),
        priority INTEGER NOT NULL DEFAULT 2 CHECK(priority BETWEEN 1 AND 5),
        owner TEXT NOT NULL DEFAULT '{DEFAULT_OWNER}', ref TEXT, brief_path TEXT, session_id TEXT, target TEXT,
        done_notes TEXT NOT NULL DEFAULT '[]', next_notes TEXT NOT NULL DEFAULT '[]',
        milestones_done INTEGER, milestones_total INTEGER,
        created_at TEXT NOT NULL, updated_at TEXT NOT NULL, completed_at TEXT, archived_at TEXT,
        CHECK ((milestones_done IS NULL AND milestones_total IS NULL) OR
               (milestones_done IS NOT NULL AND milestones_total IS NOT NULL AND
                milestones_done >= 0 AND milestones_total >= milestones_done)))""",
    "CREATE INDEX item_parents ON items(parent_id)",
    "CREATE INDEX item_projects ON items(project)",
    """CREATE TABLE events (
        id INTEGER PRIMARY KEY, item_id TEXT NOT NULL REFERENCES items(id), at TEXT NOT NULL,
        actor TEXT NOT NULL, action TEXT NOT NULL, summary TEXT NOT NULL)""",
    "CREATE INDEX event_items ON events(item_id, id)",
    "CREATE INDEX event_times ON events(at)",
    """CREATE TRIGGER events_no_update BEFORE UPDATE ON events
       BEGIN SELECT RAISE(ABORT, 'events are append-only'); END""",
    """CREATE TRIGGER events_no_delete BEFORE DELETE ON events
       BEGIN SELECT RAISE(ABORT, 'events are append-only'); END""",
    "CREATE TABLE exports (name TEXT PRIMARY KEY NOT NULL, scope_json TEXT NOT NULL, out_path TEXT UNIQUE NOT NULL)",
)


def utcstamp(moment=None):
    return (moment or datetime.now(timezone.utc)).astimezone(timezone.utc).isoformat(timespec="microseconds")


def cutoff(value, now=None):
    now = now or datetime.now(timezone.utc)
    match = re.fullmatch(r"(\d+)([mhdw])", value)
    if match:
        units = {"m": "minutes", "h": "hours", "d": "days", "w": "weeks"}
        return utcstamp(now - timedelta(**{units[match[2]]: int(match[1])}))
    try:
        when = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        raise ValueError(f"invalid time {value!r} (use 1h, 1d or an ISO date/time)") from None
    return utcstamp(when if when.tzinfo else when.replace(tzinfo=WARSAW))


@contextmanager
def transaction(db, write=False):
    db.execute("BEGIN IMMEDIATE" if write else "BEGIN")
    try:
        yield
        db.commit()
    except BaseException:
        db.rollback()
        raise


def _version(db, application_id):
    version = db.execute("PRAGMA user_version").fetchone()[0]
    if version == 0:
        if db.execute("SELECT 1 FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' LIMIT 1").fetchone():
            raise ValueError("the file already contains a different SQLite database")
    elif version != 1 or db.execute("PRAGMA application_id").fetchone()[0] != application_id:
        raise ValueError("unrecognized board database or schema version")
    return version


def connect(path):
    return connect_database(path, default_db().parent, APPLICATION_ID, SCHEMA)


def connect_database(path, private_directory, application_id, schema, *, initialize=True):
    path = Path(path).expanduser().absolute()
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if path.parent == private_directory:
        path.parent.chmod(0o700)
    flags = os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
    descriptor = os.open(path, flags | (os.O_CREAT if initialize else 0), 0o600)
    os.close(descriptor)
    db = sqlite3.connect(f"{path.as_uri()}?mode=rw", uri=True, timeout=5, isolation_level=None)
    db.row_factory = sqlite3.Row
    try:
        db.execute("PRAGMA busy_timeout=5000")
        db.execute("PRAGMA foreign_keys=ON")
        with transaction(db):
            if _version(db, application_id) == 0 and not initialize:
                raise ValueError("the file has no initialized pipe board")
        path.chmod(0o600)
        # Simultaneous first connections can get SQLITE_BUSY immediately when switching journal mode.
        deadline = time.monotonic() + 5
        while True:
            try:
                mode = db.execute("PRAGMA journal_mode=WAL").fetchone()[0]
                break
            except sqlite3.OperationalError as error:
                if "locked" not in str(error).lower() or time.monotonic() >= deadline:
                    raise
                time.sleep(0.025)
        if mode != "wal":
            raise ValueError("the selected filesystem did not enable SQLite WAL")
        if db.execute("PRAGMA user_version").fetchone()[0] == 0:
            with transaction(db, write=True):
                if _version(db, application_id) == 0:
                    for statement in schema:
                        db.execute(statement)
                    db.execute(f"PRAGMA application_id={application_id}")
                    db.execute("PRAGMA user_version=1")
    except BaseException:
        db.close()
        raise
    return db


def unpack(row):
    item = dict(row)
    for field in ("done_notes", "next_notes"):
        item[field] = json.loads(item[field])
    return item


def user_owners(db):
    owners = {DEFAULT_OWNER}
    # Older databases recorded their original user identity as the SQL default.
    # Recognize its items without rewriting owners or append-only events.
    default = next(column["dflt_value"] for column in db.execute("PRAGMA table_info(items)")
                   if column["name"] == "owner")
    if default and default.startswith("'") and default.endswith("'"):
        owners.add(default[1:-1].replace("''", "'").casefold())
    return owners


def get(db, item_id):
    row = db.execute("SELECT * FROM items WHERE id=?", (item_id,)).fetchone()
    if row is None:
        raise ValueError(f"unknown item {item_id!r}")
    return unpack(row)


def validate_edge(parent, child):
    if (parent["level"], child["level"]) not in {("business", "feature"), ("feature", "task")}:
        raise ValueError("a business item can parent features and a feature can parent tasks")
    if parent["level"] == "feature" and parent["project"] != child["project"]:
        raise ValueError("a task must belong to its parent feature's project")


def clean(value, field):
    if not value or not value.strip() or any(ord(c) < 32 or 127 <= ord(c) < 160 for c in value):
        raise ValueError(f"{field} must contain printable, non-empty text on one line")
    return value.strip()


def record(db, item_id, actor, action, summary, at):
    db.execute("INSERT INTO events(item_id,at,actor,action,summary) VALUES (?,?,?,?,?)",
               (item_id, at, clean(actor, "actor"), action, summary))


def save(db, args, creating=False, action=None):
    now = utcstamp()
    if creating:
        item_id = args.id
        if item_id is None:
            number = db.execute("""SELECT COALESCE(MAX(CAST(substr(id,3) AS INTEGER)),0) FROM items
                WHERE id GLOB 'B-[0-9]*' AND substr(id,3) NOT GLOB '*[^0-9]*'""").fetchone()[0]
            item_id = f"B-{number + 1:02d}"
        item_id = clean(item_id, "id")
        if any(c.isspace() for c in item_id):
            raise ValueError("an ID must be a single token")
        if db.execute("SELECT 1 FROM items WHERE id=?", (item_id,)).fetchone():
            raise ValueError(f"item {item_id!r} already exists")
        item = dict(id=item_id, project="inbox", level="feature", parent_id=None,
                    title=None, status="planned", priority=2, owner=DEFAULT_OWNER, ref=None,
                    brief_path=None, session_id=None, target=None, done_notes=[], next_notes=[],
                    milestones_done=None, milestones_total=None, created_at=now,
                    updated_at=now, completed_at=None, archived_at=None)
    else:
        item = get(db, args.id)
        if item["archived_at"]:
            raise ValueError(f"{args.id} is archived")
    before = item.copy()
    for field in ("project", "level", "parent_id", "title", "status", "priority", "owner",
                  "ref", "brief_path", "session_id", "target"):
        value = getattr(args, field, None)
        if value is not None:
            if isinstance(value, str):
                nullable = field in ("ref", "brief_path", "session_id", "target", "parent_id")
                value = None if nullable and not value else clean(value, field)
            item[field] = value
    if not item["title"]:
        raise ValueError("a title is required")
    if item["parent_id"]:
        if item["parent_id"] == item["id"]:
            raise ValueError("an item cannot be its own parent")
        parent = get(db, item["parent_id"])
        if parent["archived_at"] and (creating or before["parent_id"] != parent["id"]):
            raise ValueError("cannot add a child to an archived item")
        validate_edge(parent, item)
    if not creating and (item["project"], item["level"]) != (before["project"], before["level"]):
        for child in db.execute("SELECT level,project FROM items WHERE parent_id=?", (args.id,)):
            validate_edge(item, child)
    for field, opt, reset in (("done_notes", "evidence", "clear_evidence"), ("next_notes", "next", "clear_next")):
        existing = [] if getattr(args, reset, False) else item[field]
        item[field] = existing + [clean(note, opt) for note in getattr(args, opt, None) or []]
    milestones = getattr(args, "milestones", None)
    if milestones is not None:
        if milestones == "auto":
            item["milestones_done"] = item["milestones_total"] = None
        else:
            match = re.fullmatch(r"(\d+)/(\d+)", milestones)
            if not match or int(match[1]) > int(match[2]):
                raise ValueError("milestones must be DONE/TOTAL with 0 <= DONE <= TOTAL, or auto")
            item["milestones_done"], item["milestones_total"] = int(match[1]), int(match[2])
    if item["status"] in FINISHED:
        item["completed_at"] = item["completed_at"] or now
    else:
        item["completed_at"] = None
    delta = [key for key in item if before[key] != item[key] and key != "completed_at"]
    if not creating and not delta:
        return item["id"]
    item["updated_at"] = now
    for field in ("done_notes", "next_notes"):
        item[field] = json.dumps(item[field], ensure_ascii=False)
    if creating:
        columns = ", ".join(item)
        values = ", ".join(":" + key for key in item)
        db.execute(f"INSERT INTO items ({columns}) VALUES ({values})", item)
        summary = f"{item['title']} ({item['project']}, {item['status']}, {item['owner']})"
    else:
        fields = delta + ["completed_at", "updated_at"]
        assignments = ", ".join(key + "=:" + key for key in fields)
        db.execute(f"UPDATE items SET {assignments} WHERE id=:id", item)
        changes = []
        for field in delta:
            if field in ("done_notes", "next_notes"):
                notes = json.loads(item[field])
                added = notes[len(before[field]):] if notes[:len(before[field])] == before[field] else notes
                detail = " | ".join(added) or "cleared"
            else:
                detail = str(item[field] if item[field] is not None else "cleared")
            changes.append(f"{field}={detail}")
        summary = ", ".join(changes)
    record(db, item["id"], args.actor, action or ("add" if creating else "set"), summary, now)
    return item["id"]


def archive(db, ids, project, before, actor):
    if ids and before:
        raise ValueError("choose item IDs or --before")
    if ids:
        items = [get(db, key) for key in dict.fromkeys(ids)]
        if any(project and item["project"] != project for item in items):
            raise ValueError("an item is outside the selected project")
        selected = [item["id"] for item in items if not item["archived_at"]]
    else:
        deadline = cutoff(before or "1d")
        selected = [r[0] for r in db.execute("""SELECT id FROM items WHERE archived_at IS NULL
            AND completed_at < ? AND (? IS NULL OR project = ?) ORDER BY id""", (deadline, project, project))]
    now = utcstamp()
    for key in selected:
        db.execute("UPDATE items SET archived_at=?,updated_at=? WHERE id=?", (now, now, key))
        record(db, key, actor, "archive", "Archived", now)
    return selected

"""Event-driven live worker visibility and incremental JSONL journal ingestion."""

from __future__ import annotations

from contextlib import closing
from dataclasses import dataclass
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import sqlite3
import stat
import time
from typing import Any

from .domain import (
    JOURNAL_TAIL_BYTES,
    LIVE_STATES,
    MAX_ACTIVE_TOOL_CHARS,
    MAX_THOUGHTS_PER_MEMBER,
    MAX_THOUGHT_SUMMARY_CHARS,
    PULSE_EVENTS,
    ThoughtEntry,
    WorkerTelemetrySnapshot,
    clip_text,
    compute_source_hash,
    is_session_handle,
    validate_page,
)
from .store import transaction, utcstamp


MEMBER_TELEMETRY_COLUMNS = (
    ("journal_path", "TEXT"),
    ("live_state", "TEXT"),
    ("active_tool", "TEXT"),
    ("last_activity_at", "TEXT"),
    ("last_journal_offset", "INTEGER DEFAULT 0"),
)

TELEMETRY_SCHEMA = (
    """CREATE TABLE IF NOT EXISTS worker_thoughts (
        id INTEGER PRIMARY KEY,
        member_id TEXT NOT NULL REFERENCES pipe_members(id) ON DELETE CASCADE,
        task_id INTEGER REFERENCES pipe_tasks(id) ON DELETE SET NULL,
        kind TEXT NOT NULL CHECK(kind IN ('thinking', 'tool_start', 'tool_done', 'assistant_note')),
        summary TEXT NOT NULL,
        created_at TEXT NOT NULL,
        source_hash TEXT NOT NULL,
        UNIQUE(member_id, source_hash)
    )""",
    "CREATE INDEX IF NOT EXISTS worker_thoughts_member_idx ON worker_thoughts(member_id, id DESC)",
    "CREATE INDEX IF NOT EXISTS pipe_members_active_session_idx ON pipe_members(session_id) WHERE detached_at IS NULL",
)

_VENDOR_TO_CLIENT = {
    "claude": "claude",
    "claude code": "claude",
    "anthropic": "claude",
    "codex": "codex",
    "openai": "codex",
    "kimi": "kimi",
    "kimi code": "kimi",
    "qwen": "qwen",
    "qwen code": "qwen",
    "antigravity": "antigravity",
    "antigravity cli": "antigravity",
    "gemini": "antigravity",
}


@dataclass(frozen=True)
class ParsedJournalEvent:
    """One sanitized event extracted from a client JSONL journal."""

    kind: str
    summary: str
    source_hash: str
    created_at: str | None = None


@dataclass(frozen=True)
class JournalParseResult:
    """Sanitized incremental parse result without any raw tool outputs."""

    events: tuple[ParsedJournalEvent, ...]
    pending_tools: tuple[str, ...]
    turn_complete: bool
    live_state: str | None
    active_tool: str | None
    last_timestamp: str | None


def has_telemetry_schema(db: sqlite3.Connection) -> bool:
    """Return True when pipe_members telemetry columns and worker_thoughts table exist."""
    table = db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='worker_thoughts'").fetchone()
    if table is None:
        return False
    columns = {row["name"] for row in db.execute("PRAGMA table_info(pipe_members)")}
    return all(col in columns for col, _ in MEMBER_TELEMETRY_COLUMNS)


def ensure_telemetry_schema(db: sqlite3.Connection) -> None:
    """Idempotently add live worker telemetry columns, table, and indexes."""
    if has_telemetry_schema(db):
        return

    def _apply() -> None:
        has_members = db.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='pipe_members'"
        ).fetchone()
        if has_members is None:
            return
        existing = {row["name"] for row in db.execute("PRAGMA table_info(pipe_members)")}
        for column, definition in MEMBER_TELEMETRY_COLUMNS:
            if column not in existing:
                db.execute(f"ALTER TABLE pipe_members ADD COLUMN {column} {definition}")
        for statement in TELEMETRY_SCHEMA:
            db.execute(statement)

    if db.in_transaction:
        _apply()
    else:
        with transaction(db, write=True):
            _apply()


def _parse_json_line(raw: bytes) -> dict[str, Any]:
    try:
        value = json.loads(raw)
    except (ValueError, UnicodeError, RecursionError):
        return {}
    return value if isinstance(value, dict) else {}


def _short_tool_arg(tool_input: Any) -> str:
    if isinstance(tool_input, str):
        try:
            tool_input = json.loads(tool_input)
        except ValueError:
            return clip_text(tool_input, 80)
    if not isinstance(tool_input, dict):
        return ""
    for key in ("command", "CommandLine", "cmd", "file_path", "path", "Path", "filePath", "query", "pattern"):
        val = tool_input.get(key)
        if isinstance(val, str) and val.strip():
            return clip_text(val, 80)
    return ""


def format_tool_summary(name: Any, tool_input: Any = None) -> str:
    tool_name = str(name or "?").strip() or "?"
    arg = _short_tool_arg(tool_input)
    raw = f"{tool_name}({arg})" if arg else tool_name
    return clip_text(raw, MAX_ACTIVE_TOOL_CHARS)


def client_from_vendor(vendor: str | None) -> str | None:
    if not vendor:
        return None
    normalized = vendor.strip().casefold()
    if normalized in _VENDOR_TO_CLIENT:
        return _VENDOR_TO_CLIENT[normalized]
    for token, client in (
        ("claude", "claude"),
        ("codex", "codex"),
        ("kimi", "kimi"),
        ("qwen", "qwen"),
        ("antigravity", "antigravity"),
    ):
        if token in normalized:
            return client
    return None


def detect_client(path: Path, vendor: str | None = None) -> str:
    text = str(path)
    if ".claude/" in text:
        return "claude"
    if ".codex/" in text:
        return "codex"
    if ".kimi-code/" in text or path.name == "wire.jsonl":
        return "kimi"
    if ".qwen/" in text:
        return "qwen"
    if "antigravity" in text or path.name == "transcript.jsonl":
        return "antigravity"
    mapped = client_from_vendor(vendor)
    if mapped:
        return mapped
    try:
        with path.open("rb") as stream:
            first = _parse_json_line(stream.readline(65536))
    except OSError:
        return "claude"
    if first.get("type") in {"session_meta", "response_item", "event_msg"}:
        return "codex"
    if first.get("protocol_version") or first.get("type") in {"metadata", "profile.bind", "turn.prompt"}:
        return "kimi"
    if first.get("type") in {"USER_INPUT", "PLANNER_RESPONSE", "GENERIC"}:
        return "antigravity"
    return "claude"


def iter_journal_roots(home: Path, client: str | None = None):
    roots = (
        ("codex", home / ".codex/sessions", "**/*.jsonl"),
        ("codex", home / ".codex/archived_sessions", "*.jsonl"),
        ("claude", home / ".claude/projects", "*/*.jsonl"),
        ("kimi", home / ".kimi-code/sessions", "*/*/agents/main/wire.jsonl"),
        ("qwen", home / ".qwen/projects", "*/*.jsonl"),
        ("qwen", home / ".qwen/projects", "*/chats/*.jsonl"),
        ("antigravity", home / ".gemini/antigravity-cli/brain", "*/.system_generated/logs/transcript.jsonl"),
    )
    for kind, root, pattern in roots:
        if client and client != kind:
            continue
        if not root.is_dir():
            continue
        for path in root.glob(pattern):
            try:
                if not path.is_symlink() and path.is_file():
                    yield kind, path
            except OSError:
                continue


def resolve_journal_path(session_id: str | None, vendor: str | None = None, *, home: Path | None = None) -> str | None:
    """Resolve a local client JSONL journal path for session_id (fail-open, regular files only)."""
    if not session_id or not isinstance(session_id, str):
        return None
    needle = session_id.strip()
    if not needle or len(needle) < 4:
        return None
    base_home = Path.home() if home is None else Path(home)
    preferred_client = client_from_vendor(vendor)
    needle_cf = needle.casefold()

    def _search(client_filter: str | None) -> str | None:
        matches: list[tuple[int, str]] = []
        for kind, path in iter_journal_roots(base_home, client_filter):
            try:
                stem = path.parents[2].name if kind in {"kimi", "antigravity"} else path.stem
            except IndexError:
                stem = path.stem
            if needle_cf == stem.casefold() or needle_cf in stem.casefold() or needle_cf in str(path).casefold():
                try:
                    matches.append((path.stat().st_mtime_ns, str(path)))
                except OSError:
                    continue
        if not matches:
            return None
        matches.sort(reverse=True)
        return matches[0][1]

    if preferred_client:
        found = _search(preferred_client)
        if found:
            return found
    return _search(None)


def _valid_regular_file(path_value: str | Path | None) -> Path | None:
    if not path_value:
        return None
    try:
        candidate = Path(path_value).expanduser()
        st = os.lstat(candidate)
        if not stat.S_ISREG(st.st_mode):
            return None
        return candidate.resolve()
    except OSError:
        return None


def read_journal_delta(path: Path, offset: int = 0, *, max_bytes: int = JOURNAL_TAIL_BYTES) -> tuple[list[bytes], int, float | None, bool]:
    """Read newly appended complete JSONL lines from path using incremental byte offset.

    Returns (lines, new_offset, mtime_epoch, read_anything).
    Never parses more than max_bytes at once and safely handles file truncation/rotation.
    """
    try:
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    except OSError:
        return [], max(0, int(offset or 0)), None, False
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            return [], max(0, int(offset or 0)), None, False
        size = info.st_size
        mtime = info.st_mtime
        current_offset = max(0, int(offset or 0))
        if size == 0:
            return [], 0, mtime, False
        if size == current_offset:
            return [], current_offset, mtime, False

        jumped = False
        if current_offset > size:
            # File truncated or rotated.
            start = max(size - max_bytes, 0)
            jumped = start > 0
        elif size - current_offset > max_bytes:
            start = size - max_bytes
            jumped = start > 0
        else:
            start = current_offset

        with os.fdopen(fd, "rb") as stream:
            fd = -1  # Ownership transferred to stream.
            stream.seek(start)
            chunk = stream.read(size - start)
    finally:
        if fd >= 0:
            os.close(fd)

    if not chunk:
        return [], current_offset, mtime, False

    last_nl = chunk.rfind(b"\n")
    if last_nl == -1:
        # Single incomplete line being written right now; wait unless it already exceeds cap.
        if len(chunk) < max_bytes:
            return [], start if jumped else current_offset, mtime, False
        complete = chunk
        new_offset = start + len(chunk)
    else:
        complete = chunk[: last_nl + 1]
        new_offset = start + last_nl + 1

    lines = complete.splitlines()
    if jumped and lines:
        lines = lines[1:]
    return lines, new_offset, mtime, True


def parse_journal_lines(
    lines: list[bytes],
    client: str,
    *,
    max_chars: int = MAX_THOUGHT_SUMMARY_CHARS,
) -> JournalParseResult:
    """Parse 5-client JSONL records into sanitized thoughts and state (stripping all tool outputs)."""
    events: list[ParsedJournalEvent] = []
    pending: dict[str, str] = {}
    tool_names: dict[str, str] = {}
    turn_complete = False
    live_state: str | None = None
    active_tool: str | None = None
    last_timestamp: str | None = None
    tool_seq = 0

    def _add(kind: str, summary: str, anchor: str, ts: str | None) -> None:
        clipped = clip_text(summary, max_chars)
        if not clipped:
            return
        digest = compute_source_hash("journal", client, kind, anchor, clipped)
        events.append(ParsedJournalEvent(kind=kind, summary=clipped, source_hash=digest, created_at=ts))

    for raw in lines:
        item = _parse_json_line(raw)
        if not item:
            continue
        ts = item.get("timestamp") or item.get("created_at")
        ts_str = ts if isinstance(ts, str) and ts.strip() else None
        if ts_str:
            last_timestamp = ts_str

        if client == "claude":
            kind = item.get("type")
            msg = item.get("message")
            if kind not in {"user", "assistant"} or not isinstance(msg, dict):
                continue
            content = msg.get("content")
            if isinstance(content, list):
                for part in content:
                    if not isinstance(part, dict):
                        continue
                    ptype = part.get("type")
                    if ptype == "thinking" and isinstance(part.get("thinking"), str):
                        text = clip_text(part["thinking"], max_chars)
                        if text:
                            _add("thinking", text, ts_str or "", ts_str)
                            live_state = "thinking"
                            turn_complete = False
                    elif ptype == "text" and isinstance(part.get("text"), str) and kind == "assistant":
                        text = clip_text(part["text"], max_chars)
                        if text:
                            _add("assistant_note", text, ts_str or "", ts_str)
                            live_state = "thinking"
                    elif ptype == "tool_use":
                        tool_seq += 1
                        tid = str(part.get("id") or f"claude-{tool_seq}")
                        summary = format_tool_summary(part.get("name"), part.get("input"))
                        pending[tid] = summary
                        tool_names[tid] = summary
                        _add("tool_start", summary, tid, ts_str)
                        live_state = "running_tool"
                        active_tool = summary
                        turn_complete = False
                    elif ptype == "tool_result":
                        # Strictly ignore tool_result content / stdout.
                        tid = str(part.get("tool_use_id") or "")
                        tool_label = pending.pop(tid, None) or tool_names.get(tid) or "tool"
                        status_label = "error" if bool(part.get("is_error")) else "ok"
                        _add("tool_done", f"{tool_label} ({status_label})", tid or ts_str or status_label, ts_str)
                        active_tool = next(iter(pending.values()), None)
                        live_state = "running_tool" if pending else "thinking"
                        turn_complete = False
            if kind == "assistant" and msg.get("stop_reason") == "end_turn":
                pending.clear()
                active_tool = None
                live_state = "idle"
                turn_complete = True

        elif client == "codex":
            itype = item.get("type")
            body = item.get("payload") or {}
            if not isinstance(body, dict):
                continue
            if itype == "event_msg":
                ev = body.get("type")
                if ev == "task_started":
                    turn_complete = False
                    live_state = "thinking"
                elif ev in {"task_complete", "turn_aborted"}:
                    pending.clear()
                    active_tool = None
                    turn_complete = True
                    live_state = "idle"
            elif itype == "response_item":
                btype = body.get("type")
                if btype == "reasoning":
                    for summary_part in body.get("summary") or []:
                        if isinstance(summary_part, dict) and isinstance(summary_part.get("text"), str):
                            text = clip_text(summary_part["text"], max_chars)
                            if text:
                                _add("thinking", text, ts_str or "", ts_str)
                                live_state = "thinking"
                                turn_complete = False
                elif btype == "message" and body.get("role") == "assistant":
                    for part in body.get("content") or []:
                        if isinstance(part, dict) and isinstance(part.get("text"), str):
                            text = clip_text(part["text"], max_chars)
                            if text:
                                _add("assistant_note", text, ts_str or "", ts_str)
                                live_state = "thinking"
                elif btype in {"function_call", "custom_tool_call"}:
                    tool_seq += 1
                    cid = str(body.get("call_id") or f"codex-{tool_seq}")
                    summary = format_tool_summary(body.get("name"), body.get("arguments"))
                    pending[cid] = summary
                    tool_names[cid] = summary
                    _add("tool_start", summary, cid, ts_str)
                    live_state = "running_tool"
                    active_tool = summary
                    turn_complete = False
                elif btype in {"function_call_output", "custom_tool_call_output"}:
                    # Strictly ignore function_call_output / custom_tool_call_output body.
                    cid = str(body.get("call_id") or "")
                    tool_label = pending.pop(cid, None) or tool_names.get(cid) or "tool"
                    _add("tool_done", f"{tool_label} (ok)", cid or ts_str or "ok", ts_str)
                    active_tool = next(iter(pending.values()), None)
                    live_state = "running_tool" if pending else "thinking"
                    turn_complete = False

        elif client == "kimi":
            itype = item.get("type")
            if itype == "turn.prompt":
                turn_complete = False
                live_state = "thinking"
            elif itype in {"turn.ended", "prompt.completed"}:
                pending.clear()
                active_tool = None
                turn_complete = True
                live_state = "idle"
            elif itype == "context.append_loop_event":
                ev = item.get("event") or {}
                if not isinstance(ev, dict):
                    continue
                if ev.get("type") == "content.part":
                    part = ev.get("part") or {}
                    if isinstance(part, dict):
                        if part.get("type") == "think" and isinstance(part.get("think"), str):
                            text = clip_text(part["think"], max_chars)
                            if text:
                                _add("thinking", text, ts_str or "", ts_str)
                                live_state = "thinking"
                                turn_complete = False
                        elif part.get("type") == "text" and isinstance(part.get("text"), str):
                            text = clip_text(part["text"], max_chars)
                            if text:
                                _add("assistant_note", text, ts_str or "", ts_str)
                elif ev.get("type") == "tool.call":
                    tool_seq += 1
                    tid = str(ev.get("id") or f"kimi-{tool_seq}")
                    summary = format_tool_summary(ev.get("name"), ev.get("arguments"))
                    pending[tid] = summary
                    tool_names[tid] = summary
                    _add("tool_start", summary, tid, ts_str)
                    live_state = "running_tool"
                    active_tool = summary
                    turn_complete = False
                elif ev.get("type") == "tool.result":
                    # Strictly ignore tool.result payload.
                    tid = str(ev.get("toolCallId") or ev.get("id") or "")
                    tool_label = pending.pop(tid, None) or tool_names.get(tid) or "tool"
                    status_label = "error" if bool(ev.get("isError") or ev.get("is_error")) else "ok"
                    _add("tool_done", f"{tool_label} ({status_label})", tid or ts_str or status_label, ts_str)
                    active_tool = next(iter(pending.values()), None)
                    live_state = "running_tool" if pending else "thinking"
                    turn_complete = False

        elif client == "antigravity":
            itype = item.get("type")
            if itype == "USER_INPUT":
                turn_complete = False
                live_state = "thinking"
            elif itype == "PLANNER_RESPONSE":
                step_idx = item.get("step_index", tool_seq)
                thinking = item.get("thinking")
                if isinstance(thinking, str) and thinking.strip():
                    _add("thinking", thinking, f"step:{step_idx}:{ts_str or ''}", ts_str)
                    live_state = "thinking"
                    turn_complete = False
                tc = item.get("tool_calls") or []
                if isinstance(tc, list) and tc:
                    for idx, call in enumerate(tc):
                        if not isinstance(call, dict):
                            continue
                        tool_seq += 1
                        tid = f"{step_idx}:{idx}"
                        summary = format_tool_summary(call.get("name"), call.get("args"))
                        pending[tid] = summary
                        tool_names[tid] = summary
                        _add("tool_start", summary, tid, ts_str)
                    live_state = "running_tool"
                    active_tool = next(reversed(list(pending.values())), None)
                    turn_complete = False
                text = item.get("content")
                if isinstance(text, str) and text.strip():
                    _add("assistant_note", text, f"step:{step_idx}:{ts_str or ''}", ts_str)
                    live_state = "thinking"
                if not tc and item.get("status") == "DONE" and isinstance(text, str) and text.strip():
                    pending.clear()
                    active_tool = None
                    live_state = "idle"
                    turn_complete = True
            elif itype == "GENERIC":
                # Strictly ignore GENERIC content (raw tool outputs).
                if pending:
                    oldest_tid = next(iter(pending))
                    tool_label = pending.pop(oldest_tid)
                else:
                    oldest_tid = ts_str or f"ag-done-{tool_seq}"
                    tool_label = "tool"
                _add("tool_done", f"{tool_label} (ok)", oldest_tid, ts_str)
                active_tool = next(iter(pending.values()), None)
                live_state = "running_tool" if pending else "thinking"
                turn_complete = False

        else:
            # Qwen / generic JSONL format
            msg = item.get("message") if isinstance(item.get("message"), dict) else {}
            role = item.get("role") or msg.get("role") or item.get("type")
            content = item.get("content") if "content" in item else msg.get("content")
            if isinstance(content, list):
                for part in content:
                    if not isinstance(part, dict):
                        continue
                    ptype = part.get("type")
                    if ptype in {"thinking", "thought"}:
                        text = clip_text(part.get("thinking") or part.get("text") or "", max_chars)
                        if text:
                            _add("thinking", text, ts_str or "", ts_str)
                            live_state = "thinking"
                            turn_complete = False
                    elif ptype == "text" and role == "assistant":
                        text = clip_text(part.get("text") or "", max_chars)
                        if text:
                            _add("assistant_note", text, ts_str or "", ts_str)
                    elif ptype in {"tool_use", "function_call"}:
                        tool_seq += 1
                        tid = str(part.get("id") or part.get("call_id") or f"qwen-{tool_seq}")
                        summary = format_tool_summary(part.get("name"), part.get("input") or part.get("arguments"))
                        pending[tid] = summary
                        tool_names[tid] = summary
                        _add("tool_start", summary, tid, ts_str)
                        live_state = "running_tool"
                        active_tool = summary
                        turn_complete = False
                    elif ptype in {"tool_result", "function_call_output"}:
                        # Strictly ignore raw tool output content.
                        tid = str(part.get("tool_use_id") or part.get("call_id") or "")
                        tool_label = pending.pop(tid, None) or tool_names.get(tid) or "tool"
                        status_label = "error" if bool(part.get("is_error") or part.get("isError")) else "ok"
                        _add("tool_done", f"{tool_label} ({status_label})", tid or ts_str or status_label, ts_str)
                        active_tool = next(iter(pending.values()), None)
                        live_state = "running_tool" if pending else "thinking"
                        turn_complete = False
                if role == "assistant" and msg.get("stop_reason") == "end_turn":
                    pending.clear()
                    active_tool = None
                    live_state = "idle"
                    turn_complete = True
            elif isinstance(content, str) and role == "assistant":
                text = clip_text(content, max_chars)
                if text:
                    _add("assistant_note", text, ts_str or "", ts_str)
                    pending.clear()
                    active_tool = None
                    live_state = "idle"
                    turn_complete = True

    return JournalParseResult(
        events=tuple(events),
        pending_tools=tuple(pending.values()),
        turn_complete=turn_complete,
        live_state=live_state,
        active_tool=active_tool,
        last_timestamp=last_timestamp,
    )


def _prune_thoughts(db: sqlite3.Connection, member_id: str, limit: int = MAX_THOUGHTS_PER_MEMBER) -> None:
    db.execute(
        """DELETE FROM worker_thoughts
           WHERE member_id=? AND id NOT IN (
               SELECT id FROM worker_thoughts WHERE member_id=? ORDER BY id DESC LIMIT ?
           )""",
        (member_id, member_id, limit),
    )


def _insert_thoughts(
    db: sqlite3.Connection,
    member_id: str,
    task_id: int | None,
    events: list[ParsedJournalEvent] | tuple[ParsedJournalEvent, ...],
    default_timestamp: str,
) -> int:
    inserted = 0
    for event in events:
        cursor = db.execute(
            """INSERT OR IGNORE INTO worker_thoughts(member_id, task_id, kind, summary, created_at, source_hash)
               VALUES (?,?,?,?,?,?)""",
            (member_id, task_id, event.kind, event.summary, event.created_at or default_timestamp, event.source_hash),
        )
        inserted += cursor.rowcount
    if inserted:
        _prune_thoughts(db, member_id)
    return inserted


def _running_task_id(db: sqlite3.Connection, member_id: str) -> int | None:
    row = db.execute(
        "SELECT id FROM pipe_tasks WHERE member_id=? AND status='running' LIMIT 1",
        (member_id,),
    ).fetchone()
    return int(row["id"]) if row is not None else None


def _seconds_since(timestamp: str | None, now_dt: datetime) -> int | None:
    if not timestamp:
        return None
    try:
        parsed = datetime.fromisoformat(timestamp.replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=timezone.utc)
        return max(0, int((now_dt - parsed.astimezone(timezone.utc)).total_seconds()))
    except ValueError:
        return None


def _compute_verdict(
    live_state: str | None,
    *,
    pending_tools: tuple[str, ...] = (),
    seconds_since_update: int | None = None,
) -> str:
    if pending_tools:
        return "BUSY"
    if live_state in ("running_tool", "thinking"):
        return "BUSY"
    if live_state == "idle":
        return "IDLE"
    if seconds_since_update is not None and seconds_since_update <= 30:
        return "BUSY"
    return "UNKNOWN"


def _read_journal_for_member(
    journal_path: str | None,
    vendor: str | None,
    last_offset: int,
) -> tuple[JournalParseResult | None, int, float | None, bool]:
    resolved = _valid_regular_file(journal_path)
    if resolved is None:
        return None, last_offset, None, False
    lines, new_offset, mtime, read_any = read_journal_delta(resolved, last_offset)
    if not read_any:
        return None, new_offset, mtime, False
    client = detect_client(resolved, vendor)
    return parse_journal_lines(lines, client), new_offset, mtime, True


def attach_journal_path(
    db: sqlite3.Connection,
    member_id: str,
    session_id: str,
    vendor: str | None = None,
    *,
    explicit_journal: str | None = None,
    home: Path | None = None,
) -> str | None:
    """Resolve and record journal_path for a newly bound member (best-effort, fail-open)."""
    resolved = _valid_regular_file(explicit_journal)
    journal_str = str(resolved) if resolved is not None else resolve_journal_path(session_id, vendor, home=home)
    if not journal_str:
        return None
    try:
        ensure_telemetry_schema(db)
        if db.in_transaction:
            db.execute("UPDATE pipe_members SET journal_path=? WHERE id=?", (journal_str, member_id))
        else:
            with transaction(db, write=True):
                db.execute("UPDATE pipe_members SET journal_path=? WHERE id=?", (journal_str, member_id))
    except sqlite3.Error:
        return None
    return journal_str


def pulse(
    db_path: str | Path,
    *,
    session_id: str,
    event: str,
    tool: str | None = None,
    status: str | None = None,
    journal: str | None = None,
    call_id: str | None = None,
    home: Path | None = None,
) -> dict[str, Any]:
    """Ultra-fast, fail-open hook ingestion entry point.

    Exits with zero writes in ~1-3 ms for sessions not bound to ai-board.
    Never creates a missing database file.
    """
    if event not in PULSE_EVENTS:
        raise ValueError(f"unsupported pulse event {event!r}")
    if not session_id or not isinstance(session_id, str) or not session_id.strip():
        return {"matched": False}
    session_id = session_id.strip()
    path = Path(db_path).expanduser().absolute()
    try:
        st = os.lstat(path)
        if not stat.S_ISREG(st.st_mode):
            return {"matched": False}
    except OSError:
        return {"matched": False}

    try:
        with closing(sqlite3.connect(f"{path.as_uri()}?mode=rw", uri=True, timeout=0.5, isolation_level=None)) as db:
            db.row_factory = sqlite3.Row
            db.execute("PRAGMA busy_timeout=500")
            try:
                member_row = db.execute(
                    "SELECT id, pipe_id, vendor, session_name, session_id FROM pipe_members "
                    "WHERE session_id=? AND detached_at IS NULL LIMIT 1",
                    (session_id,),
                ).fetchone()
            except sqlite3.OperationalError:
                # Pre-member legacy DB or unreadable schema: zero writes.
                return {"matched": False}
            if member_row is None:
                return {"matched": False}

            db.execute("PRAGMA foreign_keys=ON")
            ensure_telemetry_schema(db)

            member = db.execute(
                "SELECT id, pipe_id, vendor, session_name, session_id, journal_path, live_state, "
                "active_tool, last_activity_at, COALESCE(last_journal_offset, 0) AS last_journal_offset "
                "FROM pipe_members WHERE id=? AND detached_at IS NULL",
                (member_row["id"],),
            ).fetchone()
            if member is None:
                return {"matched": False}

            member_id = member["id"]
            task_id = _running_task_id(db, member_id)
            explicit = _valid_regular_file(journal)
            journal_path = str(explicit) if explicit is not None else member["journal_path"]
            if not journal_path:
                journal_path = resolve_journal_path(session_id, member["vendor"], home=home)

            # Read journal delta outside any write lock so SQLite never stalls.
            last_offset = int(member["last_journal_offset"] or 0)
            if explicit is not None and str(explicit) != member["journal_path"]:
                last_offset = 0
            parsed, new_offset, _mtime, _read_any = _read_journal_for_member(journal_path, member["vendor"], last_offset)

            now = utcstamp()
            pending_events: list[ParsedJournalEvent] = list(parsed.events) if parsed else []

            if event == "pre_tool":
                clipped_tool = clip_text(tool or "tool", MAX_ACTIVE_TOOL_CHARS) or "tool"
                new_state = "running_tool"
                new_active_tool: str | None = clipped_tool
                if call_id:
                    anchor = f"call:{call_id}"
                else:
                    # Deduplicate accidental immediate double-fires while allowing repeated invocations
                    # after a prior post_tool / different tool.
                    latest = db.execute(
                        "SELECT id, kind, summary FROM worker_thoughts WHERE member_id=? ORDER BY id DESC LIMIT 1",
                        (member_id,),
                    ).fetchone()
                    if (
                        latest is not None
                        and latest["kind"] == "tool_start"
                        and latest["summary"] == clipped_tool
                        and member["live_state"] == "running_tool"
                    ):
                        anchor = f"dup:{latest['id']}"
                    else:
                        seq = latest["id"] if latest is not None else 0
                        anchor = f"seq:{seq + 1}"
                # Avoid duplicating an identical tool_start already emitted by the journal delta.
                if not any(ev.kind == "tool_start" and ev.summary == clipped_tool for ev in pending_events):
                    pending_events.append(
                        ParsedJournalEvent(
                            kind="tool_start",
                            summary=clip_text(clipped_tool, MAX_THOUGHT_SUMMARY_CHARS),
                            source_hash=compute_source_hash("pulse", "tool_start", anchor, clipped_tool),
                            created_at=now,
                        )
                    )
            elif event == "post_tool":
                done_tool = clip_text(tool or member["active_tool"] or "tool", MAX_ACTIVE_TOOL_CHARS) or "tool"
                status_label = "error" if (status or "").strip().casefold() == "error" else "ok"
                summary = clip_text(f"{done_tool} ({status_label})", MAX_THOUGHT_SUMMARY_CHARS)
                new_state = "thinking"
                new_active_tool = None
                if call_id:
                    anchor = f"call:{call_id}"
                else:
                    latest = db.execute(
                        "SELECT id, kind, summary FROM worker_thoughts WHERE member_id=? ORDER BY id DESC LIMIT 1",
                        (member_id,),
                    ).fetchone()
                    if (
                        latest is not None
                        and latest["kind"] == "tool_done"
                        and latest["summary"] == summary
                        and member["live_state"] == "thinking"
                    ):
                        anchor = f"dup:{latest['id']}"
                    else:
                        seq = latest["id"] if latest is not None else 0
                        anchor = f"seq:{seq + 1}"
                # If the journal delta already recorded a generic tool_done ("tool (ok)") for this step,
                # enrich it in place with the concrete tool name rather than duplicating it out of order.
                generic_summary = f"tool ({status_label})"
                replaced = False
                for idx, ev in enumerate(pending_events):
                    if ev.kind == "tool_done" and (ev.summary == summary or ev.summary == generic_summary):
                        pending_events[idx] = ParsedJournalEvent(
                            kind="tool_done",
                            summary=summary,
                            source_hash=ev.source_hash,
                            created_at=ev.created_at,
                        )
                        replaced = True
                        break
                if not replaced:
                    pending_events.append(
                        ParsedJournalEvent(
                            kind="tool_done",
                            summary=summary,
                            source_hash=compute_source_hash("pulse", "tool_done", anchor, summary),
                            created_at=now,
                        )
                    )
            else:
                new_state = "idle"
                new_active_tool = None

            with transaction(db, write=True):
                inserted = _insert_thoughts(db, member_id, task_id, pending_events, now)
                db.execute(
                    """UPDATE pipe_members
                       SET journal_path=?, live_state=?, active_tool=?, last_activity_at=?, last_journal_offset=?
                       WHERE id=?""",
                    (journal_path, new_state, new_active_tool, now, new_offset, member_id),
                )

            return {
                "matched": True,
                "member_id": member_id,
                "live_state": new_state,
                "active_tool": new_active_tool,
                "inserted": inserted,
            }
    except (sqlite3.Error, OSError):
        # Fail-open: never break an agent hook if SQLite is locked or unavailable.
        return {"matched": False, "skipped": True}


def _resolve_target_member(
    db: sqlite3.Connection,
    target: str | int,
    *,
    scope: dict[str, Any] | None = None,
) -> sqlite3.Row:
    target_str = str(target).strip()
    if not target_str:
        raise ValueError("provide a member ID, session ID, or task ID to peek")

    has_members = db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='pipe_members'").fetchone()
    if has_members is None:
        raise ValueError("no named workers exist in this database")

    member: sqlite3.Row | None = None
    bound_project = scope.get("project") if scope else None
    bound_pipe = scope.get("pipe") if scope else None

    if target_str.startswith("M-"):
        member = db.execute(
            """SELECT m.*, p.project AS pipe_project, p.name AS pipe_name
               FROM pipe_members m JOIN pipes p ON p.id=m.pipe_id
               WHERE m.id=?""",
            (target_str,),
        ).fetchone()
    elif is_session_handle(target_str):
        if db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='agent_bindings'").fetchone():
            binding = db.execute("SELECT scope FROM agent_bindings WHERE session=?", (target_str,)).fetchone()
            if binding is not None:
                bound = json.loads(binding["scope"])
                worker_id = bound.get("worker")
                if isinstance(worker_id, str) and worker_id.startswith("M-"):
                    member = db.execute(
                        """SELECT m.*, p.project AS pipe_project, p.name AS pipe_name
                           FROM pipe_members m JOIN pipes p ON p.id=m.pipe_id
                           WHERE m.id=?""",
                        (worker_id,),
                    ).fetchone()
    elif target_str.isdigit():
        task_id = int(target_str)
        task_row = db.execute(
            """SELECT t.member_id, t.pipe_id, p.project AS pipe_project
               FROM pipe_tasks t JOIN pipes p ON p.id=t.pipe_id
               WHERE t.id=?""",
            (task_id,),
        ).fetchone()
        if task_row is None:
            raise ValueError(f"unknown task #{task_id}")
        if bound_project is not None and task_row["pipe_project"] != bound_project:
            raise ValueError("that task is outside this agent binding")
        if bound_pipe is not None and task_row["pipe_id"] != bound_pipe:
            raise ValueError("that task is outside this agent binding")
        if not task_row["member_id"]:
            raise ValueError(f"task #{task_id} is not assigned to a named worker")
        member = db.execute(
            """SELECT m.*, p.project AS pipe_project, p.name AS pipe_name
               FROM pipe_members m JOIN pipes p ON p.id=m.pipe_id
               WHERE m.id=?""",
            (task_row["member_id"],),
        ).fetchone()
    else:
        clauses = ["m.session_id=? AND m.detached_at IS NULL"]
        params: list[Any] = [target_str]
        if bound_project is not None:
            clauses.append("p.project=?")
            params.append(bound_project)
        if bound_pipe is not None:
            clauses.append("m.pipe_id=?")
            params.append(bound_pipe)
        member = db.execute(
            f"""SELECT m.*, p.project AS pipe_project, p.name AS pipe_name
                FROM pipe_members m JOIN pipes p ON p.id=m.pipe_id
                WHERE {' AND '.join(clauses)}
                ORDER BY m.attached_at DESC LIMIT 1""",
            params,
        ).fetchone()

    if member is None:
        raise ValueError(f"unknown worker target {target_str!r}")
    if bound_project is not None and member["pipe_project"] != bound_project:
        raise ValueError("that worker is outside this agent binding")
    if bound_pipe is not None and member["pipe_id"] != bound_pipe:
        raise ValueError("that worker is outside this agent binding")
    return member


def peek(
    db: sqlite3.Connection,
    target: str | int,
    *,
    after: int = 0,
    limit: int = 10,
    scope: dict[str, Any] | None = None,
    now: datetime | None = None,
    home: Path | None = None,
) -> dict[str, Any]:
    """Refresh from journal tail if newer and return live worker status + incremental thoughts."""
    validate_page(after, limit)
    ensure_telemetry_schema(db)
    member = _resolve_target_member(db, target, scope=scope)
    member_id = member["id"]
    task_id = _running_task_id(db, member_id)

    journal_path = member["journal_path"]
    if not journal_path:
        journal_path = resolve_journal_path(member["session_id"], member["vendor"], home=home)

    last_offset = int(member["last_journal_offset"] or 0)
    parsed, new_offset, mtime, read_any = _read_journal_for_member(journal_path, member["vendor"], last_offset)

    live_state = member["live_state"]
    active_tool = member["active_tool"]
    last_activity_at = member["last_activity_at"]
    pending_tools: tuple[str, ...] = ()

    if parsed is not None:
        pending_tools = parsed.pending_tools
        now_stamp = utcstamp(now)
        # Only update live_state/active_tool from journal when new bytes were actually parsed
        # (or when live_state was previously unknown), so we never overwrite a fresher Stop hook.
        if read_any and (parsed.live_state is not None or live_state in (None, "unknown")):
            if parsed.live_state is not None:
                live_state = parsed.live_state
                active_tool = parsed.active_tool
            last_activity_at = parsed.last_timestamp or (
                utcstamp(datetime.fromtimestamp(mtime, timezone.utc)) if mtime is not None else now_stamp
            )
        try:
            with transaction(db, write=True):
                if parsed.events:
                    _insert_thoughts(db, member_id, task_id, parsed.events, now_stamp)
                db.execute(
                    """UPDATE pipe_members
                       SET journal_path=?, live_state=?, active_tool=?, last_activity_at=?, last_journal_offset=?
                       WHERE id=?""",
                    (journal_path, live_state, active_tool, last_activity_at, new_offset, member_id),
                )
        except sqlite3.Error:
            pass
    elif journal_path and not member["journal_path"]:
        try:
            with transaction(db, write=True):
                db.execute("UPDATE pipe_members SET journal_path=? WHERE id=?", (journal_path, member_id))
        except sqlite3.Error:
            pass

    if not last_activity_at and mtime is not None:
        last_activity_at = utcstamp(datetime.fromtimestamp(mtime, timezone.utc))

    rows = db.execute(
        """SELECT id, member_id, task_id, kind, summary, created_at, source_hash
           FROM worker_thoughts
           WHERE member_id=? AND id>?
           ORDER BY id ASC LIMIT ?""",
        (member_id, after, limit),
    ).fetchall()
    thoughts = tuple(
        ThoughtEntry(
            id=int(row["id"]),
            member_id=row["member_id"],
            task_id=row["task_id"],
            kind=row["kind"],
            summary=row["summary"],
            created_at=row["created_at"],
            source_hash=row["source_hash"],
        )
        for row in rows
    )
    latest_cursor = thoughts[-1].id if thoughts else after
    now_dt = (now or datetime.now(timezone.utc)).astimezone(timezone.utc)
    seconds = _seconds_since(last_activity_at, now_dt)
    effective_state = live_state if live_state in LIVE_STATES else "unknown"
    verdict = _compute_verdict(effective_state, pending_tools=pending_tools, seconds_since_update=seconds)

    snapshot = WorkerTelemetrySnapshot(
        member_id=member_id,
        pipe_id=member["pipe_id"],
        session_id=member["session_id"],
        vendor=member["vendor"],
        session_name=member["session_name"],
        task_id=task_id,
        verdict=verdict,
        live_state=effective_state,
        active_tool=active_tool,
        last_activity_at=last_activity_at,
        seconds_since_update=seconds,
        latest_cursor=latest_cursor,
        thoughts=thoughts,
    )
    return snapshot.to_dict()


def pipe_worker_summaries(db: sqlite3.Connection, pipe_id: str) -> list[dict[str, Any]]:
    """Return compact live telemetry summaries for active named workers in a pipe."""
    has_members = db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='pipe_members'").fetchone()
    if has_members is None:
        return []
    columns = {row["name"] for row in db.execute("PRAGMA table_info(pipe_members)")}
    has_live = {"live_state", "active_tool", "last_activity_at"}.issubset(columns)
    select_live = (
        "m.live_state, m.active_tool, m.last_activity_at"
        if has_live
        else "NULL AS live_state, NULL AS active_tool, NULL AS last_activity_at"
    )
    rows = db.execute(
        f"""SELECT m.id, m.vendor, m.session_name, m.session_id, {select_live},
                   (SELECT t.id FROM pipe_tasks t WHERE t.member_id=m.id AND t.status='running' LIMIT 1) AS task_id
            FROM pipe_members m
            WHERE m.pipe_id=? AND m.detached_at IS NULL
            ORDER BY m.attached_at, m.id""",
        (pipe_id,),
    ).fetchall()
    now_dt = datetime.now(timezone.utc)
    summaries: list[dict[str, Any]] = []
    for row in rows:
        state = row["live_state"] if row["live_state"] in LIVE_STATES else "unknown"
        seconds = _seconds_since(row["last_activity_at"], now_dt)
        summaries.append(
            {
                "member_id": row["id"],
                "vendor": row["vendor"],
                "session_name": row["session_name"],
                "session_id": row["session_id"],
                "task_id": row["task_id"],
                "live_state": state,
                "active_tool": row["active_tool"],
                "last_activity_at": row["last_activity_at"],
                "verdict": _compute_verdict(state, seconds_since_update=seconds),
            }
        )
    return summaries


def member_live_fields(db: sqlite3.Connection, member_id: str | None) -> dict[str, Any]:
    """Read live_state / active_tool / last_activity_at for one member (graceful on legacy DBs)."""
    if not member_id:
        return {"live_state": "unknown", "active_tool": None, "last_activity_at": None}
    columns = {row["name"] for row in db.execute("PRAGMA table_info(pipe_members)")}
    if not {"live_state", "active_tool", "last_activity_at"}.issubset(columns):
        return {"live_state": "unknown", "active_tool": None, "last_activity_at": None}
    row = db.execute(
        "SELECT live_state, active_tool, last_activity_at FROM pipe_members WHERE id=?",
        (member_id,),
    ).fetchone()
    if row is None:
        return {"live_state": "unknown", "active_tool": None, "last_activity_at": None}
    state = row["live_state"] if row["live_state"] in LIVE_STATES else "unknown"
    return {
        "live_state": state,
        "active_tool": row["active_tool"],
        "last_activity_at": row["last_activity_at"],
    }

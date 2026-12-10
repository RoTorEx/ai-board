"""Zero-dependency stdlib JSON-RPC 2.0 stdio MCP server for AI Board."""

from __future__ import annotations

from argparse import Namespace
from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import sys
from typing import Any

from . import __version__, agent_cli, exports, pipes, store, views, worker_telemetry
from .domain import REPORT_KINDS, STATUS_NAMES, TaskReceipt


SUPPORTED_PROTOCOL_VERSIONS = ("2025-06-18", "2025-03-26", "2024-11-05")
DEFAULT_PROTOCOL_VERSION = "2024-11-05"
MAX_REQUEST_BYTES = 4 * 1024 * 1024


def _annotations(*, read_only: bool, destructive: bool = False, idempotent: bool = False) -> dict[str, bool]:
    return {
        "readOnlyHint": read_only,
        "destructiveHint": destructive,
        "idempotentHint": idempotent,
        "openWorldHint": False,
    }


TOOLS: tuple[dict[str, Any], ...] = (
    {
        "name": "board_bind",
        "description": "Bind a worker or orchestrator session to an AI Board pipe or Hop project, returning an A-... session handle.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "pipe": {"type": "string", "description": "Pipe ID (P-...) to bind as worker or orchestrator."},
                "worker": {"type": "string", "description": "Legacy worker invitation (W-...)."},
                "project": {"type": "string", "description": "Hop project key or unambiguous name (for project orchestrator)."},
                "role": {"type": "string", "enum": ["worker", "orchestrator"], "description": "Role when binding with pipe (default: worker)."},
                "checkout": {"type": "string", "description": "Worker checkout directory path."},
                "vendor": {"type": "string", "description": "Agent vendor or client name (e.g. Claude, Codex, Antigravity)."},
                "session_name": {"type": "string", "description": "Human-readable session label."},
                "session_id": {"type": "string", "description": "External client session ID for live telemetry correlation."},
                "journal": {"type": "string", "description": "Optional explicit path to the client's JSONL session journal."},
            },
            "additionalProperties": False,
        },
        "annotations": _annotations(read_only=False, destructive=False, idempotent=False),
    },
    {
        "name": "board_pipe_status",
        "description": "Inspect pipe counts, active workers with live status, and optionally task summaries for a pipe or project.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "session": {"type": "string", "description": "Optional A-... session handle for scoped status."},
                "project": {"type": "string", "description": "Optional Hop project filter (when session is omitted)."},
                "pipe": {"type": "string", "description": "Optional pipe ID or name to inspect in detail."},
                "include_tasks": {"type": "boolean", "description": "Include task summaries for the selected pipe (default true when pipe is set)."},
                "after": {"type": "integer", "minimum": 0, "description": "Task pagination cursor (default 0)."},
                "limit": {"type": "integer", "minimum": 1, "maximum": 100, "description": "Max tasks to return (1-100, default 25)."},
            },
            "additionalProperties": False,
        },
        "annotations": _annotations(read_only=True, destructive=False, idempotent=True),
    },
    {
        "name": "board_take",
        "description": "Claim the next queued task for a bound worker session and return its TASK.ATTEMPT receipt and Markdown brief.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "session": {"type": "string", "description": "Bound worker session handle (A-...)."},
                "wait": {"type": "number", "minimum": 0, "maximum": 300, "description": "Seconds to wait for work (0-300, default 0)."},
                "checkout": {"type": "string", "description": "Optional checkout directory path to verify against the binding."},
            },
            "required": ["session"],
            "additionalProperties": False,
        },
        "annotations": _annotations(read_only=False, destructive=False, idempotent=False),
    },
    {
        "name": "board_resume",
        "description": "Recover the currently running task and receipt for a bound worker session.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "session": {"type": "string", "description": "Bound worker session handle (A-...)."},
                "checkout": {"type": "string", "description": "Optional checkout directory path to verify against the binding."},
            },
            "required": ["session"],
            "additionalProperties": False,
        },
        "annotations": _annotations(read_only=True, destructive=False, idempotent=True),
    },
    {
        "name": "board_report",
        "description": "Submit a progress, blocked, or done report for a claimed TASK.ATTEMPT receipt (optionally requesting review).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "session": {"type": "string", "description": "Bound worker session handle (A-...)."},
                "receipt": {"type": "string", "description": "Task receipt in TASK.ATTEMPT format."},
                "kind": {"type": "string", "enum": list(REPORT_KINDS), "description": "Report kind: progress, blocked, or done."},
                "body": {"type": "string", "description": "Markdown report content with evidence and outcome."},
                "for_review": {"type": "boolean", "description": "Mark a done report as waiting_review (default false)."},
                "checkout": {"type": "string", "description": "Optional checkout directory path to verify against the binding."},
            },
            "required": ["session", "receipt", "kind", "body"],
            "additionalProperties": False,
        },
        "annotations": _annotations(read_only=False, destructive=False, idempotent=True),
    },
    {
        "name": "board_assign",
        "description": "Create a ready task or draft in a pipe with a Markdown brief (replay-safe when request is provided).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "session": {"type": "string", "description": "Optional orchestrator A-... handle (enforces bound scope and records author)."},
                "pipe": {"type": "string", "description": "Target pipe ID (P-...) or pipe name (when session is provided)."},
                "title": {"type": "string", "description": "Single-line task title."},
                "body": {"type": "string", "description": "Markdown task brief (required unless draft is true)."},
                "draft": {"type": "boolean", "description": "Save as draft instead of queued (default false)."},
                "request": {"type": "string", "description": "Stable idempotency key to avoid duplicate creation on retry."},
            },
            "required": ["pipe", "title"],
            "additionalProperties": False,
        },
        "annotations": _annotations(read_only=False, destructive=False, idempotent=True),
    },
    {
        "name": "board_task_update",
        "description": "Update an existing pipe task: edit title/body, set draft/ready readiness, request review changes, change status, or delete.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {
                    "type": "string",
                    "enum": ["edit", "set_readiness", "request_changes", "set_status", "delete"],
                    "description": "Update operation to perform.",
                },
                "pipe": {"type": "string", "description": "Pipe ID (P-...) or pipe name (when session is provided)."},
                "task": {"type": "integer", "minimum": 1, "description": "Task numeric ID."},
                "session": {"type": "string", "description": "Optional orchestrator A-... handle for scope enforcement."},
                "title": {"type": "string", "description": "New task title (required for action=edit)."},
                "body": {"type": "string", "description": "New brief (for action=edit) or review feedback (for action=request_changes)."},
                "ready": {"type": "boolean", "description": "Target readiness (required for action=set_readiness)."},
                "status": {
                    "type": "string",
                    "enum": list(STATUS_NAMES.keys()),
                    "description": "Target workflow status (required for action=set_status).",
                },
                "agent": {"type": "string", "description": "Optional member ID (M-...) for direct reassignment."},
            },
            "required": ["action", "pipe", "task"],
            "additionalProperties": False,
        },
        "annotations": _annotations(read_only=False, destructive=True, idempotent=False),
    },
    {
        "name": "board_reports",
        "description": "Read incremental worker reports after a cursor for one pipe, along with live worker summaries.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "session": {"type": "string", "description": "Optional A-... session handle for scoped access."},
                "pipe": {"type": "string", "description": "Pipe ID or name (optional when session is pipe-scoped)."},
                "after": {"type": "integer", "minimum": 0, "description": "Report cursor ID (default 0)."},
                "limit": {"type": "integer", "minimum": 1, "maximum": 100, "description": "Max reports to return (1-100, default 25)."},
                "wait": {"type": "number", "minimum": 0, "maximum": 300, "description": "Optional seconds to wait for a new report (0-300)."},
            },
            "additionalProperties": False,
        },
        "annotations": _annotations(read_only=True, destructive=False, idempotent=True),
    },
    {
        "name": "board_worker_status",
        "description": "Check live worker liveness verdict (BUSY/IDLE/UNKNOWN), active tool, and last activity without raw tool stdout.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "target": {"type": "string", "description": "Worker member ID (M-...), client session ID, task ID, or A-... binding handle."},
                "pipe": {"type": "string", "description": "Optional pipe ID/name to list all active workers in that pipe when target is omitted."},
                "session": {"type": "string", "description": "Optional orchestrator A-... handle for scope enforcement."},
            },
            "additionalProperties": False,
        },
        "annotations": _annotations(read_only=True, destructive=False, idempotent=True),
    },
    {
        "name": "board_worker_thoughts",
        "description": "Read incremental sanitized worker thoughts and tool milestones after a cursor (strictly no raw tool stdout).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "target": {"type": "string", "description": "Worker member ID (M-...), client session ID, task ID, or A-... binding handle."},
                "session": {"type": "string", "description": "Optional orchestrator A-... handle for scope enforcement."},
                "after": {"type": "integer", "minimum": 0, "description": "Thought cursor ID; returns only newer entries (default 0)."},
                "limit": {"type": "integer", "minimum": 1, "maximum": 100, "description": "Max thoughts to return (1-100, default 10)."},
            },
            "required": ["target"],
            "additionalProperties": False,
        },
        "annotations": _annotations(read_only=True, destructive=False, idempotent=True),
    },
    {
        "name": "board_tactical_overview",
        "description": "Read the tactical board (board.db): focus attention view, project features, business portfolio, or one item's details.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "zoom": {
                    "type": "string",
                    "enum": ["focus", "features", "business", "item"],
                    "description": "View granularity (default: item if id is set, features if project is set, else focus).",
                },
                "project": {"type": "string", "description": "Optional project filter for features or business views."},
                "id": {"type": "string", "description": "Item ID (e.g. B-01) when inspecting one item."},
                "all": {"type": "boolean", "description": "Show all items needing attention in focus view (default false)."},
            },
            "additionalProperties": False,
        },
        "annotations": _annotations(read_only=True, destructive=False, idempotent=True),
    },
    {
        "name": "board_tactical_upsert",
        "description": "Mutate the tactical board (board.db): add an item, update fields, mark done/verified, or archive items.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "action": {"type": "string", "enum": ["add", "set", "done", "archive"], "description": "Tactical board mutation action."},
                "id": {"type": "string", "description": "Item ID (optional for add, required for set/done)."},
                "ids": {"type": "array", "items": {"type": "string"}, "description": "Explicit item IDs for action=archive."},
                "title": {"type": "string", "description": "Item title (required for action=add)."},
                "project": {"type": "string", "description": "Project key (default inbox for add)."},
                "level": {"type": "string", "enum": list(store.LEVELS)},
                "parent_id": {"type": "string"},
                "status": {"type": "string", "enum": list(store.STATUSES.keys())},
                "priority": {"type": "integer", "minimum": 1, "maximum": 5},
                "owner": {"type": "string"},
                "ref": {"type": "string"},
                "brief_path": {"type": "string"},
                "session_id": {"type": "string"},
                "target": {"type": "string"},
                "evidence": {"type": "array", "items": {"type": "string"}, "description": "Evidence notes to append."},
                "next": {"type": "array", "items": {"type": "string"}, "description": "Next-action notes to append."},
                "clear_evidence": {"type": "boolean"},
                "clear_next": {"type": "boolean"},
                "milestones": {"type": "string", "description": "DONE/TOTAL or 'auto'."},
                "verified": {"type": "boolean", "description": "Mark status='verified' on action=done."},
                "before": {"type": "string", "description": "Cutoff period (e.g. 1d) for bulk action=archive."},
                "actor": {"type": "string", "description": "Event actor name (default mcp)."},
            },
            "required": ["action"],
            "additionalProperties": False,
        },
        "annotations": _annotations(read_only=False, destructive=False, idempotent=False),
    },
)

TOOL_INDEX = {tool["name"]: tool for tool in TOOLS}


def resolve_databases(
    *,
    db_override: str | Path | None = None,
    tasks_db: str | Path | None = None,
    tactical_db: str | Path | None = None,
) -> tuple[Path, Path]:
    """Resolve tasks.db and board.db paths honoring explicit flags, env vars, and active home."""
    resolved_tasks: Path | None = Path(tasks_db).expanduser().absolute() if tasks_db else None
    resolved_tactical: Path | None = Path(tactical_db).expanduser().absolute() if tactical_db else None

    if db_override is not None:
        override = Path(db_override).expanduser().absolute()
        is_tactical = override.name == "board.db"
        if not is_tactical and override.is_file():
            try:
                with closing(sqlite3.connect(f"{override.as_uri()}?mode=ro", uri=True, timeout=0.5)) as probe:
                    app_id = probe.execute("PRAGMA application_id").fetchone()[0]
                    if app_id == store.APPLICATION_ID:
                        is_tactical = True
            except sqlite3.Error:
                pass
        if is_tactical and resolved_tactical is None:
            resolved_tactical = override
        elif resolved_tasks is None:
            resolved_tasks = override

    if resolved_tasks is None:
        env_tasks = os.environ.get("AI_BOARD_TASKS_DB") or os.environ.get("AI_BOARD_PIPE_DB")
        resolved_tasks = Path(env_tasks).expanduser().absolute() if env_tasks else pipes.default_db().expanduser().absolute()
    if resolved_tactical is None:
        env_tactical = os.environ.get("AI_BOARD_DB")
        resolved_tactical = Path(env_tactical).expanduser().absolute() if env_tactical else store.default_db().expanduser().absolute()
    return resolved_tasks, resolved_tactical


def _require_str(args: dict[str, Any], key: str) -> str:
    value = args.get(key)
    if not isinstance(value, str) or not value.strip():
        raise ValueError(f"parameter {key!r} must be a non-empty string")
    return value


def _opt_str(args: dict[str, Any], key: str) -> str | None:
    value = args.get(key)
    if value is None:
        return None
    if not isinstance(value, str):
        raise ValueError(f"parameter {key!r} must be a string")
    return value


def _opt_int(args: dict[str, Any], key: str, default: int) -> int:
    value = args.get(key, default)
    if isinstance(value, bool) or not isinstance(value, int):
        raise ValueError(f"parameter {key!r} must be an integer")
    return value


def _opt_float(args: dict[str, Any], key: str, default: float = 0.0) -> float:
    value = args.get(key, default)
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise ValueError(f"parameter {key!r} must be a number")
    return float(value)


def _opt_bool(args: dict[str, Any], key: str, default: bool = False) -> bool:
    value = args.get(key, default)
    if not isinstance(value, bool):
        raise ValueError(f"parameter {key!r} must be a boolean")
    return value


def _opt_str_list(args: dict[str, Any], key: str) -> list[str] | None:
    value = args.get(key)
    if value is None:
        return None
    if not isinstance(value, list) or not all(isinstance(item, str) for item in value):
        raise ValueError(f"parameter {key!r} must be an array of strings")
    return value


def _open_tasks_db(tasks_db: Path, *, initialize: bool = False) -> sqlite3.Connection:
    if not initialize and not tasks_db.is_file():
        raise ValueError("open the intended board or create a pipe there first")
    return pipes.connect(tasks_db, initialize=initialize)


def _resolve_scope(db: sqlite3.Connection, tasks_db: Path, session: str | None) -> dict[str, Any] | None:
    if session is None:
        return None
    return agent_cli.read_binding(db, tasks_db, session)


def _resolve_worker_handle(db: sqlite3.Connection, scope: dict[str, Any], checkout: str | None) -> str:
    if "worker" not in scope:
        raise ValueError("this tool requires a worker session binding")
    pipe = pipes.get_worker(db, scope["worker"])
    if (pipe["id"], pipe["project"]) != (scope["pipe"], scope["project"]):
        raise ValueError("the worker assignment changed; bind the current worker")
    target_dir = Path(checkout) if checkout is not None else Path(scope["checkout"])
    return agent_cli.worker_arguments(scope, current_dir=target_dir)


def _resolve_pipe_for_call(db: sqlite3.Connection, scope: dict[str, Any] | None, selector: str | None) -> str:
    if scope is not None:
        return agent_cli.resolve_pipe(db, scope, selector)
    if not selector:
        raise ValueError("provide a pipe ID")
    return pipes.get_pipe(db, selector)["id"]


def _call_tool(name: str, args: dict[str, Any], *, tasks_db: Path, tactical_db: Path) -> Any:
    if name == "board_bind":
        pipe_id = _opt_str(args, "pipe")
        worker_inv = _opt_str(args, "worker")
        project = _opt_str(args, "project")
        if sum(x is not None for x in (pipe_id, worker_inv, project)) != 1:
            raise ValueError("provide exactly one of 'pipe', 'worker', or 'project'")
        role = _opt_str(args, "role")
        if role is not None and role not in ("worker", "orchestrator"):
            raise ValueError("role must be 'worker' or 'orchestrator'")
        checkout = _opt_str(args, "checkout")
        bind_args = Namespace(
            pipe=pipe_id,
            worker=worker_inv,
            project=project,
            role=role,
            checkout=Path(checkout) if checkout is not None else None,
            vendor=_opt_str(args, "vendor"),
            session_name=_opt_str(args, "session_name"),
            session_id=_opt_str(args, "session_id"),
            journal=_opt_str(args, "journal"),
        )
        with closing(_open_tasks_db(tasks_db, initialize=False)) as db:
            return agent_cli.bind(db, tasks_db, bind_args)

    if name == "board_pipe_status":
        session = _opt_str(args, "session")
        project = _opt_str(args, "project")
        pipe_sel = _opt_str(args, "pipe")
        after = _opt_int(args, "after", 0)
        limit = _opt_int(args, "limit", 25)
        include_tasks = _opt_bool(args, "include_tasks", pipe_sel is not None)
        with closing(_open_tasks_db(tasks_db, initialize=False)) as db:
            scope = _resolve_scope(db, tasks_db, session)
            if scope is not None:
                base = agent_cli.status(db, scope)
                if pipe_sel is not None or (include_tasks and "worker" not in scope and scope.get("pipe")):
                    pipe_id = agent_cli.resolve_pipe(db, scope, pipe_sel)
                    page = agent_cli.task_page(
                        db, pipe_id, Namespace(after=after, limit=limit), include_drafts="worker" not in scope
                    )
                    return {
                        "status": base,
                        "pipe_id": pipe_id,
                        "workers": worker_telemetry.pipe_worker_summaries(db, pipe_id),
                        **page,
                    }
                return {"status": base}
            selected = pipes.get_pipe(db, pipe_sel)["id"] if pipe_sel else None
            view = pipes.overview(db, project, selected)
            for summary in view["pipes"]:
                summary["workers"] = worker_telemetry.pipe_worker_summaries(db, summary["id"])
            result: dict[str, Any] = {"pipes": view["pipes"]}
            if selected is not None and include_tasks:
                page = agent_cli.task_page(db, selected, Namespace(after=after, limit=limit), include_drafts=True)
                result["pipe_id"] = selected
                result["workers"] = worker_telemetry.pipe_worker_summaries(db, selected)
                result.update(page)
            return result

    if name == "board_take":
        session = _require_str(args, "session")
        wait = _opt_float(args, "wait", 0.0)
        checkout = _opt_str(args, "checkout")
        with closing(_open_tasks_db(tasks_db, initialize=False)) as db:
            scope = agent_cli.read_binding(db, tasks_db, session)
            worker = _resolve_worker_handle(db, scope, checkout)
            try:
                return agent_cli.received_task(pipes.claim(db, worker, wait))
            except pipes.RunningTaskError:
                raise ValueError(f"this worker already has a running task; call board_resume with session {session}") from None

    if name == "board_resume":
        session = _require_str(args, "session")
        checkout = _opt_str(args, "checkout")
        with closing(_open_tasks_db(tasks_db, initialize=False)) as db:
            scope = agent_cli.read_binding(db, tasks_db, session)
            worker = _resolve_worker_handle(db, scope, checkout)
            return agent_cli.received_task(pipes.current(db, worker))

    if name == "board_report":
        session = _require_str(args, "session")
        receipt = TaskReceipt.parse(_require_str(args, "receipt"))
        kind = _require_str(args, "kind")
        if kind not in REPORT_KINDS:
            raise ValueError(f"kind must be one of {', '.join(REPORT_KINDS)}")
        body = _require_str(args, "body")
        for_review = _opt_bool(args, "for_review", False)
        checkout = _opt_str(args, "checkout")
        with closing(_open_tasks_db(tasks_db, initialize=False)) as db:
            scope = agent_cli.read_binding(db, tasks_db, session)
            worker = _resolve_worker_handle(db, scope, checkout)
            return pipes.report(db, worker, receipt.task_id, receipt.attempt, kind, body, for_review=for_review)

    if name == "board_assign":
        session = _opt_str(args, "session")
        pipe_sel = _require_str(args, "pipe")
        title = _require_str(args, "title")
        draft = _opt_bool(args, "draft", False)
        body = args.get("body", "")
        if not isinstance(body, str):
            raise ValueError("parameter 'body' must be a string")
        request_key = _opt_str(args, "request")
        with closing(_open_tasks_db(tasks_db, initialize=False)) as db:
            scope = _resolve_scope(db, tasks_db, session)
            if scope is not None and "worker" in scope:
                raise ValueError("board_assign requires an orchestrator binding")
            pipe_id = _resolve_pipe_for_call(db, scope, pipe_sel)
            author = (
                scope.get("author") or pipes.session_label("Unknown vendor", "Unnamed session", session)
                if scope is not None
                else "MCP"
            )
            return pipes.enqueue(db, pipe_id, title, body, request=request_key, draft=draft, author=author)

    if name == "board_task_update":
        action = _require_str(args, "action")
        pipe_sel = _require_str(args, "pipe")
        task_id = _opt_int(args, "task", 0)
        if task_id < 1:
            raise ValueError("parameter 'task' must be a positive integer")
        session = _opt_str(args, "session")
        with closing(_open_tasks_db(tasks_db, initialize=False)) as db:
            scope = _resolve_scope(db, tasks_db, session)
            if scope is not None and "worker" in scope:
                raise ValueError("board_task_update requires an orchestrator binding")
            pipe_id = _resolve_pipe_for_call(db, scope, pipe_sel)
            if action == "edit":
                title = _require_str(args, "title")
                body = args.get("body", "")
                if not isinstance(body, str):
                    raise ValueError("parameter 'body' must be a string")
                return pipes.edit_task(db, pipe_id, task_id, title, body)
            if action == "set_readiness":
                if "ready" not in args or not isinstance(args["ready"], bool):
                    raise ValueError("parameter 'ready' (boolean) is required for set_readiness")
                return pipes.set_readiness(db, pipe_id, task_id, args["ready"])
            if action == "request_changes":
                feedback = _require_str(args, "body")
                agent = _opt_str(args, "agent")
                return pipes.request_changes(db, pipe_id, task_id, feedback, agent)
            if action == "set_status":
                raw_status = _require_str(args, "status")
                if raw_status not in STATUS_NAMES:
                    raise ValueError(f"status must be one of {', '.join(STATUS_NAMES)}")
                agent = _opt_str(args, "agent")
                return pipes.set_status(db, pipe_id, task_id, STATUS_NAMES[raw_status], agent)
            if action == "delete":
                return pipes.delete_task(db, pipe_id, task_id)
            raise ValueError(f"unsupported action {action!r}")

    if name == "board_reports":
        session = _opt_str(args, "session")
        pipe_sel = _opt_str(args, "pipe")
        after = _opt_int(args, "after", 0)
        limit = _opt_int(args, "limit", 25)
        wait = _opt_float(args, "wait", 0.0)
        with closing(_open_tasks_db(tasks_db, initialize=False)) as db:
            scope = _resolve_scope(db, tasks_db, session)
            pipe_id = _resolve_pipe_for_call(db, scope, pipe_sel)
            result = pipes.reports(db, pipe_id, after, limit, wait)
            result["workers"] = worker_telemetry.pipe_worker_summaries(db, pipe_id)
            return result

    if name == "board_worker_status":
        session = _opt_str(args, "session")
        target = _opt_str(args, "target")
        pipe_sel = _opt_str(args, "pipe")
        with closing(_open_tasks_db(tasks_db, initialize=False)) as db:
            scope = _resolve_scope(db, tasks_db, session)
            if target is not None:
                full = worker_telemetry.peek(db, target, after=0, limit=1, scope=scope)
                full.pop("thoughts", None)
                return full
            pipe_id = _resolve_pipe_for_call(db, scope, pipe_sel)
            summaries = worker_telemetry.pipe_worker_summaries(db, pipe_id)
            refreshed = []
            for entry in summaries:
                snap = worker_telemetry.peek(db, entry["member_id"], after=0, limit=1, scope=scope)
                snap.pop("thoughts", None)
                refreshed.append(snap)
            return {"pipe_id": pipe_id, "workers": refreshed}

    if name == "board_worker_thoughts":
        target = _require_str(args, "target")
        session = _opt_str(args, "session")
        after = _opt_int(args, "after", 0)
        limit = _opt_int(args, "limit", 10)
        with closing(_open_tasks_db(tasks_db, initialize=False)) as db:
            scope = _resolve_scope(db, tasks_db, session)
            return worker_telemetry.peek(db, target, after=after, limit=limit, scope=scope)

    if name == "board_tactical_overview":
        item_id = _opt_str(args, "id")
        project = _opt_str(args, "project")
        zoom = _opt_str(args, "zoom") or ("item" if item_id else "features" if project else "focus")
        show_all = _opt_bool(args, "all", False)
        if zoom not in ("focus", "features", "business", "item"):
            raise ValueError("zoom must be focus, features, business, or item")
        if (zoom == "item") != bool(item_id):
            raise ValueError("zoom='item' requires 'id'")
        if project and zoom not in ("features", "business"):
            raise ValueError("'project' requires zoom='features' or 'business'")
        if show_all and zoom != "focus":
            raise ValueError("'all' is only valid for zoom='focus'")
        scope_dict = {"zoom": zoom, "project": project, "id": item_id, "md": False, "all": show_all}
        with closing(store.connect(tactical_db)) as db:
            with store.transaction(db):
                rendered = views.render(db, scope_dict).rstrip("\n")
                payload: dict[str, Any] = {"zoom": zoom, "project": project, "id": item_id, "text": rendered}
                if zoom == "item" and item_id:
                    payload["item"] = store.get(db, item_id)
                return payload

    if name == "board_tactical_upsert":
        action = _require_str(args, "action")
        actor = _opt_str(args, "actor") or os.environ.get("AI_BOARD_ACTOR") or "mcp"
        with closing(store.connect(tactical_db)) as db:
            with store.transaction(db, write=True):
                if action == "archive":
                    ids = _opt_str_list(args, "ids") or ([_require_str(args, "id")] if args.get("id") else [])
                    archived = store.archive(db, ids, _opt_str(args, "project"), _opt_str(args, "before"), actor)
                    result_payload: dict[str, Any] = {"action": "archive", "archived": archived}
                elif action in ("add", "set", "done"):
                    if action in ("set", "done"):
                        item_id = _require_str(args, "id")
                    else:
                        item_id = _opt_str(args, "id")
                    status = _opt_str(args, "status")
                    if action == "done":
                        status = "verified" if _opt_bool(args, "verified", False) else "done"
                    if status is not None and status not in store.STATUSES:
                        raise ValueError(f"invalid status {status!r}")
                    level = _opt_str(args, "level")
                    if level is not None and level not in store.LEVELS:
                        raise ValueError(f"invalid level {level!r}")
                    priority = args.get("priority")
                    if priority is not None:
                        if isinstance(priority, bool) or not isinstance(priority, int) or not 1 <= priority <= 5:
                            raise ValueError("priority must be an integer between 1 and 5")
                    save_args = Namespace(
                        id=item_id,
                        project=_opt_str(args, "project"),
                        level=level,
                        parent_id=_opt_str(args, "parent_id"),
                        title=_opt_str(args, "title"),
                        status=status,
                        priority=priority,
                        owner=_opt_str(args, "owner"),
                        ref=_opt_str(args, "ref"),
                        brief_path=_opt_str(args, "brief_path"),
                        session_id=_opt_str(args, "session_id"),
                        target=_opt_str(args, "target"),
                        evidence=_opt_str_list(args, "evidence"),
                        next=_opt_str_list(args, "next"),
                        clear_evidence=_opt_bool(args, "clear_evidence", False),
                        clear_next=_opt_bool(args, "clear_next", False),
                        milestones=_opt_str(args, "milestones"),
                        actor=actor,
                    )
                    saved_id = store.save(
                        db,
                        save_args,
                        creating=(action == "add"),
                        action=status if action == "done" else None,
                    )
                    result_payload = {"action": action, "id": saved_id, "item": store.get(db, saved_id)}
                else:
                    raise ValueError(f"unsupported tactical action {action!r}")
            try:
                exports.refresh(db)
            except (OSError, ValueError, sqlite3.Error) as err:
                result_payload["export_warning"] = str(err)
            return result_payload

    raise KeyError(f"unknown tool: {name}")


def _jsonrpc_result(req_id: Any, result: dict[str, Any]) -> dict[str, Any]:
    return {"jsonrpc": "2.0", "id": req_id, "result": result}


def _jsonrpc_error(req_id: Any, code: int, message: str) -> dict[str, Any]:
    return {"jsonrpc": "2.0", "id": req_id, "error": {"code": code, "message": message}}


def handle_request(
    payload: dict[str, Any] | str | bytes,
    *,
    tasks_db: str | Path | None = None,
    tactical_db: str | Path | None = None,
    db_override: str | Path | None = None,
) -> dict[str, Any] | None:
    """Process one JSON-RPC 2.0 MCP request deterministically in-process.

    Returns a JSON-RPC response dict, or None for notifications (which must emit no output).
    """
    if isinstance(payload, (str, bytes)):
        try:
            message = json.loads(payload)
        except (ValueError, UnicodeError):
            return _jsonrpc_error(None, -32700, "Parse error: invalid JSON")
    else:
        message = payload

    if not isinstance(message, dict) or message.get("jsonrpc") != "2.0" or not isinstance(message.get("method"), str):
        req_id = message.get("id") if isinstance(message, dict) else None
        return _jsonrpc_error(req_id, -32600, "Invalid Request")

    method = message["method"]
    has_id = "id" in message
    req_id = message.get("id")
    params = message.get("params")

    # Notifications (no id, or notifications/*) MUST NOT produce any stdout frame.
    if not has_id or method.startswith("notifications/"):
        return None

    if params is not None and not isinstance(params, dict):
        return _jsonrpc_error(req_id, -32602, "Invalid params: expected JSON object")
    params = params or {}

    if method == "initialize":
        requested = params.get("protocolVersion")
        negotiated = requested if requested in SUPPORTED_PROTOCOL_VERSIONS else DEFAULT_PROTOCOL_VERSION
        return _jsonrpc_result(
            req_id,
            {
                "protocolVersion": negotiated,
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": {"name": "ai-board", "version": __version__},
            },
        )

    if method == "ping":
        return _jsonrpc_result(req_id, {})

    if method == "tools/list":
        return _jsonrpc_result(req_id, {"tools": list(TOOLS)})

    if method == "tools/call":
        tool_name = params.get("name")
        if not isinstance(tool_name, str) or not tool_name:
            return _jsonrpc_error(req_id, -32602, "Invalid params: 'name' must be a non-empty string")
        if tool_name not in TOOL_INDEX:
            return _jsonrpc_error(req_id, -32602, f"Unknown tool: {tool_name}")
        arguments = params.get("arguments", {})
        if arguments is None:
            arguments = {}
        if not isinstance(arguments, dict):
            return _jsonrpc_error(req_id, -32602, "Invalid params: 'arguments' must be a JSON object")
        allowed_keys = set(TOOL_INDEX[tool_name]["inputSchema"].get("properties", ()))
        unknown_keys = sorted(set(arguments) - allowed_keys)
        if unknown_keys:
            return _jsonrpc_error(req_id, -32602, f"Invalid params: unknown parameter(s) {', '.join(unknown_keys)}")

        resolved_tasks, resolved_tactical = resolve_databases(
            db_override=db_override, tasks_db=tasks_db, tactical_db=tactical_db
        )
        try:
            outcome = _call_tool(tool_name, arguments, tasks_db=resolved_tasks, tactical_db=resolved_tactical)
        except (ValueError, KeyError, sqlite3.Error, OSError, OverflowError) as error:
            return _jsonrpc_result(
                req_id,
                {
                    "content": [{"type": "text", "text": str(error)}],
                    "isError": True,
                },
            )
        return _jsonrpc_result(
            req_id,
            {
                "content": [{"type": "text", "text": json.dumps(outcome, ensure_ascii=False, separators=(",", ":"))}],
                "isError": False,
            },
        )

    return _jsonrpc_error(req_id, -32601, f"Method not found: {method}")


def serve_stdio(
    *,
    db_override: str | Path | None = None,
    tasks_db: str | Path | None = None,
    tactical_db: str | Path | None = None,
    stdin=None,
    stdout=None,
    stderr=None,
) -> int:
    """Run the newline-delimited JSON-RPC 2.0 MCP loop until EOF on stdin."""
    in_stream = sys.stdin.buffer if stdin is None else stdin
    out_stream = sys.stdout if stdout is None else stdout
    err_stream = sys.stderr if stderr is None else stderr

    try:
        while True:
            raw_line = in_stream.readline(MAX_REQUEST_BYTES + 1)
            if not raw_line:
                break
            if len(raw_line) > MAX_REQUEST_BYTES:
                # Drain remainder of oversized line safely without unbounded buffering.
                while raw_line and not raw_line.endswith(b"\n"):
                    raw_line = in_stream.readline(MAX_REQUEST_BYTES)
                response = _jsonrpc_error(None, -32600, "Request exceeds maximum allowed size")
            else:
                if isinstance(raw_line, bytes):
                    stripped = raw_line.strip()
                else:
                    stripped = raw_line.strip()
                if not stripped:
                    continue
                response = handle_request(
                    stripped,
                    db_override=db_override,
                    tasks_db=tasks_db,
                    tactical_db=tactical_db,
                )
            if response is not None:
                out_stream.write(json.dumps(response, ensure_ascii=False, separators=(",", ":")) + "\n")
                out_stream.flush()
    except KeyboardInterrupt:
        return 0
    except BrokenPipeError:
        return 0
    except Exception as exc:  # pragma: no cover - defensive boundary
        print(f"ai-board mcp: fatal error: {exc}", file=err_stream)
        return 1
    return 0

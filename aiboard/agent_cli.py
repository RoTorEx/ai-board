"""Short-lived CLI calls with a persistent project or worker binding."""

import json
import os
import re
import uuid
import subprocess
from contextlib import closing
from pathlib import Path

from . import pipes, worker_telemetry
from .domain import PULSE_EVENTS, TaskReceipt, is_session_handle, validate_page
from .pipe_cli import add_detach_parser, add_draft_parsers, claim_with_signals, input_options, read_body
from .store import clean, transaction, utcstamp


def add_parser(commands):
    root = commands.add_parser("agent", help="bind a session and work through compact JSON commands")
    actions = root.add_subparsers(dest="agent_action", required=True)
    actions.add_parser("projects", help="resolve Hop project names and paths")
    bind = actions.add_parser("bind", help="bind one worker or a project orchestrator")
    role = bind.add_mutually_exclusive_group(required=True)
    role.add_argument("--worker", help="worker invitation from the intended pipe")
    role.add_argument("--project", help="Hop project key or unambiguous name")
    role.add_argument("--pipe", help="pipe ID (P-...) to bind as a worker or orchestrator")
    bind.add_argument("--role", choices=("worker", "orchestrator"),
                      help="role when binding with --pipe (default: worker)")
    bind.add_argument("--checkout", type=Path, help="worker checkout, defaults to the current directory")
    bind.add_argument("--vendor", help="agent vendor or client, for example Codex")
    bind.add_argument("--session-name", help="name of the terminal session")
    bind.add_argument("--session-id", help="external session ID, defaults to the new AI Board binding ID")
    bind.add_argument("--journal", help="optional client JSONL journal path for live telemetry")
    actions.add_parser("status", help="check for work without taking a task").add_argument("session")
    pulse = actions.add_parser("pulse", help="record a lightweight live hook pulse for a bound worker")
    pulse.add_argument("--session-id", required=True, help="external client session ID")
    pulse.add_argument("--event", required=True, choices=PULSE_EVENTS)
    pulse.add_argument("--tool", help="active tool name and short argument summary")
    pulse.add_argument("--status", choices=("ok", "error"), help="tool completion status for post_tool")
    pulse.add_argument("--journal", help="optional path to client JSONL journal")
    pulse.add_argument("--call-id", help="optional tool call identifier for deduplication")
    peek = actions.add_parser("peek", help="inspect live worker status and incremental thoughts")
    peek.add_argument("target", nargs="+", metavar="[SESSION] TARGET",
                      help="member ID, session ID, or task ID (optionally preceded by an orchestrator SESSION)")
    peek.add_argument("--after", type=int, default=0, metavar="CURSOR")
    peek.add_argument("--limit", type=int, default=10)
    take = actions.add_parser("take", help="claim one task and return its receipt")
    take.add_argument("session")
    take.add_argument("--wait", type=float, default=0, metavar="SECONDS")
    actions.add_parser("resume", help="explicitly recover the running task").add_argument("session")
    report = actions.add_parser("report", help="report progress, a blocker or completion for a receipt")
    report.add_argument("session")
    report.add_argument("receipt", metavar="TASK.ATTEMPT")
    report.add_argument("kind", choices=pipes.REPORT_KINDS)
    report.add_argument("--for-review", action="store_true", help="send a done report and wait for review")
    input_options(report)
    tasks = actions.add_parser("tasks", help="list a page of task summaries for one pipe")
    tasks.add_argument("session")
    tasks.add_argument("pipe", nargs="?", help="pipe ID or name, required for orchestrators")
    tasks.add_argument("--after", type=int, default=0, metavar="CURSOR")
    tasks.add_argument("--limit", type=int, default=25)
    task = actions.add_parser("task", help="read one task and its full brief in the bound scope")
    task.add_argument("session")
    task.add_argument("id", type=int, metavar="TASK")
    assign = actions.add_parser("assign", help="create a ready task or a draft, replay-safe with --request")
    assign.add_argument("session")
    assign.add_argument("pipe", help="pipe ID or name in the bound project")
    assign.add_argument("title")
    assign.add_argument("--request", help="stable request key to reuse if the response is lost")
    assign.add_argument("--draft", action="store_true", help="save without making the task available to a worker")
    input_options(assign)
    add_draft_parsers(actions, scoped=True)
    add_detach_parser(actions, scoped=True)
    retry = actions.add_parser("retry", help="put a blocked or interrupted attempt back in its pipe")
    retry.add_argument("session")
    retry.add_argument("pipe", help="pipe ID or name in the bound project")
    retry.add_argument("receipt", metavar="TASK.ATTEMPT")
    reports = actions.add_parser("reports", help="read a page of reports from one pipe")
    reports.add_argument("session")
    reports.add_argument("pipe", nargs="?", help="pipe ID or name, required for orchestrators")
    reports.add_argument("--after", type=int, default=0, metavar="CURSOR")
    reports.add_argument("--limit", type=int, default=25)
    reports.add_argument("--wait", type=float, default=0, metavar="SECONDS",
                         help="wait for a new report for up to 300 seconds")


def check_page(after, limit):
    validate_page(after, limit)


def catalog(db=None):
    hop = os.environ.get("AI_BOARD_HOP") or pipes.DEFAULT_HOP
    if db is None:
        entries = pipes.projects_from_hop(hop)
    else:
        entries = pipes.projects(db, hop)
    return entries["projects"], entries["hop_error"]


def project_for(db, selector):
    entries, error = catalog(db)
    exact = [entry for entry in entries if entry["id"] == selector]
    matches = exact or [entry for entry in entries if entry["name"].casefold() == selector.casefold()]
    if len(matches) > 1:
        raise ValueError("ambiguous project name; use the Hop scope/name key")
    if not matches:
        raise ValueError(error or "the selected project is unavailable in Hop")
    return matches[0]


def git_path(directory, option):
    result = subprocess.run(["git", "-C", directory, "rev-parse", "--path-format=absolute", option],
                            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=5,
                            env={key: value for key, value in os.environ.items() if not key.startswith("GIT_")})
    return Path(result.stdout.strip()).resolve() if result.returncode == 0 else None


def checked_checkout(registered, selected):
    registered, selected = Path(registered).resolve(strict=True), selected.expanduser().resolve(strict=True)
    if not registered.is_dir() or not selected.is_dir():
        raise ValueError("the worker checkout must be a directory")
    registered_git = git_path(registered, "--show-toplevel")
    selected_git = git_path(selected, "--show-toplevel")
    if registered_git == selected_git and selected.is_relative_to(registered):
        return registered, selected_git
    if registered_git is not None and selected_git is not None and registered_git != selected_git:
        candidate = selected_git / registered.relative_to(registered_git)
        common = git_path(registered, "--git-common-dir")
        if selected.is_relative_to(candidate) and common and common == git_path(selected, "--git-common-dir"):
            return candidate, selected_git
    raise ValueError(f"select the registered project checkout at {registered} or one of its worktrees")


def file_identity(path):
    metadata = path.stat()
    return [metadata.st_dev, metadata.st_ino]


def bind(db, database, args):
    handle = f"A-{uuid.uuid4().hex[:16]}"
    identity = None
    if any(value is not None for value in (args.vendor, args.session_name, args.session_id)):
        if args.vendor is None or args.session_name is None:
            raise ValueError("provide both --vendor and --session-name for a named session")
        identity = (clean(args.vendor, "vendor"), clean(args.session_name, "session name"),
                    clean(args.session_id if args.session_id is not None else handle, "session ID"))

    invitation = args.worker
    target_pipe = None
    if args.pipe:
        target_pipe = pipes.get_pipe(db, args.pipe)
        selected_role = args.role or "worker"
        if selected_role == "worker":
            invitation = target_pipe["worker"]
    elif args.role is not None:
        if args.worker and args.role != "worker":
            raise ValueError("--worker can only bind a worker role")
        if args.project and args.role != "orchestrator":
            raise ValueError("--project can only bind an orchestrator role")

    is_worker = invitation is not None
    if is_worker:
        pipe = pipes.get_worker(db, invitation, attached=False)
        if pipe["member_id"] is not None:
            raise ValueError("use the pipe invitation to bind a session")
        project = project_for(db, pipe["project"])
        if not project["available"]:
            raise ValueError("the worker project checkout is unavailable in Hop")
        checkout, git_root = checked_checkout(project["path"], args.checkout or Path.cwd())
        scope = dict(project=project["id"], worker=invitation, pipe=pipe["id"], checkout=str(checkout),
                     checkout_id=file_identity(checkout), git_root=str(git_root) if git_root else None)
    else:
        if args.checkout is not None:
            raise ValueError("--checkout is for worker bindings")
        project = project_for(db, target_pipe["project"] if target_pipe is not None else args.project)
        scope = dict(project=project["id"], role="orchestrator", attached_at=utcstamp())
        if target_pipe is not None:
            scope["pipe"] = target_pipe["id"]
    if identity:
        scope["author"] = pipes.session_label(*identity)
        scope["vendor"], scope["session_name"], scope["session_id"] = identity
    with pipes.task_write(db) if is_worker and identity else transaction(db, write=True):
        if is_worker:
            if identity:
                scope["worker"] = pipes.attach_member(db, invitation, *identity)
            else:
                pipes.attach_worker(db, invitation)
        db.execute("CREATE TABLE IF NOT EXISTS agent_bindings (session TEXT PRIMARY KEY NOT NULL, scope TEXT NOT NULL)")
        db.execute("INSERT INTO agent_bindings VALUES (?,?)", (handle, json.dumps(dict(
            database=file_identity(database), **scope))))
    journal_path = None
    if is_worker and identity:
        journal_path = worker_telemetry.attach_journal_path(
            db,
            scope["worker"],
            identity[2],
            identity[0],
            explicit_journal=getattr(args, "journal", None),
        )
    result = dict(session=handle, project=project["id"])
    if is_worker:
        result.update(pipe=pipe["name"], pipe_id=pipe["id"], checkout=scope["checkout"])
        if identity:
            result["member_id"] = scope["worker"]
        if journal_path:
            result["journal_path"] = journal_path
    elif target_pipe is not None:
        result.update(pipe=target_pipe["name"], pipe_id=target_pipe["id"])
    if identity:
        result.update(author=scope["author"])
    return result


def read_binding(db, database, handle):
    if not is_session_handle(handle):
        raise ValueError("invalid agent session handle")
    row = None
    if db.execute("SELECT 1 FROM sqlite_master WHERE name='agent_bindings' AND type='table'").fetchone():
        row = db.execute("SELECT scope FROM agent_bindings WHERE session=?", (handle,)).fetchone()
    if row is None:
        raise ValueError("no binding for this session in this database")
    scope = json.loads(row["scope"])
    if scope.get("detached_at"):
        raise ValueError("this agent session has been detached")
    if scope["database"] != file_identity(database):
        raise ValueError("this agent session belongs to a different database")
    return scope


def resolve_pipe(db, scope, selector):
    bound_pipe = scope.get("pipe")
    if bound_pipe is not None and selector is None:
        return bound_pipe
    if selector is None:
        raise ValueError("choose a pipe in the bound project")
    row = db.execute("SELECT id FROM pipes WHERE project=? AND (id=? OR name=?) ORDER BY id=? DESC LIMIT 1",
                     (scope["project"], selector, selector, selector)).fetchone()
    if row is None or bound_pipe is not None and row["id"] != bound_pipe:
        raise ValueError("that pipe is outside this agent binding")
    return row["id"]


def worker_arguments(scope, *, current_dir=None):
    worker = scope.get("worker")
    if worker is None:
        raise ValueError("this command requires a worker binding")
    checkout = Path(scope["checkout"])
    current = (Path(current_dir).expanduser().resolve() if current_dir is not None else Path.cwd().resolve())
    if (not checkout.is_dir() or not current.is_relative_to(checkout)
            or file_identity(checkout) != scope["checkout_id"]):
        raise ValueError(f"run this worker command from the bound checkout at {checkout}")
    git_root = git_path(current, "--show-toplevel")
    if (str(git_root) if git_root else None) != scope["git_root"]:
        raise ValueError(f"run this worker command from the bound checkout at {checkout}")
    return worker


def received_task(task):
    if task is None:
        return dict(state="idle")
    return dict(receipt=f"{task['id']}.{task['attempt']}", title=task["title"], body=task["body"])


def status(db, scope):
    rows = pipes.overview(db, scope["project"], None)["pipes"]
    if "worker" not in scope:
        bound_pipe = scope.get("pipe")
        filtered = [row for row in rows if bound_pipe is None or row["id"] == bound_pipe]
        return [
            dict(
                id=row["id"],
                name=row["name"],
                drafts=row["drafts"],
                queued=row["queued"],
                running=row["running"],
                waiting_review=row["waiting_review"],
                review=row["review"],
                blocked=row["blocked"],
                done=row["done"],
                waiting=row["waiting"],
                attached=bool(row["attached_at"]),
                workers=worker_telemetry.pipe_worker_summaries(db, row["id"]),
            )
            for row in filtered
        ]
    row = next(row for row in rows if row["id"] == scope["pipe"])
    worker = pipes.get_worker(db, scope["worker"])
    busy = pipes.current(db, scope["worker"]) is not None
    state = "busy" if busy else "ready" if row["queued"] else "idle"
    live = worker_telemetry.member_live_fields(db, worker["member_id"])
    return dict(
        state=state,
        queued=row["queued"],
        blocked=row["blocked"],
        waiting_review=row["waiting_review"],
        waiting=bool(worker["waiting_until"] and worker["waiting_until"] > utcstamp()),
        live_state=live["live_state"],
        active_tool=live["active_tool"],
        last_activity_at=live["last_activity_at"],
    )


def task_page(db, pipe, args, *, include_drafts):
    check_page(args.after, args.limit)
    tasks = [dict(row) for row in db.execute("""
        SELECT id, title, status, attempt FROM pipe_tasks
        WHERE pipe_id=? AND id>? AND (? OR status!='draft') ORDER BY id LIMIT ?""",
        (pipe, args.after, include_drafts, args.limit))]
    return dict(tasks=tasks, cursor=tasks[-1]["id"] if tasks else args.after)


def task_detail(db, scope, task):
    bound_pipe = scope.get("pipe")
    hide_drafts = "worker" in scope
    row = db.execute("""
        SELECT t.*, p.name AS pipe
        FROM pipe_tasks t JOIN pipes p ON p.id=t.pipe_id
        WHERE t.id=? AND p.project=? AND (? IS NULL OR p.id=?) AND (NOT ? OR t.status!='draft')""",
        (task, scope["project"], bound_pipe, bound_pipe, hide_drafts)).fetchone()
    if row is None:
        raise ValueError("that task is outside this agent binding")
    result = {key: row[key] for key in ("id", "pipe", "title", "body", "status", "attempt")}
    if pipes.supports_members(db):
        result.update(created_at=row["created_at"], created_by=row["created_by"])
        if row["member_id"] is not None:
            labels = pipes.member_labels(db, row["pipe_id"])
            result["agent"] = next(member["label"] for member in labels if member["id"] == row["member_id"])
    return result


def receipt_parts(value):
    parsed = TaskReceipt.parse(value)
    return parsed.task_id, parsed.attempt


def perform(db, database, args, scope):
    action = args.agent_action
    if action == "projects":
        projects, error = catalog(db)
        return dict(projects=projects, hop_error=error)
    if action == "bind":
        return bind(db, database, args)
    if action == "peek":
        target = args.target[-1]
        return worker_telemetry.peek(db, target, after=args.after, limit=args.limit, scope=scope)
    if "worker" in scope:
        pipe = pipes.get_worker(db, scope["worker"])
        if (pipe["id"], pipe["project"]) != (scope["pipe"], scope["project"]):
            raise ValueError("the worker assignment changed; bind the current worker")
    if action == "status":
        return status(db, scope)
    if action in ("take", "resume", "report"):
        worker = worker_arguments(scope)
        if action == "take":
            try:
                return received_task(claim_with_signals(db, worker, args.wait))
            except pipes.RunningTaskError:
                raise ValueError(f"this pipe already has a running task; use agent resume {args.session}") from None
        if action == "resume":
            return received_task(pipes.current(db, worker))
        task, attempt = receipt_parts(args.receipt)
        return pipes.report(db, worker, task, attempt, args.kind, read_body(args), for_review=args.for_review)
    with transaction(db):
        if action == "task":
            return task_detail(db, scope, args.id)
        pipe = resolve_pipe(db, scope, args.pipe)
        if action == "tasks":
            return task_page(db, pipe, args, include_drafts="worker" not in scope)
    if action == "reports":
        result = pipes.reports(db, pipe, args.after, args.limit, args.wait)
        result["workers"] = worker_telemetry.pipe_worker_summaries(db, pipe)
        return result
    if "worker" in scope:
        raise ValueError(f"{action} requires a project orchestrator binding")
    if action == "retry":
        return pipes.retry(db, pipe, *receipt_parts(args.receipt))
    if action == "set-readiness":
        return pipes.set_readiness(db, pipe, args.task, args.state == "ready")
    if action == "edit-draft":
        return pipes.edit_draft(db, pipe, args.task, args.title, read_body(args))
    if action == "edit-task":
        return pipes.edit_task(db, pipe, args.task, args.title, read_body(args))
    if action == "set-status":
        return pipes.set_status(db, pipe, args.task, pipes.STATUS_NAMES[args.status], args.agent)
    if action == "request-changes":
        return pipes.request_changes(db, pipe, args.task, read_body(args), args.agent)
    if action == "delete-task":
        return pipes.delete_task(db, pipe, args.task)
    if action == "detach-agent":
        return pipes.detach_member(db, pipe, args.agent)
    author = scope.get("author") or pipes.session_label("Unknown vendor", "Unnamed session", args.session)
    return pipes.enqueue(db, pipe, args.title, read_body(args), request=args.request, draft=args.draft, author=author)


def run(args):
    database = Path(args.db).expanduser().absolute()
    if args.agent_action == "pulse":
        result = worker_telemetry.pulse(
            database,
            session_id=args.session_id,
            event=args.event,
            tool=args.tool,
            status=args.status,
            journal=args.journal,
            call_id=args.call_id,
        )
        return json.dumps(result, ensure_ascii=False, separators=(",", ":"))
    if args.agent_action == "projects" and not database.is_file():
        projects, error = catalog(None)
        return json.dumps(dict(projects=projects, hop_error=error), ensure_ascii=False, separators=(",", ":"))
    if not database.is_file():
        raise ValueError("open the intended board or create a pipe there first")
    handle = getattr(args, "session", None)
    if args.agent_action == "peek":
        if len(args.target) == 2:
            handle = args.target[0]
        elif len(args.target) != 1:
            raise ValueError("use: agent peek [SESSION] TARGET")
    with closing(pipes.connect(database, initialize=False)) as db:
        scope = read_binding(db, database, handle) if handle is not None else None
        result = perform(db, database, args, scope)
    return json.dumps(result, ensure_ascii=False, separators=(",", ":"))

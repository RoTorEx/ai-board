"""CLI and machine-readable views for project pipes."""

import json
import os
import signal
import sys
from pathlib import Path

from . import pipes


def input_options(parser):
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--text", help="inline Markdown")
    source.add_argument("--file", help="read Markdown from a UTF-8 file or - for stdin")


def add_draft_parsers(actions, *, scoped=False):
    readiness = actions.add_parser("set-readiness", help="mark a task ready or return it to draft before pickup")
    edit = actions.add_parser("edit-draft", help="update the title and instructions of a draft")
    edit_any = actions.add_parser("edit-task", help="update the title and instructions of a draft or ready task")
    status = actions.add_parser("set-status", help="change a task's workflow status")
    changes = actions.add_parser("request-changes", help="append review feedback and return a task to work")
    delete_t = actions.add_parser("delete-task", help="delete an inactive task and its reports")
    for parser in (readiness, edit, edit_any, status, changes, delete_t):
        if scoped:
            parser.add_argument("session")
        parser.add_argument("pipe")
        parser.add_argument("task", type=int, metavar="TASK")
    readiness.add_argument("state", choices=("draft", "ready"))
    for parser in (edit, edit_any):
        parser.add_argument("title")
        input_options(parser)
    status.add_argument("status", choices=pipes.STATUS_NAMES)
    status.add_argument("--agent", help="connected agent ID for a manual In Progress assignment")
    changes.add_argument("--agent", help="connected agent ID for a direct In Progress reassignment")
    input_options(changes)


def add_detach_parser(actions, *, scoped=False):
    detach = actions.add_parser("detach-agent", help="disconnect an agent from one pipe")
    if scoped:
        detach.add_argument("session")
    detach.add_argument("pipe")
    detach.add_argument("agent")


def add_parser(commands):
    root = commands.add_parser("pipe", help="project task inboxes and worker reports")
    actions = root.add_subparsers(dest="pipe_action", required=True)
    catalog = actions.add_parser("projects", help="Hop project registry")
    catalog.add_argument("--hop", default=os.environ.get("AI_BOARD_HOP") or str(pipes.DEFAULT_HOP))
    create = actions.add_parser("create", help="create a named pipe for a project")
    create.add_argument("project")
    create.add_argument("name")
    rename = actions.add_parser("rename", help="rename an existing pipe")
    rename.add_argument("pipe")
    rename.add_argument("name")
    actions.add_parser("delete", help="delete an idle pipe and its tasks").add_argument("pipe")
    actions.add_parser("clear-done", help="remove completed tasks from a pipe").add_argument("pipe")
    overview = actions.add_parser("list", help="pipe status and optionally one inbox and outbox")
    overview.add_argument("--project")
    overview.add_argument("--selected", metavar="PIPE")
    overview.add_argument("--known-detail", metavar="REVISION", help="omit selected detail when this revision matches")
    actions.add_parser("invite", help="get the worker reference for a pipe").add_argument("pipe")
    actions.add_parser("replace-worker", help="retire the current worker reference").add_argument("pipe")
    assign = actions.add_parser("enqueue", help="create a ready task or a draft")
    assign.add_argument("pipe")
    assign.add_argument("title")
    assign.add_argument("--draft", action="store_true", help="save without making the task available to a worker")
    input_options(assign)
    add_draft_parsers(actions)
    add_detach_parser(actions)
    actions.add_parser("detach-orchestrator", help="disconnect an orchestrator session").add_argument("session")
    actions.add_parser("attach", help="join a pipe and get worker instructions").add_argument("worker")
    pick = actions.add_parser("claim", help="claim one task or return JSON null")
    pick.add_argument("worker")
    pick.add_argument("--wait", type=float, default=0, metavar="SECONDS", help="wait for work for up to 300 seconds")
    actions.add_parser("current", help="recover the running task after a restart").add_argument("worker")
    report = actions.add_parser("report", help="append a report for the claimed task and attempt")
    report.add_argument("worker")
    report.add_argument("task", type=int)
    report.add_argument("attempt", type=int)
    report.add_argument("kind", choices=pipes.REPORT_KINDS)
    report.add_argument("--for-review", action="store_true", help="send a done report and wait for review")
    input_options(report)
    reports = actions.add_parser("reports", help="read new reports in chronological order")
    reports.add_argument("pipe")
    reports.add_argument("--after", type=int, default=0, metavar="CURSOR")
    reports.add_argument("--limit", type=int, default=25)
    retry = actions.add_parser("retry", help="requeue a running or blocked task")
    retry.add_argument("pipe")
    retry.add_argument("task", type=int)
    retry.add_argument("attempt", type=int)


def read_body(args):
    if args.text is not None:
        return args.text
    if args.file == "-":
        return sys.stdin.read()
    return Path(args.file).expanduser().read_text(encoding="utf-8")


def worker_instructions(pipe, worker):
    return f"""Attached to {pipe['name']} ({pipe['id']}) in project {pipe['project']}.
Confirm that you are in the intended checkout for this project before working. Report a mismatch as blocked.
Use the same AI Board command prefix and database as for attach.
- `pipe claim {worker} --wait 60` claims one task, or returns null on timeout.
- `pipe current {worker}` recovers the running task if you resume this worker.
- `pipe report {worker} TASK ATTEMPT done --text 'Result and evidence'` submits the result.
  Use the task's id and attempt. Other report kinds are progress and blocked. Use --file for longer reports.
After a done or blocked report, claim the next task. When a wait returns null, tell the operator you are idle.
"""


def terminate_claim(signum, _frame):
    raise SystemExit(128 + signum)


def claim_with_signals(db, worker, wait):
    previous = signal.signal(signal.SIGTERM, terminate_claim)
    try:
        return pipes.claim(db, worker, wait)
    except KeyboardInterrupt:
        raise SystemExit(130) from None
    finally:
        signal.signal(signal.SIGTERM, previous)


def run(db, args):
    action = args.pipe_action
    if action == "attach":
        return worker_instructions(pipes.attach(db, args.worker), args.worker).rstrip()
    if action == "projects":
        result = pipes.projects(db, args.hop)
    elif action == "create":
        result = pipes.create(db, args.project, args.name)
    elif action == "rename":
        result = pipes.rename_pipe(db, args.pipe, args.name)
    elif action == "delete":
        result = pipes.delete_pipe(db, args.pipe)
    elif action == "clear-done":
        result = pipes.clear_done(db, args.pipe)
    elif action == "list":
        result = pipes.overview(db, args.project, args.selected, args.known_detail)
    elif action == "invite":
        result = dict(worker=pipes.invite(db, args.pipe))
    elif action == "replace-worker":
        result = pipes.replace_worker(db, args.pipe)
    elif action == "enqueue":
        result = pipes.enqueue(db, args.pipe, args.title, read_body(args), draft=args.draft)
    elif action == "set-readiness":
        result = pipes.set_readiness(db, args.pipe, args.task, args.state == "ready")
    elif action == "edit-draft":
        result = pipes.edit_draft(db, args.pipe, args.task, args.title, read_body(args))
    elif action == "edit-task":
        result = pipes.edit_task(db, args.pipe, args.task, args.title, read_body(args))
    elif action == "set-status":
        result = pipes.set_status(db, args.pipe, args.task, pipes.STATUS_NAMES[args.status], args.agent)
    elif action == "request-changes":
        result = pipes.request_changes(db, args.pipe, args.task, read_body(args), args.agent)
    elif action == "delete-task":
        result = pipes.delete_task(db, args.pipe, args.task)
    elif action == "detach-agent":
        result = pipes.detach_member(db, args.pipe, args.agent)
    elif action == "detach-orchestrator":
        result = pipes.detach_orchestrator(db, args.session)
    elif action == "claim":
        result = claim_with_signals(db, args.worker, args.wait)
    elif action == "current":
        result = pipes.current(db, args.worker)
    elif action == "report":
        result = pipes.report(db, args.worker, args.task, args.attempt, args.kind, read_body(args),
                              for_review=args.for_review)
    elif action == "reports":
        result = pipes.reports(db, args.pipe, args.after, args.limit)
    else:
        result = pipes.retry(db, args.pipe, args.task, args.attempt)
    return json.dumps(result, ensure_ascii=False, separators=(",", ":"))

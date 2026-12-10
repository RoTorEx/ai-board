"""CLI entry point. Global options are accepted on either side of the command."""

import argparse
import json
import os
import sqlite3
import subprocess
import sys
from contextlib import closing
from pathlib import Path

from . import __version__, agent_cli, distribution, exports, mcp_server, pipe_cli, pipes, store, views


COMMANDS = {"list", "business", "show", "next", "log", "render", "add", "set", "done", "archive", "export", "version", "update", "install-cli", "pipe", "agent", "mcp"}


def scope_options(parser):
    parser.add_argument("--zoom", choices=("focus", "features", "business", "item"))
    parser.add_argument("--project")
    parser.add_argument("--id", "--item", dest="item_id", help="item for the detail view")
    parser.add_argument("--all", action="store_true", help="show every item needing user attention in the focus view")


def item_options(parser, creating=False):
    if creating:
        parser.add_argument("title_arg", nargs="?", metavar="TITLE")
        parser.add_argument("--id", help="default: next B-number")
    else:
        parser.add_argument("id", metavar="ID")
    parser.add_argument("--title")
    parser.add_argument("--project", help="default for new items: inbox")
    parser.add_argument("--level", choices=store.LEVELS)
    parser.add_argument("--parent", "--parent-id", dest="parent_id")
    parser.add_argument("--status", choices=store.STATUSES)
    parser.add_argument("--priority", type=int, choices=range(1, 6))
    for field in ("owner", "ref", "brief-path", "target", "session-id"):
        parser.add_argument("--" + field)
    parser.add_argument("--evidence", "--done-note", action="append", help="append one evidence note (repeatable)")
    parser.add_argument("--next", "--next-note", action="append", help="append one next action (repeatable)")
    if not creating:
        parser.add_argument("--clear-next", action="store_true", help="clear old next notes before appending")
        parser.add_argument("--clear-evidence", action="store_true")
    parser.add_argument("--milestones", help="explicit leaf progress DONE/TOTAL, or auto for note counts")


class HelpParser(argparse.ArgumentParser):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, add_help=False, **kwargs)
        self.add_argument("--help", action="help", help="show this help message and exit")


def global_options(parser):
    parser.add_argument("-V", "--version", action="version", version=f"ai-board {__version__}")
    parser.add_argument("-v", "--verbose", action="store_true", help="show diagnostic context on stderr")
    parser.add_argument("--db", help="SQLite path (or AI_BOARD_DB)")
    parser.add_argument("--actor", help="event author (or AI_BOARD_ACTOR, default user)")


def parser():
    top = HelpParser(prog="ai-board", description="Local work board. Use ai-board PROJECT to open a project.",
                                  epilog="Use ai-board COMMAND --help for options.")
    global_options(top)
    scope_options(top)
    commands = top.add_subparsers(dest="command")
    commands.add_parser("version", help="print the installed version")
    updater = commands.add_parser("update", help="install the latest stable release in the active home")
    destination = updater.add_mutually_exclusive_group()
    destination.add_argument("--dir", type=Path, help="installation root")
    destination.add_argument("--toolbelt", action="store_true", help="select the personal Toolbelt home")
    installer = commands.add_parser("install-cli", help="install this packaged CLI into the selected home")
    install_dest = installer.add_mutually_exclusive_group()
    install_dest.add_argument("--dir", type=Path, help="installation root")
    install_dest.add_argument("--toolbelt", action="store_true", help="select the personal Toolbelt home")
    scope_options(commands.add_parser("list", help="focus, project features or business initiatives"))
    business = commands.add_parser("business", help="portfolio of business initiatives")
    business.add_argument("--project")
    show = commands.add_parser("show", help="item, gates and recent events")
    show.add_argument("id", metavar="ID")
    output = commands.add_parser("render", help="render a view to stdout or a Quick Look file")
    scope_options(output)
    output.add_argument("--out")
    output.add_argument("--md", action="store_true")
    pickup = commands.add_parser("next", help="next ready item and original brief")
    pickup.add_argument("--project")
    pickup.add_argument("--owner")
    log = commands.add_parser("log", help="chronological change log, newest first")
    log.add_argument("--project")
    log.add_argument("--since", help="relative period or ISO date/time")
    item_options(commands.add_parser("add", help="add one item"), creating=True)
    item_options(commands.add_parser("set", help="update one item"))
    done = commands.add_parser("done", help="mark done or verified")
    done.add_argument("id", metavar="ID")
    done.add_argument("--verified", action="store_true")
    done.add_argument("--evidence", action="append")
    archive = commands.add_parser("archive", help="archive IDs, or completed items older than a cutoff")
    archive.add_argument("ids", nargs="*", metavar="ID")
    archive.add_argument("--project")
    archive.add_argument("--before", help="default for bulk archive: 1d")
    export = commands.add_parser("export", help="register and refresh Quick Look files")
    actions = export.add_subparsers(dest="operation", required=True)
    add = actions.add_parser("add")
    add.add_argument("name")
    add.add_argument("--out", required=True)
    scope_options(add)
    add.add_argument("--md", action="store_true")
    actions.add_parser("rm").add_argument("name")
    actions.add_parser("list")
    actions.add_parser("refresh")
    pipe_cli.add_parser(commands)
    agent_cli.add_parser(commands)
    mcp_cmd = commands.add_parser("mcp", help="run the built-in stdio MCP server")
    mcp_cmd.add_argument("--tasks-db", help="override tasks.db path for pipe/worker tools")
    mcp_cmd.add_argument("--tactical-db", help="override board.db path for tactical board tools")
    return top


def arguments(argv):
    # Resolve global options before expanding the positional project shorthand.
    global_parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    global_options(global_parser)
    common, rest = global_parser.parse_known_args(argv)
    if rest and not rest[0].startswith("-") and rest[0] not in COMMANDS:
        rest = ["list", "--project", rest[0], *rest[1:]]
    args = parser().parse_args(rest)
    if args.command == "mcp":
        args.db_override = common.db
        tasks_db, _ = mcp_server.resolve_databases(
            db_override=common.db,
            tasks_db=getattr(args, "tasks_db", None),
            tactical_db=getattr(args, "tactical_db", None),
        )
        args.db = tasks_db
    elif args.command in ("pipe", "agent"):
        args.db = (common.db or os.environ.get("AI_BOARD_TASKS_DB")
                   or os.environ.get("AI_BOARD_PIPE_DB") or pipes.default_db())
    else:
        args.db = common.db or os.environ.get("AI_BOARD_DB") or store.default_db()
    args.actor = common.actor or os.environ.get("AI_BOARD_ACTOR") or "user"
    args.verbose = common.verbose
    return args


def scope_of(args):
    project, key = getattr(args, "project", None), getattr(args, "item_id", None)
    if args.command == "show":
        key = args.id
    zoom = getattr(args, "zoom", None) or ("item" if key else "features" if project else "focus")
    if args.command == "business":
        zoom = "business"
    if (zoom == "item") != bool(key):
        raise ValueError("the item view requires --id ID")
    if project and zoom not in ("features", "business"):
        raise ValueError("--project requires the features or business view")
    scope = dict(zoom=zoom, project=project, id=key, md=getattr(args, "md", False))
    if getattr(args, "all", False):
        if zoom != "focus":
            raise ValueError("--all is for the focus view")
        scope["all"] = True
    return scope


def mutate(db, args):
    cmd = args.command
    if cmd == "add":
        if args.title_arg and args.title:
            raise ValueError("supply the title once")
        args.title = args.title or args.title_arg
        return store.save(db, args, creating=True)
    if cmd == "set":
        return store.save(db, args)
    if cmd == "done":
        args.status = "verified" if args.verified else "done"
        return store.save(db, args, action=args.status)
    if cmd == "archive":
        keys = store.archive(db, args.ids, args.project, args.before, args.actor)
        return "Archived " + (", ".join(keys) or "0 items")
    if args.operation == "rm":
        if not db.execute("DELETE FROM exports WHERE name=?", (args.name,)).rowcount:
            raise ValueError(f"unknown export {args.name!r}")
        return f"Unregistered {args.name}"
    name = store.clean(args.name, "name")
    path = exports.destination(db, args.out)
    scope = scope_of(args)
    views.render(db, scope)  # Reject a missing drill-down before registering it.
    db.execute("INSERT INTO exports(name,scope_json,out_path) VALUES (?,?,?)", (name, json.dumps(scope), str(path)))
    return f"Registered {name} → {path}"


def run(db, args):
    cmd = args.command
    if cmd in ("add", "set", "done", "archive") or cmd == "export" and args.operation in ("add", "rm"):
        with store.transaction(db, write=True):
            result = mutate(db, args)
        try:
            exports.refresh(db)
        except (OSError, ValueError, sqlite3.Error) as error:
            raise ValueError(f"{result} committed. {error}. Repair the target and run ai-board export refresh.") from None
        return result
    if cmd == "export" and args.operation == "refresh":
        exports.refresh(db)
        return "Exports refreshed."
    if cmd == "render" and args.out:
        return str(exports.output(db, args.out, scope_of(args)))
    with store.transaction(db):
        if cmd == "export":
            return "\n".join(f"{r['name']}  {r['out_path']}  {r['scope_json']}"
                             for r in db.execute("SELECT * FROM exports ORDER BY name")) or "No registered exports."
        if cmd == "next":
            return views.next_item(db, args.project, args.owner)
        if cmd == "log":
            since = store.cutoff(args.since) if args.since else None
            return views.history(views.event_rows(db, since=since, project=args.project))
        return views.render(db, scope_of(args)).rstrip("\n")


def main(argv=None):
    args = arguments(sys.argv[1:] if argv is None else argv)
    if args.verbose:
        print(f"AI Board database: {Path(args.db).expanduser()}", file=sys.stderr)
    # The database, WAL, SHM and rendered notes are local to the invoking user.
    os.umask(0o077)
    try:
        if args.command == "version":
            print(f"ai-board {__version__}")
            return 0
        if args.command == "update":
            root = Path.home() / ".toolbelt/ai-board" if args.toolbelt else args.dir or distribution.active_home()
            print(distribution.update(root))
            return 0
        if args.command == "install-cli":
            use_toolbelt = args.toolbelt or (args.dir is None and distribution.active_home() == distribution.toolbelt_home())
            root = distribution.toolbelt_home() if use_toolbelt else args.dir or distribution.public_home()
            installed = distribution.install_zipapp_to(root, source_zipapp=sys.argv[0], create_launcher=use_toolbelt)
            print(installed)
            return 0
        if args.command == "mcp":
            return mcp_server.serve_stdio(
                db_override=getattr(args, "db_override", None),
                tasks_db=getattr(args, "tasks_db", None),
                tactical_db=getattr(args, "tactical_db", None),
            )
        if args.command == "agent":
            print(agent_cli.run(args))
            return 0
        if args.command == "pipe":
            with closing(pipes.connect(args.db)) as db:
                print(pipe_cli.run(db, args))
            return 0
        with closing(store.connect(args.db)) as db:
            print(run(db, args))
    except (ValueError, sqlite3.Error, OSError, OverflowError, subprocess.SubprocessError) as error:
        print(f"ai-board: {error}", file=sys.stderr)
        return 1
    return 0

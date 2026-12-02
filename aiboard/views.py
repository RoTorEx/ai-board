"""Consistent read views. Project and business rows link to stable drill-down IDs."""

from collections import defaultdict
from datetime import datetime, timedelta, timezone
import re

from .layout import expand_tabs, table
from .store import FINISHED, STATUSES, WARSAW, get, unpack, user_owners, utcstamp


def local_time(stamp):
    return datetime.fromisoformat(stamp).astimezone(WARSAW).strftime("%Y-%m-%d %H:%M %Z")


def needs_user(item, owners):
    return (item["status"] in {"blocked", "to_agree", "waiting"}
            or item["owner"].casefold() in owners and item["status"] in {"in_progress", "recheck", "ready"})


ORDER = {status: position for position, status in enumerate(STATUSES)}


def order(item):
    return ORDER[item["status"]], item["priority"], item["id"]


def bar(done, total):
    filled = (12 * done + total // 2) // total if total else 0
    return "█" * filled + "░" * (12 - filled) + f" {done}/{total}"


class Board:
    def __init__(self, db):
        self.items = {row["id"]: unpack(row) for row in db.execute("SELECT * FROM items")}
        self.children = defaultdict(list)
        for item in self.items.values():
            if item["parent_id"]:
                self.children[item["parent_id"]].append(item)
        self.active = sorted((i for i in self.items.values() if not i["archived_at"]), key=order)

    def progress(self, item):
        children = self.children.get(item["id"], ())
        if children:
            return sum(c["status"] in FINISHED for c in children), len(children)
        if item["milestones_total"] is not None:
            return item["milestones_done"], item["milestones_total"]
        done = len(item["done_notes"])
        return done, done + len(item["next_notes"])

    def rows(self, items, portfolio=False):
        rows = []
        for i in items:
            title = f"{i['id']}  {i['title']}"
            if portfolio:
                title += "\n" + i["project"]
            notes = ["✓ " + n for n in i["done_notes"]] + ["→ " + n for n in i["next_notes"]]
            rows.append([STATUSES[i["status"]], f"{i['priority']} · {i['owner']}", title,
                         bar(*self.progress(i)), "\n".join(notes) or "—"])
        return table(["Status", "Prio/Owner", "Feature/Task", "Progress", "Done & Next"],
                     [21, 13, 17, 17, 33], rows)


def event_rows(db, since=None, project=None, item_id=None, limit=None):
    query = "SELECT e.* FROM events e JOIN items i ON i.id=e.item_id WHERE 1=1"
    params = []
    for condition, value in (("e.at >= ?", since), ("i.project = ?", project), ("e.item_id = ?", item_id)):
        if value is not None:
            query += " AND " + condition
            params.append(value)
    query += " ORDER BY e.id DESC"
    if limit is not None:
        query += " LIMIT ?"
        params.append(limit)
    return list(db.execute(query, params))


def history(rows):
    return "\n".join(f"{local_time(r['at'])}  {r['actor']} · {r['action']} · {r['item_id']}  {r['summary']}"
                     for r in rows) or "No events."


def focus(db, board, show_all=False):
    owners = user_owners(db)
    agent_exclusions = owners | {"unassigned"}
    needs = [i for i in board.active if needs_user(i, owners)]
    blocks = ["NEEDS USER"]
    if needs:
        rows = [[STATUSES[i["status"]], i["project"], i["id"] + "  " + i["title"],
                 i["next_notes"][0] if i["next_notes"] else "Open item for details."]
                for i in (needs if show_all else needs[:5])]
        blocks.append(table(["Status", "Project", "Item", "Next action"], [21, 13, 21, 37], rows))
        if len(needs) > len(rows):
            blocks.append(f"{len(needs) - len(rows)} more · ai-board --all")
    else:
        blocks.append("No items need user.")
    active_projects = sorted({i["project"] for i in board.active if i["status"] not in FINISHED})
    pulse = []
    for project in active_projects:
        items = [i for i in board.active if i["project"] == project]
        # Count deliverables at their lowest project level, including completed archived leaves.
        leaves = [i for i in board.items.values() if i["project"] == project
                  and (not i["archived_at"] or i["status"] in FINISHED)
                  and not any(child["project"] == project for child in board.children.get(i["id"], ()))]
        completed = sum(i["status"] in FINISHED for i in leaves)
        agents = {i["owner"].casefold() for i in items if i["owner"].casefold() not in agent_exclusions
                  and i["status"] in {"in_progress", "recheck"}}
        pulse.append([project, bar(completed, len(leaves)), str(len(agents)),
                      str(sum(needs_user(i, owners) for i in items))])
    blocks.extend(["", "PROJECTS PULSE",
                   table(["Project", "Progress", "Active agents", "Needs User"], [20, 20, 13, 10], pulse)
                   if pulse else "No active projects."])
    now = datetime.now(timezone.utc)
    today = now.astimezone(WARSAW).date()
    done = sum(bool(i["completed_at"]) and datetime.fromisoformat(i["completed_at"]).astimezone(WARSAW).date() == today
               for i in board.items.values())
    archived = sum(bool(i["archived_at"]) for i in board.items.values())
    changed = db.execute("SELECT COUNT(DISTINCT item_id) FROM events WHERE at >= ?",
                         (utcstamp(now - timedelta(hours=1)),)).fetchone()[0]
    blocks.extend(["", f"🟢 Done today: {done} · 📦 Archived: {archived} · 🕒 Changed last 1h: {changed}"])
    return "\n".join(blocks)


def show(db, board, item_id):
    item = get(db, item_id)
    blocks = [f"{item_id}  {item['title']}", f"{STATUSES[item['status']]} · {bar(*board.progress(item))}"]
    for field in ("project", "level", "parent_id", "priority", "owner", "ref", "brief_path", "target", "session_id",
                  "created_at", "updated_at", "completed_at", "archived_at"):
        value = item[field]
        if value and field.endswith("_at"):
            value = local_time(value)
        blocks.append(f"{field:12}  {value if value is not None else '—'}")
    blocks += ["", *("✓ " + n for n in item["done_notes"]), *("→ " + n for n in item["next_notes"])]
    children = board.children.get(item_id, ())
    if children:
        visible = sorted((c for c in children if not c["archived_at"]), key=order)
        blocks += ["", "CHILD TASKS / GATES", board.rows(visible)]
        if len(visible) < len(children):
            blocks.append(f"📦 Archived children: {len(children) - len(visible)}")
    blocks.extend(["", "RECENT EVENTS", history(event_rows(db, item_id=item_id, limit=8))])
    return "\n".join(blocks)


def render(db, scope):
    board = Board(db)
    zoom, project = scope["zoom"], scope.get("project")
    if zoom == "focus":
        result = focus(db, board, scope.get("all", False))
    elif zoom == "item":
        result = show(db, board, scope["id"])
    else:
        def included(item):
            if project and item["project"] != project:
                return False
            if zoom == "business":
                return item["level"] == "business"
            if item["level"] != "task" or not item["parent_id"]:
                return item["level"] != "business"
            return bool(board.items[item["parent_id"]]["archived_at"])

        rows = [i for i in board.active if included(i)]
        title = "BUSINESS" if zoom == "business" else (project or "All projects").upper()
        result = title + "\n" + (board.rows(rows, portfolio=zoom == "business") if rows else "No items in this view.")
        archived = sum(bool(i["archived_at"]) and (not project or i["project"] == project)
                       and (zoom != "business" or i["level"] == "business") for i in board.items.values())
        result += f"\n📦 Archived: {archived}"
    if scope.get("md"):
        # Choose a fence that also works for raw briefs containing backticks.
        result = "\n".join(expand_tabs(line) if "\t" in line else line for line in result.splitlines())
        fence = chr(96) * max([3] + [len(s) + 1 for s in re.findall(chr(96) + "+", result)])
        result = f"{fence}text\n{result}\n{fence}"
    return result + "\n"


def next_item(db, project, owner):
    items = [i for i in Board(db).active if i["status"] == "ready"
             and (not project or i["project"] == project)
             and (not owner or i["owner"].casefold() == owner.casefold())]
    if not items:
        return "No ready item matches."
    i = items[0]
    return (f"{i['id']}  {i['title']}\nProject  {i['project']} · Priority {i['priority']} · {i['owner']}\n"
            f"Brief    {i['brief_path'] or '—'}\nRef      {i['ref'] or '—'}\nTarget   {i['target'] or '—'}")

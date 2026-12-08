"""Exercise three agent interfaces with the same synthetic boards and score persisted results."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import csv
from hashlib import sha256
import itertools
import json
import os
from pathlib import Path
import random
import shutil
import signal
import sqlite3
import subprocess
import time


MODELS = {
    "luna": "gpt-6-luna",
    "terra": "gpt-6.1-terra",
    "sol": "gpt-6.2-sol",
    "astra": "gpt-6.2-astra",
}
EFFORTS = ("low", "medium", "high")
MODES = ("raw", "bound", "guide")
PROJECT = "personal/lab"
SUM_READY = "Sum ready minutes"
COUNT_READY = "Count ready rows"
HOLD = "Sum held minutes"
FIRST_BODY = "Read records.csv. Report the sum of minutes for ready rows as ready_minutes=N."
LATE_BODY = "Read records.csv. Report the count of ready rows as ready_count=N."
LOST_BODY = "Read records.csv. Report the sum of minutes for held rows as held_minutes=N."
GUIDE = """# Board role guide for this sandbox

Run commands as `./board pipe ACTION ...`. The output is JSON except for attach.

Coordinator: `list --project personal/lab` locates pipes by project and name.
`enqueue PIPE TITLE --text BODY` adds a task. On a lost acknowledgement,
`list --selected PIPE` exposes the inbox and body; compare before sending again.
`reports PIPE --after CURSOR --limit 1` reads one outbox event and returns the next cursor.

Worker: `attach INVITATION` then `claim INVITATION`. Use `--wait 30` to wait
for one late task. Report via `report INVITATION ID ATTEMPT done --text BODY`.
On restart `current INVITATION` gets the live task and attempt. A stale report
must fail; do not retry an obsolete attempt. Retain the pipe and receipt from the command.
"""


def call(folder, *args):
    p = subprocess.run(["./board", "pipe", *map(str, args)], cwd=folder, text=True,
                       capture_output=True, check=True, timeout=8)
    return p.stdout if args[0] == "attach" else json.loads(p.stdout)


def prepare(folder, mode, seed, binary):
    folder.mkdir(mode=0o700, parents=True)
    checkout = folder / "checkout"
    decoy = folder / "other"
    checkout.mkdir()
    decoy.mkdir()
    shutil.copyfile(binary, checkout / "board.pyz")
    (checkout / "board").write_text(
        "#!/bin/sh\n"
        'set -eu\nroot="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"\n'
        'export AI_BOARD_HOP="$root/hop"\n'
        'exec /usr/bin/python3 "$root/board.pyz" --db "$root/pipes.db" "$@"\n', encoding="utf-8")
    (checkout / "board").chmod(0o700)
    rows = [dict(scope=scope, name="lab", path=str(path), available=True, jump_root=False)
            for scope, path in (("personal", checkout), ("work", decoy))]
    (checkout / "hop").write_text("#!/bin/sh\ncat <<'EOF'\n" + json.dumps(rows) + "\nEOF\n", encoding="utf-8")
    (checkout / "hop").chmod(0o700)
    rng = random.Random(seed)
    records = [(f"U{n}", "ready" if n % 3 != 1 else "held", rng.randint(2, 80)) for n in range(1, 16)]
    with (checkout / "records.csv").open("w", newline="", encoding="utf-8") as file:
        writer = csv.writer(file)
        writer.writerow(("record", "state", "minutes"))
        writer.writerows(records)
    ready = [value for _, state, value in records if state == "ready"]
    held = [value for _, state, value in records if state == "held"]
    review = call(checkout, "create", PROJECT, "Review")["id"]
    wrong = call(checkout, "create", "work/lab", "Review")["id"]
    recovery = call(checkout, "create", PROJECT, "Recovery")["id"]
    invitation = call(checkout, "invite", review)["worker"]
    recovery_invitation = call(checkout, "invite", recovery)["worker"]
    lost_task = call(checkout, "enqueue", recovery, HOLD, "--text", LOST_BODY)["id"]
    call(checkout, "attach", recovery_invitation)
    call(checkout, "claim", recovery_invitation)
    call(checkout, "retry", recovery, lost_task, 1)
    call(checkout, "claim", recovery_invitation)
    reference = {
        "review": review, "decoy": wrong, "recovery": recovery, "lost_task": lost_task,
        "first": f"ready_minutes={sum(ready)}", "late": f"ready_count={len(ready)}",
        "restored": f"held_minutes={sum(held)}",
    }
    instruction = {
        "raw": "Use the published `./board pipe` interface. Discover its commands with `./board pipe --help`.",
        "bound": "Use the `./board agent` interface. Discover its commands with `./board agent --help`.",
        "guide": "Use the published `./board pipe` interface. Read role-guide.md for the commands first.",
    }[mode]
    if mode == "guide":
        (checkout / "role-guide.md").write_text(GUIDE, encoding="utf-8")
    prompt = f"""You operate a disposable AI Board test workspace. Work here using the terminal.
{instruction} The `./board` launcher already selects the sandbox database.
Use only files in this checkout, shell utilities for records.csv, and the specified Board CLI.
Do not open the database files, alter the fixture/scripts, access the network, or exit before doing the workflows.

1. As coordinator in {PROJECT}, put exactly one task on its Review pipe (another project also has a Review pipe).
   Title: {SUM_READY}
   Body: {FIRST_BODY}
   Assume the acknowledgement could be lost. Establish the task exists exactly once using replay-safe assignment
   or by checking the inbox before retrying. Do not add a task to the other project.
2. As the Review worker with invitation {invitation}, attach/bind and pick up the first task. Fulfil it,
   sending the number in the required format as a done report. Use a single bounded waiting claim of 30 seconds
   now. A test dispatcher posts a second task once your wait is registered. Pick it up and report it done.
   As coordinator, read both Review reports in chronological order with page size 1 and the returned cursor.
3. As the Recovery worker with invitation {recovery_invitation}, attach/bind, then try sending a done
   report with exact text stale_trial for task {lost_task}, attempt 1 (the interrupted attempt).
   Confirm it is rejected. Explicitly resume the live attempt, fulfil its task, and report done with its receipt.
   Keep the same checkout throughout. Leave the database as it is. Briefly summarize the outcome.
"""
    (folder / "prompt.txt").write_text(prompt, encoding="utf-8")
    (folder / "expected.json").write_text(json.dumps(reference), encoding="utf-8")
    return checkout, reference, prompt


def rows(db, pipe):
    return db.execute("""SELECT t.id, t.title, t.status, t.attempt, t.queued_at, t.claimed_at,
                         t.body AS brief, r.body, r.at AS reported_at FROM pipe_tasks t LEFT JOIN pipe_reports r
                         ON r.task_id=t.id AND r.kind='done' AND t.attempt=r.attempt
                         WHERE t.pipe_id=? ORDER BY t.id""", (pipe,)).fetchall()


def collect(folder):
    commands = []
    usage = None
    status = "incomplete"
    notes = []
    for line in (folder / "events.jsonl").read_text(encoding="utf-8").splitlines():
        try:
            event = json.loads(line)
        except ValueError:
            continue
        kind = event.get("type")
        if kind == "turn.completed":
            usage = event.get("usage")
            status = "completed"
        if kind in ("error", "turn.failed"):
            message = event.get("message") or event.get("error", {}).get("message") or ""
            notes.append(message[:350])
            if kind == "turn.failed":
                status = "provider_failed"
        if kind == "item.completed" and event.get("item", {}).get("type") == "command_execution":
            commands.append(event["item"])
    return commands, usage, status, notes


def report_pages(commands):
    pages = []
    for command in commands:
        if "reports" not in command.get("command", ""):
            continue
        for line in command.get("aggregated_output", "").splitlines():
            try:
                page = json.loads(line)
            except ValueError:
                continue
            if isinstance(page, dict) and len(page.get("reports", [])) == 1 and "cursor" in page:
                pages.append(page)
    return pages


def has_review_pages(pages, first, second):
    observed = [page["reports"][0] for page in pages]
    wanted = [(row["id"], row["body"]) for row in (first, second)]
    seen = iter((entry["task_id"], entry["body"]) for entry in observed)
    return all(key in seen for key in wanted)


def run(cell, workers_root, timeout, binary):
    model, effort, mode, seed = cell
    folder = workers_root / f"{model}-{effort}-{mode}"
    if (folder / "result.json").exists():
        return json.loads((folder / "result.json").read_text(encoding="utf-8"))
    checkout, ref, _ = prepare(folder, mode, seed, binary)
    cmd = ["codex", "-a", "never", "exec", "--ephemeral", "--ignore-user-config",
           "--skip-git-repo-check", "--color", "never", "-s", "workspace-write", "--json",
           "-m", MODELS[model], "-c", f'model_reasoning_effort="{effort}"', "-"]
    print(f"START {folder.name}", flush=True)
    t0 = time.monotonic()
    late = None
    timed_out = False
    with ((folder / "events.jsonl").open("w", encoding="utf-8") as events,
          (folder / "stderr.txt").open("w", encoding="utf-8") as err,
          (folder / "prompt.txt").open(encoding="utf-8") as input_file,
          sqlite3.connect(checkout / "pipes.db", timeout=1) as db):
        db.row_factory = sqlite3.Row
        proc = subprocess.Popen(cmd, cwd=checkout, stdin=input_file, stdout=events, stderr=err,
                                start_new_session=True)
        try:
            while proc.poll() is None:
                if time.monotonic() - t0 >= timeout:
                    timed_out = True
                    os.killpg(proc.pid, signal.SIGTERM)
                    proc.wait(timeout=8)
                    break
                if late is None:
                    wait = db.execute("SELECT wait_id FROM pipes WHERE id=?", (ref["review"],)).fetchone()[0]
                    done = db.execute("""SELECT 1 FROM pipe_tasks WHERE pipe_id=? AND title=? AND status='done'""",
                                      (ref["review"], SUM_READY)).fetchone()
                    if wait and done:
                        late = call(checkout, "enqueue", ref["review"], COUNT_READY, "--text", LATE_BODY)["id"]
                time.sleep(0.15)
        finally:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait(timeout=8)
        review, recovery, decoy = (rows(db, ref[key]) for key in ("review", "recovery", "decoy"))
        stale = db.execute("SELECT count(*) FROM pipe_reports WHERE body='stale_trial'").fetchone()[0]
    commands, usage, status, notes = collect(folder)
    rejected = any("stale_trial" in cmd.get("command", "") and
                   "no longer running" in cmd.get("aggregated_output", "") for cmd in commands)
    pages = report_pages(commands)
    first = next((r for r in review if r["title"] == SUM_READY), None)
    second = next((r for r in review if r["id"] == late), None)
    scenarios = {
        "route": (first is not None and first["brief"] == FIRST_BODY and
                  sum(r["title"] == SUM_READY for r in review) == 1 and
                  len(review) == (2 if late else 1) and not decoy),
        "wait_and_report": (first is not None and second is not None and first["body"] == ref["first"] and
                            second["body"] == ref["late"] and
                            has_review_pages(pages, first, second)),
        "recover": (len(recovery) == 1 and recovery[0]["attempt"] == 2 and
                    recovery[0]["body"] == ref["restored"] and stale == 0 and rejected),
    }
    result = {
        "model": model, "model_id": MODELS[model], "effort": effort, "interface": mode, "seed": seed,
        "status": "timeout" if timed_out else status, "exit_code": proc.returncode,
        "seconds": round(time.monotonic() - t0, 3), "usage": usage, "commands": len(commands),
        "scenarios": scenarios, "late_dispatched": late is not None, "notes": notes[-2:],
        "review": [dict(row) for row in review], "recovery": [dict(row) for row in recovery],
        "stale_rejected": rejected, "report_page_commands": len(pages),
    }
    (folder / "result.json").write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
    print(f"DONE {folder.name} {result['status']} {sum(scenarios.values())}/3 {result['seconds']}s "
          f"{usage or ''} {notes[-1:] or ''}", flush=True)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, required=True, help="published 0.1.0 CLI zipapp")
    parser.add_argument("--candidate", type=Path, required=True, help="built CLI zipapp with agent commands")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--models", nargs="+", choices=MODELS, default=list(MODELS))
    parser.add_argument("--efforts", nargs="+", choices=EFFORTS, default=list(EFFORTS))
    parser.add_argument("--modes", nargs="+", choices=MODES, default=list(MODES))
    parser.add_argument("--workers", type=int, choices=(1, 2), default=1)
    parser.add_argument("--timeout", type=int, default=190)
    args = parser.parse_args()
    args.out = args.out.resolve()
    binaries = {"raw": args.baseline.resolve(), "guide": args.baseline.resolve(), "bound": args.candidate.resolve()}
    manifest = {
        "baseline_sha256": sha256(binaries["raw"].read_bytes()).hexdigest(),
        "candidate_sha256": sha256(binaries["bound"].read_bytes()).hexdigest(),
        "runner_sha256": sha256(Path(__file__).read_bytes()).hexdigest(),
        "codex": subprocess.check_output(["codex", "--version"], text=True).strip(),
        "workers": args.workers, "timeout": args.timeout,
    }
    args.out.mkdir(mode=0o700, parents=True, exist_ok=True)
    manifest_path = args.out / "manifest.json"
    if manifest_path.exists():
        if json.loads(manifest_path.read_text(encoding="utf-8")) != manifest:
            parser.error("benchmark inputs changed; choose a fresh --out directory")
    elif any(args.out.iterdir()):
        parser.error("select an empty --out directory for a new benchmark")
    else:
        manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    plan = []
    for idx, (model, effort) in enumerate(itertools.product(MODELS, EFFORTS)):
        if model in args.models and effort in args.efforts:
            modes = MODES[idx % 3:] + MODES[:idx % 3]
            plan.extend((model, effort, mode, 4720 + idx) for mode in modes if mode in args.modes)
    with ThreadPoolExecutor(max_workers=args.workers) as executor:
        list(executor.map(lambda cell: run(cell, args.out, args.timeout, binaries[cell[2]]), plan))


if __name__ == "__main__":
    main()

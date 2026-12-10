"""Atomic publication of plain-text views, serialized against other board writers."""

import json
import os
import tempfile
from pathlib import Path

from .store import transaction
from .views import render


def destination(db, raw):
    path = Path(raw).expanduser()
    path = path.parent.resolve(strict=True) / path.name
    database = Path(db.execute("PRAGMA database_list").fetchone()[2]).resolve()
    for suffix in ("", "-wal", "-shm", "-journal"):
        protected = Path(str(database) + suffix)
        if path == protected or (protected.exists() and path.exists() and path.samefile(protected)):
            raise ValueError(f"{path} belongs to the SQLite database")
    if path.is_symlink() or path.exists() and not path.is_file():
        raise ValueError(f"output must be a regular file: {path}")
    return path


def publish(db, raw, scope):
    path = destination(db, raw)
    content = render(db, scope)
    temp = None
    try:
        with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent,
                                         prefix="." + path.name + ".", delete=False) as out:
            temp = out.name
            out.write(content)
            out.flush()
            os.fsync(out.fileno())
        os.replace(temp, path)
        temp = None
    finally:
        if temp is not None:
            Path(temp).unlink(missing_ok=True)


def refresh(db):
    # Re-read committed state *after* obtaining this lock. An older publisher can
    # never replace a newer snapshot, even if it paused just after its own commit.
    failures = []
    with transaction(db, write=True):
        for row in db.execute("SELECT * FROM exports ORDER BY name"):
            try:
                publish(db, row["out_path"], json.loads(row["scope_json"]))
            except (OSError, ValueError) as error:
                failures.append(f"{row['name']}: {error}")
    if failures:
        raise ValueError("could not refresh " + " / ".join(failures))


def output(db, raw, scope):
    with transaction(db, write=True):
        path = destination(db, raw)
        row = db.execute("SELECT scope_json FROM exports WHERE out_path=?", (str(path),)).fetchone()
        if row and json.loads(row[0]) != scope:
            raise ValueError(f"{path} is registered for another view")
        publish(db, path, scope)
    return path

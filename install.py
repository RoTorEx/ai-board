"""Build the installed command as one atomically replaced, stdlib-only Python zipapp."""

import argparse
import os
from pathlib import Path
import shlex
import sys
import tempfile
import zipfile

sys.dont_write_bytecode = True
from aiboard.distribution import MARKER, record_repository, source_repository


def install(target, launcher=None):
    source = Path(__file__).resolve().parent
    dispatch = "#!/bin/sh\nexec " + shlex.quote(str(target.absolute())) + ' "$@"\n'
    if launcher is not None and (launcher.is_symlink() or
            launcher.exists() and (not launcher.is_file() or launcher.read_bytes() != dispatch.encode())):
        raise SystemExit(f"Another command already owns {launcher}")
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as out:
        temporary = Path(out.name)
    try:
        with temporary.open("wb") as stream:
            stream.write(b"#!/usr/bin/env python3\n")
            with zipfile.ZipFile(stream, "w") as archive:
                archive.write(source / "ai-board", "__main__.py")
                for path in sorted((source / "aiboard").rglob("*.py")):
                    if "__pycache__" not in path.parts:
                        archive.write(path, str(path.relative_to(source)))
        temporary.chmod(0o755)
        os.replace(temporary, target)
    finally:
        if temporary.exists():
            temporary.unlink()
    print(target)
    if launcher is not None and not launcher.exists():
        launcher.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(mode="w", dir=launcher.parent, delete=False) as out:
            temporary = Path(out.name)
            out.write(dispatch)
        try:
            temporary.chmod(0o755)
            # Exclusive publication also preserves a command installed concurrently.
            try:
                os.link(temporary, launcher)
            except FileExistsError:
                if launcher.is_symlink() or launcher.read_bytes() != dispatch.encode():
                    raise SystemExit(f"Another command already owns {launcher}") from None
        finally:
            temporary.unlink()
    if launcher is not None:
        print(launcher)
    if target.parent.name == "bin":
        root = target.parent.parent
        repo = source_repository(source)
        if repo or not (root / MARKER).exists():
            record_repository(root, repo)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Install the standalone AI Board command")
    destinations = parser.add_mutually_exclusive_group()
    destinations.add_argument("target", nargs="?", type=Path, help="legacy executable destination")
    destinations.add_argument("--dir", type=Path, help="installation root")
    destinations.add_argument("--toolbelt", action="store_true", help="use the personal Toolbelt home")
    args = parser.parse_args()
    home = Path.home()
    default = os.environ.get("AI_BOARD_INSTALL_DIR") or home / ".ai-board"
    root = home / ".toolbelt/ai-board" if args.toolbelt else args.dir or Path(default)
    target = (args.target or root / "bin/ai-board").expanduser().absolute()
    launcher = home / ".local/bin/ai-board" if target == home / ".toolbelt/ai-board/bin/ai-board" else None
    install(target, launcher)

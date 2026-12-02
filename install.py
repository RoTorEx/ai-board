"""Build the installed command as one atomically replaced, stdlib-only Python zipapp."""

import os
from pathlib import Path
import shlex
import sys
import tempfile
import zipfile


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
                for path in sorted((source / "aiboard").glob("*.py")):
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


if __name__ == "__main__":
    target = Path(sys.argv[1]).expanduser()
    home = Path.home()
    launcher = home / ".local/bin/ai-board" if target == home / ".toolbelt/ai-board/bin/ai-board" else None
    install(target, launcher)

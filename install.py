"""Build the installed command as one atomically replaced, stdlib-only Python zipapp."""

import os
from pathlib import Path
import sys
import tempfile
import zipfile


def install(target):
    source = Path(__file__).resolve().parent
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


if __name__ == "__main__":
    install(Path(sys.argv[1]).expanduser())

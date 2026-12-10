"""Resolve an AI Board installation and update its standalone zipapp."""

import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

from . import __version__


MARKER = ".ai-board-install"
ASSET = "ai-board.pyz"


def toolbelt_home():
    return Path.home() / ".toolbelt/ai-board"


def public_home():
    return Path.home() / ".ai-board"


def active_home():
    override = os.environ.get("AI_BOARD_HOME")
    if override and override.strip():
        return Path(override).expanduser().resolve()
    if sys.argv and sys.argv[0] and sys.argv[0] != "-c":
        exe = Path(sys.argv[0]).resolve()
        root = exe.parent.parent
        if exe.parent.name == "bin" and (root == toolbelt_home() or root == public_home() or (root / MARKER).is_file()):
            return root
    toolbelt = toolbelt_home()
    if (toolbelt / MARKER).is_file() or (toolbelt / "bin/ai-board").is_file():
        return toolbelt
    return public_home()


def active_cli():
    home = active_home()
    installed = home / "bin/ai-board"
    if installed.is_file() and os.access(installed, os.X_OK):
        return installed
    return None


def install_zipapp_to(root, *, source_zipapp, create_launcher=False):
    import shlex
    import zipfile
    source_path = Path(source_zipapp).expanduser().resolve()
    if not zipfile.is_zipfile(source_path):
        raise ValueError("install-cli requires a packaged ai-board.pyz executable")
    root = Path(root).expanduser().resolve()
    target = root / "bin/ai-board"
    launcher = Path.home() / ".local/bin/ai-board" if create_launcher else None
    dispatch = "#!/bin/sh\nexec " + shlex.quote(str(target.absolute())) + ' "$@"\n'
    if launcher is not None and (launcher.is_symlink() or
            launcher.exists() and (not launcher.is_file() or launcher.read_bytes() != dispatch.encode())):
        raise ValueError(f"Another command already owns {launcher}")
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as out:
        temporary = Path(out.name)
    try:
        temporary.write_bytes(source_path.read_bytes())
        temporary.chmod(0o755)
        os.replace(temporary, target)
    finally:
        if temporary.exists():
            temporary.unlink()
    if not (root / MARKER).is_file():
        record_repository(root, os.environ.get("AI_BOARD_RELEASE_REPO") or "RoTorEx/ai-board")
    if launcher is not None and not launcher.exists():
        launcher.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(mode="w", dir=launcher.parent, delete=False) as out:
            temporary = Path(out.name)
            out.write(dispatch)
        try:
            temporary.chmod(0o755)
            try:
                os.link(temporary, launcher)
            except FileExistsError:
                if launcher.is_symlink() or launcher.read_bytes() != dispatch.encode():
                    raise ValueError(f"Another command already owns {launcher}") from None
        finally:
            temporary.unlink()
    return target


def source_repository(source):
    if not (source / ".git").exists():
        return ""
    origin = subprocess.run(["git", "-C", source, "remote", "get-url", "origin"],
                            stdin=subprocess.DEVNULL, text=True, capture_output=True, timeout=5)
    match = re.fullmatch(r"(?:https://github\.com/|git@github\.com:)([\w.-]+/[\w.-]+)", origin.stdout.strip())
    return match[1].removesuffix(".git") if match else ""


def update(root):
    root = root.expanduser().resolve()
    marker = root / MARKER
    repo = os.environ.get("AI_BOARD_RELEASE_REPO") or (marker.read_text().strip() if marker.is_file() else "")
    if not repo:
        repo = source_repository(Path(__file__).resolve().parents[1])
    if not repo:
        raise ValueError("No GitHub release repository configured. Reinstall from a checkout with a GitHub origin or set AI_BOARD_RELEASE_REPO=OWNER/REPO.")
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]*/[A-Za-z0-9][A-Za-z0-9_.-]*", repo):
        raise ValueError("AI Board release repository must be OWNER/REPO")
    def gh(*args):
        return subprocess.run(["gh", "release", *args, "--repo", repo], check=True,
                              stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, text=True, timeout=60,
                              env=dict(os.environ, GH_PROMPT_DISABLED="1")).stdout

    release = json.loads(gh("view", "--json", "tagName,isDraft,isPrerelease"))
    tag = release["tagName"]
    if release["isDraft"] or release["isPrerelease"] or not re.fullmatch(r"v(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)", tag):
        raise ValueError("Expected a published stable vX.Y.Z release")
    target = root / "bin/ai-board"
    if target.is_file() and target.resolve() == Path(sys.argv[0]).resolve() and tag[1:] == __version__:
        return f"Already up to date at {target}"
    target.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=target.parent) as tmp:
        candidate = Path(tmp) / ASSET
        gh("download", tag, "--dir", tmp, "--pattern", ASSET, "--pattern", ASSET + ".sha256")
        checksum = (Path(tmp) / (ASSET + ".sha256")).read_text().split()
        if not checksum or checksum[0].lower() != hashlib.sha256(candidate.read_bytes()).hexdigest():
            raise ValueError("AI Board release checksum mismatch")
        candidate.chmod(0o755)
        version = subprocess.check_output([candidate, "--version"], stdin=subprocess.DEVNULL,
                                          text=True, timeout=10).strip()
        if version != "ai-board " + tag[1:]:
            raise ValueError("AI Board release version does not match the tag")
        # Make custom roots discoverable before publishing the replacement.
        if not marker.exists() or not marker.read_text().strip():
            record_repository(root, repo)
        os.replace(candidate, target)
    return f"Installed {version} at {target}"


def record_repository(root, repo):
    marker = root / MARKER
    with tempfile.NamedTemporaryFile(mode="w", dir=root, delete=False) as out:
        temporary = Path(out.name)
        out.write(repo + "\n")
    try:
        os.replace(temporary, marker)
    finally:
        temporary.unlink(missing_ok=True)

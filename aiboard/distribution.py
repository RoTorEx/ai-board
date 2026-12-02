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


def active_home():
    override = os.environ.get("AI_BOARD_HOME")
    if override:
        return Path(override).expanduser().resolve()
    exe = Path(sys.argv[0]).resolve()
    root = exe.parent.parent
    if exe.parent.name == "bin" and (root == Path.home() / ".toolbelt/ai-board" or (root / MARKER).is_file()):
        return root
    return Path.home() / ".ai-board"


def source_repository(source):
    if not (source / ".git").exists():
        return ""
    origin = subprocess.run(["git", "-C", source, "remote", "get-url", "origin"],
                            text=True, capture_output=True)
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
                              stdout=subprocess.PIPE, text=True, env=dict(os.environ, GH_PROMPT_DISABLED="1")).stdout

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
        version = subprocess.check_output([candidate, "--version"], text=True).strip()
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

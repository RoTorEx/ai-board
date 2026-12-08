"""Prepare AI Board release metadata and check the version in a tag."""

from datetime import datetime
import os
from pathlib import Path
import re
import subprocess
import sys
from zoneinfo import ZoneInfo


VERSION_FILE = Path("aiboard/__init__.py")
CHANGELOG = Path("CHANGELOG.md")
NUMBER = r"0|[1-9][0-9]*"
SEMVER = re.compile(rf"({NUMBER})\.({NUMBER})\.({NUMBER})(?:-(alpha|beta|rc)\.({NUMBER}))?")
VERSION_LINE = re.compile(r'^__version__ = "([^"]+)"$', re.MULTILINE)


def version_order(text):
    match = SEMVER.fullmatch(text)
    if not match:
        raise ValueError(f"Expected X.Y.Z or X.Y.Z-alpha.N, -beta.N, or -rc.N: {text!r}")
    major, minor, patch, channel, sequence = match.groups()
    rank = {"alpha": 0, "beta": 1, "rc": 2, None: 3}
    return int(major), int(minor), int(patch), rank[channel], int(sequence or 0)


def package_version(text):
    matches = VERSION_LINE.findall(text)
    if len(matches) != 1:
        raise ValueError(f"Expected one version in {VERSION_FILE}")
    return matches[0]


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


def require_unused_tag(tag):
    checked = subprocess.run(["git", "show-ref", "--verify", "--quiet", tag], check=False)
    if checked.returncode != 1:
        raise ValueError(f"Cannot establish that {tag} is absent locally")
    checked = subprocess.run(
        ["git", "ls-remote", "--exit-code", "--refs", "--tags", "origin", tag],
        stdout=subprocess.DEVNULL,
        check=False,
    )
    if checked.returncode != 2:
        raise ValueError(f"Cannot establish that {tag} is absent on origin")


def release_notes(text, version):
    headings = list(re.finditer(r"^## .+$", text, re.MULTILINE))
    marker = "## [Unreleased]"
    if not headings or headings[0][0] != marker or sum(h[0] == marker for h in headings) != 1:
        raise ValueError("The first release section must be a single Unreleased section")
    if any(h[0].startswith(f"## [{version}]") for h in headings[1:]):
        raise ValueError(f"Changelog already has {version}")
    start = headings[0].end()
    end = headings[1].start() if len(headings) > 1 else len(text)
    pending = re.sub(r"<!--.*?-->", "", text[start:end], flags=re.DOTALL)
    if not any(not line.startswith("#") and not re.match(r"\[[^]]+\]:", line)
               for raw in pending.splitlines() if (line := raw.strip())):
        raise ValueError("Unreleased needs at least one actual change")
    date = datetime.now(ZoneInfo("Europe/Warsaw")).date().isoformat()
    result = f"{text[:start]}\n\n## [{version}] - {date}{text[start:]}"
    comparison = re.compile(r"(?m)^\[Unreleased\]: (.+/compare/)(v[^ \n]+)\.\.\.HEAD$")
    return comparison.sub(
        lambda m: f"[Unreleased]: {m[1]}v{version}...HEAD\n[{version}]: {m[1]}{m[2]}...v{version}",
        result,
    )


def main():
    metadata = VERSION_FILE.read_text(encoding="utf-8")
    current = package_version(metadata)
    if len(sys.argv) == 3 and sys.argv[1] == "--verify-tag":
        version_order(current)
        if sys.argv[2] != f"v{current}":
            raise ValueError("Tag does not match the committed version")
        return
    if len(sys.argv) != 1:
        raise ValueError("Use make release VERSION=X.Y.Z")
    if git("branch", "--show-current") != "main" or git("status", "--porcelain", "--untracked-files=no"):
        raise ValueError("Release requires main with a clean tracked worktree and index")
    if git("ls-files", "--others", "--exclude-standard", "--", "aiboard", "desktop", "tests", "tools", ".github"):
        raise ValueError("Release sources contain untracked files")
    head = git("rev-parse", "HEAD")
    git("fetch", "--no-tags", "origin", "main")
    if head != git("rev-parse", "FETCH_HEAD"):
        raise ValueError("Synchronize main with origin/main first")

    target = os.environ.get("VERSION")
    if not target:
        if not sys.stdin.isatty():
            raise ValueError("Set VERSION for an unattended release")
        target = input("Release version: ").strip()
    if version_order(target) <= version_order(current.removesuffix("+local")):
        raise ValueError(f"Release version must be greater than {current}")
    tag = f"v{target}"
    require_unused_tag(f"refs/tags/{tag}")

    notes = release_notes(CHANGELOG.read_text(encoding="utf-8"), target)
    VERSION_FILE.write_text(VERSION_LINE.sub(f'__version__ = "{target}"', metadata), encoding="utf-8")
    CHANGELOG.write_text(notes, encoding="utf-8")
    subprocess.run(["make", "check"], check=True)
    if head != git("rev-parse", "HEAD") or git("diff", "--cached", "--name-only"):
        raise ValueError("HEAD or the index changed during verification")
    git("add", "--", VERSION_FILE, CHANGELOG)
    git("diff", "--cached", "--check")
    git("commit", "-m", f"chore(release): {tag}", "--", VERSION_FILE, CHANGELOG)
    git("tag", "-a", tag, "-m", f"AI Board {target}")
    print(f"Prepared {tag}. Publish with make release-push after review.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error)) from None

"""Install or update AI Board on macOS."""

import argparse
import ctypes
import fcntl
import hashlib
import os
from pathlib import Path, PurePosixPath
import platform
import plistlib
import re
import stat
import subprocess
import tempfile
import time
from urllib.parse import urlsplit
import zipfile


APP_NAME = "AI Board.app"
BUNDLE_ID = "com.rotorex.aiboard.desktop"
RELEASES = "https://github.com/RoTorEx/ai-board/releases"
NUMBER = r"0|[1-9][0-9]*"
VERSION = re.compile(rf"({NUMBER})\.({NUMBER})\.({NUMBER})(?:-(alpha|beta|rc)\.({NUMBER}))?")
ASSET_HOSTS = {"release-assets.githubusercontent.com", "objects.githubusercontent.com"}
ARCHIVE_LIMIT = 64 * 1024 * 1024
EXPANDED_LIMIT = 192 * 1024 * 1024
RENAME_SWAP = 0x00000002
RENAME_EXCL = 0x00000004

QUIT_INSTALLED_APP = """
ObjC.import('AppKit')
function run(argv) {
    const destination = ObjC.unwrap($.NSURL.fileURLWithPath(argv[0]).URLByResolvingSymlinksInPath.path)
    const apps = $.NSRunningApplication.runningApplicationsWithBundleIdentifier(argv[1])
    const processes = []
    for (let index = 0; index < apps.count; index++) {
        const app = apps.objectAtIndex(index)
        const path = ObjC.unwrap(app.bundleURL.URLByResolvingSymlinksInPath.path)
        if (path !== destination) continue
        if (!app.terminate) throw new Error('AI Board could not quit.')
        processes.push(app.processIdentifier)
    }
    return processes.join(' ')
}
"""


def bundle_version(app):
    with (app / "Contents/Info.plist").open("rb") as source:
        info = plistlib.load(source)
    if info.get("CFBundleIdentifier") != BUNDLE_ID or info.get("CFBundleExecutable") != "AI Board":
        raise ValueError(f"{app} has a different application identity")
    return info["CFBundleShortVersionString"]


def verified_version(app, expected=None):
    version = bundle_version(app)
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True)
    cli = app / "Contents/Resources/ai-board.pyz"
    output = subprocess.check_output(["/usr/bin/python3", cli, "--version"], text=True).strip()
    prefix = "ai-board "
    actual = output.removeprefix(prefix)
    if not output.startswith(prefix) or actual.split("+", 1)[0].split("-", 1)[0] != version:
        raise ValueError("the app and its bundled CLI have different versions")
    if expected is not None and actual != expected:
        raise ValueError(f"the app version {actual} does not match v{expected}")
    return actual


def version_order(text):
    match = VERSION.fullmatch(text)
    if match is None:
        raise ValueError(f"expected a release version, got {text!r}")
    major, minor, patch, channel, sequence = match.groups()
    rank = {"alpha": 0, "beta": 1, "rc": 2, None: 3}
    return int(major), int(minor), int(patch), rank[channel], int(sequence or 0)


def transfer(url, output=None, limit=0):
    command = ["/usr/bin/curl", "-q", "--fail", "--silent", "--show-error", "--location",
               "--proto", "=https", "--proto-redir", "=https", "--connect-timeout", "10",
               "--max-time", "60", "--write-out", "%{url_effective}"]
    if output is None:
        command += ["--head", "--output", "/dev/null"]
    else:
        command += ["--max-filesize", str(limit), "--output", output]
    return subprocess.check_output([*command, url], text=True).strip()


def latest_version():
    url = transfer(f"{RELEASES}/latest")
    prefix = f"{RELEASES}/tag/v"
    if not url.startswith(prefix):
        raise ValueError("could not find the latest AI Board release")
    version = url[len(prefix):]
    if version_order(version)[3] != 3:
        raise ValueError("the latest AI Board release must be stable")
    return version


def download_asset(version, asset, directory, limit):
    url = f"{RELEASES}/download/v{version}/{asset}"
    output = directory / asset
    final_url = transfer(url, output, limit)
    if final_url != url and urlsplit(final_url).hostname not in ASSET_HOSTS:
        raise ValueError("GitHub redirected the asset to an unexpected host")
    if not 0 < output.stat().st_size <= limit:
        raise ValueError(f"invalid asset size for {asset}")
    return output


def extract_release(version, directory):
    archive_name = f"AI-Board-v{version}-macos-aarch64.zip"
    checksum = download_asset(version, archive_name + ".sha256", directory, 4096)
    archive = download_asset(version, archive_name, directory, ARCHIVE_LIMIT)
    fields = checksum.read_text(encoding="ascii").split()
    if not fields or hashlib.sha256(archive.read_bytes()).hexdigest() != fields[0].lower():
        raise ValueError("release checksum does not match the application archive")
    with zipfile.ZipFile(archive) as package:
        entries = package.infolist()
        if not 0 < len(entries) <= 4096 or sum(entry.file_size for entry in entries) > EXPANDED_LIMIT:
            raise ValueError("the release archive exceeds its extraction limits")
        for entry in entries:
            path = PurePosixPath(entry.filename)
            if (not path.parts or path.parts[0] not in {APP_NAME, "__MACOSX"} or ".." in path.parts
                    or stat.S_ISLNK(entry.external_attr >> 16)):
                raise ValueError("the release archive contains an unexpected path")
    subprocess.run(["/usr/bin/ditto", "-x", "-k", archive, directory], check=True)
    return directory / APP_NAME


def publish(staged, destination, replacing):
    # Exchange two complete bundles on the same filesystem for an update.
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    rename.restype = ctypes.c_int
    if rename(os.fsencode(staged), os.fsencode(destination), RENAME_SWAP if replacing else RENAME_EXCL):
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(destination))


def is_running(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def quit_installed_app(destination):
    result = subprocess.run(["/usr/bin/osascript", "-l", "JavaScript", "-e", QUIT_INSTALLED_APP,
                             destination, BUNDLE_ID], text=True, capture_output=True, timeout=5)
    if result.returncode:
        raise ValueError(result.stderr.strip() or "could not quit AI Board")
    processes = [int(pid) for pid in result.stdout.split()]
    deadline = time.monotonic() + 15
    while any(is_running(pid) for pid in processes):
        if time.monotonic() >= deadline:
            raise ValueError("AI Board is still running")
        time.sleep(0.1)


def install(source, directory, expected=None):
    source = source.expanduser().resolve(strict=True)
    directory = directory.expanduser().resolve()
    destination = directory / APP_NAME
    if source == destination:
        raise ValueError("choose a separate installation directory")
    directory.mkdir(parents=True, exist_ok=True)
    descriptor = os.open(directory, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if destination.is_symlink():
            raise ValueError(f"{destination} is a symbolic link")
        replacing = destination.exists()
        if replacing:
            bundle_version(destination)
        with tempfile.TemporaryDirectory(prefix=".ai-board-install-", dir=directory) as staging:
            candidate = Path(staging) / APP_NAME
            subprocess.run(["/usr/bin/ditto", source, candidate], check=True)
            version = verified_version(candidate, expected)
            if replacing:
                quit_installed_app(destination)
            publish(candidate, destination, replacing)
    finally:
        os.close(descriptor)
    return destination, version


def install_release(args, directory):
    if platform.machine() != "arm64":
        raise ValueError("published Mac releases require Apple Silicon")
    version = args.version or latest_version()
    order = version_order(version)
    if args.if_newer and order <= version_order(args.if_newer.removesuffix("+local")):
        print(f"AI Board {args.if_newer} is up to date.")
        return None
    with tempfile.TemporaryDirectory(prefix="ai-board-release-") as scratch:
        source = extract_release(version, Path(scratch))
        return install(source, directory, expected=version)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--from-bundle", type=Path, help="install a locally built app")
    source.add_argument("--version", help="install this GitHub Release instead of the latest stable version")
    destination = parser.add_mutually_exclusive_group()
    destination.add_argument("--install-dir", type=Path, help="default: ~/Applications")
    destination.add_argument("--system", action="store_true", help="install to /Applications")
    parser.add_argument("--if-newer", metavar="CURRENT", help="update only when the release is newer")
    parser.add_argument("--no-open", action="store_true", help="install the bundle without opening it")
    args = parser.parse_args()
    directory = Path("/Applications") if args.system else args.install_dir or Path.home() / "Applications"
    if args.from_bundle and args.if_newer:
        parser.error("--if-newer requires a published release")
    try:
        result = install(args.from_bundle, directory) if args.from_bundle else install_release(args, directory)
        if result is None:
            return
        destination, version = result
        if not args.no_open:
            subprocess.run(["/usr/bin/open", "-n", "-a", destination], check=True)
        print(f"Installed AI Board {version} at {destination}", flush=True)
    except BrokenPipeError:
        return
    except (OSError, KeyError, ValueError, plistlib.InvalidFileException, subprocess.SubprocessError,
            zipfile.BadZipFile) as error:
        parser.exit(1, f"AI Board: {error}\n")


if __name__ == "__main__":
    main()

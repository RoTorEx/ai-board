import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from aiboard import __version__


ROOT = Path(__file__).resolve().parents[1]


class DistributionTests(unittest.TestCase):
    def test_default_and_custom_install_update_the_selected_zipapp(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            env = dict(os.environ, HOME=directory, AI_BOARD_DB=str(home / "unused.db"))
            for key in ("AI_BOARD_HOME", "AI_BOARD_INSTALL_DIR", "AI_BOARD_RELEASE_REPO"):
                env.pop(key, None)

            def run(args, *, check=True, **extra):
                return subprocess.run(args, cwd=home, env={**env, **extra}, text=True,
                                      capture_output=True, check=check)

            installer = [sys.executable, ROOT / "install.py"]
            public = home / ".ai-board/bin/ai-board"
            custom = home / "custom root"
            run(installer)
            run([*installer, "--dir", custom], AI_BOARD_INSTALL_DIR=str(home / "unused"))
            self.assertFalse((home / "unused").exists())
            for arg in ("-V", "--version", "version"):
                self.assertEqual(run([public, arg]).stdout.strip(), f"ai-board {__version__}")
            exe = custom / "bin/ai-board"
            if not (custom / ".ai-board-install").read_text().strip():
                result = run([exe, "update"], check=False)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("No GitHub release repository configured", result.stderr)

            payload = b"#!/bin/sh\necho 'ai-board 1.2.3'\n"
            asset = home / "ai-board.pyz"
            asset.write_bytes(payload)
            sha = home / "ai-board.pyz.sha256"
            sha.write_text(hashlib.sha256(payload).hexdigest())
            (home / "stable.json").write_text(json.dumps(dict(tagName="v1.2.3", isDraft=False, isPrerelease=False)))
            gh = home / "gh"
            gh.write_text("#!/bin/sh\nset -eu\ncase \"$2\" in\n"
                          "view) cat \"$HOME/stable.json\" ;;\n"
                          "download) test \"$3\" = v1.2.3; test \"$4\" = --dir; "
                          "cp \"$HOME/ai-board.pyz\" \"$HOME/ai-board.pyz.sha256\" \"$5/\" ;;\n"
                          "*) exit 2 ;;\nesac\n")
            gh.chmod(0o755)
            extras = dict(PATH=f"{home}{os.pathsep}{env['PATH']}", AI_BOARD_RELEASE_REPO="sample/board")
            (custom / "settings").write_text("preserved")
            before = exe.read_bytes()
            sha.write_text("invalid")
            self.assertNotEqual(run([exe, "update"], check=False, **extras).returncode, 0)
            self.assertEqual(exe.read_bytes(), before)
            sha.write_text(hashlib.sha256(payload).hexdigest())
            run([exe, "update"], **extras)
            self.assertEqual(run([exe, "-V"]).stdout.strip(), "ai-board 1.2.3")
            self.assertEqual(run([public, "-V"]).stdout.strip(), f"ai-board {__version__}")
            self.assertEqual((custom / "settings").read_text(), "preserved")
            self.assertFalse((home / "unused.db").exists())

    def test_active_home_default_databases_and_install_cli_from_zipapp(self):
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            env = dict(os.environ, HOME=directory)
            for key in ("AI_BOARD_HOME", "AI_BOARD_INSTALL_DIR", "AI_BOARD_DB", "AI_BOARD_PIPE_DB", "AI_BOARD_TASKS_DB"):
                env.pop(key, None)

            pyz = home / "ai-board.pyz"
            subprocess.run([sys.executable, ROOT / "install.py", str(pyz)], cwd=home, env=env, check=True,
                           capture_output=True, text=True)

            # Without a Toolbelt install, public default is ~/.ai-board/tasks.db and ~/.ai-board/board.db.
            subprocess.run([sys.executable, str(pyz), "pipe", "create", "personal/sample", "Main"],
                           cwd=home, env=env, check=True, capture_output=True, text=True)
            self.assertTrue((home / ".ai-board/tasks.db").is_file())
            self.assertFalse((home / ".local/state/ai-board").exists())

            # Installing the packaged zipapp into Toolbelt switches the active home to ~/.toolbelt/ai-board.
            result = subprocess.run([sys.executable, str(pyz), "install-cli", "--toolbelt"],
                                    cwd=home, env=env, check=True, capture_output=True, text=True)
            toolbelt_bin = home / ".toolbelt/ai-board/bin/ai-board"
            self.assertEqual(Path(result.stdout.strip()).resolve(), toolbelt_bin.resolve())
            self.assertTrue((home / ".toolbelt/ai-board/.ai-board-install").is_file())
            self.assertTrue((home / ".local/bin/ai-board").is_file())

            subprocess.run([str(toolbelt_bin), "pipe", "create", "personal/sample", "Toolbelt"],
                           cwd=home, env=env, check=True, capture_output=True, text=True)
            self.assertTrue((home / ".toolbelt/ai-board/tasks.db").is_file())

            subprocess.run([str(toolbelt_bin), "add", "Tactical check"],
                           cwd=home, env=env, check=True, capture_output=True, text=True)
            self.assertTrue((home / ".toolbelt/ai-board/board.db").is_file())

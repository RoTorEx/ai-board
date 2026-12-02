import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from install import install


class InstallationTests(unittest.TestCase):
    def test_existing_shell_finds_installed_board_and_keeps_foreign_launcher(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            package = root / "Toolbelt With Spaces/bin/ai-board"
            launcher = root / "local/bin/ai-board"
            db = root / "state/board.db"
            install(package, launcher)
            result = subprocess.run(["ai-board", "--db", str(db)], cwd=root, text=True, capture_output=True,
                                    env=dict(os.environ, PATH=str(launcher.parent) + os.pathsep + os.defpath))
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("NEEDS ALEX", result.stdout)
            install(package, launcher)
            self.assertFalse(launcher.is_symlink())
            launcher.write_text("foreign command")
            with self.assertRaises(SystemExit):
                install(package, launcher)
            self.assertEqual(launcher.read_text(), "foreign command")

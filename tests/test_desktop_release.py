import argparse
import hashlib
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import zipfile

from desktop import install


class DesktopReleaseTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)

    def test_up_to_date_skips_download(self):
        args = argparse.Namespace(version=None, if_newer="0.1.0")
        with patch.object(install.platform, "machine", return_value="arm64"), \
                patch.object(install, "latest_version", return_value="0.1.0"), \
                patch.object(install, "extract_release") as download, patch("builtins.print"):
            self.assertIsNone(install.install_release(args, self.directory))
        download.assert_not_called()

    def test_release_checks_checksum_and_bundle_paths_before_extraction(self):
        name = "AI-Board-v0.1.0-macos-aarch64.zip"
        archive = self.directory / name
        checksum = self.directory / (name + ".sha256")
        with zipfile.ZipFile(archive, "w") as package:
            package.writestr("unrelated.txt", "The release must contain one AI Board bundle.")
        checksum.write_text("0" * 64, encoding="ascii")

        with patch.object(install, "download_asset", side_effect=[checksum, archive]), \
                patch.object(install.subprocess, "run") as ditto:
            with self.assertRaisesRegex(ValueError, "checksum"):
                install.extract_release("0.1.0", self.directory)
        ditto.assert_not_called()

        checksum.write_text(hashlib.sha256(archive.read_bytes()).hexdigest(), encoding="ascii")
        with patch.object(install, "download_asset", side_effect=[checksum, archive]), \
                patch.object(install.subprocess, "run") as ditto:
            with self.assertRaisesRegex(ValueError, "unexpected path"):
                install.extract_release("0.1.0", self.directory)
        ditto.assert_not_called()

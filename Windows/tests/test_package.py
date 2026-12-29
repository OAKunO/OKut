"""Check the runtime and installer agree about the private FFmpeg location."""

import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from main import use_private_ffmpeg


class PackageTests(unittest.TestCase):
    def test_prepend_only_a_complete_private_toolchain(self):
        with tempfile.TemporaryDirectory() as directory, patch.dict(os.environ, PATH="existing"):
            root = Path(directory)
            tools = root / "tools/ffmpeg-9.1-essentials_build/bin"
            tools.mkdir(parents=True)
            (tools / "ffmpeg.exe").touch()
            use_private_ffmpeg(root)
            self.assertEqual(os.environ["PATH"], "existing")
            (tools / "ffprobe.exe").touch()
            use_private_ffmpeg(root)
            self.assertEqual(os.get_exec_path(), [str(tools), "existing"])

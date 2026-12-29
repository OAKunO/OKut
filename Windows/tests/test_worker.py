import os
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

from PySide6.QtCore import QTimer
from PySide6.QtWidgets import QApplication, QPushButton

from okut import worker


class WorkerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def test_normal_completion(self):
        command = [sys.executable, "-c", "print('done')"]
        with tempfile.TemporaryDirectory() as folder:
            self.assertEqual(worker.run(None, command, folder, "test").strip(), b"done")

    def test_cancel_releases_worker_files(self):
        # On Windows the grandchild keeps the file locked until it is terminated.
        script = "import time; f = open('working', 'w'); time.sleep(15)"
        if os.name == "nt":
            script = f"import subprocess, sys; subprocess.run([sys.executable, '-c', {script!r}])"
        with tempfile.TemporaryDirectory() as folder:
            working = Path(folder) / "working"
            deadline = time.monotonic() + 8
            timer = QTimer(interval=30)

            def cancel():
                if working.exists() or time.monotonic() >= deadline:
                    timer.stop()
                    self.app.activeModalWidget().findChild(QPushButton).click()

            timer.timeout.connect(cancel)
            timer.start()
            try:
                result = worker.run(None, [sys.executable, "-c", script], folder, "test")
            finally:
                timer.stop()
            self.assertIsNone(result)
            working.unlink()

    def test_tree_kill_falls_back_to_worker(self):
        process = Mock()
        process.processId.return_value = 1234
        with patch.object(worker.os, "name", "nt"), \
             patch.object(worker.subprocess, "CREATE_NO_WINDOW", 0, create=True), \
             patch.object(worker.subprocess, "run", side_effect=OSError) as run:
            worker._stop(process)
        self.assertEqual(run.call_args.args[0][1:], ["/PID", "1234", "/T", "/F"])
        process.kill.assert_called_once()
        process.waitForFinished.assert_called_once()

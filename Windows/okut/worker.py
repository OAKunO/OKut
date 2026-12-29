"""Cancellable external jobs for the desktop editor."""

import os
import subprocess

from PySide6.QtCore import QProcess, QProcessEnvironment
from PySide6.QtWidgets import QDialog, QProgressDialog


def _stop(process):
    # Terminating the Python worker first would orphan its Codex/FFmpeg jobs.
    pid = process.processId()
    if os.name == "nt" and pid:
        taskkill = os.path.join(os.environ.get("SystemRoot", r"C:\Windows"), "System32", "taskkill.exe")
        try:
            subprocess.run([taskkill, "/PID", str(pid), "/T", "/F"], timeout=5,
                           creationflags=subprocess.CREATE_NO_WINDOW,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        except (OSError, subprocess.TimeoutExpired):
            pass  # Still terminate the worker if Windows cannot enumerate its children.
    process.kill()
    process.waitForFinished()


def run(parent, command, folder, label, *, env: QProcessEnvironment | None = None) -> bytes | None:
    process = QProcess()
    if env is not None:
        process.setProcessEnvironment(env)
    process.setWorkingDirectory(str(folder))
    dialog = QProgressDialog(label, "取消", 0, 0, parent)
    dialog.setMinimumWidth(360)
    dialog.setWindowTitle("OKut")
    dialog.canceled.connect(dialog.reject)
    process.finished.connect(dialog.accept)
    process.errorOccurred.connect(dialog.reject)
    process.start(command[0], command[1:])
    result = dialog.exec()
    if process.state() != QProcess.NotRunning:
        _stop(process)
    if dialog.wasCanceled():
        return None
    stdout = bytes(process.readAllStandardOutput())
    if result != QDialog.Accepted or process.exitCode() or process.exitStatus() != QProcess.NormalExit:
        detail = bytes(process.readAllStandardError()).decode("utf-8", "replace").strip()
        if not detail and stdout.strip():
            detail = stdout.strip().splitlines()[-1].decode("utf-8", "replace")
        raise ValueError(detail[-1200:] or process.errorString())
    return stdout

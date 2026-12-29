"""Cancellable external jobs for the desktop editor."""

from PySide6.QtCore import QProcess, QProcessEnvironment
from PySide6.QtWidgets import QDialog, QProgressDialog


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
        process.kill()
        process.waitForFinished()
    if dialog.wasCanceled():
        return None
    stdout = bytes(process.readAllStandardOutput())
    if result != QDialog.Accepted or process.exitCode() or process.exitStatus() != QProcess.NormalExit:
        detail = bytes(process.readAllStandardError()).decode("utf-8", "replace").strip()
        if not detail and stdout.strip():
            detail = stdout.strip().splitlines()[-1].decode("utf-8", "replace")
        raise ValueError(detail[-1200:] or process.errorString())
    return stdout

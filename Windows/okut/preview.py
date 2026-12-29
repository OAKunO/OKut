"""Single-frame scrubbing, cached timeline playback and cancellable MP4 export."""

from pathlib import Path
from tempfile import TemporaryDirectory

from PySide6.QtCore import QProcess, Qt, QTimer, QUrl, Signal
from PySide6.QtGui import QColor, QImage, QPainter
from PySide6.QtMultimedia import QAudioOutput, QMediaPlayer, QVideoSink
from PySide6.QtWidgets import QDialog, QProgressDialog, QWidget

from .draft import SCALE, duration, media_path
from .render import render_command


def render_movie(parent, draft, root, target, preview=False, hevc=False):
    """Only replace a confirmed destination after a complete encode."""
    for media in draft["media"]:
        if media.get("mediaKind") == "text":
            continue
        try:
            source = media_path(media, root)
        except ValueError:  # Unused library item from a different OS.
            continue
        if source.resolve() == target.resolve() or (target.exists() and source.exists() and source.samefile(target)):
            raise ValueError("不能覆盖草稿引用的素材，请换一个文件名。")

    with TemporaryDirectory(dir=target.parent) as folder:
        work = Path(folder)
        movie = work / "output.mp4"
        cmd = render_command(draft, root, movie, work, preview)
        if hevc:
            cmd[cmd.index("libx264")] = "libx265"
            cmd[-1:-1] = ["-tag:v", "hvc1"]
        label = "正在生成预览…" if preview else "正在导出视频…"
        dialog = QProgressDialog(label, "取消", 0, 100, parent)
        dialog.setWindowTitle("OKut")
        dialog.setAutoClose(False)
        dialog.setMinimumWidth(350)
        dialog.setValue(0)
        process = QProcess()
        total = duration(draft)

        def progress():
            while process.canReadLine():
                line = bytes(process.readLine())
                if line.startswith(b"out_time_us=") and line[12:].strip().isdigit():
                    ticks = int(line[12:]) * SCALE / 1_000_000
                    dialog.setValue(min(99, int(100 * ticks / total)))

        process.setWorkingDirectory(folder)
        process.readyReadStandardOutput.connect(progress)
        process.finished.connect(lambda *_: dialog.accept())
        process.errorOccurred.connect(lambda *_: dialog.reject())
        dialog.canceled.connect(dialog.reject)
        process.start(cmd[0], cmd[1:])
        result = dialog.exec()
        if process.state() != QProcess.NotRunning:
            process.kill()
            process.waitForFinished()
        if dialog.wasCanceled():
            return False
        if result != QDialog.Accepted or process.exitCode() or process.exitStatus() != QProcess.NormalExit or not movie.is_file():
            detail = bytes(process.readAllStandardError()).decode("utf-8", "replace").strip()
            raise ValueError(detail[-1200:] or process.errorString())
        movie.replace(target)
        return True


class Preview(QWidget):
    moved = Signal(object)
    playing = Signal(bool)
    error = Signal(str)

    def __init__(self):
        super().__init__()
        self.setMinimumSize(260, 145)
        self.player = QMediaPlayer(self)
        self.player.setAudioOutput(QAudioOutput(self))
        self.sink = QVideoSink(self)
        self.player.setVideoSink(self.sink)
        self.sink.videoFrameChanged.connect(self._video_frame)
        self.player.playingChanged.connect(self.playing)
        self.player.positionChanged.connect(self._position)
        self.player.mediaStatusChanged.connect(self._status)
        self.player.errorOccurred.connect(lambda _, msg: self.error.emit(msg))
        self.cache = TemporaryDirectory(prefix="okut-", ignore_cleanup_errors=True)
        self.proxy = Path(self.cache.name) / "preview.mp4"
        self.frame = QImage()
        self.message = ""
        self.timer = QTimer(self, singleShot=True, interval=70)
        self.timer.timeout.connect(self._request_frame)
        self.reader = QProcess(self)
        self.reader.finished.connect(self._read_frame)
        self.reader.errorOccurred.connect(self._read_error)
        self.request = None

    def set_project(self, draft, root, ticks):
        self.loading = False
        self.player.stop()
        self.player.setSource(QUrl())
        self.draft, self.root, self.total = draft, root, duration(draft)
        self.message = "导入素材后，双击素材添加到时间线" if not self.total else ""
        self.frame = QImage()
        self.update()
        self.seek(ticks)

    def seek(self, ticks):
        self.ticks = ticks
        if self.player.source().isEmpty():
            self.timer.start()
        else:
            self.player.setPosition(round(ticks * 1000 / SCALE))

    def _status(self, status):
        if status == QMediaPlayer.LoadedMedia and self.loading:
            self.loading = False
            self.player.setPosition(round(self.ticks * 1000 / SCALE))
            self.player.play()
        elif status == QMediaPlayer.EndOfMedia:
            self.ticks = self.total
            self.moved.emit(self.total)

    def _position(self, ms):
        if self.player.isPlaying():
            self.ticks = min(self.total, round(ms * SCALE / 1000))
            self.moved.emit(self.ticks)

    def _video_frame(self, frame):
        if frame.isValid() and not self.player.source().isEmpty():
            self.frame = frame.toImage()
            self.update()

    def _request_frame(self):
        # Coalesce fast scrubbing. Ignore an outstanding frame from an earlier edit.
        if self.reader.state() != QProcess.NotRunning:
            self.timer.start()
            return
        if not self.total or not self.player.source().isEmpty():
            return
        self.request = self.draft, self.ticks
        work = Path(self.cache.name)
        path = work / "frame.png"
        try:
            path.unlink(missing_ok=True)
            cmd = render_command(self.draft, self.root, path, work, preview=True, still=self.ticks)
            self.reader.setWorkingDirectory(str(work))
            self.reader.start(cmd[0], cmd[1:])
        except (OSError, ValueError) as exc:
            self._show_error(str(exc))

    def _read_error(self, error):
        if error == QProcess.FailedToStart:
            self._show_error(self.reader.errorString())

    def _show_error(self, text):
        self.frame = QImage()
        self.message = text
        self.update()

    def _read_frame(self, code, _):
        project, ticks = self.request
        detail = bytes(self.reader.readAllStandardError()).decode("utf-8", "replace")
        self.reader.readAllStandardOutput()
        if project is not self.draft or ticks != self.ticks or not self.player.source().isEmpty():
            return
        self.frame = QImage(str(Path(self.cache.name) / "frame.png")) if code == 0 else QImage()
        self.message = detail[-250:] or "无法预览此帧"
        self.update()

    def toggle(self):
        if self.player.isPlaying():
            self.player.pause()
            return
        if self.player.source().isEmpty():
            if not render_movie(self, self.draft, self.root, self.proxy, preview=True):
                return
            if self.ticks >= self.total:
                self.ticks = 0
            self.loading = True
            self.player.setSource(QUrl.fromLocalFile(str(self.proxy)))
            return
        if self.ticks >= self.total or self.player.mediaStatus() == QMediaPlayer.EndOfMedia:
            self.ticks = 0
        self.player.setPosition(round(self.ticks * 1000 / SCALE))
        self.player.play()

    def shutdown(self):
        self.timer.stop()
        self.loading = False
        self.player.stop()
        self.player.setSource(QUrl())
        if self.reader.state() != QProcess.NotRunning:
            self.reader.kill()
            self.reader.waitForFinished()
        self.cache.cleanup()

    def paintEvent(self, event):
        with QPainter(self) as painter:
            painter.fillRect(self.rect(), QColor("#211f1b"))
            if self.frame.isNull():
                painter.setPen(QColor("#dacdbc"))
                painter.drawText(self.rect().adjusted(18, 10, -18, -10),
                                 Qt.AlignCenter | Qt.TextWordWrap, self.message)
            else:
                painter.setRenderHint(QPainter.SmoothPixmapTransform)
                rect = self.frame.rect()
                rect.setSize(rect.size().scaled(self.size(), Qt.KeepAspectRatio))
                rect.moveCenter(self.rect().center())
                painter.drawImage(rect, self.frame)

"""User-initiated microphone, display and window recordings."""

from datetime import datetime
from pathlib import Path
from uuid import uuid4

from PySide6.QtCore import Qt, QUrl
from PySide6.QtGui import QGuiApplication
from PySide6.QtMultimedia import (
    QAudioInput, QMediaCaptureSession, QMediaDevices, QMediaFormat,
    QMediaRecorder, QScreenCapture, QWindowCapture,
)
from PySide6.QtWidgets import QComboBox, QDialog, QFormLayout, QLabel, QPushButton


def _destination(root: Path, screen: bool) -> Path:
    name, suffix = ("录屏", "mp4") if screen else ("录音", "wav")
    folder = (root / name).resolve()
    if not folder.is_relative_to(root.resolve()):
        raise ValueError("录制目录位于草稿目录之外。")
    folder.mkdir(exist_ok=True)
    return folder / f"{name} {datetime.now():%Y-%m-%d %H.%M.%S} {uuid4().hex[:8]}.{suffix}"


def _configure(recorder, path, microphone):
    video = path.suffix == ".mp4"
    fmt = QMediaFormat(QMediaFormat.MPEG4 if video else QMediaFormat.Wave)
    if video:
        fmt.setVideoCodec(QMediaFormat.VideoCodec.H264)
        recorder.setVideoFrameRate(30)
    if microphone:
        fmt.setAudioCodec(QMediaFormat.AudioCodec.AAC if video else QMediaFormat.AudioCodec.Wave)
        recorder.setAudioSampleRate(48_000)
        recorder.setAudioChannelCount(1)
    recorder.setMediaFormat(fmt)
    recorder.setQuality(QMediaRecorder.HighQuality)
    recorder.setOutputLocation(QUrl.fromLocalFile(str(path)))


class _RecordingDialog(QDialog):
    def __init__(self, parent, root, screen):
        super().__init__(parent)
        self.root = root
        self.screen = screen
        self.path = self.capture = self.failure = None
        self.session = QMediaCaptureSession(self)
        self.recorder = QMediaRecorder(self)
        self.session.setRecorder(self.recorder)
        self.recorder.errorOccurred.connect(self._error)
        self.recorder.recorderStateChanged.connect(self._state)
        self.recorder.durationChanged.connect(self._duration)

        title = "录屏" if screen else "录音"
        self.setWindowTitle(title)
        self.setMinimumWidth(370)
        layout = QFormLayout(self)
        self.source = QComboBox() if screen else None
        self.mic = QComboBox()
        if screen:
            self.screens = QGuiApplication.screens()
            self.windows = QWindowCapture.capturableWindows()
            for i, display in enumerate(self.screens, 1):
                self.source.addItem(f"显示器 {i}  {display.name()}")
            for window in self.windows:
                self.source.addItem(f"窗口  {window.description()}")
            self.source.setSizeAdjustPolicy(QComboBox.AdjustToMinimumContentsLengthWithIcon)
            layout.addRow("录制范围", self.source)
            self.mic.addItem("不录制麦克风")
        self.devices = QMediaDevices.audioInputs()
        for device in self.devices:
            self.mic.addItem(device.description())
            if not screen and device.isDefault():
                self.mic.setCurrentIndex(self.mic.count() - 1)
        layout.addRow("麦克风", self.mic)
        self.status = QLabel("录屏不包含系统声音。" if screen else "录音将保存到草稿的「录音」文件夹。")
        self.button = QPushButton("开始" + title)
        self.button.clicked.connect(self._toggle)
        if not self.mic.count() or (screen and not self.source.count()):
            self.status.setText("未检测到可用设备，请检查连接和系统权限。")
            self.button.setEnabled(False)
        layout.addRow(self.status)
        layout.addRow(self.button)

    def _toggle(self):
        if self.path:
            self._stop()
            return
        try:
            self.path = _destination(self.root, self.screen)
        except (OSError, ValueError) as exc:
            self._error(None, str(exc))
            return
        if self.source:
            self.source.setEnabled(False)
        self.mic.setEnabled(False)
        self.status.setText("正在启动…")
        index = self.mic.currentIndex() - int(self.screen)
        _configure(self.recorder, self.path, index >= 0)
        if index >= 0:
            device = self.devices[index]
            if device not in QMediaDevices.audioInputs():
                self._error(None, "所选麦克风已断开，请重新选择。")
                return
            self.session.setAudioInput(QAudioInput(device, self))
        if self.screen:
            i = self.source.currentIndex()
            if i < len(self.screens):
                if self.screens[i] not in QGuiApplication.screens():
                    self._error(None, "显示器已断开，请重新选择。")
                    return
                self.capture = QScreenCapture(self, screen=self.screens[i])
                self.session.setScreenCapture(self.capture)
            else:
                window = self.windows[i - len(self.screens)]
                if not window.isValid():
                    self._error(None, "目标窗口已关闭，请重新选择。")
                    return
                self.capture = QWindowCapture(self, window=window)
                self.session.setWindowCapture(self.capture)
            self.capture.errorOccurred.connect(self._error)
            self.capture.start()
            if self.failure:
                return
        self.recorder.record()

    def _duration(self, ms):
        seconds = ms // 1000
        self.status.setText(f"●  正在录制  {seconds // 60:02d}:{seconds % 60:02d}")

    def _state(self, state):
        if state == QMediaRecorder.RecordingState:
            self._duration(0)
            self.button.setText("停止并导入")
        elif state == QMediaRecorder.StoppedState:
            # stop() may return before the encoder has finished writing the file.
            self.accept()

    def _stop(self):
        self.button.setEnabled(False)
        self.status.setText("正在保存…")
        self.recorder.stop()

    def _error(self, _, message):
        self.failure = message or "录制失败，请检查设备与系统权限。"
        self.reject()

    def reject(self):
        if self.recorder.recorderState() != QMediaRecorder.StoppedState:
            self._stop()
        else:
            super().reject()


def record(parent, root: Path, screen: bool) -> Path | None:
    dialog = _RecordingDialog(parent, root, screen)
    try:
        result = dialog.exec()
        if dialog.failure or dialog.recorder.errorString():
            raise ValueError(dialog.failure or dialog.recorder.errorString())
        if result == QDialog.Accepted:
            if not dialog.path or not dialog.path.is_file() or not dialog.path.stat().st_size:
                raise ValueError("未生成录制文件，请检查设备和系统权限。")
            return dialog.path
        return None
    finally:
        if dialog.capture:
            dialog.capture.stop()
        dialog.session.setAudioInput(None)
        dialog.deleteLater()

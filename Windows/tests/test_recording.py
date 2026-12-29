import tempfile
import unittest
import wave
from pathlib import Path

from PySide6.QtCore import QEventLoop, QTimer
from PySide6.QtMultimedia import (
    QAudioBuffer, QAudioBufferInput, QAudioFormat, QMediaCaptureSession, QMediaFormat, QMediaRecorder,
)
from PySide6.QtWidgets import QApplication

from okut.recording import _configure, _destination


class RecordingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def test_screen_settings(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            path = _destination(root, True)
            self.assertEqual(path.parent, root / "录屏")
            self.assertNotEqual(path, _destination(root, True))
            recorder = QMediaRecorder()
            _configure(recorder, path, False)
            self.assertEqual(recorder.mediaFormat().fileFormat(), QMediaFormat.MPEG4)
            self.assertEqual(recorder.mediaFormat().audioCodec(), QMediaFormat.AudioCodec.Unspecified)
            _configure(recorder, path, True)
            self.assertEqual(recorder.mediaFormat().audioCodec(), QMediaFormat.AudioCodec.AAC)

    def test_record_silence_without_microphone(self):
        with tempfile.TemporaryDirectory() as folder:
            path = _destination(Path(folder), False)
            session = QMediaCaptureSession()
            recorder = QMediaRecorder()
            session.setRecorder(recorder)
            _configure(recorder, path, True)
            recorder.setAutoStop(True)
            fmt = QAudioFormat()
            fmt.setSampleRate(48000)
            fmt.setChannelCount(1)
            fmt.setSampleFormat(QAudioFormat.Int16)
            source = QAudioBufferInput(fmt)
            session.setAudioBufferInput(source)
            buffers = [QAudioBuffer(bytes(48000), fmt), QAudioBuffer()]
            loop = QEventLoop()
            source.readyToSendAudioBuffer.connect(lambda: buffers and source.sendAudioBuffer(buffers.pop(0)))
            recorder.recorderStateChanged.connect(lambda state: state == QMediaRecorder.StoppedState and loop.quit())
            timer = QTimer(singleShot=True, interval=10000)
            timer.timeout.connect(loop.quit)
            timer.start()
            recorder.record()
            loop.exec()
            self.assertEqual(recorder.recorderState(), QMediaRecorder.StoppedState)
            self.assertFalse(recorder.errorString())
            with wave.open(str(path), "rb") as result:
                self.assertEqual(result.getframerate(), 48000)
                self.assertEqual(result.getnframes(), 24000)

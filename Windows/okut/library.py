"""Local media import and preview, separate from timeline playback."""

from pathlib import Path

from PySide6.QtCore import QThread, Qt, QUrl, Signal
from PySide6.QtGui import QPixmap
from PySide6.QtMultimedia import QAudioOutput, QMediaPlayer
from PySide6.QtMultimediaWidgets import QVideoWidget
from PySide6.QtWidgets import (
    QDialog, QHBoxLayout, QLabel, QMessageBox, QProgressDialog, QPushButton, QSlider, QVBoxLayout,
)

from .render import probe

EXTENSIONS = ("mp4 mov m4v mkv webm avi mpg mpeg mts m2ts wmv gif "
              "mp3 wav wave aac m4a ogg flac aif aiff ac3 png jpg jpeg bmp webp tif tiff").split()
MEDIA = "素材 (" + " ".join("*." + ext for ext in EXTENSIONS) + ")"


def sources(paths):
    for path in paths:
        if not path.is_dir():
            yield path
            continue
        for root, dirs, files in path.walk():
            if "OKut.json" in files:
                dirs.clear()
                continue
            dirs[:] = sorted(d for d in dirs if d != "AI工作区" and not d.startswith(".")
                             and not (root / d).is_junction())
            for name in sorted(files):
                file = root / name
                if not file.is_symlink() and file.suffix.lower()[1:] in EXTENSIONS:
                    yield file


class _Import(QThread):
    progress = Signal(str)

    def __init__(self, paths):
        super().__init__()
        self.paths = paths
        self.media = []
        self.errors = []

    def run(self):
        for path in sources(self.paths):
            if self.isInterruptionRequested():
                return
            self.progress.emit(f"正在导入 {path.name}")
            try:
                if path.drive.startswith("\\\\"):
                    raise ValueError("请先将网络素材复制到本地磁盘。")
                self.media.append((path, probe(path)))
            except (OSError, ValueError) as exc:
                self.errors.append(str(exc))


def inspect_media(parent, paths):
    task = _Import(paths)
    dialog = QProgressDialog("读取素材…", "取消", 0, 0, parent)
    dialog.setWindowTitle("OKut")
    dialog.setMinimumWidth(350)
    task.progress.connect(dialog.setLabelText)
    task.finished.connect(dialog.accept)
    dialog.canceled.connect(dialog.reject)
    task.start()
    result = dialog.exec()
    task.requestInterruption()
    task.wait()
    if not result:
        return []
    if task.errors:
        QMessageBox.warning(parent, "跳过无法导入的文件", "\n".join(task.errors[:5]))
    elif not task.media:
        QMessageBox.information(parent, "OKut", "没有找到可导入的素材。已跳过已有的草稿文件夹。")
    return task.media


def preview_media(parent, path: Path, kind):
    if not path.is_file():
        raise ValueError("文件已移动，请重新链接素材。")
    dialog = QDialog(parent)
    dialog.setWindowTitle(path.name)
    dialog.resize(700, 430)
    layout = QVBoxLayout(dialog)
    if kind == "image":
        image = QLabel(alignment=Qt.AlignCenter)
        image.setPixmap(QPixmap(str(path)).scaled(675, 405, Qt.KeepAspectRatio, Qt.SmoothTransformation))
        layout.addWidget(image)
        dialog.exec()
        return
    player = QMediaPlayer(dialog)
    player.setAudioOutput(QAudioOutput(dialog))
    if kind == "video":
        screen = QVideoWidget()
        layout.addWidget(screen, 1)
        player.setVideoOutput(screen)
    else:
        dialog.resize(550, 120)
        layout.addWidget(QLabel(path.name))
    controls = QHBoxLayout()
    layout.addLayout(controls)
    play = QPushButton("暂停")
    play.clicked.connect(lambda: player.pause() if player.isPlaying() else player.play())
    player.playingChanged.connect(lambda state: play.setText("暂停" if state else "播放"))
    controls.addWidget(play)
    position = QSlider(Qt.Horizontal)
    player.durationChanged.connect(position.setMaximum)
    player.positionChanged.connect(position.setValue)
    position.sliderMoved.connect(player.setPosition)
    controls.addWidget(position)
    player.setSource(QUrl.fromLocalFile(str(path)))
    player.play()
    dialog.exec()
    player.stop()
    player.setSource(QUrl())

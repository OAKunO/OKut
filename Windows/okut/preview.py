"""Single-frame scrubbing, cached timeline playback and cancellable MP4 export."""

from functools import partial
from pathlib import Path
from tempfile import TemporaryDirectory

from PySide6.QtCore import QPointF, QRectF, QProcess, Qt, QTimer, QUrl, Signal
from PySide6.QtGui import QColor, QFont, QFontMetricsF, QImage, QPainter, QPen
from PySide6.QtMultimedia import QAudioOutput, QMediaPlayer, QVideoSink
from PySide6.QtWidgets import QDialog, QProgressDialog, QWidget

from .draft import SCALE, _source, canvas, duration, media_path
from .effects import picture_defaults, sample
from .inspector import find_clip
from .keyframes import edit
from .picture import _pins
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


def _transform(draft, *, clip_id, tick, delta, factor):
    _, item = find_clip(draft, clip_id)
    if not item:
        raise ValueError("片段已移除。")
    clip = item["clip"]

    def move(pos):
        return {axis: max(-100000, min(100000, pos[axis]+d))
                for axis, d in zip(("x", "y"), delta)}

    if "textStyle" in clip:
        placement = clip["textStyle"].setdefault("placement", {"x": 0, "y": 0, "scale": 100})
        if factor is None:
            placement.update(move(placement))
        else:
            placement["scale"] = max(1, min(500, placement["scale"]*factor))
    else:
        picture = clip.setdefault("videoAdjustments", picture_defaults())
        if factor is None:
            edit(picture["position"], tick, move(sample(picture["position"], tick)))
        else:
            for key in ("width", "height"):
                prop = picture[key]
                edit(prop, tick, max(1, min(500, sample(prop, tick)*factor)))


class Preview(QWidget):
    transformed = Signal(object)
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
        self.selected = self.drag = None
        self.setMouseTracking(True)
        self.setToolTip("暂停播放后拖动选中画面或文字，拖动右下角缩放。")
        self.player.playingChanged.connect(lambda _: self.update())

    def select(self, clip_id):
        self.selected = clip_id
        self.drag = None
        self.unsetCursor()
        self.update()

    def set_project(self, draft, root, ticks):
        self.loading = False
        self.player.stop()
        self.player.setSource(QUrl())
        self.draft, self.root, self.total = draft, root, duration(draft)
        self.message = "导入视频、图片或音频开始剪辑" if not self.total else ""
        self.frame = QImage()
        self.update()
        self.seek(ticks)

    def seek(self, ticks):
        self.drag = None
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

    def _frame_rect(self):
        rect = self.frame.rect()
        rect.setSize(rect.size().scaled(self.size(), Qt.KeepAspectRatio))
        rect.moveCenter(self.rect().center())
        return QRectF(rect)

    def _selection(self):
        if not self.selected or self.frame.isNull() or self.player.isPlaying() or self.loading:
            return None
        track, item = find_clip(self.draft, self.selected)
        if not item or "sourceVideoTrackID" in track:
            return None
        clip = item["clip"]
        media = _source(self.draft, clip["mediaID"])
        spec = canvas(self.draft)
        step = spec["frameTicks"]
        tick = min(self.ticks, self.total - 1) // step * step - item["position"]
        if not 0 <= tick < clip["duration"] or media.get("mediaKind") == "aiPlaceholder":
            return None
        rect = self._frame_rect()
        w, h = spec["width"], spec["height"]
        if "textStyle" in clip:
            style = clip["textStyle"]
            pos = style.get("placement", {})
            font = QFont(style["fontFamily"]) if style.get("fontFamily") else QFont()
            font.setPixelSize(max(1, round(style["fontSize"]*pos.get("scale", 100)/100)))
            font.setBold(style.get("boldEnabled", False))
            area = QRectF(.06*w+pos.get("x",0), pos.get("y",0), .88*w, h)
            box = QFontMetricsF(font).boundingRect(area, Qt.AlignCenter | Qt.TextWordWrap, style["content"])
        else:
            size = media["canvas"]
            ratio = min(w/size["width"], h/size["height"])
            settings = {**picture_defaults(), **clip.get("videoAdjustments", {})}
            pins = list(_pins(settings, tick, size["width"]*ratio, size["height"]*ratio, w, h, 1))
            x, y = pins[::2], pins[1::2]
            box = QRectF(min(x)-2, min(y)-2, max(x)-min(x), max(y)-min(y))
        bounds = QRectF(rect.x()+box.x()*rect.width()/w, rect.y()+box.y()*rect.height()/h,
                        box.width()*rect.width()/w, box.height()*rect.height()/h)
        return bounds, tick

    def _handle(self, bounds):
        visible = bounds.intersected(self._frame_rect())
        size = min(12, visible.width()*.4, visible.height()*.4)
        return QRectF(visible.right()-size, visible.bottom()-size, size, size)

    def _hit(self, point):
        selection = self._selection()
        if selection and self._frame_rect().contains(point):
            bounds, tick = selection
            if bounds.contains(point):
                return bounds, tick, self._handle(bounds).contains(point)
        return None

    def mousePressEvent(self, event):
        hit = self._hit(event.position())
        if event.button() == Qt.LeftButton and hit:
            self.drag = (*hit, event.position())
            self.pointer = event.position()

    def mouseMoveEvent(self, event):
        if self.drag:
            self.pointer = event.position()
            self.update()
        else:
            hit = self._hit(event.position())
            if hit:
                self.setCursor(Qt.SizeFDiagCursor if hit[2] else Qt.SizeAllCursor)
            else:
                self.unsetCursor()

    def _gesture(self, point):
        bounds, _, scale, origin = self.drag
        if scale:
            vector = origin - bounds.center()
            factor = QPointF.dotProduct(point - bounds.center(), vector) / max(1, QPointF.dotProduct(vector, vector))
            return QPointF(), max(.01, factor)
        return point-origin, None

    def mouseReleaseEvent(self, event):
        if not self.drag or event.button() != Qt.LeftButton:
            return
        _, tick, _, origin = self.drag
        delta, factor = self._gesture(event.position())
        self.drag = None
        self.update()
        if (event.position()-origin).manhattanLength() < 2:
            return
        spec, rect = canvas(self.draft), self._frame_rect()
        offset = delta.x()*spec["width"]/rect.width(), delta.y()*spec["height"]/rect.height()
        # Commit only once, through the editor's regular undo transaction.
        self.transformed.emit(partial(_transform, clip_id=self.selected, tick=tick, delta=offset, factor=factor))

    def paintEvent(self, event):
        with QPainter(self) as painter:
            painter.fillRect(self.rect(), QColor("#211f1b"))
            if self.frame.isNull():
                painter.setPen(QColor("#dacdbc"))
                painter.drawText(self.rect().adjusted(18, 10, -18, -10),
                                 Qt.AlignCenter | Qt.TextWordWrap, self.message)
            else:
                painter.setRenderHint(QPainter.SmoothPixmapTransform)
                rect = self._frame_rect()
                painter.drawImage(rect, self.frame)
                selection = self._selection()
                if selection:
                    bounds, _ = selection
                    if self.drag:
                        delta, factor = self._gesture(self.pointer)
                        center = bounds.center() + delta
                        bounds.setSize(bounds.size() * (factor or 1))
                        bounds.moveCenter(center)
                    if not bounds.intersects(rect):
                        return
                    painter.setClipRect(rect)
                    painter.setPen(QPen(QColor("#f3bb63"), 2, Qt.DashLine if self.drag else Qt.SolidLine))
                    painter.drawRect(bounds.intersected(rect).adjusted(1, 1, -1, -1))
                    painter.fillRect(self._handle(bounds), QColor("#f3bb63"))

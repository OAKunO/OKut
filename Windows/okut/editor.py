"""OKut desktop editor. Each mutation works on a copy and commits as one undo step."""

from copy import deepcopy
from pathlib import Path
from urllib.parse import unquote

from PySide6.QtCore import QSettings, Qt
from PySide6.QtGui import QKeySequence, QShortcut
from PySide6.QtWidgets import (
    QComboBox, QFileDialog, QFormLayout, QHBoxLayout, QInputDialog, QLabel, QLineEdit, QListWidget,
    QListWidgetItem, QMainWindow, QMessageBox, QPushButton, QSlider, QSplitter,
    QVBoxLayout, QWidget,
)

from . import draft as model, editing
from .draft import SCALE, canvas, duration, media_path
from .inspector import Inspector, find_clip
from .library import MEDIA, inspect_media, preview_media
from .mcp import locked, revision
from .preview import Preview, render_movie
from .render import probe
from .timeline import Timeline

DRAFT = "OKut 草稿 (*.json)"


def timecode(ticks):
    ms = round(ticks * 1000 / SCALE)
    return f"{ms // 3600000:02d}:{ms // 60000 % 60:02d}:{ms // 1000 % 60:02d}.{ms % 1000:03d}"


def panel(parent, title):
    widget = QWidget()
    widget.setObjectName("panel")
    parent.addWidget(widget)
    layout = QVBoxLayout(widget)
    layout.addWidget(QLabel(title, objectName="heading"))
    return layout


def button(layout, text, action, shortcut=None, primary=False):
    widget = QPushButton(text)
    if primary:
        widget.setObjectName("primary")
    if shortcut:
        widget.setShortcut(QKeySequence(shortcut))
        widget.setToolTip(f"{text}  {shortcut}")
    widget.clicked.connect(lambda: action())
    layout.addWidget(widget)
    return widget


class Editor(QMainWindow):
    def __init__(self):
        super().__init__()
        self.resize(1210, 790)
        self.setAcceptDrops(True)
        self.settings = QSettings("OKut", "Windows")
        self.model_options = {}
        self._build_ui()
        self.commands = [w for w in self.findChildren(QPushButton) if not w.shortcut().isEmpty()]
        self.defaults = [w.shortcut() for w in self.commands]
        for command in self.commands:
            key = self.settings.value("keys/" + command.text())
            if key:
                self._bind(command, QKeySequence(key))
        self._reset(model.new_draft())

    def _bind(self, button, key):
        button.setShortcut(key)
        button.setToolTip(f"{button.text()}  {key.toString()}")

    def shortcuts(self):
        from PySide6.QtWidgets import QDialog, QDialogButtonBox, QKeySequenceEdit
        dialog = QDialog(self)
        dialog.setWindowTitle("自定义快捷键")
        form = QFormLayout(dialog)
        fields = []
        for command in self.commands:
            field = QKeySequenceEdit(command.shortcut())
            field.setMaximumSequenceLength(1)
            fields.append(field)
            form.addRow(command.text(), field)
        buttons = QDialogButtonBox(QDialogButtonBox.Ok | QDialogButtonBox.Cancel | QDialogButtonBox.RestoreDefaults)
        buttons.accepted.connect(dialog.accept)
        buttons.rejected.connect(dialog.reject)
        def restore():
            for field, key in zip(fields, self.defaults):
                field.setKeySequence(key)
        buttons.button(QDialogButtonBox.RestoreDefaults).clicked.connect(restore)
        form.addRow(buttons)
        if dialog.exec():
            keys = [field.keySequence().toString() for field in fields]
            if "" in keys or len(set(keys)) < len(keys) or set(keys).intersection({"Ctrl+C", "Ctrl+V", "Home", "End", "Esc"}):
                self.warning("快捷键不能为空、重复或与复制、粘贴、首尾定位、退出全屏冲突。")
                return
            for command, key in zip(self.commands, keys):
                self.settings.setValue("keys/" + command.text(), key)
                self._bind(command, QKeySequence(key))

    def _build_ui(self):
        widget = QWidget()
        self.setCentralWidget(widget)
        layout = QVBoxLayout(widget)
        bar = QHBoxLayout()
        layout.addLayout(bar)
        bar.addWidget(QLabel("OKut", objectName="logo"))
        button(bar, "新建", self.new, "Ctrl+N")
        button(bar, "打开", self.open_dialog, "Ctrl+O")
        button(bar, "保存", self.save, "Ctrl+S")
        button(bar, "另存为", lambda: self.save(True), "Ctrl+Shift+S")
        bar.addStretch()
        self.resolution = button(bar, "", self.canvas_dialog)
        button(bar, "导出 MP4", self.export, "Ctrl+E", True)

        vertical = QSplitter(Qt.Vertical)
        layout.addWidget(vertical)
        panels = QSplitter(Qt.Horizontal)
        vertical.addWidget(panels)
        left = panel(panels, "素材库")
        row = QHBoxLayout()
        left.addLayout(row)
        button(row, "＋  导入素材", self.import_dialog, "Ctrl+I", True)
        button(row, "导入文件夹", self.import_folder)
        row = QHBoxLayout()
        left.addLayout(row)
        self.category = QComboBox()
        self.category.addItems(["全部", "视频", "图片", "音频", "音效", "AI 视频", "离线"])
        self.search = QLineEdit(placeholderText="搜索文件或文件夹")
        self.search.setClearButtonEnabled(True)
        row.addWidget(self.category)
        row.addWidget(self.search, 1)
        self.library = QListWidget()
        self.library.setWordWrap(True)
        self.library.setTextElideMode(Qt.ElideMiddle)
        self.library.itemDoubleClicked.connect(lambda _: self.place())
        self.category.currentIndexChanged.connect(self.filter_library)
        self.search.textChanged.connect(self.filter_library)
        left.addWidget(self.library)
        row = QHBoxLayout()
        left.addLayout(row)
        button(row, "追加到末尾", self.place)
        button(row, "放在播放头", lambda: self.place(self.snap()))
        row = QHBoxLayout()
        left.addLayout(row)
        button(row, "预览素材", self.source_preview)
        button(row, "重新链接", self.relink)

        center = panel(panels, "预览")
        self.preview = Preview()
        center.addWidget(self.preview, 1)
        tools = QHBoxLayout()
        center.addLayout(tools)
        self.play = button(tools, "播放", self.toggle, "Space", True)
        self.preview.playing.connect(self.playback_changed)
        self.preview.moved.connect(self.move)
        self.preview.transformed.connect(self.change)
        self.preview.error.connect(self.warning)
        button(tools, "上一帧", lambda: self.step(-1), "Left")
        button(tools, "下一帧", lambda: self.step(1), "Right")
        self.clock = QLabel()
        tools.addWidget(self.clock, 1, Qt.AlignRight)
        button(tools, "全屏", self.fullscreen, "F11")
        self.panels, self.vertical = panels, vertical
        QShortcut(QKeySequence("Escape"), self, activated=lambda: self.isFullScreen() and self.fullscreen())

        right = panel(panels, "检查器")
        self.inspector = Inspector()
        self.inspector.apply.connect(lambda: self.change(self.inspector.update_clip, self.selected))
        right.addWidget(self.inspector)
        self.effects = button(right, "画面与声音", self.effect_dialog)
        right.addStretch()
        panels.setSizes([245, 650, 270])
        panels.setCollapsible(1, False)

        bottom = panel(vertical, "时间线")
        tools = QHBoxLayout()
        bottom.insertLayout(1, tools)
        self.undo = button(tools, "撤销", lambda: self.restore(self.past, self.future), "Ctrl+Z")
        self.redo = button(tools, "重做", lambda: self.restore(self.future, self.past), "Ctrl+Y")
        self.split = button(tools, "分割", lambda: self.change(editing.split, self.timeline.selection, self.snap()), "Ctrl+B")
        self.remove = button(tools, "删除", lambda: self.change(editing.remove, self.timeline.selection), "Delete")
        button(tools, "＋  字幕", self.caption, "Ctrl+T")
        tools.addStretch()
        tools.addWidget(QLabel("缩放"))
        zoom = QSlider(Qt.Horizontal, minimum=2, maximum=600, value=76)
        zoom.setFixedWidth(140)
        tools.addWidget(zoom)
        self.timeline = Timeline()
        bottom.addWidget(self.timeline)
        self.timeline.selected.connect(self.select)
        self.timeline.seeked.connect(self.seek)
        self.timeline.edited.connect(lambda *args: self.change(model.edit_clip, *args))
        zoom.valueChanged.connect(self.timeline.set_zoom)
        vertical.setSizes([455, 265])
        vertical.setChildrenCollapsible(False)
        editing.attach(self)
        ai = self.menuBar().addMenu("AI 与音效")
        ai.addAction("导入音效", self.import_sounds)
        for name, method in [("剪辑助手", "chat"), ("管理 AI 片段", "manage"), ("生成 AI 视频", "generate"),
                             ("合成音效", "sound"), ("模型配置", "settings")]:
            ai.addAction(name, lambda checked=False, key=method: self.ai(key))
        self.recent = self.menuBar().addMenu("最近打开")
        self.recent.aboutToShow.connect(self._recent)
        self.menuBar().addAction("快捷键", self.shortcuts)
        speech = self.menuBar().addMenu("口播与字幕")
        for label, name in [("识别字幕", "transcribe"), ("智能剪口播", "speech_cut"),
                            ("统一字幕样式", "apply_caption_style"),
                            ("导入 SRT", "import_srt"), ("导出 SRT", "export_srt")]:
            speech.addAction(label, lambda checked=False, key=name: self.speech(key))
        output = self.menuBar().addMenu("导出")
        output.addAction("MP4  ·  H.264", self.export)
        output.addAction("MP4  ·  H.265", lambda: self.export(True))
        output.addAction("剪映专业版", lambda: self.interchange("jianying"))
        output.addAction("DaVinci Resolve  ·  FCPXML", lambda: self.interchange("fcpxml"))
        capture = self.menuBar().addMenu("录制")
        capture.addAction("麦克风录音", lambda: self.record(False))
        capture.addAction("屏幕录制", lambda: self.record(True))
        QShortcut(QKeySequence("Home"), self, activated=lambda: self.seek(0))
        QShortcut(QKeySequence("End"), self, activated=lambda: self.seek(self.total))

    @property
    def root(self):
        return self.path.parent if self.path else Path.home()

    def _reset(self, draft, path=None, version=None):
        self.version = version
        self.conversation = []
        self.path = path
        self.draft = self.saved = draft
        self.selected = None
        self.ticks = 0
        self.past, self.future = [], []
        self.category.setCurrentIndex(0)
        self.search.clear()
        self.refresh()

    def _title(self):
        name = self.path if self.path else self.draft["name"]
        self.setWindowTitle(f"{name}[*]   ·   OKut")
        self.setWindowModified(self.draft != self.saved)

    def warning(self, message):
        QMessageBox.warning(self, "OKut", str(message))

    def refresh(self):
        self._title()
        spec = canvas(self.draft)
        self.frame = spec["frameTicks"]
        self.resolution.setText(f"{spec['width']} × {spec['height']}   {SCALE / self.frame:.2f} fps")
        self.total = duration(self.draft)
        self.play.setEnabled(bool(self.total))
        self.undo.setEnabled(bool(self.past))
        self.redo.setEnabled(bool(self.future))
        current = self.library.currentRow()
        self.library.clear()
        self.media = {}
        sounds = set(self.draft.get("soundEffectIDs", []))
        for media in self.draft["media"]:
            if media.get("mediaKind") in ("text", "aiPlaceholder") or not media.get("url"):
                continue
            self.media[media["id"]] = media
            try:
                present = media_path(media, self.root).is_file()
            except (ValueError, OSError):
                present = False
            source = unquote(media["url"])
            name = source.rsplit("/", 1)[-1]
            kind = {"audio": "音频", "image": "图片", "video": "视频"}[media.get("mediaKind", "video")]
            if media["id"] in sounds:
                kind = "音效"
            elif media.get("aiSegmentNumber") or media.get("aiLibraryRole") == "savedOutput":
                kind = "AI 视频"
            item = QListWidgetItem(f"{kind if present else '离线'}   {name}\n{timecode(media['duration'])}")
            item.setToolTip(source)
            item.setData(Qt.UserRole, media["id"])
            item.setData(Qt.UserRole + 1, (kind, present))
            self.library.addItem(item)
        self.library.setCurrentRow(max(0, current))
        self.filter_library()
        if not find_clip(self.draft, self.selected)[1]:
            self.selected = None
        self.timeline.set_project(self.draft, self.selected)
        self.select(self.selected)
        self.move(min(self.ticks, self.total))
        self.preview.set_project(self.draft, self.root, self.ticks)

    def select(self, clip_id):
        self.selected = clip_id
        self.preview.select(clip_id)
        self.inspector.select(self.draft, clip_id)
        self.split.setEnabled(bool(self.total))
        for control in (self.remove, self.effects):
            control.setEnabled(bool(clip_id))

    def move(self, ticks):
        self.ticks = ticks
        self.timeline.set_playhead(ticks)
        self.clock.setText(f"{timecode(ticks)}  /  {timecode(self.total)}")

    def snap(self):
        return (self.ticks + self.frame // 2) // self.frame * self.frame

    def seek(self, ticks):
        self.preview.player.pause()
        self.move(max(0, min(self.total, ticks)))
        self.preview.seek(self.ticks)

    def step(self, direction):
        self.seek(self.snap() + direction * self.frame)

    def playback_changed(self, playing):
        key = self.play.shortcut()
        self.play.setText("暂停" if playing else "播放")
        self._bind(self.play, key)

    def toggle(self):
        try:
            self.preview.toggle()
        except (ValueError, OSError) as exc:
            self.warning(exc)

    def snapshot(self):
        return self.draft, self.selected, self.ticks

    def change(self, operation, *args):
        self.preview.player.pause()
        draft = deepcopy(self.draft)
        try:
            result = operation(draft, *args)
            model._validate(draft, self.root)
        except (ValueError, OSError) as exc:
            self.warning(exc)
            return
        if draft == self.draft:
            return
        self.past.append(self.snapshot())
        self.past = self.past[-50:]
        self.future.clear()
        self.draft = draft
        if isinstance(result, str):
            self.selected = result
            _, item = find_clip(draft, result)
            if item:
                self.ticks = item["position"]
        self.refresh()

    def restore(self, source, destination):
        if source:
            destination.append(self.snapshot())
            self.draft, self.selected, self.ticks = source.pop()
            self.refresh()

    def _remember(self, path):
        recent = self.settings.value("recent", [], type=list)
        self.settings.setValue("recent", [str(path)] + [p for p in recent if p != str(path)][:9])

    def _recent(self):
        self.recent.clear()
        for path in self.settings.value("recent", [], type=list):
            self.recent.addAction(path, lambda checked=False, p=path: self.open_path(Path(p)))
        if self.recent.isEmpty():
            self.recent.addAction("还没有草稿").setEnabled(False)

    def confirm(self):
        if self.draft == self.saved:
            return True
        answer = QMessageBox.question(self, "OKut", "要保存当前草稿的修改吗？",
                                      QMessageBox.Save | QMessageBox.Discard | QMessageBox.Cancel)
        return answer == QMessageBox.Discard or (answer == QMessageBox.Save and self.save())

    def new(self):
        if self.confirm():
            self._reset(model.new_draft())

    def open_dialog(self):
        filename, _ = QFileDialog.getOpenFileName(self, "打开草稿", str(self.root), DRAFT)
        if filename:
            self.open_path(Path(filename))

    def open_path(self, path):
        from .effects import compatibility_warnings
        if not self.confirm():
            return
        try:
            version = revision(path)
            draft = model.load_draft(path)
        except (ValueError, OSError) as exc:
            self.warning(exc)
            return
        issues = compatibility_warnings(draft)
        if issues:
            self.warning("以下效果可能与原稿不同，请另存副本。\n" + "\n".join(issues))
        self._reset(draft, path, version)
        self._remember(path)

    def save(self, save_as=False):
        path = self.path
        if not path or save_as:
            filename, _ = QFileDialog.getSaveFileName(self, "保存草稿", str(self.root / "OKut.json"), DRAFT)
            if not filename:
                return False
            path = Path(filename)
        try:
            if path.suffix.lower() != ".json":
                raise ValueError("请选择 .json 草稿文件。")
            with locked(path):
                if self.path == path and self.version and revision(path) != self.version:
                    raise ValueError("其他程序已更新此草稿。请另存副本或重新打开，避免覆盖外部修改。")
                model.save_draft(self.draft, path)
                self.version = revision(path)
        except (OSError, ValueError) as exc:
            self.warning(exc)
            return False
        self.saved, self.path = self.draft, path
        self._remember(path)
        self._title()
        return True

    def closeEvent(self, event):
        if self.confirm():
            self.preview.shutdown()
            event.accept()
        else:
            event.ignore()

    def fullscreen(self):
        leave = self.isFullScreen()
        for widget in (self.panels.widget(0), self.panels.widget(2), self.vertical.widget(1), self.menuBar()):
            widget.setVisible(leave)
        if leave:
            self.showMaximized() if self.was_maximized else self.showNormal()
        else:
            self.was_maximized = self.isMaximized()
            self.showFullScreen()

    def filter_library(self):
        query, key = self.search.text().strip().casefold(), self.category.currentText()
        first = -1
        for i in range(self.library.count()):
            item = self.library.item(i)
            category, present = item.data(Qt.UserRole + 1)
            visible = (key in ("全部", category) or (key == "离线" and not present))
            item.setHidden(not visible or query not in item.toolTip().casefold())
            if first == -1 and not item.isHidden():
                first = i
        current = self.library.currentItem()
        if current is None or current.isHidden():
            self.library.setCurrentRow(first)

    def source_preview(self):
        item = self.library.currentItem()
        if item:
            self.preview.player.pause()
            media = self.media[item.data(Qt.UserRole)]
            try:
                preview_media(self, media_path(media, self.root), media.get("mediaKind", "video"))
            except (ValueError, OSError) as exc:
                self.warning(exc)

    def import_folder(self):
        folder = QFileDialog.getExistingDirectory(self, "导入文件夹", str(self.root))
        if folder:
            self.import_media([Path(folder)])

    def import_dialog(self):
        paths, _ = QFileDialog.getOpenFileNames(self, "导入素材", str(self.root), MEDIA)
        if paths:
            self.import_media([Path(p) for p in paths])

    def import_sounds(self):
        paths, _ = QFileDialog.getOpenFileNames(self, "导入音效", str(self.root),
                                                 "音效 (*.wav *.mp3 *.aac *.m4a *.flac *.ogg *.aif *.aiff)")
        if paths:
            self.import_media([Path(p) for p in paths], sounds=True)

    def import_media(self, paths, place=False, sounds=False):
        files = inspect_media(self, paths)
        if not files:
            return

        def add(draft):
            clip = None
            first_import = not draft["media"]
            for path, info in files:
                if sounds and info["mediaKind"] != "audio":
                    raise ValueError("音效库仅接受音频文件。")
                media = model.add_media(draft, path, info)
                if sounds:
                    draft.setdefault("soundEffectIDs", []).append(media["id"])
                elif place or (first_import and not clip):
                    clip = model.append_clip(draft, media["id"], self.snap() if place else None)
            return clip

        current = self.library.count()
        self.change(add)
        if self.library.count() > current:
            self.search.clear()
            self.category.setCurrentText("音效" if sounds else "全部")
            self.library.setCurrentRow(current)

    def dragEnterEvent(self, event):
        urls = event.mimeData().urls()
        if urls and all(u.isLocalFile() for u in urls):
            event.acceptProposedAction()

    def dropEvent(self, event):
        paths = [Path(u.toLocalFile()) for u in event.mimeData().urls() if u.isLocalFile()]
        if len(paths) == 1 and paths[0].suffix.lower() == ".json":
            self.open_path(paths[0])
        elif paths:
            self.import_media(paths)
        event.acceptProposedAction()

    def relink(self):
        item = self.library.currentItem()
        if not item:
            return
        filename, _ = QFileDialog.getOpenFileName(self, "选择原始素材", str(self.root), MEDIA)
        if not filename:
            return

        def replace(draft):
            media = next(m for m in draft["media"] if m["id"] == item.data(Qt.UserRole))
            info = probe(Path(filename))
            if (info["mediaKind"] != media.get("mediaKind", "video")
                    or (media["hasAudio"] and not info["hasAudio"])
                    or (info["mediaKind"] != "image" and info["duration"] + self.frame < media["duration"])):
                raise ValueError("请选择同类型、具有原音轨且时长足够的素材。")
            media["url"] = Path(filename).as_uri()
            media["canvas"] = info["canvas"]
            media["hasAudio"] = info["hasAudio"]
            media_path(media, self.root)

        self.change(replace)

    def place(self, position=None):
        item = self.library.currentItem()
        if item:
            self.change(model.append_clip, item.data(Qt.UserRole), position)

    def caption(self):
        text, ok = QInputDialog.getMultiLineText(self, "添加字幕", "字幕内容")
        if ok:
            start = self.snap()
            remaining = self.total - start
            length = min(3 * SCALE, remaining) if remaining >= self.frame else 3 * SCALE
            self.change(model.add_text, text, start, length)

    def canvas_dialog(self):
        from PySide6.QtWidgets import QDialog, QDialogButtonBox, QDoubleSpinBox, QSpinBox
        dialog = QDialog(self)
        dialog.setWindowTitle("画布设置")
        form = QFormLayout(dialog)
        spec = canvas(self.draft)
        width, height = (QSpinBox(minimum=2, maximum=8192, singleStep=2, value=spec[k])
                         for k in ("width", "height"))
        fps = QDoubleSpinBox(minimum=1, maximum=120, decimals=3, value=SCALE / self.frame)
        form.addRow("宽度", width)
        form.addRow("高度", height)
        form.addRow("帧率", fps)
        buttons = QDialogButtonBox(QDialogButtonBox.Ok | QDialogButtonBox.Cancel)
        buttons.accepted.connect(dialog.accept)
        buttons.rejected.connect(dialog.reject)
        form.addRow(buttons)
        if dialog.exec():
            size = {"width": width.value() // 2 * 2, "height": height.value() // 2 * 2,
                    "frameTicks": round(SCALE / fps.value())}
            self.change(lambda d: d.update(customCanvas=size))

    def effect_dialog(self):
        from .effects import edit_effects
        self.change(lambda d: edit_effects(self, d, self.selected))

    def ai(self, action):
        from . import ai
        if action == "settings":
            try:
                ai.settings(self)
            except ValueError as exc:
                self.warning(exc)
        elif self.path or self.save():
            if action == "manage":
                from .segment_dialog import manage
                return self.change(lambda d: manage(self, d, self.root, self.selected, self.snap()))
            args = [self.selected] if action != "sound" else []
            self.change(lambda d: getattr(ai, action)(self, d, self.root, *args, self.snap()))

    def speech(self, action):
        from . import speech
        args = [self.selected] if action in ("transcribe", "speech_cut", "apply_caption_style") else []
        self.change(lambda d: getattr(speech, action)(self, d, self.root, *args))

    def record(self, screen):
        from .recording import record
        self.preview.player.pause()
        if self.path or self.save():
            try:
                path = record(self, self.root, screen)
                if path:
                    self.import_media([path], place=True)
            except (ValueError, OSError) as exc:
                self.warning(exc)

    def interchange(self, format):
        from .interchange import export_project
        self.change(lambda d: export_project(self, d, self.root, format))

    def export(self, hevc=False):
        self.preview.player.pause()
        filename, _ = QFileDialog.getSaveFileName(self, "导出视频", str(self.root / "OKut.mp4"), "MP4 (*.mp4)")
        if filename:
            try:
                if Path(filename).suffix.lower() != ".mp4":
                    raise ValueError("请选择 .mp4 视频文件。")
                if render_movie(self, self.draft, self.root, Path(filename), hevc=hevc):
                    self.statusBar().showMessage(f"已导出到 {filename}", 10000)
            except (ValueError, OSError) as exc:
                self.warning(exc)

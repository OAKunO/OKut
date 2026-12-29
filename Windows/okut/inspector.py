"""Clip properties in seconds on screen and OKut ticks on disk."""

from PySide6.QtCore import Signal
from PySide6.QtWidgets import (
    QDoubleSpinBox, QFormLayout, QLabel, QPlainTextEdit, QPushButton, QSpinBox, QWidget,
)

from .draft import SCALE, canvas, edit_clip, placements


def find_clip(draft, clip_id):
    return next(((t, p) for t, p in placements(draft) if p["clip"]["id"] == clip_id), (None, None))


class Inspector(QWidget):
    apply = Signal()

    def __init__(self):
        super().__init__()
        self.form = QFormLayout(self)
        self.form.setContentsMargins(0, 0, 0, 0)
        self.hint = QLabel("在时间线上选择片段，可调整起点、时长和素材入点。")
        self.hint.setWordWrap(True)
        self.form.addRow(self.hint)
        self.fields = []
        for label in ("时间线起点", "素材入点", "时长"):
            field = QDoubleSpinBox(decimals=3, suffix=" 秒")
            field.setRange(-2073600, 2073600)
            self.form.addRow(label, field)
            self.fields.append(field)
        self.text = QPlainTextEdit()
        self.text.setFixedHeight(64)
        self.size = QSpinBox(minimum=6, maximum=1000, suffix=" px")
        self.volume = QDoubleSpinBox(maximum=31622.77, suffix=" %")
        self.form.addRow("字幕", self.text)
        self.form.addRow("字号", self.size)
        self.form.addRow("音量", self.volume)
        self.submit = QPushButton("应用修改")
        self.submit.clicked.connect(self.apply)
        self.form.addRow(self.submit)

    def select(self, draft, clip_id):
        track, item = find_clip(draft, clip_id)
        for row in range(self.form.rowCount()):
            self.form.setRowVisible(row, (item is None) == (row == 0))
        if item is None:
            return
        clip = item["clip"]
        media = next(m for m in draft["media"] if m["id"] == clip["mediaID"])
        self.form.setRowVisible(self.fields[1], media.get("mediaKind") not in ("image", "text"))
        self.original = item["position"], clip["start"], clip["duration"]
        for widget, ticks in zip(self.fields, self.original):
            widget.setSingleStep(canvas(draft)["frameTicks"] / SCALE)
            widget.setValue(ticks / SCALE)
        style = clip.get("textStyle")
        self.form.setRowVisible(self.text, bool(style))
        self.form.setRowVisible(self.size, bool(style))
        if style:
            self.text.setPlainText(style["content"])
            self.size.setValue(style["fontSize"])
        self.form.setRowVisible(self.volume, "sourceVideoTrackID" in track)
        volume = clip.get("audio", {}).get("volume", {})
        self.volume.setEnabled(not volume.get("keys"))
        self.volume.setValue(100 * volume.get("base", 1))

    def update_clip(self, draft, clip_id):
        track, item = find_clip(draft, clip_id)
        frame = canvas(draft)["frameTicks"]

        def value(field, original):
            if abs(field.value() - original / SCALE) <= .000501:
                return original
            return round(field.value() * SCALE / frame) * frame

        edit_clip(draft, clip_id, *(value(f, t) for f, t in zip(self.fields, self.original)))
        clip = item["clip"]
        if "textStyle" in clip:
            text = self.text.toPlainText()
            if not text.strip():
                raise ValueError("字幕内容不能为空。")
            clip["textStyle"].update(content=text, fontSize=self.size.value())
        if "sourceVideoTrackID" in track:
            gain = clip.get("audio", {}).get("volume", {}).get("base", 1)
            if self.volume.isEnabled() and abs(gain * 100 - self.volume.value()) > .005:
                clip.setdefault("audio", {})["volume"] = {"base": self.volume.value() / 100, "keys": []}

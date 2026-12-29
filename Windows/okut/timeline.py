"""Frame-aligned OKut timeline with fixed track headers and ruler."""

from bisect import bisect_right
from collections import Counter
from dataclasses import dataclass
from urllib.parse import unquote

from PySide6.QtCore import QPoint, QRect, Qt, Signal
from PySide6.QtGui import QColor, QPainter, QPen, QPolygon
from PySide6.QtWidgets import QAbstractScrollArea

from .draft import SCALE, canvas, duration, placements
from .editing import linked_ids
from .effects import source_offset, timeline_offset


HEADER, RULER, ROW = 69, 32, 48
STEPS = (.25, .5, 1, 2, 5, 10, 15, 30, 60, 120)
VIDEO = ("视频", "#fbf0d5", "#9f5f20")
AUDIO = ("音频", "#dcecda", "#365c3c")
TEXT = ("文字", "#ece3f5", "#7f59a5")


@dataclass
class _Drag:
    item: dict
    action: str
    origin: int
    preview: tuple[int, int, int]
    members: set
    earliest: int


class Timeline(QAbstractScrollArea):
    selected = Signal(str)
    # Qt's int would overflow after just under ten hours at 60,000 ticks/s.
    seeked = Signal(object)
    edited = Signal(str, object, object, object)
    moved = Signal(object, object)

    def __init__(self):
        super().__init__()
        self.setFrameShape(QAbstractScrollArea.NoFrame)
        self.setMouseTracking(True)
        self.setMinimumHeight(RULER + ROW + 20)
        self._zoom = 76
        self._playhead = self._length = 0
        self._rows = []
        self._frame = 2000
        self._drag = None
        self._box_origin = self._box = None
        self.selection = set()
        self.snapping = False
        self._scrubbing = False

    def set_project(self, draft: dict, selected_id: str | None):
        self._draft = draft
        self.selection = {selected_id} if selected_id else set()
        self._media = {m["id"]: m for m in draft["media"]}
        self._rows = [(t, TEXT if t.get("isTextTrack") else VIDEO) for t in draft["tracks"]]
        self._rows.extend((t, AUDIO) for t in draft.get("audioTracks", []))
        self._edges = sorted({item["position"] + offset for track, _ in self._rows
                              for item in track["placements"] for offset in (0, item["clip"]["duration"])})
        self._length = duration(draft)
        self._frame = canvas(draft)["frameTicks"]
        self._drag = None
        self._box_origin = self._box = None
        self._update_scrollbars()

    def set_playhead(self, ticks: int):
        self._playhead = ticks
        x = self._x(ticks)
        if x < HEADER or x >= self.viewport().width():
            self.horizontalScrollBar().setValue(round(ticks * self._zoom / SCALE) - 32)
        self.viewport().update()

    def set_zoom(self, pixels_per_second: int):
        bar = self.horizontalScrollBar()
        anchor = self._x(self._playhead) - HEADER
        if not 0 <= anchor <= bar.pageStep():
            anchor = bar.pageStep() // 2
        seconds = (bar.value() + anchor) / self._zoom
        self._zoom = max(1, min(1000, pixels_per_second))
        self._update_scrollbars()
        bar.setValue(round(seconds * self._zoom) - anchor)

    def _update_scrollbars(self):
        h, v = self.horizontalScrollBar(), self.verticalScrollBar()
        h.setPageStep(max(1, self.viewport().width() - HEADER))
        v.setPageStep(max(1, self.viewport().height() - RULER))
        pixels = round(self._length * self._zoom / SCALE)
        h.setRange(0, min(2**31 - 1, max(0, pixels + 78 - h.pageStep())))
        v.setRange(0, max(0, ROW * len(self._rows) - v.pageStep()))
        self.viewport().update()

    def resizeEvent(self, event):
        super().resizeEvent(event)
        self._update_scrollbars()

    def scrollContentsBy(self, dx, dy):
        # Headers and ruler only move along one axis each.
        self.viewport().update()

    def wheelEvent(self, event):
        if not self.verticalScrollBar().maximum() and event.angleDelta().y():
            h = self.horizontalScrollBar()
            h.setValue(h.value() - (event.pixelDelta().y() or event.angleDelta().y()))
        else:
            super().wheelEvent(event)

    def _x(self, ticks):
        return HEADER + round(ticks * self._zoom / SCALE) - self.horizontalScrollBar().value()

    def _ticks(self, x):
        return round((x - self._x(0)) * SCALE / self._zoom)

    def _snap(self, ticks):
        return (ticks + self._frame // 2) // self._frame * self._frame

    def _magnet(self, ticks, edges=()):
        if self.snapping:
            offsets = []
            for edge in edges or (0,):
                pos = ticks + edge
                i = bisect_right(self._edges, pos)
                near = self._edges[max(0, i-2):i+2]
                offsets.extend(t - pos for t in near if t not in edges)
                if edges:
                    offsets.append(self._playhead - pos)
            if offsets and abs(delta := min(offsets, key=abs)) * self._zoom <= 7 * SCALE:
                ticks += delta
        return self._snap(ticks)

    def _item_index(self, items, x):
        # Hit testing uses the same rounded pixel boundaries as painting.
        return bisect_right(items, x, key=lambda item: self._x(item["position"])) - 1

    def paintEvent(self, event):
        view = self.viewport()
        w, h = view.width(), view.height()
        with QPainter(view) as p:
            p.fillRect(view.rect(), QColor("#fefdf9"))
            p.fillRect(0, 0, HEADER, h, QColor("#f8f5ee"))
            p.setRenderHint(QPainter.Antialiasing)
            self._draw_tracks(p, w, h)
            self._draw_ruler(p, w, h)
            if self._box:
                p.setPen(QColor("#275785"))
                p.setBrush(QColor(39, 87, 133, 35))
                p.drawRect(self._box)

    def _draw_tracks(self, p, w, h):
        numbers = Counter()
        shift = self._drag.preview[0] - self._drag.item["position"] if self._drag else 0
        offset = round(shift * self._zoom / SCALE)
        for i, (track, colors) in enumerate(self._rows):
            title, fill, ink = colors
            numbers[title] += 1
            y = RULER + ROW * i - self.verticalScrollBar().value()
            if y + ROW <= RULER or y >= h:
                continue
            p.setPen(QColor("#e7e3da"))
            p.drawLine(0, y + ROW, w, y + ROW)
            p.setPen(QColor(ink))
            label = "主轨" if track["isPrimary"] else f"{title} {numbers[title]}"
            p.drawText(QRect(0, y, HEADER, ROW), Qt.AlignCenter, label)
            items = track["placements"]
            first = self._item_index(items, HEADER - max(0, offset))
            for j in range(max(0, first), len(items)):
                item = items[j]
                if self._x(item["position"]) >= w - min(0, offset):
                    break
                clip = item["clip"]
                if self._drag and self._drag.item is item:
                    position, _, length = self._drag.preview
                else:
                    position, length = item["position"], clip["duration"]
                    if self._drag and clip["id"] in self._drag.members:
                        position += shift
                left = self._x(position)
                right = max(left + 1, self._x(position + length))
                rect = QRect(max(HEADER, left), y + 4, min(w, right) - max(HEADER, left), ROW - 8)
                if rect.isEmpty():
                    continue
                active = clip["id"] in self.selection
                fill, ink = ("#dceafa", "#275785") if self._media[clip["mediaID"]].get("compoundContents") else colors[1:]
                if rect.width() < 4:
                    p.fillRect(rect, QColor(ink))
                    continue
                p.setBrush(QColor(fill))
                p.setPen(QPen(QColor(ink) if active else QColor(fill).darker(110), 2 if active else 1))
                p.drawRoundedRect(rect.adjusted(1, 1, -1, -1), 5, 5)
                p.setPen(QColor(ink))
                if active and rect.width() >= 20:
                    for x in (left + 4, right - 4):
                        if rect.contains(x, y + 12):
                            p.drawLine(x, y + 16, x, y + ROW - 16)
                if rect.width() > 24:
                    media = self._media[clip["mediaID"]]
                    path = media.get("projectPath") or unquote(media.get("url") or "")
                    name = ((clip.get("textStyle") or {}).get("content") or clip.get("aiTitle")
                            or path.rsplit("/", 1)[-1] or "AI 片段")
                    area = rect.adjusted(9, 0, -9, 0)
                    if area.width() > 130:
                        seconds = f"{length / SCALE:.2f} s"
                        p.drawText(area, Qt.AlignRight | Qt.AlignVCenter, seconds)
                        area.adjust(0, 0, -p.fontMetrics().horizontalAdvance(seconds) - 12, 0)
                    text = p.fontMetrics().elidedText(name.split("\n")[0], Qt.ElideMiddle, area.width())
                    p.drawText(area, Qt.AlignVCenter, text)

    def _draw_ruler(self, p, w, h):
        p.fillRect(0, 0, w, RULER, QColor("#f8f5ee"))
        p.setPen(QColor("#786b59"))
        step = next(s for s in STEPS if s * self._zoom >= 70)
        first = int(self._ticks(HEADER) // (step * SCALE))
        for i in range(first, first + w // 70 + 2):
            t = i * step
            for sub in range(5):
                x = self._x((t + step * sub / 5) * SCALE)
                if x >= HEADER:
                    p.drawLine(x, RULER - (8 if sub == 0 else 4), x, RULER)
                    if sub == 0:
                        label = f"{int(t // 60):02d}:{int(t % 60):02d}" if step >= 1 else f"{t:g}s"
                        p.drawText(x + 3, RULER - 12, label)
        x = self._x(self._playhead)
        if HEADER <= x <= w:
            p.setPen(QPen(QColor("#a84129"), 2))
            p.setBrush(QColor("#a84129"))
            p.drawLine(x, 10, x, h)
            p.drawPolygon(QPolygon([QPoint(x - 5, 2), QPoint(x + 5, 2), QPoint(x, 11)]))

    def _hit(self, point):
        x, y = point.x(), point.y()
        row = (y - RULER + self.verticalScrollBar().value()) // ROW
        if x < HEADER or y < RULER or row >= len(self._rows):
            return None, None
        items = self._rows[row][0]["placements"]
        i = self._item_index(items, x)
        if i < 0:
            return None, None
        item = items[i]
        left = x - self._x(item["position"])
        right = self._x(item["position"] + item["clip"]["duration"]) - x
        if left > 0 and right <= 0:
            return None, None
        handle = min(7, (left + right) // 3)
        return item, "left" if left < handle else "right" if right <= handle else "move"

    def _edit(self, x):
        item, action = self._drag.item, self._drag.action
        clip = item["clip"]
        media = self._media[clip["mediaID"]]
        still = media.get("mediaKind") in ("text", "image", "aiPlaceholder")
        pos, start, length = item["position"], clip["start"], clip["duration"]
        if x == self._drag.origin:
            return pos, start, length
        edges = (pos, pos + length) if action == "move" else (pos if action == "left" else pos + length,)
        delta = self._magnet(round((x - self._drag.origin) * SCALE / self._zoom), edges)
        minimum = min(length, self._frame)
        if action == "left":
            lower = -pos if still else max(-pos, timeline_offset(clip, media["start"] - start))
            delta = max(lower, min(delta, length - minimum))
            source = start if still else max(media["start"], start + source_offset(clip, delta))
            return pos + delta, source, length - delta
        if action == "right":
            length = max(minimum, length + delta)
            if not still:
                available = media["start"] + media["duration"] - start
                length = min(length, timeline_offset(clip, available))
                if source_offset(clip, length) > available:
                    length -= 1
            return pos, start, length
        return pos + max(-self._drag.earliest, delta), start, length

    def _select_box(self, point):
        if not self._box and (point - self._box_origin).manhattanLength() < 4:
            return
        point = QPoint(max(HEADER, point.x()), max(RULER, point.y()))
        box = self._box = QRect(self._box_origin, point).normalized()
        self.selection = self._box_base.copy()
        for i, (track, _) in enumerate(self._rows):
            y = RULER + ROW * i - self.verticalScrollBar().value()
            if y + ROW - 4 <= box.top() or y + 4 > box.bottom():
                continue
            for item in track["placements"]:
                if self._x(item["position"]) > box.right():
                    break
                if self._x(item["position"] + item["clip"]["duration"]) > box.left():
                    self.selection.add(item["clip"]["id"])
        self.viewport().update()

    def _seek(self, x):
        self.seeked.emit(min(self._length, max(0, self._magnet(self._ticks(x)))))

    def mousePressEvent(self, event):
        point = event.position().toPoint()
        if event.button() != Qt.LeftButton or point.x() < HEADER:
            return
        item, action = self._hit(point)
        if item:
            clip = item["clip"]
            ident = clip["id"]
            if event.modifiers() & Qt.ControlModifier:
                self.selection.symmetric_difference_update({ident})
                self.selected.emit(ident if ident in self.selection else next(iter(self.selection), ""))
                self.viewport().update()
                return
            if action != "move" or ident not in self.selection:
                self.selection = {ident}
            self.selected.emit(ident)
            members = linked_ids(self._draft, self.selection) if action == "move" else {ident}
            earliest = min(p["position"] for _, p in placements(self._draft) if p["clip"]["id"] in members)
            self._drag = _Drag(item, action, point.x(), (item["position"], clip["start"], clip["duration"]),
                               members, earliest)
            self.viewport().update()
        elif point.y() >= RULER:
            self._box_origin = point
            self._box_base = self.selection if event.modifiers() & Qt.ControlModifier else set()
        else:
            self._scrubbing = True
            self._seek(point.x())

    def mouseMoveEvent(self, event):
        point = event.position().toPoint()
        if self._drag:
            self._drag.preview = self._edit(point.x())
            self.viewport().update()
        elif self._box_origin is not None:
            self._select_box(point)
        elif self._scrubbing:
            self._seek(point.x())
        else:
            _, action = self._hit(point)
            self.viewport().setCursor(Qt.SizeHorCursor if action in ("left", "right") else Qt.ArrowCursor)

    def mouseReleaseEvent(self, event):
        if event.button() == Qt.LeftButton:
            self._scrubbing = False
            if self._box_origin is not None:
                point = event.position().toPoint()
                self._select_box(point)
                if self._box:
                    first = next((p["clip"]["id"] for _, p in placements(self._draft)
                                  if p["clip"]["id"] in self.selection), "")
                    self.selected.emit(first)
                else:
                    self._seek(point.x())
                self._box_origin = self._box = None
                self.viewport().update()
            if self._drag:
                item = self._drag.item
                x = event.position().toPoint().x()
                clicked = x == self._drag.origin
                result = self._edit(x)
                self._drag = None
                self.viewport().update()
                clip = item["clip"]
                if result != (item["position"], clip["start"], clip["duration"]):
                    if len(self.selection) > 1:
                        selected = self.selection
                        self.moved.emit(selected, result[0] - item["position"])
                        self.selection = selected  # Editor refresh resets selection.
                    else:
                        self.edited.emit(clip["id"], *result)
                elif clicked:
                    self.selection = {clip["id"]}

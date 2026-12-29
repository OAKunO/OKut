import unittest

from PySide6.QtCore import QPoint, Qt
from PySide6.QtTest import QTest
from PySide6.QtWidgets import QApplication

from okut.draft import SCALE, add_text, new_draft
from okut.timeline import HEADER, ROW, RULER, Timeline


class TimelineTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def setUp(self):
        self.draft = new_draft()
        self.clip = add_text(self.draft, "字幕", SCALE, 3 * SCALE)
        self.timeline = Timeline()
        self.addCleanup(self.timeline.close)
        self.timeline.resize(600, 180)
        self.timeline.set_project(self.draft, None)
        self.timeline.set_zoom(100)
        self.timeline.show()
        self.app.processEvents()
        self.view = self.timeline.viewport()

    def test_drag_commit_on_release(self):
        selected, edits = [], []
        self.timeline.selected.connect(selected.append)
        self.timeline.edited.connect(lambda *args: edits.append(args))
        y = RULER + ROW // 2 + ROW * next(
            i for i, t in enumerate(self.draft["tracks"]) if t.get("isTextTrack")
        )
        for x, dx, expected in [
            (200, 50, (SCALE * 3 // 2, 0, 3 * SCALE)),
            (102, 50, (SCALE * 3 // 2, 0, SCALE * 5 // 2)),
            (398, -100, (SCALE, 0, 2 * SCALE)),
        ]:
            start = QPoint(HEADER + x, y)
            end = start + QPoint(dx, 0)
            QTest.mousePress(self.view, Qt.LeftButton, pos=start)
            QTest.mouseMove(self.view, end)
            self.assertEqual(selected.pop(), self.clip)
            self.assertFalse(edits)
            QTest.mouseRelease(self.view, Qt.LeftButton, pos=end)
            self.assertEqual(edits.pop(), (self.clip, *expected))

    def test_box_select_and_move_clamps_earliest_clip(self):
        second = add_text(self.draft, "片尾", 4 * SCALE, SCALE)
        self.timeline.set_project(self.draft, None)
        moves = []
        self.timeline.moved.connect(lambda *args: moves.append(args))
        y = RULER + ROW // 2
        anchor = QPoint(HEADER + 450, y)
        QTest.mousePress(self.view, Qt.LeftButton, pos=QPoint(HEADER + 50, y + ROW))
        QTest.mouseMove(self.view, anchor)
        QTest.mouseRelease(self.view, Qt.LeftButton, pos=anchor)
        self.assertEqual(self.timeline.selection, {self.clip, second})
        target = anchor - QPoint(200, 0)
        QTest.mousePress(self.view, Qt.LeftButton, pos=anchor)
        QTest.mouseMove(self.view, target)
        self.assertFalse(moves)
        QTest.mouseRelease(self.view, Qt.LeftButton, pos=target)
        self.assertEqual(moves, [({self.clip, second}, -SCALE)])
        self.assertEqual(self.timeline.selection, {self.clip, second})

    def test_seek_scrolled_ruler(self):
        seeks = []
        self.timeline.seeked.connect(seeks.append)
        offset = 12 * 3600  # Exceeds a signed 32-bit number of OKut ticks.
        add_text(self.draft, "片尾", offset * SCALE, 4 * SCALE)
        self.timeline.set_project(self.draft, None)
        self.timeline.set_zoom(300)
        self.timeline.horizontalScrollBar().setValue(offset * 300)
        QTest.mouseClick(self.view, Qt.LeftButton, pos=QPoint(HEADER + 151, 8))
        self.assertEqual(seeks, [offset * SCALE + SCALE // 2])

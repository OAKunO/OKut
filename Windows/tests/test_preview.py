import unittest
from copy import deepcopy
from pathlib import Path

from PySide6.QtCore import QPoint, Qt
from PySide6.QtGui import QImage
from PySide6.QtTest import QTest
from PySide6.QtWidgets import QApplication

from okut.draft import SCALE, add_media, add_text, append_clip, new_draft
from okut.effects import picture_defaults
from okut.preview import Preview


class PreviewTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def setUp(self):
        self.preview = Preview()
        self.addCleanup(self.preview.close)
        self.addCleanup(self.preview.shutdown)
        self.preview.resize(500, 400)
        self.preview.show()
        self.app.processEvents()
        self.ops = []
        self.preview.transformed.connect(self.ops.append)
        self.draft = new_draft()
        self.draft["canvas"] = {"width": 1000, "height": 600, "frameTicks": 2000}

    def select(self, clip):
        self.preview.select(clip)
        self.preview.set_project(self.draft, Path.cwd(), SCALE//2)
        self.preview.timer.stop()
        self.preview.frame = QImage(500, 300, QImage.Format_RGB32)
        self.preview.frame.fill(Qt.black)

    def drag(self, start, delta):
        QTest.mousePress(self.preview, Qt.LeftButton, pos=start)
        QTest.mouseMove(self.preview, start+delta)
        self.assertFalse(self.ops)
        QTest.mouseRelease(self.preview, Qt.LeftButton, pos=start+delta)

    def test_animated_video_position(self):
        media = add_media(self.draft, Path.cwd() / "a.mp4", {
            "canvas": self.draft["canvas"], "duration": SCALE, "hasAudio": False})
        clip_id = append_clip(self.draft, media["id"])
        clip = self.draft["tracks"][0]["placements"][0]["clip"]
        picture = clip["videoAdjustments"] = picture_defaults()
        keys = picture["position"]["keys"]
        keys.extend([{"time": 0, "value": {"x": 0, "y": 0}},
                     {"time": SCALE, "value": {"x": 100, "y": 0}}])
        self.select(clip_id)
        self.drag(QPoint(250, 15), QPoint(40, 0))  # Letterbox outside the image.
        self.assertFalse(self.ops)
        before = deepcopy(self.draft)
        self.drag(QPoint(250, 200), QPoint(10, 15))
        self.assertEqual(self.draft, before)
        self.ops.pop()(self.draft)
        self.assertEqual(keys[1], {"time": SCALE//2, "value": {"x": 70, "y": 30}})

    def test_text_move_and_scale(self):
        self.select(add_text(self.draft, "OKut 字幕", 0, SCALE))
        style = self.draft["tracks"][0]["placements"][0]["clip"]["textStyle"]
        old_y = style["placement"]["y"]
        bounds, _ = self.preview._selection()
        self.drag(bounds.center().toPoint(), QPoint(20, -5))
        self.ops.pop()(self.draft)
        self.assertEqual(style["placement"]["x"], 40)
        self.assertEqual(style["placement"]["y"], old_y-10)
        bounds, _ = self.preview._selection()
        self.drag(self.preview._handle(bounds).center().toPoint(), QPoint(20, 8))
        self.ops.pop()(self.draft)
        self.assertGreater(style["placement"]["scale"], 100)

    def test_hidden_clip_and_no_selection(self):
        self.select(add_text(self.draft, "字幕", SCALE, SCALE))
        self.assertIsNone(self.preview._selection())
        self.preview.select(None)
        self.assertIsNone(self.preview._selection())

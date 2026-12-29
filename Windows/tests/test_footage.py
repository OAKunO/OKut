import json
import unittest
from copy import deepcopy
from pathlib import Path
from unittest.mock import patch

from PySide6.QtWidgets import QApplication, QMessageBox, QWidget

from okut import footage
from okut.ai import _context
from okut.draft import SCALE, new_draft


class FootageTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def setUp(self):
        self.parent = QWidget()
        self.addCleanup(self.parent.close)
        self.parent.conversation = [{"role": "assistant", "text": "准备审片"}]
        self.draft = new_draft()
        self.context = _context(self.draft, None, 0, [{"role": "user", "text": "挑选两个镜头"}])
        self.source = Path(__file__).resolve().parents[2] / "Tests" / "Fixtures" / "timing.mp4"
        self.info = dict(mediaKind="video", duration=33*SCALE, hasAudio=True,
                         canvas=dict(width=96, height=54, frameTicks=SCALE//3))
        self.edits = [dict(candidate=0, timelineFrame=30, sourceSeconds=1, durationFrames=15, includeAudio=True),
                      dict(candidate=0, timelineFrame=0, sourceSeconds=0, durationFrames=30, includeAudio=False)]

    def model(self, parent, job, script, label):
        self.assertEqual(script, "footage")
        packet = json.loads((job / "footage.json").read_text("utf-8"))
        self.assertEqual(len(packet["files"]), 1)
        key = packet["files"][0]["id"]
        if packet.get("stage") == "finish":
            self.assertEqual(packet["candidates"][0]["index"], 0)
            return json.dumps(dict(message="已审看", edits=self.edits)).encode()
        if not packet["images"]:
            return json.dumps(dict(notes="", samples=[dict(id=key, seconds=.5)], windows=[])).encode()
        image = Path(packet["images"][0])
        self.assertEqual(image.parent, job)
        self.assertEqual(image.read_bytes()[:2], b"\xff\xd8")
        self.assertEqual(packet["attached"][0]["id"], key)
        return json.dumps(dict(notes="素材", samples=[], windows=[dict(id=key, start=0, end=2,
                                                                      description="镜头")])).encode()

    def run_review(self, action="assembleFootage", confirm=True):
        with (patch.object(footage, "_choose", return_value=[self.source]),
              patch.object(footage, "probe", return_value=self.info),
              patch.object(footage, "_invoke", side_effect=self.model),
              patch.object(QMessageBox, "exec", return_value=QMessageBox.Yes if confirm else QMessageBox.No)):
            return footage.review(self.parent, self.draft, self.source.parent,
                                  dict(action=action, prompt="https://invalid.example"), self.context)

    def test_frame_review_and_confirmed_assembly(self):
        selected = self.run_review()
        items = self.draft["tracks"][0]["placements"]
        self.assertEqual(items[0]["clip"]["id"], selected)
        self.assertEqual(items[1]["position"], SCALE)
        self.assertEqual(items[1]["clip"]["start"], SCALE)
        self.assertEqual(len(self.draft["media"]), 1)
        audio = self.draft["audioTracks"][0]
        self.assertEqual(audio["sourceVideoTrackID"], self.draft["tracks"][0]["id"])
        self.assertEqual(len(audio["placements"]), 1)
        self.assertEqual(audio["placements"][0]["clip"]["audioVideoLink"], items[1]["clip"]["id"])

    def test_inspection_and_cancel_never_edit(self):
        before = deepcopy(self.draft)
        with self.assertRaises(ValueError):
            self.run_review(action="inspectFootage")
        self.run_review(confirm=False)
        self.edits = []
        self.run_review(action="inspectFootage")
        self.assertEqual(self.parent.conversation[-1]["text"], "已审看")
        self.assertEqual(self.draft, before)

    def test_reject_unknown_source_without_reading_it(self):
        response = dict(notes="", windows=[], samples=[dict(id="other", seconds=0)])
        with (patch.object(footage, "_ask", return_value=response), patch.object(footage, "_frame") as frame,
              self.assertRaises(ValueError)):
            footage._inspect(None, None, [dict(id="ok", durationSeconds=3)], {}, {})
        frame.assert_not_called()

    def test_reject_overlaps_and_ranges_outside_observed_window(self):
        for key, bad in [("timelineFrame", 29), ("candidate", -1), ("sourceSeconds", float("nan")),
                         ("durationFrames", 31), ("includeAudio", "true")]:
            edits = deepcopy(self.edits)
            edits[0][key] = bad
            with self.subTest(key=key), self.assertRaises(ValueError):
                footage._cuts(edits, [dict(id="ok", start=0, end=2)], {"ok": (None, self.info)}, 2000)

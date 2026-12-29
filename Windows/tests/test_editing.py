import tempfile
import unittest
from pathlib import Path

from PySide6.QtWidgets import QApplication, QWidget

from okut import draft as model
from okut import editing
from okut.draft import SCALE, _linked, _primary, placements
from okut.render import probe


class EditingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.draft = model.new_draft()
        video = Path(__file__).resolve().parents[2] / "Tests/Fixtures/timing.mp4"
        self.media = model.add_media(self.draft, video, probe(video))
        self.first = model.append_clip(self.draft, self.media["id"], SCALE, length=2 * SCALE)

    def test_paste_preserves_links_and_avoids_overlap(self):
        source = editing.copy_clips(self.draft, {self.first})
        second = editing.paste(self.draft, source, SCALE, self.root)
        self.assertNotEqual(self.first, second)
        self.assertEqual(len(_linked(self.draft, second)), 2)
        self.assertEqual(len(_linked(self.draft, self.first)), 2)
        self.assertEqual(len(self.draft["tracks"]), 2)
        editing.remove(self.draft, {second})
        self.assertEqual(len(list(placements(self.draft))), 2)
        editing.toggle_link(self.draft, self.first)
        self.assertEqual(len(_linked(self.draft, self.first)), 1)
        editing.toggle_link(self.draft, self.first)
        self.assertEqual(len(_linked(self.draft, self.first)), 2)
        editing.close_gaps(self.draft)
        self.assertTrue(all(p["position"] == 0 for _, p in placements(self.draft)))

    def test_move_linked_group_once_and_reject_collisions(self):
        other = model.append_clip(self.draft, self.media["id"], 3 * SCALE, length=SCALE)
        model.append_clip(self.draft, self.media["id"], 5 * SCALE, length=SCALE)
        sound = _linked(self.draft, self.first)[1][1]["clip"]["id"]
        selected = {self.first, sound, other}
        editing.move_group(self.draft, selected, SCALE)
        with self.assertRaises(ValueError):
            editing.move_group(self.draft, selected, SCALE)
        for track in self.draft["tracks"] + self.draft["audioTracks"]:
            self.assertEqual([p["position"] for p in track["placements"]], [2*SCALE, 4*SCALE, 5*SCALE])

    def test_split_all_lanes_if_selection_is_elsewhere(self):
        model.add_text(self.draft, "字幕", SCALE, 2*SCALE)
        other = model.add_text(self.draft, "片尾", 4*SCALE, SCALE)
        editing.split(self.draft, other, 2*SCALE)
        self.assertEqual(len(list(placements(self.draft))), 7)
        self.assertEqual(len(_primary(self.draft)["placements"]), 2)

    def test_compound_round_trip(self):
        editor = QWidget()
        editor.root = self.root
        self.addCleanup(editor.close)
        caption = model.add_text(self.draft, "标题", SCALE, SCALE)
        ident = editing._compound(self.draft, editor, {self.first, caption})
        self.assertTrue(_linked(self.draft, ident)[0][1]["clip"]["embeddedAudio"])
        path = self.root / "OKut.json"
        model.save_draft(self.draft, path)
        saved = model.load_draft(path)
        editing.unpack(saved, ident, self.root)
        self.assertEqual(len(list(placements(saved))), 3)
        self.assertEqual(_primary(saved)["placements"][0]["position"], SCALE)
        self.assertEqual(saved["tracks"][0]["placements"][0]["clip"]["textStyle"]["content"], "标题")

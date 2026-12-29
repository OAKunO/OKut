import unittest
from copy import deepcopy
from pathlib import Path

from okut.draft import SCALE, add_media, append_clip, new_draft, placements
from okut.effects import picture_defaults
from okut.keyframes import apply_curves


def ramp(a=0, b=1):
    return {"base": a, "keys": [{"time": 0, "value": a}, {"time": SCALE, "value": b}]}


class ChatCurvesTests(unittest.TestCase):
    def setUp(self):
        self.draft = new_draft()
        media = add_media(self.draft, Path.cwd() / "movie.mp4", {
            "mediaKind": "video", "hasAudio": True, "duration": SCALE,
            "canvas": {"width": 640, "height": 360, "frameTicks": 2000},
        })
        self.media = media["id"]
        append_clip(self.draft, self.media)
        self.video, self.audio = [p["clip"] for _,p in placements(self.draft)]
        self.picture = self.video["videoAdjustments"] = picture_defaults()
        self.picture.update(width=ramp(100, 120), height=ramp(100, 120))
        self.audio["audio"] = {"volume": ramp()}
        self.edit = {"clipIDs": [self.video["id"].lower()], "channels": ["scaleWidth"], "preset": "cubicInOut"}

    def test_channel_selection_is_independent_and_idempotent(self):
        keys = self.picture["width"]["keys"]
        keys.insert(0, {"time": -100, "value": 100})
        keys.append({"time": SCALE+1, "value": 130})
        self.assertEqual(apply_curves(self.draft, self.edit), 1)
        self.assertEqual(keys[1]["outgoing"], {"x1": .65, "y1": 0, "x2": .35, "y2": 1})
        self.assertTrue(all("outgoing" not in keys[i] for i in (0,2,3)))
        self.assertNotIn("outgoing", self.picture["height"]["keys"][0])
        self.assertEqual(apply_curves(self.draft, self.edit), 0)
        self.assertEqual(apply_curves(self.draft, {**self.edit, "preset": "linear"}), 1)
        self.assertNotIn("outgoing", keys[1])

    def test_all_and_stale_targets(self):
        self.picture["color"] = {"parameters": {"lutIntensity": ramp(), "brightness": ramp()}}
        self.picture["perspective"] = {"tiltHorizontal": ramp(), "offsets": {"pinTopLeft": ramp()}}
        self.edit.update(channels=["all", "scale"], clipIDs=[self.video["id"], self.audio["id"]])
        before = deepcopy(self.draft)
        with self.assertRaises(ValueError):
            apply_curves(self.draft, {**self.edit, "clipIDs": self.edit["clipIDs"] + ["missing"]})
        self.assertEqual(before, self.draft)
        self.assertEqual(apply_curves(self.draft, self.edit), 7)
        self.assertIn("outgoing", self.audio["audio"]["volume"]["keys"][0])

    def test_speed_uses_source_duration_and_resolves_overlap(self):
        self.video["speed"] = {"rate": ramp(.25, 1), "sourceDuration": SCALE}
        self.video["duration"] = SCALE//2
        append_clip(self.draft, self.media, include_audio=False)
        self.edit.update(channels=["speed"], preset="easeIn")
        self.assertEqual(apply_curves(self.draft, self.edit), 1)
        self.assertGreater(self.video["duration"], SCALE)
        following = self.draft["tracks"][0]["placements"][1]
        self.assertGreaterEqual(following["position"], self.video["duration"])
        self.assertEqual(following["position"] % 2000, 0)

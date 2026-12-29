import subprocess
import tempfile
import unittest
from copy import deepcopy
from pathlib import Path

from PySide6.QtGui import QImage
from PySide6.QtWidgets import QApplication, QDoubleSpinBox

from okut.draft import (
    SCALE, add_media, append_clip, load_draft, new_draft, placements, save_draft, split_clip,
)
from okut.effect_dialog import EffectsDialog
from okut.effects import (
    audio_level, channel, picture_defaults, sample, set_speed, source_offset, timeline_offset,
)
from okut.render import probe, render_command


class EffectTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.draft = new_draft()
        path = self.root / "素材.mp4"
        subprocess.check_call(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=red:s=160x90:r=10:d=1",
                               "-f", "lavfi", "-i", "sine=duration=1", "-c:v", "libx264", "-c:a", "aac", path],
                              timeout=30)
        media = add_media(self.draft, path, probe(path))
        self.id = append_clip(self.draft, media["id"])
        self.video, self.audio = [p["clip"] for _, p in placements(self.draft)]
        self.picture = self.video["videoAdjustments"] = picture_defaults()
        self.picture["position"]["keys"] = [
            {"time": 0, "value": {"x": -30, "y": 0}},
            {"time": SCALE//2, "value": {"x": 30, "y": 0}},
        ]
        self.audio["audio"] = {"volume": channel(1), "fadeIn": {"start": 0, "end": SCALE//2}}

    def test_dialog_undo_boundary_and_metadata(self):
        self.picture["unknown"] = {"future": 1}
        before = deepcopy(self.draft)
        dialog = EffectsDialog(None, self.draft, self.id)
        dialog.apply()
        self.assertEqual(self.draft, before)
        speed = next(f for f in dialog.findChildren(QDoubleSpinBox) if f.suffix() == " ×")
        speed.setValue(2)
        self.assertEqual(self.draft, before)
        dialog.apply()
        self.assertEqual(self.video["duration"], SCALE//2)
        self.assertEqual(self.video["speed"], self.audio["speed"])
        path = self.root / "OKut.json"
        save_draft(self.draft, path)
        self.assertEqual(load_draft(path), self.draft)

    def test_speed_split_and_curves(self):
        set_speed(self.draft, self.id, 2)
        split_clip(self.draft, self.id, SCALE//5)
        left, right, _, audio = [p["clip"] for _,p in placements(self.draft)]
        self.assertEqual(right["start"], 2*SCALE//5)
        self.assertEqual(right["speed"]["sourceDuration"], 3*SCALE//5)
        self.assertEqual(sample(right["videoAdjustments"]["position"], 0)["x"], -6)
        self.assertAlmostEqual(audio_level(audio, 0), .4)
        rate = left["speed"]["rate"]
        rate["keys"] = [{"time": 0, "value": 1, "outgoing": {"x1": .42, "y1": 0, "x2": 1, "y2": 1}},
                        {"time": left["speed"]["sourceDuration"], "value": 3}]
        half = left["duration"]//2
        self.assertLess(source_offset(left, half), half*2)
        self.assertAlmostEqual(timeline_offset(left, source_offset(left, half)), half, delta=1)

    def test_mask_opacity_keyframes_and_alpha(self):
        set_speed(self.draft, self.id, 2)
        self.picture.update(width=channel(60), height=channel(60), rotation=channel(15),
                            color={"enabled": True, "parameters": {"brightness": channel(10)}},
                            mask={"shape": "circle", "width": 80, "height": 80, "rotation": 0,
                                  "inverted": False, "feather": 3, "text": "文字"},
                            chromaKey={"enabled": True, "color": {"red": 0,"green": 1,"blue": 0},
                                       "tolerance": .12, "feather": .1},
                            opacity={"base": 100, "keys": [{"time": 0, "value": 100},
                                                           {"time": SCALE//2, "value": 50}]})

        def render(name, **kwargs):
            path = self.root / name
            command = render_command(self.draft, self.root, path, self.root, **kwargs)
            subprocess.check_output(command, cwd=self.root, timeout=30)
            return path

        movie = render("成片.mp4")
        pixels = subprocess.check_output(["ffmpeg", "-v", "error", "-i", movie,
                                          "-f", "rawvideo", "-pix_fmt", "rgb24", "-"], timeout=30)
        self.assertEqual(len(pixels), 5*160*90*3)
        for frame, x in [(0, 50), (4, 98)]:
            still = QImage(str(render(f"{frame}.png", still=frame*SCALE//10)))
            red = pixels[3*(frame*160*90 + 45*160 + x)]
            self.assertGreater(red, 100)
            self.assertAlmostEqual(red, still.pixelColor(x, 45).red(), delta=12)
            self.assertLess(still.pixelColor(160-x, 45).red(), 20)
        layer = render("图层.mov", alpha=True)
        alpha = subprocess.check_output(["ffmpeg", "-v", "error", "-i", layer,
                                         "-vf", "alphaextract,format=gray", "-f", "rawvideo", "-"], timeout=30)
        self.assertLess(min(alpha), 4)
        self.assertGreater(max(alpha), 250)

    def test_animated_corners_blur_and_grade(self):
        def ramp(first, last):
            return {"base": first, "keys": [{"time": 0, "value": first},
                                            {"time": SCALE//2, "value": last}]}

        corners = self.picture["corners"]["base"]
        self.picture.update(position=channel({"x": 0, "y": 0}), blur=ramp(0, 5),
                            corners=ramp(corners, dict.fromkeys(corners, 40)))
        self.picture["color"] = {"enabled": True, "parameters": {
            "saturation": ramp(0, -100), "temperature": ramp(0, 2), "grain": ramp(0, 4),
            "sharpen": ramp(0, 8), "vignette": ramp(0, 10),
        }}
        output = self.root / "动画.mp4"
        command = render_command(self.draft, self.root, output, self.root)
        subprocess.check_output(command, cwd=self.root, timeout=30)
        pixels = subprocess.check_output(["ffmpeg", "-v", "error", "-i", output,
                                          "-f", "rawvideo", "-pix_fmt", "rgb24", "-"], timeout=30)
        self.assertGreater(pixels[0], 210)
        last = pixels[-160*90*3:]
        self.assertLess(max(last[:3]), 20)
        center = 3*(160*45 + 80)
        rgb = last[center:center+3]
        self.assertGreater(min(rgb), 30)
        self.assertLess(max(rgb)-min(rgb), 25)

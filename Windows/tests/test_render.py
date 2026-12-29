import subprocess
import tempfile
import unittest
from array import array
from pathlib import Path

from PySide6.QtGui import QColor, QImage
from PySide6.QtWidgets import QApplication

from okut.draft import SCALE, add_media, add_text, append_clip, edit_clip, new_draft
from okut.render import probe, render_command


def ffmpeg(*args):
    return subprocess.check_output(["ffmpeg", "-nostdin", "-v", "error", *args], timeout=30)


class RenderTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.draft = new_draft()

    def render(self, name, **options):
        output = self.root / name
        command = render_command(self.draft, self.root, output, self.root, **options)
        progress = subprocess.check_output(command, cwd=self.root, timeout=30)
        self.assertIn(b"progress=end", progress)
        return output

    def test_edited_av_and_overlays(self):
        video = self.root / "素材 ' [0]%.mp4"
        ffmpeg("-f", "lavfi", "-i", "color=red:s=160x90:r=10:d=0.5",
               "-f", "lavfi", "-i", "color=blue:s=160x90:r=10:d=0.5",
               "-f", "lavfi", "-i", "sine=frequency=440:duration=1",
               "-filter_complex", "[0:v][1:v]concat=n=2:v=1:a=0[v]",
               "-map", "[v]", "-map", "2:a", "-c:v", "libx264", "-c:a", "aac", video)
        step = SCALE // 10
        source = add_media(self.draft, video, probe(video))
        self.assertEqual(source["canvas"]["frameTicks"], step)
        first = append_clip(self.draft, source["id"])
        edit_clip(self.draft, first, step, 0, 2 * step)
        second = append_clip(self.draft, source["id"])
        edit_clip(self.draft, second, 4 * step, 5 * step, 3 * step)
        audio = self.draft["audioTracks"][0]["placements"]
        audio[0]["clip"]["audio"] = {"volume": {"base": 0, "keys": []}}

        image = QImage(160, 90, QImage.Format.Format_RGB32)
        image.fill(QColor("lime"))
        path = self.root / "上层 %03d.png"
        self.assertTrue(image.save(str(path)))
        overlay = add_media(self.draft, path, probe(path))
        clip = append_clip(self.draft, overlay["id"], 5 * step)
        edit_clip(self.draft, clip, 5 * step, 0, step)
        add_text(self.draft, "字幕 100% [x];'\\", 3 * step, step)

        output = self.render("成片.mp4")
        self.assertEqual(probe(output)["duration"], 7 * step)
        pixels = ffmpeg("-i", output, "-f", "rawvideo", "-pix_fmt", "rgb24", "-")
        size = 160 * 90 * 3
        self.assertEqual(len(pixels), 7 * size)
        self.assertLess(max(pixels[:size]), 16)  # Gap before the first clip.
        self.assertGreater(max(pixels[3 * size:4 * size]), 80)  # Title over black.
        for frame, channel in [(1, 0), (2, 0), (4, 2), (5, 1), (6, 2)]:
            self.assertGreater(pixels[frame * size + channel], 220)
        samples = array("h", ffmpeg("-i", output, "-ac", "1", "-ar", "48000", "-f", "s16le", "-"))
        self.assertLess(max(samples[:17000]), 32)
        self.assertGreater(max(samples[22000:30000]), 500)

        still = self.render("光标.png", preview=True, still=4 * step)
        self.assertGreater(QImage(str(still)).pixelColor(80, 45).blue(), 220)

    def test_audio_only_preview(self):
        path = self.root / "声音.wav"
        ffmpeg("-f", "lavfi", "-i", "sine=duration=0.2", path)
        media = add_media(self.draft, path, probe(path))
        self.assertEqual(media["mediaKind"], "audio")
        append_clip(self.draft, media["id"])
        preview = probe(self.render("预览.mp4", preview=True))
        self.assertTrue(preview["hasAudio"])
        self.assertEqual(preview["canvas"]["width"], 720)

    def test_bad_inputs(self):
        with self.assertRaises(ValueError):
            self.render("empty.mp4")
        path = self.root / "invalid.mp4"
        path.write_bytes(b"invalid")
        with self.assertRaises(ValueError):
            probe(path)

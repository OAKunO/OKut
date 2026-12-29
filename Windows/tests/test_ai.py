"""Exercise the bundled worker boundary without network access or a model account."""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from PySide6.QtWidgets import QApplication, QInputDialog, QWidget

from okut import ai
from okut.draft import SCALE, add_text, canvas, load_draft, new_draft, save_draft


class AITests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.parent = QWidget()
        self.parent.model_options = {}
        self.draft = new_draft()

    def test_worker_environment(self):
        env = dict(OKUT_AI_DOCUMENT="unrelated", OKUT_VIDEO_FULL_ACCESS="1", OKUT_PROVIDER_KEY="unused")
        with patch.dict(os.environ, env), patch.object(ai, "run") as runner:
            ai._invoke(self.parent, self.root, "make_ai_video", "test")
        child = runner.call_args.kwargs["env"]
        for key in env:
            self.assertFalse(child.contains(key))
        self.assertIn("-I", runner.call_args.args[1])

    def test_local_sound(self):
        with patch.object(QInputDialog, "getItem", return_value=("点击", True)):
            clip = ai.sound(self.parent, self.draft, self.root, SCALE)
        placed = self.draft["audioTracks"][0]["placements"][0]
        self.assertEqual(placed["position"], SCALE)
        self.assertEqual(placed["clip"]["id"], clip)

    def test_generated_picture_and_sound(self):
        job = self.root / "job"
        job.mkdir()
        self.draft["canvas"] = dict(width=96, height=54, frameTicks=2000)
        brief = dict(**canvas(self.draft), startFrame=15, endFrameInclusive=44, ticksPerSecond=SCALE,
                     mode="greenScreen", prompt="测试")
        subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=green:s=96x54:r=30:d=1",
                        "-an", "-c:v", "libx264", str(job / "result.mp4")], check=True, timeout=30)
        audio = job / "sound-assets"
        audio.mkdir()
        ai._invoke(self.parent, audio, "procedural_sfx", "test", "pop", "-o", "pop.wav")
        (audio / "index.json").write_text(json.dumps([dict(frame=5, file="pop.wav")]))
        selected = ai._place_result(self.draft, self.root, job, brief)
        path = self.root / "OKut.json"
        save_draft(self.draft, path)
        result = load_draft(path)
        clip = result["tracks"][0]["placements"][0]["clip"]
        self.assertEqual(selected, clip["id"])
        self.assertTrue(clip["videoAdjustments"]["chromaKey"]["enabled"])
        self.assertEqual(result["audioTracks"][0]["placements"][0]["position"], 40000)
        add_text(result, "口播", 0, SCALE)
        packet = ai._context(result, selected, 0, [])
        self.assertNotIn(str(self.root), json.dumps(packet))
        self.assertEqual(packet["segments"][0]["start"], 15)

"""Exercise the bundled worker boundary without network access or a model account."""

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from PySide6.QtWidgets import QApplication, QInputDialog, QWidget

from okut import ai, editing, segments
from okut.draft import SCALE, add_media, add_text, append_clip, canvas, load_draft, new_draft, save_draft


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
        with patch.object(QInputDialog, "getItem", return_value=("点击", True)), \
             patch.dict(os.environ, OKUT_PYTHON="unavailable"):
            clip = ai.sound(self.parent, self.draft, self.root, SCALE)
        placed = self.draft["audioTracks"][0]["placements"][0]
        self.assertEqual(placed["position"], SCALE)
        self.assertEqual(placed["clip"]["id"], clip)

    def test_overlay_uses_inclusive_linked_bounds_and_keeps_captions_above_video(self):
        info = dict(duration=SCALE, canvas=canvas(self.draft), mediaKind="video", hasAudio=False)
        media = add_media(self.draft, self.root / "原片.mp4", info)
        source = append_clip(self.draft, media["id"], SCALE)
        add_text(self.draft, "上层", SCALE, SCALE)
        append_clip(self.draft, media["id"], SCALE)
        self.assertTrue(self.draft["tracks"][0]["isTextTrack"])
        request = ai._context(self.draft, source, 0, [{"role": "user", "text": "绿幕素材"}])
        link, = request["linkedClips"]
        self.assertEqual((link["startFrame"], link["endFrame"]), (30, 59))
        with self.assertRaisesRegex(ValueError, "找不到"):
            ai.generate(self.parent, self.draft, self.root, source, 0, {"segmentID": source})

    def test_generated_picture_and_sound(self):
        job = self.root / "job"
        job.mkdir()
        self.draft["canvas"] = dict(width=96, height=54, frameTicks=2000)
        brief = dict(**canvas(self.draft), startFrame=15, endFrameInclusive=44, ticksPerSecond=SCALE,
                     mode="greenScreen", prompt="测试")
        subprocess.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "color=green:s=96x54:r=30:d=1",
                        "-an", "-c:v", "libx264", str(job / "result.mp4")], check=True, timeout=30)
        audio = job / "sound-assets"
        (audio / "0").mkdir(parents=True)
        ai._invoke(self.parent, audio, "procedural_sfx", "test", "pop", "-o", "0/pop.wav")
        (audio / "index.json").write_text(json.dumps([dict(frame=5, file="0/pop.wav")]))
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
        previous = segments.get(result, selected)
        self.assertEqual(ai._place_result(result, self.root, job, brief, previous), selected)
        self.assertEqual(segments.get(result, selected)["number"], previous["number"])
        cue, = result["audioTracks"][0]["placements"]
        self.assertEqual(cue["clip"]["soundOwnerID"], selected)
        contents = editing.copy_clips(result, {selected})
        duplicate = editing.paste(result, contents, 2*SCALE, self.root)
        editing.move_group(result, {duplicate}, SCALE)
        copied_cue = result["audioTracks"][0]["placements"][-1]
        self.assertEqual(copied_cue["clip"]["soundOwnerID"], duplicate)
        self.assertEqual(copied_cue["position"], 3*SCALE + 5*2000)
        segments.remove(result, duplicate)
        save_draft(result, path)
        segments.remove(result, selected)
        self.assertFalse(result["audioTracks"])

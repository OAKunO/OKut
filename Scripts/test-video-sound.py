"""Render short CFR clips through the shared sound finish and inspect the delivered MP4."""
from array import array
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Sources/OKutCore/Resources"))
from make_ai_video import validate
from procedural_sfx import synthesize
from video_sound import finish_sound


class VideoSoundTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.job = Path(temp.name)
        self.movie = self.job / "result.mp4"
        self.ffmpeg = shutil.which("ffmpeg")
        self.probe = shutil.which("ffprobe")
        self.brief = dict(startFrame=88, endFrameInclusive=147, frameTicks=1001,
                          ticksPerSecond=60000, width=64, height=48, mode="picture")

    def render(self, original=False):
        args = ["-f", "lavfi", "-i", "color=black:s=64x48:r=60000/1001"]
        if original:
            args += ["-f", "lavfi", "-i", "sine=frequency=320:duration=1.001", "-ac", "2"]
        subprocess.run([self.ffmpeg, "-v", "error", *args, "-t", "1.001", "-c:v", "libx264",
                        "-video_track_timescale", "60000", "-movie_timescale", "60000", str(self.movie)], check=True)

    def finish(self, plan=None):
        if plan is not None:
            (self.job / "sound-cues.json").write_text(json.dumps(plan))
        finish_sound(self.job, self.brief, self.ffmpeg, self.probe)
        validate(self.movie, self.brief, self.probe)
        raw = subprocess.check_output([self.probe, "-v", "error", "-show_streams", "-of", "json", str(self.movie)])
        return [s for s in json.loads(raw)["streams"] if s["codec_type"] == "audio"]

    def files(self):
        root = self.job / "sound-assets"
        return [(e["frame"], root / e["file"]) for e in json.loads((root / "index.json").read_bytes())]

    def audio(self, path=None):
        data = array("h")
        data.frombytes(subprocess.check_output([self.ffmpeg, "-v", "error", "-i", str(path or self.movie),
                                                "-map", "0:a:0", "-ac", "1", "-ar", "48000", "-f", "s16le", "-"]))
        return data

    def test_library_first_and_fallback_in_one_shot(self):
        self.render()
        effect = self.job / "mouse click.wav"
        subprocess.run([self.ffmpeg, "-v", "error", "-f", "lavfi", "-i", "sine=frequency=3100:duration=0.06",
                        "-af", "adelay=180", str(effect)], check=True)
        (self.job / "sound-library.json").write_text(json.dumps([str(effect)]))
        with patch("video_sound.synthesize", wraps=synthesize) as render:
            tracks = self.finish({"cues": [{"frame": 12, "kind": "click"}, {"frame": 38, "kind": "pop"}]})
        render.assert_called_once_with("pop", 126)
        self.assertEqual(tracks, [])
        note = (self.job / "handoff.md").read_text()
        self.assertIn("音效库 · mouse click.wav", note)
        self.assertIn("本地生成 · pop（procedural-sfx）", note)
        self.assertEqual([n for n, _ in self.files()], [12, 38])
        for _, file in self.files():
            pcm = self.audio(file)
            self.assertGreater(max(map(abs, pcm[:1200])), 8000)
            self.assertLess(max(map(abs, pcm)), 15000)

    def test_codex_task_original_audio_is_separate_from_effect(self):
        self.brief["mode"] = "codexTask"
        self.render(original=True)
        before = self.audio()
        self.assertEqual(self.finish({"cues": [{"frame": 30, "kind": "whoosh"}]}), [])
        files = dict(self.files())
        self.assertEqual(set(files), {0, 30})
        original = self.audio(files[0])
        self.assertLess(sum(abs(a-b) for a,b in zip(before, original)) / len(before), 5)

    def test_library_only_missing_match_leaves_gap(self):
        self.render(original=True)
        self.assertEqual(self.finish({"libraryOnly": True, "cues": [{"frame": 0, "kind":"pop", "file":"absent.wav"}]}), [])
        self.assertEqual(self.files(), [])

    def test_missing_sheet_and_unreadable_library_still_deliver_sound(self):
        self.render()
        (self.job / "sound-library.json").write_text(json.dumps([str(self.job / "pop.wav")]))
        self.assertEqual(self.finish(), [])
        self.assertIn("本地生成 · pop", (self.job / "handoff.md").read_text())
        self.assertGreater(max(map(abs, self.audio(self.files()[0][1]))), 1000)

    def test_explicit_opt_out(self):
        self.render()
        self.assertEqual(self.finish({"soundEffects": False}), [])


if __name__ == "__main__":
    unittest.main()

import json
import sys
import tempfile
import unittest
import wave
from copy import deepcopy
from pathlib import Path
from unittest.mock import patch

from PySide6.QtWidgets import QApplication, QDialog, QMessageBox, QPushButton

from okut import speech
from okut.draft import (
    SCALE, add_media, add_text, append_clip, duration, load_draft, new_draft, save_draft,
)

SRT = """1
00:00:00,100 --> 00:00:00,600
第一句

2
00:00:00,900 --> 00:00:01,200
第二句
另一行

3
00:00:02,000 --> 00:00:02,500
第三句
"""


class SpeechTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name)
        self.draft = new_draft()
        self.media = add_media(self.draft, self.root / "源.mp4", {
            "mediaKind": "video", "hasAudio": True, "duration": 3 * SCALE,
            "canvas": {"width": 640, "height": 360, "frameTicks": 2000},
        })
        self.clip = append_clip(self.draft, self.media["id"], SCALE)
        self.path = self.root / "字幕.srt"
        self.path.write_text(SRT, encoding="utf-8-sig")

    def test_srt_roundtrip(self):
        with patch.object(speech.QFileDialog, "getOpenFileName", return_value=(str(self.path), "")):
            speech.import_srt(None, self.draft, self.root)
        self.assertEqual(self.draft["tracks"][0]["placements"][0]["position"], 6000)
        with patch.object(speech.QFileDialog, "getSaveFileName", return_value=(str(self.path), "")):
            speech.export_srt(None, self.draft, self.root)
        self.assertEqual(self.path.read_text("utf-8-sig"), SRT)
        with self.assertRaises(ValueError):
            speech._parse_srt("00:00:02,000 --> 00:00:01,000\n倒序")

    def test_selected_cut_keeps_other_clips_and_links(self):
        append_clip(self.draft, self.media["id"])
        original = deepcopy(self.draft["tracks"][0]["placements"][1])
        cues = speech._parse_srt(SRT)
        cues[1].keep = False
        with (patch.object(speech, "_options", return_value=(True, True, None, None, "")),
              patch.object(speech, "_read_srt", return_value=cues),
              patch.object(speech, "_review", return_value=(True, True, "第一句。第三句！"))):
            speech.speech_cut(None, self.draft, self.root, self.clip)
        path = self.root / "OKut.json"
        save_draft(self.draft, path)
        draft = load_draft(path)
        self.assertEqual(draft["captionManuscript"], "第一句。第三句！")
        titles, video = [t["placements"] for t in draft["tracks"]]
        audio = draft["audioTracks"][0]["placements"]
        self.assertEqual(video[-1], original)
        self.assertEqual(len(video), 3)
        self.assertEqual(len(titles), 2)
        self.assertEqual(video[0]["position"], SCALE)
        self.assertEqual(video[1]["position"], SCALE + video[0]["clip"]["duration"])
        for v, a in zip(video, audio):
            self.assertEqual(v["position"], a["position"])
            for key in ("start", "duration", "audioVideoLink"):
                self.assertEqual(v["clip"][key], a["clip"][key])
        timing = titles[1]["clip"]["textStyle"]["captionTiming"]
        self.assertEqual(timing["text"], "第三句")
        self.assertEqual(timing["units"][0]["sourceStart"], 2 * SCALE)

    def test_full_timeline_uses_one_splice_map(self):
        add_text(self.draft, "标题", 3 * SCALE // 2, SCALE)
        speech._compact(self.draft, set(), 0, [(SCALE, 2 * SCALE), (2 * SCALE, 3 * SCALE)])
        titles = self.draft["tracks"][0]["placements"]
        self.assertEqual([p["position"] for p in titles], [SCALE // 2, SCALE])
        self.assertTrue(all(p["clip"]["start"] == 0 for p in titles))
        self.assertEqual(duration(self.draft), 2 * SCALE)

    def test_empty_and_incomplete_transcript(self):
        with self.assertRaises(ValueError):
            speech._decode({"words": [{"text": "一", "characters": []}]}, SCALE)
        with self.assertRaises(ValueError):
            speech._spans([speech.Cue(10, 20, "一", False)], SCALE, 2000, True)

    def test_reference_prefers_complete_last_take_and_preserves_original_text(self):
        texts = ["测", "试，", "测", "试", "ＯＫｕｔ。", "废话"]
        self.assertEqual(speech._match_reference(texts, "测试 OKut！"), ({2, 3, 4}, 6, 6))
        self.assertEqual(texts[4], "ＯＫｕｔ。")
        self.assertEqual(speech._match_reference(["错误", "一句台词", "另一句"], "一句台词"), ({1}, 4, 4))
        with self.assertRaises(ValueError):
            speech._match_reference(texts, "不相干")

    def test_correct_checked_transcript_preserves_source_clock(self):
        cues = [speech.Cue(0, 6000, "你"), speech.Cue(6000, 12000, "好。"), speech.Cue(21000, 33000, "ＯＫｕｔ")]

        def apply(dialog):
            next(b for b in dialog.findChildren(QPushButton) if b.text() == "按稿校正字幕").click()
            return QDialog.Accepted

        with patch.object(QDialog, "exec", apply):
            speech._review(None, cues, False, False, "“你好！”OKut。")
        self.assertEqual([c.text for c in cues], ["“你", "好！”", "OKut。"])
        source = self.draft["audioTracks"][0]["placements"][0]["clip"].copy()
        source["start"] = SCALE
        speech._captions(self.draft, cues, [(0, SCALE)], SCALE, source)
        titles = self.draft["tracks"][0]["placements"]
        self.assertEqual([p["clip"]["textStyle"]["content"] for p in titles], ["“你好！”", "OKut。"])
        timing = titles[1]["clip"]["textStyle"]["captionTiming"]
        unit = timing["units"][0]
        self.assertEqual(unit["spoken"], "ＯＫｕｔ")
        self.assertEqual((unit["sourceStart"], unit["sourceEnd"]), (81000, 93000))
        self.assertEqual(titles[1]["position"] + unit["start"], 81000)
        self.assertEqual(timing["audioClipID"], source["id"])

    def test_correct_only_complete_matches(self):
        self.assertEqual(speech._correct_reference(["你好。", "你好", "原声"], "你好！原稿"),
                         ["你好。", "你好！", "原声"])
        self.assertEqual(speech._correct_reference(["你好"], "你说好。"), ["你好"])
        with self.assertRaises(ValueError):
            speech._correct_reference(["你好"], "。")

    def test_apply_style_only_to_timed_captions(self):
        with patch.object(speech, "_read_srt", return_value=speech._parse_srt(SRT)):
            first = speech.import_srt(None, self.draft, self.root)
        captions = [p["clip"]["textStyle"] for p in self.draft["tracks"][0]["placements"]]
        captions[0]["fontSize"] = 52
        captions[1].update(boldEnabled=True, extra=42)
        timing = deepcopy(captions[1]["captionTiming"])
        add_text(self.draft, "标题", 0, SCALE)
        title = self.draft["tracks"][0]["placements"][0]["clip"]["textStyle"]
        original = deepcopy(title)
        with patch.object(QMessageBox, "question", return_value=QMessageBox.Yes):
            speech.apply_caption_style(None, self.draft, self.root, first)
        self.assertEqual([s["fontSize"] for s in captions], [52, 52, 52])
        self.assertNotIn("boldEnabled", captions[1])
        self.assertEqual(captions[1]["extra"], 42)
        self.assertEqual(captions[1]["captionTiming"], timing)
        self.assertEqual(captions[1]["content"], "第二句\n另一行")
        self.assertIsNot(captions[0]["placement"], captions[1]["placement"])
        self.assertEqual(title, original)

    def test_pcm_and_external_worker_contract(self):
        # Exercise FFmpeg and QProcess without downloading a model or requiring torch.
        path = self.root / "声音.wav"
        with wave.open(str(path), "wb") as wav:
            wav.setparams((1, 2, 16000, 0, "NONE", ""))
            wav.writeframes(bytes(32000))
        draft = new_draft()
        media = add_media(draft, path, {"mediaKind": "audio", "hasAudio": True,
                                       "duration": SCALE, "canvas": self.media["canvas"]})
        append_clip(draft, media["id"])
        for name in ("model.bin", "tokenizer.json", "config.json"):
            (self.root / name).touch()
        output = {"words": [{"text": "甲。", "characters": [{"text": "甲", "start": .1, "end": .5}]}]}
        (self.root / "recognize_speech.py").write_text(
            "from pathlib import Path\nimport sys\n"
            "assert len(Path(sys.argv[1]).read_bytes()) == 32000\n"
            "assert sys.argv[4:] == ['--speech-grid', '--vocabulary=参考']\n"
            f"Path(sys.argv[3]).write_text({json.dumps(output)!r}, encoding='utf-8')\n", encoding="utf-8")
        with (patch.object(sys, "frozen", True, create=True), patch.object(sys, "_MEIPASS", self.root, create=True)):
            cues = speech._recognize(None, draft, self.root, Path(sys.executable), self.root, "参考", True)
        self.assertEqual(cues, [speech.Cue(6000, 30000, "甲。")])

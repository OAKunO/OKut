import json
import tempfile
import unittest
from copy import deepcopy
from pathlib import Path
from xml.etree import ElementTree as ET

from PySide6.QtGui import QImage
from PySide6.QtWidgets import QApplication

from okut.draft import SCALE, add_media, add_text, append_clip, edit_clip, media_path, new_draft
from okut.effects import channel, picture_defaults, set_speed
from okut.interchange import _write


class InterchangeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name).resolve()
        self.path = self.root / "源 & 声音.mp4"
        self.path.write_bytes(b"complete original")
        self.draft = new_draft()
        self.draft["name"] = "字幕 & 图层"
        self.size = dict(width=160, height=90, frameTicks=2000)
        source = add_media(self.draft, self.path, dict(mediaKind="video", hasAudio=True,
                                                      duration=4*SCALE, canvas=self.size))
        clip = append_clip(self.draft, source["id"], SCALE)
        edit_clip(self.draft, clip, SCALE, SCALE, 3*SCALE)
        set_speed(self.draft, clip, 2)
        picture = picture_defaults()
        picture["width"]["keys"] = [dict(time=0, value=100), dict(time=SCALE, value=115)]
        self.draft["tracks"][0]["placements"][0]["clip"]["videoAdjustments"] = picture
        self.draft["audioTracks"][0]["placements"][0]["clip"]["audio"] = {"volume": channel(.5)}
        add_text(self.draft, "中文 <&> 🌐", SCALE, SCALE)
        self.draft["tracks"][0]["placements"][0]["clip"]["textStyle"]["captionTiming"] = {"estimated": True}

    def export(self, path, fmt, bake=False):
        original = deepcopy(self.draft)
        self.assertTrue(_write(None, self.draft, self.root, path, fmt, bake))
        self.assertEqual(original, self.draft)

    def test_fcpxml_retime_anchors_and_copies(self):
        target = self.root / "成品.fcpxml"
        self.export(target, "fcpxml")
        doc = ET.parse(target)
        self.assertEqual(doc.find(".//spine/gap").get("duration"), "1/1s")
        clip = doc.find(".//spine/clip")
        self.assertEqual(clip.get("duration"), "3/2s")
        self.assertEqual(clip.find("title").get("offset"), "1/1s")
        self.assertEqual(clip.find("title/text/text-style").text, "中文 <&> 🌐")
        self.assertEqual(clip.find("clip/audio").get("ref"), clip.find("video").get("ref"))
        self.assertTrue(clip.find("clip/adjust-volume").get("amount").startswith("-6.02"))
        self.assertEqual([p.get("value") for p in clip.findall("timeMap/timept")], ["0/1s", "1/1s", "4/1s"])
        self.assertEqual(clip.find("adjust-transform/param").get("name"), "scale")
        copied = media_path({"url": doc.find(".//media-rep").get("src")}, self.root)
        self.assertNotEqual(copied, self.path)
        self.assertEqual(copied.read_bytes(), self.path.read_bytes())

    def test_jianying_separate_streams_and_editable_titles(self):
        target = self.root / "剪映"
        self.export(target, "jianying")
        self.assertEqual((target / "draft_info.json").read_bytes(), (target / "draft_content.json").read_bytes())
        doc = json.loads((target / "draft_content.json").read_text("utf-8"))
        picture, titles, audio = [t["segments"][0] for t in doc["tracks"]]
        self.assertEqual(picture["target_timerange"], dict(start=1000000, duration=1500000))
        self.assertEqual(picture["source_timerange"], dict(start=1000000, duration=3000000))
        self.assertEqual(picture["common_keyframes"][0]["property_type"], "KFTypeScaleX")
        self.assertEqual(picture["volume"], 0)
        self.assertEqual(audio["volume"], .5)
        self.assertIsNone(titles["source_timerange"])
        materials = doc["materials"]
        self.assertEqual(materials["texts"][0]["type"], "subtitle")
        self.assertEqual(materials["videos"][0]["path"], materials["audios"][0]["path"])
        self.assertEqual((target / materials["videos"][0]["path"]).read_bytes(), self.path.read_bytes())
        with self.assertRaises(ValueError):
            self.export(target, "jianying")

    def test_baked_layer_retains_original(self):
        self.draft = new_draft()
        path = self.root / "图层.png"
        image = QImage(160, 90, QImage.Format_RGB32)
        image.fill(0xff0000)
        self.assertTrue(image.save(str(path)))
        source = add_media(self.draft, path, dict(mediaKind="image", hasAudio=False,
                                                 duration=SCALE//10, canvas=self.size))
        append_clip(self.draft, source["id"])
        picture = picture_defaults()
        picture["mask"] = dict(shape="circle", width=60)
        self.draft["tracks"][0]["placements"][0]["clip"]["videoAdjustments"] = picture
        target = self.root / "效果.fcpxml"
        self.export(target, "fcpxml", True)
        doc = ET.parse(target)
        self.assertIsNotNone(doc.find(".//event/asset-clip"))
        ref = doc.find(".//spine/clip/video").get("ref")
        url = doc.find(f".//asset[@id='{ref}']/media-rep").get("src")
        self.assertIn(b"ap4h", media_path({"url": url}, self.root).read_bytes())

    def test_missing_source_leaves_destination_untouched(self):
        self.path.unlink()
        path = self.root / "已存在.fcpxml"
        path.write_bytes(b"original")
        with self.assertRaises(ValueError):
            self.export(path, "fcpxml")
        self.assertEqual(path.read_bytes(), b"original")
        self.assertEqual(list(self.root.iterdir()), [path])

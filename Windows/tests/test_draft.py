import json
import os
import unittest
from copy import deepcopy
from pathlib import Path
from tempfile import TemporaryDirectory

from okut.draft import (
    SCALE, add_media, add_text, append_clip, canvas, duration, edit_clip, load_draft,
    media_path, new_draft, placements, remove_clip, save_draft, split_clip,
)


class DraftTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.file = self.root / "OKut.json"
        self.draft = new_draft()
        self.video = self.add("video", "素材/风景 #1%.mp4")

    def add(self, kind, name):
        return add_media(self.draft, self.root / name, {
            "mediaKind": kind, "hasAudio": kind != "image", "duration": 3 * SCALE,
            "canvas": {"width": 960, "height": 540, "frameTicks": 2400},
        })

    def test_linked_edit_split_and_delete(self):
        video = append_clip(self.draft, self.video["id"])
        right = split_clip(self.draft, video, SCALE + 1)
        left_v, right_v, left_a, right_a = [p["clip"] for _, p in placements(self.draft)]
        self.assertEqual(left_v["duration"], SCALE)
        self.assertEqual(right_v["id"], right)
        self.assertEqual(right_v["audioVideoLink"], right_a["audioVideoLink"])
        self.assertEqual(right_a["start"], SCALE)
        self.assertNotEqual(left_v["id"], left_a["id"])
        edit_clip(self.draft, right_a["id"], 2 * SCALE, 2 * SCALE, SCALE)
        self.assertEqual(right_v["start"], 2 * SCALE)
        self.assertEqual(duration(self.draft), 3 * SCALE)
        remove_clip(self.draft, video)
        self.assertEqual([p["clip"] for _, p in placements(self.draft)], [right_v, right_a])
        remove_clip(self.draft, right)
        self.assertEqual(duration(self.draft), 0)
        self.assertEqual(self.draft["audioTracks"], [])
        self.assertEqual(self.draft["media"], [self.video])

    def test_rejected_edits_do_not_change_either_lane(self):
        video = append_clip(self.draft, self.video["id"])
        append_clip(self.draft, self.add("audio", "audio.wav")["id"])
        before = deepcopy(self.draft)
        for args in [(SCALE, 0, 3 * SCALE), (0, 1, 3 * SCALE), (-1, 0, 1), (0, 0, 0)]:
            with self.assertRaises(ValueError):
                edit_clip(self.draft, video, *args)
        with self.assertRaises(ValueError):
            split_clip(self.draft, video, 100)
        self.assertEqual(self.draft, before)

    def test_overlays_and_stills(self):
        append_clip(self.draft, self.video["id"])
        photo = append_clip(self.draft, self.add("image", "照片.png")["id"], 0)
        edit_clip(self.draft, photo, 0, 0, 4 * SCALE)
        split_clip(self.draft, photo, SCALE)
        text = add_text(self.draft, "开场", 0, 2 * SCALE)
        split_clip(self.draft, text, SCALE)
        titles, images, main = self.draft["tracks"]
        self.assertTrue(main["isPrimary"])
        self.assertTrue(titles["isTextTrack"])
        self.assertEqual(images["placements"][1]["clip"]["start"], 0)
        a, b = titles["placements"]
        a["clip"]["textStyle"]["content"] = "独立编辑"
        self.assertEqual(b["clip"]["textStyle"]["content"], "开场")
        self.assertEqual(canvas(self.draft)["frameTicks"], 2400)
        self.assertEqual(duration(self.draft), 4 * SCALE)

    def test_native_paths_save_as_and_metadata_roundtrip(self):
        del self.video["mediaKind"]  # Swift omits this key for videos.
        append_clip(self.draft, self.video["id"])
        self.draft["extra"] = {"future": True}
        self.draft["audioTracks"][0]["placements"][0]["clip"]["audio"] = {
            "volume": {"base": 0.5, "keys": []}}
        save_draft(self.draft, self.file)
        data = json.loads(self.file.read_text("utf-8"))
        self.assertEqual(data["media"][0]["projectPath"], "素材/风景 #1%.mp4")
        restored = load_draft(self.file)
        self.assertEqual(restored, self.draft)
        other = self.root / "副本" / "OKut.json"
        other.parent.mkdir()
        save_draft(restored, other)
        self.assertEqual(load_draft(other), self.draft)

    def test_foreign_paths_can_be_relinked(self):
        self.video["url"] = "file:///Users/a/v.mp4" if os.name == "nt" else "file:///C:/v.mp4"
        save_draft(self.draft, self.file)
        restored = load_draft(self.file)
        with self.assertRaises(ValueError):
            media_path(restored["media"][0], self.root)
        restored["media"][0]["url"] = (self.root / "v.mp4").as_uri()
        self.assertEqual(media_path(restored["media"][0], self.root), self.root / "v.mp4")

    def test_unsafe_paths(self):
        for path in ["../test", "素材/../test", "素材/C:/test", "素材/..\\test", "素材//test", "unknown/v"]:
            with self.assertRaises(ValueError):
                media_path({"projectPath": path}, self.root)
        for url in ["https://example.com/media", "file://server/path", "file:////server/path", "file:/%5c%5cnode"]:
            with self.assertRaises(ValueError):
                media_path({"url": url}, self.root)

    def test_invalid_and_unsupported_drafts(self):
        add_text(self.draft, "字幕", 0, SCALE)
        item = self.draft["tracks"][0]["placements"][0]
        style = item["clip"]["textStyle"]
        for obj, key, value in [
            (item, "position", 10**100), (item["clip"], "speed", {}),
            (style, "opacityAmount", "invalid"), (style["placement"], "x", float("nan")),
            (self.draft["canvas"], "frameTicks", 0), (self.video, "id", item["clip"]["id"]),
        ]:
            with self.subTest(key=key):
                original = obj.get(key)
                obj[key] = value
                self.file.write_text(json.dumps(self.draft), "utf-8")
                with self.assertRaises(ValueError):
                    load_draft(self.file)
                if original is None:
                    del obj[key]
                else:
                    obj[key] = original

    def test_failed_write_keeps_existing_file(self):
        save_draft(self.draft, self.file)
        previous = self.file.read_bytes()
        self.draft["invalid"] = float("inf")
        with self.assertRaises(ValueError):
            save_draft(self.draft, self.file)
        self.assertEqual(self.file.read_bytes(), previous)
        self.assertEqual(list(self.root.iterdir()), [self.file])

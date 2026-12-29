import io
import json
import shutil
import tempfile
import unittest
import wave
from pathlib import Path
from unittest.mock import patch

from okut.draft import load_draft, new_draft, save_draft
from okut.mcp import call, locked, revision, run


class MCPTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve() / "草稿"
        self.root.mkdir()
        self.path = self.root / "OKut.json"
        save_draft(new_draft(), self.path)
        self.project = call(self.path, "get_project", {})
        self.history = []

    def edit(self, name, **fields):
        return call(self.path, name, {"projectId": self.project["projectId"],
                                      "expectedRevision": revision(self.path), **fields}, self.history)

    def test_stdio_resource_and_tools(self):
        messages = [
            {"method": "initialize", "id": 1},
            {"method": "notifications/initialized"},
            {"method": "tools/list", "id": 2},
            {"method": "resources/read", "id": 3, "params": {"uri": "okut://project"}},
            {"method": "tools/call", "id": 4, "params": {"name": "remove_clip"}},
            {"method": "tools/call", "id": 5, "params": {"name": "get_project"}},
        ]
        payload = "".join(json.dumps({"jsonrpc": "2.0", **m}) + "\n" for m in messages)
        with patch("sys.stdin", io.StringIO(payload)), patch("sys.stdout", io.StringIO()) as output:
            run(self.path)
        replies = [json.loads(line)["result"] for line in output.getvalue().splitlines()]
        self.assertIn("batch_edit", {t["name"] for t in replies[1]["tools"]})
        self.assertEqual(json.loads(replies[2]["contents"][0]["text"]), self.project)
        self.assertTrue(replies[3]["isError"])
        self.assertEqual(replies[4]["structuredContent"], self.project)

    def test_batch_and_conflicts(self):
        op = {"name": "add_text", "arguments": {"text": "标题", "durationFrames": 90}}
        with self.assertRaises(ValueError):
            self.edit("batch_edit", operations=[op, {"name": "remove_clip", "arguments": {"clipId": "unknown"}}])
        self.assertEqual(revision(self.path), self.project["revision"])
        with locked(self.path), self.assertRaises(ValueError):
            self.edit("add_text", text="冲突")
        result = self.edit("batch_edit", operations=[op])
        with self.assertRaises(ValueError):
            self.edit("add_text", text="旧版本", expectedRevision=self.project["revision"])
        first = result["results"][0]["clipId"]
        second = self.edit("split_clip", clipId=first, frame=30)["clipId"]
        self.edit("move_clip", clipId=second, startFrame=60)
        self.edit("trim_clip", clipId=second, edge="leading", targetFrame=65)
        self.edit("set_clip_properties", clipId=second, properties={"text": {"fontSize": 30}})
        self.edit("remove_clip", clipId=first)
        item = load_draft(self.path)["tracks"][0]["placements"][0]
        self.assertEqual(item["position"], 65 * 2000)
        self.assertEqual(item["clip"]["textStyle"]["fontSize"], 30)

    def test_local_media_only(self):
        audio = self.root / "录音.wav"
        with wave.open(str(audio), "wb") as wav:
            wav.setparams((1, 2, 48000, 0, "NONE", ""))
            wav.writeframes(bytes(96000))
        outside = self.root.parent / "outside.wav"
        shutil.copy(audio, outside)
        for value in [str(outside), str(self.root / ".." / outside.name), "//network/other.wav"]:
            with self.assertRaises(ValueError):
                self.edit("import_media", path=value)
        sound = self.edit("import_media", path=str(audio))
        self.edit("add_audio", mediaId=sound["mediaId"], properties={"audio": {"volume": 0.75}})
        video = self.root / "视频.mp4"
        shutil.copy(Path(__file__).resolve().parents[2] / "Tests/Fixtures/timing.mp4", video)
        self.edit("add_video", path=str(video), sourceInFrame=0, sourceOutFrameExclusive=2,
                  includeAudio=False, properties={"video": {"opacity": 78}})
        draft = load_draft(self.path)
        clip = draft["tracks"][0]["placements"][0]["clip"]
        self.assertEqual(clip["videoAdjustments"]["opacity"]["base"], 78)
        self.assertEqual(len(draft["audioTracks"]), 1)
        self.assertEqual(draft["audioTracks"][0]["placements"][0]["clip"]["audio"]["volume"]["base"], .75)

    def test_local_keyframes_and_invalid_operations(self):
        video = self.root / "片段.mp4"
        shutil.copy(Path(__file__).resolve().parents[2] / "Tests/Fixtures/timing.mp4", video)
        ident = self.edit("add_video", path=str(video), startFrame=50, durationFrames=30)["clipId"]
        args = {"clipId": ident, "property": "opacity"}
        self.edit("set_keyframe", **args, frame=0)
        self.edit("set_clip_properties", clipId=ident, frame=20, properties={"video": {"opacity": 0}})
        self.edit("set_keyframe_curve", **args, frame=0, endFrame=20, preset="cubicIn")
        value = self.edit("get_clip", clipId=ident, frame=10)["video"]["opacity"]["value"]
        self.assertAlmostEqual(value, 87.5, places=4)
        self.edit("set_keyframe", **args, frame=5)
        after = self.edit("get_clip", clipId=ident, frame=10)["video"]["opacity"]["value"]
        self.assertAlmostEqual(value, after, places=4)
        before = revision(self.path)
        for name, values in [
            ("set_keyframe", {**args, "frame": 30}),
            ("set_keyframe", {**args, "frame": True}),
            ("set_keyframe", {**args, "frame": 2, "property": "volume"}),
            ("set_keyframe_curve", {**args, "frame": 0, "endFrame": 20, "preset": "linear"}),
            ("set_clip_properties", {"clipId": ident, "properties": {"video": {"opacity": float("nan")}}}),
            ("set_clip_properties", {"clipId": ident, "properties": {"audio": {"volume": 1}}}),
            ("batch_edit", {"operations": [{"name": "batch_edit", "arguments": {}}]}),
        ]:
            with self.subTest(name=name, values=values), self.assertRaises(ValueError):
                self.edit(name, **values)
            self.assertEqual(revision(self.path), before)

    def test_caption_query_preserves_both_clocks(self):
        self.edit("add_text", text="字", startFrame=10)
        draft = load_draft(self.path)
        draft["tracks"][0]["placements"][0]["clip"]["textStyle"]["captionTiming"] = {
            "text": "字", "units": [{"characterOffset": 0, "start": 0, "end": 3000,
                                   "sourceStart": 60000, "sourceEnd": 63000}]}
        save_draft(draft, self.path)
        row = self.edit("get_caption_timing", query="字")["captions"][0]
        self.assertEqual(row["sourceClock"], "originalMix")
        self.assertEqual(row["units"][0]["startFrame"], 10)
        self.assertEqual(row["units"][0]["endFrameExclusive"], 12)
        self.assertEqual(row["units"][0]["sourceStartTicks"], 60000)

    def test_segments_move_between_pending_and_timeline(self):
        first = self.edit("create_ai_segment", title="片头", startFrame=5)
        ident = first["id"]
        self.assertEqual(first["status"], "incomplete")
        ready = self.edit("update_ai_segment", segmentId=ident, prompt="镜头", endFrame=14)
        self.assertEqual(ready["status"], "ready")
        draft = load_draft(self.path)
        self.assertEqual(draft["aiVideoSegments"], [])
        clip = draft["tracks"][0]["placements"][0]["clip"]
        self.assertEqual((clip["id"], clip["duration"]), (ident, 20000))
        self.edit("move_clip", clipId=ident, startFrame=30)
        self.assertEqual(self.edit("get_ai_segment", segmentId=ident)["endFrame"], 39)
        self.edit("update_ai_segment", segmentId=ident, clearStart=True, title="")
        self.assertFalse(load_draft(self.path)["media"])
        self.edit("update_ai_segment", segmentId=ident, startFrame=10)
        right = self.edit("split_clip", clipId=ident, frame=20)["clipId"]
        self.edit("remove_ai_segment", segmentId=ident)
        self.assertEqual(self.edit("get_ai_segment", segmentId=right)["startFrame"], 20)
        self.edit("remove_ai_segment", segmentId=right)
        self.assertFalse(load_draft(self.path)["media"])

    def test_roll_duplicate_and_undo(self):
        video = self.root / "视频.mp4"
        shutil.copy(Path(__file__).resolve().parents[2] / "Tests/Fixtures/timing.mp4", video)
        clip = self.edit("add_video", path=str(video), durationFrames=30)["clipId"]
        right = self.edit("split_clip", clipId=clip, frame=8)["clipId"]
        self.edit("roll_edit", clipId=right, targetFrame=10)
        before = load_draft(self.path)
        for track in [before["tracks"][0], before["audioTracks"][0]]:
            left, tail = track["placements"]
            self.assertEqual(left["clip"]["duration"], 200000)
            self.assertEqual(tail["clip"]["start"], 200000)
        result = self.edit("duplicate_video_range", startFrame=5, endFrameExclusive=20, atFrame=0)
        self.assertEqual([c["startFrame"] for c in result["clips"]], [0, 5])
        self.assertEqual(load_draft(self.path)["audioTracks"], before["audioTracks"])
        self.edit("undo")
        self.assertEqual(load_draft(self.path), before)
        save_draft(new_draft(), self.path)
        with self.assertRaises(ValueError):
            self.edit("undo")

    def test_handbook_and_discovery(self):
        names = call(self.path, "search_tools", {"query": "字幕"})["names"]
        self.assertIn("add_text", names)
        self.assertEqual(call(self.path, "load_tools", {"names": names})["available"], names)
        result = self.edit("get_editing_guide", skill="screen-recording-focus")
        self.assertTrue(result["handbook"])
        self.assertTrue(result["skill"]["content"])
        with self.assertRaises(ValueError):
            self.edit("get_editing_guide", skill="../outside")

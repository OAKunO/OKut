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

    def edit(self, name, **fields):
        return call(self.path, name, {"projectId": self.project["projectId"],
                                      "expectedRevision": revision(self.path), **fields})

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

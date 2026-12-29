"""End-to-end GUI operations with real FFmpeg and no interaction or hardware."""

import json
import shutil
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from PySide6.QtCore import QSettings
from PySide6.QtWidgets import QApplication, QFileDialog

from okut import draft, mcp
from okut.editor import Editor
from okut.preview import render_movie
from okut.render import probe


FIXTURE = Path(__file__).resolve().parents[2] / "Tests/Fixtures/timing.mp4"


class EditorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.window = Editor()
        self.window.settings = QSettings(str(self.root / "settings.ini"), QSettings.IniFormat)
        self.messages = []
        self.window.warning = self.messages.append
        self.window.show()
        self.app.processEvents()
        self.addCleanup(self.close)

    def close(self):
        self.window.saved = self.window.draft
        self.window.close()
        self.app.processEvents()

    def test_folder_import_split_edit_reopen_export(self):
        video = self.root / "时间 #1.mp4"
        shutil.copyfile(FIXTURE, video)
        project = self.root / "跳过草稿"
        project.mkdir()
        (project / "OKut.json").write_text("{}")
        shutil.copyfile(FIXTURE, project / video.name)
        window = self.window
        window.import_media([self.root])
        self.assertEqual(window.library.count(), 1)
        self.assertEqual(window.total, probe(video)["duration"])
        window.step(1)
        window.split.click()
        self.assertEqual(len(window.draft["audioTracks"][0]["placements"]), 2)
        window.remove.click()
        self.assertEqual(window.total, window.frame)
        window.undo.click()
        self.assertGreater(window.total, window.frame)
        window.redo.click()
        self.assertEqual(window.total, window.frame)
        window.change(draft.add_text, "字幕", 0, window.frame)
        window.inspector.text.setPlainText("修改")
        window.inspector.submit.click()
        path = self.root / "OKut.json"
        with patch.object(QFileDialog, "getSaveFileName", return_value=(str(path), "")):
            self.assertTrue(window.save())
        window.new()
        window.open_path(path)
        self.assertEqual(window.draft["tracks"][0]["placements"][0]["clip"]["textStyle"]["content"], "修改")
        self.assertFalse(self.messages)
        self.assertFalse(window.isWindowModified())
        target = self.root / "最终成片.mp4"
        self.assertTrue(render_movie(window, window.draft, self.root, target))
        self.assertEqual(probe(target)["duration"], window.frame)
        self.assertTrue(probe(target)["hasAudio"])
        with self.assertRaises(ValueError):
            render_movie(window, window.draft, self.root, video)

    def test_prevent_overwriting_mcp_edit(self):
        path = self.root / "OKut.json"
        draft.save_draft(draft.new_draft(), path)
        self.window.open_path(path)
        self.window.change(draft.add_text, "界面", 0, 180000)
        info = mcp.call(path, "get_project", {})
        mcp.call(path, "add_text", dict(projectId=info["projectId"], expectedRevision=info["revision"], text="MCP"))
        self.assertFalse(self.window.save())
        self.assertIn("更新", str(self.messages[0]))
        self.assertIn("MCP", json.dumps(draft.load_draft(path)))

    def test_sound_library_search_and_relink(self):
        import wave
        path = self.root / "开场.wav"
        with wave.open(str(path), "wb") as f:
            f.setparams((1, 2, 48000, 0, "NONE", "not compressed"))
            f.writeframes(bytes(9600))
        window = self.window
        window.import_media([path], sounds=True)
        self.assertFalse(window.total)
        self.assertEqual(window.category.currentText(), "音效")
        self.assertEqual(window.draft["soundEffectIDs"], [window.draft["media"][0]["id"]])
        window.search.setText("无结果")
        self.assertIsNone(window.library.currentItem())
        window.place()
        self.assertFalse(window.total)
        window.search.setText("开场")
        window.place()
        self.assertEqual(window.total, 6000)
        window.import_media([FIXTURE])
        self.assertEqual(window.category.currentText(), "全部")
        info = probe(FIXTURE)
        info["canvas"]["width"] += 2
        with patch.object(QFileDialog, "getOpenFileName", return_value=(str(FIXTURE), "")), \
             patch("okut.editor.probe", return_value=info):
            window.relink()
        self.assertEqual(window.draft["media"][-1]["canvas"], info["canvas"])
        self.assertFalse(self.messages)

    def test_invalid_operation_does_not_modify_history(self):
        self.window.change(draft.add_text, "字幕", 0, 60000)
        self.window.inspector.text.setPlainText("")
        self.window.inspector.fields[2].setValue(2)
        self.window.inspector.submit.click()
        self.assertTrue(self.messages)
        self.assertEqual(len(self.window.past), 1)
        self.assertEqual(draft.duration(self.window.draft), 60000)

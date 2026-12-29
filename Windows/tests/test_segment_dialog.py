import unittest
from copy import deepcopy
from pathlib import Path
from unittest.mock import patch

from PySide6.QtCore import QTimer
from PySide6.QtWidgets import (
    QApplication, QComboBox, QDialogButtonBox, QLineEdit, QMessageBox, QPlainTextEdit, QSpinBox,
)

from okut import segments
from okut.draft import SCALE, new_draft
from okut.segment_dialog import manage


class SegmentDialogTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def setUp(self):
        self.draft = new_draft()

    def interact(self, button, *, selected=None, change=None):
        errors = []

        def click():
            dialog = self.app.activeModalWidget()
            try:
                if change:
                    change(dialog)
                buttons = dialog.findChild(QDialogButtonBox).buttons()
                next(b for b in buttons if b.text() == button).click()
            except Exception as exc:
                errors.append(exc)
                dialog.reject()

        QTimer.singleShot(0, click)
        result = manage(None, self.draft, Path.cwd(), selected, SCALE)
        if errors:
            raise errors[0]
        return result

    def test_new_edit_and_remove(self):
        def title(dialog):
            dialog.findChild(QLineEdit).setText("片头")
        self.assertTrue(self.interact("保存", change=title))
        item = segments.list_segments(self.draft)[0]
        self.assertEqual(item["title"], "片头")
        self.assertEqual(item["startFrame"], 30)
        self.assertNotIn("endFrame", item)

        def complete(dialog):
            dialog.findChild(QComboBox).setCurrentIndex(1)
            dialog.findChild(QPlainTextEdit).setPlainText("展示画面")
            dialog.findChildren(QSpinBox)[1].setValue(59)
        self.assertTrue(self.interact("保存", change=complete))
        self.assertEqual(segments.get(self.draft, item["id"])["status"], "ready")
        with patch.object(QMessageBox, "question", return_value=QMessageBox.Yes):
            self.assertTrue(self.interact("删除", selected=item["id"]))
        self.assertEqual(segments.list_segments(self.draft), [])

    def test_generation_handoff_and_cancellation(self):
        ident = segments.update(self.draft, startFrame=0, endFrame=12, prompt="封面")
        before = deepcopy(self.draft)
        with patch("okut.ai.generate", return_value=None) as generate:
            changed = self.interact("生成…", selected=ident,
                                    change=lambda d: d.findChild(QPlainTextEdit).setPlainText("新画面"))
        self.assertFalse(changed)
        self.assertEqual(self.draft, before)
        self.assertEqual(generate.call_args.kwargs["shot"], {
            "segmentID": ident, "mode": "picture", "prompt": "新画面", "startFrame": 0, "endFrame": 12})

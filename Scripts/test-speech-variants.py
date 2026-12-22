#!/usr/bin/env python3
"""Offline regression checks for the local acoustic-review MCP tool."""
import asyncio
import importlib.util
from pathlib import Path
import sys
import unittest
from unittest.mock import AsyncMock, patch

sys.dont_write_bytecode = True
resource = Path(__file__).resolve().parents[1] / "Sources/OKutCore/Resources/speech_selection_mcp.py"
spec = importlib.util.spec_from_file_location("speech_tool", resource)
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)


class SpeechVariantTests(unittest.TestCase):
    def fixture(self):
        original = "我今天出门"
        glyphs = [dict(id=i, first=i, last=i, phrase=0, text=c, heard=c, start=i * .2, end=(i + 1) * .2)
                  for i, c in enumerate(original)]
        words = [dict(text="我今天", start=0, end=.5), dict(text="就", start=.5, end=.65),
                 dict(text="出门", start=.65, end=1), dict(text="无关的话", start=10, end=12)]
        return dict(manuscript="今日出门", glyphs=glyphs, alternatives=words)

    def test_accepted_number_projects_only_the_timed_local_difference(self):
        data = self.fixture()
        rows, choices, _ = tool.variant_choices(data)
        self.assertEqual(len(choices), 1)
        edit, = tool.anchored_variant_edits(rows, choices, {0})
        self.assertEqual((edit["start"], edit["end"], edit["heard"], edit["text"]), (2, 2, "天", "天就"))
        self.assertEqual(edit["timing"][-1], {"text": "就", "start": .5, "end": .65})
        with patch.object(tool, "run_codex", new=AsyncMock(return_value={"accept": [25]})):
            with self.assertRaises(ValueError):
                asyncio.run(tool.review_variants(data))

    def test_an_empty_or_unrelated_recording_never_calls_model(self):
        data = self.fixture()
        data["alternatives"] = data["alternatives"][-1:]
        with patch.object(tool, "run_codex", new=AsyncMock()) as model:
            self.assertEqual(asyncio.run(tool.review_variants(data))["corrections"], [])
            model.assert_not_awaited()


if __name__ == "__main__":
    unittest.main()

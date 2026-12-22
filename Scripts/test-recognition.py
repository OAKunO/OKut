"""Whisper regression checks. Run with the Python interpreter configured for OKut."""
from pathlib import Path
from types import SimpleNamespace
import sys
import unittest
from unittest.mock import patch

import numpy as np

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Sources/OKut/Resources"))
import recognize_speech as worker


class FakeDecoder:
    def __init__(self, words):
        self.words = words
        self.calls = []

    def transcribe(self, audio, **options):
        self.calls.append(options)
        return [SimpleNamespace(words=self.words)], None


class RecognitionTests(unittest.TestCase):
    def test_separate_takes_and_keep_soft_utterances_when_refining_edges(self):
        audio = np.zeros(3 * worker.RATE, dtype=np.float32)
        audio[3200:6400] = .028        # Soft utterance that the confident pass misses.
        audio[16000:20000] = .018      # Breath before the second take.
        audio[20500:28500] = .19
        broad = [dict(start=3200, end=6400), dict(start=16000, end=28500)]
        confident = [dict(start=20500, end=28500)]
        with patch.object(worker, "get_speech_timestamps", side_effect=[broad, confident]):
            pauses, edits = worker.measure_pauses(audio)
        windows = list(worker.speech_windows(len(audio), pauses))
        self.assertEqual(len(windows), 2)
        self.assertTrue(all(0 <= a < b <= len(audio) for a, b in windows))
        self.assertTrue(any(a < 17500 < b for a, b in edits))
        self.assertFalse(any(a <= 4800 < b or a <= 24000 < b for a, b in edits))

    def test_only_continuous_list_marks_confirmed_by_audio_are_removed(self):
        text = "好的，这是Alpha、Beta、Gamma。"
        glyphs = []
        t = 0
        audio = np.zeros(worker.RATE * 2)
        for ch in text:
            if ch == "B":
                t += .4  # Real pause between the first two names.
            if ch == "G":
                audio[round(t*worker.RATE):round((t+.28)*worker.RATE)] = .05
                t += .28  # Imperfect word boundaries during uninterrupted sound.
            if worker.spoken(ch):
                glyphs.append(dict(text=ch, start=t, end=t+.035))
                t += .035
        heard = [dict(text=text, characters=glyphs)]
        evidence = FakeDecoder([SimpleNamespace(word="Alpha Beta Gamma", start=0, end=t)])
        worker.check_list_breaks(heard, audio, evidence, "Alpha、Beta、Gamma")
        self.assertEqual(heard[0]["text"], "好的，这是Alpha、Beta Gamma。")
        self.assertEqual(heard[0]["characters"], glyphs)
        self.assertEqual(evidence.calls[0]["hotwords"], "Alpha Beta Gamma")

        evidence.words[0].word = "Alpha、Beta、Gamma"
        heard[0]["text"] = text
        worker.check_list_breaks(heard, audio, evidence, "Alpha、Beta、Gamma")
        self.assertEqual(heard[0]["text"], text)

    def test_alternatives_take_only_the_requested_core_and_never_hint(self):
        words = [SimpleNamespace(word="前", start=0, end=.3),
                 SimpleNamespace(word="中", start=4, end=4.3),
                 SimpleNamespace(word="后", start=21, end=22)]
        decoder = FakeDecoder(words)
        audio = np.zeros(40 * worker.RATE, dtype=np.float32)
        found = worker.alternate_words(audio, decoder, [1, 1])
        self.assertEqual(found, [dict(text="中", start=16, end=16.3)])
        self.assertEqual(len(decoder.calls), 1)
        self.assertIsNone(decoder.calls[0]["hotwords"])


if __name__ == "__main__":
    unittest.main()

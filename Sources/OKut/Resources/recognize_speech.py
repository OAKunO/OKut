"""Offline Mandarin transcription and time alignment for OKut."""
import argparse
import json
import os
from pathlib import Path
import re
import unicodedata

os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1")
import numpy as np
from faster_whisper import WhisperModel
from faster_whisper.audio import decode_audio, pad_or_trim
from faster_whisper.tokenizer import Tokenizer
from faster_whisper.vad import get_speech_timestamps

RATE = 16000


def spoken(character):
    return not character.isspace() and not unicodedata.category(character).startswith("P")


def character_edges(model, tokenizer, audio, words):
    """Second acoustic alignment with individually encoded characters, within this utterance."""
    letters = [ch for word in words for ch in word.word if spoken(ch)]
    if not any(sum(map(spoken, word.word)) > 1 for word in words):
        return {}
    tokens = [tokenizer.encode(ch) for ch in letters]
    if not letters or sum(map(len, tokens)) >= model.max_length - len(tokenizer.sot_sequence) - 2:
        return {}
    first = max(0, round((words[0].start - 0.14) * RATE))
    last = min(len(audio), round((words[-1].end + 0.14) * RATE))
    if last - first < 320 or last - first > 30 * RATE:
        return {}
    features = model.feature_extractor(audio[first:last])
    count = min(3000, features.shape[-1])
    encoded = model.encode(pad_or_trim(features))
    path = model.model.align(encoded, tokenizer.sot_sequence,
                             [[token for group in tokens for token in group]], count)[0].alignments
    # The first acoustic frame of each text token, based on Whisper attention DTW.
    token_starts = {}
    for token_index, mel_index in path:
        token_starts.setdefault(token_index, first / RATE + mel_index / model.tokens_per_second)
    indexes = np.cumsum([0] + [len(group) for group in tokens])
    return {index: token_starts[int(offset)] for index, offset in enumerate(indexes)
            if int(offset) in token_starts}


def word_characters(audio, word, offset, acoustic, start, end):
    letters = [ch for ch in word.word if spoken(ch)]
    if not letters:
        return []
    # If Whisper merged characters into one token and attention collapses, use a nearby
    # low-energy valley in the word audio. Keep the original word as the outer bound.
    edges = [start]
    width = (end - start) / len(letters)
    minimum = min(.008, width * .25)
    for i in range(1, len(letters)):
        expected = start + width * i
        lo = edges[-1] + minimum
        hi = end - (len(letters) - i) * minimum
        candidate = acoustic.get(offset + i)
        if candidate is None or not lo <= candidate <= hi:
            a = max(lo, expected - width * .4)
            b = min(hi, expected + width * .4)
            grid = np.arange(a, b, .004)
            if len(grid):
                levels = [np.mean(np.square(audio[max(0, int(t*RATE)-48):min(len(audio), int(t*RATE)+49)]))
                          for t in grid]
                candidate = float(grid[int(np.argmin(levels))])
            else:
                candidate = min(hi, max(lo, expected))
        edges.append(candidate)
    edges.append(end)
    return [dict(text=ch, start=round(a, 6), end=round(b, 6))
            for ch, a, b in zip(letters, edges, edges[1:])]


def collapsed_segment(words):
    """Whisper can squeeze a whole caption into a click, assigning many words zero frames."""
    timed = [word for word in words if any(map(spoken, word.word))]
    if len(timed) < 6:
        return False
    duration = timed[-1].end - timed[0].start
    collapsed = sum(word.end - word.start < .01 for word in timed)
    return duration < .045 * len(timed) and 2 * collapsed >= len(timed)


def decode_segments(audio, model, vocabulary=None):
    segments, _ = model.transcribe(audio, language="zh", beam_size=5, word_timestamps=True,
                                   vad_filter=True, vad_parameters={"min_silence_duration_ms": 500},
                                   condition_on_previous_text=False,
                                   hotwords=vocabulary or None)
    return segments


def check_list_breaks(entries, audio, model, vocabulary):
    """Check only list marks between adjacent hints against a second rendering of this utterance."""
    names = [s for s in re.split(r"[、,，;；\s]+", vocabulary) if s]
    if len(set(names)) < 2 or len(audio) > 30 * RATE:
        return
    text = "".join(e["text"] for e in entries)
    if "、" not in text:
        return
    name = "(?<![A-Za-z0-9])(?:" + "|".join(re.escape(n) for n in sorted(set(names), key=len, reverse=True)) + ")(?![A-Za-z0-9])"
    chains = list(re.finditer(name + "(?:\\s*、\\s*" + name + ")+", text, re.I))
    if not chains:
        return
    # Resolve text offsets back to timed characters. A real pause, even inside a list, still wins.
    chars = iter(c for word in entries for c in word["characters"])
    times = [next(chars) if spoken(ch) else None for ch in text]
    words = [w for seg in decode_segments(audio, model, " ".join(names)) for w in seg.words or []]
    quiet = min(.009, np.sqrt(np.mean(np.square(audio))) * .1)
    remove = set()
    for chain in chains:
        tokens = re.split(r"\s*、\s*", chain.group())
        anchored = [t for t in times[chain.start():chain.end()] if t]
        if not anchored:
            continue
        lo, hi = anchored[0]["start"], anchored[-1]["end"]
        alternate = "".join(w.word for w in words if w.end >= lo-.1 and w.start <= hi+.1)
        continuous = r"\s*".join(re.escape(token) for token in tokens)
        match = re.search(continuous, alternate, re.I)
        if not match:
            continue
        first = chain.start()
        if first and text[first-1] == "、" and not alternate[:match.start()].rstrip().endswith(("、", "，", ",")):
            first -= 1
        for index in range(first, chain.end()):
            if text[index] != "、":
                continue
            left = next((times[i] for i in range(index-1, -1, -1) if times[i]), None)
            right = next((t for t in times[index+1:] if t), None)
            if left and right:
                # Word timestamps exclude parts of spoken English and can leave a 250 ms
                # hole even during a loud vowel. Look for a *measured* pause in that hole.
                gap = right["start"] - left["end"]
                if gap >= .6:
                    continue
                samples = audio[round(left["end"] * RATE):round(right["start"] * RATE)]
                frames = len(samples) // (RATE // 100)
                if frames >= 18:
                    rms = np.sqrt(np.mean(samples[:frames * (RATE // 100)].reshape(frames, -1)**2, axis=1))
                    silent_edges = np.flatnonzero(np.diff(np.r_[False, rms <= quiet, False]))
                    if np.any(np.diff(silent_edges.reshape(-1, 2), axis=1) >= 18):
                        continue
                remove.add(index)
    offset = 0
    for word in entries:
        original = word["text"]
        word["text"] = "".join(" " if offset+i in remove else ch for i, ch in enumerate(original))
        offset += len(original)


def transcribe(audio, model, tokenizer, vocabulary, check_lists=False):
    duration = len(audio) / RATE
    entries = []
    last_end = 0
    for seg in decode_segments(audio, model, vocabulary):
        words = seg.words or []
        if not words or collapsed_segment(words):
            continue
        acoustic = character_edges(model, tokenizer, audio, words)
        offset = 0
        for word in words:
            start = min(duration, max(last_end, word.start))
            end = min(duration, max(start, word.end))
            chars = word_characters(audio, word, offset, acoustic, start, end)
            offset += len(chars)
            entries.append(dict(type="word", text=word.word, characters=chars))
            last_end = end
    # Repeated tokens can share a 20 ms attention frame. Keep their estimates ordered
    # and nonempty even at the clip end; leave normal acoustic boundaries untouched.
    chars = [char for entry in entries for char in entry["characters"]]
    last_end = 0.0
    for i, char in enumerate(chars):
        sample = 1 / RATE
        last_start = duration - (len(chars) - i) * sample
        start = max(last_end, min(char["start"], last_start))
        end = max(start + sample, min(char["end"], last_start + sample))
        char["start"], char["end"] = round(start, 6), round(end, 6)
        last_end = end
    if check_lists and vocabulary:
        check_list_breaks(entries, audio, model, vocabulary)
    return entries


def measure_pauses(audio):
    """Measure pauses on the edited PCM clock. Use voice evidence to reject isolated room noises."""
    step = RATE // 100
    frames = len(audio) // step
    levels = np.empty(frames + (len(audio) % step != 0), dtype=np.float32)
    # Bound temporary memory even for a feature-length recording.
    for i in range(0, frames, 6000):
        stop = min(i + 6000, frames)
        block = audio[i*step:stop*step].reshape(-1, step)
        levels[i:stop] = np.sqrt(np.mean(np.square(block), axis=1))
    if len(levels) > frames:
        levels[-1] = np.sqrt(np.mean(np.square(audio[frames*step:])))
    if not len(levels):
        return [], []
    reference = max(np.quantile(levels, .9), np.quantile(levels, .98) * .45)
    threshold = max(reference * .05, min(np.quantile(levels, .2) * 2.5, reference * .16))
    voices = get_speech_timestamps(audio, threshold=.40, min_speech_duration_ms=60,
                                   min_silence_duration_ms=140, speech_pad_ms=0)

    def gaps(intervals, padding_ms):
        active = levels > threshold
        if intervals:
            nearby = np.zeros(len(levels), dtype=bool)
            pad = round(padding_ms * RATE / 1000)
            for start, end in intervals:
                nearby[max(0, start - pad) // step:(end + pad + step - 1) // step] = True
            active &= nearby
        # Ignore isolated impulses; a brief consonant beside a syllable stays with its word.
        for lo, hi in np.flatnonzero(np.diff(np.r_[False, active, False])).reshape(-1, 2):
            if hi - lo <= 2 and not active[max(0, lo-6):max(0, lo-1)].any() and not active[hi+1:hi+6].any():
                active[lo:hi] = False
        return [(int(lo), int(hi)) for lo, hi in
                np.flatnonzero(np.diff(np.r_[False, ~active, False])).reshape(-1, 2) if hi-lo >= 20]

    broad = [(v["start"], v["end"]) for v in voices]
    pauses = [(lo * step, min(len(audio), hi * step)) for lo, hi in gaps(broad, 100)]
    # Keep soft utterances. Only tighten the edges of an already detected utterance if
    # there is a nearby confident attack/release, such as a breath before a retake.
    edges = list(broad)
    if voices:
        confident = get_speech_timestamps(audio, threshold=.70, neg_threshold=.48,
                                          min_speech_duration_ms=60, min_silence_duration_ms=100, speech_pad_ms=0)
        j = 0
        for i, (start, end) in enumerate(broad):
            while j < len(confident) and confident[j]["end"] <= start:
                j += 1
            k = j
            while k < len(confident) and confident[k]["start"] < end:
                k += 1
            if k > j:
                attack, release = confident[j]["start"], confident[k - 1]["end"]
                if start < attack <= start + .55 * RATE:
                    start = attack
                if end - .45 * RATE <= release < end:
                    end = release
                edges[i] = (start, end)
    edit_pauses = []
    for lo, hi in gaps(edges, 40):
        start, end = lo * step, min(len(audio), hi * step)
        # At a confirmed pause, locate the release relative to the last syllable's own
        # volume. Limit the adjustment to 70 ms so a quiet word retains its ending.
        recent = levels[max(0, lo - 32):lo]
        if len(recent):
            above = np.flatnonzero(recent >= max(threshold, np.quantile(recent, .85) * .20))
            if len(above):
                decay = min(7, len(recent) - 1 - int(above[-1]))
                start -= decay * step
        if edit_pauses:
            start = max(start, min(int(lo) * step, edit_pauses[-1][1] + 4 * step))
        edit_pauses.append((start, end))
    return pauses, edit_pauses


def speech_windows(length, pauses):
    """Give distinct takes separate decoder contexts, keeping the original sample clock."""
    start = 0
    for lo, hi in pauses:
        if hi - lo < int(.26 * RATE):
            continue
        if lo > start:
            yield start, min(length, lo + RATE // 10)
        if hi == length:
            return
        start = hi - int(.12 * RATE)
    if start < length:
        yield start, length


def alternate_words(audio, model, blocks):
    core_size = 16 * RATE
    result = []
    for block in sorted(set(blocks)):
        core_start, core_end = block * core_size, min(len(audio), (block + 1) * core_size)
        if not 0 <= core_start < core_end:
            continue
        start, end = max(0, core_start - 4*RATE), min(len(audio), core_end + 4*RATE)
        for seg in decode_segments(audio[start:end], model):
            words = seg.words or []
            if collapsed_segment(words):
                continue
            for word in words:
                a = max(0, round(start/RATE + word.start, 6))
                b = min(len(audio)/RATE, round(start/RATE + word.end, 6))
                text = word.word.strip()
                if a < b and text and core_start/RATE <= (a+b)/2 < core_end/RATE:
                    result.append(dict(text=text, start=a, end=b))
    return result


def recognize(audio_path, model_path, vocabulary="", speech_grid=False, check_lists=False, blocks=None, activity_only=False):
    if Path(audio_path).suffix == ".pcm":
        audio = np.fromfile(audio_path, dtype="<i2").astype(np.float32)
        audio /= 32768
    else:
        audio = decode_audio(str(audio_path), sampling_rate=RATE)
    if activity_only:
        return measure_pauses(audio)[1]
    model = WhisperModel(str(model_path), device="cpu", compute_type="int8",
                         cpu_threads=min(6, os.cpu_count() or 2), local_files_only=True)
    if blocks is not None:
        return alternate_words(audio, model, blocks)
    tokenizer = Tokenizer(model.hf_tokenizer, model.model.is_multilingual, task="transcribe", language="zh")
    pauses, edit_pauses = measure_pauses(audio) if speech_grid else (None, None)
    windows = speech_windows(len(audio), pauses) if speech_grid else [(0, len(audio))]
    entries = []
    for start, end in windows:
        words = transcribe(audio[start:end], model, tokenizer, vocabulary, check_lists)
        for word in words:
            for char in word["characters"]:
                char["start"] = round(start / RATE + char["start"], 6)
                char["end"] = round(start / RATE + char["end"], 6)
        entries.extend(words)
    result = {"text": "".join(entry["text"] for entry in entries), "words": entries}
    if pauses is not None:
        result["quietSamplesAt16k"] = edit_pauses
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("audio", type=Path)
    parser.add_argument("model", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--vocabulary", default="")
    parser.add_argument("--speech-grid", action="store_true")
    parser.add_argument("--check-hint-lists", action="store_true")
    parser.add_argument("--alternative-blocks", type=Path)
    parser.add_argument("--activity-only", action="store_true")
    args = parser.parse_args()
    blocks = json.loads(args.alternative_blocks.read_text()) if args.alternative_blocks else None
    result = recognize(args.audio, args.model, args.vocabulary, args.speech_grid, args.check_hint_lists, blocks, args.activity_only)
    args.output.write_text(json.dumps(result, ensure_ascii=False), encoding="utf-8")

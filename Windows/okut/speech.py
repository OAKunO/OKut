"""Offline speech editing on the same timeline clock as OKutCore.SpeechAlignment."""

import json
import os
import re
import sys
import unicodedata
from bisect import bisect_right
from copy import deepcopy
from dataclasses import dataclass, replace
from difflib import SequenceMatcher
from pathlib import Path
from tempfile import TemporaryDirectory

from PySide6.QtCore import QSettings, Qt
from PySide6.QtWidgets import (
    QCheckBox, QDialog, QDialogButtonBox, QFileDialog, QFormLayout, QHBoxLayout, QLabel,
    QLineEdit, QListWidget, QListWidgetItem, QMessageBox, QPlainTextEdit, QPushButton, QVBoxLayout,
)

from .draft import SCALE, _id, _linked, _track, add_text, canvas, duration, placements
from .effects import slice_clip, source_offset
from .render import render_command
from .worker import run


@dataclass
class Cue:
    start: int
    end: int
    text: str
    keep: bool = True
    spoken: str | None = None


def _stamp(ticks):
    seconds, ms = divmod(round(ticks * 1000 / SCALE), 1000)
    hours, seconds = divmod(seconds, 3600)
    return f"{hours:02}:{seconds // 60:02}:{seconds % 60:02},{ms:03}"


def _parse_srt(text):
    def ticks(stamp):
        match = re.fullmatch(r"(\d+):([0-5]\d):([0-5]\d)[,.](\d{3})", stamp)
        if not match:
            raise ValueError("SRT 时间码格式错误。")
        h, m, s, ms = map(int, match.groups())
        return (h * 3600 + m * 60 + s) * SCALE + ms * (SCALE // 1000)

    cues = []
    for block in re.split(r"\n[ \t]*\n+", text.replace("\r\n", "\n").strip()):
        lines = block.strip().splitlines()
        if lines and lines[0].strip().isdigit():
            lines.pop(0)
        if len(lines) < 2 or "-->" not in lines[0]:
            raise ValueError(f"第 {len(cues) + 1} 条 SRT 字幕格式错误。")
        start, end = (ticks(t.strip()) for t in lines[0].split("-->", 1))
        if end <= start:
            raise ValueError("字幕结束时间应晚于开始时间。")
        cues.append(Cue(start, end, "\n".join(lines[1:]).strip()))
    return sorted(cues, key=lambda c: c.start)


def _read_srt(parent, root):
    path, _ = QFileDialog.getOpenFileName(parent, "选择 UTF-8 字幕", str(root), "SubRip (*.srt)")
    return _parse_srt(Path(path).read_text("utf-8-sig")) if path else []


def import_srt(parent, draft, root):
    first = None
    for cue in _read_srt(parent, root):
        clip = add_text(draft, cue.text, cue.start, cue.end - cue.start)
        # SRT has line timing, not word timing. Keep a single unit per imported line.
        unit = dict(characterOffset=0, display=cue.text, start=0, end=cue.end - cue.start,
                    sourceStart=cue.start, sourceEnd=cue.end)
        style = draft["tracks"][0]["placements"][-1]["clip"]["textStyle"]
        style["captionTiming"] = dict(text=cue.text, estimated=True, units=[unit])
        first = first or clip
    return first


def apply_caption_style(parent, draft, root, clip_id=None):
    styles = {p["clip"]["id"]: p["clip"]["textStyle"] for t, p in placements(draft) if t.get("isTextTrack")}
    if clip_id not in styles:
        raise ValueError("请先选中用作样式模板的字幕或文字片段。")
    targets = [s for key, s in styles.items() if key != clip_id and s.get("captionTiming") is not None]
    if not targets:
        raise ValueError("没有其他识别生成或从 SRT 导入的字幕。")
    message = f"将所选文字的字体、字号、阴影、透明度和位置应用到 {len(targets)} 条字幕？文字和时间保持不变。"
    if QMessageBox.question(parent, "统一字幕样式", message) != QMessageBox.Yes:
        return
    source = styles[clip_id]
    for target in targets:
        for key in ("fontFamily", "fontSize", "shadow", "shadowAmount", "boldEnabled",
                    "boldAmount", "opacityAmount", "placement"):
            if key in source:
                target[key] = deepcopy(source[key])
            else:
                target.pop(key, None)


def export_srt(parent, draft, root):
    cues = [Cue(p["position"], p["position"] + p["clip"]["duration"], p["clip"]["textStyle"]["content"])
            for t, p in placements(draft) if t.get("isTextTrack")]
    if not cues:
        raise ValueError("没有可导出的文本片段。")
    name, _ = QFileDialog.getSaveFileName(parent, "导出全部文本", str(root / "字幕.srt"), "SubRip (*.srt)")
    if not name:
        return
    target = Path(name)
    if target.suffix.lower() != ".srt":
        raise ValueError("请使用 .srt 扩展名。")
    content = "\n".join(f"{i}\n{_stamp(c.start)} --> {_stamp(c.end)}\n{c.text.strip()}\n"
                        for i, c in enumerate(sorted(cues, key=lambda c: c.start), 1))
    with TemporaryDirectory(dir=target.parent) as folder:
        output = Path(folder) / "titles.srt"
        output.write_text(content, encoding="utf-8-sig")
        output.replace(target)


def _decode(transcript, limit):
    """Attach punctuation to the preceding timed character for display and editing."""
    cues = []
    try:
        for word in transcript["words"]:
            if word.get("type") == "audio_event":
                continue
            times = iter(word["characters"])
            for char in word["text"]:
                if char.isspace() or unicodedata.category(char).startswith("P"):
                    if cues:
                        cues[-1].text += char
                    continue
                item = next(times)
                start, end = [round(item[key] * SCALE) for key in ("start", "end")]
                if (item["text"] != char or not 0 <= start < end <= limit + SCALE // 20
                        or (cues and start < cues[-1].start)):
                    raise ValueError("口播逐字时间与原始音频不匹配。")
                if start < limit:
                    cues.append(Cue(start, min(end, limit), char))
    except (KeyError, TypeError, AttributeError, OverflowError, StopIteration) as error:
        raise ValueError("识别结果缺少完整逐字时间。") from error
    if not cues:
        raise ValueError("未识别到口播。请检查音轨、音量和所选片段。")
    return cues


def _spans(cues, length, frame, trim):
    """Snap edit points outwards. Merge overlaps when two syllables share a frame."""
    ranges = []
    for i, cue in enumerate(cues):
        if not cue.keep:
            continue
        a = max(0, cue.start - SCALE // 30)
        b = min(length, cue.end + SCALE // 20)
        if i and not cues[i - 1].keep:
            a = max(a, min(cue.start, cues[i - 1].end))
        if i + 1 < len(cues) and not cues[i + 1].keep:
            b = min(b, max(cue.end, cues[i + 1].start))
        start, end = a // frame * frame, min(length, (b + frame - 1) // frame * frame)
        adjacent = i and cues[i - 1].keep and (not trim or cue.start - cues[i - 1].end < SCALE // 5)
        if ranges and (adjacent or start <= ranges[-1][1]):
            ranges[-1] = (ranges[-1][0], max(end, ranges[-1][1]))
        else:
            ranges.append((start, end))
    if not ranges:
        raise ValueError("请至少保留一个字或一条字幕。")
    return ranges


def _compact(draft, ids, origin, ranges):
    # All tracks share one splice map. In single-clip mode leave unrelated clips intact.
    media = {m["id"]: m for m in draft["media"]}
    ends = [b for _, b in ranges]
    targets = [origin]
    for a, b in ranges:
        targets.append(targets[-1] + b - a)
    first = None
    for track in draft["tracks"] + draft["audioTracks"]:
        result = []
        for item in track["placements"]:
            clip = item["clip"]
            if ids and clip["id"] not in ids:
                result.append(item)
                continue
            start = item["position"] - origin
            end = start + clip["duration"]
            still = media[clip["mediaID"]].get("mediaKind") in ("image", "text", "aiPlaceholder")
            for index in range(bisect_right(ends, start), len(ranges)):
                a, b = ranges[index]
                if a >= end:
                    break
                left, right = max(a, start), min(b, end)
                part = deepcopy(clip)
                part["id"] = _id()
                slice_clip(part, left - start, right - left, still=still)
                result.append({"position": targets[index] + left - a, "clip": part})
                first = first or part["id"]
        track["placements"] = result
    if not first:
        raise ValueError("保留的时间范围内没有片段。")
    return first


def _captions(draft, cues, ranges, origin, source=None, by_line=False):
    # Remap each kept syllable to the output, retaining both clocks for macOS.
    phrases = []
    def source_time(tick):
        return source["start"] + source_offset(source, tick) if source else tick

    offset, index = origin, 0
    for a, b in ranges:
        phrase = []
        while index < len(cues) and cues[index].start < b:
            cue = cues[index]
            index += 1
            if not cue.keep or cue.start < a:
                continue
            local = replace(cue, start=offset + cue.start - a, end=offset + min(cue.end, b) - a)
            if (not phrase or by_line or len(phrase) >= 18
                    or local.start - phrase[-1][0].end >= SCALE * .7
                    or phrase[-1][0].text.rstrip().rstrip("”’」』）】》").endswith(tuple("，。！？、：；,;.!?"))):
                phrase = []
                phrases.append(phrase)
            phrase.append((local, cue))
        offset += b - a
    if not phrases:
        raise ValueError("请至少保留一个字或一条字幕。")
    step = canvas(draft)["frameTicks"]
    frames = max(1, (offset - origin) // step)
    if len(phrases) > frames:
        for extra in phrases[frames:]:
            phrases[frames - 1].extend(extra)
        del phrases[frames:]
    titles = _track(isTextTrack=True)
    draft["tracks"].insert(0, titles)
    previous_end = origin
    for i, phrase in enumerate(phrases):
        start, end = phrase[0][0].start, phrase[-1][0].end
        if i:
            prev = phrases[i - 1][-1][0].end
            if start - prev <= SCALE and not by_line:
                start = (start + prev) // 2
        if i + 1 < len(phrases):
            upcoming = phrases[i + 1][0][0].start
            if upcoming - end <= SCALE and not by_line:
                end = (end + upcoming) // 2
        last_end = offset - (len(phrases) - i - 1) * step
        start = max(previous_end, min(last_end - step, (start + step // 2) // step * step))
        end = min(last_end, max(start + step, (end + step // 2) // step * step))
        previous_end = end
        text, units = "", []
        for local, original in phrase:
            units.append({"characterOffset": len(text), "display": local.text,
                          "sourceStart": source_time(original.start), "sourceEnd": source_time(original.end),
                          "start": local.start - start, "end": local.end - start})
            if original.spoken:
                units[-1]["spoken"] = original.spoken
            text += local.text
        add_text(draft, text.rstrip(), start, end - start)
        clip = draft["tracks"][0]["placements"][-1]["clip"]
        timing = {"text": text.rstrip(), "estimated": True, "units": units}
        if source:
            timing.update(audioMediaID=source["mediaID"], audioClipID=source["id"])
        clip["textStyle"]["captionTiming"] = timing
    return titles["placements"][0]["clip"]["id"]


def _recognize(parent, draft, root, python, model, hints, cut):
    if not python.is_absolute() or not python.is_file():
        raise ValueError("请选择安装了 faster-whisper 的 Python 解释器。")
    if not all((model / f).is_file() for f in ("model.bin", "tokenizer.json", "config.json")):
        raise ValueError("请选择本地 faster-whisper 模型目录，需含 model.bin、tokenizer.json 和 config.json。")
    base = Path(sys._MEIPASS) if getattr(sys, "frozen", False) else Path(__file__).resolve().parents[2] / "Sources/OKut/Resources"
    worker = base / "recognize_speech.py"
    if not worker.is_file():
        raise ValueError("缺少 recognize_speech.py 识别程序。")
    with TemporaryDirectory() as folder:
        work = Path(folder)
        audio, output = work / "speech.pcm", work / "transcript.json"
        if run(parent, render_command(draft, root, audio, work, pcm=True), work, "正在准备口播音频…") is None:
            return []
        command = [str(python), "-I", "-B", "-X", "utf8", str(worker), str(audio), str(model), str(output)]
        if cut:
            command.append("--speech-grid")
        if hints:
            command.append("--vocabulary=" + hints)
        if run(parent, command, work, "正在本机识别口播…") is None:
            return []
        return _decode(json.loads(output.read_text("utf-8")), duration(draft))


def _options(parent, selected, cut):
    dialog = QDialog(parent)
    dialog.setWindowTitle("智能剪口播" if cut else "智能生成口播")
    form = QFormLayout(dialog)
    form.addRow(QLabel("本机运行 faster-whisper，音频不会上传。"))
    settings = QSettings("OKut", "Speech")
    fields = []
    for key, name, default in [
        ("python", "Python", "" if getattr(sys, "frozen", False) else sys.executable),
        ("model", "模型目录", ""),
    ]:
        row = QHBoxLayout()
        field = QLineEdit(os.getenv("OKUT_SPEECH_" + key.upper()) or settings.value(key, default))
        field.setMinimumWidth(330)
        browse = QPushButton("浏览…")

        def choose(_checked=False, entry=field, folder=key == "model"):
            if folder:
                path = QFileDialog.getExistingDirectory(dialog, "选择本地 Whisper 模型目录", entry.text())
            else:
                path, _ = QFileDialog.getOpenFileName(dialog, "选择 Python 解释器", entry.text())
            if path:
                entry.setText(path)

        browse.clicked.connect(choose)
        row.addWidget(field)
        row.addWidget(browse)
        form.addRow(name, row)
        fields.append(field)
    hints = QLineEdit(placeholderText="可选，用逗号分隔人名和专有名词")
    form.addRow("参考词", hints)
    single = QCheckBox("仅处理所选片段和关联音视频")
    single.setChecked(selected)
    single.setEnabled(selected)
    form.addRow(single)
    if cut:
        form.addRow(QLabel("取消勾选将按整条时间线混音，应用时同步裁切所有轨道。"))
    srt = QPushButton("改用 SRT 字幕时间…")
    srt.clicked.connect(lambda: dialog.done(2))
    start = QPushButton("本机识别")
    start.setDefault(True)
    start.clicked.connect(dialog.accept)
    form.addRow(srt, start)
    action = dialog.exec()
    if not action:
        return None
    python, model = (f.text().strip() for f in fields)
    if action == 1:
        settings.setValue("python", python)
        settings.setValue("model", model)
    return single.isChecked(), action == 2, Path(python), Path(model), hints.text().strip()


def _normalize(text):
    return "".join(ch for ch in unicodedata.normalize("NFKC", text).casefold() if ch.isalnum())


def _alignment(texts, reference):
    """Ignore formatting and prefer the last complete take when words repeat."""
    parts = [_normalize(text) for text in texts]
    transcript, manuscript = "".join(parts), _normalize(reference)
    if not manuscript:
        raise ValueError("请先粘贴参考稿。")
    matcher = SequenceMatcher(None, transcript[::-1], manuscript[::-1], autojunk=len(manuscript) > 10000)
    positions = [-1] * len(transcript)
    for a, b, n in matcher.get_matching_blocks():
        end = len(transcript) - a
        positions[end-n:end] = range(len(manuscript) - b - n, len(manuscript) - b)
    return parts, positions, len(manuscript)


def _match_reference(texts, reference):
    parts, positions, total = _alignment(texts, reference)
    marks = bytearray(i >= 0 for i in positions)
    selected, offset = set(), 0
    for i, part in enumerate(parts):
        if part and sum(marks[offset:offset+len(part)]) * 2 >= len(part):
            selected.add(i)
        offset += len(part)
    if not selected:
        raise ValueError("没有找到匹配的口播，保留原勾选。")
    return selected, sum(marks), total


def _correct_reference(texts, reference):
    """Copy manuscript spelling and punctuation only across fully matched timed units."""
    reference = reference.strip()
    parts, positions, total = _alignment(texts, reference)
    starts = []
    for i, char in enumerate(reference):
        # Keep opening quotes with the next word and closing punctuation with the last.
        start = i
        while start and unicodedata.category(reference[start - 1]) in ("Ps", "Pi"):
            start -= 1
        starts.extend([start] * len(_normalize(char)))
    if len(starts) != total:
        raise ValueError("参考稿含无法逐字对齐的组合字符，请手动校对。")
    starts[0] = 0
    starts.append(len(reference))
    corrected = list(texts)
    offset = 0
    for i, part in enumerate(parts):
        span = positions[offset:offset + len(part)]
        offset += len(part)
        if span and span[0] >= 0 and span[-1] - span[0] == len(span) - 1 and -1 not in span:
            text = reference[starts[span[0]]:starts[span[-1] + 1]]
            if _normalize(text) == part:
                corrected[i] = text
    return corrected


def _review(parent, cues, cut, by_line, manuscript="", preselect=False):
    dialog = QDialog(parent)
    dialog.setWindowTitle("裁切口播" if cut else "校对字幕")
    dialog.resize(780, 460)
    box = QVBoxLayout(dialog)
    reference = QPlainTextEdit(placeholderText="可选，粘贴参考稿后按文字匹配。重复录制时优先保留后一次。")
    reference.setPlainText(manuscript)
    reference.setFixedHeight(74)
    box.addWidget(reference)
    row = QHBoxLayout()
    match = QPushButton("按参考稿选句" if by_line else "按参考稿选字")
    correct = QPushButton("按稿校正字幕")
    status = QLabel("选字只调整勾选。校正会同步匹配文字的大小写和标点。")
    row.addWidget(match)
    row.addWidget(correct)
    row.addWidget(status, 1)
    box.addLayout(row)
    box.addWidget(QLabel("勾选要保留的内容，双击改字。按住 Shift 连选，鼠标悬停查看时间。"))
    grid = QListWidget()
    if not by_line:
        grid.setViewMode(QListWidget.IconMode)
        grid.setMovement(QListWidget.Static)
        grid.setResizeMode(QListWidget.Adjust)
        grid.setSpacing(4)
    grid.setSelectionMode(QListWidget.ExtendedSelection)
    for cue in cues:
        item = QListWidgetItem(cue.text, grid)
        item.setToolTip(f"{_stamp(cue.start)} → {_stamp(cue.end)}")
        item.setFlags(item.flags() | Qt.ItemIsEditable | Qt.ItemIsUserCheckable)
        item.setCheckState(Qt.Checked)
    box.addWidget(grid)

    def align():
        try:
            texts = [grid.item(i).text() for i in range(grid.count())]
            selected, count, total = _match_reference(texts, reference.toPlainText())
        except ValueError as error:
            status.setText(str(error))
            return
        for i in range(grid.count()):
            grid.item(i).setCheckState(Qt.Checked if i in selected else Qt.Unchecked)
        status.setText(f"匹配参考稿 {count} / {total} 字，请核对保留范围。")

    match.clicked.connect(align)

    def proofread():
        items = [grid.item(i) for i in range(grid.count()) if grid.item(i).checkState() == Qt.Checked]
        try:
            texts = _correct_reference([item.text() for item in items], reference.toPlainText())
        except ValueError as error:
            status.setText(str(error))
            return
        changed = 0
        for item, text in zip(items, texts):
            if item.text() != text:
                item.setText(text)
                changed += 1
        status.setText(f"已校正 {changed} 处，时间不变。请核对后应用。")

    correct.clicked.connect(proofread)
    if preselect:
        align()
    tools = QHBoxLayout()
    for label, checked in (("保留选中", Qt.Checked), ("去掉选中", Qt.Unchecked)):
        button = QPushButton(label)

        def toggle(_checked=False, state=checked):
            for item in grid.selectedItems():
                item.setCheckState(state)

        button.clicked.connect(toggle)
        tools.addWidget(button)
    trim, titles = QCheckBox("剪掉停顿"), QCheckBox("同时生成字幕")
    trim.setChecked(True)
    titles.setChecked(True)
    if cut:
        tools.addWidget(trim)
        tools.addWidget(titles)
    actions = QDialogButtonBox(QDialogButtonBox.Ok | QDialogButtonBox.Cancel)
    actions.button(QDialogButtonBox.Ok).setText("裁切并应用" if cut else "生成字幕")
    actions.button(QDialogButtonBox.Cancel).setText("取消")
    actions.accepted.connect(dialog.accept)
    actions.rejected.connect(dialog.reject)
    tools.addWidget(actions)
    box.addLayout(tools)
    if not dialog.exec():
        return None
    for i, cue in enumerate(cues):
        if cue.text != grid.item(i).text():
            cue.spoken = cue.text
        cue.text = grid.item(i).text()
        cue.keep = grid.item(i).checkState() == Qt.Checked and bool(cue.text.strip())
    return trim.isChecked(), titles.isChecked(), reference.toPlainText().strip()


def _speech(parent, draft, root, clip_id, cut, manuscript=None):
    group = _linked(draft, clip_id) if clip_id else []
    audio = next((p for t, p in group if "sourceVideoTrackID" in t or p["clip"].get("embeddedAudio")), None)
    options = _options(parent, audio is not None, cut)
    if not options:
        return
    single, by_line, python, model, hints = options
    selected = audio["clip"] if single else None
    origin = audio["position"] if single else 0
    mix = draft
    if single:
        lane = _track(sourceVideoTrackID=group[0][0]["id"], placements=[{"clip": selected, "position": 0}])
        mix = {**draft, "tracks": [], "audioTracks": [lane]}
    length = duration(mix)
    if length < SCALE // 10 or not any("sourceVideoTrackID" in t or p["clip"].get("embeddedAudio")
                                        for t, p in placements(mix)):
        raise ValueError("请先将至少 0.1 秒的音频放到时间线上。")
    if by_line:
        cues = _read_srt(parent, root)
        if any(c.end > length or (i and c.start < cues[i - 1].end) for i, c in enumerate(cues)):
            raise ValueError("用于口播的 SRT 字幕不能重叠或超出音频时长。")
    else:
        cues = _recognize(parent, mix, root, python, model, hints, cut)
    if not cues:
        return
    choice = _review(parent, cues, cut, by_line, manuscript or draft.get("captionManuscript", ""), bool(manuscript))
    if not choice:
        return
    trim, titles, reference = choice
    if reference:
        draft["captionManuscript"] = reference
    else:
        draft.pop("captionManuscript", None)
    ranges = [(0, length)]
    if cut:
        ranges = _spans(cues, length, canvas(draft)["frameTicks"], trim)
        ids = {p["clip"]["id"] for _, p in group} if single else set()
        first = _compact(draft, ids, origin, ranges)
        if not titles:
            return first
    return _captions(draft, cues, ranges, origin, None if cut else selected, by_line)


def transcribe(parent, draft, root, clip_id=None):
    return _speech(parent, draft, root, clip_id, False)


def speech_cut(parent, draft, root, clip_id=None, manuscript=None):
    return _speech(parent, draft, root, clip_id, True, manuscript)

"""Review user-selected local video frames and validate editable source excerpts."""

import json
import re
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory

from PySide6.QtCore import Qt
from PySide6.QtWidgets import (
    QDialog, QDialogButtonBox, QFileDialog, QLabel, QListWidget, QListWidgetItem,
    QMessageBox, QProgressDialog, QPushButton, QVBoxLayout,
)

from .ai import _invoke
from .draft import SCALE, _id, _track, _validate_range, add_media, append_clip, canvas, media_path
from .render import _NO_WINDOW, _source, _tool, probe


def _choose(parent, draft, root):
    # Model-suggested paths, including @project and @previous, never authorize file access.
    dialog = QDialog(parent)
    dialog.setWindowTitle("选择允许审看的本地视频")
    dialog.resize(650, 380)
    box = QVBoxLayout(dialog)
    box.addWidget(QLabel("所选模型将收到勾选视频的文件名、时长和抽样画面，另附问题和时间线上下文。"))
    files = QListWidget()
    box.addWidget(files)
    paths = {}

    def add(path, checked):
        if not path.is_absolute() or path.drive.startswith("\\\\"):
            raise ValueError("请使用本地磁盘上的视频文件。")
        if path not in paths:
            paths[path] = QListWidgetItem(str(path), files)
        paths[path].setCheckState(Qt.Checked if checked else Qt.Unchecked)

    for media in draft["media"]:
        if media.get("mediaKind", "video") == "video" and not media.get("aiSegmentNumber"):
            try:
                add(media_path(media, root), False)
            except ValueError:
                continue

    def browse():
        names, _ = QFileDialog.getOpenFileNames(dialog, "选择视频", str(root), "视频 (*.mp4 *.mov *.m4v *.avi *.webm *.mkv)")
        for name in names:
            try:
                add(Path(name), True)
            except ValueError as error:
                QMessageBox.warning(dialog, "无法添加", str(error))

    more = QPushButton("添加本地视频…")
    more.clicked.connect(browse)
    box.addWidget(more)
    buttons = QDialogButtonBox(QDialogButtonBox.Ok | QDialogButtonBox.Cancel)
    buttons.button(QDialogButtonBox.Ok).setText("发送勾选视频的抽帧")
    buttons.accepted.connect(dialog.accept)
    buttons.rejected.connect(dialog.reject)
    box.addWidget(buttons)
    if not dialog.exec():
        return []
    return [path for path, item in paths.items() if item.checkState() == Qt.Checked]


def _stamp(path):
    stat = path.stat()
    return stat.st_size, stat.st_mtime_ns, stat.st_ino


def _frame(path, seconds, output):
    command = [_tool("ffmpeg"), "-nostdin", "-hide_banner", "-copyts", "-start_at_zero", "-ss", f"{seconds:.7f}",
               *_source(path), "-map", "0:V:0", "-frames:v", "1", "-map_metadata", "-1", "-vf",
               r"showinfo,scale=min(960\,iw):min(960\,ih):force_original_aspect_ratio=decrease",
               "-q:v", "4", "-update", "1", str(output)]
    try:
        process = subprocess.run(command, capture_output=True, timeout=15, check=True, creationflags=_NO_WINDOW)
    except subprocess.SubprocessError as error:
        raise ValueError(f"无法从「{path.name}」抽帧。") from error
    actual = re.search(rb"\[Parsed_showinfo_[^\]]+\] n:\s*0 .*?pts_time:([\d.eE+-]+)", process.stderr)
    if not actual or not output.is_file():
        raise ValueError(f"未能核对「{path.name}」的画面时间。")
    return float(actual[1])


def _ask(parent, job, payload):
    (job / "footage.json").write_text(json.dumps(payload, ensure_ascii=False, allow_nan=False), "utf-8")
    result = _invoke(parent, job, "footage", "正在整理选片…" if "stage" in payload else "正在审看素材…")
    if result is None:
        raise InterruptedError
    lines = result.strip().splitlines()
    if not lines:
        raise ValueError("审片模型未返回内容。")
    return json.loads(lines[-1])


def _require(condition):
    if not condition:
        raise ValueError("审片结果包含未授权的素材、未核对的区间或无效的剪辑范围。")


def _inspect(parent, folder, files, paths, shared):
    seen = {file["id"]: [] for file in files}
    lengths = {file["id"]: file["durationSeconds"] for file in files}
    notes, images, attached = [], [], []
    for turn in range(16):
        result = _ask(parent, folder, dict(shared, files=files, seen=seen, images=images, attached=attached,
                                           priorNotes=notes, unreadable=[]))
        samples, windows = result["samples"], result["windows"]
        _require(isinstance(samples, list) and len(samples) <= 16 and isinstance(windows, list)
                 and isinstance(result["notes"], str))
        notes.append(result["notes"])
        if not samples:
            _require(all(seen.values()))
            for window in windows:
                key, a, b = window["id"], window["start"], window["end"]
                _require(key in seen and type(a) in (int, float) and type(b) in (int, float)
                         and 0 <= a < b <= lengths[key] + .000001
                         and any(a - .0001 <= t < b for t in seen[key])
                         and isinstance(window["description"], str))
            return notes, windows
        _require(not windows)
        images, attached = [], []
        progress = QProgressDialog("正在读取视频画面…", "取消", 0, len(samples), parent)
        progress.setWindowModality(Qt.WindowModal)
        try:
            for i, sample in enumerate(samples):
                progress.setValue(i)
                if progress.wasCanceled():
                    raise InterruptedError
                key, sec = sample["id"], sample["seconds"]
                _require(key in seen and type(sec) in (int, float) and 0 <= sec < lengths[key])
                path, info, stamp = paths[key]
                _require(_stamp(path) == stamp)
                step = info["canvas"]["frameTicks"]
                tick = int(sec * SCALE) // step * step
                output = folder / f"frame-{turn}-{i}.jpg"
                actual = _frame(path, tick / SCALE, output)
                _require(_stamp(path) == stamp and 0 <= actual < lengths[key])
                seen[key].append(actual)
                attached.append(dict(id=key, seconds=actual))
                images.append(str(output))
        finally:
            progress.close()
            progress.deleteLater()
    raise ValueError("16 轮审片后仍无可用结果。")


def _cuts(edits, candidates, paths, step):
    cuts = []
    for edit in edits:
        index, sec = edit["candidate"], edit["sourceSeconds"]
        pos, length = edit["timelineFrame"], edit["durationFrames"]
        audio = edit["includeAudio"]
        _require(type(index) is int and 0 <= index < len(candidates) and type(sec) in (float, int)
                 and type(pos) is int and type(length) is int and type(audio) is bool
                 and pos >= 0 and length > 0 and pos + length <= 100_000_000)
        window = candidates[index]
        key = window["id"]
        _require(max(0, window["start"] - .000001) <= sec < window["end"])
        start, ticks = round(sec * SCALE), length * step
        _validate_range(pos * step, ticks)
        _require(start + ticks <= paths[key][1]["duration"] and (start + ticks)/SCALE <= window["end"] + .0001)
        cuts.append((pos * step, key, start, ticks, audio))
    cuts.sort()
    _require(all(a[0] + a[3] <= b[0] for a, b in zip(cuts, cuts[1:])))
    return cuts


def _place(draft, root, cuts, paths):
    # Keep the whole montage on one layer above the video tracks, below existing titles.
    known = {}
    for media in draft["media"]:
        if media.get("mediaKind", "video") == "video" and not media.get("aiSegmentNumber"):
            try:
                known[media_path(media, root)] = media
            except ValueError:
                continue
    primary = next(t for t in draft["tracks"] if t["isPrimary"])
    lane = _track(isPrimary=True)
    montage = {"media": list(draft["media"]), "canvas": canvas(draft), "tracks": [lane], "audioTracks": []}
    first = None
    for pos, key, start, ticks, audio in cuts:
        path, info, stamp = paths[key]
        if _stamp(path) != stamp:
            raise ValueError("审片后源文件已更改，请重新审片。")
        if path not in known:
            known[path] = add_media(montage, path, info)
        media = known[path]
        clip = append_clip(montage, media["id"], pos, source_start=media["start"]+start,
                           length=ticks, include_audio=audio)
        first = first or clip
    if primary["placements"]:
        lane["isPrimary"] = False
        draft["tracks"].insert(next(i for i, t in enumerate(draft["tracks"]) if not t.get("isTextTrack")), lane)
    else:
        primary["placements"] = lane["placements"]
        for audio in montage["audioTracks"]:
            audio["sourceVideoTrackID"] = primary["id"]
    draft["media"] = montage["media"]
    draft["audioTracks"].extend(montage["audioTracks"])
    draft.setdefault("canvas", montage["canvas"])
    return first


def review(parent, draft, root, plan, context):
    action = plan["action"]
    _require(action in ("inspectFootage", "assembleFootage"))
    paths, files = {}, []
    for path in _choose(parent, draft, root):
        if path.resolve().drive.startswith("\\\\") or not path.is_file():
            raise ValueError("请只选择本地磁盘上的视频文件。")
        stamp, info = _stamp(path), probe(path)
        if info["mediaKind"] != "video":
            raise ValueError("请只选择视频素材。")
        key = _id()
        paths[key] = (path, info, stamp)
        files.append(dict(id=key, name=path.name, durationSeconds=info["duration"]/SCALE))
    if not files:
        return
    step = canvas(draft)["frameTicks"]
    shared = dict(action=action, request=context["conversation"][-1]["text"], fps=SCALE/step,
                  captions=[c for c in context["clips"] if c["kind"] == "text"],
                  playhead=context["playheadFrame"], linkedClips=context["linkedClips"],
                  referenceManuscript=context["referenceManuscript"])
    if plan.get("prompt") == "@previous":
        shared["previousConversation"] = context["conversation"][:-1][-6:]
    notes, candidates = [], []
    try:
        with TemporaryDirectory() as folder:
            job = Path(folder)
            for i in range(0, len(files), 4):
                batch = job / str(i)
                batch.mkdir()
                facts, windows = _inspect(parent, batch, files[i:i+4], paths, shared)
                notes.extend(facts)
                for window in windows:
                    candidates.append(dict(window, index=len(candidates)))
            result = _ask(parent, job, dict(shared, stage="finish", observations=notes, candidates=candidates, files=files))
            message, edits = result["message"], result["edits"]
            _require(isinstance(message, str) and isinstance(edits, list) and (not edits or action == "assembleFootage"))
            cuts = _cuts(edits, candidates, paths, step)
    except InterruptedError:
        return
    except (KeyError, TypeError, IndexError, AttributeError) as error:
        raise ValueError("审片模型返回了无效的剪辑计划。") from error

    box = QMessageBox(parent)
    box.setTextFormat(Qt.PlainText)
    box.setWindowTitle("应用选片" if cuts else "审片结果")
    lines = [f"{paths[key][0].name}  {start/SCALE:.3f}–{(start+length)/SCALE:.3f} 秒  →  第 {pos//step} 帧"
             + ("（带原声）" if audio else "") for pos, key, start, length, audio in cuts]
    box.setText(message)
    if cuts:
        box.setInformativeText("\n".join(lines))
        box.setStandardButtons(QMessageBox.Yes | QMessageBox.No)
        box.setDefaultButton(QMessageBox.No)
    answer = box.exec()
    if not cuts or answer == QMessageBox.Yes:
        parent.conversation[-1]["text"] = message
        if cuts:
            return _place(draft, root, cuts, paths)

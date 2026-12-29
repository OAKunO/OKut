"""Opt-in integrations with OKut's existing planner, video and sound workers."""

import json
import os
import shutil
import sys
from copy import deepcopy
from pathlib import Path
from tempfile import TemporaryDirectory
from uuid import uuid4

from PySide6.QtCore import QProcessEnvironment
from PySide6.QtWidgets import (
    QCheckBox, QComboBox, QDialog, QDialogButtonBox, QFormLayout, QInputDialog, QLabel,
    QLineEdit, QMessageBox, QPlainTextEdit, QSpinBox,
)

from .draft import SCALE, add_media, append_clip, canvas, duration, placements, remove_clip
from .effects import picture_defaults
from .inspector import find_clip
from .preview import render_movie
from .render import probe
from .speech import _compact, speech_cut
from .worker import run


WORKERS = (Path(sys._MEIPASS) / "workers" if getattr(sys, "frozen", False)
           else Path(__file__).resolve().parents[2] / "Sources/OKutCore/Resources")


def _invoke(parent, job, script, label, *args):
    python = os.getenv("OKUT_PYTHON") or (shutil.which("python.exe") if getattr(sys, "frozen", False)
                                         else sys.executable)
    if not python or not Path(python).is_absolute():
        raise ValueError("请将 OKUT_PYTHON 设为 Python 3.12 或 3.13 的完整路径。")
    env = QProcessEnvironment.systemEnvironment()
    # Never inherit a different project's media, or a full-access video setting.
    for key in ("OKUT_AI_DOCUMENT", "OKUT_VIDEO_FULL_ACCESS"):
        env.remove(key)
    for key, value in parent.model_options.items():
        if value:
            env.insert(key, value)
        else:
            env.remove(key)
    if env.value("OKUT_CHAT_PROVIDER", "local") == "local" or script not in ("video_chat", "footage"):
        env.remove("OKUT_PROVIDER_KEY")
    command = [python, "-I", "-B", "-X", "utf8", str(WORKERS / (script + ".py")), *args]
    return run(parent, command, job, label, env=env)


def settings(parent):
    dialog = QDialog(parent)
    dialog.setWindowTitle("模型配置")
    form = QFormLayout(dialog)
    provider = QComboBox()
    provider.addItems(["local", "openai", "deepseek", "custom"])
    form.addRow("剪辑助手", provider)
    values = {**os.environ, **parent.model_options}
    provider.setCurrentText(values.get("OKUT_CHAT_PROVIDER", "local"))
    fields = {}
    for key, label in [("OKUT_CHAT_MODEL", "对话模型"), ("OKUT_CHAT_BASE", "自定义 API 地址"),
                       ("OKUT_PROVIDER_KEY", "API Key"), ("OKUT_MODEL", "Codex 视频模型")]:
        field = QLineEdit(values.get(key, ""))
        if key == "OKUT_PROVIDER_KEY":
            field.setEchoMode(QLineEdit.Password)
        fields[key] = field
        form.addRow(label, field)
    form.addRow(QLabel("配置只在当前窗口生效。AI 视频始终使用本机 Codex。"))
    if _accept(form, dialog):
        options = {k: field.text().strip() for k, field in fields.items()}
        options["OKUT_CHAT_PROVIDER"] = provider.currentText()
        if provider.currentText() == "custom" and not options["OKUT_CHAT_BASE"].startswith("https://"):
            raise ValueError("自定义服务需要 HTTPS 地址。")
        parent.model_options = options


def _accept(form, dialog):
    buttons = QDialogButtonBox(QDialogButtonBox.Ok | QDialogButtonBox.Cancel)
    buttons.accepted.connect(dialog.accept)
    buttons.rejected.connect(dialog.reject)
    form.addRow(buttons)
    return dialog.exec() == QDialog.Accepted


def sound(parent, draft, root, ticks):
    choices = {"点击": "click", "弹出": "pop", "撞击": "impact", "掠过": "whoosh", "提示": "chime",
               "键入": "typing", "纸张": "paper", "撕纸": "tear", "错误": "error"}
    name, ok = QInputDialog.getItem(parent, "添加音效", "本地合成", list(choices), editable=False)
    if ok:
        folder = root / "素材" / "音效"
        if not folder.resolve().is_relative_to(root.resolve()):
            raise ValueError("音效目录位于草稿之外。")
        folder.mkdir(parents=True, exist_ok=True)
        path = folder / f"{name}-{uuid4().hex[:10]}.wav"
        if _invoke(parent, folder, "procedural_sfx", "正在合成音效…", choices[name], "-o", str(path)) is not None:
            media = add_media(draft, path, probe(path))
            draft.setdefault("soundEffectIDs", []).append(media["id"])
            return append_clip(draft, media["id"], ticks)


def _context(draft, current, ticks, conversation):
    step = canvas(draft)["frameTicks"]
    clips, segments = [], []
    sources = {m["id"]: m for m in draft["media"]}
    for track, item in placements(draft):
        clip = item["clip"]
        media = sources[clip["mediaID"]]
        kind = "audio" if "sourceVideoTrackID" in track else media.get("mediaKind", "video")
        source = kind == "video" and not media.get("aiSegmentNumber")
        row = dict(id=clip["id"], kind=kind, start=item["position"] // step,
                   end=(item["position"] + clip["duration"] - 1) // step, sourceVideo=source,
                   originalPrimaryVideo=source and track["isPrimary"], hasSourceAudio=media["hasAudio"])
        if kind == "text":
            row["text"] = clip["textStyle"]["content"]
        if media.get("aiSegmentNumber"):
            segments.append({**row, "title": clip.get("aiTitle", ""), "prompt": clip.get("aiPrompt", "")})
        clips.append(row)
    return dict(clips=clips, segments=segments, linkedClips=[c for c in clips if c["id"] == current],
                fps=SCALE / step, playheadFrame=ticks // step, conversation=conversation,
                referenceManuscript=draft.get("captionManuscript", ""))


def _camera(draft, move):
    _, item = find_clip(draft, move["clipID"])
    picture = item["clip"].setdefault("videoAdjustments", picture_defaults())
    for field, suffix in (("width", "Percent"), ("height", "Percent"), ("position", "Position")):
        if move.get("from" + suffix) is None:
            continue
        keys = picture[field]["keys"]
        for boundary, prefix in (("startFrame", "from"), ("endFrame", "to")):
            time = move[boundary] * canvas(draft)["frameTicks"] - item["position"]
            keys[:] = [k for k in keys if k["time"] != time]
            keys.append({"time": time, "value": move[prefix + suffix]})
        keys.sort(key=lambda k: k["time"])


def chat(parent, draft, root, selected, ticks):
    text, ok = QInputDialog.getMultiLineText(parent, "AI 剪辑助手",
        "将问题、字幕、参考稿和时间线信息发送给所选模型。执行前可检查分镜和画面提示词。")
    if not ok or not text.strip():
        return
    conversation = parent.conversation[-10:] + [{"role": "user", "text": text}]
    context = _context(draft, selected, ticks, conversation)
    with TemporaryDirectory() as folder:
        job = Path(folder)
        (job / "turn.json").write_text(json.dumps(context, ensure_ascii=False), "utf-8")
        response = _invoke(parent, job, "video_chat", "正在分析剪辑任务…")
        if response is None:
            return
        plan = json.loads(response.strip().splitlines()[-1])
    parent.conversation = conversation + [{"role": "assistant", "text": plan["message"]}]
    action = plan["action"]
    if action == "reply":
        QMessageBox.information(parent, "AI 剪辑助手", plan["message"])
        return
    if action in ("inspectFootage", "assembleFootage"):
        from .footage import review
        return review(parent, draft, root, plan, context)
    if QMessageBox.question(parent, "应用剪辑计划", plan["message"] + "\n\n继续执行？") != QMessageBox.Yes:
        return
    if action == "speechCut":
        script = text
        lo, hi = plan.get("manuscriptStart"), plan.get("manuscriptEnd")
        if lo is not None or hi is not None:
            if (not lo or not hi or text.count(lo) != 1 or text.count(hi) != 1
                    or text.index(lo) > text.index(hi) or text.index(lo) + len(lo) > text.index(hi) + len(hi)):
                raise ValueError("无法确定参考稿的首尾。请粘贴完整稿子并点「智能剪口播」。")
            script = text[text.index(lo):text.index(hi)+len(hi)]
        return speech_cut(parent, draft, root, selected, script)
    for move in plan["sourceZooms"]:
        _camera(draft, move)
    result = None
    for shot in plan["shots"] if action == "storyboard" else [plan]:
        result = generate(parent, draft, root, shot.get("segmentID"), ticks, shot)
        if not result:
            raise ValueError("已取消，时间线保持原样。")
    return result


def generate(parent, draft, root, selected, ticks, shot=None):
    step = canvas(draft)["frameTicks"]
    _, item = find_clip(draft, selected)
    origin = item["position"] if item else ticks
    length = item["clip"]["duration"] if item else 3 * SCALE
    shot = shot or {}
    dialog = QDialog(parent)
    dialog.setWindowTitle("AI 视频")
    form = QFormLayout(dialog)
    mode = QComboBox()
    modes = ["picture", "greenScreen", "codexTask"]
    mode.addItems(["直接生成画面", "生成绿幕素材", "Codex 任务"])
    mode.setCurrentIndex(modes.index(shot.get("mode", "picture")))
    form.addRow("制作方式", mode)
    first, last = [QSpinBox(minimum=0, maximum=100_000_000) for _ in range(2)]
    first.setValue(shot.get("startFrame") if shot.get("startFrame") is not None else origin // step)
    last.setValue(shot.get("endFrame") if shot.get("endFrame") is not None else (origin + length - 1) // step)
    form.addRow("开始帧", first)
    form.addRow("结束帧（含）", last)
    prompt = QPlainTextEdit()
    prompt.setPlainText(shot.get("prompt") or (item["clip"].get("aiPrompt", "") if item else ""))
    form.addRow("提示词", prompt)
    reference = QCheckBox("同时提供该范围的画面、原声和字幕")
    form.addRow(reference)
    form.addRow(QLabel("本机 Codex 可在临时工作区运行命令。请检查提示词和素材授权。"))
    if not _accept(form, dialog):
        return
    a, b = first.value(), last.value()
    if b < a or not prompt.toPlainText().strip():
        raise ValueError("请填写提示词并检查起止帧。")
    brief = dict(**canvas(draft), startFrame=a, endFrameInclusive=b, ticksPerSecond=SCALE,
                 prompt=prompt.toPlainText(), mode=modes[mode.currentIndex()], speech=[])
    with TemporaryDirectory() as folder:
        job = Path(folder)
        flags = ["--no-reference"]
        if reference.isChecked():
            if brief["mode"] == "codexTask" or a * step >= duration(draft):
                raise ValueError("参考画面只适用于已有时间线范围内的直接生成和绿幕模式。")
            section = deepcopy(draft)
            _compact(section, None, 0, [(a * step, (b + 1) * step)])
            if not render_movie(parent, section, root, job / "reference.mp4"):
                return
            flags.clear()
        (job / "brief.json").write_text(json.dumps(brief, ensure_ascii=False), "utf-8")
        if _invoke(parent, job, "make_ai_video", "正在制作并校验 AI 视频…", *flags) is None:
            return
        if shot.get("segmentID") and item:
            source = next(m for m in draft["media"] if m["id"] == item["clip"]["mediaID"])
            if not source.get("aiSegmentNumber"):
                raise ValueError("只能替换 AI 片段。")
            remove_clip(draft, selected)
        return _place_result(draft, root, job, brief)


def _place_result(draft, root, job, brief):
    # Only import validated media. Never execute generated scripts from a draft.
    step = brief["frameTicks"]
    start = brief["startFrame"] * step
    frames = brief["endFrameInclusive"] - brief["startFrame"] + 1
    folder = root / "AI视频" / uuid4().hex
    if not folder.resolve().is_relative_to(root.resolve()):
        raise ValueError("AI 视频目录位于草稿之外。")
    folder.mkdir(parents=True)
    movie = folder / "画面.mp4"
    source = job / "result.mp4"
    if source.is_symlink() or not source.is_file():
        raise ValueError("生成结果不可用。")
    shutil.copyfile(source, movie)
    info = probe(movie)
    if info["mediaKind"] != "video" or info["canvas"] != canvas(draft) or abs(info["duration"] - frames * step) > 1:
        raise ValueError("生成画面与草稿规格不一致。")
    number = 1 + max([m.get("aiSegmentNumber", 0) for m in draft["media"]]
                     + [s["number"] for s in draft.get("aiVideoSegments", [])] + [0])
    media = add_media(draft, movie, info)
    media.update(aiSegmentNumber=number, aiVideoMode=brief["mode"])
    selected = append_clip(draft, media["id"], start)
    _, item = find_clip(draft, selected)
    item["clip"]["aiPrompt"] = brief["prompt"]
    if brief["mode"] == "greenScreen":
        picture = picture_defaults()
        picture["chromaKey"] = dict(enabled=True, color=dict(red=0, green=1, blue=0), tolerance=.12, feather=.1)
        item["clip"]["videoAdjustments"] = picture
    for name, target in [("scene.py", "画面.py"), ("handoff.md", "画面.handoff.md"), ("result-title.txt", "标题.txt")]:
        source = job / name
        if source.is_file() and not source.is_symlink():
            shutil.copyfile(source, folder / target)
    if (folder / "标题.txt").is_file():
        with (folder / "标题.txt").open(encoding="utf-8") as stream:
            item["clip"]["aiTitle"] = stream.read(100).strip()
    assets = job / "sound-assets"
    index = assets / "index.json"
    if index.is_file() and not index.is_symlink() and assets.resolve().parent == job.resolve():
        for i, entry in enumerate(json.loads(index.read_text("utf-8"))):
            sound = (assets / entry["file"]).resolve()
            if not sound.is_relative_to(assets.resolve()) or sound.suffix.lower() != ".wav" or not 0 <= entry["frame"] < frames:
                raise ValueError("生成音效路径或起点无效。")
            path = folder / f"音效{i+1}.wav"
            shutil.copyfile(sound, path)
            fx = add_media(draft, path, probe(path))
            append_clip(draft, fx["id"], start + step * entry["frame"])
    return selected

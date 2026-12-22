"""Finish a generated shot with frame-aligned effects from its draft's library or local synthesis."""
from array import array
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import wave


from procedural_sfx import RATE, synthesize, write_effect


ALIASES = {
    "click": ("click", "mouse", "点击", "鼠标", "按键"),
    "typing": ("typing", "keyboard", "打字", "键盘"),
    "whoosh": ("whoosh", "swoosh", "swish", "转场", "划过", "滑动"),
    "pop": ("pop", "bubble", "弹出", "气泡", "冒泡"),
    "impact": ("impact", "thump", "碰撞", "落地", "撞击"),
    "chime": ("chime", "ding", "bell", "提示音", "铃声", "叮"),
    "paper": ("page turn", "paper", "flip", "翻页", "翻书", "纸张"),
    "tear": ("paper tear", "rip", "撕纸", "纸张撕开"),
    "error": ("error", "failure", "失败", "错误提示"),
}
CUE_INSTRUCTIONS = """按本镜实际动作配音效。请在任务目录写 sound-cues.json，例如
{"cues":[{"frame":12,"kind":"click","query":"鼠标 点击 mouse click"}]}。
frame 从本镜第 0 帧算，对准点击、移动、落定或反馈的实际时刻。由 OKut 在画面完成后按 query 先搜索当前草稿的音效库。
kind 可用 click、typing、whoosh、pop、impact、chime、paper、tear、error。库中没有合适素材时，OKut 用 procedural-sfx 在本机生成独立 WAV。已提供特定的独立 WAV 时，可在对应 cue 的 fallbackWav 填写任务目录内的文件名，库里缺失时使用。
result.mp4 只交付画面。每个动效音各写一条 cue，由 OKut 在音频时间线上分别放置。指定的库文件名填在 cue.file。用户只要库内素材时写 {"libraryOnly":true,"cues":[...]}，缺少匹配就留空。实录原声也应独立；Codex 实录自带的原声会单独分轨。用户明确要求不加音效时写 {"soundEffects":false}。"""


def motion_frame(movie, brief, ffmpeg):
    # A worker may omit its cue sheet. Use the first marked visual change for a
    # simple accent, or the entrance for a still, rather than delaying delivery.
    size = 32 * 18
    decoded = subprocess.run([ffmpeg, "-nostdin", "-v", "error", "-i", str(movie), "-t", "12",
                              "-vf", "fps=10,scale=32:18,format=gray", "-an", "-f", "rawvideo", "-"],
                             capture_output=True, timeout=60)
    frames = decoded.stdout
    for i in range(size, len(frames) - size + 1, size):
        change = sum(abs(a-b) for a,b in zip(frames[i-size:i], frames[i:i+size]))
        if change > 4 * size:
            last = brief["endFrameInclusive"] - brief["startFrame"]
            return min(last, round((i // size) * brief["ticksPerSecond"] / (10 * brief["frameTicks"])))
    return 0


def read_cues(job, brief, ffmpeg):
    path = job / "sound-cues.json"
    plan = json.loads(path.read_text(encoding="utf8")) if path.is_file() else {}
    if not isinstance(plan, dict):
        raise ValueError("音效动作表应为 JSON 对象。")
    if plan.get("soundEffects") is False:
        return []
    count = brief["endFrameInclusive"] - brief["startFrame"] + 1
    cues = plan.get("cues", [])
    if not isinstance(cues, list):
        raise ValueError("音效动作表的 cues 应为列表。")
    for cue in cues:
        if (not isinstance(cue, dict) or type(cue.get("frame")) is not int
                or not 0 <= cue["frame"] < count or cue.get("kind") not in ALIASES):
            raise ValueError("音效动作的类型或帧位无效。")
    if cues or plan.get("libraryOnly") is True:
        return [dict(cue, libraryOnly=plan.get("libraryOnly") is True) for cue in cues]
    prompt = brief.get("prompt", "").lower()
    kind = next((k for k, words in ALIASES.items() if any(w in prompt for w in (k, *words))), "pop")
    return [{"frame": motion_frame(job / "result.mp4", brief, ffmpeg), "kind": kind}]


def matches(library, cue):
    name = cue.get("file")
    if name:
        return [file for file in library if file.name.casefold() == str(name).casefold()]
    query = str(cue.get("query", "")).strip().casefold()
    exact = [file for file in library if query and query in (file.name.casefold(), file.stem.casefold())]
    if exact:
        return exact
    words = [w for w in re.split(r"[\s,，、/]+", str(cue.get("query", "")).casefold()) if w]
    terms = set(words) if cue.get("libraryOnly") and words else set(words) | set(ALIASES[cue["kind"]])
    patterns = [(re.compile(r"(?<![a-z])" + re.escape(t) + r"(?:s|es)?(?![a-z])")
                 if t.isascii() and t.isalpha() else re.compile(re.escape(t)), 2 if t in words else 1)
                for t in terms]
    ranked = []
    for file in library:
        name, folder = file.stem.casefold(), file.parent.name.casefold()
        score = sum((4 if pattern.search(name) else 1 if pattern.search(folder) else 0) * weight
                    for pattern, weight in patterns)
        if score:
            ranked.append((-score, len(name), file))
    return [file for _, _, file in sorted(ranked)]


def read_effect(path, ffmpeg, limit):
    if not path.is_file():
        return None
    # Discard leading silence in library assets so their onset meets the requested frame.
    try:
        result = subprocess.run([ffmpeg, "-nostdin", "-v", "error", "-protocol_whitelist", "file,pipe",
                                 "-t", str(limit + 2), "-i", str(path), "-map", "0:a:0", "-ac", "1",
                                 "-ar", str(RATE), "-f", "s16le", "pipe:1"], capture_output=True, timeout=20)
    except subprocess.TimeoutExpired:
        return None
    samples = array("h")
    if result.returncode:
        return None
    samples.frombytes(result.stdout)
    first = next((i for i, s in enumerate(samples) if abs(s) > 24), None)
    if first is None:
        return None
    start = max(0, first - RATE // 500)
    return samples[start:start + max(1, round(limit * RATE))]


def finish_sound(job, brief, ffmpeg, probe):
    movie = job / "result.mp4"
    if movie.is_symlink() or not movie.is_file():
        raise ValueError("制作目录缺少可读取的 result.mp4。")
    cues = read_cues(job, brief, ffmpeg)
    count = brief["endFrameInclusive"] - brief["startFrame"] + 1
    def sample(frame):
        return round(frame * brief["frameTicks"] * RATE / brief["ticksPerSecond"])
    index = job / "sound-library.json"
    library = [Path(p) for p in json.loads(index.read_text(encoding="utf8"))] if index.is_file() else []
    streams = subprocess.check_output([probe, "-v", "error", "-select_streams", "a",
                                       "-show_entries", "stream=index", "-of", "csv=p=0", str(movie)]).splitlines()
    entries, notes = [], []
    output = job / "sound-assets"
    output.mkdir()
    for i, cue in enumerate(cues):
        remaining = sample(count) - sample(cue["frame"])
        limit = min(2., remaining / RATE)
        samples = None
        for file in matches(library, cue):
            samples = read_effect(file, ffmpeg, limit)
            if samples:
                title, source = file.stem, "音效库 · " + file.name
                break
        if not samples:
            if cue.get("libraryOnly"):
                continue
            fallback = cue.get("fallbackWav")
            if isinstance(fallback, str) and Path(fallback).name == fallback and fallback.lower().endswith(".wav"):
                file = job / fallback
                if not file.is_symlink():
                    samples = read_effect(file, ffmpeg, limit)
            title = Path(fallback).stem if samples else cue["kind"]
            source = "本地生成 · " + title
            if not samples:
                samples = synthesize(cue["kind"], brief["startFrame"] + cue["frame"])
                source += "（procedural-sfx）"
        # One directory per cue keeps the original display name even for repeated sounds.
        folder = output / str(i)
        folder.mkdir()
        asset = folder / (title[:80] + ".wav")
        if write_effect(asset, samples[:remaining], cue["kind"]):
            entries.append(dict(frame=cue["frame"], file=asset.relative_to(output).as_posix()))
            notes.append(f"- 第 {cue['frame']} 帧，{source}")
    if streams:
        if brief["mode"] == "codexTask":
            for i in range(len(streams)):
                name = f"实录原声 {i+1}.wav"
                subprocess.run([ffmpeg, "-nostdin", "-v", "error", "-i", str(movie), "-map", f"0:a:{i}",
                                "-af", "aresample=48000:first_pts=0", "-t", str(sample(count)/RATE),
                                "-c:a", "pcm_s24le", str(output / name)], check=True)
                entries.append(dict(frame=0, file=name))
        with tempfile.TemporaryDirectory(dir=job) as temp:
            silent = Path(temp) / "picture.mp4"
            subprocess.run([ffmpeg, "-nostdin", "-v", "error", "-i", str(movie), "-map", "0:v:0", "-c:v", "copy",
                            "-an", "-video_track_timescale", str(brief["ticksPerSecond"]), "-movie_timescale",
                            str(brief["ticksPerSecond"]), "-movflags", "+faststart", str(silent)], check=True)
            os.replace(silent, movie)
    (output / "index.json").write_text(json.dumps(entries, ensure_ascii=False), encoding="utf8")
    handoff = job / "handoff.md"
    if handoff.is_symlink() or (handoff.exists() and not handoff.is_file()):
        raise ValueError("制作记录文件不可用。")
    if notes:
        with handoff.open("a", encoding="utf8") as note:
            note.write("\n\n## 独立音效片段\n\n" + "\n".join(notes) + "\n")

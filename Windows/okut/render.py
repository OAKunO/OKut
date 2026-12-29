"""FFmpeg media inspection and composition for both playback and export."""

import json
import os
import subprocess
from fractions import Fraction
from functools import cache
from pathlib import Path

from PySide6.QtCore import QRectF, Qt
from PySide6.QtGui import QFont, QImage, QPainter

from .draft import SCALE, canvas, duration, media_path
from .picture import picture_filter
from .effects import audio_filters, expression, source_offset, time_map

_NO_WINDOW = getattr(subprocess, "CREATE_NO_WINDOW", 0)


def _tool(name: str) -> str:
    # Do not implicitly search the current project directory on Windows.
    filename = name + ".exe" if os.name == "nt" else name
    for folder in os.get_exec_path():
        path = Path(folder) / filename
        if path.is_absolute() and path.is_file() and os.access(path, os.X_OK):
            return str(path)
    raise ValueError(f"找不到 {name}，请安装 FFmpeg 并将其 bin 文件夹加入 PATH。")


def _source(path: Path) -> list[str]:
    if not path.is_file():
        raise ValueError(f"找不到素材「{path.name}」。")
    # No network protocols, playlists, concat scripts or image sequence patterns.
    options = ["-protocol_whitelist", "file"]
    if path.suffix.lower() in {".png", ".jpg", ".jpeg", ".bmp", ".webp", ".tif", ".tiff"}:
        options += ["-f", "image2", "-pattern_type", "none"]
    else:
        options += ["-format_whitelist", "mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,avi,mpeg,mpegts,"
                    "flv,asf,gif,mp3,wav,aac,flac,ogg,aiff,ac3"]
    return [*options, "-i", str(path.absolute())]


@cache
def _script_option(ffmpeg):
    # FFmpeg 6 only supports the original spelling. FFmpeg 9 removed it.
    try:
        options = subprocess.check_output([ffmpeg, "-hide_banner", "-h", "long"], timeout=5,
                                          creationflags=_NO_WINDOW)
    except subprocess.SubprocessError as error:
        raise ValueError("无法检查 FFmpeg 版本。") from error
    return "-filter_complex_script" if b"-filter_complex_script" in options else "-/filter_complex"


def probe(path: Path) -> dict:
    command = [_tool("ffprobe"), "-v", "error", "-of", "json", "-show_entries",
               "stream=codec_type,width,height,avg_frame_rate,duration:stream_disposition=attached_pic:"
               "stream_side_data=rotation:format=format_name,duration", *_source(path)]
    try:
        result = subprocess.run(command, capture_output=True, check=True, timeout=30, creationflags=_NO_WINDOW)
        data = json.loads(result.stdout)
        video = next((s for s in data["streams"] if s["codec_type"] == "video"
                      and not s.get("disposition", {}).get("attached_pic")), None)
        audio = next((s for s in data["streams"] if s["codec_type"] == "audio"), None)
        if not (video or audio):
            raise ValueError
        still = data["format"]["format_name"] == "image2"
        size = {"width": 1920, "height": 1080, "frameTicks": SCALE // 30}
        if video:
            width, height = video["width"], video["height"]
            if any(s.get("rotation", 0) % 180 == 90 for s in video.get("side_data_list", [])):
                width, height = height, width
            if min(width, height) < 2:
                raise ValueError
            size.update(width=width // 2 * 2, height=height // 2 * 2)
            rate = video.get("avg_frame_rate", "0/0")
            if not still and rate != "0/0" and Fraction(rate) >= 1:
                size["frameTicks"] = max(1, int(SCALE / Fraction(rate) + Fraction(1, 2)))
        seconds = 5 if still else float((video or audio).get("duration") or data["format"]["duration"])
        ticks = round(seconds * SCALE)
        if ticks <= 0:
            raise ValueError
        return {"mediaKind": "image" if still else "video" if video else "audio",
                "canvas": size, "duration": ticks, "hasAudio": audio is not None}
    except (subprocess.SubprocessError, ValueError, KeyError, ArithmeticError) as error:
        raise ValueError(f"无法读取「{path.name}」，请检查素材格式和时长。") from error


def _title(path: Path, style: dict, width: int, height: int, ratio: float):
    # Rasterize with Qt's font fallback. User text never enters a filter expression.
    image = QImage(width, height, QImage.Format.Format_ARGB32)
    image.fill(Qt.GlobalColor.transparent)
    pos = style.get("placement", {})
    font = QFont(style["fontFamily"]) if style.get("fontFamily") else QFont()
    font.setPixelSize(max(1, round(style["fontSize"] * ratio * pos.get("scale", 100) / 100)))
    if style.get("boldEnabled"):
        font.setWeight(QFont.Weight(400 + 100*round(style.get("boldAmount", 40)/20)))
    rect = QRectF(width * .06 + ratio * pos.get("x", 0), ratio * pos.get("y", 0), width * .88, height)
    flags = Qt.AlignmentFlag.AlignCenter | Qt.TextFlag.TextWordWrap
    with QPainter(image) as painter:
        painter.setFont(font)
        opacity = style.get("opacityAmount", 100) / 100
        if style.get("shadow"):
            painter.setOpacity(opacity * style.get("shadowAmount", 300) / 300)
            painter.setPen(Qt.GlobalColor.black)
            painter.drawText(rect.translated(ratio, 2*ratio), flags, style["content"])
        painter.setOpacity(opacity)
        painter.setPen(Qt.GlobalColor.white)
        painter.drawText(rect, flags, style["content"])
    if not image.save(str(path)):
        raise OSError("无法写入字幕缓存。")


def render_command(draft: dict, root: Path, output: Path, work: Path,
                   preview: bool = False, still: int | None = None, pcm: bool = False,
                   alpha: bool = False) -> list[str]:
    """Build a command for a validated draft. Keep work alive until FFmpeg exits."""
    total = duration(draft)
    if not total:
        raise ValueError("请先在时间线上添加片段。")
    spec = canvas(draft)
    step = spec["frameTicks"]
    if not (2 <= min(spec["width"], spec["height"]) and max(spec["width"], spec["height"]) <= 8192):
        raise ValueError("画布宽高需在 2 到 8192 像素之间。")
    ratio = min(1, 720 / max(spec["width"], spec["height"])) if preview else 1
    width, height = (max(2, round(spec[key] * ratio / 2) * 2) for key in ("width", "height"))
    rate = f"{SCALE}/{step}"
    library = {item["id"]: item for item in draft["media"]}
    inputs = {}

    def source(path, seek=None):
        return inputs.setdefault((path, seek), len(inputs))

    def frame(ticks):
        return (ticks + step - 1) // step

    cursor = min(frame(total) - 1, max(0, still // step)) if still is not None else None
    length = 1 if cursor is not None else frame(total)
    background = "black@0" if alpha else "black"
    pixel_format = "format=yuva444p," if alpha else ""
    filters = [] if pcm else [f"color={background}:s={width}x{height}:r={rate},{pixel_format}trim=end_frame={length}[v0]"]
    layer = 0
    # As in OKutCore, the first picture track is in front. A held last frame
    # covers fractional source frames, but never extends beyond its placement.
    for track in reversed(draft["tracks"] if not pcm else []):
        for item in track["placements"]:
            clip = item["clip"]
            media = library[clip["mediaID"]]
            kind = media.get("mediaKind", "video")
            if kind == "aiPlaceholder":
                continue
            start = frame(item["position"])
            end = frame(item["position"] + clip["duration"])
            if end <= start or (cursor is not None and not start <= cursor < end):
                continue
            seek = None
            if cursor is not None:
                if kind == "video":
                    # -ss returns the first frame *after* the seek point. Match
                    # the fps filter's midpoint sampling even on slower sources.
                    midpoint = clip["start"] + source_offset(clip, (cursor - start) * step + step // 2)
                    limit = media["start"] + media["duration"]
                    seek = max(0, min(midpoint + 1, limit) - media["canvas"]["frameTicks"])
            if kind == "text":
                path = work / f"title{layer}.png"
                _title(path, clip["textStyle"], width, height, ratio)
            else:
                path = media_path(media, root)
            picture = f"[{source(path, seek)}:V:0]"
            if seek is not None:
                picture += "setpts=PTS-STARTPTS,"
            elif kind == "video":
                if clip.get("speed"):
                    points = [(s/SCALE, t/SCALE) for s, t in time_map(clip)]
                    timing = expression(points, "(PTS-STARTPTS)*TB")
                    picture += (f"trim=start={clip['start']/SCALE:.7f}:duration={points[-1][0]:.7f},"
                                f"settb=AVTB,setpts='{timing}/TB',fps={rate}:eof_action=pass,")
                else:
                    picture += (f"fps={rate}:eof_action=pass,trim=start={clip['start']/SCALE:.7f}:"
                                f"duration={clip['duration']/SCALE:.7f},setpts=PTS-STARTPTS,")
            if clip.get("videoAdjustments"):
                picture = picture_filter(filters, source, work, layer, picture, media, clip,
                                         (width, height), ratio, step, start, end, cursor)
            else:
                picture += (f"scale={width}:{height}:force_original_aspect_ratio=decrease:"
                            "force_divisible_by=2,setsar=1")
            if cursor is not None:
                start, end = 0, 1
            filters.append(picture + f",settb=1/{SCALE},setpts=PTS+{start*step}[p{layer}]")
            # The overlay filter can consume inputs ahead of the composition.
            # Its frame counter then differs from the output timestamp.
            overlay_format = "format=yuv444:" if alpha else ""
            filters.append(f"[v{layer}][p{layer}]overlay=(W-w)/2:(H-h)/2:{overlay_format}"
                           f"enable='between(round(t*{rate}),{start},{end-1})'[v{layer+1}]")
            layer += 1

    # Linked audio already has its own placement. Mixing video streams again
    # would duplicate it and resurrect deleted or muted audio.
    audio = []
    tracks = draft["audioTracks"] + draft["tracks"] if cursor is None and not alpha else []
    for track in tracks:
        for item in track["placements"]:
            if "sourceVideoTrackID" not in track and not item["clip"].get("embeddedAudio"):
                continue
            clip = item["clip"]
            index = source(media_path(library[clip["mediaID"]], root))
            delay = round(item["position"] * 48000 / SCALE)
            label = f"[a{len(audio)}]"
            filters.append(f"[{index}:a:0]{audio_filters(clip, len(audio))},adelay={delay}S:all=1{label}")
            audio.append(label)
    if pcm and not audio:
        raise ValueError("没有可识别的音频。")
    if audio:
        filters.append("".join(audio) + f"amix=inputs={len(audio)}:normalize=0,apad=whole_dur={total/SCALE:.7f}[mix]")

    # Keep filter text out of the size-limited Windows command line.
    script = work / "timeline.ffgraph"
    script.write_text(";\n".join(filters), encoding="ascii")
    command = [_tool("ffmpeg"), "-nostdin", "-hide_banner", "-v", "error", "-progress", "pipe:1", "-nostats"]
    for path, seek in inputs:
        if seek is not None:
            command += ["-ss", f"{seek/SCALE:.7f}"]
        command += _source(path)
    command += [_script_option(command[0]), str(script.absolute())]
    if pcm:
        return command + ["-map", "[mix]", "-ac", "1", "-ar", "16000", "-f", "s16le", str(output.absolute())]
    command += ["-map", f"[v{layer}]"]
    if alpha:
        return command + ["-c:v", "prores_ks", "-profile:v", "4", "-pix_fmt", "yuva444p10le", "-f", "mov", str(output.absolute())]
    if cursor is not None:
        return command + ["-frames:v", "1", "-f", "image2", "-update", "1", str(output.absolute())]
    if audio:
        command += ["-map", "[mix]", "-c:a", "aac", "-b:a", "192k"]
    return command + ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-preset", "ultrafast" if preview else "medium",
                      "-crf", "26" if preview else "18", "-movflags", "+faststart", "-f", "mp4", str(output.absolute())]

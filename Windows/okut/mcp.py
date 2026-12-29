"""Local stdio MCP for one explicitly selected OKut document. No editor or socket required."""

import hashlib
import json
import os
import sys
from collections import deque
from contextlib import contextmanager
from copy import deepcopy
from pathlib import Path
from urllib.parse import unquote
from uuid import NAMESPACE_URL, uuid5

from . import keyframes, segments
from .draft import (
    _end, _id, _primary, _source, _track,
    SCALE, add_media, add_text, append_clip, canvas, duration, edit_clip, load_draft,
    placements, remove_clip, save_draft, split_clip,
)
from .effects import channel, picture_defaults, sample, set_speed, slice_clip, source_offset


def revision(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


@contextmanager
def locked(path: Path):
    # Use a stable sidecar because save_draft replaces the document itself.
    # The OS releases the byte lock on close, including after a crashed client.
    lock = path.with_name(f".{path.name}.lock")
    with lock.open("a+b") as stream:
        try:
            if os.name == "nt":
                import msvcrt
                stream.seek(0)
                msvcrt.locking(stream.fileno(), msvcrt.LK_NBLCK, 1)
            else:
                import fcntl
                fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as error:
            raise ValueError("草稿正在写入，请稍后重试。") from error
        yield


def _object(fields, required=()):
    return {"type": "object", "properties": fields, "required": list(required), "additionalProperties": False}


def _number(lo, hi):
    return {"type": "number", "minimum": lo, "maximum": hi}


STRING = {"type": "string"}
OPTIONAL_TEXT = {"type": "string", "minLength": 0}
FRAME = {"type": "integer", "minimum": 0, "maximum": 100_000_000}
LENGTH = {**FRAME, "minimum": 1}
QUERY = {"query": STRING, "offset": FRAME, "limit": {**LENGTH, "maximum": 200}}
TIMING = {"startFrame": FRAME, "durationFrames": LENGTH}
CLIP = {"clipId": STRING}
SEGMENT = {"segmentId": STRING}
AI = {"startFrame": FRAME, "endFrame": FRAME, "clearStart": {"type": "boolean"}, "clearEnd": {"type": "boolean"},
      "title": OPTIONAL_TEXT, "prompt": OPTIONAL_TEXT}
SKILLS = ("screen-recording-focus", "input-field-reveal", "process-green-screen-motion", "brand-identity", "procedural-sfx")
KEY = {**CLIP, "frame": FRAME, "property": {"type": "string", "enum": keyframes.PROPERTIES}}
BEZIER = _object({k: _number(0, 1) if k[0] == "x" else _number(-4, 4) for k in keyframes.CONTROLS},
                 keyframes.CONTROLS)
POINT = {"x": _number(-100000, 100000), "y": _number(-100000, 100000)}
TEXT = _object({"content": STRING, "fontSize": {"type": "integer", "minimum": 6, "maximum": 1000},
                **POINT, "opacity": _number(0, 100), "scale": _number(1, 500),
                "fontFamily": STRING, "shadow": {"type": "boolean"}, "bold": {"type": "boolean"}})
PROPERTIES = _object({
    "text": TEXT,
    "audio": _object({"volume": _number(0, 10**2.5), "volumeDB": _number(-1000, 50),
                      "fadeInFrames": FRAME, "fadeOutFrames": FRAME, "reset": {"type": "boolean"}}),
    "video": _object({**POINT, "scaleWidth": _number(1, 500), "scaleHeight": _number(1, 500),
                      "rotation": _number(-3600, 3600), "opacity": _number(0, 100), "blur": _number(0, 100),
                      "radius": _number(0, 8192), "lockAspectRatio": {"type": "boolean"}}),
    "perspective": _object({key: _number(-85, 85) for key in keyframes.AXES}),
    "color": _object({key: _number(-100 if i < 12 else 0, 100) for i, key in enumerate(keyframes.GRADES)}),
    "speed": _object({"rate": _number(0.1, 10)}, ("rate",)),
})
READ = {
    "search_tools": ("按名称或关键词搜索可用工具", {"query": OPTIONAL_TEXT}, ()),
    "load_tools": ("按名称加载工具说明", {"names": {"type": "array", "minItems": 1, "maxItems": 12,
                                                    "items": STRING}}, ("names",)),
    "get_editing_guide": ("读取项目剪辑指南和指定技能", {"skill": {"type": "string", "enum": SKILLS}}, ()),
    "get_ai_segment": ("读取 AI 片段", SEGMENT, ("segmentId",)),
    "get_project": ("读取当前草稿、素材与多轨时间线", {}, ()),
    "get_clip": ("读取片段与局部帧属性", {**CLIP, "frame": FRAME}, ("clipId",)),
    "get_caption_timing": ("查询逐字字幕时间", {"startFrame": FRAME, "endFrameExclusive": FRAME, "query": STRING}, ()),
    "search_media": ("搜索草稿素材", QUERY, ()),
    "list_sound_effects": ("搜索音效", QUERY, ()),
}
EDIT = {
    "undo": ("撤销本次会话最近一次编辑", {}, ()),
    "create_ai_segment": ("新建 AI 片段，结束帧含在片段内", AI, ()),
    "update_ai_segment": ("编辑 AI 占位片段", {**SEGMENT, **AI}, ("segmentId",)),
    "remove_ai_segment": ("删除 AI 片段", SEGMENT, ("segmentId",)),
    "roll_edit": ("按右侧片段标识移动两片段的接缝", {**CLIP, "targetFrame": FRAME}, ("clipId", "targetFrame")),
    "duplicate_video_range": ("将画面区间复制至上层视频轨，不复制音频",
                              {"fromTrackId": STRING, "startFrame": FRAME, "endFrameExclusive": FRAME,
                               "atFrame": FRAME, "aboveTrackId": STRING, "properties": PROPERTIES},
                              ("startFrame", "endFrameExclusive")),
    "import_media": ("导入草稿目录内的本地素材", {"path": STRING}, ("path",)),
    "add_text": ("添加字幕或文字", {**TIMING, "text": STRING, "style": TEXT}, ("text",)),
    **{f"add_{key}": (f"用 mediaId 或草稿目录内的 path 添加{title}",
                       {**TIMING, "mediaId": STRING, "path": STRING, "sourceStartFrame": FRAME,
                        **({"includeAudio": {"type": "boolean"}, "sourceInFrame": FRAME,
                            "sourceOutFrameExclusive": LENGTH} if key == "video" else {}),
                        "properties": PROPERTIES}, ())
       for key, title in (("video", "视频"), ("audio", "音频"), ("image", "图片"), ("sound_effect", "音效"))},
    "set_clip_properties": ("调整文字、画面、音量、速度。frame 为片段内帧号。",
                            {**CLIP, "frame": FRAME, "properties": PROPERTIES}, ("clipId", "properties")),
    "set_keyframe": ("在片段内帧号处添加或删除关键帧",
                     {**KEY, "property": {"type": "string", "enum": (*keyframes.PROPERTIES, "color")},
                      "enabled": {"type": "boolean"}}, tuple(KEY)),
    "set_keyframe_curve": ("设置两个相邻关键帧之间的曲线",
                           {**KEY, "endFrame": FRAME, "bezier": BEZIER,
                            "preset": {"type": "string", "enum": tuple(keyframes.PRESETS)}}, (*KEY, "endFrame")),
    "move_clip": ("同轨移动片段", {**CLIP, "startFrame": FRAME}, ("clipId", "startFrame")),
    "trim_clip": ("裁切片段边界", {**CLIP, "targetFrame": FRAME, "edge": {"type": "string", "enum": ["leading", "trailing"]}},
                  ("clipId", "targetFrame", "edge")),
    "split_clip": ("在绝对帧切分片段", {**CLIP, "frame": FRAME}, ("clipId", "frame")),
    "remove_clip": ("删除片段及对齐的关联音视频", CLIP, ("clipId",)),
    "batch_edit": ("批量提交 1 至 100 项编辑，失败时全部回滚",
                   {"operations": {"type": "array", "minItems": 1, "maxItems": 100,
                                   "items": _object({"name": STRING, "arguments": {"type": "object"}},
                                                    ("name", "arguments"))}}, ("operations",)),
}


def _tools():
    for name, (description, fields, required) in (READ | EDIT).items():
        if name not in ("get_project", "search_tools", "load_tools"):
            fields = {"projectId": STRING, "expectedRevision": STRING, **fields}
            required = ("projectId", *required)
        if name in EDIT:
            required = ("expectedRevision", *required)
        yield {"name": name, "description": description, "inputSchema": _object(fields, required),
               "annotations": {"readOnlyHint": name in READ, "openWorldHint": False,
                               "destructiveHint": name in EDIT}}


TOOLS = {t["name"]: t for t in _tools()}


def _check(value, schema):
    kind = schema["type"]
    if kind == "object":
        if not isinstance(value, dict):
            raise ValueError("需要对象参数")
        if "properties" in schema:
            if set(schema["required"]) - value.keys() or value.keys() - schema["properties"].keys():
                raise ValueError("缺少必填参数或包含未知参数")
            for key, item in value.items():
                _check(item, schema["properties"][key])
    elif kind == "array":
        if not isinstance(value, list) or not schema["minItems"] <= len(value) <= schema["maxItems"]:
            raise ValueError(f"列表需要 {schema['minItems']} 至 {schema['maxItems']} 项")
        for item in value:
            _check(item, schema["items"])
    elif kind in ("integer", "number"):
        if type(value) not in ((int,) if kind == "integer" else (int, float)) or not schema["minimum"] <= value <= schema["maximum"]:
            raise ValueError("数值类型或范围无效")
    elif kind == "boolean":
        if type(value) is not bool:
            raise ValueError("需要布尔参数")
    elif (not isinstance(value, str) or len(value.strip()) < schema.get("minLength", 1)
          or ("enum" in schema and value not in schema["enum"])):
        raise ValueError("字符串参数无效")


def _kind(track):
    return "audio" if "sourceVideoTrackID" in track else "text" if track.get("isTextTrack") else "video"


def _find(draft, ident):
    for track, item in placements(draft):
        if item["clip"]["id"] == ident:
            return track, item
    raise ValueError("找不到片段")


def _media(media):
    path = unquote(media.get("url", "")).removeprefix("file://")
    return {"id": media["id"], "mediaId": media["id"], "name": path.rsplit("/", 1)[-1],
            "kind": media.get("mediaKind", "video"), "durationTicks": media["duration"],
            "startTicks": media["start"], "frameTicks": media["canvas"]["frameTicks"], "hasAudio": media["hasAudio"]}


def _clip(track, item, step):
    clip = item["clip"]
    start = item["position"]
    end = start + clip["duration"]
    return {"id": clip["id"], "trackId": track["id"], "kind": _kind(track), "mediaId": clip["mediaID"],
            "name": clip.get("textStyle", {}).get("content") or clip.get("aiTitle", ""),
            "startFrame": start // step, "endFrameExclusive": (end + step - 1) // step, "startTicks": start,
            "endTicks": end, "sourceStartTicks": clip["start"], "durationTicks": clip["duration"],
            "sourceDurationTicks": clip.get("speed", {}).get("sourceDuration", clip["duration"])}


def _captions(draft, args, step):
    start = args.get("startFrame", 0) * step
    end = args["endFrameExclusive"] * step if "endFrameExclusive" in args else duration(draft)
    if start > end:
        raise ValueError("字幕查询范围无效")
    query = args.get("query", "").casefold()
    for track, item in placements(draft):
        pos = item["position"]
        style = item["clip"].get("textStyle", {})
        timing = style.get("captionTiming")
        if not timing or pos >= end or pos + item["clip"]["duration"] <= start:
            continue
        text = timing["text"]
        if query not in text.casefold() and query not in style["content"].casefold():
            continue
        units = []
        for unit in timing["units"]:
            a, b = pos + unit["start"], pos + unit["end"]
            index = unit["characterOffset"]
            units.append({"text": unit.get("display") or text[index:index+1], "characterOffset": index,
                          "startTicks": a, "endTicks": b, "startFrame": a // step,
                          "endFrameExclusive": (b + step - 1) // step, "sourceStartTicks": unit["sourceStart"],
                          "sourceEndTicks": unit["sourceEnd"], "spoken": unit.get("spoken")})
        yield {**_clip(track, item, step), "clipId": item["clip"]["id"], "content": style["content"],
               "timingText": text, "timingMatchesContent": style["content"] == text, "units": units,
               "estimated": timing.get("estimated", True), "sourceMediaId": timing.get("audioMediaID"),
               "sourceClipId": timing.get("audioClipID"), "sourceClock": "media" if timing.get("audioMediaID") else "originalMix"}


def _describe(track, item, step, frame=0):
    clip = item["clip"]
    if frame * step >= clip["duration"]:
        raise ValueError("帧号超出片段范围")
    info = _clip(track, item, step)
    if _kind(track) == "video":
        video = {**picture_defaults(), **clip.get("videoAdjustments", {})}
        opacity = video.get("opacity", channel(100))
        video["opacity"] = {**opacity, "value": max(0, min(100, sample(opacity, frame * step)))}
        info["video"] = video
    elif _kind(track) == "audio":
        info["audio"] = clip.get("audio", {"volume": channel(1)})
    else:
        info["text"] = clip["textStyle"]
    return info


def _read(draft, name, args):
    step = canvas(draft)["frameTicks"]
    if name == "get_ai_segment":
        return segments.get(draft, args["segmentId"])
    if name == "get_clip":
        track, item = _find(draft, args["clipId"])
        return _describe(track, item, step, args.get("frame", 0))
    if name == "get_caption_timing":
        return {"captions": list(_captions(draft, args, step))}
    media = [_media(m) for m in draft["media"] if m.get("mediaKind") != "text"]
    if name == "get_project":
        return {"name": draft["name"], "canvas": canvas(draft), "ticksPerSecond": SCALE, "media": media,
                "aiSegments": segments.list_segments(draft),
                "durationTicks": duration(draft), "endFrameExclusive": (duration(draft) + step - 1) // step,
                "frameRate": {"numerator": SCALE, "denominator": step},
                "tracks": [{"id": t["id"], "kind": _kind(t), "primary": t["isPrimary"],
                            "clips": [_clip(t, p, step) for p in t["placements"]]}
                           for t in draft["tracks"] + draft["audioTracks"]]}
    effects = name == "list_sound_effects"
    query = args.get("query", "").casefold()
    media = [m for m in media if query in m["name"].casefold()
             and (not effects or m["id"] in draft.get("soundEffectIDs", []))]
    i, n = args.get("offset", 0), args.get("limit", 50)
    result = {"offset": i, "total": len(media), "effects" if effects else "media": media[i:i+n]}
    if i + n < len(media):
        result["nextOffset"] = i + n
    return result


def _import(draft, root, raw):
    from .render import probe
    if raw.replace("\\", "/").startswith("//") or not Path(raw).is_absolute() or not Path(raw).is_relative_to(root):
        raise ValueError("仅支持草稿目录内的本地绝对路径")
    path = Path(raw).resolve()
    if not path.is_relative_to(root) or not path.is_file() or ":" in path.name:
        raise ValueError("素材须位于当前草稿目录")
    return add_media(draft, path, probe(path))


def _properties(draft, ident, fields, tick=0):
    track, item = _find(draft, ident)
    kind, clip = _kind(track), item["clip"]
    extra = {"perspective", "color"} if kind == "video" else set()
    if not fields or not all(fields.values()) or fields.keys() - {kind, "speed"} - extra or tick >= clip["duration"]:
        raise ValueError("片段属性无效或帧号超出范围")
    if "text" in fields:
        style = clip["textStyle"]
        for key, value in fields["text"].items():
            if key in ("x", "y", "scale"):
                pos = style.setdefault("placement", {"x": 0, "y": 0, "scale": 100})
                pos[key] = -value if key == "y" else value
            else:
                style[{"bold": "boldEnabled", "opacity": "opacityAmount"}.get(key, key)] = value
    if "audio" in fields:
        props = fields["audio"]
        if props.get("reset"):
            clip.pop("audio", None)
        audio = clip.setdefault("audio", {"volume": channel(1)})
        if "volume" in props and "volumeDB" in props:
            raise ValueError("请指定 volume 或 volumeDB 其中一个")
        if "volume" in props or "volumeDB" in props:
            value = props["volume"] if "volume" in props else 10 ** (props["volumeDB"] / 20)
            keyframes.edit(audio["volume"], tick, value)
        for key in ("fadeIn", "fadeOut"):
            if key + "Frames" in props:
                length = min(clip["duration"], props[key + "Frames"] * canvas(draft)["frameTicks"])
                if length:
                    start = 0 if key == "fadeIn" else clip["duration"] - length
                    audio[key] = {"start": start, "end": start + length}
                else:
                    audio.pop(key, None)
    if "video" in fields:
        video = clip.setdefault("videoAdjustments", picture_defaults())
        props = fields["video"]
        if "lockAspectRatio" in props:
            video["keepsAspectRatio"] = props["lockAspectRatio"]
        if "x" in props or "y" in props:
            pos = dict(sample(video["position"], tick))
            if "x" in props:
                pos["x"] = props["x"]
            if "y" in props:
                pos["y"] = -props["y"]
            keyframes.edit(video["position"], tick, pos)
        if "radius" in props:
            keyframes.edit(video["corners"], tick, dict.fromkeys(video["corners"]["base"], props["radius"]))
        for key in ("scaleWidth", "scaleHeight", "rotation", "blur", "opacity"):
            if key not in props:
                continue
            channels = keyframes.channels(clip, kind, key)
            if len(channels) == 1:
                keyframes.edit(channels[0], tick, props[key])
            else:
                sizes = [max(1, sample(prop, tick)) for prop in channels]
                factor = max(1 / min(sizes), min(500 / max(sizes), props[key] / sizes[key == "scaleHeight"]))
                for prop, size in zip(channels, sizes):
                    keyframes.edit(prop, tick, factor * size)
    for field in ("color", "perspective"):
        for name, value in fields.get(field, {}).items():
            keyframes.edit(keyframes.channels(clip, kind, name)[0], tick, value)
    if "speed" in fields:
        if clip.get("speed", {}).get("rate", {}).get("keys"):
            raise ValueError("请先在编辑器中移除变速关键帧。")
        set_speed(draft, ident, fields["speed"]["rate"])


def _insert(draft, root, name, args):
    if ("path" in args) == ("mediaId" in args):
        raise ValueError("请指定 path 或 mediaId 其中一个")
    if "path" in args:
        media = _import(draft, root, args["path"])
    else:
        media = next((m for m in draft["media"] if m["id"] == args["mediaId"]), None)
    kind = "audio" if name == "add_sound_effect" else name.removeprefix("add_")
    if not media or media.get("mediaKind", "video") != kind:
        raise ValueError("素材不存在或类型不匹配")
    if name == "add_sound_effect" and media["id"] not in draft.setdefault("soundEffectIDs", []):
        draft["soundEffectIDs"].append(media["id"])
    step = canvas(draft)["frameTicks"]
    native = media["canvas"]["frameTicks"]
    offset = args.get("sourceInFrame", 0) * native + args.get("sourceStartFrame", 0) * step
    end = args["sourceOutFrameExclusive"] * native if "sourceOutFrameExclusive" in args else media["duration"]
    length = end - offset
    if "durationFrames" in args:
        length = args["durationFrames"] * step
    if ({"sourceInFrame", "sourceStartFrame"} <= args.keys() or
            {"sourceOutFrameExclusive", "durationFrames"} <= args.keys()):
        raise ValueError("源范围参数冲突")
    position = args["startFrame"] * step if "startFrame" in args else None
    ident = append_clip(draft, media["id"], position, include_audio=args.get("includeAudio", True),
                        source_start=media["start"] + offset, length=length)
    if "properties" in args:
        _properties(draft, ident, args["properties"])
    return ident


def _duplicate(draft, args, step):
    tracks = draft["tracks"]
    source_id = args.get("fromTrackId", _primary(draft)["id"])
    index = next((i for i, t in enumerate(tracks) if t["id"] == args.get("aboveTrackId", tracks[0]["id"])), None)
    source = next((t for t in tracks if t["id"] == source_id and not t.get("isTextTrack")), None)
    if source is None or index is None:
        raise ValueError("找不到指定轨道")
    start, end = args["startFrame"] * step, args["endFrameExclusive"] * step
    target = args.get("atFrame", args["startFrame"]) * step
    lane = _track()
    for item in source["placements"]:
        a, b = max(start, item["position"]), min(end, _end(item))
        if a >= b:
            continue
        clip = deepcopy(item["clip"])
        clip["id"] = _id()
        for field in ("audio", "embeddedAudio", "audioVideoLink"):
            clip.pop(field, None)
        kind = _source(draft, clip["mediaID"]).get("mediaKind", "video")
        slice_clip(clip, a - item["position"], b - a, still=kind != "video")
        lane["placements"].append({"position": target + a - start, "clip": clip})
    if not lane["placements"]:
        raise ValueError("该范围内没有画面片段")
    tracks.insert(index, lane)
    if "properties" in args:
        for item in lane["placements"]:
            _properties(draft, item["clip"]["id"], args["properties"])
    return {"clips": [_describe(lane, item, step) for item in lane["placements"]]}


def _trim(draft, item, leading, target):
    clip, pos = item["clip"], item["position"]
    start = clip["start"]
    if leading:
        media = _source(draft, clip["mediaID"])
        if media.get("mediaKind") not in ("image", "text", "aiPlaceholder"):
            start += source_offset(clip, target - pos)
        edit_clip(draft, clip["id"], target, start, _end(item) - target)
    else:
        edit_clip(draft, clip["id"], pos, start, target - pos)


def _roll(draft, track, right, target, step):
    i = track["placements"].index(right)
    left = track["placements"][i-1]
    if (i == 0 or (_end(left) + step - 1) // step * step != right["position"]
            or not left["position"] + step <= target <= _end(right) - step):
        raise ValueError("接缝两侧均需保留至少一帧")
    # Shorten before extending to avoid a transient overlap.
    edits = [(left, False), (right, True)]
    if target > right["position"]:
        edits.reverse()
    for item, leading in edits:
        _trim(draft, item, leading, target)


def _edit(draft, root, name, args):
    step = canvas(draft)["frameTicks"]
    if name in ("create_ai_segment", "update_ai_segment"):
        ident = segments.update(draft, **{k: v for k, v in args.items() if k in AI or k in SEGMENT})
        return segments.get(draft, ident)
    if name == "remove_ai_segment":
        segments.remove(draft, args["segmentId"])
        return {"removedId": args["segmentId"]}
    if name == "duplicate_video_range":
        return _duplicate(draft, args, step)
    if name == "import_media":
        return _media(_import(draft, root, args["path"]))
    if name == "add_text":
        ident = add_text(draft, args["text"], args.get("startFrame", 0) * step,
                         args["durationFrames"] * step if "durationFrames" in args else 3 * SCALE)
        if args.get("style"):
            _properties(draft, ident, {"text": args["style"]})
    elif name.startswith("add_"):
        ident = _insert(draft, root, name, args)
    else:
        ident = args["clipId"]
        track, item = _find(draft, ident)
        clip = item["clip"]
        if name == "remove_clip":
            remove_clip(draft, ident)
            return {"removedClipId": ident}
        if name == "split_clip":
            ident = split_clip(draft, ident, args["frame"] * step)
        elif name == "move_clip":
            edit_clip(draft, ident, args["startFrame"] * step, clip["start"], clip["duration"])
        elif name == "trim_clip":
            _trim(draft, item, args["edge"] == "leading", args["targetFrame"] * step)
        elif name == "roll_edit":
            _roll(draft, track, item, args["targetFrame"] * step, step)
        elif name == "set_clip_properties":
            _properties(draft, ident, args["properties"], args.get("frame", 0) * step)
        elif name in ("set_keyframe", "set_keyframe_curve"):
            keyframes.update(clip, _kind(track), args, step)
    return {"clipId": ident, "clip": _describe(*_find(draft, ident), canvas(draft)["frameTicks"])}


def _guide(root, skill):
    def read(relative):
        bundled = Path(__file__).resolve().parents[2] / "视觉生成技能"
        for folder in (root / "剪辑参考", bundled):
            file = (folder / relative).resolve()
            if file.is_relative_to(folder) and file.is_file() and file.stat().st_size <= 1024 * 1024:
                return str(file), file.read_text("utf-8")
        raise ValueError("找不到剪辑参考文件")

    path, content = read("AI剪辑参考手册.md")
    info = {"handbookPath": path, "handbook": content}
    if skill:
        path, content = read(Path(skill) / "SKILL.md")
        info["skill"] = {"name": skill, "path": path, "content": content}
    return info


def call(path: Path, name: str, args: dict, history=None):
    if name not in TOOLS:
        raise ValueError("未知工具")
    _check(args, TOOLS[name]["inputSchema"])
    if name == "search_tools":
        query = args.get("query", "").casefold()
        return {"names": [key for key, tool in TOOLS.items() if query in (key + tool["description"]).casefold()]}
    if name == "load_tools":
        names = list(dict.fromkeys(args["names"]))
        if set(names) - TOOLS.keys():
            raise ValueError("未知工具")
        return {"available": names, "tools": [TOOLS[n] for n in names]}
    project_id = str(uuid5(NAMESPACE_URL, path.as_uri())).upper()
    current = revision(path)
    if args.get("projectId", project_id) != project_id or args.get("expectedRevision", current) != current:
        raise ValueError("草稿或版本已变化，请重新调用 get_project")
    draft = load_draft(path)
    if revision(path) != current:
        raise ValueError("草稿已变化，请重新读取")
    result = {"projectId": project_id, "revision": current, "projectPath": str(path)}
    if name == "get_editing_guide":
        return {**result, **_guide(path.parent, args.get("skill"))}
    if name in READ:
        return {**result, **_read(draft, name, args)}
    if name == "undo":
        if not history or history[-1][0] != current:
            raise ValueError("本次会话没有可撤销的编辑，或草稿已被其他程序更新")
        draft = history[-1][1]
    elif history is not None:
        before = deepcopy(draft)
    if name == "batch_edit":
        edits = []
        for op in args["operations"]:
            tool, values = op["name"], op["arguments"]
            if tool not in EDIT or tool in ("batch_edit", "undo"):
                raise ValueError("不能在批次中调用该工具")
            _check(values, _object(*EDIT[tool][1:]))
            edits.append(_edit(draft, path.parent, tool, values))
        result["results"] = edits
    elif name != "undo":
        result.update(_edit(draft, path.parent, name, args))
    with locked(path):
        if revision(path) != current:
            raise ValueError("提交时草稿已变化，请重新调用 get_project")
        save_draft(draft, path)
        result["revision"] = revision(path)
        if name == "undo":
            history.pop()
        elif history is not None:
            if history and history[-1][0] != current:
                history.clear()
            history.append((result["revision"], before))
    return result


RESOURCE = {"uri": "okut://project", "name": "OKut", "mimeType": "application/json"}


def run(path: Path):
    path = path.resolve(strict=True)
    if path.name.lower() != "okut.json" or not path.is_file():
        raise ValueError("请指定已保存的 OKut.json")
    history = deque(maxlen=20)
    initialized = False
    version = None

    def send(ident, **data):
        print(json.dumps({"jsonrpc": "2.0", "id": ident, **data}), flush=True)

    for line in getattr(sys.stdin, "buffer", sys.stdin):
        try:
            request = json.loads(line)
        except (ValueError, RecursionError):
            send(None, error={"code": -32700, "message": "Parse error"})
            continue
        if not isinstance(request, dict) or request.get("jsonrpc") != "2.0" or not isinstance(request.get("method"), str):
            send(None, error={"code": -32600, "message": "Invalid request"})
            continue
        method = request["method"]
        if "id" not in request:
            if method == "notifications/initialized" and version:
                initialized = True
            continue
        ident = request["id"]
        params = request.get("params", {})
        try:
            if not isinstance(params, dict):
                raise ValueError("Invalid params")
            if method == "initialize":
                version = "2024-11-05" if params.get("protocolVersion") == "2024-11-05" else "2025-06-18"
                result = {"protocolVersion": version, "capabilities": {"tools": {}, "resources": {}},
                          "serverInfo": {"name": "OKut", "version": "2"},
                          "instructions": "Read get_project first. Use projectId and the latest revision as expectedRevision. "
                                          "Edits update the saved document. Linked audio/video edits stay synchronized."}
            elif method == "ping":
                result = {}
            elif not initialized:
                send(ident, error={"code": -32002, "message": "Server not initialized"})
                continue
            elif method == "tools/list":
                result = {"tools": list(TOOLS.values())}
            elif method == "tools/call":
                data = call(path, params["name"], params.get("arguments", {}), history)
                result = {"content": [{"type": "text", "text": json.dumps(data, ensure_ascii=False)}], "isError": False}
                if version != "2024-11-05":
                    result["structuredContent"] = data
            elif method == "resources/list":
                result = {"resources": [RESOURCE]}
            elif method == "resources/read" and params.get("uri") == RESOURCE["uri"]:
                result = {"contents": [{**RESOURCE, "text": json.dumps(call(path, "get_project", {}), ensure_ascii=False)}]}
            else:
                send(ident, error={"code": -32601, "message": "Method not found"})
                continue
        except (OSError, ValueError, TypeError, KeyError, IndexError, AttributeError, ArithmeticError, RecursionError) as exc:
            if method != "tools/call":
                send(ident, error={"code": -32602, "message": str(exc)})
                continue
            result = {"content": [{"type": "text", "text": str(exc)}], "isError": True}
        send(ident, result=result)
    return 0

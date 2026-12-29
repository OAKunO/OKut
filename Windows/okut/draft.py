"""The editable subset of OKutCore/Draft.swift. All times are integer ticks."""

import json
import os
from copy import deepcopy
from pathlib import Path
from tempfile import NamedTemporaryFile
from urllib.parse import unquote, urlsplit
from uuid import UUID, uuid4

SCALE = 60_000
# Qt sliders and scrollbars use signed 32-bit positions in ms and pixels.
_MAX_TICKS = 24 * 86_400 * SCALE
_STANDARD = {"width": 1920, "height": 1080, "frameTicks": 2000}
_FOLDERS = {"素材", "AI视频", "录屏", "复合片段", "录音"}


def _id():
    return str(uuid4()).upper()


def _track(**fields):
    return {"id": _id(), "isPrimary": False, "placements": [], **fields}


def new_draft() -> dict:
    return {"name": "未命名草稿", "media": [], "tracks": [_track(isPrimary=True)],
            "audioTracks": [], "hasAudioVideoLinks": True}


def canvas(draft):
    return draft.get("customCanvas") or draft.get("canvas") or _STANDARD.copy()


def placements(draft):
    for track in draft["tracks"] + draft["audioTracks"]:
        for item in track["placements"]:
            yield track, item


def _end(item):
    return item["position"] + item["clip"]["duration"]


def duration(draft) -> int:
    return max((_end(item) for _, item in placements(draft)), default=0)


def _require(valid, message="草稿格式错误"):
    if not valid:
        raise ValueError(message)


def _project_path(path):
    # Same relative paths as DraftStore.projectFile, excluding Windows separators and drives.
    parts = path.split("/")
    if len(parts) < 2 or any(not p or p.endswith((".", " ")) or
                             any(c in p for c in "\\:\0") for p in parts):
        return False
    if parts[0] in _FOLDERS:
        return True
    if len(parts) == 4 and parts[:2] == ["AI工作区", "生成素材"]:
        try:
            UUID(parts[2])
        except ValueError:
            return False
        return parts[3].lower() in {"画面." + ext for ext in ("mp4", "mov", "m4v", "webm", "mkv", "avi")}
    return False


def _file_path(media):
    url = urlsplit(media.get("url", ""))
    raw = unquote(url.path, errors="strict")
    _require(url.scheme == "file" and not (url.netloc or url.query or url.fragment)
             and raw.startswith("/") and not raw.startswith("//") and "\\" not in raw and "\0" not in raw,
             "仅支持本地素材文件")
    # Keep foreign absolute URLs intact so the user can relink them on this machine.
    windows = raw[2:4] == ":/" and raw[1] in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
    if windows != (os.name == "nt"):
        return None
    return Path(raw[1:] if windows else raw)


def media_path(media, root: Path) -> Path:
    if "projectPath" in media:
        relative = media["projectPath"]
        _require(_project_path(relative), "项目内的素材路径无效")
        root = root.resolve()
        path = (root / relative).resolve()
        _require(path.is_relative_to(root), "素材路径超出项目目录")
        return path
    path = _file_path(media)
    _require(path is not None, "素材来自其他系统，请重新链接")
    return path


def _validate_canvas(value):
    for key in ("width", "height", "frameTicks"):
        _require(type(value[key]) is int and 0 < value[key] <= 65_536, "画布尺寸或帧率无效")


def _validate_output(value):
    _require(all(2 <= value[k] <= 8192 for k in ("width", "height"))
             and SCALE // 120 <= value["frameTicks"] <= SCALE, "画布尺寸或帧率超出支持范围")


def _validate_range(position, length):
    _require(type(position) is int and type(length) is int and position >= 0 and length > 0
             and position + length <= _MAX_TICKS, "时间线位置或时长无效")


def _validate_source(media, start, length):
    _require(type(start) is int and type(length) is int and 0 < length <= _MAX_TICKS
             and -_MAX_TICKS <= media["start"] <= start <= _MAX_TICKS,
             "素材入点或时长无效")
    if media.get("mediaKind") not in ("image", "text", "aiPlaceholder"):
        _require(start + length <= media["start"] + media["duration"], "片段超出素材范围")


def _validate_clip(track, clip, media):
    kind = media.get("mediaKind", "video")
    if "sourceVideoTrackID" in track:
        _require(media["hasAudio"] and kind in ("audio", "video"))
    else:
        _require(kind != "audio" and (kind == "text") == bool(track.get("isTextTrack")))
    from .effects import validate_effects
    validate_effects(clip)
    _validate_source(media, clip["start"], clip.get("speed", {}).get("sourceDuration", clip["duration"]))
    if "audioVideoLink" in clip:
        UUID(clip["audioVideoLink"])
    if "soundOwnerID" in clip:
        UUID(clip["soundOwnerID"])
    if kind == "text":
        style = clip["textStyle"]
        _require(isinstance(style["content"], str) and isinstance(style["fontFamily"], str)
                 and type(style["shadow"]) is bool and type(style["fontSize"]) is int
                 and 6 <= style["fontSize"] <= 1000)
        if "placement" in style:
            pos = style["placement"]
            _require(all(type(pos[k]) in (float, int) and abs(pos[k]) <= 100_000 for k in ("x", "y", "scale"))
                     and 1 <= pos["scale"] <= 500)
        for key, maximum in (("boldAmount", 100), ("shadowAmount", 300)):
            amount = style.get(key, maximum)
            _require(type(amount) in (float, int) and 0 <= amount <= maximum)
        opacity = style.get("opacityAmount", 100)
        _require(type(opacity) in (float, int) and 0 <= opacity <= 100
                 and type(style.get("boldEnabled", False)) is bool)


def _validate(draft, root):
    seen = set()

    def unique(value):
        key = UUID(value)
        _require(key not in seen, "草稿中存在重复标识")
        seen.add(key)

    _require(isinstance(draft["name"], str) and isinstance(draft["media"], list))
    for key in ("canvas", "customCanvas"):
        if key in draft:
            _validate_canvas(draft[key])
    _validate_output(canvas(draft))
    sources = {}
    for media in draft["media"]:
        unique(media["id"])
        kind = media.get("mediaKind", "video")
        _require(kind in ("video", "audio", "image", "text", "aiPlaceholder"), "素材类型无效")
        _require(type(media["hasAudio"]) is bool and type(media["start"]) is int)
        if kind != "video":
            _require(media["hasAudio"] == (kind == "audio"))
        _validate_canvas(media["canvas"])
        _validate_source(media, media["start"], media["duration"])
        if "projectPath" in media:
            media_path(media, root)
        elif kind not in ("text", "aiPlaceholder"):
            _file_path(media)
        sources[media["id"]] = media
    _require(isinstance(draft.get("soundEffectIDs", []), list), "音效库无效")
    for ident in draft.get("soundEffectIDs", []):
        UUID(ident)
    _require(isinstance(draft["tracks"], list) and isinstance(draft["audioTracks"], list),
             "仅支持含独立音轨的 OKut 草稿")
    _require(sum(t["isPrimary"] is True for t in draft["tracks"]) == 1, "草稿需要一条主视频轨")
    video_ids = {t["id"] for t in draft["tracks"] if not t.get("isTextTrack")}
    for track in draft["tracks"]:
        _require("sourceVideoTrackID" not in track and not (track["isPrimary"] and track.get("isTextTrack")))
    for track in draft["audioTracks"]:
        _require(track["sourceVideoTrackID"] in video_ids and not track["isPrimary"])
    for track in draft["tracks"] + draft["audioTracks"]:
        unique(track["id"])
        _require(type(track["isPrimary"]) is bool and isinstance(track["placements"], list))
        end = 0
        for item in track["placements"]:
            _require(type(item["position"]) is int and item["position"] >= end, "轨道中有重叠或错序片段")
            clip = item["clip"]
            _validate_range(item["position"], clip["duration"])
            unique(clip["id"])
            _validate_clip(track, clip, sources[clip["mediaID"]])
            end = _end(item)
    from . import segments
    segments.validate(draft)


def load_draft(path: Path) -> dict:
    try:
        draft = json.loads(path.read_text(encoding="utf-8-sig"))
        _validate(draft, path.parent)
        # Keep absolute URLs in undo history, even across Save As.
        for media in draft["media"]:
            if "projectPath" in media:
                media["url"] = media_path(media, path.parent).as_uri()
                del media["projectPath"]
        return draft
    except (KeyError, TypeError, AttributeError, IndexError, RecursionError) as error:
        raise ValueError("草稿结构无效或版本不兼容") from error


def save_draft(draft, path: Path):
    root = path.parent.resolve()
    _validate(draft, root)
    payload = {**draft, "media": [m.copy() for m in draft["media"]]}
    if path.name == "OKut.json":
        for media in payload["media"]:
            if "url" in media:
                file = _file_path(media)
                if file and file.is_relative_to(root) and _project_path(file.relative_to(root).as_posix()):
                    media["projectPath"] = file.relative_to(root).as_posix()
                    del media["url"]
    temp = NamedTemporaryFile(mode="w", encoding="utf-8", dir=root, delete=False)
    try:
        with temp:
            json.dump(payload, temp, ensure_ascii=False, indent=2, allow_nan=False)
        Path(temp.name).replace(path)
    finally:
        Path(temp.name).unlink(missing_ok=True)


def add_media(draft, path: Path, info: dict) -> dict:
    media = {**info, "id": _id(), "start": 0, "url": path.absolute().as_uri()}
    media_path(media, path.parent)
    _validate_canvas(media["canvas"])
    _validate_source(media, 0, media["duration"])
    if media.get("mediaKind") != "audio" and "canvas" not in draft:
        size = media["canvas"].copy()
        if media.get("mediaKind") == "image":
            scale = min(1, 3840 / max(size["width"], size["height"]))
            for key in ("width", "height"):
                size[key] = max(2, int(size[key] * scale) // 2 * 2)
        size["frameTicks"] = max(SCALE // 120, size["frameTicks"])
        _validate_output(size)
        draft["canvas"] = size
    draft["media"].append(media)
    return media


def _primary(draft):
    return next(t for t in draft["tracks"] if t["isPrimary"])


def _free(track, position, length, ignore=None):
    return all(p is ignore or _end(p) <= position or p["position"] >= position + length
               for p in track["placements"])


def _insert(track, item):
    track["placements"].append(item)
    track["placements"].sort(key=lambda p: p["position"])


def _source(draft, media_id):
    media = next((m for m in draft["media"] if m["id"] == media_id), None)
    _require(media is not None, "找不到素材")
    return media


def append_clip(draft, media_id, position=None, *, include_audio=True, source_start=None, length=None) -> str:
    media = _source(draft, media_id)
    kind = media.get("mediaKind", "video")
    _require(kind != "text", "请用添加文本创建文字片段")
    start = media["start"] if source_start is None else source_start
    if length is None:
        length = media["duration"] + media["start"] - start
    _validate_source(media, start, length)
    video = _primary(draft)
    audio = draft["audioTracks"]
    if position is None:
        target = (audio[0] if audio else None) if kind == "audio" else video
        end = _end(target["placements"][-1]) if target and target["placements"] else 0
        step = canvas(draft)["frameTicks"]
        position = (end + step - 1) // step * step
    _validate_range(position, length)
    clip = {"id": _id(), "mediaID": media_id, "start": start, "duration": length}
    if kind != "audio":
        if not _free(video, position, length):
            video = _track()
            # Keep captions above inserted overlays.
            tracks = draft["tracks"]
            tracks.insert(next(i for i, t in enumerate(tracks) if not t.get("isTextTrack")), video)
        _insert(video, {"clip": clip, "position": position})
    if kind == "audio" or (media["hasAudio"] and include_audio):
        if kind != "audio":
            clip["audioVideoLink"] = clip["id"]
        lane = next((t for t in audio if t["sourceVideoTrackID"] == video["id"]
                     and _free(t, position, length)), None)
        if lane is None:
            lane = _track(sourceVideoTrackID=video["id"])
            audio.append(lane)
        sound = clip if kind == "audio" else {**clip, "id": _id()}
        _insert(lane, {"clip": sound, "position": position})
    return clip["id"]


def add_text(draft, text, position, duration) -> str:
    _require(text.strip(), "请填写文本")
    _validate_range(position, duration)
    size = canvas(draft)
    media = {"id": _id(), "start": 0, "duration": duration, "mediaKind": "text",
             "hasAudio": False, "canvas": size.copy()}
    draft["media"].append(media)
    # Match TextStyle.speechCaptionPreset at this resolution.
    style = {"content": text, "fontFamily": "", "shadow": True,
             "fontSize": max(6, min(1000, round(min(size["width"], size["height"]) * 155 / 2160))),
             "placement": {"x": 0, "y": size["height"] * 780 / 2160, "scale": 100}}
    clip = {"id": _id(), "mediaID": media["id"], "start": 0, "duration": duration, "textStyle": style}
    lane = draft["tracks"][0]
    if not lane.get("isTextTrack") or not _free(lane, position, duration):
        lane = _track(isTextTrack=True)
        draft["tracks"].insert(0, lane)
    _insert(lane, {"clip": clip, "position": position})
    return clip["id"]


def _linked(draft, clip_id):
    pair = next(((t, p) for t, p in placements(draft) if p["clip"]["id"] == clip_id), None)
    _require(pair is not None, "找不到片段")
    track, item = pair
    clip = item["clip"]
    result = [pair]
    if clip.get("audioVideoLink"):
        # Splits share the link. Only an aligned audio/video counterpart should follow.
        for other, candidate in placements(draft):
            if ("sourceVideoTrackID" in other) == ("sourceVideoTrackID" in track):
                continue
            keys = ("audioVideoLink", "mediaID", "start", "duration")
            if candidate["position"] == item["position"] and all(candidate["clip"].get(k) == clip[k] for k in keys):
                result.append((other, candidate))
    return result


def edit_clip(draft, clip_id, position, start, duration):
    group = _linked(draft, clip_id)
    _validate_range(position, duration)
    item = group[0][1]
    if (position != item["position"] and start == item["clip"]["start"]
            and duration == item["clip"]["duration"]):
        from .editing import move_group
        move_group(draft, {clip_id}, position - item["position"])
        return
    from .effects import slice_clip, timeline_offset
    _require(all(_free(t, position, duration, p) for t, p in group), "片段或关联音视频与同轨片段重叠")
    changes = []
    for track, item in group:
        clip = deepcopy(item["clip"])
        source = _source(draft, clip["mediaID"])
        offset = timeline_offset(clip, start - clip["start"])
        fade = clip.get("audio", {}).get("fadeOut")
        if fade and fade["end"] == clip["duration"]:
            shift = offset + duration - clip["duration"]
            fade.update(start=fade["start"] + shift, end=fade["end"] + shift)
        slice_clip(clip, offset, duration)
        clip["start"] = start
        _validate_clip(track, clip, source)
        changes.append(clip)
    for (track, item), clip in zip(group, changes):
        item["position"] = position
        item["clip"].update(clip)
        track["placements"].sort(key=lambda p: p["position"])


def split_clip(draft, clip_id, position) -> str:
    group = _linked(draft, clip_id)
    item = group[0][1]
    step = canvas(draft)["frameTicks"]
    position = (position + step // 2) // step * step
    offset = position - item["position"]
    _require(step <= offset <= item["clip"]["duration"] - step, "分割点两侧至少保留一帧")
    from .effects import slice_clip
    still = _source(draft, item["clip"]["mediaID"]).get("mediaKind") in ("image", "text", "aiPlaceholder")
    right_id = _id()
    for track, item in group:
        right = deepcopy(item)
        right["position"] = position
        right["clip"]["id"] = right_id if item["clip"]["id"] == clip_id else _id()
        if "sourceVideoTrackID" not in track:
            for lane in draft["audioTracks"]:
                for cue in lane["placements"]:
                    if cue["position"] >= position and cue["clip"].get("soundOwnerID") == item["clip"]["id"]:
                        cue["clip"]["soundOwnerID"] = right["clip"]["id"]
        slice_clip(right["clip"], offset, right["clip"]["duration"] - offset, still)
        slice_clip(item["clip"], 0, offset, still)
        _insert(track, right)
    return right_id


def remove_clip(draft, clip_id):
    group = _linked(draft, clip_id)
    owners = {p["clip"]["id"] for _, p in group}
    for track, item in group:
        track["placements"].remove(item)
    for track in draft["audioTracks"]:
        track["placements"] = [p for p in track["placements"] if p["clip"].get("soundOwnerID") not in owners]
    draft["tracks"] = [t for t in draft["tracks"] if t["isPrimary"] or t["placements"]]
    draft["audioTracks"] = [t for t in draft["audioTracks"] if t["placements"]]
    ids = {t["id"] for t in draft["tracks"]}
    for track in draft["audioTracks"]:
        if track["sourceVideoTrackID"] not in ids:
            track["sourceVideoTrackID"] = _primary(draft)["id"]
    used = {item["clip"]["mediaID"] for _, item in placements(draft)}
    draft["media"] = [m for m in draft["media"] if m.get("mediaKind") not in ("text", "aiPlaceholder") or m["id"] in used]
    for media in draft["media"]:
        if media["id"] not in used and media.pop("aiSegmentNumber", None):
            media["aiLibraryRole"] = "savedOutput"

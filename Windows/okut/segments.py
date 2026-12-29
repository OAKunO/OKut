"""AI segments are pending records until both inclusive frame bounds are known."""

from urllib.parse import unquote
from uuid import UUID

from .draft import _end, _free, _id, _insert, _primary, _track, _validate_range, canvas, placements, remove_clip


def validate(draft):
    pending = draft.get("aiVideoSegments", [])
    if not isinstance(pending, list):
        raise ValueError("AI 片段列表无效")
    ids = {UUID(p["clip"]["id"]) for _, p in placements(draft)}
    for segment in pending:
        ident = UUID(segment["id"])
        if ident in ids or type(segment["number"]) is not int or not 1 <= segment["number"] < 2**63:
            raise ValueError("AI 片段编号或标识无效")
        ids.add(ident)
        for field in ("startFrame", "endFrame"):
            if field in segment and (type(segment[field]) is not int or segment[field] < 0):
                raise ValueError("AI 片段帧号无效")
        if not all(isinstance(segment.get(k, ""), str) for k in ("title", "prompt")):
            raise ValueError("AI 片段说明无效")
    if any(type(m.get("aiSegmentNumber", 1)) is not int or not 1 <= m.get("aiSegmentNumber", 1) < 2**63
           for m in draft["media"]):
        raise ValueError("AI 片段编号无效")
    if any(m.get("aiVideoMode", "picture") not in ("picture", "greenScreen", "codexTask") for m in draft["media"]):
        raise ValueError("AI 片段模式无效")
    if any(not isinstance(p["clip"].get(k, ""), str) for _, p in placements(draft)
           for k in ("aiTitle", "aiPrompt")):
        raise ValueError("AI 片段文字无效")


def list_segments(draft):
    step = canvas(draft)["frameTicks"]
    sources = {m["id"]: m for m in draft["media"] if m.get("aiSegmentNumber")}
    rows = [dict(s) for s in draft.get("aiVideoSegments", [])]
    for track in draft["tracks"]:
        for item in track["placements"]:
            clip = item["clip"]
            media = sources.get(clip["mediaID"])
            if not media:
                continue
            last = (_end(item) - 1) // step
            first = min(last, (item["position"] + step - 1) // step)
            row = dict(id=clip["id"], number=media["aiSegmentNumber"], startFrame=first, endFrame=last)
            if clip.get("aiPrompt"):
                row["prompt"] = clip["aiPrompt"]
            if clip.get("aiTitle"):
                row["title"] = clip["aiTitle"]
            if media.get("url"):
                row.update(status="completed", resultPath=unquote(media["url"]).removeprefix("file://"))
                if media.get("aiVideoMode"):
                    row["mode"] = media["aiVideoMode"]
            rows.append(row)
    for row in rows:
        row["name"] = row.get("title") or f"AI片段{row['number']}"
        ready = row.get("prompt", "").strip() and "startFrame" in row and "endFrame" in row
        row.setdefault("status", "ready" if ready else "incomplete")
    return sorted(rows, key=lambda row: row["number"])


def get(draft, ident):
    for row in list_segments(draft):
        if row["id"] == ident:
            return row
    raise ValueError("找不到 AI 片段")


def remove(draft, segment_id):
    get(draft, segment_id)
    pending = draft.get("aiVideoSegments", [])
    if any(s["id"] == segment_id for s in pending):
        draft["aiVideoSegments"] = [s for s in pending if s["id"] != segment_id]
    else:
        remove_clip(draft, segment_id)


def update(draft, *, segmentId=None, startFrame=None, endFrame=None, title=None, prompt=None,
           clearStart=False, clearEnd=False):
    if (clearStart and startFrame is not None) or (clearEnd and endFrame is not None):
        raise ValueError("不能同时填写并清空同一个边界")
    previous = get(draft, segmentId) if segmentId else {}
    first = None if clearStart else startFrame if startFrame is not None else previous.get("startFrame")
    last = None if clearEnd else endFrame if endFrame is not None else previous.get("endFrame")
    step = canvas(draft)["frameTicks"]
    ident = segmentId or _id()
    number = previous.get("number") or 1 + max((s["number"] for s in list_segments(draft)), default=0)
    data = {"id": ident, "number": number}
    title = previous.get("title", "") if title is None else title
    prompt = previous.get("prompt", "") if prompt is None else prompt
    if title.strip():
        data["title"] = title.strip().splitlines()[0][:32]
    if prompt:
        data["prompt"] = prompt
    ai = {m["id"] for m in draft["media"] if m.get("aiSegmentNumber")}
    limit = max((_end(p) for _, p in placements(draft) if p["clip"]["mediaID"] not in ai), default=0)
    for field, value in (("startFrame", first), ("endFrame", last)):
        if value is not None:
            if type(value) is not int or value < 0 or (limit and value * step >= limit):
                raise ValueError("帧号超出时间线范围")
            _validate_range(value * step, step)
            data[field] = value
    if first is not None and last is not None and last < first:
        raise ValueError("结束帧不能早于开始帧")
    old = next((p["clip"] for _, p in placements(draft) if p["clip"]["id"] == ident), None)
    if old and (first, last) == (previous["startFrame"], previous["endFrame"]):
        clip = old
    else:
        if previous.get("status") == "completed":
            raise ValueError("请先通过时间线移动或裁切已生成的视频")
        if segmentId:
            remove(draft, ident)
        if first is None or last is None:
            draft.setdefault("aiVideoSegments", []).append(data)
            return ident
        start, length = first * step, (last + 1 - first) * step
        asset = dict(id=_id(), mediaKind="aiPlaceholder", aiSegmentNumber=number, start=0,
                     duration=length, canvas=canvas(draft).copy(), hasAudio=False)
        draft["media"].append(asset)
        clip = {**(old or {}), "id": ident, "mediaID": asset["id"], "duration": length, "start": 0}
        tracks = draft["tracks"]
        primary = tracks.index(_primary(draft))
        above = [t for t in tracks[:primary] if not t.get("isTextTrack")]
        lane = next((t for t in reversed(above) if _free(t, start, length)), None)
        if lane is None:
            lane = _track()
            tracks.insert(tracks.index(above[0]) if above else primary, lane)
        _insert(lane, {"position": start, "clip": clip})
    for key, field in (("title", "aiTitle"), ("prompt", "aiPrompt")):
        if key in data:
            clip[field] = data[key]
        else:
            clip.pop(field, None)
    return ident

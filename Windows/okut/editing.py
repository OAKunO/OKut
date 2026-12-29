"""Multi-clip operations. Editor.change commits each operation as one undo step."""

from copy import deepcopy

from PySide6.QtGui import QKeySequence

from . import draft as model
from .draft import _end, _free, _id, _linked, _primary, _track, canvas, placements


def split(draft, selection, ticks):
    step = canvas(draft)["frameTicks"]
    cut = (ticks + step // 2) // step * step
    candidates = [p for _, p in placements(draft) if p["position"] + step <= cut <= _end(p) - step]
    ids = selection if isinstance(selection, set) else {selection}
    chosen = [p for p in candidates if p["clip"]["id"] in ids] or candidates
    if not chosen:
        raise ValueError("请将播放头放在片段内，切点两侧至少各留一帧。")
    first = None
    for item in chosen:
        if _end(item) > cut:  # A linked clip may already have been split.
            right = model.split_clip(draft, item["clip"]["id"], cut)
            first = first or right
    return first


def remove(draft, ids):
    for ident in ids:
        if any(p["clip"]["id"] == ident for _, p in placements(draft)):
            model.remove_clip(draft, ident)


def linked_ids(draft, ids):
    selected = {p["clip"]["id"] for ident in ids for _, p in _linked(draft, ident)}
    return selected | {p["clip"]["id"] for _, p in placements(draft)
                       if p["clip"].get("soundOwnerID") in selected}


def move_group(draft, ids, delta):
    selected = linked_ids(draft, ids)
    changes = []
    # Check the final layout first. Adjacent clips can move into each other's old positions.
    for track in draft["tracks"] + draft["audioTracks"]:
        layout = []
        for item in track["placements"]:
            pos = item["position"] + (delta if item["clip"]["id"] in selected else 0)
            model._validate_range(pos, item["clip"]["duration"])
            layout.append((pos, item))
        layout.sort(key=lambda entry: entry[0])
        end = 0
        for pos, item in layout:
            if pos < end:
                raise ValueError("片段或关联音视频与同轨片段重叠")
            end = pos + item["clip"]["duration"]
        changes.append((track, layout))
    for track, layout in changes:
        for pos, item in layout:
            item["position"] = pos
        track["placements"] = [item for _, item in layout]


def toggle_link(draft, ident):
    group = _linked(draft, ident)
    track, item = group[0]
    clip = item["clip"]
    draft["hasAudioVideoLinks"] = True
    if len(group) > 1:
        for _, part in group:
            part["clip"].pop("audioVideoLink", None)
        return
    if clip.pop("embeddedAudio", False):
        sound = {k: clip[k] for k in ("mediaID", "start", "duration")}
        for key in ("audio", "pitchFollowsSpeed", "speed"):
            if key in clip:
                sound[key] = deepcopy(clip[key])
        clip.pop("audio", None)
        lane = _track(sourceVideoTrackID=track["id"], placements=[
            {"position": item["position"], "clip": {**sound, "id": _id()}}
        ])
        draft["audioTracks"].append(lane)
        return
    matches = [p for t, p in placements(draft)
               if ("sourceVideoTrackID" in t) != ("sourceVideoTrackID" in track)
               and p["position"] == item["position"] and not p["clip"].get("audioVideoLink")
               and all(clip.get(k) == p["clip"].get(k) for k in ("mediaID", "start", "duration", "speed"))]
    if len(matches) != 1:
        raise ValueError("请将同一素材的音视频片段对齐，确保入点、时长和速度一致。")
    matches[0]["clip"]["audioVideoLink"] = clip["audioVideoLink"] = _id()


def close_gaps(draft):
    step, target = canvas(draft)["frameTicks"], 0
    for item in list(_primary(draft)["placements"]):
        clip = item["clip"]
        if target < item["position"]:
            model.edit_clip(draft, clip["id"], target, clip["start"], clip["duration"])
        target = (_end(item) + step - 1) // step * step


def copy_clips(draft, ids):
    if not ids:
        raise ValueError("请先选择片段。")
    selected = linked_ids(draft, ids)
    tracks, media = [], set()
    for track in draft["tracks"] + draft["audioTracks"]:
        items = [p for p in track["placements"] if p["clip"]["id"] in selected]
        if items:
            tracks.append({**track, "placements": items})
            media.update(p["clip"]["mediaID"] for p in items)
    # TimelineClipboard stores the original positions, including gaps.
    return deepcopy({"tracks": tracks, "media": [m for m in draft["media"] if m["id"] in media]})


def _source(contents, spec, root):
    """Validate even nested TimelineClipboard data before bringing it into the document."""
    try:
        data = deepcopy(contents)
        source = model.new_draft()
        source["customCanvas"] = spec
        source["media"] = data["media"]
        source["tracks"] = [t for t in data["tracks"] if "sourceVideoTrackID" not in t]
        source["audioTracks"] = [t for t in data["tracks"] if "sourceVideoTrackID" in t]
        if not any(t["isPrimary"] for t in source["tracks"]):
            source["tracks"].append(_track(isPrimary=True))
        ids = {t["id"] for t in source["tracks"] if not t.get("isTextTrack")}
        for track in source["audioTracks"]:
            if track["sourceVideoTrackID"] not in ids:
                track["sourceVideoTrackID"] = _primary(source)["id"]
        model._validate(source, root)
        for media in source["media"]:
            if "projectPath" in media:
                media["url"] = model.media_path(media, root).as_uri()
                del media["projectPath"]
        start = min(p["position"] for _, p in placements(source))
        for _, item in placements(source):
            item["position"] -= start
        return source, start
    except (ValueError, KeyError, TypeError, AttributeError, IndexError, RecursionError) as exc:
        raise ValueError("复合片段或剪贴板中的轨道数据无效。") from exc


def paste(draft, contents, position, root):
    if not contents:
        raise ValueError("请先复制片段。")
    source, _ = _source(contents, canvas(draft), root)
    media = {m["id"]: m for m in draft["media"]}
    for asset in source["media"]:
        if media.get(asset["id"], asset) != asset:
            raise ValueError("目标草稿中的素材已被替换，请重新复制。")
        if asset["id"] not in media:
            draft["media"].append(asset)
    existing = {t["id"]: t for t in draft["tracks"] + draft["audioTracks"]}
    mapping, links, first = {}, {}, None
    clip_ids = {p["clip"]["id"]: _id() for _, p in placements(source)}
    lanes = [t for t in source["tracks"] + source["audioTracks"] if t["placements"]]
    # Reuse free lanes without reversing the stack or inserting into occupied clips.
    rank = 0
    for lane in lanes:
        target = existing.get(lane["id"], _primary(draft) if lane["isPrimary"] else None)
        if target and any(not _free(target, p["position"] + position, p["clip"]["duration"])
                          for p in lane["placements"]):
            target = None
        if "sourceVideoTrackID" in lane:
            video = mapping.get(lane["sourceVideoTrackID"], _primary(draft)["id"])
            if not target or target.get("sourceVideoTrackID") != video:
                target = _track(sourceVideoTrackID=video)
                draft["audioTracks"].append(target)
        else:
            if not target or target not in draft["tracks"][rank:]:
                target = _track(isTextTrack=True) if lane.get("isTextTrack") else _track()
                draft["tracks"].insert(rank, target)
            rank = draft["tracks"].index(target) + 1
        mapping[lane["id"]] = target["id"]
        for item in lane["placements"]:
            clip = item["clip"]
            item["position"] += position
            clip["id"] = clip_ids[clip["id"]]
            owner = clip.pop("soundOwnerID", None)
            if owner in clip_ids:
                clip["soundOwnerID"] = clip_ids[owner]
            if "audioVideoLink" in clip:
                clip["audioVideoLink"] = links.setdefault(clip["audioVideoLink"], _id())
            model._insert(target, item)
            first = first or clip["id"]
    model._validate(draft, root)
    return first


def _compound(draft, editor, ids):
    from .preview import render_movie
    from .render import probe

    contents = copy_clips(draft, ids)
    source, start = _source(contents, canvas(draft), editor.root)
    visuals = [t for t in source["tracks"] if t["placements"]]
    if not visuals:
        raise ValueError("复合片段至少需要一个画面或文字片段。")
    folder = (editor.root / "复合片段").resolve()
    if not folder.is_relative_to(editor.root.resolve()):
        raise ValueError("复合片段目录超出了项目范围。")
    folder.mkdir(exist_ok=True)
    output = folder / f"复合片段 {_id()[:8]}.mp4"
    if not render_movie(editor, source, editor.root, output):
        return
    info = probe(output)
    info.update(duration=model.duration(source), canvas=canvas(draft))
    top = next(i for i, t in enumerate(draft["tracks"]) if t["id"] == visuals[0]["id"])
    remove(draft, ids)
    asset = model.add_media(draft, output, info)
    asset["compoundContents"] = contents
    ident = model.append_clip(draft, asset["id"], start, include_audio=False)
    lane, item = _linked(draft, ident)[0]
    if asset["hasAudio"]:
        item["clip"]["embeddedAudio"] = True
    if draft["tracks"].index(lane) != top:
        lane["placements"].remove(item)
        if not lane["isPrimary"] and not lane["placements"]:
            draft["tracks"].remove(lane)
        draft["tracks"].insert(top, _track(placements=[item]))
    return ident


def unpack(draft, ident, root):
    _, item = _linked(draft, ident)[0]
    clip = item["clip"]
    media = model._source(draft, clip["mediaID"])
    if not media.get("compoundContents"):
        raise ValueError("请选择复合片段。")
    if (clip["start"] != media["start"] or clip["duration"] != media["duration"]
            or any(k in clip for k in ("videoAdjustments", "speed", "audio"))):
        raise ValueError("请先还原复合片段的裁切、速度和效果，再拆分原始图层。")
    model.remove_clip(draft, ident)
    return paste(draft, media["compoundContents"], item["position"], root)


def attach(editor):
    editor.edit_menu = menu = editor.menuBar().addMenu("编辑")
    timeline = editor.timeline
    timeline.moved.connect(lambda ids, delta: editor.change(move_group, ids, delta))
    clipboard = None

    def copy():
        nonlocal clipboard
        try:
            clipboard = copy_clips(editor.draft, timeline.selection)
            editor.statusBar().showMessage("已复制选中的片段和关联音视频", 2500)
        except ValueError as exc:
            editor.warning(exc)

    def make_compound():
        if editor.path or editor.save():
            editor.change(_compound, editor, timeline.selection)

    menu.addAction("复制片段", copy, QKeySequence("Ctrl+C"))
    menu.addAction("粘贴到播放头", lambda: editor.change(paste, clipboard, editor.snap(), editor.root),
                   QKeySequence("Ctrl+V"))
    menu.addAction("分离或关联音视频", lambda: editor.change(toggle_link, editor.selected))
    menu.addAction("合拢主轨空白", lambda: editor.change(close_gaps))
    menu.addSeparator()
    menu.addAction("生成复合片段", make_compound)
    menu.addAction("拆分复合片段", lambda: editor.change(unpack, editor.selected, editor.root))
    menu.addSeparator()
    magnet = menu.addAction("吸附到播放头和剪点")
    magnet.setCheckable(True)
    magnet.toggled.connect(lambda checked: setattr(timeline, "snapping", checked))
    magnet.setChecked(True)

"""Editable project handoff, using the same formats as OKutCore/EditingProjectExport."""

import json
import math
import shutil
import time
from fractions import Fraction
from pathlib import Path
from tempfile import TemporaryDirectory
from xml.etree import ElementTree as ET

from PySide6.QtWidgets import QFileDialog, QMessageBox

from .draft import SCALE, _id, canvas, duration, media_path
from .effects import audio_level, channel, sample, sample_times, time_map
from .render import render_command
from .worker import run


def _bake(clip):
    picture = clip.get("videoAdjustments", {})
    corners = picture.get("corners", {})
    return (any(picture.get(k) for k in ("color", "perspective", "mask", "blur"))
            or picture.get("chromaKey", {}).get("enabled")
            or corners.get("keys") or any(corners.get("base", {}).values()))


def _tracks(draft):
    media = {m["id"]: m for m in draft["media"]}
    picture, audio = [], []
    for lane in reversed(draft["tracks"]):
        items = [p for p in lane["placements"] if media[p["clip"]["mediaID"]].get("mediaKind") != "aiPlaceholder"]
        if items:
            picture.append(("text" if lane.get("isTextTrack") else "video", items))
    for lane in draft["audioTracks"] + draft["tracks"]:
        items = [p for p in lane["placements"] if "sourceVideoTrackID" in lane or p["clip"].get("embeddedAudio")]
        if items:
            audio.append(("audio", items))
    if not picture and not audio:
        raise ValueError("请先向时间线添加可交接的片段。")
    return picture + audio


def _properties(clip, audio, start, end):
    """Linearize curved controls at the same sample times used for preview."""
    sound = clip.get("audio", {})
    picture = clip.get("videoAdjustments", {})
    style = clip.get("textStyle", {})
    pos = style.get("placement", {})
    keys = ("width", "height", "rotation", "position", "opacity")
    props = [sound.get("volume", channel(1))] if audio else [picture[k] for k in keys if k in picture]
    times = set(sample_times(props, clip["duration"]))
    if audio:
        for name in ("fadeIn", "fadeOut"):
            if name in sound:
                a, b = sound[name]["start"], sound[name]["end"]
                times.update(a + (b-a)*i//16 for i in range(17))
    result = {}
    for tick in sorted({start, end} | {t for t in times if start < t < end}):
        if audio:
            result[tick] = {"volume": audio_level(clip, tick)}
        else:
            values = {k: sample(picture[k], tick) for k in keys if k in picture}
            point = values.get("position", pos)
            scale = pos.get("scale", 100)
            result[tick] = {"x": point.get("x", 0), "y": -point.get("y", 0),
                            "sx": values.get("width", scale)/100, "sy": values.get("height", scale)/100,
                            "alpha": values.get("opacity", style.get("opacityAmount", 100))/100,
                            "rotation": values.get("rotation", 0)}
    return result


def _time(ticks):
    value = Fraction(round(ticks), SCALE)
    return f"{value.numerator}/{value.denominator}s"


def _fcpxml(draft, tracks, files, output):
    spec = canvas(draft)
    root = ET.Element("fcpxml", version="1.9")
    node = ET.SubElement
    resources = node(root, "resources")
    formats = {}

    def format_id(size):
        key = size["width"], size["height"], size["frameTicks"]
        if key not in formats:
            formats[key] = f"format{len(formats)+1}"
            node(resources, "format", id=formats[key], width=str(key[0]), height=str(key[1]),
                 frameDuration=_time(key[2]), colorSpace="1-1-1 (Rec. 709)")
        return formats[key]

    event = node(node(root, "library"), "event", name=draft["name"])
    project = node(event, "project", name=draft["name"])
    sequence = node(project, "sequence", format=format_id(spec), duration=_time(duration(draft)),
                    tcStart=_time(0), tcFormat="NDF", audioRate="48k")
    spine = node(sequence, "spine")
    for key, media in files.items():
        kind = media.get("mediaKind", "video")
        asset = node(resources, "asset", id="a" + key, name=media["name"], start=_time(media["start"]),
                     duration=_time(0 if kind == "image" else media["duration"]),
                     hasVideo=str(int(kind != "audio")), hasAudio=str(int(media["hasAudio"])))
        if kind != "audio":
            asset.set("format", format_id(media["canvas"]))
        node(asset, "media-rep", kind="original-media", src=media["file"].as_uri())
        if media.get("original"):
            node(event, "asset-clip", name=media["name"] + "（原素材）", ref="a" + key,
                 start=_time(media["start"]), duration=_time(media["duration"]))
    if any(kind == "text" for kind, _ in tracks):
        node(resources, "effect", id="title", name="Basic Title",
             uid=".../Titles.localized/Bumper:Opener.localized/Basic Title.localized/Basic Title.moti")

    def make(parent, kind, clip, offset, lane):
        audio = kind == "audio"
        style = clip.get("textStyle")
        media = files.get(clip["mediaID"])
        start = 0 if style or media.get("mediaKind") == "image" else clip["start"]
        name = style["content"][:80] if style else clip.get("aiTitle") or Path(media["name"]).stem
        element = node(parent, "title" if style else "clip", name=name, duration=_time(clip["duration"]),
                       offset=_time(offset), start=_time(start))
        if lane:
            element.set("lane", str(lane))
        if style:
            element.set("ref", "title")
            ref = "ts" + clip["id"]
            node(node(element, "text"), "text-style", ref=ref).text = style["content"]
            text = node(node(element, "text-style-def", id=ref), "text-style",
                        font=style["fontFamily"] or "Microsoft YaHei", fontSize=str(style["fontSize"]),
                        alignment="center", fontColor="1 1 1 1")
            if style.get("boldEnabled"):
                text.set("bold", "1")
            if style["shadow"]:
                text.attrib.update(shadowColor="0 0 0 0.75", shadowOffset="2 -2")
        if "speed" in clip:
            mapping = node(element, "timeMap", preservesPitch="0" if clip.get("pitchFollowsSpeed") else "1")
            if start > 0:
                node(mapping, "timept", time=_time(0), value=_time(0), interp="linear")
            for src, dest in time_map(clip):
                node(mapping, "timept", time=_time(start+dest), value=_time(start+src), interp="linear")
        points = _properties(clip, audio, 0, clip["duration"])

        def adjust(target, name, convert):
            values = {t: convert(p) for t, p in points.items()}
            target.set(name, values[0])
            if len(set(values.values())) > 1:
                keys = node(node(target, "param", name=name, value=values[0]), "keyframeAnimation")
                for tick, value in values.items():
                    node(keys, "keyframe", time=_time(start+tick), value=value, curve="linear")

        if audio and "audio" in clip:
            adjust(node(element, "adjust-volume"), "amount",
                   lambda p: f"{20 * math.log10(max(.00001585, p['volume'])):.8g}dB")
        if not audio and (style or clip.get("videoAdjustments")):
            transform = node(element, "adjust-transform")
            factor = 100/spec["height"]
            adjust(transform, "position", lambda p: f"{p['x'] * factor} {p['y'] * factor}")
            adjust(transform, "scale", lambda p: f"{p['sx']} {p['sy']}")
            adjust(transform, "rotation", lambda p: str(-p["rotation"]))
            if any(p["alpha"] != 1 for p in points.values()):
                adjust(node(element, "adjust-blend"), "amount", lambda p: str(p["alpha"]))
        if media:
            source = _time(media["start"])
            length = clip["duration"] if media.get("mediaKind") == "image" else media["duration"]
            node(element, kind, ref="a" + media["id"], offset=source, start=source, duration=_time(length))
        return element, start

    # Connected offsets are relative to the source clock of their storyline parent.
    anchors, cursor = [], 0
    base = tracks[0][1] if tracks[0][0] != "audio" else []
    for item in [*base, None]:
        pos = item["position"] if item else duration(draft)
        if pos > cursor:
            gap = node(spine, "gap", name="Gap", start=_time(0), offset=_time(cursor), duration=_time(pos-cursor))
            anchors.append((cursor, gap, 0))
        if item:
            anchors.append((pos, *make(spine, tracks[0][0], item["clip"], pos, 0)))
            cursor = pos + item["clip"]["duration"]
    sound_lane = 0
    for i, (kind, items) in enumerate(tracks):
        if items is base:
            continue
        if kind == "audio":
            sound_lane -= 1
        index = 0
        for item in items:
            pos = item["position"]
            while index + 1 < len(anchors) and anchors[index+1][0] <= pos:
                index += 1
            offset, parent, local = anchors[index]
            make(parent, kind, item["clip"], local + pos - offset, sound_lane or i)
    ET.indent(root)
    output.write_bytes(b'<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE fcpxml>\n' + ET.tostring(root, encoding="utf-8"))


def _micros(ticks):
    return round(ticks * 1_000_000 / SCALE)


def _range(a, b):
    return {"start": _micros(a), "duration": _micros(b) - _micros(a)}


def _jianying(draft, tracks, files, output, target):
    now, project_id = time.time_ns() // 1000, _id()
    spec = canvas(draft)
    w, h = spec["width"], spec["height"]
    imports, tasks, layers = {}, [], []
    materials = {"videos": [], "audios": [], "texts": [], "speeds": []}
    ids = {}

    def file_material(key, audio):
        if (key, audio) in ids:
            return ids[key, audio]
        media = files[key]
        kind, size = media.get("mediaKind", "video"), media["canvas"]
        kind = {"image": "photo", "audio": "music"}.get(kind, "video")
        local = media["file"].stem
        path = "./Resources/local/" + media["file"].name
        empty = {"start": -1, "duration": -1}
        imports[local] = dict(id=local, file_Path=path, extra_info=media["name"], metetype=kind, type=0,
                              duration=_micros(media["duration"]), width=size["width"], height=size["height"],
                              import_time=now//1000000, create_time=now//1000000,
                              roughcut_time_range=empty, sub_time_range=empty)
        entry = dict(id=_id(), local_material_id=local, path=path, name=media["name"], material_name=media["name"],
                     duration=_micros(media["start"] + media["duration"]))
        if audio:
            entry.update(type="extract_music" if kind == "video" else "music", category_name="local")
            materials["audios"].append(entry)
        else:
            crop = {corner + "_" + axis: int(edge in corner) for corner in
                    ("upper_left", "upper_right", "lower_left", "lower_right") for axis, edge in (("x", "right"), ("y", "lower"))}
            entry.update(type=kind, has_audio=media["hasAudio"], width=size["width"], height=size["height"],
                         crop=crop, crop_scale=1, crop_ratio="free")
            materials["videos"].append(entry)
        ids[key, audio] = entry["id"]
        return entry["id"]

    def title(style, task):
        size, content = style["fontSize"] * 100 / h, style["content"]
        run = dict(range=[0, len(content.encode("utf-16-le"))//2], size=size, bold=style.get("boldEnabled", False),
                   fill=dict(alpha=1, content=dict(render_type="solid", solid=dict(color=[1, 1, 1]))))
        entry = dict(id=_id(), type="text", content=json.dumps(dict(text=content, styles=[run]), ensure_ascii=False),
                     alignment=1, font_size=size, font_name=style["fontFamily"], text_color="#FFFFFF", text_alpha=1,
                     line_spacing=0, letter_spacing=0, has_shadow=style["shadow"], shadow_color="#000000",
                     shadow_alpha=style.get("shadowAmount", 300)/300, shadow_distance=3)
        if task and style.get("captionTiming"):
            entry.update(type="subtitle", recognize_task_id=task, group_id=task, recognize_text=content, add_type=1)
        materials["texts"].append(entry)
        return entry["id"]

    for key, media in files.items():
        if media.get("original"):
            file_material(key, False)
    for layer, (kind, items) in enumerate(tracks):
        segments, task = [], None
        audio = kind == "audio"
        if kind == "text" and any(p["clip"]["textStyle"].get("captionTiming") for p in items):
            task = _id()
            tasks.append(dict(id=task, type=10, language="zh", content="", is_local_asr=False))
        for item in items:
            clip, pos = item["clip"], item["position"]
            key = clip["mediaID"]
            ref = title(clip["textStyle"], task) if kind == "text" else file_material(key, audio)
            times = time_map(clip)
            for (a, t), (b, u) in zip(times, times[1:]):
                speed = (b-a)/(u-t)
                speed_id = _id()
                materials["speeds"].append(dict(id=speed_id, type="speed", mode=0, speed=speed, curve_speed=None))
                start = 0 if files.get(key, {}).get("mediaKind") == "image" else clip["start"] + a
                points = _properties(clip, audio, t, u)
                values = {}
                for tick, point in points.items():
                    if not audio:
                        point.update(x=point["x"]*2/w, y=point["y"]*2/h)
                    for prop, value in point.items():
                        values.setdefault(prop, []).append((tick, value))
                names = dict(x="PositionX", y="PositionY", sx="ScaleX", sy="ScaleY",
                             rotation="Rotation", alpha="Alpha", volume="Volume")
                animations = []
                for prop, samples in values.items():
                    if len({v for _, v in samples}) > 1:
                        keys = [dict(id=_id(), curveType="Line", time_offset=_micros(tick-t), values=[v], graphID="",
                                     left_control=dict(x=0, y=0), right_control=dict(x=0, y=0)) for tick, v in samples]
                        animations.append(dict(id=_id(), property_type="KFType"+names[prop], material_id="", keyframe_list=keys))
                p = points[t]
                geometry = None if audio else dict(alpha=p["alpha"], rotation=p["rotation"],
                    flip=dict(horizontal=False, vertical=False), scale=dict(x=p["sx"], y=p["sy"]),
                    transform=dict(x=p["x"], y=p["y"]))
                segments.append(dict(id=_id(), material_id=ref, extra_material_refs=[speed_id],
                    target_timerange=_range(pos+t, pos+u), source_timerange=None if kind == "text" else _range(start, start+b-a),
                    render_index=layer, track_render_index=layer, common_keyframes=animations, keyframe_refs=[],
                    speed=speed, volume=p.get("volume", 0), visible=True, reverse=False, enable_adjust=True,
                    is_tone_modify=clip.get("pitchFollowsSpeed", False), clip=geometry, uniform_scale={"on": False, "value": 1.0}))
        layers.append(dict(id=_id(), type=kind, attribute=0, flag=int(bool(task)), name="", is_default_name=True,
                           segments=segments))
    platform = dict(app_id=3704, app_source="lv", os="windows", app_version="5.9.0")
    length = _micros(duration(draft))
    document = dict(id=project_id, name=draft["name"], version=360000, new_version="110.0.0", duration=length,
                    fps=SCALE/spec["frameTicks"], tracks=layers, materials=materials, platform=platform,
                    config=dict(maintrack_adsorb=False, video_mute=False, subtitle_taskinfo=tasks), color_space=0,
                    canvas_config=dict(ratio="original", width=w, height=h), free_render_index_mode_on=True,
                    render_index_track_mode_on=True, keyframes={}, relationships=[], last_modified_platform=platform,
                    create_time=now, update_time=now)
    meta = dict(draft_id=project_id, draft_name=target.name, draft_fold_path=str(target),
                draft_root_path=str(target.parent), draft_materials=[dict(type=0, value=list(imports.values()))],
                draft_cover="", tm_duration=length, tm_draft_create=now, tm_draft_modified=now, tm_draft_removed=0,
                draft_type="", draft_is_invisible=False)
    for name in ("draft_content", "draft_info", "draft_meta_info"):
        content = meta if name == "draft_meta_info" else document
        (output / f"{name}.json").write_text(json.dumps(content, ensure_ascii=False, allow_nan=False), encoding="utf-8")


def _write(parent, draft, root, target, format, bake):
    """Only publish complete projects. The JSON and XML always refer to final media paths."""
    xml = format == "fcpxml"
    if not xml and target.exists():
        raise ValueError("请选择新文件夹名，不能覆盖已有剪映草稿。")
    tracks = _tracks(draft)
    library = {m["id"]: m for m in draft["media"]}
    files, copies = {}, {}
    with TemporaryDirectory(dir=target.parent) as folder:
        staging = Path(folder)
        output = staging / "project"
        assets = staging / "assets" if xml else output / "Resources" / "local"
        final = target.with_name(target.stem + " 素材-" + _id()[:8]) if xml else target / "Resources" / "local"
        assets.mkdir(parents=True)
        for kind, items in tracks:
            if kind == "text":
                continue
            for index, item in enumerate(items):
                clip = item["clip"]
                key = clip["mediaID"]
                media = library[key]
                if key not in files:
                    path = media_path(media, root).resolve()
                    if not path.is_file():
                        raise ValueError(f"找不到素材「{path.name}」，请先重新链接。")
                    if path not in copies:
                        relative = Path("原始素材", key, path.name) if xml else Path(_id() + path.suffix)
                        (assets / relative).parent.mkdir(parents=True, exist_ok=True)
                        shutil.copyfile(path, assets / relative)
                        copies[path] = final / relative
                    files[key] = {**media, "name": path.name, "file": copies[path]}
                if not (bake and kind == "video" and _bake(clip)):
                    continue
                files[key]["original"] = True
                layer = {**draft, "tracks": [{"placements": [{"clip": clip, "position": 0}]}], "audioTracks": []}
                new_id = _id()
                relative = Path("效果片段" if xml else ".", new_id + ".mov")
                (assets / relative).parent.mkdir(exist_ok=True)
                command = render_command(layer, root, assets / relative, staging, alpha=True)
                if run(parent, command, staging, "正在渲染 ProRes 4444 效果片段…") is None:
                    return False
                files[new_id] = dict(id=new_id, name=Path(files[key]["name"]).stem + "（效果）.mov", file=final / relative,
                                     start=0, duration=clip["duration"], hasAudio=False, canvas=canvas(draft))
                rendered = dict(id=clip["id"], mediaID=new_id, start=0, duration=clip["duration"])
                items[index] = dict(position=item["position"], clip=rendered)
        if xml:
            _fcpxml(draft, tracks, files, output)
            if files:
                assets.rename(final)
            try:
                output.replace(target)
            except OSError:
                if files:
                    shutil.rmtree(final)
                raise
        else:
            _jianying(draft, tracks, files, output, target)
            output.rename(target)
    return True


def export_project(parent, draft, root, format):
    xml = format == "fcpxml"
    if xml:
        path, _ = QFileDialog.getSaveFileName(parent, "导出 DaVinci Resolve 工程", str(root / "OKut.fcpxml"),
                                               "FCPXML (*.fcpxml)")
    else:
        path, _ = QFileDialog.getSaveFileName(parent, "选择剪映草稿新文件夹", str(root / "OKut（剪映）"))
    if not path:
        return
    target = Path(path)
    if xml and target.suffix.lower() != ".fcpxml":
        raise ValueError("请选择 .fcpxml 文件。")
    bake = False
    if any(_bake(item["clip"]) for t in draft["tracks"] for item in t["placements"]):
        answer = QMessageBox.question(parent, "保留画面效果", "将调色、蒙版等效果渲染为透明 ProRes 4444 图层？"
            "原始素材会一同导出。选「否」可保留基础变换，略过复杂效果。",
            QMessageBox.Yes | QMessageBox.No | QMessageBox.Cancel)
        if answer == QMessageBox.Cancel:
            return
        bake = answer == QMessageBox.Yes
    if _write(parent, draft, root, target, format, bake):
        tip = "在达芬奇中导入时间线，请保留旁边的素材文件夹。" if xml else "将整个文件夹复制到剪映本地草稿目录，再从剪映首页打开。"
        QMessageBox.information(parent, "导出完成", f"{target}\n{tip}")

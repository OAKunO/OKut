"""OKutCore keyframes and timing. Time values in a clip are local ticks."""

from bisect import bisect_left
from math import ceil

from .draft import SCALE, _free, _linked, _source, _validate_range, placements


def channel(value):
    return {"base": value, "keys": []}


def picture_defaults():
    return {"width": channel(100), "height": channel(100), "keepsAspectRatio": True,
            "position": channel({"x": 0, "y": 0}), "rotation": channel(0),
            "corners": channel(dict.fromkeys(("topLeft", "topRight", "bottomLeft", "bottomRight"), 0))}


def _number(value, limit=100_000):
    if type(value) not in (float, int) or not abs(value) <= limit:
        raise ValueError("效果参数数值无效")
    return value


def _channels(data):
    if isinstance(data, dict):
        if "base" in data and "keys" in data:
            yield data
        else:
            for value in data.values():
                yield from _channels(value)


def validate_effects(clip):
    picture = clip.get("videoAdjustments", {})
    audio = clip.get("audio", {})
    speed = clip.get("speed", {})
    if "speed" in clip and (not speed or type(speed["sourceDuration"]) is not int or
                            speed["sourceDuration"] < 1 or not speed["rate"]):
        raise ValueError("变速参数无效")
    if not all(isinstance(field, dict) for field in (picture, audio, speed)):
        raise ValueError("效果格式无效")

    def validate_channel(prop, vector=()):
        def check(value):
            if vector:
                for component in vector:
                    _number(value[component])
            else:
                _number(value)
        check(prop["base"])
        if not isinstance(prop["keys"], list):
            raise ValueError("关键帧格式无效")
        previous = None
        for key in prop["keys"]:
            if type(key["time"]) is not int or abs(key["time"]) > 2**63 or (previous is not None and key["time"] <= previous):
                raise ValueError("关键帧顺序无效")
            previous = key["time"]
            if "outgoing" in key:
                for field in ("x1", "x2", "y1", "y2"):
                    _number(key["outgoing"][field], 1000)
            check(key["value"])

    for name in ("width", "height", "rotation", "opacity", "blur"):
        if name in picture:
            validate_channel(picture[name])
    if "position" in picture:
        validate_channel(picture["position"], ("x", "y"))
    if "corners" in picture:
        validate_channel(picture["corners"], ("topLeft", "topRight", "bottomLeft", "bottomRight"))
    perspective = picture.get("perspective", {})
    for axis in ("tiltHorizontal", "tiltVertical"):
        if axis in perspective:
            validate_channel(perspective[axis])
    for prop in perspective.get("offsets", {}).values():
        validate_channel(prop, ("x", "y"))
    grade = picture.get("color", {})
    for prop in grade.get("parameters", {}).values():
        validate_channel(prop)
    if "lut" in grade:
        from .lut import validate_lut
        validate_lut(grade["lut"])
    if "audio" in clip:
        validate_channel(audio["volume"])
    if speed:
        validate_channel(speed["rate"])
    for key in ("fadeIn", "fadeOut"):
        if key in audio:
            a, b = audio[key]["start"], audio[key]["end"]
            if type(a) is not int or type(b) is not int or not -2**63 < a < b < 2**63:
                raise ValueError("淡入淡出范围无效")
    if audio and not 0 <= _number(audio["volume"]["base"]) <= 10 ** 2.5:
        raise ValueError("音量无效")
    if speed and not .1 <= _number(speed["rate"]["base"]) <= 10:
        raise ValueError("速度无效")
    for name in ("mask", "chromaKey", "color", "perspective"):
        if not isinstance(picture.get(name, {}), dict):
            raise ValueError("画面参数无效")
    mask = picture.get("mask", {})
    if mask:
        if mask["shape"] not in ("circle", "rectangle", "linear", "mirror", "triangle", "text"):
            raise ValueError("蒙版类型无效")
        for key in ("x", "y", "width", "height", "rotation", "feather"):
            _number(mask.get(key, 0))
        for key in ("x", "y"):
            _number(mask.get("pixelPosition", {}).get(key, 0))
        if not isinstance(mask.get("text", ""), str):
            raise ValueError("文字蒙版无效")
    chroma = picture.get("chromaKey", {})
    if chroma:
        for value in [chroma["tolerance"], chroma["feather"], *(chroma["color"][k] for k in ("red", "green", "blue"))]:
            _number(value, 1)


def compatibility_warnings(draft):
    notes = set()
    if draft.get("speechCut"):
        notes.add("口播编辑历史保留，重新识别前请另存副本。")
    if draft.get("aiVideoSegments") or any(m.get("mediaKind") == "aiPlaceholder" for m in draft["media"]):
        notes.add("未生成的 AI 片段保留为占位，不参与渲染。")
    for _, item in placements(draft):
        clip = item["clip"]
        picture = clip.get("videoAdjustments", {})
        if picture.get("color") or picture.get("mask") or picture.get("chromaKey"):
            notes.add("调色、蒙版和抠像由 FFmpeg 与 Qt 近似渲染，效果可能与 macOS 不同。")
        if clip.get("speed", {}).get("rate", {}).get("keys"):
            notes.add("曲线变速采用分段近似。")
    return sorted(notes)


def sample(prop, time):
    """Evaluate the cubic timing function used by KeyframeCurve.swift."""
    keys = prop["keys"]
    if not keys:
        return prop["base"]
    if time <= keys[0]["time"]:
        return keys[0]["value"]
    index = bisect_left(keys, time, key=lambda k: k["time"])
    if index == len(keys):
        return keys[-1]["value"]
    left, right = keys[index-1], keys[index]
    f = (time - left["time"]) / (right["time"] - left["time"])
    curve = left.get("outgoing")
    if curve:
        def cubic(t, axis):
            return (3 * t * (1-t) ** 2 * curve[axis+"1"] + 3 * t*t * (1-t) * curve[axis+"2"] + t**3)
        low, high = 0, 1
        for _ in range(24):
            mid = (low + high) / 2
            if cubic(mid, "x") < f:
                low = mid
            else:
                high = mid
        f = cubic((low + high) / 2, "y")
    a, b = left["value"], right["value"]
    if isinstance(a, dict):
        return {name: a[name] + (b[name] - a[name]) * f for name in a}
    return a + (b - a) * f



def expression(points, variable):
    """Sum clipped ramps, avoiding deeply nested ifs in FFmpeg expressions."""
    result = f"{points[0][1]:.9g}"
    for (start, a), (end, b) in zip(points, points[1:]):
        if abs(a-b) > 1e-8:
            result += f"+({b-a:.9g})*clip((({variable})-({start:.9g}))/{end-start:.9g},0,1)"
    return f"({result})"


def sample_times(props, length, interval=None):
    times = {0, length}
    for prop in props:
        keys = prop["keys"]
        for i, key in enumerate(keys):
            start = max(0, key["time"])
            if start < length:
                times.add(start)
            if i+1 < len(keys) and (interval or "outgoing" in key):
                end = min(length, keys[i+1]["time"])
                count = min(96, max(4, ceil((end-start)/interval))) if interval else 12
                if start < end:
                    times.update(start + (end-start)*j // count for j in range(1, count))
    # Keep expression size independent of the number of frames in long clips.
    ordered = sorted(times)
    if len(ordered) <= 257:
        return ordered
    return [ordered[i*(len(ordered)-1)//256] for i in range(257)]


def time_map(clip):
    """Map source ticks to output ticks using OKutCore's Simpson integration."""
    speed = clip.get("speed")
    length = clip["duration"]
    if not speed or not speed["rate"]["keys"]:
        return [(0, 0), (speed["sourceDuration"] if speed else length, length)]
    rate = speed["rate"]
    times = sample_times([rate], speed["sourceDuration"], 6000)
    def reciprocal(t):
        return 1 / max(.1, min(10, sample(rate, t)))
    points = [(0, 0)]
    for a, b in zip(times, times[1:]):
        elapsed = (b-a) * (reciprocal(a) + 4*reciprocal((a+b)//2) + reciprocal(b)) / 6
        points.append((b, points[-1][1] + elapsed))
    return [(src, output * length / points[-1][1]) for src, output in points]


def timeline_offset(clip, ticks):
    return _offset([(output, source) for source, output in time_map(clip)], ticks)


def source_offset(clip, ticks):
    return _offset(time_map(clip), ticks)


def _offset(points, ticks):
    for (a, t), (b, u) in zip(points, points[1:]):
        if ticks <= u:
            break
    return round(a + (ticks-t) * (b-a)/(u-t))


def slice_clip(clip, offset, length, still=False):
    """Keep the local subrange. Like Swift trims, retain keys outside it."""
    head = 0 if still else source_offset(clip, offset)
    if "speed" in clip:
        clip["speed"]["sourceDuration"] = max(1, source_offset(clip, offset+length) - head)
        for key in clip["speed"]["rate"]["keys"]:
            key["time"] -= head
    for field in ("audio", "videoAdjustments"):
        for prop in _channels(clip.get(field)):
            for key in prop["keys"]:
                key["time"] -= offset
    for key in ("fadeIn", "fadeOut"):
        fade = clip.get("audio", {}).get(key)
        if fade:
            fade["start"] -= offset
            fade["end"] -= offset
    clip["start"] += head
    clip["duration"] = length


def set_speed(draft, clip_id, speed):
    group = _linked(draft, clip_id)
    sample_clip = group[0][1]["clip"]
    if _source(draft, sample_clip["mediaID"]).get("mediaKind", "video") not in ("audio", "video"):
        raise ValueError("速度只适用于音频和视频")
    source = sample_clip.get("speed", {}).get("sourceDuration", sample_clip["duration"])
    if not .1 <= speed <= 10:
        raise ValueError("速度需在 0.1 至 10 倍之间")
    length = max(1, round(source / speed))
    for track, item in group:
        _validate_range(item["position"], length)
        if not _free(track, item["position"], length, item):
            raise ValueError("减速后与同轨片段重叠，请先移开后续片段。")
    for _, item in group:
        clip = item["clip"]
        if speed == 1:
            clip.pop("speed", None)
        else:
            clip["speed"] = {"sourceDuration": source, "rate": channel(speed)}
        fade = clip.get("audio", {}).get("fadeOut")
        if fade and fade["end"] == clip["duration"]:
            fade["start"] += length - clip["duration"]
            fade["end"] = length
        clip["duration"] = length


def audio_filters(clip, index):
    points = time_map(clip)
    source, length = points[-1]
    chain = ["aresample=48000:first_pts=0",
             f"atrim=start={clip['start']/SCALE:.7f}:duration={source/SCALE:.7f}", "asetpts=PTS-STARTPTS"]
    rates = [(a/SCALE, (b-a)/(u-t)) for (a, t), (b, u) in zip(points, points[1:])]
    if len(rates) == 1 and clip.get("pitchFollowsSpeed"):
        chain += [f"asetrate={round(48000*source/length)}", "aresample=48000"]
    elif len(rates) > 1:
        # Four cascaded stages keep the full 0.1..10 range within atempo's
        # pitch-preserving 0.5..2 range. Update all four in source time.
        names = [f"pitch{index}_{i}" for i in range(4)]
        changes = []
        for time, rate in rates:
            # FFmpeg 6 addresses an instance by name, newer versions use filter@name.
            updates = [f"{target} tempo {rate**.25:.8f}" for name in names for target in (name, "atempo@"+name)]
            changes.append(f"{time:.7f} " + ",".join(updates))
        chain += [f"asendcmd=c='{';'.join(changes)}'"] + ["atempo@"+name for name in names]
    elif source != length:
        rate = source/length
        while not .5 <= rate <= 2:
            factor = 2 if rate > 2 else .5
            chain.append(f"atempo={factor}")
            rate /= factor
        chain.append(f"atempo={rate:.8g}")
    audio = clip.get("audio", {})
    prop = audio.get("volume", channel(1))
    gain = expression([(t/SCALE, max(0, sample(prop, t))) for t in sample_times([prop], length)], "t")
    for name in ("fadeIn", "fadeOut"):
        if name in audio:
            start, end = audio[name]["start"], audio[name]["end"]
            ramp = f"clip((t-({start/SCALE:.7f}))/{(end-start)/SCALE:.7f},0,1)"
            gain += "*" + (ramp if name == "fadeIn" else f"(1-{ramp})")
    chain += [f"atrim=duration={length/SCALE:.7f}", f"volume='{gain}':eval=frame", "aformat=channel_layouts=stereo"]
    return ",".join(chain)


def audio_level(clip, ticks):
    audio = clip.get("audio", {})
    gain = max(0, sample(audio.get("volume", channel(1)), ticks))
    for name in ("fadeIn", "fadeOut"):
        fade = audio.get(name)
        if fade:
            x = min(1, max(0, (ticks-fade["start"])/(fade["end"]-fade["start"])))
            gain *= x if name == "fadeIn" else 1-x
    return gain


def edit_effects(parent, draft, clip_id):
    """Only apply the dialog's copy after OK. The editor records one undo."""
    from .effect_dialog import EffectsDialog
    dialog = EffectsDialog(parent, draft, clip_id)
    if not dialog.exec():
        return False
    dialog.apply()
    return True

"""Keyframed.edit, setKey and cubic segments from OKutCore/VideoAdjustments.swift."""

from bisect import bisect_left
from operator import itemgetter

from .effects import channel, picture_defaults, sample

PRESETS = {
    "linear": (1/3, 1/3, 2/3, 2/3), "easeIn": (.42, 0, 1, 1), "easeOut": (0, 0, .58, 1),
    "easeInOut": (.42, 0, .58, 1), "cubicIn": (1/3, 0, 2/3, 0), "cubicOut": (1/3, 1, 2/3, 1),
    "cubicInOut": (.65, 0, .35, 1),
}
CONTROLS = ("x1", "y1", "x2", "y2")
GRADES = ("temperature", "tint", "saturation", "vibrance", "brightness", "contrast", "highlights", "shadows",
          "whites", "blacks", "brilliance", "vignette", "sharpen", "clarity", "grain", "fade")
AXES = ("tiltHorizontal", "tiltVertical")
PROPERTIES = ("scale", "scaleWidth", "scaleHeight", "position", "rotation", "corners", "blur", "opacity",
              "volume", *AXES, *GRADES)


def _split_curve(a, mid, b):
    curve = a.pop("outgoing")
    x = (mid["time"] - a["time"]) / (b["time"] - a["time"])
    # De Casteljau subdivision with the same normalized handles as KeyframeCurve.swift.
    def parts(axis, t):
        p, q = curve[axis + "1"], curve[axis + "2"]
        r, s, u = t*p, (1-t)*p + t*q, (1-t)*q + t
        v, w = (1-t)*r + t*s, (1-t)*s + t*u
        return r, v, (1-t)*v + t*w, w, u
    lo, hi = 0, 1
    for _ in range(24):
        t = (lo + hi) / 2
        if parts("x", t)[2] < x:
            lo = t
        else:
            hi = t
    px, py = parts("x", t), parts("y", t)
    y = py[2]
    if y > 0:
        a["outgoing"] = dict(zip(CONTROLS, (px[0]/x, py[0]/y, px[1]/x, py[1]/y)))
    if y < 1:
        mid["outgoing"] = dict(zip(CONTROLS, ((px[3]-x)/(1-x), (py[3]-y)/(1-y),
                                              (px[4]-x)/(1-x), (py[4]-y)/(1-y))))


def set_key(prop, tick, enabled=True):
    keys = prop["keys"]
    i = bisect_left(keys, tick, key=itemgetter("time"))
    exists = i < len(keys) and keys[i]["time"] == tick
    if enabled and not exists:
        entry = {"time": tick, "value": sample(prop, tick)}
        if 0 < i < len(keys) and "outgoing" in keys[i-1]:
            _split_curve(keys[i-1], entry, keys[i])
        keys.insert(i, entry)
    elif not enabled and exists:
        removed = keys.pop(i)
        if not keys:
            prop["base"] = removed["value"]
        elif i == len(keys):
            keys[-1].pop("outgoing", None)
    return i


def edit(prop, tick, value):
    if prop["keys"]:
        prop["keys"][set_key(prop, tick)]["value"] = value
    else:
        prop["base"] = value


def channels(clip, kind, name):
    if name == "volume" and kind == "audio":
        return [clip.setdefault("audio", {"volume": channel(1)})["volume"]]
    if kind != "video" or name == "volume":
        raise ValueError("片段不支持该关键帧属性")
    video = clip.setdefault("videoAdjustments", picture_defaults())
    if name in ("scale", "scaleWidth", "scaleHeight"):
        if name == "scale" or video["keepsAspectRatio"]:
            return [video["width"], video["height"]]
        return [video["width" if name == "scaleWidth" else "height"]]
    if name in GRADES or name == "color":
        grade = video.setdefault("color", {"enabled": True, "parameters": {}})
        return [grade["parameters"].setdefault(key, channel(0)) for key in (GRADES if name == "color" else [name])]
    if name in AXES:
        perspective = video.setdefault("perspective", {"offsets": {}})
        return [perspective.setdefault(name, channel(0))]
    return [video.setdefault(name, channel(100 if name == "opacity" else 0))]


def update(clip, kind, args, step):
    tick = args["frame"] * step
    end = args.get("endFrame", args["frame"]) * step
    if not 0 <= tick <= end < clip["duration"]:
        raise ValueError("关键帧超出片段范围")
    for prop in channels(clip, kind, args["property"]):
        if "endFrame" not in args:
            set_key(prop, tick, args.get("enabled", True))
            continue
        if ("preset" in args) == ("bezier" in args):
            raise ValueError("请提供一种曲线参数")
        curve = args.get("bezier") or dict(zip(CONTROLS, PRESETS[args["preset"]]))
        i = bisect_left(prop["keys"], tick, key=itemgetter("time"))
        pair = prop["keys"][i:i+2]
        if len(pair) != 2 or (pair[0]["time"], pair[1]["time"]) != (tick, end):
            raise ValueError("曲线需要两个相邻的关键帧")
        if curve["x1"] == curve["y1"] and curve["x2"] == curve["y2"]:
            pair[0].pop("outgoing", None)
        else:
            pair[0]["outgoing"] = curve


def _curve_channels(track, clip, names):
    """Enumerate existing channels only. Linked width and height can have different timestamps."""
    all_channels = "all" in names
    if "sourceVideoTrackID" in track:
        if "audio" in clip and (all_channels or "volume" in names):
            yield clip["audio"]["volume"]
    elif not track.get("isTextTrack"):
        video = clip.get("videoAdjustments", {})
        for key in ("width", "height", "position", "rotation", "corners", "opacity", "blur"):
            selected = names.intersection(("scale", "scale" + key.title())) if key in ("width", "height") else key in names
            if key in video and (all_channels or selected):
                yield video[key]
        if all_channels or "color" in names:
            for key, prop in video.get("color", {}).get("parameters", {}).items():
                if key in GRADES or key == "lutIntensity":
                    yield prop
        if all_channels or "perspective" in names:
            perspective = video.get("perspective", {})
            for axis in AXES:
                if axis in perspective:
                    yield perspective[axis]
            yield from perspective.get("offsets", {}).values()


def _speed_length(speed):
    # Integrate in source time as ClipTimeMap does, before normalizing to any
    # previously stored output duration.
    from .effects import sample_times
    rate = speed["rate"]
    times = sample_times([rate], speed["sourceDuration"], 6000)

    def reciprocal(tick):
        return 1 / max(.1, min(10, sample(rate, tick)))

    return round(sum((b-a)*(reciprocal(a) + 4*reciprocal((a+b)//2) + reciprocal(b))/6
                     for a, b in zip(times, times[1:])))


def apply_curves(draft, edit):
    """Apply an already selection-checked video_chat curveEdit. Return the changed interval count."""
    from .draft import canvas, placements

    ids = [ident.upper() for ident in edit["clipIDs"]]
    names = set(edit["channels"])
    preset = edit["preset"]
    valid = {"all", "scale", "scaleWidth", "scaleHeight", "position", "rotation", "corners",
             "opacity", "blur", "perspective", "color", "volume", "speed"}
    if not names or names - valid or preset not in PRESETS:
        raise ValueError("关键帧通道或曲线预设无效。")
    items = {item["clip"]["id"].upper(): (track, item) for track, item in placements(draft)}
    if not ids or len(ids) != len(set(ids)) or not set(ids).issubset(items):
        raise ValueError("链接的片段已变更，请重新选择。")
    curve = dict(zip(CONTROLS, PRESETS[preset])) if preset != "linear" else None
    step = canvas(draft)["frameTicks"]

    def apply(prop, length):
        count = 0
        keys = prop["keys"]
        for start, end in zip(keys, keys[1:]):
            if 0 <= start["time"] < end["time"] <= length and start.get("outgoing") != curve:
                if curve is None:
                    start.pop("outgoing", None)
                else:
                    start["outgoing"] = curve.copy()
                count += 1
        return count

    changed = 0
    targets = sorted((items[ident] for ident in ids), key=lambda pair: pair[1]["position"], reverse=True)
    for track, item in targets:
        clip = item["clip"]
        changed += sum(apply(prop, clip["duration"]) for prop in _curve_channels(track, clip, names))
        speed = clip.get("speed")
        if not speed or not names.intersection(("all", "speed")):
            continue
        before = _speed_length(speed)
        changed += apply(speed["rate"], speed["sourceDuration"])
        length = _speed_length(speed)
        if before == length:
            continue
        length = max(step, length)
        fade = clip.get("audio", {}).get("fadeOut")
        if fade and fade["end"] == clip["duration"]:
            fade["start"] += length - clip["duration"]
            fade["end"] = length
        clip["duration"] = length
        finish = item["position"] + length
        lane = track["placements"]
        for following in lane[lane.index(item)+1:]:
            if following["position"] >= finish:
                break
            following["position"] = (finish+step-1)//step*step
            finish = following["position"] + following["clip"]["duration"]
    return changed

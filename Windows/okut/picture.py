"""Translate OKut picture properties to FFmpeg filters on the fitted image."""

from hashlib import sha256
from math import cos, radians, sin

from PySide6.QtCore import QPointF, QRectF, Qt
from PySide6.QtGui import QFont, QImage, QPainter, QPainterPath, QPolygonF

from .draft import SCALE
from .lut import write_cube
from .effects import _channels, channel, expression, picture_defaults, sample, sample_times


def _pins(settings, tick, w, h, width, height, ratio):
    # PicturePerspective.swift projects normalized corners before the clip's
    # rotation. A two-pixel transparent border avoids stretching edge pixels.
    perspective = settings.get("perspective", {})
    yaw, pitch = [radians(sample(perspective.get(axis, channel(0)), tick))
                  for axis in ("tiltHorizontal", "tiltVertical")]
    angle = radians(sample(settings["rotation"], tick))
    offset = sample(settings["position"], tick)
    w *= max(.01, min(5, sample(settings["width"], tick)/100))
    h *= max(.01, min(5, sample(settings["height"], tick)/100))
    for i, name in enumerate(("pinTopLeft", "pinTopRight", "pinBottomLeft", "pinBottomRight")):
        delta = sample(perspective.get("offsets", {}).get(name, channel({"x": 0, "y": 0})), tick)
        x = (i%2 - .5) * w * (1+4/width)
        y = (i//2 - .5) * h * (1+4/height)
        z = -x * sin(yaw)
        scale = 1 / max(.05, 1 - (z * cos(pitch) - y * sin(pitch))/max(w, h))
        x, y = x*cos(yaw)*scale + delta["x"]*w, (y*cos(pitch)+z*sin(pitch))*scale + delta["y"]*h
        yield 2 + width/2 + offset["x"]*ratio + x*cos(angle) - y*sin(angle)
        yield 2 + height/2 + offset["y"]*ratio + x*sin(angle) + y*cos(angle)


def _mask(path, settings, tick, w, h, ratio):
    mask = settings.get("mask", {})
    radii = sample(settings["corners"], tick) if not settings["corners"]["keys"] else picture_defaults()["corners"]["base"]
    if not mask and not any(radii.values()):
        return False
    image = QImage(w, h, QImage.Format.Format_Grayscale8)
    image.fill(0)
    inverted = mask.get("inverted", False)
    with QPainter(image) as p:
        p.setRenderHint(QPainter.Antialiasing)
        border = QPainterPath()
        a, b, c, d = (min(w/2, h/2, max(0, radii[key] * ratio))
                      for key in ("topLeft", "topRight", "bottomRight", "bottomLeft"))
        border.moveTo(a, 0)
        for x, y, cx, cy, ex, ey in [(w-b, 0, w, 0, w, b), (w, h-c, w, h, w-c, h),
                                    (d, h, 0, h, 0, h-d), (0, a, 0, 0, a, 0)]:
            border.lineTo(x, y)
            border.quadTo(cx, cy, ex, ey)
        p.setClipPath(border)
        if inverted or not mask:
            p.fillRect(image.rect(), Qt.white)
        ink = Qt.black if inverted else Qt.white
        p.setBrush(ink)
        p.setPen(Qt.NoPen)
        center = mask.get("pixelPosition")
        x = center["x"]*ratio if center else w*mask.get("x", 0)/100
        y = center["y"]*ratio if center else h*mask.get("y", 0)/100
        p.translate(w/2 + x, h/2 - y)
        p.rotate(mask.get("rotation", 0))
        shape = mask.get("shape")
        size = min(2, max(.01, mask.get("width", 56)/100))
        a = w * size / 2
        b = h * mask.get("height", 56) / 200
        radius = min(w, h) * size / 2
        extent = 2 * (w+h+abs(x)+abs(y))
        if shape == "circle":
            p.drawEllipse(QPointF(), radius, radius)
        elif shape == "rectangle":
            p.drawRect(QRectF(-a, -b, 2*a, 2*b))
        elif shape == "triangle":
            p.drawPolygon(QPolygonF([QPointF(-a,b), QPointF(a,b), QPointF(0,-b)]))
        elif shape == "linear":
            p.drawRect(QRectF(-extent, -extent, 2*extent, extent))
        elif shape == "mirror":
            p.drawRect(QRectF(-extent, -radius, 2*extent, 2*radius))
        elif shape == "text":
            font = QFont()
            font.setPixelSize(max(1, round(radius*2)))
            p.setFont(font)
            p.setPen(ink)
            p.drawText(QRectF(-w/2, -h/2, w, h), Qt.AlignCenter, mask.get("text", "文字"))
    if not image.save(str(path)):
        raise OSError("无法写入蒙版缓存。")
    return True


def _controls(name, ident, params):
    # sendcmd evaluates these at each input timestamp. Target only the
    # matching clip, using both old and new FFmpeg filter instance names.
    commands = []
    for key, value in params.items():
        value = value.replace(",", r"\\,")
        for target in (ident, f"{name}@{ident}"):
            commands.append(f"[expr] {target} {key} {value}")
    return f"sendcmd=c='0 {','.join(commands)}',{name}@{ident}"


def _grade(settings, tick, stop, layer, ratio):
    grade = settings.get("color", {})
    params = grade.get("parameters", {}) if grade.get("enabled", True) else {}

    def animated(key, variable="t"):
        prop = params.get(key, channel(0))
        times = sample_times([prop], stop) if stop else [tick]
        return expression([(t/SCALE, min(1, max(-1, sample(prop,t)/100))) for t in times], variable)

    def mix(name, effect, strength):
        # Blend fixed-strength filters that lack native runtime controls.
        return (f"split[{name}{layer}][raw{name}{layer}];[{name}{layer}]{effect}[fx{name}{layer}];"
                f"[raw{name}{layer}][fx{name}{layer}]blend=all_expr='A+(B-A)*clip({strength},0,1)'")

    if params.keys() - {"lutIntensity"}:
        light = "+".join(animated(k) for k in ("brilliance", "whites", "blacks"))
        yield (f"eq=brightness='{animated('brightness')}*0.5+0.15*({light})':"
               f"contrast='1+{animated('contrast')}-{animated('fade')}*0.55':"
               f"saturation='1+{animated('saturation')}+{animated('vibrance')}*0.6':eval=frame")
        balance = {}
        for key, targets, factor in (("temperature", "rm", .35), ("temperature", "bm", -.35),
                                     ("tint", "gm", -.35), ("highlights", "rh gh bh", .4),
                                     ("shadows", "rs gs bs", .4)):
            if key in params:
                for target in targets.split():
                    balance[target] = f"{animated(key,'T')}*{factor}"
        if balance:
            yield _controls("colorbalance", f"colors{layer}", balance)
        if "sharpen" in params or "clarity" in params:
            yield mix("sharp", "unsharp=5:5:2", f"({animated('sharpen','T')}+{animated('clarity','T')})/2")
        if "grain" in params:
            yield mix("grain", "noise=alls=30:allf=t+u", animated("grain", "T"))
        if "vignette" in params:
            for sign, mode in ((1,"forward"), (-1,"backward")):
                yield f"vignette=angle='max(0,{sign}*{animated('vignette')})*1.4':mode={mode}:eval=frame"
    blur = settings.get("blur", channel(0))
    if stop and blur["keys"]:
        sigma = expression([(t/SCALE, max(0,min(100,sample(blur,t)))*.5*ratio)
                            for t in sample_times([blur], stop)], "T")
        yield _controls("gblur", f"blur{layer}", {"sigma": sigma, "sigmaV": sigma})
    elif sample(blur, tick) > 0:
        yield f"gblur=sigma={min(100, sample(blur, tick))*.5*ratio}"
    chroma = settings.get("chromaKey", {})
    if chroma.get("enabled"):
        color = "".join(f"{round(255*max(0,chroma['color'][c])):02x}" for c in ("red","green","blue"))
        yield f"chromakey=0x{color}:{max(.01,chroma['tolerance'])}:{max(0,chroma['feather'])}"


def picture_filter(filters, source, path, layer, picture, media, clip, size, ratio, step, start, end, cursor):
    """Emit only the additional filters required by this layer."""
    width, height = size
    settings = {**picture_defaults(), **clip["videoAdjustments"]}
    spec = media["canvas"]
    fit = min(width/spec["width"], height/spec["height"])
    w, h = (max(2, 2*round(spec[key]*fit/2)) for key in ("width", "height"))
    tick = (cursor-start) * step if cursor is not None else 0
    stop = 0 if cursor is not None else clip["duration"]
    chain = [f"scale={w}:{h}", "setsar=1"]
    if stop and media.get("mediaKind") == "image" and any(p["keys"] for p in _channels(settings)):
        chain += ["loop=loop=-1:size=1", f"settb=1/{SCALE}", f"setpts=N*{step}", f"trim=end_frame={end-start}"]
    grade = settings.get("color", {})
    lut = grade.get("lut")
    if lut and grade.get("enabled", True):
        # Generated ASCII filenames are resolved in the private work folder.
        # The same LUT can be reused while scrubbing between preview frames.
        name = sha256(repr(lut).encode()).hexdigest() + ".cube"
        if not (path / name).exists():
            write_cube(path / name, lut)
        amount = grade.get("parameters", {}).get("lutIntensity", channel(100))
        value = sample(amount, tick) / 100
        if stop and amount["keys"]:
            weight = expression([(t/SCALE, sample(amount,t)/100) for t in sample_times([amount], stop)], "T")
            mix = f"all_expr='A+(B-A)*clip({weight},0,1)'"
        else:
            mix = f"all_mode=normal:all_opacity={max(0,min(1,value))}"
        filters += [picture + ",".join(chain) + f",format=gbrap,split[lutIn{layer}][original{layer}]",
                    f"[lutIn{layer}]lut3d=file={name}:interp=tetrahedral[graded{layer}]"]
        if stop and amount["keys"]:
            picture = f"[original{layer}][graded{layer}]"
        else:
            picture = f"[graded{layer}][original{layer}]"
        chain = [f"blend={mix}"]
    chain.extend(_grade(settings, tick, stop, layer, ratio))
    chain.append("format=yuva444p")
    mask_path = path / f"mask{layer}.png"
    if _mask(mask_path, settings, tick, w, h, ratio):
        sigma = min(w,h) * settings.get("mask", {}).get("feather", 0) / 300
        soften = f",gblur=sigma={min(1024, sigma)}" if sigma > 0 else ""
        filters += [picture + ",".join(chain) + f",split[fg{layer}][alpha{layer}]",
                    f"[alpha{layer}]alphaextract[base{layer}]",
                    f"[{source(mask_path)}:V:0]format=gray{soften}[mask{layer}]",
                    f"[base{layer}][mask{layer}]blend=all_mode=multiply[cut{layer}]",
                    f"[fg{layer}][cut{layer}]alphamerge[masked{layer}]"]
        picture = f"[masked{layer}]"
        chain = ["format=yuva444p"]
    opacity = settings.get("opacity", channel(100))
    corners = settings["corners"]
    if (stop and opacity["keys"]) or corners["keys"]:
        times = sample_times([opacity], stop) if stop else [tick]
        alpha = expression([(t/SCALE, sample(opacity,t)/100) for t in times], "T")
        equation = f"alpha(X,Y)*clip({alpha},0,1)"
        if corners["keys"]:
            times = sample_times([corners], stop) if stop else [tick]
            a,b,c,d = [expression([(t/SCALE, sample(corners,t)[key]*ratio) for t in times], "T")
                       for key in ("topLeft","topRight","bottomLeft","bottomRight")]
            # Select one radius for this quadrant, then measure the distance
            # to the rounded rectangle's inner edge in pixel coordinates.
            radius = f"if(lt(Y,H/2),if(lt(X,W/2),{a},{b}),if(lt(X,W/2),{c},{d}))"
            distance = "hypot(max(0,ld(0)-min(X,W-X)),max(0,ld(0)-min(Y,H-Y)))"
            equation = f"st(0,clip({radius},0,min(W,H)/2));{equation}*clip(ld(0)+1-{distance},0,1)"
        chain += [f"geq=lum='lum(X,Y)':cb='cb(X,Y)':cr='cr(X,Y)':a='{equation}':i=nearest"]
    elif sample(opacity, tick) != 100:
        chain += [f"colorchannelmixer=aa={max(0, min(1, sample(opacity,tick)/100))}"]
    geom = {key: settings.get(key) for key in ("position", "rotation", "width", "height", "perspective")}
    if any(v != picture_defaults().get(k) for k,v in geom.items()):
        times = sample_times(_channels(geom), stop, 3000) if stop else [tick]
        coords = [list(_pins(settings, t, w, h, width, height, ratio)) for t in times]
        pins = [f"{'xy'[i%2]}{i//2}='{expression(list(zip(times, values)), f'(on-1)*{step}')}'"
                for i, values in enumerate(zip(*coords))]
        chain += [f"scale={width}:{height}", "format=yuva444p", "pad=iw+4:ih+4:2:2:color=black@0",
                  "perspective=sense=destination:eval=frame:" + ":".join(pins)]
    return picture + ",".join(chain)

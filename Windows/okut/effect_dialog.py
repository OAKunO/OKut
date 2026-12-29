"""Native OKut clip channels and keyframe editor."""

from copy import deepcopy
from pathlib import Path

from PySide6.QtWidgets import (
    QCheckBox, QComboBox, QDialog, QDialogButtonBox, QDoubleSpinBox, QFileDialog, QFormLayout,
    QHBoxLayout, QLineEdit, QListWidget, QMessageBox, QPushButton, QSpinBox, QTabWidget,
    QVBoxLayout, QWidget,
)

from .draft import SCALE, _linked, _source, canvas
from .effects import channel, picture_defaults, sample, set_speed, validate_effects
from .lut import read_cube


class EffectsDialog(QDialog):
    def __init__(self, parent, draft, clip_id):
        super().__init__(parent)
        self.setWindowTitle("画面与声音")
        self.setMinimumWidth(460)
        self.tabs = QTabWidget()
        layout = QVBoxLayout(self)
        layout.addWidget(self.tabs)
        self.draft = draft
        self.step = canvas(draft)["frameTicks"]
        group = _linked(draft, clip_id)
        track, item = group[0]
        self.clip = item["clip"]
        kind = _source(draft, self.clip["mediaID"]).get("mediaKind", "video")
        self.sound = next((p["clip"] for t,p in group if "sourceVideoTrackID" in t or p["clip"].get("embeddedAudio")), None)
        self.channels = {}
        self.commit = []
        if kind == "text":
            self.text_panel()
        elif "sourceVideoTrackID" not in track:
            self.visual_panel()
        if kind in ("video", "audio"):
            self.timing_panel()
        if self.channels:
            self.keyframe_panel()
        buttons = QDialogButtonBox(QDialogButtonBox.Ok | QDialogButtonBox.Cancel)
        buttons.accepted.connect(self.accept)
        buttons.rejected.connect(self.reject)
        layout.addWidget(buttons)

    def tab(self, name):
        page = QWidget()
        self.tabs.addTab(page, name)
        self.form = QFormLayout(page)
        self.form.setVerticalSpacing(8)

    def field(self, label, data, key, default, low=0, high=100, unit="", scale=1):
        value = data.get(key, default)
        if isinstance(default, bool):
            widget = QCheckBox(checked=value)
            get = widget.isChecked
        elif isinstance(default, str):
            widget = QLineEdit(value)
            get = widget.text
        else:
            widget = QDoubleSpinBox(minimum=low, maximum=high, decimals=3, suffix=unit)
            widget.setValue(value*scale)
            get = lambda: widget.value()/scale
        self.form.addRow(label, widget)
        initial = get()
        def update():
            if get() != initial:
                data[key] = get()
        self.commit.append(update)
        return widget

    def animated(self, label, prop, low, high, unit=""):
        self.channels[label] = prop, low, high
        field = self.field(label, prop, "base", 0, low, high, unit)
        field.setEnabled(not prop["keys"])
        return field

    def text_panel(self):
        self.tab("文字")
        original = self.clip["textStyle"]
        style = deepcopy(original)
        pos = style.setdefault("placement", {"x": 0, "y": 0, "scale": 100})
        self.field("字体名称", style, "fontFamily", "")
        self.field("粗体", style, "boldEnabled", False)
        self.field("粗体强度", style, "boldAmount", 40, unit=" %")
        self.field("阴影", style, "shadow", False)
        self.field("阴影强度", style, "shadowAmount", 300, unit=" %", scale=1/3)
        self.field("不透明度", style, "opacityAmount", 100, unit=" %")
        self.field("缩放", pos, "scale", 100, 1, 500, " %")
        self.field("X", pos, "x", 0, -100000, 100000, " px")
        self.field("Y（向上）", pos, "y", 0, -100000, 100000, " px", -1)
        before = deepcopy(style)
        self.commit.append(lambda: original.update(style) if style != before else None)

    def visual_panel(self):
        self.tab("画面")
        p = {**picture_defaults(), **deepcopy(self.clip.get("videoAdjustments", {}))}
        width = self.animated("宽度", p["width"], 1, 500, " %")
        height = self.animated("高度", p["height"], 1, 500, " %")
        lock = self.field("等比缩放", p, "keepsAspectRatio", True)
        width.valueChanged.connect(lambda n: height.setValue(n) if lock.isChecked() and height.isEnabled() else None)
        height.valueChanged.connect(lambda n: width.setValue(n) if lock.isChecked() and width.isEnabled() else None)
        self.channels["位置"] = p["position"], -100000, 100000
        for axis, label in (("x", "X"), ("y", "Y（向上）")):
            widget = self.field(label, p["position"]["base"], axis, 0, -100000, 100000, " px", -1 if axis=="y" else 1)
            widget.setEnabled(not p["position"]["keys"])
        self.animated("旋转", p["rotation"], -3600, 3600, " °")
        self.animated("不透明度", p.setdefault("opacity", channel(100)), 0, 100, " %")
        self.animated("模糊", p.setdefault("blur", channel(0)), 0, 100)
        corners = p["corners"]
        self.channels["圆角"] = corners, 0, 8192
        radius = self.field("圆角", corners["base"], "topLeft", 0, 0, 8192, " px")
        old_radius = radius.value()
        radius.setEnabled(not corners["keys"])
        def corners_changed():
            if radius.value() != old_radius:
                corners["base"] = dict.fromkeys(corners["base"], radius.value())
        self.commit.append(corners_changed)
        perspective = p.setdefault("perspective", {"offsets": {}})
        self.animated("左右倾斜", perspective.setdefault("tiltHorizontal", channel(0)), -85, 85, " °")
        self.animated("上下倾斜", perspective.setdefault("tiltVertical", channel(0)), -85, 85, " °")
        self.tab("透视")
        pins = perspective.setdefault("offsets", {})
        for corner, title in zip(("TopLeft", "TopRight", "BottomLeft", "BottomRight"), ("左上", "右上", "左下", "右下")):
            key = "pin" + corner
            pin = pins.get(key, channel({"x": 0, "y": 0}))
            for axis, label in (("x","水平"), ("y","垂直")):
                widget = self.field(f"{title}角{label}偏移", pin["base"], axis, 0, -500, 500, " %", 100)
                widget.setEnabled(not pin["keys"])
            def update_pin(key=key, pin=pin):
                if pin != channel({"x": 0, "y": 0}):
                    pins[key] = pin
            self.commit.append(update_pin)

        self.tab("调色")
        grade = p.setdefault("color", {"enabled": True, "parameters": {}})
        self.field("启用调整", grade, "enabled", True)
        for i, (key, label) in enumerate(zip(
            "brightness contrast saturation temperature tint vibrance highlights shadows whites blacks brilliance sharpen clarity grain fade vignette".split(),
            "亮度 对比度 饱和度 色温 色调 自然饱和度 高光 阴影 白色 黑色 光感 锐化 清晰度 颗粒 褪色 暗角".split(),
        )):
            if i == 8:
                self.tab("色调与效果")
            prop = grade["parameters"].setdefault(key, channel(0))
            self.animated(label, prop, 0 if 11 <= i < 15 else -100, 100)

        self.tab("LUT")
        filename = QLineEdit(grade.get("lut", {}).get("name", ""), readOnly=True)
        self.form.addRow("当前色表", filename)
        def import_lut():
            name, _ = QFileDialog.getOpenFileName(self, "导入色表", "", "3D LUT (*.cube)")
            if name:
                try:
                    grade["lut"] = read_cube(Path(name))
                except (OSError, ValueError) as exc:
                    QMessageBox.warning(self, "无法导入 LUT", str(exc))
                    return
                filename.setText(grade["lut"]["name"])
        def remove_lut():
            grade.pop("lut", None)
            filename.clear()
        for title, action in (("导入色表", import_lut), ("移除色表", remove_lut)):
            button = QPushButton(title)
            button.clicked.connect(action)
            self.form.addRow(button)
        self.animated("LUT 强度", grade["parameters"].setdefault("lutIntensity", channel(100)), 0, 100, " %")

        self.tab("抠像")
        chroma = p.setdefault("chromaKey", {"enabled": False, "color": {"red": 0, "green": 1, "blue": 0},
                                          "tolerance": .12, "feather": .1})
        self.field("启用色度抠像", chroma, "enabled", False)
        for label, key in zip(("红", "绿", "蓝"), ("red", "green", "blue")):
            self.field(label, chroma["color"], key, 0, 0, 255, scale=255)
        self.field("容差", chroma, "tolerance", .12, 0, 1)
        self.field("柔化", chroma, "feather", .1, 0, 1)

        self.tab("蒙版")
        mask = p.get("mask", {"width": 56, "height": 56, "rotation": 0, "feather": 0, "inverted": False, "text": "文字"})
        shapes = QComboBox()
        for key, title in zip(("", "circle", "rectangle", "triangle", "linear", "mirror", "text"),
                              ("无", "圆形", "矩形", "三角形", "线性", "镜面", "文字")):
            shapes.addItem(title, key)
        shapes.setCurrentIndex(shapes.findData(mask.get("shape", "")))
        self.form.addRow("类型", shapes)
        for key, label in (("width","宽度"), ("height","高度")):
            self.field(label, mask, key, 56, 1, 200, " %")
        center = mask.get("pixelPosition", {})
        self.field("X", center, "x", 0, -100000, 100000, " px")
        self.field("Y（向上）", center, "y", 0, -100000, 100000, " px")
        self.field("旋转", mask, "rotation", 0, -180, 180, " °")
        self.field("羽化", mask, "feather", 0, 0, 50, " %")
        self.field("反转", mask, "inverted", False)
        self.field("内容", mask, "text", "文字")
        before = deepcopy(p)
        def apply_picture():
            if shapes.currentData():
                mask["shape"] = shapes.currentData()
                if center:
                    mask["pixelPosition"] = {"x": 0, "y": 0, **center}
                p["mask"] = mask
            else:
                p.pop("mask", None)
            if p != before:
                original = self.clip.get("videoAdjustments", {})
                for name in ("perspective", "chromaKey", "blur", "opacity", "color"):
                    if name not in original and p[name] == before[name]:
                        del p[name]
                if "color" in p:
                    existing = original.get("color", {}).get("parameters", {})
                    grade["parameters"] = {k: v for k, v in grade["parameters"].items()
                                           if k in existing or v != channel(100 if k == "lutIntensity" else 0)}
                self.clip["videoAdjustments"] = p
        self.commit.append(apply_picture)

    def timing_panel(self):
        self.tab("变速与声音")
        rate = self.clip.get("speed", {}).get("rate", channel(1))
        speed = QDoubleSpinBox(minimum=.1, maximum=10, singleStep=.1, value=rate["base"], suffix=" ×")
        speed.setEnabled(not rate["keys"])
        self.form.addRow("速度", speed)
        original = speed.value()
        def change_speed():
            if speed.value() != original:
                set_speed(self.draft, self.clip["id"], speed.value())
        self.commit.append(change_speed)
        if self.sound:
            audio = deepcopy(self.sound.get("audio", {"volume": channel(1)}))
            self.animated("音量倍数", audio["volume"], 0, 316.22, " ×")
            self.field("变速时改变音调", self.sound, "pitchFollowsSpeed", False)
            before = deepcopy(audio)
            fields = {}
            for key, label in (("fadeIn","淡入"), ("fadeOut","淡出")):
                fade = audio.get(key, {})
                seconds = (fade.get("end", 0)-fade.get("start", 0))/SCALE
                field = QDoubleSpinBox(maximum=2073600, decimals=3, singleStep=.1, value=seconds, suffix=" 秒")
                self.form.addRow(label, field)
                fields[key] = field, field.value()
            def apply_audio():
                duration = self.sound["duration"]
                for key, (field, initial) in fields.items():
                    if field.value() == initial:
                        continue
                    length = min(duration, round(field.value()*SCALE))
                    if length:
                        start = 0 if key == "fadeIn" else duration-length
                        audio[key] = {"start": start, "end": start+length}
                    else:
                        audio.pop(key, None)
                if audio != before:
                    self.sound["audio"] = audio
            self.commit.append(apply_audio)

    def keyframe_panel(self):
        self.tab("关键帧")
        channels = QComboBox()
        channels.addItems(list(self.channels))
        frame = QSpinBox(maximum=(self.clip["duration"]-1)//self.step)
        curve = QComboBox()
        curve.addItems(["线性", "缓入", "缓出", "缓入缓出", "三次方缓入缓出"])
        value, y = QDoubleSpinBox(), QDoubleSpinBox(minimum=-100000, maximum=100000)
        for name, field in (("参数", channels), ("片段内帧号", frame), ("数值 / X", value), ("Y（向上）", y), ("到下一帧", curve)):
            self.form.addRow(name, field)
        keys = QListWidget()
        actions = QHBoxLayout()
        self.form.addRow(actions)
        self.form.addRow(keys)
        def current():
            return self.channels[channels.currentText()][0]
        def read():
            prop, low, high = self.channels[channels.currentText()]
            value.setRange(low, high)
            v = sample(prop, frame.value()*self.step)
            if channels.currentText() == "圆角":
                v = v["topLeft"]
            pair = isinstance(v, dict)
            y.setEnabled(pair)
            value.setValue(v["x"] if pair else v)
            y.setValue(-v["y"] if pair else 0)
        def refresh():
            keys.clear()
            for k in current()["keys"]:
                keys.addItem(f"第 {round(k['time']/self.step)} 帧     {k['value']}")
            read()
        def update(remove):
            tick = frame.value() * self.step
            prop = current()
            prop["keys"] = [k for k in prop["keys"] if k["time"] != tick]
            if not remove:
                entry = {"time": tick, "value": {"x": value.value(), "y": -y.value()} if y.isEnabled() else value.value()}
                if channels.currentText() == "圆角":
                    entry["value"] = dict.fromkeys(prop["base"], value.value())
                curves = [None, (.42,0,1,1), (0,0,.58,1), (.42,0,.58,1), (.65,0,.35,1)]
                if points := curves[curve.currentIndex()]:
                    entry["outgoing"] = dict(zip(("x1","y1","x2","y2"), points))
                prop["keys"].append(entry)
                prop["keys"].sort(key=lambda k: k["time"])
            refresh()
        for label, remove in (("添加或更新", False), ("删除", True)):
            button = QPushButton(label)
            button.clicked.connect(lambda _, r=remove: update(r))
            actions.addWidget(button)
        channels.currentTextChanged.connect(refresh)
        frame.valueChanged.connect(read)
        keys.currentRowChanged.connect(lambda i: frame.setValue(round(current()["keys"][i]["time"]/self.step)) if i>=0 else None)
        refresh()

    def apply(self):
        for update in self.commit:
            update()
        validate_effects(self.clip)
        if self.sound:
            validate_effects(self.sound)

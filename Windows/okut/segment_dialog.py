"""Manage saved AI segments without starting generation until explicitly requested."""

from copy import deepcopy

from PySide6.QtWidgets import (
    QComboBox, QDialog, QDialogButtonBox, QFormLayout, QHBoxLayout, QLabel,
    QLineEdit, QMessageBox, QPlainTextEdit, QPushButton, QSpinBox,
)

from . import segments
from .draft import canvas, placements


GENERATE, DELETE = 2, 3


def manage(parent, draft, root, selected, ticks) -> bool:
    rows = segments.list_segments(draft)
    step = canvas(draft)["frameTicks"]
    position = ticks // step
    current = next((p for _, p in placements(draft) if p["clip"]["id"] == selected), None)
    dialog = QDialog(parent)
    dialog.setWindowTitle("AI 片段")
    dialog.setMinimumWidth(460)
    form = QFormLayout(dialog)
    picker = QComboBox()
    picker.addItem("＋  新建片段")
    states = {"ready": "可生成", "incomplete": "待补充", "completed": "已生成"}
    for row in rows:
        picker.addItem(f"{row['name']}  ·  {states[row['status']]}", row["id"])
    form.addRow("片段", picker)
    title = QLineEdit(maxLength=32, placeholderText="留空使用默认名称")
    form.addRow("标题", title)
    prompt = QPlainTextEdit(placeholderText="描述画面、镜头和动作")
    prompt.setFixedHeight(104)
    form.addRow("提示词", prompt)
    first, last = [QSpinBox(minimum=-1, maximum=100_000_000, specialValueText="未设置") for _ in range(2)]
    bounds = [first, last]
    for label, field in [("开始帧", first), ("结束帧（含）", last)]:
        line = QHBoxLayout()
        line.addWidget(field, 1)
        for text, value in [("播放头", position), ("清空", -1)]:
            button = QPushButton(text)
            bounds.append(button)
            button.clicked.connect(lambda checked=False, n=value, box=field: box.setValue(n))
            line.addWidget(button)
        form.addRow(label, line)
    form.addRow(QLabel("设置起止帧后显示在时间线上。已生成片段的范围请在时间线上调整。"))
    mode = QComboBox()
    for name, value in [("直接生成画面", "picture"), ("生成绿幕素材", "greenScreen"), ("Codex 任务", "codexTask")]:
        mode.addItem(name, value)
    form.addRow("制作方式", mode)
    buttons = QDialogButtonBox()
    delete = buttons.addButton("删除", QDialogButtonBox.DestructiveRole)
    cancel = buttons.addButton("取消", QDialogButtonBox.RejectRole)
    save = buttons.addButton("保存", QDialogButtonBox.AcceptRole)
    create = buttons.addButton("生成…", QDialogButtonBox.ActionRole)
    save.setDefault(True)
    form.addRow(buttons)

    def activate(index):
        row = rows[index - 1] if index else {}
        title.setText(row.get("title", ""))
        prompt.setPlainText(row.get("prompt", ""))
        if not index and current:
            first.setValue(current["position"] // step)
            last.setValue((current["position"] + current["clip"]["duration"] - 1) // step)
        else:
            first.setValue(row.get("startFrame", -1 if index else position))
            last.setValue(row.get("endFrame", -1))
        delete.setEnabled(bool(index))
        for widget in bounds:
            widget.setEnabled(row.get("status") != "completed")
        mode.setCurrentIndex(max(0, mode.findData(row.get("mode", "picture"))))

    picker.currentIndexChanged.connect(activate)
    picker.setCurrentIndex(max(0, picker.findData(selected)))
    activate(picker.currentIndex())
    cancel.clicked.connect(dialog.reject)
    save.clicked.connect(dialog.accept)
    create.clicked.connect(lambda: dialog.done(GENERATE))
    delete.clicked.connect(lambda: dialog.done(DELETE))

    while action := dialog.exec():
        ident = picker.currentData()
        if action == DELETE:
            if QMessageBox.question(dialog, "删除 AI 片段", "从草稿中删除此片段和关联音效？") == QMessageBox.Yes:
                segments.remove(draft, ident)
                return True
            continue
        a, b = first.value(), last.value()
        text = prompt.toPlainText().strip()
        if action == GENERATE and (min(a, b) < 0 or not text):
            QMessageBox.warning(dialog, "AI 片段", "生成前请填写提示词并设置起止帧。")
            continue
        work = deepcopy(draft) if action == GENERATE else draft
        try:
            ident = segments.update(work, segmentId=ident, title=title.text(), prompt=text,
                                    startFrame=a if a >= 0 else None, clearStart=a < 0,
                                    endFrame=b if b >= 0 else None, clearEnd=b < 0)
        except ValueError as exc:
            QMessageBox.warning(dialog, "AI 片段", str(exc))
            continue
        if action == GENERATE:
            from .ai import generate
            shot = dict(segmentID=ident, mode=mode.currentData(), prompt=text, startFrame=a, endFrame=b)
            if not generate(parent, work, root, ident, ticks, shot=shot):
                return False
            draft.update(work)
        return True
    return False

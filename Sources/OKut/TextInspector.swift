import AppKit
import OKutCore
import SwiftUI

struct TextInspector: View {
    @Bindable var editor: Editor
    let clip: PlacedClip
    @State private var adjustingEffect = false

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            if isSpeechCaption {
                Toggle("同时应用到所有口播字幕", isOn: $editor.syncingSpeechCaptions)
                    .toggleStyle(.checkbox)
                    .help("样式、位置、缩放和不透明度同步到当前草稿的口播字幕，也支持在预览里拖动和缩放")
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("内容").font(.system(size: 11)).foregroundStyle(Style.secondary)
                TextEditor(text: binding(\.content))
                    .font(.system(size: 13))
                    .foregroundStyle(Style.ink)
                    .scrollContentBackground(.hidden)
                    .frame(minHeight: 68, idealHeight: 88, maxHeight: 115)
                    .padding(6)
                    .background(Style.white, in: RoundedRectangle(cornerRadius: 7))
                    .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(Style.line).allowsHitTesting(false) }
                    .accessibilityLabel("文本内容")
            }

            HStack {
                Text("字体")
                FontFamilyPicker(selection: binding(\.fontFamily))
            }

            HStack {
                Text("大小")
                Spacer()
                TextField("大小", value: binding(\.fontSize), format: .number.grouping(.never))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 60)
                    .accessibilityLabel("字体大小")
                Text("px").foregroundStyle(Style.secondary).accessibilityHidden(true)
                Stepper("字体大小", value: binding(\.fontSize), in: 6...1000)
                    .labelsHidden()
            }

            effectRow("阴影", enabled: \.shadow, strength: \.shadowStrength, range: OKutCore.TextStyle.shadowStrengthRange)
            effectRow("加粗", enabled: \.bold, strength: \.boldStrength, range: OKutCore.TextStyle.boldStrengthRange)

            Divider().overlay(Style.line)
            adjustmentSection
        }
        .font(.system(size: 12))
        .foregroundStyle(Style.ink)
        .onDisappear { if adjustingEffect { finishEffectAdjustment() } }
    }

    private var isSpeechCaption: Bool { clip.clip.textStyle?.isSpeechCaption == true }
    private var transform: TextTransform { clip.clip.textStyle?.transform ?? TextTransform() }

    private func effectRow(_ label: String, enabled: WritableKeyPath<OKutCore.TextStyle, Bool>,
                           strength: WritableKeyPath<OKutCore.TextStyle, Double>, range: ClosedRange<Double>) -> some View {
        let isOn = binding(enabled)
        let amount = Binding {
            binding(strength).wrappedValue
        } set: { value in
            editor.editText(clip.id, strength, to: value, isAdjusting: adjustingEffect)
        }
        let percent = "\(Int(amount.wrappedValue.rounded()))%"
        return HStack(spacing: 8) {
            Toggle(label, isOn: isOn)
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(Style.gold)
                .fixedSize()
            if isOn.wrappedValue {
                EditorSlider(value: amount, range: range, label: "\(label)程度", compact: true, valueDescription: percent) { active in
                    if active { adjustingEffect = true } else { finishEffectAdjustment() }
                }
                .frame(minWidth: 32, maxWidth: .infinity)
                Text(percent)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Style.secondary)
                    .frame(width: 33, alignment: .trailing)
                    .accessibilityHidden(true)
            } else {
                Spacer(minLength: 0)
            }
        }
    }

    private func finishEffectAdjustment() {
        adjustingEffect = false
        editor.finishPictureAdjustment()
    }

    private var adjustmentSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("基本调整", systemImage: "move.3d")
                .font(.system(size: 12, weight: .semibold))
            HStack(spacing: 5) {
                Text("位置")
                    .foregroundStyle(Style.secondary)
                    .frame(width: 29, alignment: .leading)
                PictureNumberField(label: "文本位置 X", value: transform.x, range: TextTransform.positionRange,
                                   prefix: "X", decimals: 1) { value in
                    changeTransform(x: value)
                }
                // The renderer stores offsets in top-left canvas coordinates.
                PictureNumberField(label: "文本位置 Y", value: transform.y == 0 ? 0 : -transform.y, range: TextTransform.positionRange,
                                   prefix: "Y", decimals: 1) { value in
                    changeTransform(y: -value)
                }
            }
            HStack(spacing: 5) {
                Text("缩放")
                    .foregroundStyle(Style.secondary)
                    .frame(width: 29, alignment: .leading)
                EditorSlider(value: Binding(get: { transform.scale }, set: { changeTransform(scale: ($0 * 2).rounded() / 2) }),
                             range: TextTransform.scaleRange, label: "文本缩放滑块", compact: true)
                    .frame(minWidth: 33, maxWidth: .infinity)
                PictureNumberField(label: "文本缩放", value: transform.scale, range: TextTransform.scaleRange,
                                   suffix: "%", decimals: 1, canScrub: true) { value in
                    changeTransform(scale: value)
                }
            }
            opacityRow
        }
    }

    private var opacityRow: some View {
        let value = clip.clip.textStyle?.opacity ?? 100
        let set: (Double) -> Void = { percent in
            editor.editText(clip.id, \.opacity, to: percent,
                            isAdjusting: adjustingEffect || NSApp.currentEvent?.type == .leftMouseDragged)
        }
        return HStack(spacing: 5) {
            Text("不透明度").foregroundStyle(Style.secondary).fixedSize()
            EditorSlider(value: Binding(get: { value }, set: { set($0.rounded()) }),
                         range: VideoAdjustments.opacityRange, label: "文本不透明度滑块", compact: true, onEditingChanged: { active in
                if active { adjustingEffect = true } else { finishEffectAdjustment() }
            })
            .frame(minWidth: 33, maxWidth: .infinity)
            PictureNumberField(label: "文本不透明度", value: value, range: VideoAdjustments.opacityRange,
                               suffix: "%", decimals: 1, canScrub: true, commit: set)
        }
    }

    private func changeTransform(x: Double? = nil, y: Double? = nil, scale: Double? = nil) {
        let current = editor.selectedClip?.clip.textStyle?.transform ?? transform
        editor.setTextTransform(clip.id, to: TextTransform(x: x ?? current.x, y: y ?? current.y, scale: scale ?? current.scale))
    }

    private func binding<Value>(_ key: WritableKeyPath<OKutCore.TextStyle, Value>) -> Binding<Value> {
        Binding {
            (editor.selectedClip?.clip.textStyle ?? clip.clip.textStyle ?? OKutCore.TextStyle())[keyPath: key]
        } set: {
            editor.editText(clip.id, key, to: $0)
        }
    }
}

/// Keep the selected name available immediately. AppKit asks for the complete menu when it opens.
struct FontFamilyPicker: NSViewRepresentable {
    @Binding var selection: String
    var mixed = false

    final class Button: NSPopUpButton {
        private static let families = NSFontManager.shared.availableFontFamilies.sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        private var loaded = false
        var onSelect: ((String) -> Void)?

        init() {
            super.init(frame: .zero, pullsDown: false)
            controlSize = .small
            font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            setAccessibilityLabel("字体")
            setContentHuggingPriority(.defaultLow, for: .horizontal)
            setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            target = self
            action = #selector(changed)
            NotificationCenter.default.addObserver(self, selector: #selector(opening),
                                                   name: NSPopUpButton.willPopUpNotification, object: self)
        }

        required init?(coder: NSCoder) { nil }

        func show(_ family: String, mixed: Bool) {
            if mixed {
                if menu?.item(withTag: -2) == nil {
                    let item = NSMenuItem(title: "–", action: nil, keyEquivalent: "")
                    item.tag = -2
                    menu?.insertItem(item, at: 0)
                }
                selectItem(withTag: -2)
                return
            }
            if let item = menu?.item(withTag: -2) { menu?.removeItem(item) }
            guard selectedItem?.representedObject as? String != family else { return }
            if !loaded { removeAllItems() }
            var index = indexOfItem(withRepresentedObject: family)
            if index < 0 { index = appendFamily(family) }
            selectItem(at: index)
        }

        @discardableResult private func appendFamily(_ family: String) -> Int {
            let item = NSMenuItem(title: family.isEmpty ? "苹方中黑（默认）" : family, action: nil, keyEquivalent: "")
            item.representedObject = family
            menu?.addItem(item)
            return numberOfItems - 1
        }

        @objc private func opening() {
            guard !loaded else { return }
            loaded = true
            let mixed = selectedItem?.tag == -2
            let current = selectedItem?.representedObject as? String ?? ""
            removeAllItems()
            appendFamily("")
            if !current.isEmpty, !Self.families.contains(current) { appendFamily(current) }
            for family in Self.families { appendFamily(family) }
            show(current, mixed: mixed)
        }

        @objc private func changed() {
            if let name = selectedItem?.representedObject as? String { onSelect?(name) }
        }
    }

    func makeNSView(context: Context) -> Button { Button() }

    func updateNSView(_ button: Button, context: Context) {
        button.onSelect = { selection = $0 }
        button.show(selection, mixed: mixed)
    }
}

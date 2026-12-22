import OKutCore
import SwiftUI

extension BatchInspector {
    private func style(_ item: PlacedClip) -> OKutCore.TextStyle { item.clip.textStyle ?? OKutCore.TextStyle() }

    private func changeText(_ name: String, _ change: (inout OKutCore.TextStyle) -> Void) {
        editor.editInspector(group, field: name) { clip, _ in clip.updateText(change) }
    }

    var textBasics: some View {
        let content = group.field { style($0).content }
        let font = group.field { style($0).fontFamily }
        return Group {
            BatchStringField(label: "文本内容", value: content.value, mixed: content.mixed) { value in
                changeText("内容") { $0.content = value }
            }
            HStack {
                Text("字体")
                FontFamilyPicker(selection: Binding(get: { font.value }, set: { value in
                    changeText("字体") { $0.fontFamily = value }
                }), mixed: font.mixed)
            }
            number("字体大小", range: 6...1000, unit: "px", decimals: 0, read: { Double(style($0).fontSize) }) { value in
                changeText("字体大小") { $0.fontSize = Int(value.rounded()) }
            }
            effect("阴影", \.shadow, strength: \.shadowStrength, range: OKutCore.TextStyle.shadowStrengthRange)
            effect("加粗", \.bold, strength: \.boldStrength, range: OKutCore.TextStyle.boldStrengthRange)
            Divider()
            Label("基本调整", systemImage: "move.3d")
                .font(.system(size: 12, weight: .semibold))
            number("位置 X", range: TextTransform.positionRange, unit: "px", read: { style($0).transform.x }) { value in
                changeText("位置 X") { s in s.transform = .init(x: value, y: s.transform.y, scale: s.transform.scale) }
            }
            number("位置 Y", range: TextTransform.positionRange, unit: "px", read: { -style($0).transform.y }) { value in
                changeText("位置 Y") { s in s.transform = .init(x: s.transform.x, y: -value, scale: s.transform.scale) }
            }
            number("缩放", range: TextTransform.scaleRange, unit: "%", slider: true, read: { style($0).transform.scale }) { value in
                changeText("缩放") { s in s.transform = .init(x: s.transform.x, y: s.transform.y, scale: value) }
            }
            number("不透明度", range: VideoAdjustments.opacityRange, unit: "%", slider: true, read: { style($0).opacity }) { value in
                changeText("不透明度") { $0.opacity = value }
            }
        }
    }

    @ViewBuilder private func effect(_ label: String, _ enabled: WritableKeyPath<OKutCore.TextStyle, Bool>,
                                     strength: WritableKeyPath<OKutCore.TextStyle, Double>, range: ClosedRange<Double>) -> some View {
        flag(label, read: { style($0)[keyPath: enabled] }) { value in changeText(label) { $0[keyPath: enabled] = value } }
        if group.clips.contains(where: { style($0)[keyPath: enabled] }) {
            number(label + "程度", range: range, unit: "%", slider: true, read: { style($0)[keyPath: strength] }) { value in
                changeText(label + "程度") { $0[keyPath: strength] = value }
            }
        }
    }
}

struct BatchStringField: View {
    let label: String
    let value: String
    let mixed: Bool
    let commit: (String) -> Void
    @State private var typed: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).foregroundStyle(Style.secondary)
            TextField(mixed ? "–" : "", text: Binding(get: { typed ?? (mixed ? "" : value) }, set: { typed = $0 }), axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1...5).focused($focused)
                .accessibilityLabel(label)
                .onSubmit { finish(); focused = false }
                .onChange(of: focused) { if !focused { finish() } }
        }
    }

    private func finish() {
        if let typed, mixed || typed != value { commit(typed) }
        typed = nil
    }
}

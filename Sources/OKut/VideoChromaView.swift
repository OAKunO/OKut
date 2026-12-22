import AppKit
import OKutCore
import SwiftUI

struct VideoChromaView: View {
    let editor: Editor
    let clip: PlacedClip

    private var settings: ChromaKeySettings { clip.clip.videoAdjustments?.chromaKey ?? ChromaKeySettings() }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("色度抠像").font(.system(size: 12, weight: .semibold))
                Spacer()
                Toggle("启用色度抠像", isOn: binding(\.enabled))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .tint(Style.gold)
            }
            HStack(spacing: 6) {
                Button("绿幕") { changeColor(.greenScreen) }.buttonStyle(QuietButtonStyle())
                Button("蓝幕") { changeColor(.blueScreen) }.buttonStyle(QuietButtonStyle())
                Spacer(minLength: 0)
                ColorPicker("背景颜色", selection: selectedColor, supportsOpacity: false)
                    .labelsHidden()
                    .controlSize(.small)
                    .help("选择要移除的背景颜色")
            }
            knob("容差", property: \.tolerance, limit: 0.45)
            knob("边缘柔化", property: \.feather, limit: 0.30)
            Text(settings.enabled ? "移除选定颜色，露出下方轨道的画面。" : "选择背景色并开启抠像。")
                .font(.system(size: 11))
                .foregroundStyle(Style.muted)
        }
        .foregroundStyle(Style.ink)
    }

    private func knob(_ name: String, property: WritableKeyPath<ChromaKeySettings, Double>, limit: Double) -> some View {
        HStack(spacing: 6) {
            Text(name).font(.system(size: 11, weight: .medium))
                .frame(width: 48, alignment: .leading)
            EditorSlider(value: binding(property), range: 0...limit, label: name, compact: true)
            Text("\(Int((settings[keyPath: property] * 100).rounded()))%")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .frame(width: 33, alignment: .trailing)
                .accessibilityHidden(true)
        }
    }

    private var selectedColor: Binding<Color> {
        Binding {
            let rgb = settings.color
            return Color(.sRGB, red: rgb.red, green: rgb.green, blue: rgb.blue)
        } set: { color in
            guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
            changeColor(.init(red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent))
        }
    }

    private func changeColor(_ color: ChromaKeySettings.Color) {
        change { $0.color = color }
    }

    private func binding<Value>(_ key: WritableKeyPath<ChromaKeySettings, Value>) -> Binding<Value> {
        Binding(get: { settings[keyPath: key] }, set: { value in change { $0[keyPath: key] = value } })
    }

    private func change(_ edit: (inout ChromaKeySettings) -> Void) {
        editor.editVideo(clip.id) { settings, _ in
            var state = settings.chromaKey ?? ChromaKeySettings()
            edit(&state)
            settings.chromaKey = state == ChromaKeySettings() ? nil : state
        }
    }
}

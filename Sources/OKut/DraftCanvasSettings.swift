import OKutCore
import SwiftUI

struct DraftCanvasSettings: View {
    @Environment(\.dismiss) private var dismiss
    @State private var width: String
    @State private var height: String
    @State private var fps: String

    private let canvas: OKutCore.Canvas
    private let canRestoreAutomatic: Bool
    private let apply: (OKutCore.Canvas?) -> Void

    init(canvas: OKutCore.Canvas, canRestoreAutomatic: Bool, apply: @escaping (OKutCore.Canvas?) -> Void) {
        self.canvas = canvas
        self.canRestoreAutomatic = canRestoreAutomatic
        self.apply = apply
        _width = State(initialValue: String(canvas.width))
        _height = State(initialValue: String(canvas.height))
        _fps = State(initialValue: canvas.frameRateLabel)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 19) {
            Text("编辑草稿参数")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Style.ink)
            HStack(spacing: 12) {
                field("画布宽度", unit: "px", text: $width)
                field("画布高度", unit: "px", text: $height)
            }
            field("帧率", unit: "fps", text: $fps)
            Text(validationMessage ?? "这些设置同时应用于时间线预览和导出。")
                .font(.system(size: 11))
                .foregroundStyle(validationMessage == nil ? Style.muted : Style.warning)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("跟随首个片段") { commit(nil) }
                    .buttonStyle(QuietButtonStyle())
                    .disabled(!canRestoreAutomatic)
                Spacer(minLength: 8)
                Button("取消") { dismiss() }
                    .buttonStyle(QuietButtonStyle())
                    .keyboardShortcut(.cancelAction)
                Button("应用") { if let editedCanvas { commit(editedCanvas) } }
                    .buttonStyle(WarmButtonStyle(prominent: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(editedCanvas == nil)
            }
        }
        .padding(22)
        .frame(width: 404)
        .background(Style.white)
    }

    private func field(_ label: String, unit: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Style.ink)
            HStack(spacing: 7) {
                TextField(label, text: text)
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .accessibilityLabel(label)
                Text(unit)
                    .foregroundStyle(Style.muted)
                    .font(.system(size: 10))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 9)
            .frame(height: 32)
            .background(Style.surface, in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Style.line, lineWidth: 1).allowsHitTesting(false) }
        }
    }

    private func dimension(_ text: String, original: Int) -> Int? {
        guard let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              value == original || ((16...4096).contains(value) && value.isMultiple(of: 2)) else { return nil }
        return value
    }

    private var frameTicks: Int64? {
        let input = fps.trimmingCharacters(in: .whitespacesAndNewlines)
        if input == canvas.frameRateLabel { return canvas.frameTicks }
        guard let value = Double(input.replacingOccurrences(of: ",", with: ".")),
              (1...Double(OKutCore.Canvas.maximumOutputFrameRate)).contains(value) else { return nil }
        return Int64((Double(EditTime.scale) / value).rounded())
    }

    private var editedCanvas: OKutCore.Canvas? {
        guard let w = dimension(width, original: canvas.width),
              let h = dimension(height, original: canvas.height),
              let frameTicks else { return nil }
        return OKutCore.Canvas(width: w, height: h, frameTicks: frameTicks)
    }

    private var validationMessage: String? {
        if dimension(width, original: canvas.width) == nil || dimension(height, original: canvas.height) == nil {
            return "画布宽高请填 16–4096 的偶数像素。"
        }
        if frameTicks == nil { return "帧率请填 1–\(OKutCore.Canvas.maximumOutputFrameRate) fps。" }
        return nil
    }

    private func commit(_ canvas: OKutCore.Canvas?) {
        apply(canvas)
        dismiss()
    }
}

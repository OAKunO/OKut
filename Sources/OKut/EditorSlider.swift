import OKutCore
import SwiftUI

struct EditorSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let label: String
    var compact = false
    var mixed = false
    var trackColors: [Color]? = nil
    var presets: [Double] = []
    var presetLabel: (Double) -> String = { "\(Int($0))X" }
    var valueDescription: String? = nil
    var onEditingChanged: (Bool) -> Void = { _ in }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @GestureState private var dragging = false
    @State private var dragOffset: Double?

    private static let trackInset = 8.0
    private static let jumpAnimation: Animation = {
        let curve = KeyframePreset.cubicInOut.curve
        return .timingCurve(curve.x1, curve.y1, curve.x2, curve.y2, duration: 0.24)
    }()

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geometry in
                let length = max(1, geometry.size.width - 2 * Self.trackInset)
                track(length: length, height: geometry.size.height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(drag(in: length).exclusively(before: tap(in: length)))
                    .focusable()
                    .onMoveCommand { direction in
                        switch direction {
                        case .left, .down: jump(to: value - keyboardStep)
                        case .right, .up: jump(to: value + keyboardStep)
                        @unknown default: break
                        }
                    }
                    .accessibilityRepresentation {
                        let control = Slider(value: Binding(get: { value }, set: { jump(to: $0) }), in: range) { Text(label) }
                        if mixed { control.accessibilityValue("–") } else if let valueDescription { control.accessibilityValue(valueDescription) } else { control }
                    }
            }
            .frame(height: compact ? 18 : 25)
            if !presets.isEmpty { presetLabels }
        }
        .opacity(isEnabled ? 1 : 0.48)
        .onChange(of: dragging) { _, active in if !active { endDrag() } }
    }

    private var keyboardStep: Double { (range.upperBound - range.lowerBound) / 100 }

    private func track(length: Double, height: Double) -> some View {
        let mid = height / 2
        let trackHeight = compact ? 2.5 : 3
        let fill = length * fraction(for: value)
        return ZStack(alignment: .topLeading) {
            if let trackColors {
                Capsule().fill(LinearGradient(colors: trackColors, startPoint: .leading, endPoint: .trailing))
                    .frame(width: length, height: trackHeight)
                    .position(x: Self.trackInset + length / 2, y: mid)
            } else {
                Capsule().fill(Style.lineStrong)
                    .frame(width: length, height: trackHeight)
                    .position(x: Self.trackInset + length / 2, y: mid)
                Capsule().fill(Style.gold)
                    .frame(width: mixed ? 0 : fill, height: trackHeight)
                    .position(x: Self.trackInset + fill / 2, y: mid)
            }
            ForEach(presets, id: \.self) { preset in
                Rectangle().fill(Style.muted)
                    .frame(width: 1, height: 7)
                    .position(x: x(for: preset, length: length), y: mid)
            }
            SliderThumb()
                .fill(Style.white)
                .overlay { SliderThumb().stroke(Style.handle, lineWidth: 0.75) }
                .shadow(color: Style.ink.opacity(0.13), radius: 1, y: 1)
                .frame(width: compact ? 8 : 9, height: compact ? 11 : 14)
                .position(x: Self.trackInset + fill, y: mid)
                .opacity(mixed ? 0 : 1)
        }
        .transaction { transaction in
            if transaction[SliderJump.self] && !reduceMotion { transaction.animation = Self.jumpAnimation }
        }
    }

    private var presetLabels: some View {
        GeometryReader { geometry in
            let length = max(1, geometry.size.width - 2 * Self.trackInset)
            ForEach(presets, id: \.self) { preset in
                let selected = !mixed && abs(value - preset) < 0.001
                Button { jump(to: preset) } label: {
                    Text(presetLabel(preset))
                        .font(.system(size: 9, weight: selected ? .semibold : .medium, design: .monospaced))
                        .foregroundStyle(selected ? Style.gold : Style.muted)
                        .fixedSize()
                        .frame(width: preset < 10 ? min(16, length / 10) : 19, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .position(x: x(for: preset, length: length), y: 7)
            }
        }
        .frame(height: 14)
    }

    private func fraction(for input: Double) -> Double {
        min(1, max(0, (input - range.lowerBound) / (range.upperBound - range.lowerBound)))
    }

    private func x(for input: Double, length: Double) -> Double {
        Self.trackInset + fraction(for: input) * length
    }

    private func value(at x: Double, length: Double) -> Double {
        let fraction = min(1, max(0, (x - Self.trackInset) / length))
        return range.lowerBound + fraction * (range.upperBound - range.lowerBound)
    }

    private func tap(in length: Double) -> some Gesture {
        SpatialTapGesture().onEnded { tap in
            let x = tap.location.x
            let preset = presets.first { abs(self.x(for: $0, length: length) - x) <= 3 }
            jump(to: preset ?? value(at: x, length: length))
        }
    }

    private func drag(in length: Double) -> some Gesture {
        DragGesture(minimumDistance: 3)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { drag in
                if dragOffset == nil {
                    let distance = drag.startLocation.x - x(for: value, length: length)
                    dragOffset = abs(distance) <= 6 ? distance : 0
                    onEditingChanged(true)
                }
                value = value(at: drag.location.x - (dragOffset ?? 0), length: length)
            }
            .onEnded { _ in endDrag() }
    }

    private func endDrag() {
        guard dragOffset != nil else { return }
        dragOffset = nil
        onEditingChanged(false)
    }

    private func jump(to input: Double) {
        let target = min(range.upperBound, max(range.lowerBound, input))
        guard isEnabled, mixed || target != value else { return }
        onEditingChanged(true)
        Self.animateJump { value = target }
        onEditingChanged(false)
    }

    static func animateJump(_ change: () -> Void) {
        var transaction = Transaction()
        transaction[SliderJump.self] = true
        withTransaction(transaction, change)
    }
}

private struct SliderJump: TransactionKey {
    static let defaultValue = false
}

private struct SliderThumb: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.midX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
            path.closeSubpath()
        }
    }
}

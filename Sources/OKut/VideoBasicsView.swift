import OKutCore
import SwiftUI

struct VideoBasicsView: View {
    let editor: Editor
    let clip: PlacedClip
    @State private var expanded = true
    @State private var corner = PictureCorner.all

    private var settings: VideoAdjustments { clip.clip.videoAdjustments ?? VideoAdjustments() }
    private var time: Int64 { editor.videoFrame(in: clip) }
    private var values: PictureValues { settings.sample(at: time) }
    private static let geometryChannels: [PictureChannel] = [.width, .height, .position, .rotation, .corners]

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack(spacing: 4) {
                Button { expanded.toggle() } label: {
                    Label("位置大小", systemImage: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? "展开" : "折叠")
                Spacer(minLength: 0)
                pictureIcon("arrow.counterclockwise", "重置位置大小") {
                    editor.editVideo(clip.id, bringIntoView: false) { settings, _ in
                        settings.resetGeometry()
                    }
                }.disabled(!hasBasicEdits)
                keys(Self.geometryChannels, label: "位置大小")
            }
            if expanded {
                scaleRow(width: true)
                if !settings.keepsAspectRatio { scaleRow(width: false) }
                HStack {
                    caption("等比缩放").accessibilityHidden(true)
                    Spacer()
                    Toggle("等比缩放", isOn: Binding(get: { settings.keepsAspectRatio }, set: { value in
                        editor.editVideo(clip.id, bringIntoView: false) { settings, _ in settings.keepsAspectRatio = value }
                    }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .tint(Style.gold)
                }
                .padding(.vertical, 2)
                positionRow
                rotationRow
                cornersRow
                PictureAlignmentBar(editor: editor)
            }
            effectRow("不透明度", value: values.opacity, range: VideoAdjustments.opacityRange,
                      key: \.opacity, channel: .opacity)
            effectRow("模糊程度", value: values.blur, range: VideoAdjustments.blurRange,
                      key: \.blur, channel: .blur)
        }
        .foregroundStyle(Style.ink)
    }

    private var hasBasicEdits: Bool {
        var basics = settings
        basics.chromaKey = nil
        basics.mask = nil
        basics.grade = ColorGrade()
        basics.perspective = PicturePerspective()
        basics.blur = Keyframed(0)
        basics.opacity = Keyframed(100)
        return basics != VideoAdjustments()
    }

    private func effectRow(_ label: String, value: Double, range: ClosedRange<Double>,
                           key: WritableKeyPath<VideoAdjustments, Keyframed<Double>>, channel: PictureChannel) -> some View {
        let set: (Double) -> Void = { value in
            editor.editVideo(clip.id) { $0[keyPath: key].edit(value, at: $1) }
        }
        return HStack(spacing: 4) {
            caption(label)
            EditorSlider(value: Binding(get: { value }, set: { set($0.rounded()) }),
                         range: range, label: "\(label)滑块", compact: true)
                .frame(minWidth: 33, maxWidth: .infinity)
            PictureNumberField(label: label, value: value, range: range,
                               suffix: "%", decimals: 1, canScrub: true, commit: set)
                .fixedSize()
            keys([channel], label: label)
        }
    }

    private func scaleRow(width: Bool) -> some View {
        let label = settings.keepsAspectRatio ? "缩放" : (width ? "缩放宽度" : "缩放高度")
        let value = width ? values.width : values.height
        let set: (Double) -> Void = { value in
            editor.editVideo(clip.id) { $0.scale(width: width, to: value, at: $1) }
        }
        return HStack(spacing: 4) {
            caption(label)
            EditorSlider(value: Binding(get: { value }, set: { set(($0 * 2).rounded() / 2) }),
                         range: VideoAdjustments.scaleRange, label: "\(label)滑块", compact: true)
                .frame(minWidth: 33, maxWidth: .infinity)
            PictureNumberField(label: label, value: value, range: VideoAdjustments.scaleRange,
                               suffix: "%", decimals: 1, canScrub: true, commit: set)
                .fixedSize()
            keys(settings.keepsAspectRatio ? [.width, .height] : [width ? .width : .height], label: label)
        }
    }

    private var positionRow: some View {
        HStack(spacing: 4) {
            caption("位置")
                .frame(maxWidth: .infinity, alignment: .leading)
            positionField(\.x, label: "位置 X", prefix: "X")
                .fixedSize()
            positionField(\.inspectorY, label: "位置 Y", prefix: "Y")
                .help("以画布中心为 0。增大 Y 向上移动，减小 Y 向下移动。")
                .fixedSize()
            keys([.position], label: "位置")
        }
    }

    private func positionField(_ axis: WritableKeyPath<PicturePosition, Double>, label: String, prefix: String) -> some View {
        let offset = values.position[keyPath: axis]
        return PictureNumberField(label: label, value: offset, range: VideoAdjustments.positionRange,
                           prefix: prefix, decimals: 1) { value in
            editor.editVideo(clip.id) { settings, time in
                var position = settings.position.value(at: time)
                position[keyPath: axis] = value
                settings.position.edit(position, at: time)
            }
        }
    }

    private var rotationRow: some View {
        let set: (Double) -> Void = { value in
            editor.editVideo(clip.id) { $0.rotation.edit(value, at: $1) }
        }
        return HStack(spacing: 4) {
            caption("旋转")
            Spacer(minLength: 1)
            PictureNumberField(label: "旋转角度", value: values.rotation, range: VideoAdjustments.rotationRange,
                               suffix: "°", decimals: 2, commit: set)
            RotationDial(angle: values.rotation, change: set)
            keys([.rotation], label: "旋转")
        }
    }

    private var cornersRow: some View {
        HStack(spacing: 4) {
            caption("圆角")
            Spacer(minLength: 1)
            PictureNumberField(label: "圆角半径", value: values.corners[corner], range: VideoAdjustments.cornerRange,
                               decimals: 1, mixed: corner == .all && !PictureCorner.allCases.dropFirst().allSatisfy {
                values.corners[$0] == values.corners.topLeft
            }) { value in
                editor.editVideo(clip.id) { settings, time in
                    var radii = settings.corners.value(at: time)
                    radii[corner] = value
                    settings.corners.edit(radii, at: time)
                }
            }
            Menu {
                Picker("圆角范围", selection: $corner) {
                    ForEach(PictureCorner.allCases) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
            } label: {
                Image(systemName: corner == .all ? "square.dashed" : "rectangle.roundedtop")
                    .font(.system(size: 11))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .frame(width: 23)
            .help("圆角范围 · \(corner.title)")
            .accessibilityLabel("圆角范围")
            .accessibilityValue(corner.title)
            keys([.corners], label: "圆角")
        }
    }

    private func keys(_ channels: [PictureChannel], label: String) -> some View {
        PictureKeyControls(editor: editor, clip: clip, channels: channels, label: label)
    }

    private func caption(_ label: String) -> some View {
        Text(label)
            .font(.system(size: 11, weight: .medium))
            .lineLimit(1)
            .fixedSize()
    }
}

struct PictureAlignmentBar: View {
    let editor: Editor

    var body: some View {
        HStack(spacing: 1) {
            ForEach(PictureAlignment.allCases, id: \.self) { alignment in
                pictureIcon(alignment.symbol, alignment.title, span: 19) { editor.alignVideo(alignment) }
            }
            Rectangle().fill(Style.lineStrong).frame(width: 1, height: 13).padding(.horizontal, 3)
            pictureIcon("distribute.horizontal", "水平等距分布", span: 19) { editor.distributeVideo(horizontally: true) }
                .disabled(!editor.canDistributeVideo)
                .help("在同一帧用 ⌘ 多选至少三个视频片段后水平等距分布")
            pictureIcon("distribute.vertical", "垂直等距分布", span: 19) { editor.distributeVideo(horizontally: false) }
                .disabled(!editor.canDistributeVideo)
                .help("在同一帧用 ⌘ 多选至少三个视频片段后垂直等距分布")
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 3)
        .padding(.vertical, 2)
        .background(Style.surface, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("画面对齐与分布")
    }
}

struct PictureKeyControls: View {
    let editor: Editor
    let clip: PlacedClip
    let channels: [PictureChannel]
    let label: String
    var showsNavigation = true

    var body: some View {
        let settings = clip.clip.videoAdjustments ?? VideoAdjustments()
        let time = editor.videoFrame(in: clip)
        let samples = channels.map { settings.keyTimes(for: $0) }
        let frame = editor.timelineTime
        let times = Set(samples.flatMap { $0 }.compactMap { editor.videoKeyTime(in: clip, localTime: $0) })
        let previous = times.filter { $0 < frame }.max()
        let next = times.filter { $0 > frame }.min()
        let atKey = samples.allSatisfy { keys in
            keys.contains { editor.videoKeyTime(in: clip, localTime: $0) == frame }
        }
        return HStack(spacing: 0) {
            if showsNavigation {
                pictureIcon("chevron.left", "\(label) · 上一个关键帧", span: 15) {
                    if let previous { editor.scrubTimeline(to: previous) }
                }.disabled(previous == nil)
            }
            pictureIcon(atKey ? "diamond.fill" : "diamond", "\(label) · \(atKey ? "删除" : "添加")关键帧", span: 15, active: atKey) {
                editor.editVideo(clip.id) { $0.toggleKeys(for: channels, at: $1) }
            }
            .disabled(editor.videoKeyTime(in: clip, localTime: time) == nil)
            if showsNavigation {
                pictureIcon("chevron.right", "\(label) · 下一个关键帧", span: 15) {
                    if let next { editor.scrubTimeline(to: next) }
                }.disabled(next == nil)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

func pictureIcon(_ symbol: String, _ label: String, span: Double = 18, active: Bool = false,
                  action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Image(systemName: symbol)
            .font(.system(size: 10, weight: .medium))
            .frame(width: span, height: 23)
            .contentShape(Rectangle())
    }
    .buttonStyle(PictureIconStyle(active: active))
    .help(label)
    .accessibilityLabel(label)
}

struct PictureNumberField: View {
    let label: String
    let value: Double
    let range: ClosedRange<Double>
    var prefix = ""
    var suffix = ""
    var decimals = 0
    var expandsInput = false
    var mixed = false
    var arrowStep = 1.0
    var canScrub = false
    var usesDecibels = false
    let commit: (Double) -> Void

    @State private var text = ""
    @State private var scrubStart: Double?
    @GestureState private var isScrubbing = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 2) {
            if !prefix.isEmpty {
                Text(prefix).foregroundStyle(Style.muted).accessibilityHidden(true)
            }
            HStack(spacing: 2) {
                numberInput
                    .allowsHitTesting(!canScrub || focused)
                if !suffix.isEmpty {
                    Text(suffix).foregroundStyle(Style.muted).accessibilityHidden(true)
                }
            }
            .frame(height: 25)
            .overlay {
                if canScrub && !focused {
                    Color.clear
                        .contentShape(Rectangle())
                        .pointerStyle(isScrubbing ? .grabActive : .columnResize)
                        .gesture(scrubGesture.exclusively(before: TapGesture().onEnded { focused = true }))
                        .onChange(of: isScrubbing) { if !isScrubbing { scrubStart = nil } }
                        .help("左右拖动调整数值，点击可输入")
                        .accessibilityHidden(true)
                }
            }
            VStack(spacing: 0) {
                step("chevron.up", direction: 1)
                step("chevron.down", direction: -1)
            }
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .padding(.leading, 4)
        .padding(.trailing, 2)
        .frame(height: 25)
        .background(Style.surface, in: RoundedRectangle(cornerRadius: 5))
        .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(focused ? Style.gold : Style.line, lineWidth: 1).allowsHitTesting(false) }
    }

    private var numberInput: some View {
        let width: CGFloat = usesDecibels ? 46 : (prefix.isEmpty ? 33 : 34)
        return TextField(mixed && !focused ? "—" : "", text: $text)
            .textFieldStyle(.plain)
            .multilineTextAlignment(.trailing)
            .frame(minWidth: expandsInput ? 24 : width, idealWidth: width, maxWidth: expandsInput ? .infinity : width)
            .focused($focused)
            .accessibilityLabel(label)
            .onSubmit { focused = false }
            .onChange(of: focused) { _, focused in
                if focused {
                    if mixed { text = "" }
                } else {
                    apply()
                }
            }
            .onAppear(perform: refresh)
            .onChange(of: value) { if !focused { refresh() } }
            .onChange(of: mixed) { if !focused { refresh() } }
    }

    private var scrubGesture: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .updating($isScrubbing) { _, active, _ in active = true }
            .onChanged { drag in
                let translation = drag.translation
                if scrubStart == nil {
                    guard abs(translation.width) > abs(translation.height) else { return }
                    scrubStart = value
                }
                guard let scrubStart else { return }
                let change = (translation.width * 2).rounded() / 2
                let result = offset(scrubStart, by: change)
                if result != value { commit(result) }
            }
    }

    private var format: FloatingPointFormatStyle<Double> { .number.grouping(.never).precision(.fractionLength(0...decimals)) }

    private func display(_ number: Double) -> String {
        usesDecibels ? ClipGain.label(number) : number.formatted(format)
    }

    private func offset(_ number: Double, by delta: Double) -> Double {
        // The first upward step from mute is −96 dB. Finite values keep their normal step size.
        if usesDecibels && number == -.infinity {
            return delta > 0 ? min(range.upperBound, -97 + delta) : number
        }
        return min(range.upperBound, max(range.lowerBound, number + delta))
    }

    private func refresh() {
        text = mixed ? "" : display(value)
    }

    private func apply() {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = input.replacingOccurrences(of: "−", with: "-")
        let mute = usesDecibels && ["-∞", "-inf", "-infinity"].contains(normalized.lowercased())
        let parsed = mute ? -Double.infinity : (Double(normalized) ?? (try? format.parseStrategy.parse(input)))
        if let parsed, (mute || parsed.isFinite), mixed || input != display(value) {
            let result = min(range.upperBound, max(range.lowerBound, parsed))
            EditorSlider.animateJump { commit(result) }
            text = display(result)
        } else {
            refresh()
        }
    }

    private func step(_ symbol: String, direction: Double) -> some View {
        Button {
            let result = offset(value, by: direction * arrowStep)
            EditorSlider.animateJump { commit(result) }
            text = display(result)
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 7, weight: .bold))
                .frame(width: 14, height: 10)
                .contentShape(Rectangle())
        }
        .buttonStyle(PictureIconStyle())
        .accessibilityLabel("\(direction > 0 ? "增加" : "减少")\(label)")
    }
}

struct RotationDial: View {
    let angle: Double
    var diameter: CGFloat = 23
    let change: (Double) -> Void
    @State private var previous: Double?
    @State private var result = 0.0

    var body: some View {
        Circle().fill(Style.surface)
            .overlay { Circle().strokeBorder(Style.lineStrong, lineWidth: 1) }
            .overlay {
                Capsule().fill(Style.gold).frame(width: 6, height: 2)
                    .offset(x: diameter * 5 / 23)
                    .rotationEffect(.degrees(angle))
            }
            .frame(width: diameter, height: diameter)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                let x = value.location.x - diameter / 2
                let y = value.location.y - diameter / 2
                guard hypot(x, y) > 3 else { return }
                let pointer = atan2(y, x) * 180 / .pi
                if let previous {
                    result += (pointer - previous).remainder(dividingBy: 360)
                } else {
                    result = angle + (pointer - angle).remainder(dividingBy: 360)
                }
                self.previous = pointer
                let range = VideoAdjustments.rotationRange
                result = min(range.upperBound, max(range.lowerBound, result))
                change((result * 100).rounded() / 100)
            }.onEnded { _ in previous = nil })
            .help("拖动旋转")
            .accessibilityHidden(true)
    }
}

private struct PictureIconStyle: ButtonStyle {
    var active = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(!enabled ? Style.handle : active ? Style.gold : Style.secondary)
            .background(configuration.isPressed ? Style.warm : Color.clear, in: RoundedRectangle(cornerRadius: 4))
    }
}

extension PictureCorner {
    var title: String {
        switch self {
        case .all: return "全部圆角"
        case .topLeft: return "左上角"
        case .topRight: return "右上角"
        case .bottomLeft: return "左下角"
        case .bottomRight: return "右下角"
        }
    }
}

private extension PictureAlignment {
    var title: String {
        switch self {
        case .left: return "左对齐"
        case .center: return "水平居中"
        case .right: return "右对齐"
        case .top: return "顶部对齐"
        case .middle: return "垂直居中"
        case .bottom: return "底部对齐"
        }
    }

    var symbol: String {
        switch self {
        case .left: return "align.horizontal.left"
        case .center: return "align.horizontal.center"
        case .right: return "align.horizontal.right"
        case .top: return "align.vertical.top"
        case .middle: return "align.vertical.center"
        case .bottom: return "align.vertical.bottom"
        }
    }
}

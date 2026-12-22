import OKutCore
import SwiftUI

struct ClipCurveView: View {
    enum Parameter: Hashable {
        case scale, channel(PictureChannel), speed, volume

        static func options(locked: Bool) -> [Self] {
            let independent = PictureChannel.allCases
            if locked {
                return [.scale] + independent.filter { $0 != .width && $0 != .height }.map(Self.channel)
            }
            return independent.map(Self.channel)
        }

        var title: String {
            switch self {
            case .scale: return "缩放"
            case .channel(let channel): return channel.title
            case .speed: return "倍速"
            case .volume: return "音量"
            }
        }

        func keyTimes(in clip: Clip) -> [Int64] {
            switch self {
            case .scale: return clip.videoAdjustments?.linkedScaleKeyTimes ?? []
            case .channel(let channel): return clip.videoAdjustments?.keyTimes(for: channel) ?? []
            case .speed: return clip.speed?.rate.keys.map(\.time) ?? []
            case .volume: return clip.audio?.volume.keys.map(\.time) ?? []
            }
        }

        @MainActor func timelineTime(_ local: Int64, in clip: PlacedClip, editor: Editor) -> Int64? {
            self == .speed ? editor.speedKeyTime(in: clip, sourceTime: local) : editor.videoKeyTime(in: clip, localTime: local)
        }
    }

    let editor: Editor
    let clip: PlacedClip
    let parameters: [Parameter]

    @State private var selectedParameter: Parameter?
    @State private var selectedTime: Int64?
    @State private var useIncoming = false

    private var settings: VideoAdjustments { clip.clip.videoAdjustments ?? VideoAdjustments() }
    private var parameter: Parameter { selectedParameter.flatMap { parameters.contains($0) ? $0 : nil } ?? parameters[0] }
    private var keys: [Int64] {
        parameter.keyTimes(in: clip.clip).filter { parameter.timelineTime($0, in: clip, editor: editor) != nil }
    }

    private var selected: Int64? {
        if let selectedTime, keys.contains(selectedTime) { return selectedTime }
        let time = editor.timelineTime
        return keys.min { abs(timelineTime($0) - time) < abs(timelineTime($1) - time) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("关键帧参数", selection: Binding(get: { parameter }, set: {
                selectedParameter = $0
                selectedTime = nil
                useIncoming = false
            })) {
                ForEach(parameters, id: \.self) { Text($0.title).tag($0) }
            }
            .controlSize(.small)

            if let selected {
                points(selected: selected)
                let (incoming, outgoing) = segments(around: selected)
                if let segment = useIncoming ? (incoming ?? outgoing) : (outgoing ?? incoming) {
                    segmentEditor(segment, canSwitch: incoming != nil && outgoing != nil)
                } else {
                    Text("添加第二个关键帧后可以编辑曲线。")
                        .font(.system(size: 11))
                        .foregroundStyle(Style.muted)
                }
            }
        }
        .foregroundStyle(Style.ink)
    }

    private func segments(around time: Int64) -> (KeyframeSegment?, KeyframeSegment?) {
        switch parameter {
        case .scale:
            let times = settings.linkedScaleKeyTimes
            let incoming = times.last { $0 < time }.map { settings.linkedScaleSegment(from: $0, to: time) }
            let outgoing = times.first { $0 > time }.map { settings.linkedScaleSegment(from: time, to: $0) }
            return (incoming, outgoing)
        case .channel(let channel):
            let segments = settings.segments(for: channel)
            return (segments.first { $0.end == time }, segments.first { $0.start == time })
        case .speed, .volume:
            let segments = (parameter == .speed ? clip.clip.speed?.rate.segments : clip.clip.audio?.volume.segments) ?? []
            return (segments.first { $0.end == time }, segments.first { $0.start == time })
        }
    }

    private func points(selected: Int64) -> some View {
        let index = keys.firstIndex(of: selected) ?? 0
        return VStack(spacing: 2) {
            GeometryReader { box in
                let span = max(1, box.size.width - 16)
                let first = timelineTime(keys.first ?? selected)
                let last = timelineTime(keys.last ?? selected)
                ZStack(alignment: .leading) {
                    Capsule().fill(Style.lineStrong).frame(height: 1).padding(.horizontal, 8)
                    ForEach(keys, id: \.self) { time in
                        Button { pick(time) } label: {
                            Image(systemName: time == selected ? "diamond.fill" : "diamond")
                                .font(.system(size: time == selected ? 10 : 8, weight: .semibold))
                                .foregroundStyle(time == selected ? Style.gold : Style.secondary)
                                .frame(width: 16, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("关键帧 \(label(at: time))"))
                        .position(x: 8 + span * (last == first ? 0.5 : Double(timelineTime(time) - first) / Double(last - first)), y: 11)
                        .zIndex(time == selected ? 1 : 0)
                    }
                }
            }
            .frame(height: 22)
            HStack {
                Button { if index > 0 { pick(keys[index - 1]) } } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(QuietButtonStyle()).disabled(index == 0).accessibilityLabel("上一个关键帧")
                Spacer(minLength: 2)
                Text("\(index + 1) / \(keys.count)   \(label(at: selected))")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                Spacer(minLength: 2)
                Button { if index + 1 < keys.count { pick(keys[index + 1]) } } label: { Image(systemName: "chevron.right") }
                    .buttonStyle(QuietButtonStyle()).disabled(index + 1 >= keys.count).accessibilityLabel("下一个关键帧")
            }
        }
        .padding(4)
        .background(Style.surface, in: RoundedRectangle(cornerRadius: 7))
    }

    private func segmentEditor(_ segment: KeyframeSegment, canSwitch: Bool) -> some View {
        let curve = segment.curve ?? KeyframePreset.linear.curve
        let name = KeyframePreset.allCases.first { $0.curve == curve }?.title ?? "自定义曲线"
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(segment.start == selected ? "后一段" : "前一段")
                    .font(.system(size: 11, weight: .medium))
                Spacer(minLength: 2)
                Menu {
                    ForEach(KeyframePreset.allCases) { preset in
                        Button(preset.title) { apply(preset.curve, to: segment) }
                    }
                } label: {
                    Text(name)
                        .font(.system(size: 11, weight: .medium))
                }
                .controlSize(.small)
                .accessibilityLabel("曲线预设")
                .accessibilityValue(name)
            }

            if canSwitch {
                Picker("区间", selection: $useIncoming) {
                    Text("前一段").tag(true)
                    Text("后一段").tag(false)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.mini)
            }
            TimingGraph(curve: curve) { apply($0, to: segment) }
                .id(segment.start)
            HStack {
                Text(label(at: segment.start))
                Spacer(minLength: 3)
                Text(label(at: segment.end))
            }
            .font(.system(size: 10, design: .monospaced))
            .foregroundStyle(Style.muted)
        }
    }

    private func pick(_ time: Int64) {
        selectedTime = time
        useIncoming = false
        editor.scrubTimeline(to: timelineTime(time))
    }

    private func apply(_ curve: KeyframeCurve, to segment: KeyframeSegment) {
        switch parameter {
        case .scale:
            editor.editVideo(clip.id, bringIntoView: false) { settings, _ in settings.setLinkedScaleCurve(curve, on: segment) }
        case .channel(let channel):
            editor.editVideo(clip.id, bringIntoView: false) { settings, _ in settings.setCurve(curve, for: channel, on: segment) }
        case .speed:
            editor.editSpeed(clip.id, followFrame: false) { settings, _ in
                settings.rate.setCurve(curve, from: segment.start, to: segment.end)
            }
        case .volume:
            editor.editAudio(clip.id) { settings, _ in
                settings.volume.setCurve(curve, from: segment.start, to: segment.end)
            }
        }
    }

    private func timelineTime(_ time: Int64) -> Int64 {
        parameter.timelineTime(time, in: clip, editor: editor) ?? clip.position + time
    }

    private func label(at time: Int64) -> String {
        Style.timecode(editor.draft.frameGrid.nearest(to: timelineTime(time)), canvas: editor.draft.renderCanvas)
    }
}

private struct TimingGraph: View {
    let curve: KeyframeCurve
    let change: (KeyframeCurve) -> Void

    var body: some View {
        GeometryReader { box in
            let plot = CGRect(x: 12, y: 12, width: max(1, box.size.width - 24), height: max(1, box.size.height - 24))
            let start = CGPoint(x: plot.minX, y: plot.maxY)
            let end = CGPoint(x: plot.maxX, y: plot.minY)
            let a = point(curve.x1, curve.y1, in: plot)
            let b = point(curve.x2, curve.y2, in: plot)
            ZStack(alignment: .topLeading) {
                Style.surface
                SwiftUI.Canvas { context, _ in
                    var grid = Path()
                    for index in 0...4 {
                        let offset = Double(index) / 4
                        let x = plot.minX + plot.width * offset
                        let y = plot.minY + plot.height * offset
                        grid.move(to: CGPoint(x: x, y: plot.minY))
                        grid.addLine(to: CGPoint(x: x, y: plot.maxY))
                        grid.move(to: CGPoint(x: plot.minX, y: y))
                        grid.addLine(to: CGPoint(x: plot.maxX, y: y))
                    }
                    context.stroke(grid, with: .color(Style.line), lineWidth: 1)
                    let handles = Path { path in
                        path.move(to: start)
                        path.addLine(to: a)
                        path.move(to: end)
                        path.addLine(to: b)
                    }
                    context.stroke(handles, with: .color(Style.handle), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                    let timing = Path { path in
                        path.move(to: start)
                        path.addCurve(to: end, control1: a, control2: b)
                    }
                    context.stroke(timing, with: .color(Style.gold), lineWidth: 2)
                }
                .accessibilityHidden(true)
                handle(at: a, first: true, plot: plot)
                handle(at: b, first: false, plot: plot)
            }
            .coordinateSpace(name: "OKutCurvePlot")
        }
        .frame(height: 135)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("贝塞尔曲线，拖动圆形手柄编辑")
    }

    private func point(_ x: Double, _ y: Double, in plot: CGRect) -> CGPoint {
        CGPoint(x: plot.minX + plot.width * x, y: plot.maxY - plot.height * y)
    }

    private func handle(at position: CGPoint, first: Bool, plot: CGRect) -> some View {
        let visible = CGPoint(x: min(plot.maxX, max(plot.minX, position.x)), y: min(plot.maxY, max(plot.minY, position.y)))
        return Circle()
            .fill(Style.white)
            .strokeBorder(Style.gold, lineWidth: 1.5)
            .frame(width: 9, height: 9)
            .frame(width: 18, height: 18)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("OKutCurvePlot")).onChanged { drag in
                let x = min(1, max(0, (drag.location.x - plot.minX) / plot.width))
                let y = min(1, max(0, (plot.maxY - drag.location.y) / plot.height))
                change(first ? KeyframeCurve(x1: x, y1: y, x2: curve.x2, y2: curve.y2)
                             : KeyframeCurve(x1: curve.x1, y1: curve.y1, x2: x, y2: y))
            })
            .position(visible)
            .help(first ? "拖动起始控制点" : "拖动结束控制点")
            .accessibilityLabel(first ? "起始控制点" : "结束控制点")
    }
}

private extension PictureChannel {
    var title: String {
        switch self {
        case .width: return "缩放宽度"
        case .height: return "缩放高度"
        case .position: return "位置"
        case .rotation: return "旋转"
        case .corners: return "圆角"
        case .tilt(let axis): return axis.title
        case .pin(let pin): return "透视 · " + pin.title
        case .blur: return "模糊程度"
        case .opacity: return "不透明度"
        case .grade(let parameter): return parameter.title
        }
    }
}

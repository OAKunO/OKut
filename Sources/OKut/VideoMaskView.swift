import OKutCore
import SwiftUI

struct VideoMaskView: View {
    let editor: Editor
    let clip: PlacedClip

    private var settings: VideoMaskSettings? { clip.clip.videoAdjustments?.mask }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Text("蒙版类型").fontWeight(.semibold)
                Spacer()
                Button("无蒙版") { setMask(nil) }
                    .buttonStyle(QuietButtonStyle())
                    .disabled(settings == nil)
                if let settings {
                    Button { setMask(VideoMaskSettings(shape: settings.shape)) } label: {
                        Image(systemName: "arrow.counterclockwise")
                    }
                    .buttonStyle(QuietButtonStyle())
                    .help("重置蒙版参数")
                    .accessibilityLabel("重置蒙版参数")
                    .disabled(settings == VideoMaskSettings(shape: settings.shape))
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 3), spacing: 5) {
                ForEach(VideoMaskSettings.Shape.allCases, id: \.self) { shape in
                    let selected = settings?.shape == shape
                    Button {
                        if !selected { setMask(VideoMaskSettings(shape: shape)) }
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: shape.symbol).font(.system(size: 14, weight: .medium))
                            Text(shape.title).font(.system(size: 11, weight: .medium))
                        }
                        .frame(maxWidth: .infinity, minHeight: 43)
                        .background(selected ? Style.softGold : Style.surface, in: RoundedRectangle(cornerRadius: 6))
                        .overlay {
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(selected ? Style.gold : Style.line, lineWidth: 1)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(shape.title + "蒙版")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(shape.help)
                }
            }
            if let settings {
                Divider().overlay(Style.line)
                controls(settings)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(Style.ink)
    }

    @ViewBuilder
    private func controls(_ settings: VideoMaskSettings) -> some View {
        if settings.shape == .text {
            TextField("蒙版文字", text: binding(\.text, fallback: settings.text), axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...3)
        }
        transformRow(settings)
        switch settings.shape {
        case .linear: EmptyView()
        case .mirror: knob("带宽", \.width, settings: settings, range: VideoMaskSettings.sizeRange)
        case .circle: knob("直径", \.width, settings: settings, range: VideoMaskSettings.sizeRange)
        case .rectangle, .triangle:
            knob("宽度", \.width, settings: settings, range: VideoMaskSettings.sizeRange)
            knob("高度", \.height, settings: settings, range: VideoMaskSettings.sizeRange)
        case .text: knob("字号", \.width, settings: settings, range: VideoMaskSettings.sizeRange)
        }
        knob("羽化", \.feather, settings: settings, range: VideoMaskSettings.featherRange)
        HStack {
            Text("反转").foregroundStyle(Style.secondary).accessibilityHidden(true)
            Spacer()
            Toggle("反转蒙版", isOn: binding(\.inverted, fallback: settings.inverted))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .tint(Style.gold)
        }
    }

    private func transformRow(_ settings: VideoMaskSettings) -> some View {
        let canvas = editor.draft.renderCanvas
        let media = editor.media(for: clip.clip.mediaID)?.canvas ?? canvas
        let reference = VideoMaskSettings.referenceSize(source: CGSize(width: media.width, height: media.height),
                                                        canvas: CGSize(width: canvas.width, height: canvas.height))
        let position = settings.position(in: reference)
        return HStack(alignment: .bottom, spacing: 6) {
            positionField("X", axis: \.x, position: position, reference: reference)
            positionField("Y", axis: \.y, position: position, reference: reference)
            rotationField(settings.rotation)
        }
    }

    private func positionField(_ label: String, axis: WritableKeyPath<PicturePosition, Double>,
                               position: PicturePosition, reference: CGSize) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            transformLabel("\(label) px")
            PictureNumberField(label: "蒙版位置 \(label)（像素）", value: position[keyPath: axis],
                               range: VideoMaskSettings.positionRange, decimals: 1, expandsInput: true) { value in
                editor.editVideo(clip.id) { settings, _ in
                    guard var mask = settings.mask else { return }
                    var position = mask.position(in: reference)
                    position[keyPath: axis] = value
                    mask.setPosition(position)
                    settings.mask = mask
                }
            }
        }
        .help(label == "X" ? "相对片段中心，向右为正" : "相对片段中心，向上为正")
    }

    private func rotationField(_ rotation: Double) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 3) {
                transformLabel("旋转 °")
                Spacer(minLength: 0)
                RotationDial(angle: rotation, diameter: 17) { value in
                    update(\.rotation, value.remainder(dividingBy: 360))
                }
            }
            PictureNumberField(label: "蒙版旋转（度）", value: rotation, range: VideoMaskSettings.rotationRange,
                               decimals: 1, expandsInput: true) { update(\.rotation, $0) }
        }
    }

    private func transformLabel(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Style.secondary)
            .frame(height: 17)
            .accessibilityHidden(true)
    }

    private func knob(_ title: String, _ property: WritableKeyPath<VideoMaskSettings, Double>,
                      settings: VideoMaskSettings, range: ClosedRange<Double>) -> some View {
        let value = settings[keyPath: property]
        return HStack(spacing: 5) {
            Text(title).foregroundStyle(Style.secondary)
            EditorSlider(value: Binding(get: { value }, set: { update(property, ($0 * 10).rounded() / 10) }),
                         range: range, label: "蒙版\(title)滑块", compact: true)
                .frame(minWidth: 30, maxWidth: .infinity)
            PictureNumberField(label: "蒙版\(title)", value: value, range: range,
                               suffix: "%", decimals: 1) { update(property, $0) }
        }
    }

    private func binding<Value>(_ property: WritableKeyPath<VideoMaskSettings, Value>, fallback: Value) -> Binding<Value> {
        Binding(get: { settings?[keyPath: property] ?? fallback }, set: { update(property, $0) })
    }

    private func update<Value>(_ property: WritableKeyPath<VideoMaskSettings, Value>, _ value: Value) {
        editor.editVideo(clip.id) { settings, _ in
            settings.mask?[keyPath: property] = value
        }
    }

    private func setMask(_ mask: VideoMaskSettings?) {
        editor.editVideo(clip.id) { settings, _ in settings.mask = mask }
    }
}

extension VideoMaskSettings.Shape {
    var title: String {
        switch self {
        case .linear: "线性"
        case .circle: "圆形"
        case .rectangle: "矩形"
        case .mirror: "镜面"
        case .triangle: "三角形"
        case .text: "文字"
        }
    }

    var symbol: String {
        switch self {
        case .linear: "line.diagonal"
        case .circle: "circle"
        case .rectangle: "rectangle"
        case .mirror: "rectangle.split.1x2"
        case .triangle: "triangle"
        case .text: "textformat"
        }
    }

    var help: String {
        switch self {
        case .linear: "保留分界线的一侧，旋转可改变方向"
        case .mirror: "保留两条平行边界之间的画面"
        default: title + "蒙版"
        }
    }
}

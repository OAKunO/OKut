import AppKit
import OKutCore
import SwiftUI

struct BatchInspector: View {
    let editor: Editor
    let group: InspectorSelection

    private enum Tab: String { case basics = "基础", grade = "调色", chroma = "抠像", mask = "蒙版", speed = "倍速" }
    @State private var tab = Tab.basics
    @State private var corner = PictureCorner.all
    @State private var showPins = false
    @State private var pendingRate: Double?

    private var tabs: [Tab] {
        var result: [Tab] = group.kind == .video ? [.basics, .grade, .chroma, .mask] : [.basics]
        if group.kind != .text && group.clips.allSatisfy({ editor.media(for: $0.clip.mediaID)?.kind.isStill == false }) {
            result.append(.speed)
        }
        return result
    }

    private var kindName: String {
        switch group.kind {
        case .video: "视频"
        case .audio: "音频"
        case .text: "文本"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if tabs.count > 1 { PanelTabs(items: tabs, active: tab) { tab = $0 } }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("已选中 \(group.clips.count) 个\(kindName)片段")
                        .font(.system(size: 11)).foregroundStyle(Style.secondary)
                    switch tab {
                    case .basics:
                        switch group.kind {
                        case .video: videoBasics
                        case .audio: audioBasics
                        case .text: textBasics
                        }
                    case .grade: grading
                    case .chroma: chroma
                    case .mask: masks
                    case .speed: speed
                    }
                }
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(tab)
        }
        .font(.system(size: 12)).foregroundStyle(Style.ink)
    }

    func picture(_ item: PlacedClip) -> VideoAdjustments { item.clip.videoAdjustments ?? VideoAdjustments() }

    func changePicture(_ name: String, _ change: (inout VideoAdjustments, Int64, PlacedClip) -> Void) {
        editor.editInspector(group, field: name) { clip, item in
            clip.updatePicture { change(&$0, editor.videoFrame(in: item), item) }
        }
    }

    func number(_ label: String, range: ClosedRange<Double>, unit: String = "", decimals: Int = 1,
                slider: Bool = false, mixed: Bool = false,
                read: (PlacedClip) -> Double, set: @escaping (Double) -> Void) -> some View {
        let field = group.numericField(read)
        let db = unit == "dB"
        let multiple = mixed || field.mixed
        return HStack(spacing: 6) {
            Text(label).fixedSize()
            if slider {
                EditorSlider(value: Binding(get: { db ? ClipGain.position(for: field.value) : field.value }, set: {
                    let raw = db ? ClipGain.decibels(at: $0) : $0
                    let precision = pow(10.0, Double(decimals))
                    set((raw * precision).rounded() / precision)
                }), range: db ? 0...1 : range, label: label + "滑块", compact: true, mixed: multiple)
            } else { Spacer(minLength: 4) }
            PictureNumberField(label: label, value: field.value, range: range, suffix: unit,
                               decimals: decimals, mixed: multiple, canScrub: true,
                               usesDecibels: db, commit: set)
        }
    }

    func flag(_ label: String, read: (PlacedClip) -> Bool, set: @escaping (Bool) -> Void) -> some View {
        let field = group.field(read)
        return HStack {
            Text(label)
            Spacer()
            if field.mixed {
                Menu("–") {
                    Button("开启") { set(true) }
                    Button("关闭") { set(false) }
                }.fixedSize().accessibilityLabel(label).accessibilityValue("–")
            } else {
                Toggle(label, isOn: Binding(get: { field.value }, set: set))
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini)
            }
        }
    }

    func videoNumber(_ label: String, range: ClosedRange<Double>, unit: String = "", slider: Bool = false,
                     mixed: Bool = false, read: (VideoAdjustments, Int64) -> Double,
                     write: @escaping (inout VideoAdjustments, Int64, Double) -> Void) -> some View {
        number(label, range: range, unit: unit, slider: slider, mixed: mixed, read: {
            read(picture($0), editor.videoFrame(in: $0))
        }, set: { value in changePicture(label) { settings, time, _ in write(&settings, time, value) } })
    }

    private func curve(_ label: String, _ key: WritableKeyPath<VideoAdjustments, Keyframed<Double>>,
                       range: ClosedRange<Double>, unit: String, slider: Bool = false) -> some View {
        videoNumber(label, range: range, unit: unit, slider: slider, read: { $0[keyPath: key].value(at: $1) },
                    write: { $0[keyPath: key].edit($2, at: $1) })
    }

    private var videoBasics: some View {
        let lock = group.field { picture($0).keepsAspectRatio }
        return Group {
            let combined = !lock.mixed && lock.value
            videoNumber(combined ? "缩放" : "缩放宽度", range: VideoAdjustments.scaleRange, unit: "%", slider: true,
                        read: { $0.width.value(at: $1) }, write: { s, t, value in
                if lock.mixed { s.width.edit(value, at: t) } else { s.scale(width: true, to: value, at: t) }
            })
            if !combined {
                videoNumber("缩放高度", range: VideoAdjustments.scaleRange, unit: "%", slider: true,
                            read: { $0.height.value(at: $1) }, write: { $0.height.edit($2, at: $1) })
            }
            flag("等比缩放", read: { picture($0).keepsAspectRatio }) { enabled in
                changePicture("等比缩放") { s, _, _ in s.keepsAspectRatio = enabled }
            }
            position("位置 X", axis: \.x)
            position("位置 Y", axis: \.inspectorY)
                .help("以画布中心为 0。增大 Y 向上移动，减小 Y 向下移动。")
            curve("旋转", \.rotation, range: VideoAdjustments.rotationRange, unit: "°")
            HStack {
                Picker("圆角", selection: $corner) {
                    ForEach(PictureCorner.allCases) { Text($0.title).tag($0) }
                }.fixedSize()
            }
            let mixedCorners = corner == .all && group.clips.contains { item in
                let corners = picture(item).corners.value(at: editor.videoFrame(in: item))
                return PictureCorner.allCases.dropFirst().contains { corners[$0] != corners.topLeft }
            }
            videoNumber("圆角半径", range: VideoAdjustments.cornerRange, unit: "px", mixed: mixedCorners,
                        read: { $0.corners.value(at: $1)[corner] }, write: { s, t, value in
                var radii = s.corners.value(at: t)
                radii[corner] = value
                s.corners.edit(radii, at: t)
            })
            PictureAlignmentBar(editor: editor)
            videoNumber("不透明度", range: VideoAdjustments.opacityRange, unit: "%", slider: true,
                        read: { $0.opacityPercent(at: $1) }, write: { $0.opacity.edit($2, at: $1) })
            curve("模糊程度", \.blur, range: VideoAdjustments.blurRange, unit: "%", slider: true)
            Divider()
            ForEach(TiltAxis.allCases, id: \.self) { axis in
                videoNumber(axis.title, range: PicturePerspective.angleRange, unit: "°",
                            read: { $0.perspective[axis].value(at: $1) },
                            write: { $0.perspective[axis].edit($2, at: $1) })
            }
            DisclosureGroup("透视四角", isExpanded: $showPins) {
                ForEach(PerspectivePin.allCases, id: \.self) { pin in
                    pinCoordinate(pin, axis: \.x, suffix: " X")
                    pinCoordinate(pin, axis: \.y, suffix: " Y")
                }
            }
        }
    }

    private func position(_ label: String, axis: WritableKeyPath<PicturePosition, Double>) -> some View {
        videoNumber(label, range: VideoAdjustments.positionRange, unit: "px",
                    read: { $0.position.value(at: $1)[keyPath: axis] }, write: { s, t, value in
            var point = s.position.value(at: t)
            point[keyPath: axis] = value
            s.position.edit(point, at: t)
        })
    }

    func size(_ item: PlacedClip) -> CGSize {
        let c = editor.media(for: item.clip.mediaID)?.canvas ?? editor.draft.renderCanvas
        return CGSize(width: c.width, height: c.height)
    }

    var canvas: CGSize {
        let c = editor.draft.renderCanvas
        return CGSize(width: c.width, height: c.height)
    }

    private func pinCoordinate(_ pin: PerspectivePin, axis: WritableKeyPath<CGPoint, CGFloat>, suffix: String) -> some View {
        let name = pin.title + suffix
        return number(name, range: VideoAdjustments.positionRange, unit: "px", read: { item in
            picture(item).quad(at: editor.videoFrame(in: item), source: size(item), canvas: canvas)[pin][keyPath: axis]
        }) { value in
            changePicture(name) { settings, t, item in
                let geometry = settings.perspectiveGeometry(at: t, source: size(item), canvas: canvas)
                var point = geometry.point(pin, offset: settings.perspective[pin].value(at: t))
                point[keyPath: axis] = value
                settings.perspective[pin].edit(geometry.offset(pin, for: point), at: t)
            }
        }
    }

    private func audio(_ item: PlacedClip) -> ClipAudio { item.clip.audio ?? ClipAudio() }

    private func changeAudio(_ name: String, _ change: (inout ClipAudio, PlacedClip) -> Void) {
        editor.editInspector(group, field: name) { clip, item in
            clip.updateAudio { change(&$0, item) }
        }
    }

    private var audioBasics: some View {
        Group {
            number("音量", range: -.infinity...ClipGain.maximumDB, unit: "dB", slider: true, read: { item in
                ClipGain.decibels(linear: audio(item).volume.value(at: editor.videoFrame(in: item)))
            }) { value in
                changeAudio("音量") { a, item in a.volume.edit(ClipGain.linear(decibels: value), at: editor.videoFrame(in: item)) }
            }
            ForEach([true, false], id: \.self) { leading in
                let name = leading ? "渐入" : "渐出"
                let shortest = group.clips.map { $0.clip.duration }.min()!
                number(name, range: 0...EditTime.seconds(shortest), unit: "秒", decimals: 2, slider: true, read: { item in
                    EditTime.seconds(audio(item).fadeDuration(leading: leading, within: item.clip.duration))
                }) { value in
                    changeAudio(name) { a, item in
                        a.setFade(leading: leading, length: Int64((value * Double(EditTime.scale)).rounded()), within: item.clip.duration)
                    }
                }
            }
        }
    }

    private var speed: some View {
        let audible = editor.inspectorPitchClips(group)
        let rate = group.numericField { $0.clip.speed?.value(at: editor.speedFrame(in: $0)) ?? 1 }
        return Group {
            HStack(alignment: .top, spacing: 6) {
                EditorSlider(value: Binding(get: { pendingRate ?? rate.value }, set: { pendingRate = ($0 * 20).rounded() / 20 }),
                             range: ClipSpeed.range, label: "倍速滑块", mixed: pendingRate == nil && rate.mixed,
                             presets: [1, 2, 5, 10]) { active in
                    if !active, let pendingRate {
                        editor.changeInspectorTiming(group, rate: pendingRate)
                        self.pendingRate = nil
                    }
                }
                PictureNumberField(label: "倍速", value: pendingRate ?? rate.value, range: ClipSpeed.range, suffix: "X",
                                   decimals: 2, mixed: pendingRate == nil && rate.mixed, arrowStep: ClipSpeed.arrowStep) {
                    editor.changeInspectorTiming(group, rate: $0)
                }
            }
            if let first = audible.first {
                let pitch = first.clip.changesPitch
                let mixed = audible.dropFirst().contains { $0.clip.changesPitch != pitch }
                HStack {
                    Text("随倍速变调")
                    Spacer()
                    Menu(mixed ? "–" : (pitch ? "开启" : "关闭")) {
                        Button("开启") { editor.changeInspectorTiming(group, pitch: true) }
                        Button("关闭") { editor.changeInspectorTiming(group, pitch: false) }
                    }.fixedSize().accessibilityLabel("随倍速变调")
                }
            }
        }
    }
}

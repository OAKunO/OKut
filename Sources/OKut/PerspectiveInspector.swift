import OKutCore
import SwiftUI

struct PerspectiveInspector: View {
    let editor: Editor
    let clip: PlacedClip
    let media: Media

    private var settings: VideoAdjustments { clip.clip.videoAdjustments ?? VideoAdjustments() }
    private var time: Int64 { editor.videoFrame(in: clip) }
    private var pro: Bool { editor.perspectivePinClipID == clip.id }
    private var source: CGSize { CGSize(width: media.canvas.width, height: media.canvas.height) }
    private var canvas: CGSize { CGSize(width: editor.draft.renderCanvas.width, height: editor.draft.renderCanvas.height) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("透视").font(.system(size: 12, weight: .semibold))
                Spacer()
                Picker("透视模式", selection: Binding(get: { pro }, set: { enabled in
                    editor.perspectivePinClipID = enabled ? clip.id : nil
                    if enabled, let frame = editor.videoKeyTime(in: clip, localTime: time) {
                        if editor.previewMedia != nil { editor.showTimeline() }
                        if editor.isPlaying || !(clip.position..<clip.end).contains(editor.timelineTime) { editor.scrubTimeline(to: frame) }
                    }
                })) {
                    Text("基础").tag(false)
                    Text("Pro").tag(true)
                }
                .labelsHidden().pickerStyle(.segmented).controlSize(.small).fixedSize()
                pictureIcon("arrow.counterclockwise", "重置透视") {
                    editor.editVideo(clip.id, bringIntoView: false) { settings, _ in settings.perspective = PicturePerspective() }
                }.disabled(settings.perspective == PicturePerspective())
            }
            if pro {
                let quad = settings.quad(at: time, source: source, canvas: canvas)
                ForEach(PerspectivePin.allCases, id: \.self) { pin in
                    HStack(spacing: 4) {
                        Text(pin.title).fixedSize()
                        coordinate(pin, axis: \.x, prefix: "X", value: quad[pin].x)
                        coordinate(pin, axis: \.y, prefix: "Y", value: quad[pin].y)
                        key(.pin(pin), label: pin.title)
                    }
                }
                Text("画布坐标 · px").foregroundStyle(Style.muted)
            } else {
                HStack(spacing: 9) {
                    ForEach(TiltAxis.allCases, id: \.self) { axis in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(axis.title)
                            HStack(spacing: 2) {
                                PictureNumberField(label: axis.title, value: settings.perspective[axis].value(at: time),
                                    range: PicturePerspective.angleRange, suffix: "°", decimals: 1, expandsInput: true, canScrub: true) { value in
                                    editor.editVideo(clip.id) { $0.perspective[axis].edit(value, at: $1) }
                                }
                                key(.tilt(axis), label: axis.title)
                            }
                        }
                    }
                }
            }
        }
        .font(.system(size: 11, weight: .medium))
        .onDisappear { if pro { editor.perspectivePinClipID = nil } }
    }

    private func coordinate(_ pin: PerspectivePin, axis: WritableKeyPath<CGPoint, CGFloat>, prefix: String, value: Double) -> some View {
        PictureNumberField(label: pin.title + " " + prefix, value: value, range: VideoAdjustments.positionRange,
                           prefix: prefix, decimals: 1, expandsInput: true, canScrub: true) { target in
            editor.editVideo(clip.id) { settings, time in
                let geometry = settings.perspectiveGeometry(at: time, source: source, canvas: canvas)
                var point = geometry.point(pin, offset: settings.perspective[pin].value(at: time))
                point[keyPath: axis] = target
                settings.perspective[pin].edit(geometry.offset(pin, for: point), at: time)
            }
        }
    }

    private func key(_ channel: PictureChannel, label: String) -> some View {
        PictureKeyControls(editor: editor, clip: clip, channels: [channel], label: label, showsNavigation: false)
    }
}

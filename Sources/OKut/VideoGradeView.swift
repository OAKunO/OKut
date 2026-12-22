import OKutCore
import SwiftUI
import UniformTypeIdentifiers

struct VideoGradeView: View {
    let editor: Editor
    let clip: PlacedClip
    @State private var expanded = true
    @State private var importing = false

    private var grade: ColorGrade { clip.clip.videoAdjustments?.grade ?? ColorGrade() }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 5) {
                Toggle("启用调色", isOn: Binding(get: { grade.enabled }, set: { enabled in
                    editor.editVideo(clip.id) { settings, _ in settings.grade.enabled = enabled }
                }))
                .labelsHidden()
                .toggleStyle(.checkbox)
                .controlSize(.small)
                Button { expanded.toggle() } label: {
                    HStack(spacing: 4) {
                        Text("调整")
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 9))
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 2)
                pictureIcon("arrow.counterclockwise", "重置调色和 LUT") {
                    editor.editVideo(clip.id) { settings, _ in settings.grade = ColorGrade() }
                }
                .disabled(grade == ColorGrade())
                PictureKeyControls(editor: editor, clip: clip, channels: GradeParameter.adjustments.map(PictureChannel.grade),
                                   label: "全部调色参数")
                    .disabled(!grade.enabled)
            }
            if expanded {
                HStack(spacing: 5) {
                    Button { chooseLUT() } label: {
                        Label(importing ? "正在导入…" : (grade.lut == nil ? "导入 LUT…" : "替换 LUT…"), systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(QuietButtonStyle())
                    .disabled(importing)
                    if let lut = grade.lut {
                        Text(lut.name).lineLimit(1).truncationMode(.middle)
                            .font(.system(size: 11)).foregroundStyle(Style.secondary).help(lut.name)
                        Spacer(minLength: 0)
                        pictureIcon("xmark", "移除 LUT") {
                            editor.editVideo(clip.id) { settings, _ in settings.grade.removeLUT() }
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 9) {
                    if grade.lut != nil { row(.lutIntensity) }
                    section("色彩", [.temperature, .tint, .saturation, .vibrance])
                    section("明度", [.brightness, .contrast, .highlights, .shadows, .whites, .blacks, .brilliance])
                    section("效果", [.sharpen, .clarity, .grain, .fade, .vignette])
                }
                .disabled(!grade.enabled)
            }
        }
        .foregroundStyle(Style.ink)
    }

    private func section(_ label: String, _ parameters: [GradeParameter]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Text(label).font(.system(size: 11, weight: .semibold)).foregroundStyle(Style.secondary)
                Rectangle().fill(Style.line).frame(height: 1)
            }
            ForEach(parameters, id: \.self) { row($0) }
        }
    }

    private func row(_ parameter: GradeParameter) -> some View {
        let value = grade[parameter].value(at: editor.videoFrame(in: clip))
        let set: (Double) -> Void = { value in
            editor.editVideo(clip.id) { settings, time in settings.grade[parameter].edit(value, at: time) }
        }
        return HStack(spacing: 3) {
            Text(parameter.title).font(.system(size: 11, weight: .medium)).frame(width: 58, alignment: .leading)
            EditorSlider(value: Binding(get: { value }, set: { set($0.rounded()) }), range: parameter.range,
                         label: "\(parameter.title)滑块", compact: true, trackColors: railColors(parameter))
                .frame(minWidth: 30, maxWidth: .infinity)
            PictureNumberField(label: parameter.title, value: value, range: parameter.range,
                               decimals: 1, canScrub: true, commit: set).fixedSize()
            PictureKeyControls(editor: editor, clip: clip, channels: [.grade(parameter)], label: parameter.title)
        }
    }

    private func railColors(_ parameter: GradeParameter) -> [Color] {
        switch parameter {
        case .temperature: return [.blue, Style.handle, .yellow]
        case .tint: return [.green, Style.handle, .purple]
        case .saturation: return [Style.handle, .red]
        case .vibrance: return [Style.lineStrong, .red.opacity(0.7)]
        default: return [Style.lineStrong, Style.lineStrong]
        }
    }

    private func chooseLUT() {
        let panel = NSOpenPanel()
        panel.title = "导入 3D LUT"
        panel.prompt = "导入"
        panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .plainText]
        panel.presentInKeyWindow { response in
            guard response == .OK, let url = panel.url else { return }
            importing = true
            Task {
                defer { importing = false }
                do {
                    let lut = try await Task.detached(priority: .userInitiated) { try ColorLUT.read(url) }.value
                    editor.editVideo(clip.id) { settings, _ in settings.grade.lut = lut }
                } catch {
                    editor.message = Editor.Message(title: "无法导入 LUT", detail: error.localizedDescription)
                }
            }
        }
    }
}

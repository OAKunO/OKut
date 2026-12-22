import AppKit
import OKutCore
import SwiftUI
import UniformTypeIdentifiers

extension BatchInspector {
    var grading: some View {
        let lut = group.field { picture($0).grade.lut }
        return Group {
            flag("启用调色", read: { picture($0).grade.enabled }) { value in
                changePicture("启用调色") { s, _, _ in s.grade.enabled = value }
            }
            HStack {
                Text("LUT")
                Text(lut.mixed ? "–" : lut.value?.name ?? "无").lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("导入…", action: importLUT).buttonStyle(QuietButtonStyle())
                if lut.mixed || lut.value != nil {
                    Button("移除") { changePicture("移除 LUT") { s, _, _ in s.grade.removeLUT() } }
                        .buttonStyle(QuietButtonStyle())
                }
            }
            ForEach(GradeParameter.allCases.filter { $0 != .lutIntensity || lut.mixed || lut.value != nil }, id: \.self) { parameter in
                videoNumber(parameter.title, range: parameter.range, slider: true,
                            read: { $0.grade[parameter].value(at: $1) },
                            write: { $0.grade[parameter].edit($2, at: $1) })
            }
        }
    }

    private func importLUT() {
        let panel = NSOpenPanel()
        panel.title = "导入 3D LUT"
        panel.allowedContentTypes = [UTType(filenameExtension: "cube") ?? .plainText]
        panel.presentInKeyWindow { result in
            guard result == .OK, let url = panel.url else { return }
            Task {
                do {
                    let lut = try await Task.detached(priority: .userInitiated) { try ColorLUT.read(url) }.value
                    changePicture("LUT") { s, _, _ in s.grade.lut = lut }
                } catch {
                    editor.message = Editor.Message(title: "无法导入 LUT", detail: error.localizedDescription)
                }
            }
        }
    }

    private func changeChroma(_ name: String, _ edit: (inout ChromaKeySettings) -> Void) {
        changePicture(name) { s, _, _ in
            var key = s.chromaKey ?? ChromaKeySettings()
            edit(&key)
            s.chromaKey = key == ChromaKeySettings() ? nil : key
        }
    }

    var chroma: some View {
        let color = group.field { (picture($0).chromaKey ?? ChromaKeySettings()).color }
        return Group {
            flag("启用色度抠像", read: { picture($0).chromaKey?.enabled ?? false }) { value in
                changeChroma("启用色度抠像") { $0.enabled = value }
            }
            HStack {
                Text("背景颜色")
                Spacer()
                Button("绿幕") { changeChroma("背景颜色") { $0.color = .greenScreen } }.buttonStyle(QuietButtonStyle())
                Button("蓝幕") { changeChroma("背景颜色") { $0.color = .blueScreen } }.buttonStyle(QuietButtonStyle())
                ColorPicker("背景颜色", selection: Binding(get: {
                    Color(.sRGB, red: color.value.red, green: color.value.green, blue: color.value.blue)
                }, set: { value in
                    guard let rgb = NSColor(value).usingColorSpace(.sRGB) else { return }
                    changeChroma("背景颜色") { $0.color = .init(red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent) }
                }), supportsOpacity: false)
                .labelsHidden().overlay {
                    if color.mixed { Text("–").frame(maxWidth: .infinity, maxHeight: .infinity).background(Style.surface).allowsHitTesting(false) }
                }
            }
            chromaNumber("容差", \.tolerance, limit: 45)
            chromaNumber("边缘柔化", \.feather, limit: 30)
        }
    }

    private func chromaNumber(_ name: String, _ key: WritableKeyPath<ChromaKeySettings, Double>, limit: Double) -> some View {
        number(name, range: 0...limit, unit: "%", slider: true, read: { (picture($0).chromaKey ?? ChromaKeySettings())[keyPath: key] * 100 }) { value in
            changeChroma(name) { $0[keyPath: key] = value / 100 }
        }
    }

    var masks: some View {
        let shape = group.field { picture($0).mask?.shape }
        return Group {
            HStack {
                Text("蒙版类型")
                Spacer()
                Menu(shape.mixed ? "–" : shape.value?.title ?? "无蒙版") {
                    Button("无蒙版") { changePicture("蒙版类型") { s, _, _ in s.mask = nil } }
                    ForEach(VideoMaskSettings.Shape.allCases, id: \.self) { choice in
                        Button(choice.title) {
                            changePicture("蒙版类型") { s, _, _ in
                                if s.mask == nil { s.mask = VideoMaskSettings(shape: choice) }
                                else { s.mask?.shape = choice }
                            }
                        }
                    }
                }.fixedSize().accessibilityLabel("蒙版类型")
            }
            if group.clips.allSatisfy({ picture($0).mask != nil }) {
                maskPosition("蒙版位置 X", axis: \.x)
                maskPosition("蒙版位置 Y", axis: \.y)
                maskNumber("蒙版旋转", \.rotation, range: VideoMaskSettings.rotationRange, unit: "°")
                if group.clips.allSatisfy({ picture($0).mask?.shape != .linear }) {
                    maskNumber(shape.value == .text && !shape.mixed ? "字号" : "宽度", \.width, range: VideoMaskSettings.sizeRange)
                }
                if group.clips.allSatisfy({ [.rectangle, .triangle].contains(picture($0).mask?.shape) }) {
                    maskNumber("高度", \.height, range: VideoMaskSettings.sizeRange)
                }
                maskNumber("羽化", \.feather, range: VideoMaskSettings.featherRange)
                flag("反转蒙版", read: { picture($0).mask?.inverted == true }) { value in
                    changePicture("反转蒙版") { s, _, _ in s.mask?.inverted = value }
                }
                if !shape.mixed && shape.value == .text {
                    let field = group.field { picture($0).mask?.text ?? "" }
                    BatchStringField(label: "蒙版文字", value: field.value, mixed: field.mixed) { value in
                        changePicture("蒙版文字") { s, _, _ in s.mask?.text = value }
                    }
                }
            }
        }
    }

    private func maskNumber(_ name: String, _ key: WritableKeyPath<VideoMaskSettings, Double>, range: ClosedRange<Double>, unit: String = "%") -> some View {
        videoNumber(name, range: range, unit: unit, slider: true, read: { s, _ in s.mask?[keyPath: key] ?? 0 },
                    write: { s, _, value in s.mask?[keyPath: key] = value })
    }

    private func maskPosition(_ name: String, axis: WritableKeyPath<PicturePosition, Double>) -> some View {
        func reference(_ item: PlacedClip) -> CGSize { VideoMaskSettings.referenceSize(source: size(item), canvas: canvas) }
        return number(name, range: VideoMaskSettings.positionRange, unit: "px", read: { item in
            picture(item).mask?.position(in: reference(item))[keyPath: axis] ?? 0
        }) { value in
            changePicture(name) { s, _, item in
                guard var mask = s.mask else { return }
                var point = mask.position(in: reference(item))
                point[keyPath: axis] = value
                mask.setPosition(point)
                s.mask = mask
            }
        }
    }
}

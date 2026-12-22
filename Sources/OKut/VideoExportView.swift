import AppKit
import OKutCore
import SwiftUI

@MainActor @Observable
final class VideoExportForm: Identifiable {
    let id = UUID()
    let draft: Draft
    let cover: DraftEntry.Cover?
    let projectNotes: String
    var name: String
    var directory: URL
    var format = ExportFormat.movie
    var codec: VideoExportCodec
    var issue: String?
    var completedFile: URL?

    init(draft: Draft, directory: URL, preferredCodec: VideoExportCodec?) {
        self.draft = draft
        cover = DraftLibrary.cover(for: draft)
        let clips = draft.tracks.flatMap(\.placements).map(\.clip)
        var notes: [String] = []
        if clips.contains(where: { $0.videoAdjustments?.hasExportEffects == true }) {
            notes.append("复杂效果按片段渲染，保留透明背景和完整原素材。")
        }
        if clips.contains(where: { $0.textStyle?.needsAppearanceLayer == true }) {
            notes.append("特殊字效另附隐藏的可编辑文字轨。")
        }
        if draft.aiVideoSegments.contains(where: { $0.startFrame == nil || $0.endFrame == nil }) ||
            draft.media.contains(where: { $0.kind == .aiPlaceholder }) {
            notes.append("尚未生成画面的 AI 占位会留空。")
        }
        projectNotes = notes.joined(separator: " ")

        let title = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        name = title.isEmpty || title == "未命名草稿" ? "OKut 视频" : title
            .replacingOccurrences(of: "/", with: "–").replacingOccurrences(of: ":", with: "–")
        self.directory = directory
        codec = preferredCodec ?? .preferred(forFrameDuration: EditTime.cm(draft.renderCanvas.frameTicks))
    }

    var destination: URL? {
        var stem = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if stem.lowercased().hasSuffix(format.suffix.lowercased()) { stem.removeLast(format.suffix.count) }
        else if (format == .finalCut || format == .resolve), stem.lowercased().hasSuffix(".fcpxml") { stem.removeLast(7) }
        guard !stem.isEmpty, stem != ".", stem != "..", !stem.contains("/"), !stem.contains(":"),
              stem.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return directory.appendingPathComponent(stem + format.suffix, isDirectory: format == .jianying)
    }

    func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择导出位置"
        panel.prompt = "选择文件夹"
        panel.directoryURL = directory
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.presentInKeyWindow { [weak self] response in
            if response == .OK, let folder = panel.url { self?.directory = folder }
        }
    }
}

struct VideoExportView: View {
    @Environment(\.dismiss) private var dismiss
    let editor: Editor
    @Bindable var form: VideoExportForm
    @State private var confirmReplacement = false
    @State private var cover: CGImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 20) {
                Text(form.completedFile != nil ? "导出完成" : (editor.isExporting ? "正在导出" : "导出"))
                    .font(.system(size: 23, weight: .semibold))
                    .foregroundStyle(Style.ink)
                    .accessibilityAddTraits(.isHeader)
                summary
                if let file = form.completedFile {
                    fileInfo(file)
                    if form.format != .movie { Text(form.format.instructions).font(.caption).foregroundStyle(Style.secondary) }
                } else if editor.isExporting {
                    progress
                } else {
                    settings
                }
            }
            .padding(24)
            Rectangle().fill(Style.line).frame(height: 1)
            footer
                .padding(.horizontal, 24)
                .frame(height: 62)
                .background(Style.surface)
        }
        .frame(width: 484)
        .background(Style.white)
        .foregroundStyle(Style.ink)
        .task(id: form.id) {
            guard let source = form.cover else { return }
            if let cached = editor.thumbnails[source.media.id]?.first { cover = cached }
            else { cover = await MediaEngine.draftCover(source) }
        }
        .alert("替换已有文件？", isPresented: $confirmReplacement) {
            Button("取消", role: .cancel) {}
            Button("替换", role: .destructive) {
                if let url = form.destination { editor.startExport(form, to: url, replacingExisting: true) }
            }
        } message: {
            Text("此位置已包含「\(form.destination?.lastPathComponent ?? "")」。导出成功后会替换原文件。")
        }
    }

    private var summary: some View {
        let canvas = form.draft.renderCanvas
        return HStack(spacing: 13) {
            Thumb(image: cover)
                .frame(width: 88, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 6) {
                Text(form.draft.name)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: "\(canvas.width) × \(canvas.height)   ·   \(canvas.frameRateLabel) fps   ·   \(Style.duration(form.draft.duration))")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Style.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Style.surface, in: RoundedRectangle(cornerRadius: 10))
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 13) {
            field("导出为") {
                HStack(spacing: 2) {
                    ForEach(ExportFormat.allCases) { format in
                        Button {
                            form.format = format
                        } label: {
                            Text(format.shortTitle)
                                .font(.system(size: 12, weight: form.format == format ? .semibold : .regular))
                                .lineLimit(1)
                                .frame(maxWidth: .infinity)
                                .frame(height: 28)
                                .background(form.format == format ? Style.white : .clear, in: RoundedRectangle(cornerRadius: 5))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(format.rawValue)
                        .accessibilityAddTraits(form.format == format ? .isSelected : [])
                    }
                }
                .padding(3)
                .background(Style.cream, in: RoundedRectangle(cornerRadius: 7))
            }
            field("文件名") {
                HStack(spacing: 8) {
                    TextField("文件名", text: $form.name)
                        .labelsHidden()
                        .textFieldStyle(.plain)
                    if !form.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasSuffix(form.format.suffix.lowercased()) {
                        Text(form.format.suffix).font(.caption.monospaced()).foregroundStyle(Style.muted)
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 35)
                .overlay { outline }
            }
            field("保存位置") {
                Button(action: form.chooseDirectory) {
                    HStack(spacing: 8) {
                        Image(systemName: "folder").foregroundStyle(Style.muted)
                        Text((form.directory.path as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        Image(systemName: "ellipsis").foregroundStyle(Style.secondary)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 35)
                    .overlay { outline }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(form.directory.path)
                .accessibilityLabel("更改保存位置")
                .accessibilityValue(form.directory.path)
            }
            if form.format == .movie {
                codecPicker
            } else {
                Text(form.format.instructions + "\n" + (form.format == .jianying ? "工程内含时间线使用的素材。" : "请将 XML 与同目录的素材文件夹一同保留。") + (form.projectNotes.isEmpty ? "" : "\n" + form.projectNotes))
                    .font(.caption).foregroundStyle(Style.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let warning = form.issue ?? (form.destination == nil ? "请输入有效的文件名。" : nil) {
                Label(warning, systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: form.name) { form.issue = nil }
        .onChange(of: form.directory) { form.issue = nil }
        .onChange(of: form.format) { form.issue = nil }
        .onChange(of: form.codec) { form.issue = nil }
    }

    private var codecPicker: some View {
        field("视频编码") {
            HStack(spacing: 5) {
                ForEach(VideoExportCodec.allCases, id: \.self) { codec in
                    let selected = codec == form.codec
                    Button { form.codec = codec } label: {
                        HStack(spacing: 5) {
                            Text(codec == .h264 ? "H.264" : "H.265")
                                .font(.system(size: 12, weight: .semibold))
                            Text(codec == .h264 ? "AVC" : "HEVC")
                                .font(.system(size: 10))
                                .foregroundStyle(Style.secondary)
                            if selected { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)) }
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 31)
                        .background(selected ? Style.white : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .shadow(color: selected ? .black.opacity(0.08) : .clear, radius: 1, y: 1)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(codec.rawValue)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(3)
            .background(Style.cream, in: RoundedRectangle(cornerRadius: 7))
        }
    }

    private var outline: some View {
        RoundedRectangle(cornerRadius: 7).strokeBorder(Style.line, lineWidth: 1).allowsHitTesting(false)
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(Style.secondary)
                .frame(width: 57, alignment: .leading)
            content()
        }
    }

    private func fileInfo(_ file: URL) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(file.lastPathComponent).font(.system(size: 13, weight: .medium))
            Text((file.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
                .font(.caption).foregroundStyle(Style.secondary)
        }
        .lineLimit(1).truncationMode(.middle).help(file.path)
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(form.destination?.lastPathComponent ?? "").lineLimit(1).truncationMode(.middle)
                Spacer()
                if form.format == .movie {
                    if let percent = editor.exportPercent { Text("\(percent)%").monospacedDigit() }
                    else { Text("正在准备导出…").foregroundStyle(Style.secondary) }
                }
            }
            .font(.system(size: 12, weight: .medium))
            if form.format == .movie, let percent = editor.exportPercent {
                ProgressView(value: Double(percent), total: 100).tint(Style.gold).accessibilityLabel("导出进度")
            } else {
                ProgressView().controlSize(.small).accessibilityLabel(form.format == .movie ? "正在准备导出" : "正在写入工程")
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Spacer()
            if form.completedFile != nil {
                Button("在 Finder 中查看", action: editor.showExport).buttonStyle(QuietButtonStyle())
                primary("完成") { dismiss() }
            } else if editor.isExporting {
                Button("取消导出", action: editor.cancelExport).buttonStyle(QuietButtonStyle())
                primary("后台导出") { dismiss() }
            } else {
                Button("取消") { dismiss() }.buttonStyle(QuietButtonStyle()).keyboardShortcut(.cancelAction)
                primary("开始导出") { submit() }.disabled(form.destination == nil)
            }
        }
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(ExportActionStyle())
            .keyboardShortcut(.defaultAction)
    }

    private func submit() {
        guard let url = form.destination else { return }
        var directory: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) {
            if directory.boolValue || form.format == .jianying { form.issue = "此位置已有同名项目，请更改文件名。" }
            else { confirmReplacement = true }
        } else {
            editor.startExport(form, to: url, replacingExisting: false)
        }
    }
}

private struct ExportActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 18)
            .frame(height: 33)
            .foregroundStyle(.white)
            .background(Style.ink, in: RoundedRectangle(cornerRadius: 7))
            .opacity(enabled ? (configuration.isPressed ? 0.78 : 1) : 0.4)
    }
}

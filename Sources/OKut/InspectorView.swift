import OKutCore
import SwiftUI

struct InspectorView: View {
    let editor: Editor
    @State private var editingCanvas = false
    @State private var tab = ClipTab.basics

    private enum ClipTab: String {
        case basics = "基础"
        case grade = "调色"
        case chroma = "抠像"
        case mask = "蒙版"
        case speed = "倍速"
        case keyframes = "关键帧"
    }

    private var asset: Media? {
        if let clip = editor.selectedClip { return editor.media(for: clip.clip.mediaID) }
        return editor.selectedMedia
    }

    var body: some View {
        VStack(spacing: 0) {
            PanelTitle(title: "检查器", icon: "slider.horizontal.3") {
                if editor.selection != nil {
                    Button("草稿", action: editor.clearSelection)
                        .buttonStyle(QuietButtonStyle())
                        .help("取消选择并查看草稿参数")
                }
            }
            Rectangle().fill(Style.line).frame(height: 1)
            if let group = editor.inspectorSelection {
                BatchInspector(editor: editor, group: group)
                    .id(group.ids)
            } else if let clip = editor.selectedClip, clip.clip.textStyle != nil {
                inspectorScroll { TextInspector(editor: editor, clip: clip) }
                    .id(clip.id)
            } else if let asset, let clip = editor.selectedClip {
                clipInspector(clip, media: asset)
                    .id(clip.id)
            } else {
                inspectorScroll {
                    if let asset { assetInfo(asset, clip: editor.selectedClip) } else { draftInfo }
                }
            }
            if asset == nil || editor.saveIssue != nil {
                footer
            }
        }
        .frame(maxHeight: .infinity)
        .background(Style.white)
        .onChange(of: editor.selectedClip?.id) { tab = .basics }
        .sheet(isPresented: $editingCanvas) {
            DraftCanvasSettings(canvas: editor.draft.renderCanvas,
                                canRestoreAutomatic: editor.draft.customCanvas != nil,
                                apply: editor.changeCanvas)
        }
    }

    private func clipInspector(_ clip: PlacedClip, media: Media) -> some View {
        let isAudio = editor.selectedClipIsAudio
        let hasSpeed = !media.kind.isStill
        var options: [ClipCurveView.Parameter] = isAudio ? [.volume]
            : ClipCurveView.Parameter.options(locked: (clip.clip.videoAdjustments ?? VideoAdjustments()).keepsAspectRatio)
        if hasSpeed { options.append(.speed) }
        let parameters = options.filter { parameter in
            parameter.keyTimes(in: clip.clip).contains { parameter.timelineTime($0, in: clip, editor: editor) != nil }
        }
        var visible: [ClipTab] = [.basics]
        if !isAudio { visible.append(contentsOf: [.grade, .chroma, .mask]) }
        if hasSpeed { visible.append(.speed) }
        if !parameters.isEmpty { visible.append(.keyframes) }
        let active = visible.contains(tab) ? tab : .basics
        return VStack(spacing: 0) {
            PanelTabs(items: visible, active: active) { tab = $0 }
            inspectorScroll {
                switch active {
                case .basics:
                    Text(clip.clip.aiTitle ?? media.fileName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Style.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(media.url?.path ?? media.fileName)
                    if isAudio {
                        ClipAudioInspector(editor: editor, clip: clip)
                    } else {
                        VideoBasicsView(editor: editor, clip: clip)
                        Divider().overlay(Style.line)
                        PerspectiveInspector(editor: editor, clip: clip, media: media)
                            .id(clip.id)
                    }
                    Divider().overlay(Style.line)
                    assetInfo(media, clip: clip, showPreview: false)
                case .grade:
                    VideoGradeView(editor: editor, clip: clip)
                case .chroma:
                    VideoChromaView(editor: editor, clip: clip)
                case .mask:
                    VideoMaskView(editor: editor, clip: clip)
                case .speed:
                    ClipSpeedInspector(editor: editor, clip: clip)
                case .keyframes:
                    ClipCurveView(editor: editor, clip: clip, parameters: parameters)
                }
            }
            .id(active)
        }
        .onChange(of: parameters.isEmpty) { if parameters.isEmpty && tab == .keyframes { tab = .basics } }
    }

    private func inspectorScroll(@ViewBuilder content: @escaping () -> some View) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14, content: content)
                    .padding(.horizontal, 15)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: editor.perspectivePinClipID) { _, clipID in
                if let clipID { proxy.scrollTo(clipID, anchor: .bottom) }
            }
        }
    }

    private var draftInfo: some View {
        let canvas = editor.draft.renderCanvas
        return Group {
            sectionTitle("草稿参数", icon: "doc")
            VStack(alignment: .leading, spacing: 6) {
                Text("名称").font(.system(size: 11)).foregroundStyle(Style.secondary)
                TextField("未命名草稿", text: Binding(get: { editor.draft.name }, set: editor.changeName))
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Style.ink)
                    .padding(8)
                    .background(Style.white, in: RoundedRectangle(cornerRadius: 6))
                    .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(Style.line, lineWidth: 1) }
                    .accessibilityLabel("草稿名称")
            }
            VStack(spacing: 11) {
                row("画布", "\(canvas.width) × \(canvas.height)")
                row("帧率", "\(canvas.frameRateLabel) fps")
                row("总时长", Style.duration(editor.draft.duration))
                row("片段", "\(editor.draft.clipCount)")
                row("导出格式", "MP4")
            }
            .padding(11)
            .background(Style.surface, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            if let issue = editor.saveIssue {
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(Style.warning)
            }
            Spacer(minLength: 0)
            if asset == nil {
                Button { editingCanvas = true } label: {
                    Label("编辑", systemImage: "pencil")
                }
                .buttonStyle(WarmButtonStyle())
                .help("编辑草稿的画布尺寸和帧率")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .overlay(alignment: .top) { Rectangle().fill(Style.line).frame(height: 1) }
    }

    private func assetInfo(_ asset: Media, clip: PlacedClip?, showPreview: Bool = true) -> some View {
        let canvas = asset.canvas
        let audio = asset.kind == .audio || (clip != nil && editor.selectedClipIsAudio)
        let kind: Media.Kind = audio ? .audio : asset.kind
        let isMissing = editor.missingLibraryMediaIDs.contains(asset.id)
        return Group {
            sectionTitle(kind.title + (clip == nil ? "素材" : "片段"), icon: kind.icon)
            if isMissing {
                Label("素材链接失败", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.red)
                    .help(asset.url?.path ?? asset.fileName)
            }
            if showPreview {
                VStack(alignment: .leading, spacing: 8) {
                    if !isMissing, !audio, let image = editor.thumbnails[asset.id]?.first {
                        Thumb(image: image)
                            .frame(height: 79)
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                    }
                    Text(asset.fileName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Style.ink)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .help(asset.url?.path ?? asset.fileName)
                }
            }
            VStack(spacing: 11) {
                if !audio {
                    row("画面", "\(canvas.width) × \(canvas.height)")
                }
                if kind == .video {
                    row("帧率", "\(canvas.frameRateLabel) fps")
                }
                row(clip == nil ? "素材时长" : "片段时长", Style.duration(clip?.clip.duration ?? asset.duration))
                if let clip {
                    row("时间线起点", Style.duration(clip.position))
                    if !kind.isStill { row("源素材起点", Style.duration(clip.clip.start - asset.start)) }
                }
                if clip == nil && kind == .video { row("音频", asset.hasAudio ? "有" : "无") }
            }
            .padding(11)
            .background(Style.surface, in: RoundedRectangle(cornerRadius: 8))
            if clip == nil && !isMissing {
                Button { editor.appendToTimeline([asset]) } label: {
                    Label("添加到时间线", systemImage: "plus")
                }
                .buttonStyle(WarmButtonStyle())
            }
        }
    }

    private func sectionTitle(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Style.ink)
    }

    private func row(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(name)
                .font(.system(size: 11))
                .foregroundStyle(Style.secondary)
            Spacer(minLength: 5)
            Text(value)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(Style.ink)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

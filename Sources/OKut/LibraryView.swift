import OKutCore
import SwiftUI

enum LibraryTab: String, CaseIterable {
    case media = "素材"
    case text = "文本"
    case aiVideo = "AI 视频"
    case soundEffects = "音效"
}

struct LibraryView: View {
    private struct SoundEffectCategory: Hashable {
        let directory: URL
        let name: String
    }

    @Environment(EditorShortcuts.self) private var shortcuts
    @Environment(\.openWindow) private var openWindow
    let editor: Editor
    var drag: (Media, CGPoint, Bool) -> Void
    @State private var isTargeted = false
    @State private var showManuscript = false
    @State private var manuscriptText = ""
    @State private var editingSegmentID: UUID?

    var body: some View {
        VStack(spacing: 0) {
            PanelTitle(title: "资源库", icon: "square.grid.2x2") {}
            Rectangle().fill(Style.line).frame(height: 1)
            PanelTabs(items: LibraryTab.allCases, active: editor.libraryTab) { editor.libraryTab = $0 }
            switch editor.libraryTab {
            case .media: mediaLibrary(soundEffects: false)
            case .soundEffects: mediaLibrary(soundEffects: true)
            case .text: ScrollView { textLibrary }
            case .aiVideo:
                if let segment = editor.draft.aiVideoSegments.first(where: { $0.id == editingSegmentID }) {
                    AIVideoSegmentDetail(editor: editor, segment: segment, name: segment.name) {
                        editingSegmentID = nil
                    }
                    .id(segment.id)
                } else {
                    aiVideoLibrary
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Style.white)
        .onChange(of: editor.aiDetailRequest) { _, id in
            guard let id else { return }
            editor.libraryTab = .aiVideo
            editingSegmentID = id
            editor.aiDetailRequest = nil
        }
    }

    private func mediaLibrary(soundEffects: Bool) -> some View {
        let library = editor.libraryAssets.ordinary
        let soundEffectIDs = editor.draft.soundEffectIDs
        let listing = soundEffects ? nil : MediaFolderListing(folders: editor.draft.mediaFolders, at: editor.mediaDirectory,
                                                            library: library, soundEffectIDs: soundEffectIDs)
        let folders = listing?.children ?? []
        let media = listing?.media ?? library.filter { soundEffectIDs.contains($0.id) }
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                if let current = listing?.current {
                    Button {
                        editor.mediaDirectory = listing?.parent
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                            Text(current.source.name).lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .buttonStyle(QuietButtonStyle())
                    .help("返回上一级")
                    .accessibilityLabel("返回上一级，当前文件夹 " + current.source.name)
                    Spacer(minLength: 0)
                }
                if soundEffects && !editor.draft.soundEffectFolders.isEmpty { soundEffectFolderMenu }
                Button(action: editor.chooseMedia) {
                    Label(soundEffects ? "导入音效" : "导入", systemImage: "plus")
                }
                .buttonStyle(WarmButtonStyle())
                .disabled(editor.isImporting)
                .help((soundEffects ? "导入音频文件或文件夹" : "导入素材或文件夹") + "  " + shortcuts[.importVideo].label)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding(.horizontal, 12)
            .padding(.top, 10)
            if media.isEmpty && folders.isEmpty && listing?.current != nil {
                Text("此文件夹暂无素材")
                    .font(.caption).foregroundStyle(Style.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if media.isEmpty && folders.isEmpty {
                emptyLibrary(soundEffects: soundEffects)
                    .padding(14)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        Group {
                            if soundEffects && !editor.draft.soundEffectFolders.isEmpty {
                                categorizedSoundEffects(media)
                            } else {
                                LazyVStack(alignment: .leading, spacing: 7) {
                                    ForEach(folders) { folder in
                                        Button {
                                            editor.mediaDirectory = folder.id
                                        } label: {
                                            HStack(spacing: 8) {
                                                Image(systemName: "folder.fill").foregroundStyle(Style.gold)
                                                Text(folder.source.name).lineLimit(1).truncationMode(.middle)
                                                Spacer(minLength: 3)
                                                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Style.muted)
                                            }
                                            .font(.system(size: 12, weight: .medium)).foregroundStyle(Style.ink)
                                            .padding(.horizontal, 9).frame(height: 32)
                                            .background(Style.surface, in: RoundedRectangle(cornerRadius: 6))
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("打开文件夹 " + folder.source.name)
                                        .help(folder.id.path)
                                    }
                                    if !media.isEmpty { mediaGrid(media) }
                                }
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 13)
                    }
                    .id(listing?.current?.id)
                    .scrollIndicators(.automatic)
                    .task(id: editor.mediaRevealID) {
                        guard let id = editor.mediaRevealID, media.contains(where: { $0.id == id }) else { return }
                        await Task.yield()
                        guard !Task.isCancelled, editor.mediaRevealID == id else { return }
                        proxy.scrollTo(id, anchor: .center)
                        editor.mediaRevealID = nil
                    }
                }
                HStack {
                    if !folders.isEmpty { Text("\(folders.count) 个文件夹") }
                    Text(editor.isImporting ? "正在导入…" : "\(media.count) 个" + (soundEffects ? "音效" : "素材"))
                    Spacer()
                }
                .font(.system(size: 10))
                .foregroundStyle(Style.muted)
                .padding(.horizontal, 14)
                .frame(height: 27)
                .overlay(alignment: .top) { Rectangle().fill(Style.line).frame(height: 1) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Style.white)
        .contentShape(Rectangle())
        .overlay {
            if isTargeted {
                RoundedRectangle(cornerRadius: 8).strokeBorder(Style.gold, lineWidth: 2).padding(4).allowsHitTesting(false)
            }
        }
        .mediaFileDrop(isTargeted: $isTargeted) { urls, _ in editor.importURLs(urls, asSoundEffects: soundEffects) }
        .task(id: soundEffects) {
            guard soundEffects else { return }
            while !Task.isCancelled {
                await editor.refreshSoundEffectFolders()
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }

    }

    private var soundEffectFolderMenu: some View {
        Menu {
            Button("刷新文件夹", systemImage: "arrow.clockwise") {
                Task { await editor.refreshSoundEffectFolders(retryFailed: true) }
            }
            Divider()
            ForEach(editor.draft.soundEffectFolders) { folder in
                Button("停止同步 \(folder.name)", systemImage: "link.badge.minus") {
                    editor.stopSyncingSoundEffectFolder(folder)
                }
                .help(folder.url.path)
            }
        } label: {
            Label("已链接的文件夹", systemImage: "folder.badge.gearshape")
                .labelStyle(.iconOnly)
        }
        .fixedSize()
        .disabled(editor.isImporting)
        .help("刷新或停止同步音效文件夹")
    }

    private func categorizedSoundEffects(_ media: [Media]) -> some View {
        let folders = editor.draft.soundEffectFolders.sorted { $0.url.path.count > $1.url.path.count }
        let groups = Dictionary(grouping: media) { asset -> SoundEffectCategory? in
            guard let file = asset.url else { return nil }
            for folder in folders {
                if let directory = folder.category(for: file) {
                    return SoundEffectCategory(directory: directory, name: folder.categoryName(for: directory))
                }
            }
            return nil
        }
        let categories = groups.keys.compactMap { $0 }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.directory.path < $1.directory.path : order == .orderedAscending
        }
        return LazyVStack(alignment: .leading, spacing: 14) {
            ForEach(categories, id: \.self) { category in
                VStack(alignment: .leading, spacing: 5) {
                    soundEffectCategoryTitle(category.name).help(category.directory.path)
                    mediaGrid(groups[category] ?? [])
                }
            }
            if let ungrouped = groups[nil] {
                VStack(alignment: .leading, spacing: 5) {
                    if !categories.isEmpty { soundEffectCategoryTitle("单独导入") }
                    mediaGrid(ungrouped)
                }
            }
        }
    }

    private func soundEffectCategoryTitle(_ name: String) -> some View {
        Label(name, systemImage: "folder")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Style.ink)
            .lineLimit(1)
            .truncationMode(.middle)
            .accessibilityAddTraits(.isHeader)
    }

    private func mediaGrid(_ media: [Media]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 102, maximum: 180), spacing: 9)], alignment: .leading, spacing: 11) {
            ForEach(media) { asset in
                MediaCard(media: asset, image: editor.thumbnails[asset.id]?.first,
                          isSelected: editor.selection == .media(asset.id),
                          isMissing: editor.missingLibraryMediaIDs.contains(asset.id),
                          select: { editor.selectMedia(asset) },
                          add: { editor.appendToTimeline([asset]) },
                          drag: { drag(asset, $0, $1) },
                          remove: { editor.removeMissingLibraryMedia(asset) })
                    .id(asset.id)
                    .task(id: asset.url) { await editor.watchLibraryLink(for: asset) }
            }
        }
    }

    private var aiVideoLibrary: some View {
        VStack(spacing: 0) {
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(editor.draft.aiVideoSegments) { segment in
                            aiVideoRow(segment)
                        }
                        let files = editor.libraryAssets.aiFiles
                        if !files.isEmpty {
                            Text("AI 视频素材")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Style.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            mediaGrid(files)
                        }
                    }
                    .padding(10)
                }
                .onAppear {
                    switch editor.selection {
                    case .clip(let id), .pendingAI(let id): scroll.scrollTo(id)
                    default: break
                    }
                }
                .onChange(of: editor.draft.aiVideoSegments.count) { old, new in
                    if new > old, let last = editor.draft.aiVideoSegments.last {
                        scroll.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            Rectangle().fill(Style.line).frame(height: 1)
            Button {
                editingSegmentID = editor.addAIVideoSegment()
            } label: {
                Label("添加片段", systemImage: "plus").frame(maxWidth: .infinity)
            }
            .buttonStyle(WarmButtonStyle(prominent: true))
            .padding(10)
        }
    }

    private func aiVideoRow(_ segment: AIVideoSegment) -> some View {
        let asset = editor.draft.aiMedia(for: segment.id)
        let status = segment.status(media: asset, isGenerating: editor.generatingAIVideos.contains(segment.id),
                                    hasFailed: editor.aiVideoFailures[segment.id] != nil)
        let selected = editor.selection == .clip(segment.id) || editor.selection == .pendingAI(segment.id)
        let name = segment.name
        return HStack(spacing: 3) {
            Button { editor.selectAISegment(segment) } label: {
                HStack(spacing: 5) {
                    ViewThatFits(in: .horizontal) {
                        if let asset, asset.url != nil {
                            HStack(spacing: 5) {
                                Thumb(image: editor.thumbnails[asset.id]?.first, fallbackIcon: "film")
                                    .frame(width: 46, height: 27)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))
                                Text(name)
                            }
                        }
                        Text(name)
                    }
                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
                    .foregroundStyle(Style.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    AIVideoStatusLabel(status: status)
                }
                .padding(.leading, 8)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(Text(name))
            .accessibilityValue(Text(status.title))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(name)
            Button { editingSegmentID = segment.id } label: {
                Image(systemName: "pencil").frame(width: 22, height: 28).contentShape(Rectangle())
            }
            .accessibilityLabel("编辑" + name)
            .help("编辑" + name)
            Button { editor.removeAIVideoSegment(segment.id) } label: {
                Image(systemName: "trash").frame(width: 22, height: 28).contentShape(Rectangle())
            }
            .foregroundStyle(Style.secondary)
            .accessibilityLabel("删除" + name)
            .help("删除" + name)
        }
        .buttonStyle(.plain)
        .padding(.trailing, 4)
        .frame(height: 37)
        .background(selected ? Style.softGold : Style.surface, in: RoundedRectangle(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7).strokeBorder(selected ? Style.gold : Style.line, lineWidth: selected ? 1.5 : 1)
                .allowsHitTesting(false)
        }
    }

    private var textLibrary: some View {
        VStack(alignment: .leading) {
            Button(action: editor.addText) {
                VStack(spacing: 10) {
                    Text("Aa")
                        .font(.system(size: 24, weight: .semibold, design: .serif))
                        .foregroundStyle(Style.gold)
                        .accessibilityHidden(true)
                    Label("新建文本", systemImage: "plus")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Style.ink)
                }
                .frame(width: 130, height: 91)
                .background(Style.softGold, in: RoundedRectangle(cornerRadius: 9))
                .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(Style.lineStrong) }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("在播放头位置插入文本")
            HStack(spacing: 7) {
                Button(action: editor.recognizeSpeech) {
                    Text("智能生成口播").frame(maxWidth: .infinity)
                }
                .disabled(editor.isRecognizingSpeech)
                .help("识别所选音频。未选中有效音频时，识别整条时间线的混音")

                Button {
                    manuscriptText = editor.draft.captionManuscript ?? ""
                    showManuscript = true
                } label: {
                    Text("按文案对齐").frame(maxWidth: .infinity)
                }
                .disabled(editor.manuscriptAudio == nil || editor.isRecognizingSpeech)
                .help("粘贴整篇口播稿，在 A1 最长的音频片段中定位各句")
            }
            .buttonStyle(WarmButtonStyle(horizontalPadding: 5))
            .minimumScaleFactor(0.84)
            .sheet(isPresented: $showManuscript) {
                if let audio = editor.manuscriptAudio {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("按文案对齐").font(.title2.bold())
                            Spacer()
                            Button("粘贴全文") {
                                if let text = ManuscriptClipboard.read() {
                                    manuscriptText = text
                                }
                            }
                            .help("用剪贴板里的纯文本或 Markdown 替换文案")
                        }
                        Text("A1 · " + (editor.media(for: audio.clip.mediaID)?.name ?? "所选片段"))
                            .lineLimit(1).truncationMode(.middle)
                        Text("粘贴完整口播稿。字幕按实说内容生成，逗号处分条，重录保留每一遍。")
                            .foregroundStyle(.secondary)
                        TextEditor(text: $manuscriptText)
                            .font(.body).padding(5)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Style.lineStrong).allowsHitTesting(false))
                            .accessibilityLabel("完整口播文案")
                        HStack {
                            Text("\(manuscriptText.count) 字符").foregroundStyle(.secondary)
                            Spacer()
                            Button("取消") { showManuscript = false }.keyboardShortcut(.cancelAction)
                            Button("对齐并生成字幕") {
                                showManuscript = false
                                editor.alignManuscript(manuscriptText, to: audio)
                            }
                            .keyboardShortcut(.defaultAction)
                            .disabled(ManuscriptAlignment.clauses(in: manuscriptText).isEmpty)
                        }
                    }
                    .padding(22).frame(minWidth: 540, idealWidth: 640, minHeight: 340, idealHeight: 440)
                }
            }
            Button { openWindow(id: SpeechCutView.windowID) } label: {
                Label("智能剪口播", systemImage: "scissors").frame(maxWidth: .infinity)
            }
            .buttonStyle(WarmButtonStyle(prominent: true))
            .disabled(editor.isRecognizingSpeech)
            HStack(spacing: 7) {
                Text(editor.speechStatus ?? "可识别所选音频或整条时间线")
                    .font(.system(size: 10))
                    .foregroundStyle(Style.muted)
                if editor.isRecognizingSpeech {
                    Button("取消", action: editor.cancelSpeechRecognition)
                        .buttonStyle(QuietButtonStyle())
                        .fixedSize()
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
    }

    private func emptyLibrary(soundEffects: Bool) -> some View {
        VStack(spacing: 11) {
            if soundEffects {
                Image(systemName: "waveform")
                    .font(.system(size: 25, weight: .medium))
                    .foregroundStyle(Style.gold)
                    .accessibilityHidden(true)
            } else {
                FileFrame()
            }
            Text(soundEffects ? "暂无音效" : "添加素材")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Style.ink)
            Text(soundEffects ? "拖入音频文件或已分类的文件夹" : "拖入视频、图片、音频或文件夹")
                .font(.system(size: 11))
                .foregroundStyle(Style.muted)
            if editor.isImporting { ProgressView().controlSize(.small) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Style.surface, in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            RoundedRectangle(cornerRadius: 11)
                .strokeBorder(Style.lineStrong, style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
        }
    }
}

private struct MediaCard: View {
    let media: Media
    let image: CGImage?
    let isSelected: Bool
    let isMissing: Bool
    let select: () -> Void
    let add: () -> Void
    let drag: (CGPoint, Bool) -> Void
    let remove: () -> Void
    @State private var hovering = false

    private var cardFill: Color {
        if media.isCompound { return isSelected || hovering ? Style.compoundHeader : Style.compoundFill }
        return isSelected ? Style.softGold : (hovering ? Style.cream : .clear)
    }

    var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: 5) {
                thumbnail
                    .frame(height: 67)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(alignment: .bottomTrailing) {
                        if !isMissing && media.kind != .image {
                            Text(Style.duration(media.duration))
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 3))
                                .padding(4)
                        }
                    }
                Text(media.name)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(Style.ink)
                    .padding(.horizontal, 2)
            }
            .padding(4)
            .background(cardFill, in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9).strokeBorder(isSelected ? (media.isCompound ? Style.compoundAccent : Style.gold) : .clear, lineWidth: 1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(DragGesture(minimumDistance: 5, coordinateSpace: .named("editorWorkspace"))
            .onChanged { if !isMissing { drag($0.location, false) } }
            .onEnded { drag($0.location, true) })
        .onHover { hovering = $0 }
        .help(isMissing ? "素材链接失败 · \(media.fileName)" : media.fileName)
        .accessibilityLabel(Text(media.name))
        .accessibilityValue(isMissing ? Text("素材链接失败") : Text(""))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .overlay(alignment: .topTrailing) {
            if !isMissing {
                Button(action: add) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Style.ink)
                        .frame(width: 23, height: 23)
                        .background(Style.paper, in: Circle())
                }
                .buttonStyle(.plain)
                .padding(8)
                .help("添加到时间线末尾")
                .accessibilityLabel(Text("添加 \(media.name) 到时间线"))
            }
        }
        .contextMenu {
            if isMissing { Button("删除", systemImage: "trash", role: .destructive, action: remove) }
        }
    }

    @ViewBuilder private var thumbnail: some View {
        if isMissing {
            VStack(spacing: 5) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 16))
                Text("素材链接失败").font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(.red)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.red.opacity(0.08))
            .accessibilityHidden(true)
        } else {
            Thumb(image: image, fallbackIcon: media.kind.icon)
        }
    }
}

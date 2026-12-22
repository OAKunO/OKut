import AppKit
import OKutCore
import SwiftUI

struct SpeechCutView: View {
    static let windowID = "speechCut"
    let editor: Editor
    let editorWindow: NSWindow?
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var session: SpeechCutSession?
    @State private var referencesOpen = false
    @FocusState private var manuscriptFocused: Bool
    @State private var anchor: Int?
    @State private var pauseAnalysisFailed = false
    @State private var status: String?
    @State private var job: Task<Void, Never>?
    @State private var selectingByManuscript = false
    @State private var workspaces: [SpeechCutScope: SpeechCutSession] = [:]

    private enum SpeechCutScope: Hashable {
        case timeline
        case clip(UUID)

        init(_ input: SpeechCutInput) {
            switch input {
            case .timeline: self = .timeline
            case .clip(let source): self = .clip(source.audio.placement.id)
            }
        }
    }
    private static let glyphSpace = "SpeechCutGlyphContent"

    init(editor: Editor, editorWindow: NSWindow?) {
        self.editor = editor
        self.editorWindow = editorWindow
        _session = State(initialValue: editor.initialSpeechCut)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let session, let binding = Binding($session) {
                sourcePicker(session)
                DisclosureGroup("参考稿与参考词（可选）", isExpanded: $referencesOpen) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("口播稿").font(.caption)
                            Spacer()
                            Button("粘贴全文") {
                                if let text = ManuscriptClipboard.read() {
                                    binding.manuscript.wrappedValue = text
                                    manuscriptFocused = true
                                }
                            }
                            .buttonStyle(QuietButtonStyle())
                            .help("用剪贴板里的纯文本或 Markdown 替换参考稿")
                        }
                        TextEditor(text: binding.manuscript)
                            .font(.body).frame(height: 55)
                            .focused($manuscriptFocused)
                            .accessibilityLabel("参考口播稿")
                            .help("支持纯文本和 Markdown")
                            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Style.line).allowsHitTesting(false))
                        TextField("参考词，例如 OKut、26级、DaVinci", text: binding.vocabulary)
                            .textFieldStyle(.roundedBorder).accessibilityLabel("参考词")
                            .disabled(job != nil)
                    }
                    .disabled(selectingByManuscript)
                    .padding(.top, 5)
                }
                HStack {
                    if job != nil {
                        ProgressView().controlSize(.small)
                        Button(selectingByManuscript ? "取消选字" : "取消识别") { job?.cancel() }
                    } else {
                        Button("Whisper 识别", action: recognize)
                            .buttonStyle(WarmButtonStyle())
                            .help("在本机识别口播，按实际发音生成带时间的字格。")
                        Button { selectByManuscript() } label: {
                            Label("按参考稿选字", systemImage: "text.badge.checkmark")
                        }
                        .buttonStyle(WarmButtonStyle(prominent: true))
                        .help("自动准备 Whisper 字格，再由所选模型对照参考稿选遍、校字和分句。已有识别结果会直接复用。")
                    }
                    Text(status ?? (session.currentRecognition || session.phrases.isEmpty
                                    ? "字级时间按本地识别结果估算" : "参考词已修改，选字时会自动更新识别"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(3)
                        .help(status ?? "")
                }
                if !session.phrases.isEmpty {
                    selectionBar(session)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 14) {
                            ForEach(session.phrases) { phrase in
                                phraseRow(phrase, selection: session.selected)
                            }
                        }
                        .padding(12)
                        .coordinateSpace(name: Self.glyphSpace)
                        .backgroundPreferenceValue(SpeechGlyphFrames.self) { frames in
                            SpeechGlyphDragInput(frames: frames, enabled: job == nil && session.currentRecognition,
                                                 begin: beginSelection, update: { self.session?.selected = $0 })
                        }
                    }
                    .background(Style.white, in: RoundedRectangle(cornerRadius: 8))
                    .disabled(job != nil || !session.currentRecognition)
                } else {
                    ContentUnavailableView("等待识别口播", systemImage: "waveform",
                                           description: Text("识别后可以逐字选择要保留的内容。"))
                        .frame(maxHeight: .infinity)
                }
                Divider()
                HStack {
                    Toggle("同时生成字幕", isOn: binding.includeCaptions)
                    Spacer()
                    Text(!session.hasCurrentPauseMap && !session.phrases.isEmpty && !pauseAnalysisFailed
                         ? "正在核对静音…" : "保留 " + Style.duration(session.keptDuration(grid: editor.draft.frameGrid)))
                        .monospacedDigit().foregroundStyle(.secondary)
                    Button("只生成字幕") { apply(captionsOnly: true) }
                        .buttonStyle(WarmButtonStyle())
                        .disabled(job != nil || !session.currentRecognition || session.selected.isEmpty)
                        .help("按当前选区生成或更新字幕，保留音视频片段和剪辑点。")
                    Button(session.includeCaptions ? "裁切并生成字幕" : "一键裁切") { apply() }
                        .buttonStyle(WarmButtonStyle(prominent: true))
                        .disabled(job != nil || !session.currentRecognition || session.selected.isEmpty ||
                                  (!session.hasCurrentPauseMap && !pauseAnalysisFailed))
                }
            } else {
                ContentUnavailableView("时间线上还没有口播", systemImage: "waveform",
                                       description: Text("先把带声音的视频或音频放到时间线，再打开智能剪口播。"))
            }
        }
        .padding(20)
        .frame(minWidth: 560, maxWidth: .infinity, minHeight: 470, maxHeight: .infinity, alignment: .topLeading)
        .background(Style.paper)
        // The retained window can be built for a new draft before its first import completes.
        .onChange(of: editor.draft.audioTracks.contains { !$0.placements.isEmpty }, initial: true) { _, hasAudio in
            if hasAudio && session == nil { session = editor.initialSpeechCut }
        }
        .task(id: session?.phrases.isEmpty == false ? session?.source : nil) {
            guard let input = session?.source, session?.phrases.isEmpty == false, session?.hasCurrentPauseMap == false else { return }
            pauseAnalysisFailed = false
            let media: Media?
            if case .clip(let source) = input { media = editor.media(for: source.audio.placement.clip.mediaID) }
            else { media = nil }
            do {
                let map: SpeechPauseMap
                if let current = session, let audio = try? editor.speechInput(for: current),
                   let measured = try? await SpeechService.pauses(for: audio) {
                    map = measured
                } else {
                    try Task.checkCancellation()
                    map = try await SpeechPauseMap.measure(input, media: media, cached: media.flatMap { editor.waveforms[$0.id] })
                }
                try Task.checkCancellation()
                guard session?.source == input, session?.hasCurrentPauseMap == false else { return }
                session?.pauseMap = map
            } catch {
                guard !Task.isCancelled, session?.source == input else { return }
                pauseAnalysisFailed = true
                if job == nil { status = "无法读取波形，裁切将仅使用字格时间。" }
            }
        }
        .onExitCommand { dismissWindow(id: Self.windowID) }
        .onAppear { editor.speechWindowOpen = true }
        .onDisappear { editor.speechWindowOpen = false; saveAndCancelRecognition() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            // Save while the editor can still write, before its close handler ends the session.
            if let editorWindow, notification.object as? NSWindow === editorWindow {
                saveAndCancelRecognition()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            saveAndCancelRecognition()
        }
    }

    private func saveAndCancelRecognition() {
        job?.cancel()
        if let session, editor.draft.canResumeSpeechCut(session) { editor.saveSpeechCut(session) }
    }

    private func sourcePicker(_ current: SpeechCutSession) -> some View {
        let title: String
        let scope: String
        switch current.source {
        case .timeline:
            title = "整条时间线混音"
            scope = "裁切所有轨道"
        case .clip(let source):
            title = editor.media(for: source.audio.placement.clip.mediaID)?.fileName ?? "音频"
            scope = source.videos.isEmpty ? "仅裁音频" : "关联音画同步裁切"
        }
        return HStack {
            Menu {
                Button("整条时间线混音 · 时长 " + Style.duration(editor.draft.duration)) {
                    chooseSource(.timeline(editor.draft.speechCutTimeline))
                }
                Divider()
                ForEach(Array(editor.draft.audioTracks.enumerated()), id: \.element.id) { index, track in
                    ForEach(track.placements) { clip in
                        Button("A\(index + 1) · " + (editor.media(for: clip.clip.mediaID)?.fileName ?? "音频") +
                               " · 时长 " + Style.duration(clip.clip.duration) + " · 起点 " + Style.duration(clip.position)) {
                            if let source = editor.draft.speechCutSource(for: clip.id) { chooseSource(.clip(source)) }
                        }
                    }
                }
            } label: {
                Text(title).lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity)
            .disabled(job != nil).accessibilityLabel("选择分析范围")
            .accessibilityValue(title + "，时长 " + Style.duration(current.source.duration))
            Text("时长 " + Style.duration(current.source.duration))
                .monospacedDigit().fixedSize()
            Text(scope).font(.caption).foregroundStyle(.secondary).fixedSize()
        }
    }

    private func chooseSource(_ input: SpeechCutInput) {
        guard let current = session, current.source != input else { return }
        pauseAnalysisFailed = false
        workspaces[SpeechCutScope(current.source)] = current
        let key = SpeechCutScope(input)
        if let saved = workspaces[key], saved.source == input {
            session = saved
        } else {
            session = editor.newSpeechCut(input)
            session?.manuscript = current.manuscript
            session?.vocabulary = current.vocabulary
            session?.includeCaptions = current.includeCaptions
        }
        anchor = nil
        status = nil
    }

    private func selectionBar(_ current: SpeechCutSession) -> some View {
        HStack {
            Text("保留 \(current.selected.count) 字").font(.headline)
            Text("按住拖选 · ⇧ 连选").font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("校字分句") { selectByManuscript(polishOnly: true) }
                .buttonStyle(WarmButtonStyle(horizontalPadding: 8, fill: Style.white))
                .disabled(!current.currentRecognition)
                .help("按参考稿校正识别文字并拆成短字幕，保留已选范围。")
            Button("全选") {
                session?.selected = Set(current.phrases.flatMap { $0.glyphs.map(\.id) })
                anchor = nil
            }
            Button("清空") { session?.selected = []; anchor = nil }
        }.disabled(job != nil)
    }

    private func phraseRow(_ phrase: SpeechCutPhrase, selection: Set<Int>) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(Style.duration(phrase.glyphs[0].time.lowerBound)).monospacedDigit()
                let allKept = phrase.glyphs.allSatisfy { selection.contains($0.id) }
                Button {
                    let ids = phrase.glyphs.map(\.id)
                    if ids.allSatisfy(selection.contains) { session?.selected.subtract(ids) }
                    else { session?.selected.formUnion(ids) }
                    anchor = nil
                } label: {
                    Label(allKept ? "取消整句" : "保留整句", systemImage: allKept ? "checkmark.circle.fill" : "plus.circle")
                }
                .buttonStyle(WarmButtonStyle(horizontalPadding: 8, fill: Style.white))
                if session?.currentManuscript == true, let ref = phrase.manuscript {
                    Text("稿 · " + ref.text).lineLimit(1).truncationMode(.tail)
                }
            }.font(.caption).foregroundStyle(Style.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 30, maximum: 36), spacing: 4)], alignment: .leading, spacing: 4) {
                ForEach(phrase.glyphs) { glyph in
                    let kept = selection.contains(glyph.id)
                    Button { toggle(glyph.id, selected: selection) } label: {
                        Text(SpeechAlignment.simplifiedChinese(glyph.text))
                            .font(.system(size: 16, weight: kept ? .semibold : .regular))
                            .lineLimit(1).minimumScaleFactor(0.45)
                            .frame(maxWidth: .infinity, minHeight: 30)
                            .foregroundStyle(kept ? Style.ink : Style.secondary)
                            .background(kept ? Style.warm : Style.surface, in: RoundedRectangle(cornerRadius: 5))
                            .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(kept ? Style.gold : Style.line) }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityAddTraits(kept ? .isSelected : [])
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(key: SpeechGlyphFrames.self,
                                                   value: [glyph.id: geometry.frame(in: .named(Self.glyphSpace))])
                        }
                    }
                    .help(Style.duration(glyph.time.lowerBound) + " – " + Style.duration(glyph.time.upperBound) +
                          (glyph.heard.map { " · 原识别：" + $0 } ?? ""))
                }
            }
        }
    }

    private func toggle(_ id: Int, selected: Set<Int>) {
        let gesture = SpeechGlyphRangeSelection(at: id, selection: selected,
                                              extendingFrom: NSEvent.modifierFlags.contains(.shift) ? anchor : nil)
        anchor = gesture.anchor
        session?.selected = gesture.through(id)
    }

    private func beginSelection(_ id: Int, _ shift: Bool) -> SpeechGlyphRangeSelection? {
        guard let session, job == nil, session.currentRecognition else { return nil }
        let gesture = SpeechGlyphRangeSelection(at: id, selection: session.selected, extendingFrom: shift ? anchor : nil)
        anchor = gesture.anchor
        return gesture
    }

    private func recognizeGrid(for original: SpeechCutSession, usingReferenceTerms: Bool = false) async throws -> SpeechCutSession {
        try Task.checkCancellation()
        guard editor.draft.canResumeSpeechCut(original) else { throw SpeechCutError.obsolete }
        status = "Whisper 正在准备音频…"
        let referenceTerms = usingReferenceTerms ? original.referenceTerms : nil
        let heard = try await editor.recognizeGrid(original, referenceTerms: referenceTerms) { status = $0 }
        try Task.checkCancellation()
        guard var current = session, current.source == original.source, current.vocabulary == original.vocabulary,
              !usingReferenceTerms || current.referenceTerms == referenceTerms,
              editor.draft.canResumeSpeechCut(current) else { throw SpeechCutError.obsolete }
        try current.receive(heard, referenceTerms: referenceTerms)
        session = current
        anchor = nil
        editor.saveSpeechCut(current)
        return current
    }

    private func recognize() {
        guard let original = session, job == nil else { return }
        job = Task {
            defer { job = nil }
            do {
                _ = try await recognizeGrid(for: original)
                status = "Whisper 识别完成，字级时间为估算。"
            } catch {
                status = Task.isCancelled ? "识别已取消" : error.localizedDescription
            }
        }
    }

    private func selectByManuscript(polishOnly: Bool = false) {
        guard let original = session, job == nil, !polishOnly || original.currentRecognition else { return }
        guard !ManuscriptAlignment.clauses(in: original.manuscript).isEmpty else {
            referencesOpen = true
            manuscriptFocused = true
            status = "请先粘贴参考口播稿。"
            return
        }
        selectingByManuscript = true
        job = Task {
            defer { selectingByManuscript = false; job = nil }
            do {
                guard editor.draft.canResumeSpeechCut(original) else { throw SpeechCutError.obsolete }
                let route = try ChatModelLibrary.shared.route(editor.videoChat.selectedModel)
                let reuse = polishOnly ? original.currentRecognition : original.reusableForManuscript
                let grid = reuse ? original : try await recognizeGrid(for: original, usingReferenceTerms: true)
                try Task.checkCancellation()
                status = polishOnly ? "模型正在校字、断句…" : "模型正在对照参考稿选字、校字…"
                let suggestion = try await SpeechSelectionClient.suggest(for: grid, polishOnly: polishOnly, document: editor.mcpDraftURL, route: route)
                try Task.checkCancellation()
                guard var current = session, current.source == grid.source, current.vocabulary == grid.vocabulary,
                      current.manuscript == grid.manuscript, current.phrases == grid.phrases,
                      current.selected == grid.selected,
                      editor.draft.canResumeSpeechCut(current) else { throw SpeechCutError.obsolete }
                try current.useSuggestion(suggestion, polishOnly: polishOnly)
                session = current
                anchor = nil
                editor.saveSpeechCut(current)
                if polishOnly {
                    let corrected = current.phrases.flatMap(\.glyphs).filter { $0.heard != nil }.count
                    status = "已校正 \(corrected) 个字格，已按短句排好。"
                } else if !current.selected.isEmpty {
                    do {
                        let reviewed = try await reviewSelectedAudio(current, route: route)
                        status = "建议保留 \(reviewed.selected.count) 个字格，已核对本地两次识别结果。"
                    } catch {
                        status = Task.isCancelled ? "复核已取消，已保留首次选字和校字。"
                            : "已保留首次选字和校字。复核未完成，\(error.localizedDescription)"
                    }
                } else {
                    status = "没有匹配的原话，可手动选字。"
                }
            } catch {
                status = Task.isCancelled ? "选字已取消。" : error.localizedDescription
            }
        }
    }

    private func reviewSelectedAudio(_ primary: SpeechCutSession, route: ChatModelRoute) async throws -> SpeechCutSession {
        let evidence = try await editor.acousticEvidence(for: primary) { status = $0 }
        try Task.checkCancellation()
        var grid = try currentReviewSession(matching: primary)
        if evidence.acousticAlternativeBlocks != primary.acousticAlternativeBlocks {
            grid.acousticAlternativeBlocks = evidence.acousticAlternativeBlocks
            grid.acousticAlternatives = evidence.acousticAlternatives
            session = grid
            editor.saveSpeechCut(grid)
        }
        status = "模型正在核对两次识别有分歧的词…"
        var reviewed = try await SpeechSelectionClient.reviewAcousticAlternatives(for: grid, grid: editor.draft.frameGrid, document: editor.mcpDraftURL, route: route)
        try Task.checkCancellation()
        let latest = try currentReviewSession(matching: grid)
        reviewed.pauseMap = latest.pauseMap
        guard reviewed.hasSameSelectedCuts(as: latest, grid: editor.draft.frameGrid) else {
            throw SpeechSelectionError.invalidResult
        }
        session = reviewed
        editor.saveSpeechCut(reviewed)
        return reviewed
    }

    private func currentReviewSession(matching expected: SpeechCutSession) throws -> SpeechCutSession {
        guard let current = session, editor.draft.canResumeSpeechCut(current) else { throw SpeechCutError.obsolete }
        var comparable = expected
        comparable.pauseMap = current.pauseMap
        guard current == comparable else { throw SpeechCutError.obsolete }
        return current
    }

    private func apply(captionsOnly: Bool = false) {
        guard let session else { return }
        do {
            try editor.applySpeechCut(session, captionsOnly: captionsOnly)
            self.session = editor.draft.speechCut
            dismissWindow(id: Self.windowID)
        } catch { status = error.localizedDescription }
    }
}

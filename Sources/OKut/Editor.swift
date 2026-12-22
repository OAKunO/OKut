import AVFoundation
import AppKit
import Observation
import OKutCore
import UniformTypeIdentifiers

@MainActor @Observable
final class Editor {
    enum Selection: Equatable {
        case media(UUID)
        case clip(UUID)
        case primaryGap(Range<Int64>)
        case pendingAI(UUID)
    }

    struct Message: Identifiable {
        let id = UUID()
        let title: String
        let detail: String
    }

    private struct UndoSnapshot {
        let draft: Draft
        let selection: Selection?
        let additionalClipIDs: Set<UUID>
        let timelineTime: Int64
        let previewMedia: Media?
        let sourceTime: Int64
    }

    private enum UndoGroup: Equatable {
        case batchDrag(Set<UUID>, String, Int)
        case draftName, aiPrompt(UUID), pictureDrag(UUID), textContent(UUID), speedDrag(UUID), audioDrag(UUID)
    }

    private static let clipboardType = NSPasteboard.PasteboardType("com.oakuno.okut.timeline-clips")
    private static let autoCloseGapsKey = "timeline.autoClosePrimaryGaps"
    private static let linkedSelectionKey = "timeline.linkedSelectionEnabled"
    private var clipboardRevision: Int?
    private var undoHistory: [UndoSnapshot] = []
    @ObservationIgnored private var undoGroup: UndoGroup?
    @ObservationIgnored private var speedDragSourceTime: Int64?

    private(set) var draft: Draft {
        didSet {
            mcpRevision += 1
            if draft.media != oldValue.media { mediaByID = Self.indexMedia(draft.media) }
        }
    }
    let videoChat: VideoChat
    var speechWindowOpen = false
    let microphone = MicrophoneRecorder()
    let timelineFrames = TimelineFrameCache()
    private let previewRasters = PreviewRasterCache()
    var workspaceLayout: EditorWorkspaceLayout
    @ObservationIgnored private var mediaByID: [UUID: Media]
    @ObservationIgnored private var libraryCache: (revision: Int, assets: Draft.LibraryAssets)?
    var libraryAssets: Draft.LibraryAssets {
        if let cached = libraryCache, cached.revision == mcpRevision { return cached.assets }
        let assets = draft.libraryAssets(generatedDirectory: store.generatedMediaDirectory)
        libraryCache = (mcpRevision, assets)
        return assets
    }

    private static func indexMedia(_ items: [Media]) -> [UUID: Media] {
        Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
    private(set) var selection: Selection?
    var perspectivePinClipID: UUID?
    var libraryTab = LibraryTab.media
    var mediaDirectory: URL?
    var mediaRevealID: UUID?
    var syncingSpeechCaptions = true
    private var additionalClipIDs: Set<UUID> = []
    private(set) var thumbnails: [UUID: [CGImage]] = [:]
    private(set) var missingLibraryMediaIDs: Set<UUID> = []
    private(set) var waveforms: [UUID: AudioWaveform] = [:]
    private(set) var timelineTime: Int64 = 0
    private(set) var sourceTime: Int64 = 0
    private(set) var previewMedia: Media?
    private(set) var isPlaying = false
    private(set) var isPreparing = false
    private(set) var previewReady = false
    private(set) var previewIssue: String?
    private(set) var isImporting = false
    private(set) var isExporting = false
    private(set) var isCreatingCompound = false
    @ObservationIgnored private var compoundTask: Task<Void, Never>?
    private(set) var isRecognizingSpeech = false
    private(set) var speechStatus: String?
    private(set) var exportPercent: Int?
    private(set) var lastExport: URL?
    private(set) var saveIssue: String?
    var message: Message?
    struct AIFramePick: Equatable {
        let segmentID: UUID
        let boundary: AIFrameBoundary
    }
    var aiFramePick: AIFramePick?
    var aiFrameIssue: String?
    struct ClipFocus: Equatable {
        let clipID: UUID
        let fitEntireClip: Bool
        let requestID = UUID() // Clicking the same row again should bring it back into view.
    }
    private(set) var clipFocus: ClipFocus?
    var aiDetailRequest: UUID?
    private(set) var aiVideoStatus: [UUID: String] = [:]
    enum CodexVideoTaskState: String { case running, completed, blocked, failed, cancelled }
    private(set) var codexVideoTaskState: [UUID: CodexVideoTaskState] = [:]
    private(set) var generatingAIVideos = Set<UUID>()
    private(set) var aiVideoFailures: [UUID: String] = [:]
    private let aiFailureFile: URL
    @ObservationIgnored private var aiVideoTasks: [UUID: Task<Void, Never>] = [:]
    var zoom: Double = 1
    private(set) var autoCloseGapsEnabled = UserDefaults.standard.bool(forKey: Editor.autoCloseGapsKey)
    var linkedSelectionEnabled = UserDefaults.standard.bool(forKey: Editor.linkedSelectionKey) {
        didSet { UserDefaults.standard.set(linkedSelectionEnabled, forKey: Self.linkedSelectionKey) }
    }

    @ObservationIgnored private var player = AVPlayer()
    private(set) var displayPlayer: AVPlayer?
    let mcpProjectID = UUID()
    private(set) var mcpRevision = 0
    var mcpDraftURL: URL { store.url }
    var mcpRecordingDirectory: URL { store.recordingDirectory }
    @ObservationIgnored let recordingTasks = ScreenRecordingTasks()
    @ObservationIgnored let codexRecordingJobs = CodexRecordingJobs()
    var mcpClosed: Bool { isClosing }
    @ObservationIgnored private let store: DraftStore
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var itemObservation: NSKeyValueObservation?
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var pictureTask: Task<Void, Never>?
    @ObservationIgnored private var pictureDirty = false
    @ObservationIgnored private var timingTask: Task<Void, Never>?
    @ObservationIgnored private var timelinePreview: TimelinePreview?
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored private var rejectedFolderAudio: Set<URL> = []
    @ObservationIgnored private var speechTask: Task<Void, Never>?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    var isExportingProject: Bool { isExporting && runningExport?.format != .movie }
    var presentedExport: VideoExportForm?
    @ObservationIgnored private var runningExport: VideoExportForm?
    @ObservationIgnored private var lastExportCodec: VideoExportCodec?
    @ObservationIgnored private var thumbnailTask: Task<Void, Never>?
    @ObservationIgnored private var thumbnailQueue: [Media] = []
    @ObservationIgnored private var waveformTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var seekCounter = 0
    @ObservationIgnored private var isSeeking = false
    @ObservationIgnored private var isClosing = false

    init(draft: Draft, url: URL) {
        mediaByID = Self.indexMedia(draft.media)
        self.draft = draft
        videoChat = VideoChat(draftURL: url)
        aiFailureFile = url.deletingPathExtension().appendingPathExtension("ai-status.json")
        workspaceLayout = EditorWorkspaceLayout.load(for: url)
        store = DraftStore(url: url)
        if FileManager.default.fileExists(atPath: aiFailureFile.path),
           let saved = try? Data(contentsOf: aiFailureFile),
           let failures = try? JSONDecoder().decode([UUID: String].self, from: saved) {
            aiVideoFailures = failures
        } else {
            aiVideoFailures = videoChat.previousShotFailures.filter { id, _ in
                draft.aiMedia(for: id)?.kind == .aiPlaceholder
            }
        }
        player.actionAtItemEnd = .pause
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main
        ) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, self.previewReady, note.object as? AVPlayerItem === self.player.currentItem else { return }
                self.pause()
                self.setTime(self.previewEnd)
            }
        }
        let removedEmptyTracks = self.draft.clearEmptyTracks()
        let removedProjectFolders = self.draft.discardNestedProjectImports()
        let before = undoSnapshot
        if self.draft.simplifySpeechCaptions() > 0 {
            recordUndo(before)
            persist()
        } else if removedProjectFolders || removedEmptyTracks {
            persist()
        }
        videoChat.workspace.changed()
        queueThumbnails(draft.media)
        rebuildPreview()
    }

    func saveWorkspaceLayout() {
        workspaceLayout.save(for: store.url)
    }

    var selectedMedia: Media? {
        guard case .media(let id) = selection else { return nil }
        return media(for: id)
    }

    var selectedClip: PlacedClip? {
        guard case .clip(let id) = selection else { return nil }
        return draft.track(for: id)?.placements.first { $0.id == id }
    }

    var selectedClipIsAudio: Bool {
        guard case .clip(let id) = selection else { return false }
        return draft.track(for: id)?.isAudio == true
    }

    var previewTime: Int64 { previewMedia == nil ? timelineTime : sourceTime }
    var previewDuration: Int64 { previewMedia?.duration ?? draft.duration }
    var previewCanvas: Canvas { previewMedia?.canvas ?? draft.renderCanvas }
    private var previewGrid: FrameGrid { previewCanvas.frameGrid }
    var previewEnd: Int64 { previewGrid.atOrAfter(previewDuration) }
    var previewFrameNumber: Int64 {
        min(previewGrid.atOrBefore(previewTime), previewGrid.lastFrame(of: previewDuration)) / previewGrid.frameTicks
    }
    var displayedTimelineFrame: Int64 { min(timelineTime, draft.frameGrid.lastFrame(of: draft.duration)) }
    var explicitlySelectedClipIDs: Set<UUID> {
        guard case .clip(let id) = selection else { return [] }
        return additionalClipIDs.union([id])
    }

    @ObservationIgnored private var linkedSelectionCache: (revision: Int, explicit: Set<UUID>, expanded: Set<UUID>)?
    @ObservationIgnored private var chatLinkCache: (revision: Int, ids: Set<UUID>, links: [ChatClipLink])?

    @ObservationIgnored private var inspectorCache: (revision: Int, ids: Set<UUID>, group: InspectorSelection?)?

    var inspectorSelection: InspectorSelection? {
        let ids = explicitlySelectedClipIDs
        guard ids.count > 1 else { return nil }
        if let cache = inspectorCache, cache.revision == mcpRevision, cache.ids == ids { return cache.group }
        let group = InspectorSelection(ids, in: draft)
        inspectorCache = (mcpRevision, ids, group)
        return group
    }

    var chatClipLinks: [ChatClipLink] {
        let ids = selectedClipIDs
        guard !ids.isEmpty else { return [] }
        if let cache = chatLinkCache, cache.revision == mcpRevision, cache.ids == ids { return cache.links }
        let links = draft.chatClipLinks(for: ids)
        chatLinkCache = (mcpRevision, ids, links)
        return links
    }

    var selectedClipIDs: Set<UUID> {
        let ids = explicitlySelectedClipIDs
        guard linkedSelectionEnabled, !ids.isEmpty else { return ids }
        if let cached = linkedSelectionCache, cached.revision == mcpRevision, cached.explicit == ids {
            return cached.expanded
        }
        let expanded = ids.union(draft.alignedCounterparts(for: ids))
        linkedSelectionCache = (mcpRevision, ids, expanded)
        return expanded
    }

    func expandingLinkedSelection(_ ids: Set<UUID>) -> Set<UUID> {
        linkedSelectionEnabled ? ids.union(draft.alignedCounterparts(for: ids)) : ids
    }

    private var splitTargets: Set<UUID>? {
        draft.splitTargets(at: timelineTime, preferring: selectedClipIDs)
    }

    var canSplit: Bool {
        previewMedia == nil && draft.canSplit(at: timelineTime, only: splitTargets)
    }

    var canUndo: Bool { !undoHistory.isEmpty }
    var canCopy: Bool { selectedClip != nil }
    var canDeleteSelection: Bool { selectedPrimaryGap != nil || selectedClip != nil }
    var selectedPrimaryGap: Range<Int64>? {
        guard case .primaryGap(let gap) = selection, draft.primaryGap(at: gap.lowerBound) == gap else { return nil }
        return gap
    }
    var canPaste: Bool {
        let pasteboard = NSPasteboard.general
        return clipboardRevision == pasteboard.changeCount || pasteboard.availableType(from: [Self.clipboardType]) != nil
    }

    private var undoSnapshot: UndoSnapshot {
        UndoSnapshot(draft: draft, selection: selection, additionalClipIDs: additionalClipIDs,
                     timelineTime: timelineTime, previewMedia: previewMedia, sourceTime: sourceTime)
    }

    private func recordUndo(_ previous: UndoSnapshot, group: UndoGroup? = nil) {
        if group == nil || group != undoGroup {
            undoHistory.append(previous)
            if undoHistory.count > 80 { undoHistory.removeFirst() }
        }
        undoGroup = group
    }

    func endUndoGroup() {
        undoGroup = nil
        speedDragSourceTime = nil
    }

    func undo() {
        guard let previous = undoHistory.popLast() else { return }
        let replaced = undoSnapshot
        endUndoGroup()
        draft = previous.draft
        selection = previous.selection
        additionalClipIDs = previous.additionalClipIDs
        timelineTime = previous.timelineTime
        previewMedia = previous.previewMedia
        sourceTime = previous.sourceTime
        refreshRestoredPreview(replacing: replaced)
        scheduleDraftSave()
    }

    func toggleAutoCloseGaps() {
        autoCloseGapsEnabled.toggle()
        UserDefaults.standard.set(autoCloseGapsEnabled, forKey: Self.autoCloseGapsKey)
        let previous = undoSnapshot
        guard closeAutomaticGaps() else { return }
        recordUndo(previous)
        scheduleDraftSave()
        refreshTimingPreview(replacing: previous)
    }

    @discardableResult
    private func closeAutomaticGaps() -> Bool {
        guard autoCloseGapsEnabled else { return false }
        var updated = draft
        let removed = updated.closePrimaryGaps(linked: linkedSelectionEnabled)
        guard !removed.isEmpty else { return false }
        let originalTime = timelineTime
        let shiftedTime = removed.reduce(originalTime) { time, gap in
            time - max(0, min(originalTime, gap.upperBound) - gap.lowerBound)
        }
        draft = updated
        timelineTime = draft.frameGrid.cursor(at: shiftedTime, duration: draft.duration)
        if case .primaryGap = selection { selection = nil }
        return true
    }

    func media(for id: UUID) -> Media? {
        access(keyPath: \.draft)
        return mediaByID[id]
    }

    /// The lazy library grid owns these tasks. Scrolling a card away stops its file checks.
    func watchLibraryLink(for asset: Media) async {
        let url = asset.url, id = asset.id
        while !Task.isCancelled && !isClosing {
            let readable = await Task.detached(priority: .utility) { Media.isReadableSource(url) }.value
            guard !Task.isCancelled, !isClosing, mediaByID[id]?.url == url else { return }
            if readable && missingLibraryMediaIDs.contains(id) {
                missingLibraryMediaIDs.remove(id)
            } else if !readable && !missingLibraryMediaIDs.contains(id) {
                missingLibraryMediaIDs.insert(id)
            }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
        }
    }

    private func checkLibraryLink(_ asset: Media) -> Bool {
        if Media.isReadableSource(asset.url) {
            if missingLibraryMediaIDs.contains(asset.id) { missingLibraryMediaIDs.remove(asset.id) }
            return true
        }
        if !missingLibraryMediaIDs.contains(asset.id) { missingLibraryMediaIDs.insert(asset.id) }
        return false
    }

    func removeMissingLibraryMedia(_ asset: Media) {
        guard !checkLibraryLink(asset) else { return }
        let previous = undoSnapshot
        guard draft.removeFromLibrary(asset.id) else { return }
        recordUndo(previous)
        if selection == .media(asset.id) { clearSelection() }
        persist()
    }

    func loadWaveform(_ media: Media) {
        guard !isClosing, !isPlaying, waveforms[media.id] == nil, waveformTasks[media.id] == nil else { return }
        waveformTasks[media.id] = Task(priority: .utility) { [weak self] in
            let waveform = await MediaEngine.waveform(for: media)
            guard let self else { return }
            waveformTasks[media.id] = nil
            if Task.isCancelled {
                loadWaveform(media)
            } else {
                waveforms[media.id] = waveform
            }
        }
    }

    func changeName(_ name: String) {
        guard draft.name != name else { return }
        recordUndo(undoSnapshot, group: .draftName)
        draft.name = name
        persist()
    }

    func addAIVideoSegment() -> UUID {
        recordUndo(undoSnapshot)
        let id = draft.addAIVideoSegment()
        persist()
        return id
    }

    func selectAISegment(_ segment: AIVideoSegment) {
        if let clip = draft.track(for: segment.id)?.placements.first(where: { $0.id == segment.id }) {
            focusAIClip(clip)
        } else {
            additionalClipIDs.removeAll()
            selection = .pendingAI(segment.id)
        }
    }

    private func focusAIClip(_ clip: PlacedClip) {
        additionalClipIDs.removeAll()
        selection = .clip(clip.id)
        revealClip(clip, fitEntireClip: true)
    }

    func jumpToLinkedClip(_ link: ChatClipLink) {
        guard let track = draft.track(for: link.id),
              let placement = track.placements.first(where: { $0.id == link.id }) else { return }
        revealClip(placement, fitEntireClip: false)
    }

    private func revealClip(_ clip: PlacedClip, fitEntireClip: Bool) {
        scrubTimeline(to: draft.frameGrid.atOrAfter(clip.position))
        clipFocus = ClipFocus(clipID: clip.id, fitEntireClip: fitEntireClip)
    }

    func removeAIVideoSegment(_ id: UUID) {
        guard draft.aiVideoSegments.contains(where: { $0.id == id }) else { return }
        let previous = undoSnapshot
        cancelAIVideo(id)
        draft.removeAIVideoSegment(id)
        if selection == .pendingAI(id) { selection = nil }
        finishAIFrameEdit(previous, for: id)
    }

    @discardableResult
    func setAIFrame(_ value: Int64?, at boundary: AIFrameBoundary, for id: UUID) -> Bool {
        guard let segment = draft.aiVideoSegments.first(where: { $0.id == id }) else { return false }
        aiFrameIssue = nil
        guard segment.frame(at: boundary) != value else { return true }
        let previous = undoSnapshot
        do {
            try draft.setAIFrame(value, at: boundary, for: id)
            finishAIFrameEdit(previous, for: id)
            return true
        } catch {
            aiFrameIssue = error.localizedDescription
            return false
        }
    }

    func fillAIFramesFromSelection(for id: UUID) {
        aiFrameIssue = nil
        aiFramePick = nil
        let selected = selectedClipIDs
        let previous = undoSnapshot
        if draft.fillAIFrames(for: id, from: selected) {
            finishAIFrameEdit(previous, for: id)
        }
    }

    private func finishAIFrameEdit(_ previous: UndoSnapshot, for id: UUID) {
        recordUndo(previous)
        if selection == .pendingAI(id), draft.track(for: id) != nil {
            selection = .clip(id)
        } else if selection == .clip(id), draft.track(for: id) == nil,
                  draft.aiVideoSegments.contains(where: { $0.id == id }) {
            additionalClipIDs.removeAll()
            selection = .pendingAI(id)
        }
        let selected = explicitlySelectedClipIDs
        if !selected.isEmpty {
            let remaining = selected.intersection(draft.placements.map(\.id))
            if remaining != selected { replaceClipSelection(with: remaining) }
        }
        let hadVideo = previous.draft.aiMedia(for: id)?.kind == .video
        if !generatingAIVideos.contains(id) { aiVideoStatus[id] = nil }
        if draft.duration != previous.draft.duration || hadVideo {
            timelineTime = draft.frameGrid.cursor(at: timelineTime, duration: draft.duration)
            if previewMedia == nil { rebuildPreview() }
        }
        persist()
    }

    func changeAIPrompt(_ text: String, for id: UUID) {
        guard let segment = draft.aiVideoSegments.first(where: { $0.id == id }), text != (segment.prompt ?? "") else { return }
        recordUndo(undoSnapshot, group: .aiPrompt(id))
        draft.setAIPrompt(text, for: id)
        persist()
    }

    func cancelAIVideo(_ id: UUID) {
        aiVideoTasks[id]?.cancel()
    }

    func startChatGeneration(_ plan: VideoChatPlan, job: VideoChat.Job, basedOn baseline: Draft) throws -> UUID {
        // All shots use the same reserved storyboard snapshot, regardless of render completion order.
        let change = job.isShot ? (draft: baseline, id: job.id) : try plan.placement(in: draft)
        let id = change.id
        guard let placed = change.draft.track(for: id)?.placements.first(where: { $0.id == id }) else { throw AIVideoError.missingRange }
        guard draft.aiVideoInputsMatch(baseline, in: placed.position..<placed.end, excluding: job.unchangedSiblingIDs(in: draft).subtracting([id])),
              (!job.isShot && plan.action == .create) || draft.aiVideoSegments.first(where: { $0.id == id }) == baseline.aiVideoSegments.first(where: { $0.id == id })
        else { throw AIVideoError.stale }
        guard aiVideoTasks[id] == nil else { throw AIVideoError.worker("该片段正在制作，请稍后重试。") }
        if !job.isShot && plan.action == .create {
            try commitTimelineEdit(change.draft, reservingPlaceholders: true)
            videoChat.notePlacement(id, by: job, in: draft)
        }
        generateAIVideo(id, mode: plan.mode, chatPlan: plan, staged: change.draft, chatJob: job)
        return id
    }

    func generateAIVideo(_ id: UUID, mode: AIVideoMode, chatPlan: VideoChatPlan? = nil, staged: Draft? = nil,
                         chatJob: VideoChat.Job? = nil) {
        guard !isClosing, aiVideoTasks[id] == nil else { return }
        let base = draft, creationRevision = mcpRevision
        let snapshot = staged ?? base
        let previousSource = base.aiMedia(for: id).map { asset in
            if let url = asset.url, url.deletingLastPathComponent().standardizedFileURL == store.generatedMediaDirectory.standardizedFileURL {
                let scene = url.deletingPathExtension().appendingPathExtension("py")
                if FileManager.default.fileExists(atPath: scene.path) { return scene }
            }
            return store.aiWorkspaceDirectory.appendingPathComponent("生成素材").appendingPathComponent(asset.id.uuidString)
                .appendingPathComponent("scene.py")
        }
        guard let brief = try? snapshot.aiVideoBrief(for: id, mode: mode) else {
            aiVideoStatus[id] = AIVideoError.missingRange.localizedDescription
            return
        }
        let destination = store.generatedMediaDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        generatingAIVideos.insert(id)
        if mode == .codexTask {
            codexVideoTaskState[id] = .running
            aiVideoStatus[id] = "正在检查 Codex 和视频校验工具…"
        } else {
            aiVideoStatus[id] = "正在准备片段…"
        }
        aiVideoTasks[id] = Task {
            var receipt: String?
            var outcome = VideoChat.ShotState.completed
            defer {
                aiVideoTasks[id] = nil
                generatingAIVideos.remove(id)
                if let chatJob, let receipt { videoChat.finished(chatJob, message: receipt, state: outcome, in: self) }
            }
            do {
                try await finishPendingSave()
                let result = try await AIVideoGeneration.run(snapshot, for: id, brief: brief, destination: destination,
                                                            chatRequest: chatJob?.request, isChatRevision: chatPlan?.action == .revise,
                                                            route: chatJob?.route, document: store.url, previousSource: previousSource,
                                                            usage: { [weak self] counts in
                    if let chatJob { await self?.videoChat.recordUsage(counts, for: chatJob) }
                }) { [weak self] status in
                    await self?.setAIVideoStatus(status, for: id)
                }
                try Task.checkCancellation()
                guard !isClosing,
                      mode == .codexTask || draft.aiVideoInputsMatch(base, in: brief.range, excluding: chatJob?.unchangedSiblingIDs(in: draft).subtracting([id]) ?? []),
                      draft.aiVideoSegments.first(where: { $0.id == id }) == base.aiVideoSegments.first(where: { $0.id == id })
                else { throw AIVideoError.stale }
                var updated = draft
                if let chatPlan, chatPlan.action == .revise { updated = try chatPlan.placement(in: draft).draft }
                guard (try? updated.aiVideoBrief(for: id, mode: mode)) == brief else { throw AIVideoError.stale }
                let previous = undoSnapshot
                if mode == .codexTask {
                    var updated = draft
                    try updated.saveAICodexTaskVideo(result.media, for: id, title: result.title)
                    try saveImmediately(updated)
                    recordUndo(previous)
                    draft = updated
                    saveIssue = nil
                    queueThumbnails([result.media])
                    recordAIVideoFailure(nil, for: id)
                    codexVideoTaskState[id] = .completed
                    aiVideoStatus[id] = "已保存到「AI 视频」"
                    return
                }
                let asset = try updated.installAIVideo(result.media, for: id, mode: mode, title: result.title)
                try saveImmediately(updated)
                // One undo removes a chat-created clip if the placeholder was the last edit.
                if chatJob?.isShot == true || chatPlan?.action != .create || mcpRevision != creationRevision { recordUndo(previous) }
                draft = updated
                saveIssue = nil
                queueThumbnails([asset])
                if previewMedia == nil { rebuildPreview() }
                recordAIVideoFailure(nil, for: id)
                aiVideoStatus[id] = "已填入时间线"
                if let chatJob {
                    videoChat.notePlacement(id, by: chatJob, in: draft)
                    receipt = result.chatReply
                }
            } catch {
                for file in [destination, AIVideoGeneration.soundDirectory(for: destination),
                             destination.deletingPathExtension().appendingPathExtension("py"),
                             destination.deletingPathExtension().appendingPathExtension("handoff.md")] {
                    try? FileManager.default.removeItem(at: file)
                }
                if chatPlan != nil {
                    outcome = Task.isCancelled ? .stopped : .failed
                    receipt = Task.isCancelled ? "已停止制作。" : error.localizedDescription
                }
                aiVideoStatus[id] = Task.isCancelled ? nil : error.localizedDescription
                recordAIVideoFailure(aiVideoStatus[id], for: id)
                if mode == .codexTask {
                    if Task.isCancelled {
                        codexVideoTaskState[id] = .cancelled
                    } else if case .blocked? = error as? AIVideoError {
                        codexVideoTaskState[id] = .blocked
                    } else {
                        codexVideoTaskState[id] = .failed
                    }
                }
            }
        }
    }

    func aiVideoMessage(for id: UUID) -> String? {
        if !generatingAIVideos.contains(id), let failure = aiVideoFailures[id] { return failure }
        return aiVideoStatus[id]
    }

    func recordAIVideoFailure(_ reason: String?, for id: UUID) {
        guard aiVideoFailures[id] != reason, !isClosing else { return }
        if reason != nil, !draft.aiVideoSegments.contains(where: { $0.id == id }) { return }
        aiVideoFailures[id] = reason
        do {
            try JSONEncoder().encode(aiVideoFailures).write(to: aiFailureFile, options: .atomic)
        } catch {
            message = Message(title: "制作状态未保存", detail: error.localizedDescription)
        }
    }

    private func setAIVideoStatus(_ status: String, for id: UUID) { aiVideoStatus[id] = status }

    func pickAIFrame(at ticks: Int64) {
        guard let pick = aiFramePick, draft.duration > 0 else { return }
        let grid = draft.frameGrid
        let time = min(grid.nearest(to: ticks), grid.lastFrame(of: draft.duration))
        if setAIFrame(time / grid.frameTicks, at: pick.boundary, for: pick.segmentID) {
            aiFramePick = nil
            scrubTimeline(to: time)
        }
    }

    func changeCanvas(_ canvas: Canvas?) {
        guard canvas != draft.customCanvas else { return }
        recordUndo(undoSnapshot)
        let previous = draft.renderCanvas
        draft.setCustomCanvas(canvas)
        timelineTime = draft.frameGrid.cursor(at: timelineTime, duration: draft.duration)
        persist()
        if previewMedia == nil && previous != draft.renderCanvas {
            rebuildPreview()
        }
    }

    func recordAudio(from deviceID: String) {
        pause()
        let position = timelineTime
        microphone.record(from: deviceID, directory: store.microphoneDirectory) { [self] file in
            let audio = try await MediaEngine.inspect(file, expecting: .audio)
            var updated = draft
            guard let clip = updated.addRecording(audio, at: position) else {
                throw MediaError.invalidMedia(file.lastPathComponent)
            }
            try commitTimelineEdit(updated)
            libraryTab = .media
            selectClip(clip)
            revealClip(clip, fitEntireClip: false)
        }
    }

    func chooseMedia() {
        guard !isImporting else { return }
        let asSoundEffects = libraryTab == .soundEffects
        let panel = NSOpenPanel()
        panel.title = asSoundEffects ? "导入音效" : "导入素材"
        panel.prompt = "导入"
        panel.allowedContentTypes = asSoundEffects ? [.audio] : [.movie, .video, .image, .audio]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.message = asSoundEffects ? "选择音频文件或文件夹。文件夹里的音效会保留原路径和分类。"
            : "选择素材或文件夹。文件夹按原目录一次性导入。"
        panel.presentInKeyWindow { [weak self] response in
            if response == .OK { self?.importURLs(panel.urls, asSoundEffects: asSoundEffects) }
        }
    }

    @discardableResult
    func importURLs(_ urls: [URL], at timelineDrop: TimelineDrop? = nil, audioDrop: TimelineDrop? = nil,
                    snapping: TimelineSnapping? = nil, asSoundEffects: Bool = false,
                    syncingFolders: [LibrarySourceFolder]? = nil) -> Bool {
        let files = urls.filter(\.isFileURL)
        guard !files.isEmpty, !isImporting, !isClosing else { return false }
        isImporting = true
        importTask = Task {
            defer {
                isImporting = false
                importTask = nil
            }
            let refreshingSoundEffects = syncingFolders != nil
            var scan: LibrarySourceFolder.Scan?
            if !refreshingSoundEffects { scan = await LibrarySourceFolder.scan(files, contents: asSoundEffects ? .soundEffects : .media) }
            guard !Task.isCancelled, !isClosing else { return }
            let folders = scan?.folders ?? []
            let existingByURL = Dictionary(draft.media.compactMap { asset in asset.url.map { ($0, asset) } },
                                           uniquingKeysWith: { first, _ in first })
            var seen = Set<URL>()
            var imported: [Media] = []
            var failed = scan?.unreadable.map(\.lastPathComponent) ?? []
            for url in scan?.files ?? files {
                if Task.isCancelled { return }
                let file = asSoundEffects ? url : url.standardizedFileURL.resolvingSymlinksInPath()
                guard seen.insert(file).inserted else { continue }
                do {
                    let asset: Media
                    if let existing = existingByURL[file], checkLibraryLink(existing) {
                        asset = existing
                    } else {
                        asset = try await MediaEngine.inspect(file, expecting: asSoundEffects ? .audio : nil)
                    }
                    if asSoundEffects && asset.kind != .audio { throw MediaError.invalidMedia(file.lastPathComponent) }
                    imported.append(asset)
                    if asSoundEffects { rejectedFolderAudio.remove(file) }
                } catch {
                    if asSoundEffects && (refreshingSoundEffects || folders.contains(where: { $0.category(for: file) != nil })) {
                        rejectedFolderAudio.insert(file)
                    }
                    failed.append(file.lastPathComponent)
                }
            }
            guard !Task.isCancelled, !isClosing, syncingFolders.map({ $0 == draft.soundEffectFolders }) ?? true else { return }
            let previous = undoSnapshot
            let firstImport = draft.media.allSatisfy {
                $0.kind == .text || $0.kind == .aiPlaceholder || draft.soundEffectIDs.contains($0.id)
            } && draft.placements.allSatisfy { media(for: $0.clip.mediaID)?.kind == .aiPlaceholder }
            let known = Set(draft.media.map(\.id))
            let added = imported.filter { !known.contains($0.id) }
            if !added.isEmpty { draft.media.append(contentsOf: added) }
            let importedIDs = Set(imported.map(\.id))
            let restored = !refreshingSoundEffects && draft.restoreToLibrary(importedIDs)
            let newEffects = asSoundEffects && !importedIDs.isSubset(of: draft.soundEffectIDs)
            if newEffects { draft.soundEffectIDs.formUnion(importedIDs) }
            let newFolders = asSoundEffects ? folders.filter { !draft.soundEffectFolders.contains($0) } : []
            if !newFolders.isEmpty { draft.soundEffectFolders.append(contentsOf: newFolders) }
            let classified = !asSoundEffects && draft.registerMediaFolders(scan?.directories ?? [], imported: imported)
            let libraryChanged = !added.isEmpty || restored || newEffects || !newFolders.isEmpty || classified
            queueThumbnails(added)

            if !asSoundEffects && timelineDrop == nil && !refreshingSoundEffects {
                if !folders.isEmpty {
                    mediaDirectory = nil
                    mediaRevealID = nil
                } else if let first = imported.first {
                    mediaDirectory = draft.mediaFolders.first { $0.mediaIDs.contains(first.id) }?.id
                    libraryTab = mediaDirectory == nil && draft.soundEffectIDs.contains(first.id) ? .soundEffects : .media
                    mediaRevealID = first.id
                }
            }

            if refreshingSoundEffects {
                if libraryChanged { persist() }
            } else if let first = imported.first {
                if let timelineDrop, let audioDrop {
                    let visual = draft.insert(imported.filter { $0.kind != .audio }, at: timelineDrop, snapping: snapping)
                    let sound = draft.insert(imported.filter { $0.kind == .audio }, at: audioDrop, snapping: snapping)
                    if let placement = visual ?? sound {
                        finishPlacement(placement, undoingTo: previous, keepPlayhead: true)
                    } else if libraryChanged {
                        recordUndo(previous)
                        persist()
                    }
                } else if firstImport && !asSoundEffects {
                    let id = draft.append(first)
                    if let placement = draft.placements.first(where: { $0.id == id }) {
                        finishPlacement(placement, undoingTo: previous)
                    }
                } else {
                    if libraryChanged {
                        recordUndo(previous)
                        persist()
                    }
                    selectMedia(first)
                }
            } else if libraryChanged {
                recordUndo(previous)
                persist()
            }
            if !refreshingSoundEffects && !failed.isEmpty {
                let list = failed.prefix(5).joined(separator: "\n")
                let more = failed.count > 5 ? "\n另有 \(failed.count - 5) 个文件" : ""
                let hint = asSoundEffects ? "请选择 MP3、WAV 等本机可播放的音频文件。" : "请选择 macOS 支持的本地视频、图片或音频。"
                message = Message(title: asSoundEffects ? "音效无法导入" : "素材无法导入", detail: "\(list)\(more)\n\n\(hint)")
            }
        }
        return true
    }

    func refreshSoundEffectFolders(retryFailed: Bool = false) async {
        let folders = draft.soundEffectFolders
        guard !folders.isEmpty, !isClosing, !isImporting else { return }
        let scan = await LibrarySourceFolder.scan(folders.map(\.url), contents: .soundEffects, includeIndividualFiles: false)
        guard !Task.isCancelled, !isClosing, !isImporting, folders == draft.soundEffectFolders else { return }
        if retryFailed { rejectedFolderAudio.removeAll() }
        let known = Set(draft.media.filter { draft.soundEffectIDs.contains($0.id) }.compactMap(\.url))
        let newFiles = scan.files.filter { !known.contains($0) && !rejectedFolderAudio.contains($0) }
        importURLs(newFiles, asSoundEffects: true, syncingFolders: folders)
    }

    func stopSyncingSoundEffectFolder(_ folder: LibrarySourceFolder) {
        guard !isImporting, draft.soundEffectFolders.contains(folder) else { return }
        recordUndo(undoSnapshot)
        draft.soundEffectFolders.removeAll { $0 == folder }
        persist()
    }

    func selectMedia(_ media: Media) {
        additionalClipIDs.removeAll()
        selection = .media(media.id)
        guard checkLibraryLink(media) else {
            if previewMedia != nil {
                previewMedia = nil
                rebuildPreview()
            }
            return
        }
        guard previewMedia?.id != media.id else { return }
        previewMedia = media
        sourceTime = 0
        rebuildPreview()
    }

    func showTimeline() {
        if case .media = selection { selection = nil }
        guard previewMedia != nil else { return }
        previewMedia = nil
        rebuildPreview()
    }

    func clearSelection() {
        additionalClipIDs.removeAll()
        selection = nil
        showTimeline()
    }

    func selectClip(_ placement: PlacedClip, extending: Bool = false) {
        if extending, case .clip = selection {
            toggleClipSelection([placement.id], startingWith: explicitlySelectedClipIDs)
            return
        }
        if !extending, media(for: placement.clip.mediaID)?.aiSegmentNumber != nil {
            focusAIClip(placement)
            aiDetailRequest = placement.id
        } else {
            additionalClipIDs.removeAll()
            selection = .clip(placement.id)
            showTimeline()
        }
    }

    @discardableResult
    func selectPrimaryGap(at time: Int64) -> Bool {
        guard let gap = draft.primaryGap(at: time) else { return false }
        additionalClipIDs.removeAll()
        selection = .primaryGap(gap)
        showTimeline()
        return true
    }

    func toggleClipSelection(_ hits: Set<UUID>, startingWith original: Set<UUID>) {
        guard !hits.isEmpty else { return }
        let next = original.subtracting(expandingLinkedSelection(hits))
            .union(hits.subtracting(expandingLinkedSelection(original)))
        replaceClipSelection(with: next)
    }

    func replaceClipSelection(with next: Set<UUID>, preferring preferred: UUID? = nil) {
        let primary: UUID?
        if let preferred, next.contains(preferred) {
            primary = preferred
        } else if case .clip(let id) = selection, next.contains(id) {
            primary = id
        } else {
            primary = draft.placements.first { next.contains($0.id) }?.id
        }
        guard let primary else {
            clearSelection()
            return
        }
        additionalClipIDs = next.subtracting([primary])
        selection = .clip(primary)
        showTimeline()
    }

    func videoFrame(in clip: PlacedClip) -> Int64 {
        let grid = draft.frameGrid
        let first = grid.atOrAfter(clip.position)
        let last = grid.lastFrame(of: clip.end)
        return max(0, min(max(first, timelineTime), last) - clip.position)
    }

    func videoKeyTime(in clip: PlacedClip, localTime: Int64) -> Int64? {
        let grid = draft.frameGrid
        let tick = grid.nearest(to: clip.position + localTime)
        let first = grid.atOrAfter(clip.position)
        let last = grid.lastFrame(of: clip.end)
        return first <= last && localTime >= 0 && localTime < clip.clip.duration ? min(last, max(first, tick)) : nil
    }

    func speedKeyTime(in clip: PlacedClip, sourceTime: Int64) -> Int64? {
        guard 0 <= sourceTime, sourceTime < clip.clip.sourceDuration else { return nil }
        return videoKeyTime(in: clip, localTime: min(clip.clip.duration - 1, clip.clip.timeMap.timelineOffset(at: sourceTime)))
    }

    func speedFrame(in clip: PlacedClip) -> Int64 {
        let local = videoFrame(in: clip)
        let global = clip.position + local
        if let key = clip.clip.speed?.rate.keys.first(where: { speedKeyTime(in: clip, sourceTime: $0.time) == global }) {
            return key.time
        }
        return min(clip.clip.sourceDuration - 1, clip.clip.timeMap.sourceOffset(at: Double(local)))
    }

    func editInspector(_ group: InspectorSelection, field: String, _ edit: (inout Clip, PlacedClip) -> Void) {
        guard group.ids == explicitlySelectedClipIDs else { return }
        let previous = undoSnapshot
        var updated = draft
        guard updated.editInspectorClips(group, edit) else { return }
        let event = NSApp.currentEvent
        recordUndo(previous, group: event?.type == .leftMouseDragged ? .batchDrag(group.ids, field, event?.eventNumber ?? 0) : nil)
        draft = updated
        if group.kind == .audio {
            scheduleAdjustmentSave()
            if timingTask == nil { timelinePreview?.scheduleAudioUpdate(from: draft) }
        } else {
            finishPictureEdit()
        }
    }

    func inspectorPitchClips(_ group: InspectorSelection) -> [PlacedClip] {
        let ids = expandingLinkedSelection(group.ids)
        return draft.audioTracks.flatMap { $0.placements.filter { ids.contains($0.id) } }
            + group.clips.filter { $0.clip.embeddedAudio == true && group.kind == .video }
    }

    func changeInspectorTiming(_ group: InspectorSelection, rate: Double? = nil, pitch: Bool? = nil) {
        guard group.ids == explicitlySelectedClipIDs else { return }
        let previous = undoSnapshot
        var updated = draft
        let ids = expandingLinkedSelection(group.ids)
        // Sample the original placements before changing any durations or moving following clips.
        let targets = draft.allTracks.flatMap { lane in
            lane.placements.filter { ids.contains($0.id) && $0.clip.textStyle == nil }.reversed()
        }
        var changed = false
        for item in targets {
            if let rate {
                let time = speedFrame(in: item)
                changed = updated.editSpeed(item.id) { $0.rate.edit(rate, at: time) } || changed
            }
            if let pitch, updated.track(for: item.id)?.isAudio == true || item.clip.embeddedAudio == true {
                changed = updated.setChangesPitch(pitch, for: item.id) || changed
            }
        }
        guard changed else { return }
        recordUndo(previous)
        draft = updated
        if rate != nil { closeAutomaticGaps() }
        timelineTime = draft.frameGrid.cursor(at: timelineTime, duration: draft.duration)
        pause()
        scheduleAdjustmentSave()
        rebuildPreview()
    }

    func setChangesPitch(_ enabled: Bool, for id: UUID) {
        let previous = undoSnapshot
        var updated = draft
        var changed = false
        for target in expandingLinkedSelection([id]) {
            if updated.setChangesPitch(enabled, for: target) { changed = true }
        }
        guard changed else { return }
        recordUndo(previous)
        draft = updated
        scheduleAdjustmentSave()
        rebuildPreview()
    }

    func editSpeed(_ id: UUID, followFrame: Bool = true, _ edit: (inout ClipSpeed, Int64) -> Void) {
        guard let clip = selectedClip, clip.id == id else { return }
        let previous = undoSnapshot
        let group: UndoGroup? = isDraggingControl ? .speedDrag(id) : nil
        let continuesDrag = group != nil && undoGroup == group
        let time = continuesDrag ? speedDragSourceTime ?? speedFrame(in: clip) : speedFrame(in: clip)
        var updated = continuesDrag ? undoHistory.last?.draft ?? draft : draft
        let paired = linkedSelectionEnabled ? updated.alignedCounterparts(for: [id]) : []
        var changed = updated.editSpeed(id) { edit(&$0, time) }
        for other in paired {
            changed = updated.editSpeed(other) { edit(&$0, time) } || changed
        }
        guard changed || continuesDrag else { return }
        recordUndo(previous, group: group)
        speedDragSourceTime = group == nil ? nil : time
        draft = updated
        if continuesDrag, autoCloseGapsEnabled, let initial = undoHistory.last { timelineTime = initial.timelineTime }
        closeAutomaticGaps()
        if followFrame && clip.position <= timelineTime && timelineTime < clip.end,
           let changedClip = selectedClip, let target = speedKeyTime(in: changedClip, sourceTime: time) {
            timelineTime = target
        } else {
            timelineTime = draft.frameGrid.cursor(at: timelineTime, duration: draft.duration)
        }
        pause()
        scheduleAdjustmentSave()
        timingTask?.cancel()
        timingTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(140))
            guard let self, !Task.isCancelled else { return }
            timingTask = nil
            rebuildPreview()
        }
    }

    func editAudio(_ id: UUID, _ edit: (inout ClipAudio, Int64) -> Void) {
        guard let clip = selectedClip, clip.id == id else { return }
        let time = videoFrame(in: clip)
        let previous = undoSnapshot
        guard draft.editAudio(id, { edit(&$0, time) }) else { return }
        recordUndo(previous, group: isDraggingControl ? .audioDrag(id) : nil)
        scheduleAdjustmentSave()
        if timingTask == nil { timelinePreview?.scheduleAudioUpdate(from: draft) }
    }

    private var isDraggingControl: Bool {
        let event = NSApp.currentEvent?.type
        return event == .leftMouseDown || event == .leftMouseDragged || event == .leftMouseUp
    }

    func editVideo(_ id: UUID, bringIntoView: Bool = true, _ edit: (inout VideoAdjustments, Int64) -> Void) {
        guard let clip = selectedClip, clip.id == id, !selectedClipIsAudio else { return }
        let localTime = videoFrame(in: clip)
        let previous = undoSnapshot
        guard draft.editVideo(id, { edit(&$0, localTime) }) else { return }
        let event = NSApp.currentEvent?.type
        let isDragging = event == .leftMouseDown || event == .leftMouseDragged || event == .leftMouseUp
        recordUndo(previous, group: isDragging ? .pictureDrag(id) : nil)
        if bringIntoView && (timelineTime < clip.position || timelineTime >= clip.end),
           let target = videoKeyTime(in: clip, localTime: localTime) {
            scrubTimeline(to: target)
        }
        finishPictureEdit()
    }

    private var activeVideoSelection: [PlacedClip] {
        let selected = selectedClipIDs
        return draft.tracks.flatMap(\.placements).filter {
            $0.clip.textStyle == nil && selected.contains($0.id) && $0.position <= timelineTime && timelineTime < $0.end
        }
    }

    var canDistributeVideo: Bool { activeVideoSelection.count >= 3 }

    func alignVideo(_ alignment: PictureAlignment) {
        guard let clip = selectedClip, !selectedClipIsAudio else { return }
        if let group = inspectorSelection, group.kind == .video {
            editInspector(group, field: "对齐") { target, item in
                let time = videoFrame(in: item)
                target.updatePicture { settings in
                    let point = alignment.position(for: settings.sample(at: time), source: videoSize(of: item), canvas: videoCanvasSize)
                    settings.position.edit(point, at: time)
                }
            }
            return
        }
        let active = activeVideoSelection
        if active.count < 2 {
            let source = videoSize(of: clip)
            let canvas = videoCanvasSize
            editVideo(clip.id) { settings, time in
                let position = alignment.position(for: settings.sample(at: time), source: source, canvas: canvas)
                settings.position.edit(position, at: time)
            }
            return
        }
        let canvas = videoCanvasSize
        let previous = undoSnapshot
        var changed = false
        for clip in active {
            let source = videoSize(of: clip)
            let time = timelineTime - clip.position
            changed = draft.editVideo(clip.id) { settings in
                let position = alignment.position(for: settings.sample(at: time), source: source, canvas: canvas)
                settings.position.edit(position, at: time)
            } || changed
        }
        if changed {
            recordUndo(previous)
            finishPictureEdit()
        }
    }

    func distributeVideo(horizontally: Bool) {
        let active = activeVideoSelection
        guard active.count >= 3 else { return }
        let canvas = videoCanvasSize
        let origin: KeyPath<CGRect, CGFloat> = horizontally ? \.minX : \.minY
        let end: KeyPath<CGRect, CGFloat> = horizontally ? \.maxX : \.maxY
        let length: KeyPath<CGRect, CGFloat> = horizontally ? \.width : \.height
        let coordinate = horizontally ? \PicturePosition.x : \PicturePosition.y
        let ordered = active.map { clip in
            let values = (clip.clip.videoAdjustments ?? VideoAdjustments()).sample(at: timelineTime - clip.position)
            return (clip, values.bounds(source: videoSize(of: clip), canvas: canvas))
        }.sorted { $0.1[keyPath: origin] < $1.1[keyPath: origin] }
        guard let first = ordered.first, let last = ordered.last else { return }
        let totalLength = ordered.reduce(0.0) { $0 + $1.1[keyPath: length] }
        let gap = (last.1[keyPath: end] - first.1[keyPath: origin] - totalLength) / Double(ordered.count - 1)
        var target = first.1[keyPath: end] + gap
        let previous = undoSnapshot
        var changed = false
        for (clip, bounds) in ordered.dropFirst().dropLast() {
            let offset = target - bounds[keyPath: origin]
            let time = timelineTime - clip.position
            changed = draft.editVideo(clip.id) { settings in
                var position = settings.position.value(at: time)
                position[keyPath: coordinate] += offset
                settings.position.edit(position, at: time)
            } || changed
            target += bounds[keyPath: length] + gap
        }
        if changed {
            recordUndo(previous)
            finishPictureEdit()
        }
    }

    private var videoCanvasSize: CGSize {
        let canvas = draft.renderCanvas
        return CGSize(width: canvas.width, height: canvas.height)
    }

    private func videoSize(of clip: PlacedClip) -> CGSize {
        guard let media = media(for: clip.clip.mediaID) else { return videoCanvasSize }
        return CGSize(width: media.canvas.width, height: media.canvas.height)
    }

    private func finishPictureEdit() {
        pause()
        scheduleAdjustmentSave()
        queuePictureRefresh()
    }

    private func queuePictureRefresh() {
        pictureDirty = true
        guard pictureTask == nil else { return }
        pictureTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(8))
            guard let self, !Task.isCancelled else { return }
            while pictureDirty, let preview = timelinePreview {
                pictureDirty = false
                let updated = await preview.refreshPicture(from: draft)
                guard !Task.isCancelled else { return }
                if updated, previewReady, !isPlaying { seek(to: timelineTime) }
            }
            pictureTask = nil
        }
    }

    func addText() {
        let previous = undoSnapshot
        let placement = draft.addText(at: timelineTime)
        finishPlacement(placement, undoingTo: previous, closingGaps: false)
    }

    var initialSpeechCut: SpeechCutSession? {
        let previous = draft.speechCut
        if let previous, draft.canResumeSpeechCut(previous) {
            if selectedClip == nil || previous.applied?.contains(where: { $0.placement.id == selectedClip?.id }) == true {
                return previous
            }
            switch previous.source {
            case .timeline: return previous
            case .clip(let source):
                if ([source.audio] + source.videos).contains(where: { $0.placement.id == selectedClip?.id }) { return previous }
            }
        }
        if let previous, case .timeline = previous.source, !draft.timelineSpeechAudio.tracks.isEmpty {
            return newSpeechCut(.timeline(draft.speechCutTimeline))
        }
        if let id = selectedClip?.id, let source = draft.speechCutSource(for: id) {
            return newSpeechCut(.clip(source))
        }
        if let previous, draft.canResumeSpeechCut(previous) { return previous }
        guard let audio = manuscriptAudio ?? draft.audioTracks.flatMap(\.placements).first,
              let source = draft.speechCutSource(for: audio.id) else { return nil }
        return newSpeechCut(.clip(source))
    }

    func newSpeechCut(_ input: SpeechCutInput) -> SpeechCutSession {
        if let saved = draft.speechCut, saved.source == input, draft.canResumeSpeechCut(saved) { return saved }
        var session = SpeechCutSession(input: input)
        session.manuscript = draft.captionManuscript ?? ""
        return session
    }

    func saveSpeechCut(_ session: SpeechCutSession) {
        guard !isClosing, draft.speechCut != session else { return }
        draft.speechCut = session
        persist()
    }

    func applySpeechCut(_ session: SpeechCutSession, captionsOnly: Bool = false) throws {
        saveSpeechCut(session)
        let previous = undoSnapshot
        let first = try captionsOnly ? draft.updateSpeechCutCaptions(session) : draft.applySpeechCut(session)
        finishPlacement(first, undoingTo: previous, closingGaps: !captionsOnly)
    }

    var manuscriptAudio: PlacedClip? {
        return draft.audioTracks.first?.placements.max { $0.clip.duration < $1.clip.duration }
    }

    func alignManuscript(_ text: String, to audio: PlacedClip) {
        guard !isRecognizingSpeech, !ManuscriptAlignment.clauses(in: text).isEmpty,
              let source = media(for: audio.clip.mediaID) else { return }
        draft.captionManuscript = text
        persist()
        generateSpeech(from: .clip(audio, source), manuscript: text)
    }

    func recognizeSpeech() {
        let timeline = draft.timelineSpeechAudio
        if selectedClipIsAudio, let audio = selectedClip,
           audio.clip.duration >= Int64(EditTime.scale) / 10,
           let source = media(for: audio.clip.mediaID), source.hasAudio,
           let url = source.url, FileManager.default.isReadableFile(atPath: url.path) {
            generateSpeech(from: .clip(audio, source), fallback: timeline)
        } else {
            generateSpeech(from: .timeline(timeline))
        }
    }

    private func generateSpeech(from input: SpeechService.Input, manuscript: String? = nil,
                                fallback: TimelineSpeechAudio? = nil) {
        guard !isRecognizingSpeech else { return }
        if case .timeline(let timeline) = input, timeline.tracks.isEmpty {
            message = Message(title: "无法生成口播字幕", detail: SpeechAlignmentError.noTimelineAudio.localizedDescription)
            return
        }
        isRecognizingSpeech = true
        speechStatus = "正在准备音频…"
        speechTask = Task {
            defer {
                speechTask = nil
                isRecognizingSpeech = false
            }
            do {
                let progress: @MainActor (String) -> Void = { self.speechStatus = $0 }
                var target = input
                let heard: SpeechAlignment
                do {
                    heard = try await SpeechService.recognize(target, progress: progress)
                } catch SpeechAlignmentError.noAudio {
                    guard let fallback else { throw SpeechAlignmentError.noAudio }
                    target = .timeline(fallback)
                    heard = try await SpeechService.recognize(target, progress: progress)
                }
                try Task.checkCancellation()
                let aligned: ManuscriptAlignment?
                if let manuscript {
                    speechStatus = "正在本机匹配全文与录音…"
                    aligned = try await ManuscriptAlignment.matchRecording(heard, manuscript: manuscript)
                } else {
                    aligned = nil
                }
                try Task.checkCancellation()
                let previous = undoSnapshot
                let speech = aligned?.speech ?? heard
                let captions: (first: PlacedClip, count: Int)
                switch target {
                case .clip(let audio, _): captions = try draft.addSpeechCaptions(speech, to: audio)
                case .timeline(let timeline): captions = try draft.addSpeechCaptions(speech, to: timeline)
                }
                finishPlacement(captions.first, undoingTo: previous, closingGaps: false)
                let coverage = aligned.map { " · 已定位稿中 \($0.matchedCount)/\($0.clauseCount) 句" } ?? ""
                speechStatus = "已生成 \(captions.count) 条字幕\(coverage) · 字级时间为估算"
            } catch {
                guard !isClosing else { return }
                if Task.isCancelled {
                    speechStatus = "已取消识别"
                } else {
                    speechStatus = nil
                    message = Message(title: "口播识别未完成", detail: error.localizedDescription)
                }
            }
        }
    }

    func cancelSpeechRecognition() {
        speechStatus = "正在取消…"
        speechTask?.cancel()
    }

    func editText<Value>(_ id: UUID, _ key: WritableKeyPath<TextStyle, Value>, to value: Value, isAdjusting: Bool = false) {
        let changesContent = key == \TextStyle.content
        let group: UndoGroup? = changesContent ? .textContent(id) : (isAdjusting ? .pictureDrag(id) : nil)
        editText(id, group: group,
                 syncingSpeechCaptions: syncingSpeechCaptions && !changesContent) { $0[keyPath: key] = value }
    }

    func setTextTransform(_ id: UUID, to value: TextTransform, isDragging: Bool = false) {
        let event = NSApp.currentEvent?.type
        let isScrubbing = event == .leftMouseDragged
        editText(id, group: isDragging || isScrubbing ? .pictureDrag(id) : nil,
                 syncingSpeechCaptions: syncingSpeechCaptions) {
            $0.transform = value
        }
    }

    func selectPreviewClip(_ clip: PlacedClip) {
        if isPlaying { scrubTimeline(to: timelineTime) }
        replaceClipSelection(with: [clip.id], preferring: clip.id)
    }

    func setPreviewPicturePosition(_ id: UUID, to position: PicturePosition, at time: Int64) {
        guard selectedClip?.id == id, !selectedClipIsAudio else { return }
        let previous = undoSnapshot
        guard draft.editVideo(id, { $0.position.edit(position, at: time) }) else { return }
        recordUndo(previous, group: .pictureDrag(id))
        finishPictureEdit()
    }

    func finishPictureAdjustment() {
        endUndoGroup()
    }

    private func editText(_ id: UUID, group: UndoGroup?, syncingSpeechCaptions: Bool,
                          _ edit: (inout TextStyle) -> Void) {
        guard let clip = selectedClip, clip.id == id else { return }
        let previous = undoSnapshot
        guard draft.editText(id, syncingSpeechCaptions: syncingSpeechCaptions, edit) else { return }
        recordUndo(previous, group: group)
        let pictureTime = displayedTimelineFrame
        if pictureTime < clip.position || pictureTime >= clip.end { scrubTimeline(to: clip.position) }
        pause()
        scheduleAdjustmentSave()
        queuePictureRefresh()
    }

    func appendToTimeline(_ media: [Media]) {
        let media = media.filter { checkLibraryLink($0) }
        guard !media.isEmpty else { return }
        let previous = undoSnapshot
        var selected: UUID?
        for item in media { selected = draft.append(item) }
        if let selected, let last = draft.placements.first(where: { $0.id == selected }) {
            finishPlacement(last, undoingTo: previous)
        }
    }

    @discardableResult
    func placeOnTimeline(_ media: [Media], at drop: TimelineDrop, snapping: TimelineSnapping? = nil) -> Bool {
        let media = media.filter { checkLibraryLink($0) }
        guard !media.isEmpty else { return false }
        let previous = undoSnapshot
        guard let placement = draft.insert(media, at: drop, snapping: snapping) else { return false }
        finishPlacement(placement, undoingTo: previous, keepPlayhead: true)
        return true
    }

    private func finishPlacement(_ placement: PlacedClip, undoingTo previous: UndoSnapshot, keepPlayhead: Bool = false,
                                 closingGaps: Bool = true) {
        recordUndo(previous)
        additionalClipIDs.removeAll()
        selection = .clip(placement.id)
        let shifted = closingGaps && closeAutomaticGaps()
        let start = shifted ? selectedClip?.position ?? placement.position : placement.position
        timelineTime = draft.frameGrid.cursor(at: keepPlayhead ? timelineTime : start, duration: draft.duration)
        previewMedia = nil
        scheduleDraftSave()
        refreshTimingPreview(replacing: previous)
    }

    func moveClip(_ id: UUID, to drop: TimelineDrop, snapping: TimelineSnapping?) {
        let previous = undoSnapshot
        if let clip = draft.move(id, to: drop, snapping: snapping) {
            let oldLane = previous.draft.track(for: id)?.id
            let changedLanes = draft.track(for: id)?.id != oldLane
            finishPlacement(clip, undoingTo: previous, keepPlayhead: true, closingGaps: changedLanes)
        }
    }

    func trimClip(_ id: UUID, edge: TimelineClipEdge, to position: Int64, snapping: TimelineSnapping?) {
        let previous = undoSnapshot
        if let clip = draft.trim(id, edge: edge, to: position, snapping: snapping) {
            let original = previous.draft.track(for: id)?.placements.first { $0.id == id }
            let shortened = original.map { clip.clip.duration < $0.clip.duration } ?? false
            finishPlacement(clip, undoingTo: previous, keepPlayhead: true, closingGaps: shortened)
        }
    }

    func editClipGroup(_ ids: Set<UUID>, anchor: UUID, offset: Int64, edge: TimelineClipEdge?,
                       destination: TimelineDrop.Destination, snapping: TimelineSnapping?) {
        let previous = undoSnapshot
        guard let source = draft.track(for: anchor) else { return }
        if edge == nil, destination != .track(source.id) {
            guard draft.moveGroup(ids, anchor: anchor, to: destination, offset: offset, snapping: snapping) else { return }
        } else {
            guard draft.editGroup(ids, anchor: anchor, offset: offset, edge: edge, snapping: snapping) else { return }
        }
        finishTimelineTrim(undoingTo: previous, closingGaps: edge != nil)
    }

    func editBoundary(_ gesture: TimelineBoundaryGesture, offset: Int64) {
        let previous = undoSnapshot
        guard draft.editBoundary(gesture, offset: offset) else { return }
        switch gesture {
        case let .extendHead(anchor, _, _, _), let .extendTail(anchor, _, _, _):
            if !selectedClipIDs.contains(anchor) {
                additionalClipIDs.removeAll()
                selection = .clip(anchor)
            }
        case .roll: break
        }
        previewMedia = nil
        finishTimelineTrim(undoingTo: previous, closingGaps: false)
    }

    private func finishTimelineTrim(undoingTo previous: UndoSnapshot, closingGaps: Bool = true) {
        if closingGaps { closeAutomaticGaps() }
        recordUndo(previous)
        timelineTime = draft.frameGrid.cursor(at: timelineTime, duration: draft.duration)
        scheduleDraftSave()
        refreshTimingPreview(replacing: previous)
    }

    func split() {
        guard previewMedia == nil else { return }
        let previous = undoSnapshot
        let tails = draft.split(at: timelineTime, only: splitTargets)
        guard !tails.isEmpty else { return }
        closeAutomaticGaps()
        recordUndo(previous)
        if case .clip(let id) = selection {
            selection = .clip(tails[id] ?? id)
            additionalClipIDs = Set(additionalClipIDs.map { tails[$0] ?? $0 })
        } else if let shortSide = draft.shorterSplitSelection(at: timelineTime, tails: tails) {
            replaceClipSelection(with: shortSide.ids, preferring: shortSide.anchor)
        }
        scheduleDraftSave()
        refreshTimingPreview(replacing: previous)
    }

    func copySelection() {
        guard let clips = draft.copyClips(selectedClipIDs),
              let data = try? JSONEncoder().encode(clips) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.setData(data, forType: Self.clipboardType) {
            clipboardRevision = pasteboard.changeCount
        }
    }

    func pasteClips() {
        guard let data = NSPasteboard.general.data(forType: Self.clipboardType),
              let clips = try? JSONDecoder().decode(TimelineClipboard.self, from: data) else { return }
        let previous = undoSnapshot
        let mediaIDs = Set(draft.media.map(\.id))
        let pasted = draft.paste(clips, at: timelineTime)
        guard let first = pasted.min(by: { $0.position < $1.position }) else { return }
        queueThumbnails(draft.media.filter { !mediaIDs.contains($0.id) })
        recordUndo(previous)
        selection = .clip(first.id)
        additionalClipIDs = Set(pasted.map(\.id)).subtracting([first.id])
        timelineTime = first.position
        previewMedia = nil
        scheduleDraftSave()
        refreshTimingPreview(replacing: previous)
    }

    func contextClipIDs(for id: UUID) -> Set<UUID> {
        let selected = selectedClipIDs
        return selected.contains(id) ? selected : expandingLinkedSelection([id])
    }

    func canCreateCompound(_ ids: Set<UUID>) -> Bool {
        !isCreatingCompound && draft.tracks.contains { track in
            track.placements.contains { ids.contains($0.id) }
        }
    }

    func createCompound(_ ids: Set<UUID>) {
        guard !isClosing, !isCreatingCompound, let plan = draft.compoundSelection(ids) else { return }
        let folder = store.compoundDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let file = folder.appendingPathComponent(draft.nextCompoundName + ".mov")
        isCreatingCompound = true
        compoundTask = Task {
            defer { isCreatingCompound = false; compoundTask = nil }
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let rendered = try await MediaEngine.renderCompound(plan.source, to: file)
                try Task.checkCancellation()
                var updated = draft
                guard let clip = updated.replaceWithCompound(plan, rendered: rendered) else {
                    throw NSError(domain: "OKut", code: 1, userInfo: [NSLocalizedDescriptionKey:
                        "所选片段或画布已变化，或生成的影片时长不匹配。请重新选择后再试。"])
                }
                try saveImmediately(updated)
                let previous = undoSnapshot
                draft = updated
                saveIssue = nil
                recordUndo(previous)
                additionalClipIDs.removeAll()
                selection = .clip(clip.id)
                previewMedia = nil
                if let asset = media(for: clip.clip.mediaID) { queueThumbnails([asset]) }
                rebuildPreview()
            } catch {
                try? FileManager.default.removeItem(at: folder)
                if !Task.isCancelled && !isClosing {
                    message = Message(title: "无法生成复合片段", detail: error.localizedDescription)
                }
            }
        }
    }

    func deleteSelection() {
        if let gap = selectedPrimaryGap {
            let previous = undoSnapshot
            let offset = draft.closePrimaryGap(gap, linked: linkedSelectionEnabled)
            guard offset > 0 else {
                message = Message(title: "这段空白暂时无法合拢",
                                  detail: "前面的片段占用了左移空间。关闭关联可只合拢主轨。")
                return
            }
            selection = nil
            if timelineTime >= gap.lowerBound {
                timelineTime = max(gap.lowerBound, timelineTime - offset)
            }
            finishTimelineTrim(undoingTo: previous)
            return
        }
        deleteClips(selectedClipIDs)
    }

    func deleteTimelineClip(_ id: UUID) {
        deleteClips(contextClipIDs(for: id))
    }

    func deleteTrack(_ id: UUID) {
        var updated = draft
        guard updated.removeTrack(id) else { return }
        let removedCaptions = draft.tracks.contains { $0.id == id && $0.kind == .text }
        do {
            try commitTimelineEdit(updated)
            if removedCaptions && !isRecognizingSpeech { speechStatus = nil }
        } catch {
            message = Message(title: "无法删除轨道", detail: error.localizedDescription)
        }
    }

    private func deleteClips(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let previous = undoSnapshot
        guard draft.remove(ids, rippleSingleTrack: !autoCloseGapsEnabled) else { return }
        additionalClipIDs.removeAll()
        selection = nil
        if !isRecognizingSpeech, speechStatus != nil,
           previous.draft.placements.contains(where: { ids.contains($0.id) && $0.clip.textStyle != nil }) {
            speechStatus = nil
        }
        finishTimelineTrim(undoingTo: previous)
    }

    func scrubTimeline(to ticks: Int64) {
        let wasPlaying = isPlaying
        pause()
        let target = draft.frameGrid.cursor(at: ticks, duration: draft.duration)
        if previewMedia != nil {
            timelineTime = target
            showTimeline()
        } else if wasPlaying || timelineTime != target {
            seek(to: target)
        }
    }

    func seekPreview(to ticks: Int64) {
        let target = previewGrid.cursor(at: ticks, duration: previewDuration)
        if target != previewTime { seek(to: target) }
    }

    func step(_ direction: Int64) {
        guard previewDuration > 0 else { return }
        pause()
        seek(to: previewTime + direction * previewCanvas.frameTicks)
    }

    func togglePlayback() {
        guard previewReady else { return }
        if isPlaying {
            let time = player.currentTime()
            pause()
            if !isSeeking, time.isNumeric {
                seek(to: min(previewGrid.atOrBefore(EditTime.ticks(time)), previewGrid.lastFrame(of: previewDuration)))
            }
            return
        }
        if pictureTask != nil {
            pictureTask?.cancel()
            pictureTask = nil
            pictureDirty = false
            if timelinePreview?.updatePicture(from: draft) == true { seek(to: previewTime) }
        }
        if previewTime == previewEnd { seek(to: 0) }
        isPlaying = true
        thumbnailTask?.cancel()
        for task in waveformTasks.values { task.cancel() }
        player.play()
    }

    func presentExport() {
        guard presentedExport == nil else { return }
        if let runningExport {
            presentedExport = runningExport
        } else if draft.clipCount > 0 {
            presentedExport = VideoExportForm(draft: draft, directory: store.defaultExportDirectory, preferredCodec: lastExportCodec)
        }
    }

    func cancelExport() {
        exportTask?.cancel()
    }

    func showExport() {
        guard let lastExport else { return }
        NSWorkspace.shared.activateFileViewerSelecting([lastExport])
    }

    func startExport(_ form: VideoExportForm, to url: URL, replacingExisting: Bool) {
        guard presentedExport === form, !isExporting, url == form.destination else { return }
        let destination = url.standardizedFileURL
        let resolved = destination.resolvingSymlinksInPath()
        let snapshot = form.draft
        guard !snapshot.media.contains(where: { $0.url == destination || $0.url == resolved }) else {
            form.issue = MediaError.sourceDestination.localizedDescription
            return
        }

        let codec = form.codec
        let format = form.format
        if format == .movie { lastExportCodec = codec }
        form.issue = nil
        runningExport = form
        isExporting = true
        exportPercent = nil
        lastExport = nil
        exportTask = Task {
            defer {
                isExporting = false
                runningExport = nil
                exportTask = nil
            }
            do {
                if format == .movie {
                    try await MovieExportWorker.export(snapshot, codec: codec, to: destination,
                                                       replacingExisting: replacingExisting) { [weak self] percent in
                        self?.exportPercent = percent
                    }
                    exportPercent = 100
                } else {
                    try await EditingProjectExport.write(snapshot, format: format, to: destination, replacingExisting: replacingExisting)
                }
                form.completedFile = destination
                lastExport = destination
            } catch {
                if !Task.isCancelled {
                    form.issue = error.localizedDescription
                    if presentedExport == nil, !isClosing {
                        message = Message(title: "导出失败", detail: error.localizedDescription)
                    }
                }
            }
        }
    }

    private func retimeTitlesIfPossible(replacing old: UndoSnapshot) -> Bool {
        guard previewMedia == nil, old.previewMedia == nil, previewReady, timingTask == nil,
              let timelinePreview, draft.changesOnlyTitleTiming(comparedTo: old.draft) else { return false }
        rebuildPreview(retimingTitlesIn: timelinePreview)
        return true
    }

    private func refreshTimingPreview(replacing old: UndoSnapshot) {
        if !retimeTitlesIfPossible(replacing: old) { rebuildPreview() }
    }

    private func refreshRestoredPreview(replacing old: UndoSnapshot) {
        if retimeTitlesIfPossible(replacing: old) { return }
        guard previewReady, timingTask == nil, old.previewMedia == previewMedia,
              previewMedia != nil || (timelinePreview != nil && draft.sharesPreviewComposition(with: old.draft)) else {
            rebuildPreview()
            return
        }
        let wasPlaying = isPlaying
        pause()
        if let timelinePreview {
            pictureTask?.cancel()
            pictureTask = nil
            queuePictureRefresh()
            timelinePreview.scheduleAudioUpdate(from: draft)
        }
        let oldTime = old.previewMedia == nil ? old.timelineTime : old.sourceTime
        if wasPlaying || oldTime != previewTime { seek(to: previewTime) }
    }

    private func rebuildPreview(retimingTitlesIn existing: TimelinePreview? = nil) {
        timingTask?.cancel()
        timingTask = nil
        previewTask?.cancel()
        pictureTask?.cancel()
        pictureTask = nil
        pictureDirty = false
        timelinePreview = nil
        pause()
        seekCounter += 1
        isSeeking = false
        itemObservation = nil
        // The old player stays paused on screen until the replacement has sought to the restored playhead.
        player = AVPlayer()
        player.actionAtItemEnd = .pause
        previewReady = false
        previewIssue = nil
        isPreparing = previewDuration > 0
        guard isPreparing else { displayPlayer = nil; return }
        let snapshot = draft
        let revision = mcpRevision
        let source = previewMedia
        previewTask = Task { [self] in
            do {
                let item: AVPlayerItem
                if let source {
                    item = try await MediaEngine.previewSource(source)
                } else {
                    let timeline: TimelinePreview
                    if let existing {
                        timeline = try await existing.retimingTitles(from: snapshot)
                    } else {
                        timeline = try await MediaEngine.preparePreview(snapshot, rasterCache: previewRasters)
                    }
                    try Task.checkCancellation()
                    var applied = revision
                    while applied != mcpRevision {
                        applied = mcpRevision
                        _ = await timeline.refreshPicture(from: draft)
                        try Task.checkCancellation()
                        timeline.updateAudio(from: draft)
                    }
                    timelinePreview = timeline
                    item = timeline.item
                }
                try Task.checkCancellation()
                itemObservation = item.observe(\.status, options: [.new]) { [weak self, weak item] _, _ in
                    Task { @MainActor in
                        guard let self, let item, self.player.currentItem === item else { return }
                        switch item.status {
                        case .readyToPlay:
                            guard !self.previewReady else { return }
                            self.previewReady = true
                            self.isPreparing = false
                            self.seek(to: self.previewTime)
                        case .failed:
                            self.isPreparing = false
                            self.displayPlayer = nil
                            self.previewIssue = item.error?.localizedDescription ?? "无法预览这个素材。"
                        default: break
                        }
                    }
                }
                player.replaceCurrentItem(with: item)
                if item.status == .readyToPlay {
                    previewReady = true
                    isPreparing = false
                    seek(to: previewTime)
                }
            } catch {
                guard !Task.isCancelled else { return }
                isPreparing = false
                displayPlayer = nil
                previewIssue = error.localizedDescription
            }
        }
    }

    private func seek(to value: Int64) {
        let target = previewGrid.cursor(at: value, duration: previewDuration)
        setTime(target)
        guard previewReady else { return }
        seekCounter += 1
        let currentSeek = seekCounter
        isSeeking = true
        // The marker can sit at the end boundary while the player displays the last frame.
        let playerTarget = min(target, previewGrid.lastFrame(of: previewDuration))
        player.seek(to: EditTime.cm(playerTarget), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, !self.isClosing, self.seekCounter == currentSeek else { return }
                self.isSeeking = false
                if finished, self.displayPlayer !== self.player { self.displayPlayer = self.player }
            }
        }
    }

    private func pause() {
        guard isPlaying else { return }
        player.pause()
        isPlaying = false
        startThumbnailWork()
    }

    private func setTime(_ ticks: Int64) {
        if previewMedia == nil { timelineTime = ticks } else { sourceTime = ticks }
    }

    func updatePlaybackTime() {
        guard previewReady, isPlaying, !isSeeking else { return }
        let time = player.currentTime()
        guard time.isNumeric else { return }
        let next = min(previewGrid.atOrBefore(EditTime.ticks(time)), previewGrid.lastFrame(of: previewDuration))
        if next != previewTime { setTime(next) }
    }

    private func scheduleAdjustmentSave() {
        scheduleDraftSave(after: .milliseconds(350))
    }

    private func cleanTimelineBeforeSaving() {
        if draft.hasEmptyAuxiliaryTracks { draft.clearEmptyTracks() }
    }

    private func scheduleDraftSave(after delay: Duration = .zero) {
        cleanTimelineBeforeSaving()
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled, let self else { return }
            let snapshot = draft, store = store
            do {
                let data = try await Task.detached(priority: .utility) { try store.encoded(snapshot) }.value
                guard !Task.isCancelled else { return }
                try store.write(data)
                videoChat.workspace.changed()
                saveIssue = nil
            } catch {
                guard !Task.isCancelled else { return }
                saveIssue = "自动保存失败"
            }
            saveTask = nil
        }
    }

    func finishPendingSave() async throws {
        while let pending = saveTask {
            await pending.value
            try Task.checkCancellation()
        }
        if saveIssue != nil {
            try saveImmediately(draft)
            saveIssue = nil
        }
    }

    private func saveImmediately(_ snapshot: Draft) throws {
        try store.save(snapshot)
        videoChat.workspace.changed()
        saveTask?.cancel()
        saveTask = nil
    }

    private func persist() {
        cleanTimelineBeforeSaving()
        saveTask?.cancel()
        saveTask = nil
        do {
            try saveImmediately(draft)
            saveIssue = nil
        } catch {
            saveIssue = "自动保存失败"
        }
    }

    func commitTimelineEdit(_ updated: Draft, reservingPlaceholders: Bool = false) throws {
        guard !isClosing else { throw MCPToolError("草稿已关闭。") }
        var updated = updated
        updated.clearEmptyTracks()
        guard updated.tracks != draft.tracks || updated.audioTracks != draft.audioTracks ||
                updated.media != draft.media || updated.aiVideoSegments != draft.aiVideoSegments else { return }
        let previous = undoSnapshot
        let known = Set(draft.media.map(\.id))
        try saveImmediately(updated)
        saveIssue = nil
        recordUndo(previous)
        draft = updated
        let clipIDs = Set(draft.placements.map(\.id))
        additionalClipIDs.formIntersection(clipIDs)
        if case .clip(let id) = selection, !clipIDs.contains(id) {
            let next = draft.placements.first { additionalClipIDs.contains($0.id) }?.id
            selection = next.map(Selection.clip)
            if let next { additionalClipIDs.remove(next) }
        }
        if case .primaryGap = selection, selectedPrimaryGap == nil { selection = nil }
        timelineTime = draft.frameGrid.cursor(at: timelineTime, duration: draft.duration)
        let segmentIDs = Set(draft.aiVideoSegments.map(\.id))
        if let pick = aiFramePick, !segmentIDs.contains(pick.segmentID) { aiFramePick = nil }
        for id in generatingAIVideos.subtracting(segmentIDs) { cancelAIVideo(id) }
        queueThumbnails(draft.media.filter { !known.contains($0.id) })
        // Pending AI placeholders have no picture or audio in MediaEngine.
        if !reservingPlaceholders || draft.duration != previous.draft.duration || draft.renderCanvas != previous.draft.renderCanvas {
            refreshRestoredPreview(replacing: previous)
        }
    }

    func finishEditing() -> Bool {
        guard !isClosing else { return true }
        if microphone.phase != .idle {
            microphone.stop()
            return false
        }
        if saveTask != nil || saveIssue != nil { persist() }
        guard saveIssue == nil else {
            message = Message(title: "草稿尚未保存", detail: "请检查草稿文件夹的写入权限和剩余空间，然后再关闭草稿。")
            return false
        }
        isClosing = true
        videoChat.stopAll(in: self)
        recordingTasks.stopCurrent()
        codexRecordingJobs.stopCurrent()
        player.pause()
        isPlaying = false
        itemObservation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        previewTask?.cancel()
        pictureTask?.cancel()
        timingTask?.cancel()
        thumbnailQueue.removeAll()
        thumbnailTask?.cancel()
        for task in waveformTasks.values { task.cancel() }
        importTask?.cancel()
        compoundTask?.cancel()
        speechTask?.cancel()
        for task in aiVideoTasks.values { task.cancel() }
        cancelExport()
        displayPlayer = nil
        player.replaceCurrentItem(with: nil)
        return true
    }

    private func queueThumbnails(_ media: [Media]) {
        thumbnailQueue.append(contentsOf: media.filter { $0.kind == .video || $0.kind == .image })
        startThumbnailWork()
    }

    private func startThumbnailWork() {
        guard !isClosing, !isPlaying, thumbnailTask == nil, !thumbnailQueue.isEmpty else { return }
        thumbnailTask = Task(priority: .utility) { [weak self] in
            while let self, !isPlaying, let media = thumbnailQueue.first {
                let images = await MediaEngine.thumbnails(for: media)
                if Task.isCancelled { break }
                thumbnailQueue.removeFirst()
                thumbnails[media.id] = images
            }
            self?.thumbnailTask = nil
            self?.startThumbnailWork()
        }
    }

}

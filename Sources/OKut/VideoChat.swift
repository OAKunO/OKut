import SwiftUI
import OKutCore

@MainActor @Observable
final class VideoChat {
    enum ShotState: String, Codable {
        case queued, rendering, completed, failed, stopped, interrupted

        var isActive: Bool { self == .queued || self == .rendering }
        var label: String {
            switch self {
            case .queued: "排队中"
            case .rendering: "制作中"
            case .completed: "已回填"
            case .failed: "失败"
            case .stopped: "已停止"
            case .interrupted: "已中断"
            }
        }
    }

    struct ShotReceipt: Identifiable, Codable {
        let id: UUID
        let title: String
        var state = ShotState.queued
        var detail: String?
    }

    struct Turn: Identifiable, Codable {
        var id = UUID()
        let role: String
        var text: String
        var target: UUID?
        var pending: Bool?
        var requestID: UUID?
        var linkedClips: [ChatClipLink]?
        var tokenUsage: ChatTokenUsage?
        var modelName: String?
        var shots: [ShotReceipt]?
        var startsNewContext: Bool?
        var footageSource: String?
        var sequence: ChatTaskSequence?
    }

    enum Presentation { case closed, open, closing }
    private(set) var presentation = Presentation.closed

    func setOpen(_ open: Bool, reduceMotion: Bool) {
        guard open ? presentation == .closed : presentation == .open else { return }
        if reduceMotion {
            presentation = open ? .open : .closed
            return
        }
        withAnimation(.easeInOut(duration: 0.24), completionCriteria: .removed) {
            presentation = open ? .open : .closing
        } completion: {
            if !open && self.presentation == .closing { self.presentation = .closed }
        }
    }
    @MainActor @Observable
    final class Job: Identifiable {
        enum Phase { case planning, waiting, rendering, cuttingSpeech, reviewingFootage, stopping }
        let id: UUID
        let requestID: UUID
        var isShot: Bool { id != requestID }
        let predecessors: Set<UUID>
        let route: ChatModelRoute
        let originalRequest: String
        var request: String { sequence?.current ?? originalRequest }
        fileprivate var sequence: ChatTaskSequence?
        fileprivate let sequenceOwner: Job?
        fileprivate var previousStepTarget: UUID?
        let playhead: Int64
        let selection: Set<UUID>
        fileprivate(set) var acknowledged = false
        var progress = ""
        var phase = Phase.planning
        var target: UUID?
        var title: String
        fileprivate var pinnedTarget: UUID?
        @ObservationIgnored fileprivate var baseline: Draft
        @ObservationIgnored fileprivate var plan: VideoChatPlan?
        @ObservationIgnored fileprivate var planner: Task<Void, Never>?
        @ObservationIgnored fileprivate var siblingEdits: [UUID: (track: UUID, clip: PlacedClip)] = [:]

        init(turn: Turn, editor: Editor, route: ChatModelRoute, predecessors: Set<UUID>,
             restoredLinks: [ChatClipLink]? = nil, linkedSelection: Set<UUID>? = nil) {
            self.route = route
            id = turn.id
            requestID = turn.id
            originalRequest = turn.text
            sequenceOwner = nil
            title = turn.text
            self.predecessors = predecessors
            playhead = restoredLinks?.map(\.startFrame).min().map { $0 * editor.draft.frameGrid.frameTicks } ?? editor.timelineTime
            selection = linkedSelection ?? restoredLinks.map { Set($0.map(\.id)) } ?? editor.selectedClipIDs
            baseline = editor.draft
        }

        init(shot id: UUID, plan: VideoChatPlan, parent: Job, draft: Draft) {
            self.id = id
            requestID = parent.id
            route = parent.route
            originalRequest = plan.prompt
            sequenceOwner = parent.sequence == nil ? nil : parent
            title = plan.title
            playhead = parent.playhead
            selection = parent.selection
            predecessors = parent.predecessors
            target = id
            baseline = draft
            self.plan = plan
            phase = .waiting
            acknowledged = true
        }

        // Exempt only the exact placement another live job committed. User edits still invalidate the render.
        func unchangedSiblingIDs(in draft: Draft) -> Set<UUID> {
            Set(siblingEdits.compactMap { id, edit in
                guard let track = draft.track(for: id), track.id == edit.track,
                      track.placements.contains(edit.clip) else { return nil }
                return id
            })
        }
    }

    var input = ""
    var modelID: ChatModelChoice.ID?
    var selectedModel: ChatModelChoice { ChatModelLibrary.shared.choice(modelID) }
    var isChoosingModel: Bool { input.hasPrefix("/") && !input.contains(where: { $0.isWhitespace }) }

    func chooseModel(_ profile: ChatModelChoice) {
        modelID = profile.id
        input = ""
    }

    private(set) var turns: [Turn] = []
    private(set) var jobs: [Job] = []
    private static let concurrentShots = 3
    private(set) var saveError: String?
    let meter = ChatUsageMeter()
    @ObservationIgnored private var confirmedByRequest: [UUID: ChatTokenUsage] = [:]
    let workspace: ProjectAIContext
    private let file: URL
    private var canSave = true

    init(draftURL: URL) {
        workspace = ProjectAIContext(draftURL)
        file = draftURL.deletingPathExtension().appendingPathExtension("chat.json")
        do {
            if FileManager.default.fileExists(atPath: file.path) {
                turns = try JSONDecoder().decode([Turn].self, from: Data(contentsOf: file))
                meter.unmeteredHistory = !turns.isEmpty
                for turn in turns {
                    if let usage = turn.tokenUsage {
                        confirmedByRequest[turn.id] = usage
                        meter.record(usage)
                    }
                }
            }
            let interrupted = turns.filter { $0.role == "user" && $0.requestID != nil && $0.pending == true }
            for turn in interrupted {
                if let index = storyboardTurn(for: turn.id), var shots = turns[index].shots {
                    for i in shots.indices where shots[i].state.isActive { shots[i].state = .interrupted }
                    turns[index].shots = shots
                }
                let interruption = "上次请求已中断，可以在这里接着提要求。"
                recordResult(for: turn.id, message: turn.sequence?.report(stopped: interruption) ?? interruption, target: turn.target)
            }
            if let last = turns.last, last.requestID == nil, last.pending == true || last.role == "user" {
                turns.append(Turn(role: "assistant", text: "上次请求没有完成回执，可以在这里接着提要求。", target: last.target))
                save()
            } else if !interrupted.isEmpty { save() }
        } catch {
            canSave = false
            saveError = "已有对话记录无法读取，本次对话仅保存在当前窗口。"
        }
    }

    // Older drafts kept storyboard outcomes only in chat receipts.
    var previousShotFailures: [UUID: String] {
        var failed: [UUID: String] = [:]
        for turn in turns {
            for shot in turn.shots ?? [] {
                failed[shot.id] = shot.state == .failed ? (shot.detail ?? "制作失败") : nil
            }
        }
        return failed
    }

    private func save(refreshContext: Bool = true) {
        guard canSave else { return }
        do {
            let snapshot = turns.map { original in
                var saved = original
                saved.tokenUsage = confirmedByRequest[original.id]
                return saved
            }
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
            if saveError != nil { saveError = nil }
            if refreshContext { workspace.changed() }
        } catch { saveError = "对话记录保存失败。" }
    }

    private func recordResult(for id: UUID, message: String, target: UUID?) {
        guard let index = turns.firstIndex(where: { $0.id == id }) else { return }
        turns[index].pending = false
        turns.append(Turn(role: "assistant", text: message, target: target, requestID: id))
    }

    func recordUsage(_ event: ChatUsageEvent, for job: Job) {
        switch event {
        case .estimate(let count):
            guard jobs.contains(where: { $0.id == job.id }) else { return }
            meter.estimate(count, for: job.id)
        case .confirmed(let usage):
            meter.estimate(0, for: job.id)
            confirmedByRequest[job.requestID, default: ChatTokenUsage()].add(usage)
            meter.record(usage)
            save(refreshContext: false)
        }
    }

    private func storyboardTurn(for request: UUID) -> Int? {
        turns.lastIndex { $0.requestID == request && $0.shots != nil }
    }

    private func updateShot(_ job: Job, state: ShotState, detail: String? = nil) {
        guard let turn = storyboardTurn(for: job.requestID),
              let index = turns[turn].shots?.firstIndex(where: { $0.id == job.id }) else { return }
        turns[turn].shots?[index].state = state
        turns[turn].shots?[index].detail = detail
    }

    private func complete(_ job: Job, _ message: String, in editor: Editor, shotState: ShotState = .failed) {
        guard let index = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        meter.estimate(0, for: job.id)
        jobs.remove(at: index)
        job.planner = nil
        if job.isShot {
            if shotState == .failed { editor.recordAIVideoFailure(message, for: job.id) }
            updateShot(job, state: shotState, detail: message)
            if !jobs.contains(where: { $0.requestID == job.requestID }),
               let index = storyboardTurn(for: job.requestID), let shots = turns[index].shots {
                let counts = [ShotState.completed, .failed, .stopped].compactMap { state -> String? in
                    let n = shots.filter { $0.state == state }.count
                    return n == 0 ? nil : "\(n) 段\(state.label)"
                }
                let result = counts.joined(separator: "，") + "。"
                if let parent = job.sequenceOwner {
                    finishStep(parent, message: result, success: shots.allSatisfy { $0.state == .completed }, in: editor)
                } else {
                    recordResult(for: job.requestID, message: result, target: nil)
                }
            }
        } else if job.sequence != nil {
            finishStep(job, message: message, success: shotState == .completed, in: editor)
        } else {
            recordResult(for: job.id, message: message, target: job.target)
        }
        save()
    }

    private func finishStep(_ job: Job, message: String, success: Bool, in editor: Editor) {
        guard var sequence = job.sequence, let index = turns.firstIndex(where: { $0.id == job.id }) else { return }
        if success { sequence.finish(message) }
        turns[index].sequence = sequence
        job.sequence = sequence
        if success, sequence.current != nil, !editor.mcpClosed {
            job.previousStepTarget = job.target ?? job.previousStepTarget
            job.target = nil
            job.plan = nil
            job.pinnedTarget = nil
            job.acknowledged = false
            job.baseline = editor.draft
            job.siblingEdits.removeAll()
            jobs.append(job)
            startPlanning(job, in: editor)
        } else {
            recordResult(for: job.id, message: sequence.report(stopped: success ? nil : message), target: job.target ?? job.previousStepTarget)
        }
    }

    func stop(_ job: Job, in editor: Editor) {
        if job.phase == .rendering, let id = job.target {
            job.phase = .stopping
            editor.cancelAIVideo(id)
        } else if job.phase != .stopping {
            job.planner?.cancel()
            complete(job, "已停止。", in: editor, shotState: .stopped)
            schedule(in: editor)
        }
    }

    func stopStoryboard(_ request: UUID, in editor: Editor) {
        // Remove the entire queue before cancelling live workers so an open slot cannot start another shot.
        let group = jobs.filter { $0.isShot && $0.requestID == request }
        for job in group where job.phase == .waiting { complete(job, "已停止。", in: editor, shotState: .stopped) }
        for job in group where job.phase == .rendering { stop(job, in: editor) }
        schedule(in: editor)
    }

    func stopAll(in editor: Editor) {
        for job in jobs {
            job.planner?.cancel()
            if job.phase == .rendering, let id = job.target { editor.cancelAIVideo(id) }
            complete(job, "草稿已关闭，任务已停止。", in: editor, shotState: .stopped)
        }
    }

    func send(in editor: Editor, asManuscript: Bool = false) {
        let message = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty, !isChoosingModel, !editor.mcpClosed else { return }
        do { _ = try submit(message, using: selectedModel, in: editor, asManuscript: asManuscript) }
        catch { editor.message = Editor.Message(title: "无法使用此模型", detail: error.localizedDescription); return }
        input = ""
    }

    func submit(_ message: String, using model: ChatModelChoice, in editor: Editor,
                asManuscript: Bool = false, freshContext: Bool = false, links suppliedLinks: [ChatClipLink]? = nil) throws -> UUID {
        guard !editor.mcpClosed, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MCPToolError("请打开草稿并填写视频要求。")
        }
        var route = try ChatModelLibrary.shared.route(model)
        let links = suppliedLinks ?? editor.chatClipLinks
        var turn = Turn(role: "user", text: message, pending: true, linkedClips: links.isEmpty ? nil : links)
        turn.requestID = turn.id
        turn.startsNewContext = freshContext ? true : nil
        route.contextStartTurn = freshContext ? turn.id : turns.last(where: { $0.startsNewContext == true })?.id
        turn.modelName = model.name + " · " + model.model
        let job = Job(turn: turn, editor: editor, route: route, predecessors: Set(jobs.map(\.requestID)),
                      linkedSelection: suppliedLinks.map { Set($0.map(\.id)) })
        turns.append(turn)
        save()
        jobs.append(job)
        if asManuscript {
            job.planner = Task {
                do { try await cutSpeech(job, manuscript: message, in: editor) }
                catch {
                    guard !Task.isCancelled, !editor.mcpClosed else { return }
                    complete(job, error.localizedDescription, in: editor)
                }
                schedule(in: editor)
            }
        } else {
            startPlanning(job, in: editor)
        }
        return turn.id
    }

    /// Resume the original turn only if shutdown interrupted planning before any work was acknowledged.
    func resumeQueuedRequest(_ id: UUID, in editor: Editor) throws {
        if jobs.contains(where: { $0.requestID == id }) { return }
        guard let index = turns.firstIndex(where: { $0.id == id && $0.role == "user" && $0.requestID == id }),
              turns[index].pending != true, turns[index].target == nil else {
            throw MCPToolError("找不到可接续的排队请求。")
        }
        let turn = turns[index]
        let receipts = turns.filter { $0.role == "assistant" && $0.requestID == id }
        guard receipts.count == 1, let receipt = receipts.first, receipt.target == nil, receipt.shots == nil,
              ["草稿已关闭，任务已停止。", "上次请求已中断，可以在这里接着提要求。"].contains(receipt.text) else {
            throw MCPToolError("请求已经有执行回执，无法按排队请求接续。")
        }
        let matches = ChatModelLibrary.shared.choices.filter { $0.name + " · " + $0.model == turn.modelName }
        guard matches.count == 1, let model = matches.first else { throw MCPToolError("原请求的模型配置无法唯一确定。") }
        let links = turn.linkedClips ?? []
        let current = editor.draft.chatClipLinks(for: Set(links.map(\.id)))
        guard current.count == links.count, current.allSatisfy(links.contains) else {
            throw MCPToolError("原请求链接的片段已更改，请重新确认选区。")
        }
        var route = try ChatModelLibrary.shared.route(model)
        route.contextStartTurn = turns[...index].last { $0.startsNewContext == true }?.id
        let earlier = Set(turns[..<index].map(\.id))
        let job = Job(turn: turn, editor: editor, route: route, predecessors: Set(jobs.map(\.requestID)).intersection(earlier),
                      restoredLinks: links)
        turns[index].pending = true
        turns.removeAll { $0.id == receipt.id }
        jobs.append(job)
        save()
        startPlanning(job, in: editor)
    }

    private func cutSpeech(_ job: Job, manuscript: String, in editor: Editor) async throws {
        try Task.checkCancellation()
        guard !jobs.contains(where: { $0.phase == .cuttingSpeech }) else {
            throw AIVideoError.worker("已有口播正在剪辑，等它完成后可以再发一份稿子。")
        }
        job.title = "按稿剪口播"
        job.phase = .cuttingSpeech
        job.progress = "正在准备口播…"
        let receipt = try await editor.cutChatManuscript(manuscript, baseline: job.baseline, selection: job.selection, route: job.route,
                                                        usage: { [weak self] event in await self?.recordUsage(event, for: job) }) {
            job.progress = $0
        }
        complete(job, receipt, in: editor, shotState: .completed)
    }

    private func startPlanning(_ job: Job, in editor: Editor) {
        guard let index = turns.firstIndex(where: { $0.id == job.id }) else { return }
        let start = job.route.contextStartTurn.flatMap { id in turns.firstIndex { $0.id == id } } ?? 0
        let window = turns[start...index]
        let requests = Set(window.filter { $0.role == "user" }.map(\.id))
        let visible = window.filter { job.route.contextStartTurn == nil || $0.requestID.map(requests.contains) == true }
        let previousSource = visible.dropLast().last { $0.role == "user" && $0.footageSource != nil }
        var recent = Array(visible.suffix(18))
        if !recent.contains(where: { $0.shots?.isEmpty == false }),
           let board = visible.last(where: { $0.shots?.isEmpty == false }) {
            recent.insert(board, at: 0)
        }
        if job.sequence != nil {
            recent[recent.count - 1].text = job.request
            recent[recent.count - 1].linkedClips = job.baseline.chatClipLinks(for: job.selection)
        }
        let history = recent
        let lastTarget = job.pinnedTarget ?? job.previousStepTarget ?? visible.dropLast().last(where: { $0.target != nil || $0.shots != nil })?.target
        let baseline = job.baseline, playhead = job.playhead, selection = job.selection
        let revision = editor.mcpRevision
        let pinned = job.pinnedTarget
        let sequence = job.sequence
        let priorSource = (sequence == nil ? nil : turns[index].footageSource) ?? previousSource?.footageSource
        if let sequence {
            job.title = job.request
            job.progress = "正在处理第 \(sequence.receipts.count + 1)/\(sequence.requests.count) 项"
        }
        let pending = jobs.filter { job.predecessors.contains($0.requestID) && (job.route.contextStartTurn == nil || requests.contains($0.requestID)) }.map {
            ["requestID": $0.id.uuidString, "request": $0.request, "segmentID": $0.target?.uuidString ?? ""]
        }
        job.phase = .planning
        job.planner = Task {
            do {
                let data = try await Task.detached(priority: .userInitiated) {
                    try Self.context(baseline, playhead: playhead, selection: selection, history: history,
                                     lastTarget: lastTarget, pending: pending, pinned: pinned, hasFootageSource: priorSource != nil,
                                     sequence: sequence)
                }.value
                try Task.checkCancellation()
                try await editor.finishPendingSave()
                let wantsBlur = ["模糊", "虚化", "打码", "blur"].contains { job.request.localizedCaseInsensitiveContains($0) }
                let plan = try await VideoChatPlan.request(data, route: job.route, document: workspace.document,
                                                           blurSource: wantsBlur ? baseline : nil, selection: selection) { [weak self] counts in
                    await self?.recordUsage(counts, for: job)
                }
                try Task.checkCancellation()
                guard !editor.mcpClosed else { return }
                if let pinned, plan.action != .reply, plan.action != .revise || plan.segmentID != pinned {
                    throw AIVideoError.worker("修改目标发生变化，请重新指定片段。")
                }
                if plan.action == .sequence {
                    guard job.sequence == nil, let requests = plan.requests, requests.count >= 2 else {
                        throw AIVideoError.worker("任务拆分无效，请重新发送。")
                    }
                    let sequence = ChatTaskSequence(requests)
                    job.sequence = sequence
                    guard let turnIndex = turns.firstIndex(where: { $0.id == job.id }) else { return }
                    turns[turnIndex].sequence = sequence
                    save()
                    startPlanning(job, in: editor)
                    return
                } else if plan.action == .circlePortrait {
                    guard let corner = plan.portraitCorner else { throw AIVideoError.worker("缺少头像的位置。") }
                    job.progress = "正在定位同期口播的人脸…"
                    let pieces = try CirclePortrait.pieces(in: baseline, selection: selection)
                    let layouts = try await CirclePortrait.layouts(for: pieces, draft: baseline, corner: corner)
                    try Task.checkCancellation()
                    guard !editor.mcpClosed, baseline.renderCanvas == editor.draft.renderCanvas,
                          try CirclePortrait.pieces(in: editor.draft, selection: selection) == pieces else { throw AIVideoError.stale }
                    var updated = editor.draft
                    let changed = try updated.applyCirclePortraits(pieces, layouts: layouts)
                    if changed { try editor.commitTimelineEdit(updated) }
                    let count = Set(pieces.map(\.background.id)).count
                    complete(job, "\(count) 段画面已有可编辑的同期圆形头像，位于\(corner.label)。", in: editor, shotState: .completed)
                } else if plan.action == .blurRegions {
                    let regions = plan.regions ?? []
                    let updated = try ChatBlurRegion.apply(regions, in: editor.draft, baseline: job.baseline, selection: job.selection)
                    try editor.commitTimelineEdit(updated)
                    complete(job, "已添加 \(regions.count) 处可编辑的局部模糊。", in: editor, shotState: .completed)
                } else if plan.action == .setKeyframeCurves {
                    guard let edit = plan.curveEdit else { throw AIVideoError.worker("缺少关键帧曲线设置。") }
                    let result = try edit.apply(in: editor.draft, baseline: job.baseline, selection: job.selection)
                    if result.changed > 0 { try editor.commitTimelineEdit(result.draft) }
                    complete(job, result.message, in: editor, shotState: .completed)
                } else if plan.action == .speechCut {
                    try await cutSpeech(job, manuscript: plan.manuscript(in: job.request), in: editor)
                } else if plan.action == .inspectFootage || plan.action == .assembleFootage {
                    job.phase = .reviewingFootage
                    job.title = plan.action == .inspectFootage ? "查看视频素材" : "按要求选片"
                    job.progress = "正在读取素材…"
                    let origin: String, authorization: String
                    if plan.prompt == "@previous" {
                        guard let prior = priorSource else { throw AIVideoError.worker("本轮没有已链接的素材来源。") }
                        origin = prior
                        authorization = "「" + prior + "」"
                    } else {
                        origin = plan.prompt
                        authorization = job.originalRequest
                    }
                    let result = try await SourceFootage.run(plan: plan, message: job.request, source: origin, authorization: authorization, timeline: data,
                                                            draft: baseline, document: workspace.document, route: job.route,
                                                            progress: { status in await MainActor.run { job.progress = status } },
                                                            usage: { counts in await self.recordUsage(counts, for: job) })
                    var saved = false
                    defer {
                        if !saved, let folder = result.downloadedDirectory { try? FileManager.default.removeItem(at: folder) }
                    }
                    try Task.checkCancellation()
                    guard !editor.mcpClosed else { throw CancellationError() }
                    if let draft = result.draft {
                        guard editor.mcpRevision == revision else { throw AIVideoError.stale }
                        try editor.commitTimelineEdit(draft)
                        saved = true
                    }
                    if let index = turns.firstIndex(where: { $0.id == job.id }) {
                        turns[index].footageSource = origin
                    }
                    complete(job, result.message, in: editor, shotState: .completed)
                } else if plan.action == .reply {
                    complete(job, plan.message, in: editor)
                } else if plan.action == .storyboard {
                    try dispatchStoryboard(plan, for: job, in: editor)
                } else {
                    if !job.acknowledged {
                        turns.append(Turn(role: "assistant", text: plan.message, requestID: job.id))
                        job.acknowledged = true
                        save()
                    }
                    job.planner = nil
                    job.plan = plan
                    job.phase = .waiting
                    if !plan.title.isEmpty { job.title = plan.title }
                }
            } catch {
                guard !Task.isCancelled, !editor.mcpClosed else { return }
                complete(job, error.localizedDescription, in: editor)
            }
            schedule(in: editor)
        }
    }

    private func dispatchStoryboard(_ plan: VideoChatPlan, for parent: Job, in editor: Editor) throws {
        guard let index = jobs.firstIndex(where: { $0.id == parent.id }) else { return }
        let board = try plan.storyboard(in: editor.draft)
        let siblings = parent.unchangedSiblingIDs(in: editor.draft)
        for zoom in plan.sourceZooms ?? [] {
            let before = parent.baseline.track(for: zoom.clipID), now = editor.draft.track(for: zoom.clipID)
            guard before?.id == now?.id,
                  before?.placements.first(where: { $0.id == zoom.clipID }) == now?.placements.first(where: { $0.id == zoom.clipID })
            else { throw AIVideoError.stale }
        }
        for shot in board.shots {
            let range = try board.draft.aiVideoBrief(for: shot.id, mode: shot.plan.mode).range
            guard editor.draft.aiVideoInputsMatch(parent.baseline, in: range, excluding: siblings) else {
                throw AIVideoError.stale
            }
        }
        try editor.commitTimelineEdit(board.draft, reservingPlaceholders: plan.sourceZooms?.isEmpty != false)
        let zooms = plan.sourceZooms ?? []
        let sourceReceipt = zooms.isEmpty ? "" : "已给 \(Set(zooms.map(\.clipID)).count) 段原片添加运镜关键帧。"
        if board.shots.isEmpty {
            complete(parent, sourceReceipt, in: editor, shotState: .completed)
            return
        }
        for shot in board.shots { notePlacement(shot.id, by: parent, in: board.draft) }
        let children = board.shots.map { Job(shot: $0.id, plan: $0.plan, parent: parent, draft: board.draft) }
        jobs.replaceSubrange(index...index, with: children)
        parent.planner = nil
        let receipt = [plan.message, sourceReceipt].filter { !$0.isEmpty }.joined(separator: "\n")
        turns.append(Turn(role: "assistant", text: receipt, requestID: parent.id,
                          shots: children.map { ShotReceipt(id: $0.id, title: $0.title) }))
        save()
    }

    // Planners run concurrently. Edits to the same clip are delivered in submission order.
    private func schedule(in editor: Editor) {
        guard !editor.mcpClosed else { return }
        for job in jobs where job.phase == .waiting {
            guard let plan = job.plan else { continue }
            do {
                if job.isShot, jobs.filter({ $0.isShot && ($0.phase == .rendering || $0.phase == .stopping) }).count >= Self.concurrentShots {
                    continue
                }
                if plan.action == .revise, let requested = plan.segmentID {
                    let earlier = jobs.filter { job.predecessors.contains($0.requestID) }
                    if earlier.contains(where: { $0.target == nil && ($0.phase == .planning || $0.phase == .waiting) }) { continue }
                    let priorTurns = turns.filter { $0.role == "user" && job.predecessors.contains($0.id) }
                    let target = priorTurns.first(where: { $0.id == requested })?.target ?? requested
                    job.target = target
                    if earlier.contains(where: { $0.target == target }) { continue }
                    let previousShot = turns.contains { turn in
                        turn.requestID.map(job.predecessors.contains) == true && turn.shots?.contains(where: { $0.id == target }) == true
                    }
                    if job.pinnedTarget == nil && (previousShot || priorTurns.contains(where: { $0.target == target })) {
                        job.pinnedTarget = target
                        job.baseline = editor.draft
                        job.siblingEdits.removeAll()
                        startPlanning(job, in: editor)
                        continue
                    }
                }
                let id = try editor.startChatGeneration(plan, job: job, basedOn: job.baseline)
                job.target = id
                job.phase = .rendering
                if job.isShot {
                    updateShot(job, state: .rendering)
                    save(refreshContext: false)
                } else if let index = turns.firstIndex(where: { $0.id == job.id }) {
                    turns[index].target = id
                    save()
                }
            } catch { complete(job, error.localizedDescription, in: editor) }
        }
    }

    func notePlacement(_ id: UUID, by job: Job, in draft: Draft) {
        guard let track = draft.track(for: id), let clip = track.placements.first(where: { $0.id == id }) else { return }
        for sibling in jobs where sibling.id != job.id { sibling.siblingEdits[id] = (track.id, clip) }
    }

    func finished(_ job: Job, message: String, state: ShotState, in editor: Editor) {
        guard jobs.contains(where: { $0.id == job.id }) else { return }
        complete(job, message, in: editor, shotState: state)
        schedule(in: editor)
    }

    nonisolated private static func context(_ draft: Draft, playhead: Int64, selection: Set<UUID>,
                                            history: [Turn], lastTarget: UUID?,
                                            pending: [[String: String]], pinned: UUID?, hasFootageSource: Bool,
                                            sequence: ChatTaskSequence?) throws -> Data {
        let grid = draft.frameGrid, step = grid.frameTicks
        let assets = Dictionary(draft.media.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let clips: [[String: Any]] = draft.allTracks.flatMap { lane in
            lane.placements.map { item in
                let asset = assets[item.clip.mediaID]
                let sourceVideo = lane.kind == .video && asset?.kind == .video && asset?.aiSegmentNumber == nil
                var record: [String: Any] = ["id": item.id.uuidString, "selected": selection.contains(item.id),
                        "originalPrimaryVideo": lane.isPrimary && sourceVideo,
                        "hasSourceAudio": asset?.hasAudio == true,
                        "kind": String(describing: lane.kind), "start": grid.atOrBefore(item.position) / step,
                        "end": grid.lastFrame(of: item.end) / step,
                        "label": item.clip.textStyle?.content ?? asset?.fileName ?? ""]
                if sourceVideo {
                    record["sourceVideo"] = true
                    record["start"] = grid.atOrAfter(item.position) / step
                    let settings = item.clip.videoAdjustments ?? VideoAdjustments()
                    if selection.contains(item.id) || item.clip.videoAdjustments != nil {
                        let position = settings.position.value(at: 0)
                        record["initialTransform"] = ["percent": settings.width.value(at: 0), "x": position.x, "y": position.y]
                    }
                    if !settings.width.keys.isEmpty {
                        record["scaleKeyframes"] = settings.width.keys.map { key -> [String: Any] in
                            ["frame": (item.position + key.time) / step, "percent": key.value]
                        }
                    }
                    if !settings.position.keys.isEmpty {
                        record["positionKeyframes"] = settings.position.keys.map { key -> [String: Any] in
                            ["frame": (item.position + key.time) / step, "x": key.value.x, "y": key.value.y]
                        }
                    }
                }
                return record
            }
        }
        let segments: [[String: Any]] = draft.aiVideoSegments.map {
            ["id": $0.id.uuidString, "title": $0.name, "prompt": $0.prompt ?? "",
             "mode": draft.aiMedia(for: $0.id)?.aiVideoMode?.rawValue ?? "",
             "start": $0.startFrame as Any, "end": $0.endFrame as Any]
        }
        let conversation: [[String: Any]] = history.map {
            ["id": $0.id.uuidString, "role": $0.role, "text": $0.text, "target": $0.target?.uuidString ?? "", "requestID": $0.requestID?.uuidString ?? "",
             "linkedClipIDs": $0.linkedClips?.map { $0.id.uuidString } ?? [],
             "shots": $0.shots?.map { ["id": $0.id.uuidString, "title": $0.title, "state": $0.state.rawValue] } ?? []]
        }
        let linkedClips = try JSONEncoder().encode(history.last?.linkedClips ?? [])
        var data: [String: Any] = ["supportsKeyframeCurves": true, "supportsTaskSequence": true, "supportsCirclePortrait": true, "fps": Double(EditTime.scale) / Double(step),
                                   "canvas": ["width": draft.renderCanvas.width, "height": draft.renderCanvas.height],
                                   "playhead": playhead / step, "durationFrames": grid.atOrAfter(draft.duration) / step,
                                   "hasSpeechEdit": draft.speechCut != nil || draft.captionManuscript?.isEmpty == false ||
                                      draft.tracks.flatMap(\.placements).contains(where: { $0.clip.textStyle?.isSpeechCaption == true }),
                                   "clips": clips, "linkedClips": try JSONSerialization.jsonObject(with: linkedClips),
                                   "segments": segments, "lastTarget": lastTarget?.uuidString as Any,
                                   "conversation": conversation, "pendingRequests": pending, "pinnedTarget": pinned?.uuidString as Any]
        data["referenceManuscript"] = [draft.speechCut?.manuscript, draft.captionManuscript].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        if let sequence {
            data["currentTask"] = ["previousRequests": Array(sequence.requests.prefix(sequence.receipts.count)), "step": sequence.receipts.count + 1,
                                   "count": sequence.requests.count, "previousResults": sequence.receipts] as [String: Any]
        }
        if hasFootageSource { data["hasPreviousFootageSource"] = true }
        if !draft.tracks.contains(where: { $0.kind == .text && !$0.placements.isEmpty }),
           draft.speechCut != nil, draft.duration > 0 {
            data["speech"] = draft.chatSpeechRanges()
        }
        return try JSONSerialization.data(withJSONObject: data)
    }
}

import Foundation

package enum ModelResources {
    package static func script(_ name: String) -> URL? {
        Bundle.main.url(forResource: name, withExtension: "py") ?? Bundle.module.url(forResource: name, withExtension: "py")
    }
}

package struct ChatTokenUsage: Codable, Equatable, Sendable {
    package var input = 0
    package var output = 0
    package var cached = 0
    package init() {}
    package var total: Int { input + output }

    package mutating func add(_ usage: Self) {
        input += usage.input
        output += usage.output
        cached += usage.cached
    }

    static func fromWorkerLine(_ line: String) -> Self? {
        let prefix = "chat-usage:"
        guard line.hasPrefix(prefix) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: Data(line.dropFirst(prefix.count).utf8))
    }
}

package enum ChatUsageEvent: Sendable {
    case estimate(Int)
    case confirmed(ChatTokenUsage)

    static func fromWorkerLine(_ line: String) -> Self? {
        if let usage = ChatTokenUsage.fromWorkerLine(line) { return .confirmed(usage) }
        let prefix = "chat-live:"
        guard line.hasPrefix(prefix), let count = Int(line.dropFirst(prefix.count)), count >= 0 else { return nil }
        return .estimate(count)
    }
}

package typealias ChatUsageHandler = @Sendable (ChatUsageEvent) async -> Void

package struct VideoChatPlan: Decodable {
    package enum Action: String, Decodable { case create, revise, storyboard, sequence, blurRegions, circlePortrait, setKeyframeCurves, reply, speechCut, inspectFootage, assembleFootage }
    package struct Shot: Decodable {
        let title: String
        let prompt: String
        let startFrame: Int64
        let endFrame: Int64
        let mode: AIVideoMode
    }
    package struct SourceZoom: Decodable {
        package let clipID: UUID
        package let startFrame: Int64
        package let endFrame: Int64
        let fromPercent: Double
        let toPercent: Double
        var fromPosition: PicturePosition? = nil
        var toPosition: PicturePosition? = nil
    }
    package let action: Action
    package let segmentID: UUID?
    package let startFrame: Int64?
    package let endFrame: Int64?
    package let mode: AIVideoMode
    package let title: String
    package let prompt: String
    package let message: String

    package var manuscriptStart: String? = nil
    package var manuscriptEnd: String? = nil
    package var shots: [Shot]? = nil
    package var sourceZooms: [SourceZoom]? = nil
    package var requests: [String]? = nil
    package var regions: [ChatBlurRegion]? = nil
    package var portraitCorner: CirclePortrait.Corner? = nil
    package var curveEdit: ChatCurveEdit? = nil

    /// Reserve all shot IDs and ranges on one draft copy before any worker starts.
    package func storyboard(in original: Draft) throws -> (draft: Draft, shots: [(id: UUID, plan: VideoChatPlan)]) {
        guard action == .storyboard, segmentID == nil, startFrame == nil, endFrame == nil,
              let shots, !shots.isEmpty || sourceZooms?.isEmpty == false else {
            throw AIVideoError.worker("分镜计划缺少可执行的镜头或原片调整。")
        }
        var draft = original
        let step = draft.frameGrid.frameTicks
        for zoom in (sourceZooms ?? []).sorted(by: { $0.startFrame < $1.startFrame }) {
            guard let lane = draft.track(for: zoom.clipID), lane.kind == .video,
                  let item = lane.placements.first(where: { $0.id == zoom.clipID }),
                  draft.media.contains(where: { $0.id == item.clip.mediaID && $0.kind == .video && $0.aiSegmentNumber == nil }),
                  zoom.startFrame >= draft.frameGrid.atOrAfter(item.position) / step,
                  zoom.startFrame < zoom.endFrame, zoom.endFrame <= draft.frameGrid.lastFrame(of: item.end) / step,
                  VideoAdjustments.scaleRange.contains(zoom.fromPercent), VideoAdjustments.scaleRange.contains(zoom.toPercent),
                  (zoom.fromPosition == nil) == (zoom.toPosition == nil)
            else { throw AIVideoError.worker("原片运镜的目标、帧范围或变换值无效。") }
            let start = zoom.startFrame * step - item.position, end = zoom.endFrame * step - item.position
            let settings = item.clip.videoAdjustments ?? VideoAdjustments()
            let channels = zoom.fromPosition == nil ? ["scale"] : ["scale", "position"]
            for channel in channels where start >= step {
                let times = channel == "scale" ? settings.linkedScaleKeyTimes : settings.position.keys.map(\.time)
                if !times.contains(start) {
                    try draft.editMCPKeyframe(zoom.clipID, property: channel, time: start - step, end: nil, enabled: true, curve: nil)
                }
            }
            for (time, scale, position) in [(start, zoom.fromPercent, zoom.fromPosition), (end, zoom.toPercent, zoom.toPosition)] {
                for channel in channels {
                    try draft.editMCPKeyframe(zoom.clipID, property: channel, time: time, end: nil, enabled: true, curve: nil)
                }
                var video: [String: Any] = ["lockAspectRatio": true, "scaleWidth": scale]
                if let position { video["x"] = position.x; video["y"] = position.y }
                try draft.setMCPClipProperties(zoom.clipID, fields: MCPFields(["video": video]), localTime: time)
            }
            for channel in channels {
                try draft.editMCPKeyframe(zoom.clipID, property: channel, time: start, end: end, enabled: nil, curve: KeyframePreset.cubicInOut.curve)
            }
        }
        var placements: [(id: UUID, plan: VideoChatPlan)] = []
        let shared = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        for shot in shots.sorted(by: { $0.startFrame < $1.startFrame }) {
            guard !shot.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !shot.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AIVideoError.worker("分镜缺少标题或画面要求，请重新发送。")
            }
            let goal = "本镜《\(shot.title)》\n\(shot.prompt)"
            let brief = shared.isEmpty ? goal : "全片要求\n\(shared)\n\n\(goal)"
            let plan = VideoChatPlan(action: .create, segmentID: nil, startFrame: shot.startFrame,
                                     endFrame: shot.endFrame, mode: shot.mode, title: shot.title,
                                     prompt: brief, message: "")
            let change = try plan.placement(in: draft)
            draft = change.draft
            placements.append((change.id, plan))
        }
        return (draft, placements)
    }

    /// The planner identifies the boundaries. Always take the manuscript itself from the user's message.
    package func manuscript(in message: String) throws -> String {
        if manuscriptStart == nil && manuscriptEnd == nil { return message }
        guard let start = manuscriptStart, let end = manuscriptEnd, !start.isEmpty, !end.isEmpty,
              let first = message.range(of: start), let last = message.range(of: end, options: .backwards),
              first.lowerBound <= last.lowerBound, first.upperBound <= last.upperBound,
              message[first.upperBound...].range(of: start) == nil,
              message[..<last.lowerBound].range(of: end) == nil else {
            throw AIVideoError.worker("无法确定参考稿的首尾。请粘贴完整稿子并点「剪口播」。")
        }
        return String(message[first.lowerBound..<last.upperBound])
    }

    package static func request(_ context: Data, route: ChatModelRoute, document: URL, blurSource: Draft? = nil, selection: Set<UUID> = [], usage: ChatUsageHandler) async throws -> Self {
        let fm = FileManager.default
        let job = fm.temporaryDirectory.appendingPathComponent("OKut-chat-" + UUID().uuidString)
        try fm.createDirectory(at: job, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: job) }
        var data = context
        if let draft = blurSource, var fields = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
            fields["sourcePreviews"] = try await ChatBlurRegion.previews(in: draft, selection: selection, directory: job)
            data = try JSONSerialization.data(withJSONObject: fields)
        }
        try data.write(to: job.appendingPathComponent("turn.json"))
        return try await worker("video_chat", in: job, route: route, document: document, usage: usage)
    }

    static func worker<Result: Decodable>(_ name: String, in job: URL, route: ChatModelRoute, document: URL?,
                                           usage: ChatUsageHandler) async throws -> Result {
        guard let script = ModelResources.script(name) else { throw AIVideoError.worker("缺少视频对话组件。") }
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-IB", script.path]
        process.currentDirectoryURL = job
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let (exitStatus, exited) = AsyncStream<Int32>.makeStream(bufferingPolicy: .bufferingNewest(1))
        process.terminationHandler = { worker in
            exited.yield(worker.terminationStatus)
            exited.finish()
        }
        route.configure(process)
        process.environment?["OKUT_AI_DOCUMENT"] = document?.path
        try Task.checkCancellation()
        try process.run()
        return try await withTaskCancellationHandler {
            var response = ""
            for try await line in AIVideoGeneration.workerLines(output.fileHandleForReading) {
                if let event = ChatUsageEvent.fromWorkerLine(line) { await usage(event) }
                else if !line.isEmpty { response = line }
            }
            let data = Data(response.utf8)
            var iterator = exitStatus.makeAsyncIterator()
            let status = await iterator.next()
            try Task.checkCancellation()
            guard status == 0 else {
                let message = String(decoding: data.prefix(1800), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                throw AIVideoError.worker(message.isEmpty ? "视频对话请求中断，请重试。" : message)
            }
            do { return try JSONDecoder().decode(Result.self, from: data) }
            catch is DecodingError { throw AIVideoError.worker("无法解析模型的剪辑指令。这次请求没有修改时间线。") }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
    }

    // Apply on a value copy so a stale target or invalid range never leaves a partial placement.
    package func placement(in original: Draft) throws -> (draft: Draft, id: UUID) {
        var draft = original
        let id: UUID
        switch action {
        case .create:
            guard segmentID == nil else { throw AIVideoError.worker("新片段请求含有意外的目标，请重新发送。") }
            id = draft.addAIVideoSegment()
        case .revise:
            guard let target = segmentID, draft.aiVideoSegments.contains(where: { $0.id == target }) else {
                throw AIVideoError.worker("要修改的 AI 片段已不存在。请重新指定。")
            }
            id = target
        case .sequence, .blurRegions, .circlePortrait, .reply, .speechCut, .storyboard, .setKeyframeCurves, .inspectFootage, .assembleFootage: throw AIVideoError.worker("这条回复没有单段制作操作。")
        }
        let existing = draft.aiVideoSegments.first { $0.id == id }
        guard let lo = startFrame ?? existing?.startFrame, let hi = endFrame ?? existing?.endFrame,
              mode != .codexTask, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AIVideoError.worker("制作要求缺少帧范围或画面描述，请补充后发送。")
        }
        let grid = draft.frameGrid
        let topVideo = action == .create ? draft.tracks.first { lane in
            lane.kind == .video && lane.placements.contains {
                grid.atOrBefore($0.position) / grid.frameTicks <= hi && grid.lastFrame(of: $0.end) / grid.frameTicks >= lo
            }
        }?.id : nil
        try draft.setAIFrameRange(start: lo, end: hi, for: id, above: topVideo)
        if !title.isEmpty { draft.setAITitle(title, for: id) }
        draft.setAIPrompt(prompt, for: id)
        return (draft, id)
    }
}

import AVFoundation
import Foundation

package enum AIVideoMode: String, Codable, Sendable { case picture, greenScreen, codexTask }

package struct AICodexTaskOutput: Codable, Equatable {
    package let mediaID: UUID
    package let title: String
}

package enum AIVideoError: LocalizedError {
    case missingRange, invalidOutput, stale, worker(String), blocked(String)
    package var errorDescription: String? {
        switch self {
        case .missingRange: "请先设置开始帧和结束帧。"
        case .invalidOutput: "生成的视频与片段的时长、帧率或分辨率不符，请重新生成。"
        case .stale: "生成期间片段或参考内容已修改，请按新的设置重新生成。"
        case .worker(let message), .blocked(let message): message
        }
    }
}

package struct AIVideoBrief: Encodable, Equatable {
    struct Word: Encodable, Hashable {
        let text: String
        let spoken: String?
        let startSeconds: Double
        let endSeconds: Double
        let estimated: Bool
    }
    let prompt: String
    let mode: AIVideoMode
    let referenceManuscript: String?
    let startFrame: Int64
    let endFrameInclusive: Int64
    let width: Int
    let height: Int
    let frameTicks: Int64
    let ticksPerSecond = Int64(EditTime.scale)
    let speech: [Word]
    var revisionTarget: UUID? = nil
    var frameCount: Int64 { endFrameInclusive - startFrame + 1 }
    package var range: Range<Int64> { (startFrame * frameTicks)..<((endFrameInclusive + 1) * frameTicks) }
}

extension Draft {
    package func aiVideoInputsMatch(_ other: Draft, in range: Range<Int64>, excluding ids: Set<UUID> = []) -> Bool {
        func inputs(_ draft: Draft) -> [[PlacedClip]] {
            draft.allTracks.map { track in
                track.placements.filter { !ids.contains($0.id) && !ids.contains($0.clip.soundOwnerID ?? $0.id) && $0.position < range.upperBound && $0.end > range.lowerBound }
            }.filter { !$0.isEmpty }
        }
        return renderCanvas == other.renderCanvas && inputs(self) == inputs(other)
    }

    package func aiVideoBrief(for id: UUID, mode: AIVideoMode) throws -> AIVideoBrief {
        guard let segment = aiVideoSegments.first(where: { $0.id == id }),
              let start = segment.startFrame, let end = segment.endFrame else { throw AIVideoError.missingRange }
        let canvas = renderCanvas
        let window = (start * canvas.frameTicks)..<((end + 1) * canvas.frameTicks)
        if mode == .codexTask {
            return AIVideoBrief(prompt: segment.prompt ?? "", mode: mode, referenceManuscript: nil,
                                startFrame: start, endFrameInclusive: end, width: canvas.width, height: canvas.height,
                                frameTicks: canvas.frameTicks, speech: [])
        }
        let script = [speechCut?.manuscript, captionManuscript].compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return AIVideoBrief(prompt: segment.prompt ?? "", mode: mode, referenceManuscript: script,
                            startFrame: start, endFrameInclusive: end, width: canvas.width, height: canvas.height,
                            frameTicks: canvas.frameTicks, speech: aiSpeech(in: window))
    }

    package func chatSpeechRanges() -> [[String: Any]] {
        let step = renderCanvas.frameTicks
        var result: [[String: Any]] = []
        var text = "", start = 0.0, end = 0.0
        func flush() {
            guard !text.isEmpty else { return }
            let fps = Double(EditTime.scale) / Double(step)
            result.append(["text": text, "start": Int64(floor(start * fps)), "end": max(Int64(floor(start * fps)), Int64(ceil(end * fps)) - 1)])
            text = ""
        }
        for word in aiSpeech(in: 0..<duration) {
            if word.startSeconds - end > 0.4 || text.count >= 28 { flush() }
            if text.isEmpty { start = word.startSeconds }
            text += word.text
            end = word.endSeconds
        }
        flush()
        return result
    }

    private func aiSpeech(in window: Range<Int64>) -> [AIVideoBrief.Word] {
        var words = Set<AIVideoBrief.Word>()
        func add(_ text: String, spoken: String?, start: Int64, end: Int64, estimated: Bool) {
            let lo = max(window.lowerBound, start), hi = min(window.upperBound, end)
            guard lo < hi, !text.isEmpty else { return }
            words.insert(.init(text: text, spoken: spoken, startSeconds: EditTime.seconds(lo - window.lowerBound),
                               endSeconds: EditTime.seconds(hi - window.lowerBound), estimated: estimated))
        }

        for item in tracks.filter({ $0.kind == .text }).flatMap(\.placements) {
            guard let timing = item.clip.textStyle?.captionTiming else { continue }
            let chars = Array(timing.text)
            for (i, unit) in timing.units.enumerated() {
                let display = timing.displayText(at: i, characters: chars)
                add(display, spoken: unit.spoken, start: item.position + unit.start, end: item.position + unit.end,
                    estimated: timing.estimated ?? true)
            }
        }
        let subtitleTimes = words.sorted { $0.startSeconds < $1.startSeconds }
        // A speech cut can be saved without subtitles. Map its recognition clock through the
        // source offsets of the audio that is actually present, including trims and retiming.
        func addRecognized(_ glyph: SpeechCutGlyph, start: Int64, end: Int64) {
            guard start < window.upperBound, end > window.lowerBound else { return }
            let left = EditTime.seconds(max(start, window.lowerBound) - window.lowerBound)
            let right = EditTime.seconds(min(end, window.upperBound) - window.lowerBound)
            guard !subtitleTimes.contains(where: { $0.startSeconds < right && $0.endSeconds > left }) else { return }
            add(glyph.text, spoken: glyph.heard, start: start, end: end, estimated: true)
        }
        if let session = speechCut, !session.phrases.isEmpty {
            let glyphs = session.phrases.flatMap(\.glyphs)
            if let ranges = mixSpeechRanges(for: session) {
                var position: Int64 = 0
                for range in ranges {
                    defer { position += range.upperBound - range.lowerBound }
                    guard position < window.upperBound,
                          position + range.upperBound - range.lowerBound > window.lowerBound else { continue }
                    for glyph in glyphs where glyph.time.overlaps(range) {
                        let offset = position - range.lowerBound
                        addRecognized(glyph, start: offset + max(range.lowerBound, glyph.time.lowerBound),
                                      end: offset + min(range.upperBound, glyph.time.upperBound))
                    }
                }
            } else {
                let originals: [PlacedClip]
                switch session.source {
                case .clip(let source): originals = [source.audio.placement]
                case .timeline(let mix): originals = mix.audioTracks.flatMap(\.placements)
                }
                for current in audioTracks.flatMap(\.placements) where current.position < window.upperBound && current.end > window.lowerBound {
                    let currentMap = current.clip.timeMap
                    for original in originals where original.clip.mediaID == current.clip.mediaID {
                        let origin = original.position - session.source.origin
                        let originalMap = original.clip.timeMap
                        for glyph in glyphs {
                            let a = max(0, glyph.time.lowerBound - origin)
                            let b = min(original.clip.duration, glyph.time.upperBound - origin)
                            guard a < b else { continue }
                            let offset = original.clip.start - current.clip.start
                            let lo = max(0, offset + originalMap.sourceOffset(at: Double(a)))
                            let hi = min(current.clip.sourceDuration, offset + originalMap.sourceOffset(at: Double(b)))
                            guard lo < hi else { continue }
                            addRecognized(glyph, start: current.position + currentMap.timelineOffset(at: lo),
                                          end: current.position + currentMap.timelineOffset(at: hi))
                        }
                    }
                }
            }
        }
        return words.sorted { ($0.startSeconds, $0.endSeconds, $0.text) < ($1.startSeconds, $1.endSeconds, $1.text) }
    }

    private func mixSpeechRanges(for session: SpeechCutSession) -> [Range<Int64>]? {
        guard case .timeline(let mix) = session.source else { return nil }
        guard let applied = session.applied else {
            return mix.audioTracks == audioTracks ? [0..<mix.duration] : nil
        }
        guard let ranges = session.appliedRanges else { return nil }
        let audioIDs = Set(mix.audioTracks.map(\.id))
        let recorded = Set(applied.filter { audioIDs.contains($0.trackID) }.map { $0.placement.id })
        let current = audioTracks.flatMap(\.placements)
        guard recorded == Set(current.map(\.id)) else { return nil }
        let saved = Dictionary(applied.map { ($0.placement.id, $0.placement) }, uniquingKeysWith: { first, _ in first })
        return current.allSatisfy { saved[$0.id] == $0 } ? ranges : nil
    }

}

package enum AIVideoGeneration {
    // Drain each worker's stdout independently. A quiet renderer must not hold up a sibling's EOF.
    static func workerLines(_ handle: FileHandle) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { stream in
            DispatchQueue.global(qos: .utility).async {
                defer { try? handle.close() }
                var pending = Data()
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    pending.append(chunk)
                    while let newline = pending.firstIndex(of: 10) {
                        stream.yield(String(decoding: pending[..<newline], as: UTF8.self))
                        pending.removeSubrange(...newline)
                    }
                }
                if !pending.isEmpty { stream.yield(String(decoding: pending, as: UTF8.self)) }
                stream.finish()
            }
        }
    }

    private static func worker() throws -> Process {
        guard let script = Bundle.main.url(forResource: "make_ai_video", withExtension: "py") ??
                Bundle.module.url(forResource: "make_ai_video", withExtension: "py") else {
            throw AIVideoError.worker("缺少 AI 视频制作组件。")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-IB", script.path]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    package static func codexTaskPreflight() async throws -> [String: Any] {
        let process = try worker()
        let output = Pipe()
        process.arguments?.append("--check-codex-task")
        process.standardOutput = output
        try process.run()
        let data = await Task.detached { output.fileHandleForReading.readDataToEndOfFile() }.value
        guard let report = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw AIVideoError.worker("无法读取 Codex 视频任务预检结果。")
        }
        return report
    }

    private static func exportReference(_ draft: Draft, for id: UUID, brief: AIVideoBrief, to url: URL, hidingTarget: Bool) async throws -> Bool {
        let reference = draft.aiReference(in: brief.range, hiding: brief.mode == .picture || hidingTarget ? id : nil)
        let placeholders = Set(reference.media.lazy.filter { $0.kind == .aiPlaceholder }.map(\.id))
        guard reference.placements.contains(where: { !placeholders.contains($0.clip.mediaID) }) else { return false }
        let composition = try await MediaEngine.render(reference)
        let exporter = try MediaEngine.makeExporter(composition)
        exporter.timeRange = CMTimeRange(start: EditTime.cm(brief.range.lowerBound),
                                         end: EditTime.cm(brief.range.upperBound))
        try await MediaEngine.export(exporter, to: url)
        return true
    }

    package static func soundDirectory(for video: URL) -> URL {
        video.deletingPathExtension().appendingPathExtension("音效")
    }

    /// The worker renders individual audio assets in the job. Copy only validated manifest entries.
    package static func collectSounds(from job: URL, for destination: URL, brief: AIVideoBrief) async throws -> [GeneratedSoundCue] {
        struct Entry: Decodable { let frame: Int64; let file: String }
        let fm = FileManager.default
        let root = job.appendingPathComponent("sound-assets", isDirectory: true)
        let index = root.appendingPathComponent("index.json")
        guard root.resolvingSymlinksInPath().standardizedFileURL.path == job.resolvingSymlinksInPath().appendingPathComponent("sound-assets").path,
              try index.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { throw AIVideoError.invalidOutput }
        let entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: index))
        let output = soundDirectory(for: destination)
        var cues: [GeneratedSoundCue] = []
        for entry in entries {
            try Task.checkCancellation()
            let source = root.appendingPathComponent(entry.file)
            guard (0..<brief.frameCount).contains(entry.frame),
                  entry.file.components(separatedBy: "/").allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  !entry.file.contains("\\"),
                  source.pathExtension.lowercased() == "wav",
                  source.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/"),
                  try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]).isRegularFile == true
            else { throw AIVideoError.invalidOutput }
            let inspected = try await MediaEngine.inspect(source, expecting: .audio)
            let target = output.appendingPathComponent(String(cues.count), isDirectory: true).appendingPathComponent(source.lastPathComponent)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: target)
            let asset = Media(url: target, start: inspected.start, duration: inspected.duration, canvas: inspected.canvas, hasAudio: true, kind: .audio)
            cues.append(GeneratedSoundCue(offsetTicks: entry.frame * brief.frameTicks, asset: asset))
        }
        return cues
    }

    package static func run(_ draft: Draft, for id: UUID, brief: AIVideoBrief, destination: URL,
                            chatRequest: String? = nil, isChatRevision: Bool = false, route: ChatModelRoute? = nil, document: URL? = nil, previousSource: URL? = nil,
                            usage: ChatUsageHandler = { _ in },
                            progress: @Sendable (String) async -> Void) async throws -> (media: Media, title: String?, chatReply: String?) {
        let fm = FileManager.default
        let modelName: String
        switch route?.provider {
        case "deepseek": modelName = "DeepSeek"
        case "openai": modelName = "GPT"
        case "custom": modelName = route?.model ?? "所选模型"
        default: modelName = "Codex"
        }
        let job = fm.temporaryDirectory.appendingPathComponent("OKut-AIVideo-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: job, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: job) }
        if let chatRequest {
            try chatRequest.write(to: job.appendingPathComponent("chat-request.txt"), atomically: true, encoding: .utf8)
            if let previousSource, fm.fileExists(atPath: previousSource.path) {
                try fm.copyItem(at: previousSource, to: job.appendingPathComponent("scene.py"))
            }
        }
        var hasReference = true
        if brief.mode != .codexTask {
            await progress("正在渲染参考片段…")
            hasReference = try await exportReference(draft, for: id, brief: brief, to: job.appendingPathComponent("reference.mp4"), hidingTarget: chatRequest != nil)
        }
        try Task.checkCancellation()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var jobBrief = brief
        if isChatRevision { jobBrief.revisionTarget = id }
        try encoder.encode(jobBrief).write(to: job.appendingPathComponent("brief.json"))
        let library = draft.media.compactMap { asset in
            asset.kind == .audio && draft.soundEffectIDs.contains(asset.id) ? asset.url?.path : nil
        }
        try JSONEncoder().encode(library).write(to: job.appendingPathComponent("sound-library.json"))
        if brief.mode != .codexTask {
            await progress(brief.speech.isEmpty ? "\(modelName) 正在制作视频… 本段没有已保存的逐字时间。" : "\(modelName) 正在制作视频…")
        }
        let process = try worker(), output = Pipe()
        if !hasReference { process.arguments?.append("--no-reference") }
        route?.configure(process)
        var environment = process.environment ?? ProcessInfo.processInfo.environment
        environment["OKUT_VIDEO_FULL_ACCESS"] = UserDefaults.standard.bool(forKey: "video.allowFullAccess") ? "1" : "0"
        process.environment = environment
        if let document {
            var env = process.environment ?? ProcessInfo.processInfo.environment
            env["OKUT_AI_DOCUMENT"] = document.path
            process.environment = env
            if let skill = DraftGuidance(document: document).skill(.brandIdentity) {
                try fm.copyItem(at: skill, to: job.appendingPathComponent("brand-identity.md"))
            }
        }
        process.currentDirectoryURL = job
        process.standardOutput = output
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        try await withTaskCancellationHandler {
            var message = ""
            for try await line in workerLines(output.fileHandleForReading) {
                if let event = ChatUsageEvent.fromWorkerLine(line) { await usage(event) }
                else if line == "reading-reference" { await progress("\(modelName) 正在分析参考片段…") }
                else if line == "drawing-picture" { await progress("\(modelName) 正在从空白画布绘制新视频…") }
                else if line == "codex-task-running" { await progress("已启动 Codex，等待视频交付…") }
                else if line == "codex-task-validating" { await progress("正在校验 Codex 交付的视频…") }
                else { message = String(line.prefix(450)) }
            }
            process.waitUntilExit()
            try Task.checkCancellation()
            guard process.terminationStatus == 0 else {
                if message.hasPrefix("codex-task-blocked:") {
                    throw AIVideoError.blocked(String(message.dropFirst("codex-task-blocked:".count)))
                }
                throw AIVideoError.worker(message.isEmpty ? "\(modelName) 未完成制作，请重试。" : message)
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        await progress(brief.mode == .codexTask ? "正在保存视频素材…" : "正在校验并回填视频…")
        let result = job.appendingPathComponent("result.mp4")
        let asset = try await MediaEngine.inspect(result)
        guard asset.kind == .video, !asset.hasAudio, asset.canvas == draft.renderCanvas, asset.duration == brief.frameCount * brief.frameTicks else {
            throw AIVideoError.invalidOutput
        }
        try Task.checkCancellation()
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        struct ChatResult: Decodable { let title: String; let message: String }
        var report: ChatResult?
        if chatRequest != nil {
            let url = job.appendingPathComponent("chat-result.json")
            let attributes = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard attributes?.isRegularFile == true, attributes?.isSymbolicLink == false,
                  (attributes?.fileSize ?? .max) <= 64_000, let data = try? Data(contentsOf: url),
                  let result = try? JSONDecoder().decode(ChatResult.self, from: data),
                  !result.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AIVideoError.worker("制作进程没有返回可读的完成回复，请重试。")
            }
            report = result
        }
        let code = job.appendingPathComponent("scene.py")
        if chatRequest != nil || fm.fileExists(atPath: code.path) {
            let info = try? code.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard info?.isRegularFile == true, info?.isSymbolicLink == false,
                  let size = info?.fileSize, size > 0, size <= 4_000_000 else {
                throw AIVideoError.worker("未收到可继续修改的制作源码，请重试。")
            }
            try fm.copyItem(at: code, to: destination.deletingPathExtension().appendingPathExtension("py"))
        }
        let note = job.appendingPathComponent("handoff.md")
        if let info = try? note.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]),
           info.isRegularFile == true, info.isSymbolicLink == false, (info.fileSize ?? .max) <= 32_768 {
            try fm.copyItem(at: note, to: destination.deletingPathExtension().appendingPathExtension("handoff.md"))
        }
        let cues = try await collectSounds(from: job, for: destination, brief: brief)
        try fm.moveItem(at: result, to: destination)
        let titleFile = job.appendingPathComponent("result-title.txt")
        let info = try? titleFile.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        let reply = info?.isRegularFile == true && info?.isSymbolicLink != true && (info?.fileSize ?? .max) <= 4096
            ? try? String(contentsOf: titleFile, encoding: .utf8) : nil
        let title = AIVideoSegment.cleanedTitle(report?.title ?? reply) ?? AIVideoSegment.cleanedTitle(brief.prompt)
            ?? AIVideoSegment.cleanedTitle(brief.speech.map(\.text).joined())
            ?? "AI画面 \(brief.startFrame)–\(brief.endFrameInclusive)"
        var video = Media(url: destination, start: asset.start, duration: asset.duration, canvas: asset.canvas, hasAudio: false)
        video.generatedSounds = cues.isEmpty ? nil : cues
        return (video, title, report?.message)
    }
}

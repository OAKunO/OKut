import CryptoKit
import Foundation
import OKutCore

enum SpeechServiceError: LocalizedError {
    case missingRuntime, missingModel, missingWorker, recognitionFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingRuntime:
            return "未找到本地 faster-whisper 环境。请检查本机 Python 环境或 OKut/Speech/.venv。"
        case .missingModel:
            return "未找到本地 Whisper 模型。请检查已缓存的模型或 OKut/Speech/model。"
        case .missingWorker:
            return "应用缺少本地识别程序，请重新安装 OKut。"
        case .recognitionFailed(let detail):
            return "本地口播识别未完成。\(detail)"
        }
    }
}

enum SpeechService {
    enum Input {
        case clip(PlacedClip, Media)
        case timeline(TimelineSpeechAudio)

        var duration: Int64 {
            switch self {
            case .clip(let placement, _): placement.clip.duration
            case .timeline(let timeline): timeline.duration
            }
        }
    }

    private static func runtime() throws -> (python: URL, model: URL) {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let support = home.appendingPathComponent("Library/Application Support/OKut/Speech")
        let env = ProcessInfo.processInfo.environment
        let pythons = [env["OKUT_SPEECH_PYTHON"].map { URL(fileURLWithPath: $0) },
                       support.appendingPathComponent(".venv/bin/python3")].compactMap { $0 }
        guard let python = pythons.first(where: { fm.isExecutableFile(atPath: $0.path) }) else {
            throw SpeechServiceError.missingRuntime
        }
        func hasModel(_ directory: URL) -> Bool {
            ["model.bin", "config.json", "tokenizer.json"].allSatisfy {
                fm.isReadableFile(atPath: directory.appendingPathComponent($0).path)
            }
        }
        let models = [env["OKUT_SPEECH_MODEL"].map { URL(fileURLWithPath: $0) },
                      support.appendingPathComponent("model")].compactMap { $0 }
        if let model = models.first(where: hasModel) { return (python, model) }

        let caches = [env["HF_HUB_CACHE"].map { URL(fileURLWithPath: $0) },
                      env["HF_HOME"].map { URL(fileURLWithPath: $0).appendingPathComponent("hub") },
                      home.appendingPathComponent(".cache/huggingface/hub")].compactMap { $0 }
        for cache in caches {
            let repository = cache.appendingPathComponent("models--Systran--faster-whisper-small")
            let snapshots = repository.appendingPathComponent("snapshots")
            let ref = repository.appendingPathComponent("refs/main")
            if let name = try? String(contentsOf: ref, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               name.count == 40, name.allSatisfy(\.isHexDigit) {
                let model = snapshots.appendingPathComponent(name)
                if hasModel(model) { return (python, model) }
            }
            let candidates = (try? fm.contentsOfDirectory(at: snapshots, includingPropertiesForKeys: nil)) ?? []
            if let model = candidates.sorted(by: { $0.path < $1.path }).first(where: hasModel) {
                return (python, model)
            }
        }
        throw SpeechServiceError.missingModel
    }

    static func recognize(_ input: Input, vocabulary: String = "", speechGrid: Bool = false, checkLists: Bool = false,
                          progress: @MainActor (String) -> Void) async throws -> SpeechAlignment {
        try await run(input, vocabulary: vocabulary, speechGrid: speechGrid, checkLists: checkLists,
                      blocks: nil, progress: progress) {
            try SpeechAlignment.decodeLocalTranscript($0, duration: input.duration)
        }
    }

    static func alternatives(_ input: Input, blocks: [Int],
                             progress: @MainActor (String) -> Void) async throws -> [SpeechAlternativeWord] {
        try await run(input, vocabulary: "", speechGrid: true, checkLists: false, blocks: blocks, progress: progress) {
            let words = try JSONDecoder().decode([SpeechAlternativeWord].self, from: $0)
            let length = EditTime.seconds(input.duration)
            let expected = Set(blocks)
            guard words.allSatisfy({ !$0.text.isEmpty && $0.start.isFinite && $0.end.isFinite &&
                $0.start >= 0 && $0.end > $0.start && $0.end <= length + 0.001 &&
                expected.contains(Int((($0.start + $0.end) * 0.5) / 16)) })
            else { throw SpeechAlignmentError.invalidAlignment }
            return words
        }
    }

    static func pauses(for input: Input) async throws -> SpeechPauseMap {
        try await run(input, vocabulary: "", speechGrid: true, checkLists: false, blocks: nil,
                      activityOnly: true, progress: { _ in }) { data in
            let samples = try JSONDecoder().decode([[Int]].self, from: data)
            return try SpeechPauseMap(samplesAt16k: samples, duration: input.duration)
        }
    }

    private static func run<Result>(_ input: Input, vocabulary: String, speechGrid: Bool, checkLists: Bool,
                                    blocks: [Int]?, activityOnly: Bool = false, progress: @MainActor (String) -> Void,
                                    decode: (Data) throws -> Result) async throws -> Result {
        try Task.checkCancellation()
        let local = try runtime()
        try Task.checkCancellation()
        guard let worker = Bundle.main.url(forResource: "recognize_speech", withExtension: "py")
                ?? Bundle.module.url(forResource: "recognize_speech", withExtension: "py")
        else { throw SpeechServiceError.missingWorker }
        let cache = cacheURL(for: input, model: local.model, worker: worker, vocabulary: vocabulary, speechGrid: speechGrid, checkLists: checkLists, blocks: blocks, activityOnly: activityOnly)
        if let cache, let data = try? Data(contentsOf: cache),
           let transcript = try? decode(data) {
            try Task.checkCancellation()
            await progress("正在使用本机识别记录…")
            return transcript
        }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("OKut-Speech-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = folder.appendingPathComponent(speechGrid ? "speech.pcm" : "speech.m4a")
        switch input {
        case .clip(let placement, let media):
            await progress("正在准备所选音频…")
            try await MediaEngine.exportSpeechAudio(placement, from: media, to: audio)
        case .timeline(let timeline):
            await progress("正在准备时间线混音…")
            try await MediaEngine.exportSpeechAudio(timeline, to: audio)
        }
        try Task.checkCancellation()
        await progress(blocks == nil ? "正在本机识别口播…" : "Whisper 正在复听已选原音…")
        let data = try await runWorker(python: local.python, model: local.model, worker: worker, audio: audio, vocabulary: vocabulary, speechGrid: speechGrid, checkLists: checkLists, blocks: blocks, activityOnly: activityOnly)
        let transcript = try decode(data)
        try Task.checkCancellation()
        if let cache {
            guard cache == cacheURL(for: input, model: local.model, worker: worker, vocabulary: vocabulary, speechGrid: speechGrid, checkLists: checkLists, blocks: blocks, activityOnly: activityOnly)
            else {
                switch input {
                case .clip: throw SpeechAlignmentError.changedClip
                case .timeline: throw SpeechAlignmentError.changedTimelineAudio
                }
            }
            do {
                try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try data.write(to: cache, options: .atomic)
            } catch {
                // The subtitles remain usable if macOS temporarily prevents saving the cache.
            }
        }
        return transcript
    }

    private struct FileStamp: Encodable {
        let path: String
        let size: Int
        let modifiedAt: Date
    }

    private struct CacheKey: Encodable {
        var activityOnly: Bool? = nil
        var checkLists: Bool? = nil
        var blocks: [Int]? = nil
        var speechGrid: Bool? = nil
        var vocabulary: String? = nil
        var audio: FileStamp? = nil
        let model: FileStamp
        let worker: Data
        var sourceStart: Int64? = nil
        let duration: Int64
        var speed: ClipSpeed? = nil
        var timeline: TimelineCacheKey? = nil
    }

    private struct TimelineCacheKey: Encodable {
        struct Source: Encodable {
            let id: UUID
            let kind: Media.Kind
            let file: FileStamp
        }

        let tracks: [TimelineTrack]
        let sources: [Source]
    }

    private static func cacheURL(for input: Input, model: URL, worker: URL, vocabulary: String, speechGrid: Bool, checkLists: Bool, blocks: [Int]?, activityOnly: Bool) -> URL? {
        func stamp(_ url: URL) -> FileStamp? {
            let url = url.resolvingSymlinksInPath()
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = values.fileSize, let date = values.contentModificationDate else { return nil }
            return FileStamp(path: url.path, size: size, modifiedAt: date)
        }
        guard let model = stamp(model.appendingPathComponent("model.bin")),
              let code = try? Data(contentsOf: worker) else { return nil }
        var digest = Data(SHA256.hash(data: code))
        // The grid mode adds pause-separated inputs. The ordinary caption worker is equivalent to build 73.
        if !speechGrid, digest.base64EncodedString() == "1a7Tx8/mAC8BX5Jgu7JbraEuwROK8tIW1BizKb22svQ=",
           let prior = Data(base64Encoded: "YT/UeBKQnNfey3wnZowRr08wHdyFv/dseIdCLYeA3Rk=") { digest = prior }
        // Adding optional Whisper hotwords leaves default transcription identical to build 53.
        // Use its disk cache for this exact compatible worker revision only.
        if vocabulary.isEmpty, digest.base64EncodedString() == "YT/UeBKQnNfey3wnZowRr08wHdyFv/dseIdCLYeA3Rk=",
           let compatible = Data(base64Encoded: "TORG04M8S/ggzNg0i6OKyGricz977a7Pv+1FN6FIUR4=") {
            digest = compatible
        }
        let key: CacheKey
        switch input {
        case .clip(let placement, let media):
            guard let url = media.url, let audio = stamp(url) else { return nil }
            key = CacheKey(activityOnly: activityOnly ? true : nil, checkLists: checkLists ? true : nil, blocks: blocks, speechGrid: speechGrid ? true : nil, vocabulary: vocabulary.isEmpty ? nil : vocabulary, audio: audio, model: model, worker: digest, sourceStart: placement.clip.start,
                           duration: input.duration, speed: placement.clip.speed)
        case .timeline(let timeline):
            let sources = timeline.media.compactMap { media -> TimelineCacheKey.Source? in
                guard let url = media.url, let audio = stamp(url) else { return nil }
                return .init(id: media.id, kind: media.kind, file: audio)
            }
            guard sources.count == timeline.media.count else { return nil }
            key = CacheKey(activityOnly: activityOnly ? true : nil, checkLists: checkLists ? true : nil, blocks: blocks, speechGrid: speechGrid ? true : nil, vocabulary: vocabulary.isEmpty ? nil : vocabulary, model: model, worker: digest, duration: input.duration,
                           timeline: .init(tracks: timeline.tracks, sources: sources))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(key) else { return nil }
        let name = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let directory = URL.cachesDirectory.appendingPathComponent("com.oakuno.okut/LocalSpeech", isDirectory: true)
        return directory.appendingPathComponent(name + ".json")
    }

    private static func runWorker(python: URL, model: URL, worker: URL, audio: URL, vocabulary: String, speechGrid: Bool, checkLists: Bool, blocks: [Int]?, activityOnly: Bool) async throws -> Data {
        let folder = audio.deletingLastPathComponent()
        let output = folder.appendingPathComponent("transcript.json")
        let log = folder.appendingPathComponent("recognition.log")
        try Data().write(to: log)
        let errors = try FileHandle(forWritingTo: log)
        defer { try? errors.close() }
        let process = Process()
        process.executableURL = python
        process.arguments = ["-B", worker.path, audio.path, model.path, output.path]
        if activityOnly { process.arguments?.append("--activity-only") }
        if checkLists { process.arguments?.append("--check-hint-lists") }
        if let blocks {
            let manifest = folder.appendingPathComponent("blocks.json")
            try JSONEncoder().encode(blocks).write(to: manifest)
            process.arguments?.append(contentsOf: ["--alternative-blocks", manifest.path])
        }
        if speechGrid { process.arguments?.append("--speech-grid") }
        if !vocabulary.isEmpty { process.arguments?.append("--vocabulary=" + vocabulary) }
        var environment = ProcessInfo.processInfo.environment
        environment["HF_HUB_OFFLINE"] = "1"
        environment["TRANSFORMERS_OFFLINE"] = "1"
        environment["HF_HUB_DISABLE_TELEMETRY"] = "1"
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        try Task.checkCancellation()
        try process.run()
        do {
            while process.isRunning { try await Task.sleep(for: .milliseconds(120)) }
            try Task.checkCancellation()
        } catch {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            throw error
        }
        guard process.terminationStatus == 0 else {
            let detail = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").last
            throw SpeechServiceError.recognitionFailed(String((detail ?? "").suffix(250)))
        }
        return try Data(contentsOf: output)
    }
}

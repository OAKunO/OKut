import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Only source URLs resolved from the user's current request enter the visual worker.
package enum FootageSource: Equatable {
    case library, file(URL), remote(URL)

    static func resolve(_ value: String, message: String, document: URL) throws -> Self {
        let root = document.deletingLastPathComponent()
        if value == "@library" { return .library }
        if value == "@project" {
            return DraftStore(url: document).projectDirectory == nil ? .library : .file(root)
        }
        let invalid = AIVideoError.worker("请在本条消息中粘贴完整素材路径、视频直链，或用回形针链接文件夹。")
        // Reject truncated links/paths, including a parent chosen by the planner.
        let enclosed = ["「\(value)」", "\"\(value)\"", "'\(value)'", "‘\(value)’", "“\(value)”", "<\(value)>"].contains { message.contains($0) }
        if !enclosed {
            guard let r = message.range(of: value), !value.isEmpty else { throw invalid }
            let suffix = message[r.upperBound...]
            let prefix = message[..<r.lowerBound]
            let delimiters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，。；：,;()（）【】"))
            if let next = suffix.unicodeScalars.first, !delimiters.contains(next),
               !["里面", "里选", "中选", "中的"].contains(where: { suffix.hasPrefix($0) }) { throw invalid }
            if let prev = prefix.unicodeScalars.last, prev.isASCII, !delimiters.contains(prev), prev != ":" { throw invalid }
        }
        if let url = URL(string: value), let scheme = url.scheme?.lowercased() {
            if ["http", "https"].contains(scheme), url.host?.isEmpty == false { return .remote(url) }
            if url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost" { return .file(url.standardizedFileURL) }
            throw invalid
        }
        let expanded = (value as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return .file(URL(fileURLWithPath: expanded).standardizedFileURL) }
        guard !value.isEmpty, !value.split(separator: "/").contains("..") else { throw invalid }
        return .file(root.appendingPathComponent(value).standardizedFileURL)
    }
}

private struct SourceStamp: Codable, Equatable {
    let bytes: Int?
    let modified: Date?
    init(_ url: URL) throws {
        let v = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
        guard v.isRegularFile == true else { throw AIVideoError.worker("无法读取视频「\(url.lastPathComponent)」。") }
        bytes = v.fileSize
        modified = v.contentModificationDate
    }
}

private struct ReviewedSource {
    let media: Media
    let url: URL
    let stamp: SourceStamp
    var id: String { media.id.uuidString }
    var seconds: Double { EditTime.seconds(media.duration) }
    var descriptor: [String: Any] { ["id": id, "name": url.lastPathComponent, "durationSeconds": seconds] }
}

private struct SourceObservation: Codable {
    let stamp: SourceStamp
    let windows: [FootageWindow]

    static func file(for source: ReviewedSource, in directory: URL) -> URL {
        let hash = SHA256.hash(data: Data(source.url.path.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(hash + ".json")
    }
}

struct FootageWindow: Codable {
    let id: String
    let start: Double
    let end: Double
    let description: String
}

struct FootageCut: Codable {
    let candidate: Int
    let sourceSeconds: Double
    let timelineFrame: Int64
    let durationFrames: Int64
    let includeAudio: Bool
}

private struct ReviewStep: Decodable {
    struct Sample: Decodable { let id: String; let seconds: Double }
    let notes: String
    let samples: [Sample]
    let windows: [FootageWindow]
    var unreadable: [String]? = nil
}

private struct Montage: Decodable {
    let message: String
    let edits: [FootageCut]
}

extension Draft {
    /// Validate all ranges on a copy. Each excerpt references its original media.
    func placingFootage(_ edits: [FootageCut], windows: [FootageWindow], media sources: [String: Media]) throws -> Draft {
        var copy = self
        guard !edits.isEmpty else { return copy }
        let step = frameGrid.frameTicks
        if duration == 0, customCanvas == nil { copy.setCustomCanvas(renderCanvas) }
        var lane: UUID?
        var previousEnd: Int64 = 0
        for edit in edits.sorted(by: { $0.timelineFrame < $1.timelineFrame }) {
            guard windows.indices.contains(edit.candidate), edit.timelineFrame >= previousEnd,
                  edit.timelineFrame <= 100_000_000, (1...100_000_000).contains(edit.durationFrames),
                  edit.timelineFrame + edit.durationFrames <= 100_000_000 else {
                throw AIVideoError.worker("选片计划的时间范围重叠或越界。")
            }
            let w = windows[edit.candidate]
            guard let asset = sources[w.id], asset.kind == .video,
                  edit.sourceSeconds.isFinite, edit.sourceSeconds >= 0, edit.sourceSeconds < EditTime.seconds(asset.duration),
                  edit.sourceSeconds >= w.start - 0.000001 else { throw AIVideoError.worker("源视频入点无效。") }
            let offset = Int64((edit.sourceSeconds * Double(EditTime.scale)).rounded())
            let length = edit.durationFrames * step
            let position = edit.timelineFrame * step
            guard offset + length <= asset.duration, EditTime.seconds(offset + length) <= w.end + 0.0001 else {
                throw AIVideoError.worker("所选画面时长超出了已核对的候选区间。")
            }
            let target = lane.map(TimelineDrop.Destination.track) ?? .newTrack(before: copy.tracks.first { $0.kind == .video }?.id)
            guard let item = copy.insertExcerpt(asset, sourceOffset: offset, duration: length, includeAudio: edit.includeAudio,
                                                at: TimelineDrop(destination: target, position: position)), item.position == position,
                  let track = copy.track(for: item.id) else { throw AIVideoError.worker("无法在指定位置放置实拍片段。") }
            lane = track.id
            _ = copy.restoreToLibrary([asset.id])
            previousEnd = edit.timelineFrame + edit.durationFrames
        }
        return copy
    }
}

package enum SourceFootage {
    package struct Result {
        package let message: String
        package let draft: Draft?
        /// A downloaded original is retained only after its timeline edit is saved.
        package let downloadedDirectory: URL?
    }

    package static func run(plan: VideoChatPlan, message: String, source origin: String, authorization: String, timeline: Data, draft: Draft, document: URL,
                            route: ChatModelRoute, progress: @Sendable (String) async -> Void,
                            usage: ChatUsageHandler) async throws -> Result {
        guard route.provider != "deepseek" || route.model != "deepseek-v4-pro" else {
            throw AIVideoError.worker("看视频需要支持图片的模型。请在视频对话中切换到 DeepSeek Flash 后再发送。")
        }
        let source = try FootageSource.resolve(origin, message: authorization, document: document)
        let fm = FileManager.default
        let job = fm.temporaryDirectory.appendingPathComponent("OKut-footage-" + UUID().uuidString)
        try fm.createDirectory(at: job, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var download: URL?
        var retainDownload = false
        defer {
            try? fm.removeItem(at: job)
            if !retainDownload, let download { try? fm.removeItem(at: download) }
        }
        var urls: [URL]
        var failed: [String] = []
        let store = DraftStore(url: document)
        let library = draft.libraryAssets(generatedDirectory: store.generatedMediaDirectory).ordinary.filter { $0.kind == .video }
        switch source {
        case .library: urls = library.compactMap(\.url)
        case .file(let url):
            var directory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &directory) else { throw AIVideoError.worker("找不到素材路径「\(url.path)」。") }
            if directory.boolValue {
                let scan = await LibrarySourceFolder.scan([url], contents: .footage)
                urls = scan.files
                failed = scan.unreadable.map(\.lastPathComponent)
            } else { urls = [url] }
        case .remote(let url):
            await progress("正在读取视频直链…")
            let (file, response) = try await URLSession.shared.download(from: url)
            defer { try? fm.removeItem(at: file) }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  http.mimeType?.contains("html") != true else { throw AIVideoError.worker("该地址没有返回视频文件，请提供可直接下载的视频链接。") }
            let folder = document.deletingLastPathComponent().appendingPathComponent("素材/链接素材/" + UUID().uuidString)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            download = folder
            let name = (response.suggestedFilename ?? url.lastPathComponent) as NSString
            var leaf = name.lastPathComponent
            if leaf.isEmpty || leaf.hasPrefix(".") { leaf = "视频" }
            if (leaf as NSString).pathExtension.isEmpty { leaf += "." + (http.mimeType.flatMap { UTType(mimeType: $0)?.preferredFilenameExtension } ?? "mp4") }
            let target = folder.appendingPathComponent(leaf)
            try fm.moveItem(at: file, to: target)
            urls = [target]
        }
        let known = Dictionary(library.compactMap { asset in asset.url.map { ($0.standardizedFileURL.resolvingSymlinksInPath(), asset) } },
                               uniquingKeysWith: { a, _ in a })
        var sources: [ReviewedSource] = [], visited = Set<URL>()
        for path in urls {
            try Task.checkCancellation()
            let url = path.standardizedFileURL.resolvingSymlinksInPath()
            guard visited.insert(url).inserted else { continue }
            do {
                let stamp = try SourceStamp(url)
                let asset: Media
                if let existing = known[url] { asset = existing }
                else { asset = try await MediaEngine.inspect(url, expecting: .video) }
                guard asset.kind == .video else { throw AIVideoError.worker("素材缺少视频轨道。") }
                sources.append(ReviewedSource(media: asset, url: url, stamp: stamp))
            } catch { failed.append(url.lastPathComponent) }
        }
        try Task.checkCancellation()
        guard !sources.isEmpty else { throw AIVideoError.worker("这个来源没有可读取的视频。可链接原素材文件夹，或指定草稿素材库。") }
        let context = try JSONSerialization.jsonObject(with: timeline) as? [String: Any] ?? [:]
        let clips = context["clips"] as? [[String: Any]] ?? []
        let captions = clips.filter { $0["kind"] as? String == "text" }.map { $0.filter { ["label","start","end"].contains($0.key) } }
        var shared = context.filter { ["fps", "playhead", "durationFrames", "linkedClips", "speech", "referenceManuscript"].contains($0.key) }
        shared["captions"] = captions
        shared["request"] = message
        shared["action"] = plan.action.rawValue
        if plan.prompt == "@previous", let history = context["conversation"] as? [[String: Any]] {
            shared["previousConversation"] = history.dropLast().suffix(6).map { $0.filter { ["role", "text"].contains($0.key) } }
        }
        var windows: [FootageWindow] = [], summaries: [String] = []
        let indexDirectory = store.aiWorkspaceDirectory.appendingPathComponent("实拍素材审片")
        for index in stride(from: 0, to: sources.count, by: 4) {
            let batch = Array(sources[index..<min(index + 4, sources.count)])
            await progress("正在看片 \(index + 1)–\(index + batch.count) / \(sources.count)…")
            var packet = shared
            packet["previouslyReviewed"] = batch.flatMap { s -> [[String: Any]] in
                guard let data = try? Data(contentsOf: SourceObservation.file(for: s, in: indexDirectory)),
                      let old = try? JSONDecoder().decode(SourceObservation.self, from: data), old.stamp == s.stamp else { return [] }
                return old.windows.map { ["id": s.id, "start": $0.start, "end": $0.end, "description": $0.description] }
            }
            let review = try await inspect(batch, shared: packet, job: job, route: route, progress: progress, usage: usage)
            if download == nil {
                try? fm.createDirectory(at: indexDirectory, withIntermediateDirectories: true)
                for s in batch {
                    let matches = review.windows.filter { $0.id == s.id }
                    if !matches.isEmpty, let data = try? JSONEncoder().encode(SourceObservation(stamp: s.stamp, windows: matches)) {
                        try? data.write(to: SourceObservation.file(for: s, in: indexDirectory), options: .atomic)
                    }
                }
            }
            windows += review.windows
            summaries.append(review.notes)
            failed += review.unreadable ?? []
        }
        var finish = shared
        finish["stage"] = "finish"
        finish["observations"] = summaries
        finish["files"] = sources.map(\.descriptor)
        finish["candidates"] = windows.enumerated().map { i, w -> [String: Any] in
            ["index": i, "id": w.id, "start": w.start, "end": w.end, "description": w.description]
        }
        await progress("正在整理选片结果…")
        let byID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0.media) })
        for attempt in 0...1 {
            let result: Montage = try await ask(finish, job: job, route: route, usage: usage)
            try Task.checkCancellation()
            do {
                guard plan.action == .assembleFootage || result.edits.isEmpty else { throw AIVideoError.worker("此次仅查看素材，请返回分析结果并清空 edits。") }
                let used = Set(result.edits.compactMap { windows.indices.contains($0.candidate) ? windows[$0.candidate].id : nil })
                for s in sources where used.contains(s.id) {
                    guard try SourceStamp(s.url) == s.stamp else { throw AIVideoError.stale }
                }
                let updated = result.edits.isEmpty ? nil : try draft.placingFootage(result.edits, windows: windows, media: byID)
                let status = updated == nil ? "" : "\n已放置 \(result.edits.count) 段原素材，可一次撤销。"
                let warning = failed.isEmpty ? "" : "\n有 \(failed.count) 项无法读取：" + failed.prefix(4).joined(separator: "、")
                retainDownload = updated != nil && download != nil
                return Result(message: result.message + status + warning, draft: updated, downloadedDirectory: retainDownload ? download : nil)
            } catch where attempt == 0 {
                finish["validationError"] = error.localizedDescription
            }
        }
        throw AIVideoError.worker("选片计划无效。")
    }

    private static func ask<T: Decodable>(_ packet: [String: Any], job: URL, route: ChatModelRoute,
                                           usage: ChatUsageHandler) async throws -> T {
        try JSONSerialization.data(withJSONObject: packet).write(to: job.appendingPathComponent("footage.json"), options: .atomic)
        return try await VideoChatPlan.worker("footage", in: job, route: route, document: nil, usage: usage)
    }

    private static func inspect(_ sources: [ReviewedSource], shared: [String: Any], job: URL, route: ChatModelRoute,
                                progress: @Sendable (String) async -> Void,
                                usage: ChatUsageHandler) async throws -> ReviewStep {
        var packet = shared
        packet["files"] = sources.map(\.descriptor)
        let byID = Dictionary(uniqueKeysWithValues: sources.map { ($0.id, $0) })
        let generators = byID.mapValues { source in
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: source.url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 960, height: 960)
            let tolerance = EditTime.cm(max(1, source.media.canvas.frameTicks))
            generator.requestedTimeToleranceBefore = tolerance
            generator.requestedTimeToleranceAfter = tolerance
            return generator
        }
        defer { for generator in generators.values { generator.cancelAllCGImageGeneration() } }
        var seen: [String: [Double]] = [:], notes: [String] = []
        var unreadable = Set<String>()
        var requested = Set<String>()
        var images: [String] = [], labels: [[String: Any]] = []
        for round in 0..<16 {
            try Task.checkCancellation()
            packet["attached"] = labels
            packet["images"] = images
            packet["seen"] = seen
            packet["unreadable"] = Array(unreadable)
            packet["priorNotes"] = notes
            let result: ReviewStep = try await ask(packet, job: job, route: route, usage: usage)
            notes.append(result.notes)
            images.removeAll()
            labels.removeAll()
            do {
                if result.samples.isEmpty {
                    guard sources.allSatisfy({ unreadable.contains($0.id) || seen[$0.id]?.isEmpty == false }) else { throw AIVideoError.worker("请先查看本批每个可读文件的画面。") }
                    for w in result.windows {
                        guard let s = byID[w.id], w.start >= 0, w.end > w.start, w.end <= s.seconds + 0.000001,
                              seen[w.id]?.contains(where: { $0 >= w.start - 0.0001 && $0 < w.end }) == true else {
                            throw AIVideoError.worker("候选必须属于本批源视频、处于源时长内并包含实际看过的画面。")
                        }
                    }
                    return ReviewStep(notes: notes.joined(separator: "\n"), samples: [], windows: result.windows,
                                      unreadable: unreadable.compactMap { byID[$0]?.url.lastPathComponent })
                }
                guard result.samples.count <= 16 else { throw AIVideoError.worker("每批最多请求 16 张新帧。") }
                await progress("第 \(round + 1) 轮看片，正在读取 \(result.samples.count) 个指定时刻…")
                for sample in result.samples {
                    try Task.checkCancellation()
                    guard let s = byID[sample.id], let generator = generators[sample.id],
                          sample.seconds >= 0, sample.seconds < s.seconds else {
                        throw AIVideoError.worker("抽帧时间必须小于该文件时长。")
                    }
                    let step = max(1, s.media.canvas.frameTicks)
                    let tick = Int64(sample.seconds * Double(EditTime.scale)) / step * step
                    guard requested.insert("\(s.id):\(tick)").inserted else { continue }
                    let frame: (image: CGImage, actualTime: CMTime)
                    do { frame = try await generator.image(at: EditTime.cm(s.media.start + tick)) }
                    catch {
                        try Task.checkCancellation()
                        unreadable.insert(s.id)
                        continue
                    }
                    let path = job.appendingPathComponent("sample-\(round)-\(images.count).jpg")
                    guard let dest = CGImageDestinationCreateWithURL(path as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
                        throw AIVideoError.worker("无法创建素材预览图。")
                    }
                    CGImageDestinationAddImage(dest, frame.image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
                    guard CGImageDestinationFinalize(dest) else { throw AIVideoError.worker("无法写入素材预览图。") }
                    let actual = EditTime.seconds(max(0, EditTime.ticks(frame.actualTime) - s.media.start))
                    seen[s.id, default: []].append(actual)
                    labels.append(["id": s.id, "seconds": actual])
                    images.append(path.path)
                }
                guard !images.isEmpty else { throw AIVideoError.worker("这些帧已看过，请使用已有观察或选择新时刻。") }
                packet.removeValue(forKey: "validationError")
            } catch is CancellationError { throw CancellationError() }
            catch { packet["validationError"] = error.localizedDescription }
        }
        throw AIVideoError.worker("本批视频在 16 轮看片内未形成可验证的结果。")
    }
}

import Foundation

package enum ExportFormat: String, CaseIterable, Identifiable {
    case movie = "MP4 视频"
    case jianying = "剪映专业版"
    case resolve = "DaVinci Resolve"
    case finalCut = "Final Cut Pro"

    package var id: Self { self }
    package var shortTitle: String {
        switch self {
        case .movie: return "MP4"
        case .jianying: return "剪映"
        case .resolve: return "达芬奇"
        case .finalCut: return "Final Cut Pro"
        }
    }
    package var suffix: String {
        switch self {
        case .movie: return ".mp4"
        case .jianying: return "（剪映）"
        case .resolve: return "（达芬奇）.fcpxml"
        case .finalCut: return ".fcpxml"
        }
    }

    package var instructions: String {
        switch self {
        case .movie: return ""
        case .jianying: return "将导出的整个文件夹复制到剪映的本地草稿目录，再从剪映首页打开。"
        case .resolve: return "在达芬奇的「文件 → 导入 → 时间线」中选择此 FCPXML 文件。"
        case .finalCut: return "在 Final Cut Pro 的「文件 → 导入 → XML」中选择此文件。"
        }
    }
}

extension DraftStore {
    package var defaultExportDirectory: URL {
        (projectDirectory ?? url).deletingLastPathComponent()
    }
}

extension VideoAdjustments {
    package var hasExportEffects: Bool { hasOtherLayerEffects || mask != nil }

    // Sample OKut's Bézier interpolation into editable linear keys. Linear moves keep just their endpoints.
    func interchangeKeyTimes(in range: ClosedRange<Int64>, frameTicks: Int64) -> [Int64] {
        guard !width.keys.isEmpty || !height.keys.isEmpty || !position.keys.isEmpty ||
                !rotation.keys.isEmpty || !opacity.keys.isEmpty else { return [] }
        var times: Set<Int64> = [range.lowerBound, range.upperBound]
        func include<T>(_ channel: Keyframed<T>) {
            for key in channel.keys where range.contains(key.time) { times.insert(key.time) }
            for (a, b) in zip(channel.keys, channel.keys.dropFirst()) where a.outgoing != nil {
                let start = max(a.time, range.lowerBound), end = min(b.time, range.upperBound)
                guard end > start else { continue }
                let steps = min(32, max(1, (end - start) / frameTicks))
                for step in 1..<steps { times.insert(start + (end - start) * step / steps) }
            }
        }
        include(width); include(height); include(position); include(rotation); include(opacity)
        return times.sorted()
    }

}

struct EditingTimeline {
    struct Item {
        let clip: Clip
        let media: Media
        let position: Int64
        var displayName: String? = nil
        var end: Int64 { position + clip.duration }
        var name: String { displayName ?? clip.aiTitle ?? clip.textStyle?.label ?? media.name }
    }
    struct Track {
        let kind: TimelineTrack.Kind
        let items: [Item]
        var isTextBackup = false
    }
    let canvas: Canvas
    let duration: Int64
    // The first picture lane is at the bottom. Audio includes sound embedded in compound clips.
    var picture: [Track]
    let sound: [Track]
    var originals: [Media] = []

    init(_ draft: Draft) throws {
        canvas = draft.renderCanvas
        duration = draft.duration
        let sources = Dictionary(draft.media.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var checked = Set<URL>()
        func tracks(_ lanes: [TimelineTrack], audio: Bool) throws -> [Track] {
            try lanes.compactMap { lane in
                let items = try lane.placements.compactMap { placement -> Item? in
                    let clip = placement.clip
                    guard let media = sources[clip.mediaID] else { throw MediaError.missingSource(clip.mediaID.uuidString) }
                    if media.kind == .aiPlaceholder { return nil }
                    if media.kind != .text {
                        guard let url = media.url else { throw MediaError.missingSource(media.fileName) }
                        if checked.insert(url).inserted && !Media.isReadableSource(url) { throw MediaError.missingSource(media.fileName) }
                    }
                    return Item(clip: clip, media: media, position: placement.position)
                }
                return items.isEmpty ? nil : Track(kind: audio ? .audio : lane.kind, items: items)
            }
        }
        picture = try tracks(Array(draft.tracks.reversed()), audio: false)
        sound = try tracks(draft.playbackAudioTracks, audio: true)
        guard !picture.isEmpty || !sound.isEmpty else {
            throw NSError(domain: "OKut.Export", code: 1, userInfo: [NSLocalizedDescriptionKey: "时间线上还没有可交接的素材。请先生成 AI 画面或添加片段。"])
        }
    }
}

package enum EditingProjectExport {
    package static func write(_ draft: Draft, format: ExportFormat, to destination: URL,
                              replacingExisting: Bool = false) async throws {
        try Task.checkCancellation()
        var timeline = try EditingTimeline(draft)
        let files = FileManager.default
        let parent = destination.deletingLastPathComponent()
        let token = UUID().uuidString
        let staging = parent.appendingPathComponent(".okut-export-" + token, isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: staging) }
        let output = staging.appendingPathComponent("project")
        let mediaFolder = staging.appendingPathComponent("media", isDirectory: true)
        let effects = mediaFolder.appendingPathComponent("效果片段", isDirectory: true)
        try await timeline.prepareLayers(for: format, in: effects)
        var publishedMedia: URL?
        var committed = false
        defer { if !committed, let publishedMedia { try? files.removeItem(at: publishedMedia) } }
        switch format {
        case .jianying:
            try JianyingProject.write(timeline, name: draft.name, staging: output, destination: destination)
        case .finalCut, .resolve:
            let folder = parent.appendingPathComponent(destination.deletingPathExtension().lastPathComponent
                + " 素材-" + token.prefix(8), isDirectory: true)
            let urls = try timeline.packageMedia(in: mediaFolder, final: folder, effects: effects)
            try FCPXMLProject.data(timeline, name: draft.name, mediaURLs: urls).write(to: output)
            if !urls.isEmpty {
                try files.moveItem(at: mediaFolder, to: folder)
                publishedMedia = folder
            }
        case .movie: throw MediaError.exportUnavailable
        }
        try Task.checkCancellation()
        if replacingExisting, format != .jianying, files.fileExists(atPath: destination.path) {
            guard (try destination.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true else {
                throw CocoaError(.fileWriteFileExists)
            }
            _ = try files.replaceItemAt(destination, withItemAt: output)
        } else {
            try files.moveItem(at: output, to: destination)
        }
        committed = true
    }
}
